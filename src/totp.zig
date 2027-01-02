//! TOTP / HOTP（RFC 6238 / RFC 4226）—— 2FA（动态口令）通用件。
//!
//! 用途：给会员 / 管理员绑定「身份验证器」App（Google Authenticator、Microsoft Authenticator 等），
//! 登录时校验 6 位动态码。只做**算法**与 otpauth URI 拼装：
//! - 密钥（base32）的生成 / 存取 / 是否启用，由业务侧按用户存储（见 Pek.ZTools `Member` 表）；
//! - 恢复码、限流、待验证状态由业务侧处理。
//!
//! 口径：
//! - 默认 SHA1 / 6 位 / 30 秒（所有身份验证器 App 都支持）；
//! - `verify()` 带 ±1 个时间窗（容忍手机与服务器 30 秒内的时钟偏差）；
//! - 比较用 `std.crypto.timing_safe.eql`，不在早退上泄露命中位置；
//! - 密钥用 base32（无填充），`decodeBase32` 忽略大小写、空格与 `-`。

const std = @import("std");
const url = @import("net/url.zig");

pub const DEFAULT_DIGITS: u8 = 6;
pub const DEFAULT_PERIOD: u32 = 30;
/// 校验时默认允许的时间窗（±1 步 = ±30 秒）
pub const DEFAULT_WINDOW: u8 = 1;
/// 常见密钥长度：160 位（20 字节 → base32 32 字符），RFC 4226 推荐
pub const DEFAULT_SECRET_BYTES: usize = 20;

pub const Algo = enum {
    sha1,
    sha256,
    sha512,

    /// otpauth URI 里的 `algorithm=` 值（RFC 口径大写）。
    pub fn uriName(self: Algo) []const u8 {
        return switch (self) {
            .sha1 => "SHA1",
            .sha256 => "SHA256",
            .sha512 => "SHA512",
        };
    }

    /// 数据库 / 表单里的算法字符串 → `Algo`（大小写不敏感；无前后缀）。
    pub fn fromString(text: []const u8) ?Algo {
        const s = std.mem.trim(u8, text, " \t\r\n");
        if (s.len == 0 or std.ascii.eqlIgnoreCase(s, "sha1") or std.ascii.eqlIgnoreCase(s, "sha-1")) return .sha1;
        if (std.ascii.eqlIgnoreCase(s, "sha256") or std.ascii.eqlIgnoreCase(s, "sha-256")) return .sha256;
        if (std.ascii.eqlIgnoreCase(s, "sha512") or std.ascii.eqlIgnoreCase(s, "sha-512")) return .sha512;
        return null;
    }
};

/// 生成随机 TOTP 密钥（base32 字符串，调用方用 arena 释放）。
pub fn randomSecret(allocator: std.mem.Allocator, io: std.Io, nbytes: usize) ![]u8 {
    const n = if (nbytes == 0) DEFAULT_SECRET_BYTES else nbytes;
    const raw = try allocator.alloc(u8, n);
    defer allocator.free(raw);
    io.random(raw);
    return encodeBase32(allocator, raw);
}

/// base32 编码（RFC 4648 字母表，**不带 `=` 填充**，大写）。
pub fn encodeBase32(allocator: std.mem.Allocator, data: []const u8) ![]u8 {
    return encodeBase32Alpha(allocator, data, "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567");
}

/// base32 编码，**自定义 32 字符字母表**（不带 `=` 填充）。
/// 典型用途：DNS NSEC3 的 owner 名要 RFC 4648 §7 的「扩展十六进制」（`0-9A-V`，见 `encodeBase32Hex`）。
pub fn encodeBase32Alpha(allocator: std.mem.Allocator, data: []const u8, alphabet: []const u8) ![]u8 {
    if (alphabet.len != 32) return error.InvalidBase32Alphabet;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, (data.len * 8 + 4) / 5);

    var buffer: u32 = 0;
    var bits: u5 = 0;
    for (data) |byte| {
        buffer = (buffer << 8) | byte;
        bits += 8;
        while (bits >= 5) {
            bits -= 5;
            const idx: usize = @intCast((buffer >> bits) & 0x1f);
            try out.append(allocator, alphabet[idx]);
        }
    }
    if (bits > 0) {
        const idx: usize = @intCast((buffer << (5 - bits)) & 0x1f);
        try out.append(allocator, alphabet[idx]);
    }
    return out.toOwnedSlice(allocator);
}

