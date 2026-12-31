//! 主机:端口 解析（`127.0.0.1:7301`、`[::1]:7302`）→ HostPort / IpAddress。
//!
//! 为什么进公共库：各项目 CLI / 配置都自己 split `:` 一遍（Pek.SXEngine 的 node / bench
//! 就各写了一份），IPv6 方括号与「取最后一个冒号」的口径容易不一致。

const std = @import("std");

pub const HostPort = struct {
    host: []const u8,
    port: u16,
};

pub const ParseError = error{
    MissingPort,
    BadPort,
};

/// 按**最后一个**冒号切分 host / port（host 的 IPv6 方括号会去掉）。
pub fn parse(text: []const u8) ParseError!HostPort {
    const colon = std.mem.lastIndexOfScalar(u8, text, ':') orelse return error.MissingPort;
    var host = text[0..colon];
    const port_text = text[colon + 1 ..];
    if (host.len >= 2 and host[0] == '[' and host[host.len - 1] == ']') {
        host = host[1 .. host.len - 1];
    }
    if (host.len == 0) return error.MissingPort;
    const port = std.fmt.parseInt(u16, port_text, 10) catch return error.BadPort;
    return .{ .host = host, .port = port };
}

/// `host:port` → `std.Io.net.IpAddress`（给 listen / connect 直接用）
pub fn toIpAddress(text: []const u8) !std.Io.net.IpAddress {
    const hp = try parse(text);
    return std.Io.net.IpAddress.parse(hp.host, hp.port);
}

test "net.hostport：IPv4 / IPv6 / 非法输入" {
    {
        const hp = try parse("127.0.0.1:7301");
        try std.testing.expectEqualStrings("127.0.0.1", hp.host);
        try std.testing.expectEqual(@as(u16, 7301), hp.port);
    }
    {
        const hp = try parse("[::1]:7302");
        try std.testing.expectEqualStrings("::1", hp.host);
        try std.testing.expectEqual(@as(u16, 7302), hp.port);
    }
    try std.testing.expectError(error.MissingPort, parse("127.0.0.1"));
    try std.testing.expectError(error.MissingPort, parse(":7301"));
    try std.testing.expectError(error.BadPort, parse("127.0.0.1:x"));
    try std.testing.expectError(error.BadPort, parse("127.0.0.1:99999"));

    const a4 = try toIpAddress("127.0.0.1:7301");
    try std.testing.expectEqual(@as(u16, 7301), a4.getPort());
    const a6 = try toIpAddress("[::1]:7302");
    try std.testing.expectEqual(@as(u16, 7302), a6.getPort());
}
