//! X.509 证书解析（**复用 `std.crypto.Certificate`**，不重复写解析器）。
//!
//! 这里只做三件 std 没直接给的加工：
//!   ① 序列号（从 TBS 里取，std 的 `Parsed` 不暴露）；
//!   ② SAN 的 dNSName 列表（std 只给了整段扩展字节）；
//!   ③ SHA-256 指纹（DER 全量哈希）。
//!
//! 生命周期约定：`Info.der` / `serial` / `common_name` / `sans` 元素都是**借用**传入的 DER 缓冲，
//! 调用方要保证 DER 比自己活得久（`Chain` 是「自己解码 + 自己持有」的便利包装）。

const std = @import("std");
const Cert = std.crypto.Certificate;
const pem = @import("pem.zig");
const der = @import("der.zig");

pub const Info = struct {
    /// 原始 DER（借用）
    der: []const u8,
    not_before: u64,
    not_after: u64,
    /// 序列号（DER 内容字节，大端；可能含一个前导 0x00）
    serial: []const u8,
    common_name: []const u8,
    /// SAN 的 dNSName 列表（元素借用 `der`，列表本身由 allocator 分配）
    sans: []const []const u8,
    fingerprint_sha256: [32]u8,

    pub fn deinit(self: *Info, a: std.mem.Allocator) void {
        a.free(self.sans);
        self.sans = &.{};
    }

    /// 域名匹配：完全复用 std 的 RFC 6125 / 通配符 / IP 判定（与浏览器口径一致）。
    pub fn matchesDomain(self: Info, host: []const u8) bool {
        var cert = Cert{ .buffer = self.der, .index = 0 };
        const parsed = cert.parse() catch return false;
        parsed.verifyHostName(host) catch return false;
        return true;
    }

    /// 证书是否覆盖该域名（= `matchesDomain`，语义化的别名，便于调用处可读）。
    pub fn covers(self: Info, host: []const u8) bool {
        return self.matchesDomain(host);
    }

    /// 有效期内？`now` 为 epoch 秒。
    pub fn validAt(self: Info, now: u64) bool {
        return now >= self.not_before and now <= self.not_after;
    }

    pub fn serialHexAlloc(self: Info, a: std.mem.Allocator) ![]u8 {
        return hexAlloc(a, self.serial);
    }

    pub fn fingerprintHexAlloc(self: Info, a: std.mem.Allocator) ![]u8 {
        return hexAlloc(a, &self.fingerprint_sha256);
    }
};

pub fn hexAlloc(a: std.mem.Allocator, bytes: []const u8) ![]u8 {
    const hex = "0123456789abcdef";
    const out = try a.alloc(u8, bytes.len * 2);
    for (bytes, 0..) |b, i| {
        out[i * 2] = hex[b >> 4];
        out[i * 2 + 1] = hex[b & 0x0f];
    }
    return out;
}

/// 解析一张证书（DER）。`sans` 用 `a` 分配，用完调 `Info.deinit`。
pub fn parse(a: std.mem.Allocator, der_bytes: []const u8) !Info {
    try der.validate(der_bytes);
    var cert = Cert{ .buffer = der_bytes, .index = 0 };
    const parsed = try cert.parse();

    var fp: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(der_bytes, &fp, .{});

    // 序列号：Certificate SEQUENCE → TBS SEQUENCE → 第一项若为 [0] version 则取下一项
    const top = try Cert.der.Element.parse(der_bytes, 0);
    const tbs = try Cert.der.Element.parse(der_bytes, top.slice.start);
    var e = try Cert.der.Element.parse(der_bytes, tbs.slice.start);
    if (@as(u8, @bitCast(e.identifier)) == 0xa0) {
        e = try Cert.der.Element.parse(der_bytes, e.slice.end);
    }
    const serial = der_bytes[e.slice.start..e.slice.end];

    var sans: std.ArrayList([]const u8) = .empty;
    errdefer sans.deinit(a);
    const san_bytes = parsed.subjectAltName();
    if (san_bytes.len > 0) {
        const seq = try Cert.der.Element.parse(san_bytes, 0);
        var i: u32 = seq.slice.start;
        while (i < seq.slice.end) {
            const gn = try Cert.der.Element.parse(san_bytes, i);
            i = gn.slice.end;
            const tag_byte: u8 = @bitCast(gn.identifier);
            if (tag_byte == 0x82) { // [2] IMPLICIT IA5String dNSName
                try sans.append(a, san_bytes[gn.slice.start..gn.slice.end]);
            }
        }
    }

    return .{
        .der = der_bytes,
        .not_before = parsed.validity.not_before,
        .not_after = parsed.validity.not_after,
        .serial = serial,
        .common_name = parsed.commonName(),
        .sans = try sans.toOwnedSlice(a),
        .fingerprint_sha256 = fp,
    };
}

/// 一段 PEM 里的证书链（拥有 DER 缓冲；`infos` 借用 `ders`）。
pub const Chain = struct {
    ders: [][]u8,
    infos: []Info,

    pub fn deinit(self: *Chain, a: std.mem.Allocator) void {
        for (self.infos) |*it| it.deinit(a);
        a.free(self.infos);
        for (self.ders) |d| a.free(d);
        a.free(self.ders);
        self.* = undefined;
    }
};