/// base32hex（RFC 4648 §7「扩展十六进制」：字母表 `0-9A-V`，不带填充，大写）。
/// DNS NSEC3 的 hashed owner name 用它（调用方按需转小写）。
pub fn encodeBase32Hex(allocator: std.mem.Allocator, data: []const u8) ![]u8 {
    return encodeBase32Alpha(allocator, data, "0123456789ABCDEFGHIJKLMNOPQRSTUV");
}

/// base32 解码（忽略大小写、空格与连字符；接受带 `=` 填充的输入）。
pub fn decodeBase32(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var buffer: u64 = 0;
    var bits: u8 = 0;
    var effective: usize = 0;
    for (text) |ch| {
        if (ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n' or ch == '-') continue;
        if (ch == '=') break;
        const upper = std.ascii.toUpper(ch);
        const value: u8 = if (upper >= 'A' and upper <= 'Z')
            upper - 'A'
        else if (upper >= '2' and upper <= '7')
            upper - '2' + 26
        else
            return error.InvalidBase32;
        buffer = (buffer << 5) | value;
        bits += 5;
        effective += 1;
        if (bits >= 8) {
            bits -= 8;
            try out.append(allocator, @intCast((buffer >> @intCast(bits)) & 0xff));
        }
    }
    if (effective == 0) return error.EmptySecret;
    // 尾部剩余的比特必须为 0（非法 base32 会留下非零碎位）—— 拒绝比静默截断安全
    if (bits > 0 and (buffer & ((@as(u64, 1) << @intCast(bits)) - 1)) != 0) return error.InvalidBase32;
    return out.toOwnedSlice(allocator);
}

/// 截断后取动态码（RFC 4226 §5.3，返回 `digits` 位数字对应的整数）。
pub fn hotp(secret_bytes: []const u8, counter: u64, digits: u8, algo: Algo) !u32 {
    if (digits < 6 or digits > 8) return error.InvalidDigits;
    if (secret_bytes.len == 0) return error.EmptySecret;

    var msg: [8]u8 = undefined;
    std.mem.writeInt(u64, &msg, counter, .big);

    var mac: [64]u8 = undefined;
    const mac_len: usize = switch (algo) {
        .sha1 => blk: {
            var out: [20]u8 = undefined;
            std.crypto.auth.hmac.HmacSha1.create(&out, &msg, secret_bytes);
            @memcpy(mac[0..20], &out);
            break :blk 20;
        },
        .sha256 => blk: {
            var out: [32]u8 = undefined;
            std.crypto.auth.hmac.sha2.HmacSha256.create(&out, &msg, secret_bytes);
            @memcpy(mac[0..32], &out);
            break :blk 32;
        },
        .sha512 => blk: {
            var out: [64]u8 = undefined;
            std.crypto.auth.hmac.sha2.HmacSha512.create(&out, &msg, secret_bytes);
            @memcpy(mac[0..64], &out);
            break :blk 64;
        },
    };

    const offset: usize = mac[mac_len - 1] & 0x0f;
    if (offset + 4 > mac_len) return error.InvalidSecret;
    const binary: u32 = (@as(u32, mac[offset] & 0x7f) << 24) |
        (@as(u32, mac[offset + 1]) << 16) |
        (@as(u32, mac[offset + 2]) << 8) |
        @as(u32, mac[offset + 3]);

    return binary % pow10(digits);
}

fn pow10(digits: u8) u32 {
    var v: u32 = 1;
    var i: u8 = 0;
    while (i < digits) : (i += 1) v *= 10;
    return v;
}

/// 按 Unix 秒计算 TOTP（base32 密钥）。
pub fn totp(secret_b32: []const u8, unix_secs: i64, period: u32, digits: u8, algo: Algo) !u32 {
    const p: i64 = if (period == 0) DEFAULT_PERIOD else @intCast(period);
    const secs = if (unix_secs <= 0) 0 else unix_secs;
    const counter: u64 = @intCast(@divFloor(secs, p));

    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const secret_bytes = try decodeBase32(arena.allocator(), secret_b32);
    return hotp(secret_bytes, counter, digits, algo);
}

/// 校验用户输入的动态码（`window` = 前后允许的步数；默认 ±1 步）。
///
/// 输入必须是纯数字（允许两侧空白）。密钥非法 / 输入格式不对 → `false`（不向上抛错，调用方无需区分）。
pub fn verify(
    secret_b32: []const u8,
    code_text: []const u8,
    unix_secs: i64,
    period: u32,
    digits: u8,
    window: u8,
    algo: Algo,
) bool {
    const cleaned = std.mem.trim(u8, code_text, " \t\r\n-");
    if (cleaned.len != digits) return false;
    for (cleaned) |ch| {
        if (!std.ascii.isDigit(ch)) return false;
    }
    const provided = std.fmt.parseInt(u32, cleaned, 10) catch return false;

    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const secret_bytes = decodeBase32(arena.allocator(), secret_b32) catch return false;
    if (secret_bytes.len == 0) return false;

    const p: i64 = if (period == 0) DEFAULT_PERIOD else @intCast(period);
    const secs = if (unix_secs <= 0) 0 else unix_secs;
    const base: i64 = @divFloor(secs, p);
    const w: i64 = @intCast(window);

    var matched = false;
    var delta: i64 = -w;
    while (delta <= w) : (delta += 1) {
        const counter = base + delta;
        if (counter < 0) continue;
        const expected = hotp(secret_bytes, @intCast(counter), digits, algo) catch continue;
        // 常量时间比较：不因为「前几位就不同」提前返回（timing_safe.eql 只接受数组/向量）
        var a: [4]u8 = undefined;
        var b: [4]u8 = undefined;
        std.mem.writeInt(u32, &a, provided, .big);
        std.mem.writeInt(u32, &b, expected, .big);
        if (std.crypto.timing_safe.eql([4]u8, a, b)) matched = true;
    }
    return matched;
}

/// 把动态码整数格式化为固定 `digits` 位的数字串（测试 / 展示用）。
pub fn formatCode(buf: []u8, code: u32, digits: u8) ![]const u8 {
    if (buf.len < digits) return error.NoSpaceLeft;
    var v = code % pow10(digits);
    var i: usize = digits;
    while (i > 0) {
        i -= 1;
        buf[i] = @intCast('0' + (v % 10));
        v /= 10;
    }
    return buf[0..digits];
}

/// 拼身份验证器可导入的 `otpauth://totp/...` URI。
pub fn otpauthUriAlloc(
    allocator: std.mem.Allocator,
    issuer: []const u8,
    account: []const u8,
    secret_b32: []const u8,
    period: u32,
    digits: u8,
    algo: Algo,
) ![]u8 {
    const iss = std.mem.trim(u8, issuer, " \t\r\n");
    const acc = std.mem.trim(u8, account, " \t\r\n");
    const label_plain = if (iss.len > 0 and acc.len > 0)
        try std.fmt.allocPrint(allocator, "{s}:{s}", .{ iss, acc })
    else if (iss.len > 0)
        iss
    else
        acc;
    defer allocator.free(label_plain);
    const label = try url.encode(allocator, label_plain);
    defer allocator.free(label);
    const issuer_enc = try url.encode(allocator, iss);
    defer allocator.free(issuer_enc);
    const secret_enc = try url.encode(allocator, secret_b32);
    defer allocator.free(secret_enc);

    return std.fmt.allocPrint(
        allocator,
        "otpauth://totp/{s}?secret={s}&issuer={s}&algorithm={s}&digits={d}&period={d}",
        .{ label, secret_enc, issuer_enc, algo.uriName(), digits, if (period == 0) DEFAULT_PERIOD else period },
    );
}

/// 解析后的 `otpauth://totp/...`（从身份验证器导出的分享链接）。
pub const ParsedUri = struct {
    /// 原始标签（percent-decode 后；通常为 `issuer:account` 或 `account`）
    label: []const u8 = "",
    /// 发行方（query 的 issuer；缺省时从 label 的 `issuer:` 前缀推）
    issuer: []const u8 = "",
    /// 账号部分（label 的 `:` 后半段；无冒号时等于 label）
    account: []const u8 = "",
    /// base32 密钥（已归一化为大写、无空格）
    secret: []const u8 = "",
    algorithm: Algo = .sha1,
    digits: u8 = DEFAULT_DIGITS,
    period: u32 = DEFAULT_PERIOD,
};

/// 解析 `otpauth://totp/{label}?secret=...&issuer=...&algorithm=SHA1&digits=6&period=30`。
///
/// 容错：`algorithm` / `digits` / `period` 缺省用默认值；`secret` 缺失或非法报错。
/// 不认 `otpauth://hotp/`（计数器型）—— 本项目只做时间型 TOTP。
pub fn parseOtpauthUri(allocator: std.mem.Allocator, uri_raw: []const u8) !ParsedUri {
    const uri = std.mem.trim(u8, uri_raw, " \t\r\n");
    const prefix = "otpauth://totp/";
    if (!std.ascii.startsWithIgnoreCase(uri, prefix)) return error.NotTotpUri;
    const rest = uri[prefix.len..];

    const qmark = std.mem.indexOfScalar(u8, rest, '?');
    const label_raw = if (qmark) |q| rest[0..q] else rest;
    const query = if (qmark) |q| rest[q + 1 ..] else "";

    const label = try url.decode(allocator, label_raw);
    var issuer: []const u8 = "";
    var account: []const u8 = label;
    var secret_raw: []const u8 = "";
    var algo: Algo = .sha1;
    var digits: u8 = DEFAULT_DIGITS;
    var period: u32 = DEFAULT_PERIOD;

    var it = std.mem.splitScalar(u8, query, '&');
    while (it.next()) |pair| {
        if (pair.len == 0) continue;
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        const key = pair[0..eq];
        const val = try url.decode(allocator, pair[eq + 1 ..]);
        if (std.ascii.eqlIgnoreCase(key, "secret")) {
            secret_raw = val;
        } else if (std.ascii.eqlIgnoreCase(key, "issuer")) {
            issuer = val;
        } else if (std.ascii.eqlIgnoreCase(key, "algorithm")) {
            algo = Algo.fromString(val) orelse return error.InvalidAlgorithm;
        } else if (std.ascii.eqlIgnoreCase(key, "digits")) {
            const n = std.fmt.parseInt(u8, val, 10) catch return error.InvalidDigits;
            if (n != 6 and n != 8) return error.InvalidDigits;
            digits = n;
        } else if (std.ascii.eqlIgnoreCase(key, "period")) {
            const p = std.fmt.parseInt(u32, val, 10) catch return error.InvalidPeriod;
            if (p == 0 or p > 3600) return error.InvalidPeriod;
            period = p;
        }
    }

    if (label.len > 0 and std.mem.indexOfScalar(u8, label, ':') != null) {
        const colon = std.mem.indexOfScalar(u8, label, ':').?;
        if (issuer.len == 0) issuer = std.mem.trim(u8, label[0..colon], " \t");
        account = std.mem.trim(u8, label[colon + 1 ..], " \t");
    }

    // 密钥归一化：去空白、转大写；能解码才算合法
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);
    for (secret_raw) |ch| {
        if (ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n' or ch == '-') continue;
        try buf.append(allocator, std.ascii.toUpper(ch));
    }
    if (buf.items.len == 0) return error.EmptySecret;
    const decoded = try decodeBase32(allocator, buf.items);
    _ = decoded;

    return .{
        .label = label,
        .issuer = issuer,
        .account = account,
        .secret = try buf.toOwnedSlice(allocator),
        .algorithm = algo,
        .digits = digits,
        .period = period,
    };
}

const testing = std.testing;

test "totp：base32 编解码往返（无填充、忽略大小写与分隔符）" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const raw = "12345678901234567890";
    const b32 = try encodeBase32(a, raw);
    try testing.expectEqualStrings("GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ", b32);
    try testing.expectEqualStrings(raw, try decodeBase32(a, b32));
    try testing.expectEqualStrings(raw, try decodeBase32(a, "gezd gnbv-gy3t qojq gezd gnbv gy3t qojq"));
    try testing.expectError(error.InvalidBase32, decodeBase32(a, "!!!!"));
    try testing.expectError(error.EmptySecret, decodeBase32(a, "  "));
}

