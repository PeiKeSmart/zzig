//! TLS 证书到期探测（通用能力）：对 `host:port` 做一次 TLS 握手，取叶子证书的
//! `notBefore / notAfter / subject / issuer`，用于「证书还有多少天到期」提醒。
//!
//! 边界（都是刻意选的，别顺手改）：
//!
//! - **不做信任链 / 主机名校验**（`host = .no_verification`、`ca = .no_verification`）：
//!   这里只读「证书有效期」，证书是否可信由调用方自己的 HTTPS 探测（正常握手）负责；
//!   关了校验才能把「已过期 / 自签 / 域名不匹配」这些情况的有效期也读出来。
//! - **握手失败但已拿到证书时照常返回**：证书过期时握手会报 `error.CertificateExpired`，
//!   而那张证书的 `notAfter` 恰恰是最该报给用户的值（见 `db/tls_client.zig` 的 `peer_cert`）。
//! - 只做一次握手，**不发任何应用层数据**，读完立即断开（不下载页面）。
//! - 超时用「并发 worker + 轮询」（与 `zzig.Http.fetchBytesWithTimeout` 同一套路）：
//!   Zig 0.17 的 `HostName.connect` / TLS 握手没有统一 deadline，只能包一层。

const std = @import("std");
const tls_client = @import("../db/tls_client.zig");
const net_connect = @import("connect.zig");
const compat = @import("../compat.zig");

/// 叶子证书 DER 上限（实测常见 700~2500 字节；超过直接报 `error.CertTooLarge`）。
pub const MAX_CERT_DER: usize = 8 * 1024;

pub const CertInfo = struct {
    /// 生效时间（Unix 秒）
    not_before: i64 = 0,
    /// 到期时间（Unix 秒）
    not_after: i64 = 0,
    /// 主体（DN 文本，`arena` 分配）
    subject: []const u8 = "",
    /// 签发者（DN 文本，`arena` 分配）
    issuer: []const u8 = "",
};

/// 距到期的**整天数**（向下取整；已过期返回负数，例如 `-1` = 已过期不到 1 天）。
pub fn daysLeft(not_after: i64, now_sec: i64) i64 {
    return @divFloor(not_after - now_sec, 86_400);
}

/// 解析 DER 证书 → 有效期 + 主体 / 签发者（文本 `arena` 分配）。
///
/// ★ 调用前必须知道自己在传什么：标准库的 `Certificate.parse` 对垃圾字节**没有边界检查**
/// （实测：18 字节垃圾直接 `panic: index out of bounds`）。这里先用 `looksLikeDerCertificate`
/// 卡掉外层不是 DER SEQUENCE / 长度对不上的输入；真正的证书来自 TLS 握手（同一个解析器已经在握手期跑过一遍）。
pub fn parseDer(arena: std.mem.Allocator, der: []const u8) !CertInfo {
    if (!looksLikeDerCertificate(der)) return error.NotDerCertificate;
    const Certificate = std.crypto.Certificate;
    const cert: Certificate = .{ .buffer = der, .index = 0 };
    const parsed = Certificate.parse(cert) catch |e| {
        std.debug.print("[zzig.tls_cert] 证书解析失败（{d} 字节）：{s}\n", .{ der.len, @errorName(e) });
        return e;
    };
    return .{
        .not_before = @intCast(parsed.validity.not_before),
        .not_after = @intCast(parsed.validity.not_after),
        .subject = try arena.dupe(u8, parsed.subject()),
        .issuer = try arena.dupe(u8, parsed.issuer()),
    };
}

/// 探测 `host:port` 的 TLS 证书。`timeout_ms == 0` 表示不限时。
///
/// 返回错误：DNS / 连接失败（`error.InvalidHostName`、`error.ConnectionRefused` …）、
/// 握手失败且没读到证书、超时（`error.TlsProbeTimeout`）、证书无法解析。
pub fn probe(arena: std.mem.Allocator, io: std.Io, host: []const u8, port: u16, timeout_ms: u64) !CertInfo {
    var slot = ProbeSlot{};

    var future = io.concurrent(worker, .{ io, host, port, &slot }) catch |err| switch (err) {
        // 并发不可用（单线程运行时）：同步跑一把，宁可没超时也别直接失败
        error.ConcurrencyUnavailable => {
            worker(io, host, port, &slot);
            return finish(arena, &slot);
        },
    };

    const timeout_ns: i128 = @as(i128, @intCast(timeout_ms)) * std.time.ns_per_ms;
    const start_time = compat.nanoTimestamp();
    while (true) {
        if (slot.completed.load(.acquire)) {
            _ = future.await(io);
            return finish(arena, &slot);
        }
        if (timeout_ms > 0 and compat.nanoTimestamp() - start_time >= timeout_ns) {
            _ = future.cancel(io);
            return error.TlsProbeTimeout;
        }
        compat.sleep(20 * std.time.ns_per_ms);
    }
}

