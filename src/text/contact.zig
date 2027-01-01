//! 联系方式类文本工具：手机号 / 邮箱校验与脱敏（账号体系通用件，从 Rust `dhrust::text` 与
//! HLZX.EIP SSO 端点口径下沉）。
//!
//! - 校验：`isMobileCn`（大陆 11 位、1 开头）、`isEmailLenient`（宽松：有 @、域名含点、无空白、总长 ≥6）；
//! - 脱敏（**对外回显/日志**用，宁可多打星）：`maskMobileAlloc`（`138****0001`）、
//!   `maskEmailAlloc`（`s***@example.com`）、`maskNameAlloc`（`张**`）。

const std = @import("std");

/// 中国大陆手机号：忽略首尾空白，11 位数字且以 `1` 开头（只判格式，不校验号段真实性）。
pub fn isMobileCn(text: []const u8) bool {
    const t = std.mem.trim(u8, text, " \t\r\n");
    if (t.len != 11 or t[0] != '1') return false;
    for (t) |ch| {
        if (!std.ascii.isDigit(ch)) return false;
    }
    return true;
}

/// 宽松邮箱校验：总长 ≥6（按字符数）、无空白、有且只有一个 `@`、本地部分非空、域名含点且不以点开头/结尾。
pub fn isEmailLenient(text: []const u8) bool {
    const t = std.mem.trim(u8, text, " \t\r\n");
    if (t.len < 6) return false;
    for (t) |ch| {
        if (std.ascii.isWhitespace(ch)) return false;
    }
    const at = std.mem.indexOfScalar(u8, t, '@') orelse return false;
    if (std.mem.indexOfScalarPos(u8, t, at + 1, '@') != null) return false;
    const user = t[0..at];
    const domain = t[at + 1 ..];
    if (user.len == 0 or domain.len == 0) return false;
    if (std.mem.indexOfScalar(u8, domain, '.') == null) return false;
    if (domain[0] == '.' or domain[domain.len - 1] == '.') return false;
    return true;
}

/// 手机号脱敏：长度 ≥7 时保留前 3 后 4（`138****0001`）；不足 7 位全星；空串回空串。
pub fn maskMobileAlloc(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    const t = std.mem.trim(u8, text, " \t\r\n");
    if (t.len == 0) return allocator.dupe(u8, "");
    if (t.len >= 7) {
        return std.fmt.allocPrint(allocator, "{s}****{s}", .{ t[0..3], t[t.len - 4 ..] });
    }
    const stars = try allocator.alloc(u8, t.len);
    @memset(stars, '*');
    return stars;
}

/// 邮箱脱敏：`sync.user@example.com` → `s***@example.com`（统一小写）；不合法回空串。
pub fn maskEmailAlloc(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    var buf: [512]u8 = undefined;
    const t0 = std.mem.trim(u8, text, " \t\r\n");
    const t = if (t0.len <= buf.len) std.ascii.lowerString(&buf, t0) else t0;
    const at = std.mem.indexOfScalar(u8, t, '@') orelse return allocator.dupe(u8, "");
    const user = t[0..at];
    const domain = t[at + 1 ..];
    if (user.len == 0 or domain.len == 0) return allocator.dupe(u8, "");
    const n = std.unicode.utf8ByteSequenceLength(user[0]) catch 1;
    const head = user[0..@min(n, user.len)];
    return std.fmt.allocPrint(allocator, "{s}***@{s}", .{ head, domain });
}

/// 姓名脱敏：只留首字（`张三丰` → `张**`）；空串回空串。
pub fn maskNameAlloc(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    const t = std.mem.trim(u8, text, " \t\r\n");
    if (t.len == 0) return allocator.dupe(u8, "");
    const n = std.unicode.utf8ByteSequenceLength(t[0]) catch 1;
    const head = t[0..@min(n, t.len)];
    return std.fmt.allocPrint(allocator, "{s}**", .{head});
}

// ———————————————— 测试 ————————————————

const testing = std.testing;

test "contact: 手机号 / 邮箱格式" {
    try testing.expect(isMobileCn("13800000001"));
    try testing.expect(isMobileCn(" 19912345678 "));
    try testing.expect(!isMobileCn("1380000000")); // 10 位
    try testing.expect(!isMobileCn("23800000001")); // 不以 1 开头
    try testing.expect(!isMobileCn("1380000000a"));
    try testing.expect(!isMobileCn(""));

    try testing.expect(isEmailLenient("a@b.cn"));
    try testing.expect(isEmailLenient("Sync.User@Example.com"));
    try testing.expect(!isEmailLenient("a@b")); // 无点
    try testing.expect(!isEmailLenient("a b@c.com")); // 空白
    try testing.expect(!isEmailLenient("@b.com"));
    try testing.expect(!isEmailLenient("a@@b.com"));
    try testing.expect(!isEmailLenient("a@.com"));
    try testing.expect(!isEmailLenient("a@b.com."));
    try testing.expect(!isEmailLenient("abc"));
}

test "contact: 脱敏" {
    const a = testing.allocator;
    {
        const m = try maskMobileAlloc(a, "13800000001");
        defer a.free(m);
        try testing.expectEqualStrings("138****0001", m);
    }
    {
        const m = try maskMobileAlloc(a, "12345");
        defer a.free(m);
        try testing.expectEqualStrings("*****", m);
    }
    {
        const m = try maskMobileAlloc(a, "  ");
        defer a.free(m);
        try testing.expectEqualStrings("", m);
    }
    {
        const m = try maskEmailAlloc(a, "Sync.User@Example.COM");
        defer a.free(m);
        try testing.expectEqualStrings("s***@example.com", m);
    }
    {
        const m = try maskEmailAlloc(a, "not-an-email");
        defer a.free(m);
        try testing.expectEqualStrings("", m);
    }
    {
        const m = try maskNameAlloc(a, "张三丰");
        defer a.free(m);
        try testing.expectEqualStrings("张**", m);
    }
    {
        const m = try maskNameAlloc(a, "Bob");
        defer a.free(m);
        try testing.expectEqualStrings("B**", m);
    }
    {
        const m = try maskNameAlloc(a, "");
        defer a.free(m);
        try testing.expectEqualStrings("", m);
    }
}