test "totp：base32hex（RFC 4648 §7 扩展十六进制，NSEC3 用）" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    // RFC 4648 §10 的向量：BASE32-HEX("foobar") = "CPNMUOJ1E8"（无填充、大写）；"f" → "CO"
    try testing.expectEqualStrings("CPNMUOJ1E8", try encodeBase32Hex(a, "foobar"));
    try testing.expectEqualStrings("CO", try encodeBase32Hex(a, "f"));
    try testing.expectEqualStrings("CPNG", try encodeBase32Hex(a, "fo"));
    // 字母表长度不对要给错
    try testing.expectError(error.InvalidBase32Alphabet, encodeBase32Alpha(a, "x", "0123"));
}

test "totp：RFC 6238 附录 B 测试向量（SHA1/SHA256/SHA512）" {
    // 参考密钥：ASCII "12345678901234567890"（SHA1）等（RFC 6238 附录 B）
    const cases = [_]struct { unix: i64, sha1: u32 }{
        .{ .unix = 59, .sha1 = 287082 },
        .{ .unix = 1111111109, .sha1 = 81804 },
        .{ .unix = 1111111111, .sha1 = 50471 },
        .{ .unix = 1234567890, .sha1 = 5924 },
        .{ .unix = 2000000000, .sha1 = 279037 },
        .{ .unix = 20000000000, .sha1 = 353130 },
    };

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    // RFC 6238 附录 B：SHA1 用 20 字节密钥（ASCII "12345678901234567890"）
    const secret20 = try encodeBase32(a, "12345678901234567890");

    for (cases) |c| {
        const got = try totp(secret20, c.unix, 30, 6, .sha1);
        try testing.expectEqual(c.sha1, got);
    }
}