const ProbeSlot = struct {
    cert_buf: [MAX_CERT_DER]u8 = undefined,
    cert_len: usize = 0,
    err: ?anyerror = null,
    completed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
};

fn worker(io: std.Io, host: []const u8, port: u16, slot: *ProbeSlot) void {
    defer slot.completed.store(true, .release);
    handshake(io, host, port, slot) catch |e| {
        slot.err = e;
    };
}

fn handshake(io: std.Io, host: []const u8, port: u16, slot: *ProbeSlot) !void {
    // ★ 逐地址回退：`HostName.connect` 并发连所有地址、交最先 TCP 连上的，
    //   在「部分边缘 IP 不可用」的网络里会抢到坏 IP（2027-01-01 实测 Let's Encrypt，见 `docs/pki_acme.md`）
    var stream = try net_connect.connectFallback(io, std.heap.page_allocator, host, port);
    defer stream.close(io);

    // 线程内自有分配：不用调用方的 arena（worker 跑在别的线程上，arena 非线程安全）
    const gpa = std.heap.page_allocator;
    const n = tls_client.Client.min_buffer_len;
    const sock_read = try gpa.alloc(u8, n);
    defer gpa.free(sock_read);
    const sock_write = try gpa.alloc(u8, n);
    defer gpa.free(sock_write);
    const tls_read = try gpa.alloc(u8, n);
    defer gpa.free(tls_read);
    const tls_write = try gpa.alloc(u8, n);
    defer gpa.free(tls_write);

    var stream_reader = stream.reader(io, sock_read);
    var stream_writer = stream.writer(io, tls_write);

    var entropy: [tls_client.Client.Options.entropy_len]u8 = undefined;
    io.random(&entropy);

    var peer = tls_client.PeerCert{ .buf = &slot.cert_buf };

    const client = tls_client.Client.init(&stream_reader.interface, &stream_writer.interface, .{
        // ★ `.host` 必须是 `.explicit`：`.no_verification` 会把 host 置空 → ClientHello 不发 SNI
        //   （实测 example.com 直接回 alert，握手失败）；主机名不匹配时握手报错但证书已拷出，见下面的 catch。
        .host = .{ .explicit = host },
        .ca = .no_verification,
        .write_buffer = sock_write,
        .read_buffer = tls_read,
        .entropy = &entropy,
        .realtime_now = std.Io.Clock.real.now(io),
        // 这里不发应用层数据，谈不上截断攻击
        .allow_truncation_attacks = true,
        .peer_cert = &peer,
    }) catch |e| {
        // 证书过期 / 主机名不匹配时握手会报错，但证书已拿到 —— 有效期照常返回
        if (peer.len > 0) {
            slot.cert_len = peer.len;
            return;
        }
        std.debug.print("[zzig.tls_cert] TLS 握手失败（{s}:{d}）：{s}\n", .{ host, port, @errorName(e) });
        return e;
    };
    // 握手成功即可：不发请求、不下载页面
    _ = client;

    if (peer.len == 0) return error.CertMissing;
    slot.cert_len = peer.len;
}

/// 外层粗校验：首字节必须是 DER SEQUENCE（0x30）且长度字段刚好覆盖整个缓冲区。
fn looksLikeDerCertificate(der: []const u8) bool {
    if (der.len < 4 or der[0] != 0x30) return false;
    const b = der[1];
    if (b < 0x80) return @as(usize, b) + 2 == der.len;
    const n: usize = b & 0x7f;
    if (n == 0 or n > 4 or der.len < 2 + n) return false;
    var len: usize = 0;
    for (der[2 .. 2 + n]) |x| len = (len << 8) | @as(usize, x);
    return 2 + n + len == der.len;
}

fn finish(arena: std.mem.Allocator, slot: *ProbeSlot) !CertInfo {
    if (slot.err) |e| return e;
    if (slot.cert_len == 0) return error.CertMissing;
    return parseDer(arena, slot.cert_buf[0..slot.cert_len]);
}

// ───────────────────────────── 测试 ─────────────────────────────

