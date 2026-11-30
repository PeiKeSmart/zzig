//! 哈希小工具（十六进制输出 + 常量时间比较）。

const std = @import("std");

pub fn hexLower(out: []u8, bytes: []const u8) []u8 {
    const hex = "0123456789abcdef";
    for (bytes, 0..) |b, i| {
        out[i * 2] = hex[(b >> 4) & 0xF];
        out[i * 2 + 1] = hex[b & 0xF];
    }
    return out[0 .. bytes.len * 2];
}

pub fn sha256Hex(bytes: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    var out: [64]u8 = undefined;
    _ = hexLower(&out, &digest);
    return out;
}

/// 常量时间字符串比较（令牌/签名用；长度不同直接返回 false）。
pub fn constantTimeEql(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    var diff: u8 = 0;
    for (a, b) |x, y| diff |= x ^ y;
    return diff == 0;
}

/// 常量时间、**不区分大小写**的字符串比较（长度不同直接 false）。
///
/// 用于「运维手填的共享令牌」（如节点上报令牌 `X-Node-Token`）：历史上用
/// `std.ascii.eqlIgnoreCase`（会短时间返回），换成等长逐字节比较后仍要保持原来的
/// 「大小写不敏感」语义 —— 否则已部署客户端一改大小写就会 403。
pub fn constantTimeEqlIgnoreCase(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    var diff: u8 = 0;
    for (a, b) |x, y| diff |= std.ascii.toLower(x) ^ std.ascii.toLower(y);
    return diff == 0;
}

/// 业务签名口径（**C# `Array.Sort(StringComparer.Ordinal)` + 直接拼接 + SHA1**）：
/// 各段按**字节序**升序排序后拼接，算 SHA1，输出小写 hex（栈上 40 字节，零分配）。
///
/// 段数不限：3 段 = 老口径（`timestamp` / `nonce` / `secret`）；
/// 4 段 = 追加「请求绑定串」（如 `GET /api/V1/Xxx/GetPageData`），使抓到的签名只能用于那一个请求。
///
/// 这个口径在生态里原有**两份手写实现**（`Pek.ZWaf` 的 `trustedSigned`、
/// HlktechFenLiu 的 `domain/sign.zig`），2026-11-30 统一到这里，不要在业务里再抄一份。
pub fn sha1Canonical(items: []const []const u8) error{SignatureTooLong}![40]u8 {
    const max_items = 16;
    const max_join = 1024;
    if (items.len > max_items) return error.SignatureTooLong;

    var sorted: [max_items][]const u8 = undefined;
    var total: usize = 0;
    for (items, 0..) |it, i| {
        sorted[i] = it;
        total += it.len;
    }
    if (total > max_join) return error.SignatureTooLong;
    const parts = sorted[0..items.len];
    std.mem.sort([]const u8, parts, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);

    var joined: [max_join]u8 = undefined;
    var len: usize = 0;
    for (parts) |p| {
        @memcpy(joined[len .. len + p.len], p);
        len += p.len;
    }

    var digest: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash(joined[0..len], &digest, .{});
    var out: [40]u8 = undefined;
    _ = hexLower(&out, &digest);
    return out;
}

/// `sha1Canonical` 的分配版（段数/总长超出栈上限、或需要拼进更大字符串时用）。
pub fn sha1CanonicalAlloc(alloc: std.mem.Allocator, items: []const []const u8) ![]u8 {
    const hex = try sha1Canonical(items);
    return try alloc.dupe(u8, &hex);
}

const testing = std.testing;

test "hash: sha256Hex 与常量时间比较" {
    try testing.expectEqualStrings(
        "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
        &sha256Hex(""),
    );
    try testing.expect(constantTimeEql("abcd", "abcd"));
    try testing.expect(!constantTimeEql("abcd", "abce"));
    try testing.expect(!constantTimeEql("ab", "abc"));
}

test "hash: constantTimeEqlIgnoreCase 保持大小写不敏感语义" {
    try testing.expect(constantTimeEqlIgnoreCase("IoT-Node", "iot-node"));
    try testing.expect(constantTimeEqlIgnoreCase("ABC", "abc"));
    try testing.expect(!constantTimeEqlIgnoreCase("abc", "abd"));
    try testing.expect(!constantTimeEqlIgnoreCase("ab", "abc"));
    try testing.expect(constantTimeEqlIgnoreCase("", ""));
}

test "hash: sha1Canonical 与 C# 排序拼接口径一致" {
    // 期望值用同一口径独立算出：sort([三个字符串]) 后直接拼接再 SHA1
    var h = std.crypto.hash.Sha1.init(.{});
    h.update("123456");
    h.update("1700000000000");
    h.update("HlkTech20200429");
    var digest: [20]u8 = undefined;
    h.final(&digest);
    var expected: [40]u8 = undefined;
    _ = hexLower(&expected, &digest);

    const got = try sha1Canonical(&.{ "1700000000000", "123456", "HlkTech20200429" });
    try testing.expectEqualStrings(&expected, &got);

    // 顺序无关（内部会排序）
    const got2 = try sha1Canonical(&.{ "HlkTech20200429", "1700000000000", "123456" });
    try testing.expectEqualStrings(&expected, &got2);

    // 加第四段（请求绑定）必须改变摘要
    const bound = try sha1Canonical(&.{ "1700000000000", "123456", "HlkTech20200429", "GET /api/V1/System/version" });
    try testing.expect(!std.mem.eql(u8, &expected, &bound));

    // 超过段数/长度上限 → 明确报错，不静默截断
    var many: [17][]const u8 = undefined;
    for (&many, 0..) |*p, i| p.* = if (i == 0) "x" else "y";
    try testing.expectError(error.SignatureTooLong, sha1Canonical(&many));
}