test "totp：RFC 6238 SHA256 / SHA512 向量（8 位）" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const secret32 = try encodeBase32(a, "12345678901234567890123456789012");
    const secret64 = try encodeBase32(a, "1234567890123456789012345678901234567890123456789012345678901234");

    try testing.expectEqual(@as(u32, 46119246), try totp(secret32, 59, 30, 8, .sha256));
    try testing.expectEqual(@as(u32, 90693936), try totp(secret64, 59, 30, 8, .sha512));
    try testing.expectEqual(@as(u32, 68084774), try totp(secret32, 1111111109, 30, 8, .sha256));
    try testing.expectEqual(@as(u32, 25091201), try totp(secret64, 1111111109, 30, 8, .sha512));
    try testing.expectEqual(@as(u32, 67062674), try totp(secret32, 1111111111, 30, 8, .sha256));
    try testing.expectEqual(@as(u32, 99943326), try totp(secret64, 1111111111, 30, 8, .sha512));
}

test "totp：6 位动态码 + ±1 时间窗校验 + 格式错误拒绝" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const secret = try encodeBase32(a, "12345678901234567890");
    const now: i64 = 1_700_000_000;
    const code = try totp(secret, now, 30, 6, .sha1);
    var buf: [16]u8 = undefined;
    const text = try formatCode(&buf, code, 6);

    try testing.expect(verify(secret, text, now, 30, 6, 1, .sha1));
    // 同一时间窗内（±29 秒）也接受
    try testing.expect(verify(secret, text, now + 29, 30, 6, 1, .sha1));
    // 超出 ±1 步（90 秒后）拒绝
    try testing.expect(!verify(secret, text, now + 90, 30, 6, 1, .sha1));
    // 错误格式 / 错误码拒绝
    try testing.expect(!verify(secret, "abcdef", now, 30, 6, 1, .sha1));
    try testing.expect(!verify(secret, "12345", now, 30, 6, 1, .sha1));
    try testing.expect(!verify(secret, "000000", now + 30 * 100, 30, 6, 1, .sha1));
    try testing.expect(!verify("!!!!", text, now, 30, 6, 1, .sha1));
}