/// 解 PEM 链并逐张解析（顺序与 PEM 中一致：通常是 leaf → 中间证书）。
pub fn parseChainPem(a: std.mem.Allocator, pem_text: []const u8, label: []const u8) !Chain {
    const ders = try pem.decodeAll(a, label, pem_text);
    errdefer {
        for (ders) |d| a.free(d);
        a.free(ders);
    }

    const infos = try a.alloc(Info, ders.len);
    var done: usize = 0;
    errdefer {
        for (infos[0..done]) |*it| it.deinit(a);
        a.free(infos);
    }
    for (ders, 0..) |d, i| {
        infos[i] = try parse(a, d);
        done = i + 1;
    }
    return .{ .ders = ders, .infos = infos };
}

// ———————————————————————— 测试 ————————————————————————

const testutil = @import("testutil.zig");

test "x509: 自签证书能被 std 解析，字段与生成值一致" {
    const a = std.testing.allocator;
    const kp = testutil.testKeyPair();
    const nb: u64 = 1798761600; // 2027-01-01T00:00:00Z
    const na: u64 = 1829088000; // 2027-12-01T00:00:00Z
    const der_bytes = try testutil.selfSignedCert(a, kp, "example.com", &.{ "example.com", "*.example.com" }, nb, na);
    defer a.free(der_bytes);

    var info = try parse(a, der_bytes);
    defer info.deinit(a);

    try std.testing.expectEqual(nb, info.not_before);
    try std.testing.expectEqual(na, info.not_after);
    try std.testing.expectEqualStrings("example.com", info.common_name);
    try std.testing.expectEqual(@as(usize, 2), info.sans.len);
    try std.testing.expectEqualStrings("example.com", info.sans[0]);
    try std.testing.expectEqualStrings("*.example.com", info.sans[1]);

    // 序列号 0x0123456789
    try std.testing.expectEqualSlices(u8, &.{ 0x01, 0x23, 0x45, 0x67, 0x89 }, info.serial);

    // 指纹 = SHA-256(DER)
    var expect_fp: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(der_bytes, &expect_fp, .{});
    try std.testing.expectEqualSlices(u8, &expect_fp, &info.fingerprint_sha256);
    const fp_hex = try info.fingerprintHexAlloc(a);
    defer a.free(fp_hex);
    try std.testing.expectEqual(@as(usize, 64), fp_hex.len);
    const ser_hex = try info.serialHexAlloc(a);
    defer a.free(ser_hex);
    try std.testing.expectEqualStrings("0123456789", ser_hex);
}

test "x509: 域名匹配（精确 / 通配符 / 不匹配）" {
    const a = std.testing.allocator;
    const kp = testutil.testKeyPair();
    const der_bytes = try testutil.selfSignedCert(a, kp, "example.com", &.{ "example.com", "*.example.com" }, 1798761600, 1829088000);
    defer a.free(der_bytes);

    var info = try parse(a, der_bytes);
    defer info.deinit(a);

    try std.testing.expect(info.matchesDomain("example.com"));
    try std.testing.expect(info.matchesDomain("EXAMPLE.COM"));
    try std.testing.expect(info.matchesDomain("www.example.com"));
    try std.testing.expect(!info.matchesDomain("a.b.example.com")); // 通配符只吃一层
    try std.testing.expect(!info.matchesDomain("other.com"));
    try std.testing.expect(info.covers("www.example.com"));
}

test "x509: 自签签名能被 std 验签通过（独立实现交叉校验）" {
    const a = std.testing.allocator;
    const kp = testutil.testKeyPair();
    const der_bytes = try testutil.selfSignedCert(a, kp, "example.com", &.{"example.com"}, 1798761600, 1829088000);
    defer a.free(der_bytes);

    var cert = Cert{ .buffer = der_bytes, .index = 0 };
    const parsed = try cert.parse();
    // 自签：subject == issuer，签名用自己的公钥验；now 取有效期内
    try parsed.verify(parsed, 1800000000);
}

test "x509: PEM 链解码（leaf + 中间证书）" {
    const a = std.testing.allocator;
    const kp = testutil.testKeyPair();
    const c1 = try testutil.selfSignedCert(a, kp, "leaf.example.com", &.{"leaf.example.com"}, 1798761600, 1829088000);
    defer a.free(c1);
    const c2 = try testutil.selfSignedCert(a, kp, "ca.example.com", &.{"ca.example.com"}, 1798761600, 1829088000);
    defer a.free(c2);

    const p1 = try pem.encodeAlloc(a, "CERTIFICATE", c1);
    defer a.free(p1);
    const p2 = try pem.encodeAlloc(a, "CERTIFICATE", c2);
    defer a.free(p2);
    const chain_pem = try std.mem.concat(a, u8, &.{ p1, p2 });
    defer a.free(chain_pem);

    var chain = try parseChainPem(a, chain_pem, "CERTIFICATE");
    defer chain.deinit(a);

    try std.testing.expectEqual(@as(usize, 2), chain.infos.len);
    try std.testing.expectEqualStrings("leaf.example.com", chain.infos[0].common_name);
    try std.testing.expectEqualStrings("ca.example.com", chain.infos[1].common_name);
}

test "x509: 非证书字节解析报错（不静默返回空）" {
    const a = std.testing.allocator;
    try std.testing.expectError(error.InvalidDer, parse(a, "not a cert"));
    // 截断的证书：长度越界必须报错，而不是让 std 解析越界
    const kp = testutil.testKeyPair();
    const good = try testutil.selfSignedCert(a, kp, "example.com", &.{"example.com"}, 1798761600, 1829088000);
    defer a.free(good);
    try std.testing.expectError(error.InvalidDer, parse(a, good[0 .. good.len - 10]));
}
