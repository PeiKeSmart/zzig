//! PKCE（RFC 7636）与登录随机串：OAuth2 / OIDC 授权码流程的通用件。
//!
//! 为什么下沉到 zzig：川流云（HLZX.EIP）SSO、开放平台门户、云建帮社区……
//! 每个 RP 都要同一套 `code_verifier` / `code_challenge(S256)` / `state` / `nonce`。
//! 各项目复制一份必然漂成「这家用 plain、那家挑战算错」——而这类错误只在
//! 真实登录那一刻才暴露。**只支持 S256**：`plain` 等于把 verifier 摆在授权请求里，
//! PKCE 就白做了。
//!
//! 随机源统一从 `std.Io` 取（0.17 起 `std.crypto.random` 已移除）；
//! 调用方把自己的 `io` 传进来即可，本模块不持有任何全局状态。

const std = @import("std");

/// RFC 7636 §4.1：`code_verifier` 长度 43~128。
pub const min_verifier_len: usize = 43;
pub const max_verifier_len: usize = 128;

/// 64 个 URL 安全字符（`unreserved` 子集，完全符合 RFC 7636 的取值要求）。
const alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";

/// 生成 URL 安全的随机串（`[A-Za-z0-9-_]`），长度被夹到 43~128。
///
/// `state` / `nonce` 用同一个函数也就跟着合规了。
pub fn randomUrlSafe(allocator: std.mem.Allocator, io: std.Io, n: usize) ![]u8 {
    const len = @min(@max(n, min_verifier_len), max_verifier_len);
    const out = try allocator.alloc(u8, len);
    errdefer allocator.free(out);

    // 64 个字符：256 % 64 == 0，直接用低 6 位取模**无偏**。
    var i: usize = 0;
    while (i < len) : (i += 1) {
        var b: [1]u8 = undefined;
        io.random(&b);
        out[i] = alphabet[@as(usize, b[0] & 63)];
    }
    return out;
}

/// 十六进制随机串（诊断 ID / cookie 名后缀等）。
pub fn randomHex(allocator: std.mem.Allocator, io: std.Io, n: usize) ![]u8 {
    const raw = try allocator.alloc(u8, n);
    defer allocator.free(raw);
    io.random(raw);

    const out = try allocator.alloc(u8, n * 2);
    const hex = "0123456789abcdef";
    for (raw, 0..) |b, i| {
        out[i * 2] = hex[b >> 4];
        out[i * 2 + 1] = hex[b & 0x0f];
    }
    return out;
}

/// `code_challenge = BASE64URL-NOPAD(SHA256(verifier))`。
pub fn challengeS256(allocator: std.mem.Allocator, verifier: []const u8) ![]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(verifier, &digest, .{});

    const encoder = std.base64.url_safe_no_pad.Encoder;
    const out = try allocator.alloc(u8, encoder.calcSize(digest.len));
    _ = encoder.encode(out, &digest);
    return out;
}

/// 校验 `challenge` 是否等于 S256(verifier)。恒定时间比较，避免时序侧信道。
pub fn verifyS256(allocator: std.mem.Allocator, verifier: []const u8, challenge: []const u8) bool {
    const expected = challengeS256(allocator, verifier) catch return false;
    defer allocator.free(expected);
    return eqlConstantTime(expected, challenge);
}

/// 恒定时间字符串相等（长度不等直接 false；长度相等时比较全部字节）。
pub fn eqlConstantTime(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    var diff: u8 = 0;
    for (a, b) |x, y| diff |= x ^ y;
    return diff == 0;
}

test "challengeS256 命中 RFC 7636 附录 B 向量" {
    const a = std.testing.allocator;
    const out = try challengeS256(a, "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk");
    defer a.free(out);
    try std.testing.expectEqualStrings("E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM", out);
}

test "verifyS256 对与错都能判出来" {
    const a = std.testing.allocator;
    const v = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk";
    const ch = try challengeS256(a, v);
    defer a.free(ch);
    try std.testing.expect(verifyS256(a, v, ch));
    try std.testing.expect(!verifyS256(a, "another-verifier-xxxxxxxxxxxxxxxxxxxxxxxxxxx", ch));
}

test "randomUrlSafe 夹在 43~128 且只含 URL 安全字符" {
    const a = std.testing.allocator;
    var threaded = std.Io.Threaded.init(a, .{});
    const io = threaded.io();

    const short = try randomUrlSafe(a, io, 10);
    defer a.free(short);
    try std.testing.expectEqual(@as(usize, 43), short.len);

    const long = try randomUrlSafe(a, io, 999);
    defer a.free(long);
    try std.testing.expectEqual(@as(usize, 128), long.len);

    for (long) |c| {
        const ok = (c >= 'A' and c <= 'Z') or (c >= 'a' and c <= 'z') or
            (c >= '0' and c <= '9') or c == '-' or c == '_';
        try std.testing.expect(ok);
    }
}

test "randomUrlSafe 两次结果不同" {
    const a = std.testing.allocator;
    var threaded = std.Io.Threaded.init(a, .{});
    const io = threaded.io();
    const x = try randomUrlSafe(a, io, 43);
    defer a.free(x);
    const y = try randomUrlSafe(a, io, 43);
    defer a.free(y);
    try std.testing.expect(!std.mem.eql(u8, x, y));
}