test "totp：otpauth URI 编码 issuer / account / secret" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const uri = try otpauthUriAlloc(a, "Pek.ZTools", "alice@example.com", "GEZDGNBVGY3TQOJQ", 30, 6, .sha1);
    try testing.expect(std.mem.startsWith(u8, uri, "otpauth://totp/Pek.ZTools%3Aalice%40example.com?secret=GEZDGNBVGY3TQOJQ"));
    try testing.expect(std.mem.indexOf(u8, uri, "issuer=Pek.ZTools") != null);
    try testing.expect(std.mem.indexOf(u8, uri, "algorithm=SHA1") != null);
    try testing.expect(std.mem.indexOf(u8, uri, "digits=6") != null);
    try testing.expect(std.mem.indexOf(u8, uri, "period=30") != null);
}

test "totp：parseOtpauthUri 解析 label / issuer / 参数，错误输入拒绝" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const p = try parseOtpauthUri(a, "otpauth://totp/GitHub%3Aalice%40example.com?secret=GEZDGNBVGY3TQOJQ&issuer=GitHub&algorithm=SHA256&digits=8&period=60");
    try testing.expectEqualStrings("GitHub:alice@example.com", p.label);
    try testing.expectEqualStrings("GitHub", p.issuer);
    try testing.expectEqualStrings("alice@example.com", p.account);
    try testing.expectEqualStrings("GEZDGNBVGY3TQOJQ", p.secret);
    try testing.expectEqual(Algo.sha256, p.algorithm);
    try testing.expectEqual(@as(u8, 8), p.digits);
    try testing.expectEqual(@as(u32, 60), p.period);

    // 缺省参数 + label 自带的 issuer:account
    const q = try parseOtpauthUri(a, "otpauth://totp/ACME%3Abob?secret=gezd%20gnbv-gy3t-qojq");
    try testing.expectEqualStrings("ACME", q.issuer);
    try testing.expectEqualStrings("bob", q.account);
    try testing.expectEqualStrings("GEZDGNBVGY3TQOJQ", q.secret);
    try testing.expectEqual(Algo.sha1, q.algorithm);
    try testing.expectEqual(@as(u8, 6), q.digits);
    try testing.expectEqual(@as(u32, 30), q.period);

    try testing.expectError(error.NotTotpUri, parseOtpauthUri(a, "https://example.com"));
    try testing.expectError(error.EmptySecret, parseOtpauthUri(a, "otpauth://totp/x"));
    try testing.expectError(error.InvalidBase32, parseOtpauthUri(a, "otpauth://totp/x?secret=!!!!"));
    try testing.expectError(error.InvalidAlgorithm, parseOtpauthUri(a, "otpauth://totp/x?secret=GEZDGNBV&algorithm=MD5"));
    try testing.expectError(error.InvalidDigits, parseOtpauthUri(a, "otpauth://totp/x?secret=GEZDGNBV&digits=7"));
}

test "totp：randomSecret 生成合法 base32 且可解码" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const secret = try randomSecret(a, testing.io, 20);
    try testing.expectEqual(@as(usize, 32), secret.len);
    const raw = try decodeBase32(a, secret);
    try testing.expectEqual(@as(usize, 20), raw.len);
}