/// 2026-12-24 本机 `New-SelfSignedCertificate -Subject 'CN=zzig-tls-cert-test'` 导出的 DER
/// （79 2 字节；NotBefore=2026-12-24T07:53:14Z、NotAfter=2031-05-05T23:08:09Z）。
const sample_b64 =
    "MIIDFDCCAfygAwIBAgIQKlaR1gd8rKBJYf6woYVBAjANBgkqhkiG9w0BAQsFADAdMRswGQYDVQQDDBJ6emlnLXRscy1jZXJ0" ++
    "LXRlc3QwHhcNMjYxMjI0MDc1MzE0WhcNMzEwNTA1MjMwODA5WjAdMRswGQYDVQQDDBJ6emlnLXRscy1jZXJ0LXRlc3QwggEi" ++
    "MA0GCSqGSIb3DQEBAQUAA4IBDwAwggEKAoIBAQDXDq3NwdGjN/U+wS3MsGL/BU0RaJtxco87kxgCQbgzJUv6zXMVtWUI88fb" ++
    "/bbwxADkpMRAIuPUbv1AJjdtHar0K+OS2U4K7Ojtf3l37MmmBb/+6DByGg8a+eDuaeq/HKIgyXGsjYcLQRUU9uN7W7LbjPBT" ++
    "yjPHK7ytpLfFmPCmu2IDcDZnCzzrPfBMSgvbf13k+7cVf5hmHuQSF+YdwnHgHceXzbzPHJPVNNO+Fkidwu+Sr/EilAoUKNsQ" ++
    "kp1eoJKjri6aiRWCRlt0KGOR/Qi6vz7NOC4F8Y26LrUwxh4QJ5AoR/radiSqKAek3GzCMNN7A6DkFX+qan4hLsMF8605AgMB" ++
    "AAGjUDBOMA4GA1UdDwEB/wQEAwIFoDAdBgNVHSUEFjAUBggrBgEFBQcDAgYIKwYBBQUHAwEwHQYDVR0OBBYEFDai/loeefSp" ++
    "EOc9d0tVf9L7/qw6MA0GCSqGSIb3DQEBCwUAA4IBAQA35zKRXfmRzNIYYrysPvV1piIxaHl63FFrwg8ecCYa0Os6RqsVrFsL" ++
    "MstfLKrz7FfLwRduIRBDBO8z3hVOz3Ev7i3o3G9Mc8+zhiZVG8qJ2JCvos+oBHJZMiBLl29RC2iGokMnEzWNCY9/HEfjwXuH" ++
    "MrLcnxAungIRuF4k4XRdaLn3O0PWcApQ0qtKoHOcWSyMHKn8bNpCS4Txf+vHUAd4WUIOrP8lcWLFy8Wis8JbnZd3taoXJPvp" ++
    "2PHFLfDFxg1iLqjOGsEJql4baP3Cp9EY69bUf5RDTlwiM4xYwRn4/H4yFBzySkQiFJH9v8bvL/rnnLc+om7dFg1rpYeGmKVZ";

test "tls_cert：解析 DER 得到有效期 / 主体，非证书数据报错" {
    const testing = std.testing;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const der_len = try std.base64.standard.Decoder.calcSizeForSlice(sample_b64);
    const der = try a.alloc(u8, der_len);
    try std.base64.standard.Decoder.decode(der, sample_b64);

    const info = try parseDer(a, der);
    try testing.expectEqual(@as(i64, 1798098794), info.not_before);
    try testing.expectEqual(@as(i64, 1935788889), info.not_after);
    try testing.expect(std.mem.indexOf(u8, info.subject, "zzig-tls-cert-test") != null);

    // 垃圾字节：必须被外层 DER 检查拦下（不能交给 std 的解析器 —— 它会 panic）
    try testing.expectError(error.NotDerCertificate, parseDer(a, "this is not a cert"));
    try testing.expectError(error.NotDerCertificate, parseDer(a, ""));
    // 外层像 SEQUENCE 但长度对不上，也要拦
    try testing.expectError(error.NotDerCertificate, parseDer(a, &.{ 0x30, 0x10, 0x01 }));
}

test "tls_cert：距到期天数（向下取整，已过期返回负数）" {
    const testing = std.testing;
    const day: i64 = 86_400;
    try testing.expectEqual(@as(i64, 3), daysLeft(1000 + 3 * day + 5, 1000));
    try testing.expectEqual(@as(i64, 0), daysLeft(1000 + 5, 1000));
    try testing.expectEqual(@as(i64, -1), daysLeft(1000, 1000 + 5));
    try testing.expectEqual(@as(i64, -2), daysLeft(1000, 1000 + 2 * day));
}

test "tls_cert：真实握手探测（默认跳过；设 ZZIG_LIVE_TLS=1 才跑）" {
    const testing = std.testing;
    if (!liveEnabled()) return error.SkipZigTest;

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const info = try probe(a, testing.io, "example.com", 443, 8000);
    std.debug.print("[tls_cert] example.com：not_before={d} not_after={d} subject={s}\n", .{ info.not_before, info.not_after, info.subject });
    try testing.expect(info.not_after > info.not_before);
    try testing.expect(info.not_after > 1_700_000_000); // 至少是 2023 年之后的证书
    try testing.expect(daysLeft(info.not_after, 1_700_000_000) > 0);
}

fn liveEnabled() bool {
    // 实网测试开关：当前目录有 `zzig-live-tls.flag` 才跑（0.17 的环境变量 API 变动大，不值得为此绕）
    _ = compat.fs.cwd().statFile("zzig-live-tls.flag") catch return false;
    return true;
}
