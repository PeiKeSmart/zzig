//! 命令行参数小工具（`--key=value` 形式）。
//!
//! 为什么进公共库：`if (flagValue(arg, "id")) |v| ...` 这种解析在各项目 CLI 里各抄一份
//! （Pek.SXEngine 的 main / bench 就抄了两份），口径（必须 `--` 开头、`key` 之后必须是 `=`、
//! `--idx=3` 不命中 `id`）容易漂移，收口到一处。

const std = @import("std");

/// 取 `--<key>=<value>` 里的 value；不是该参数返回 null（区分 `--id` 与 `--idx=3`）。
pub fn flagValue(arg: []const u8, comptime key: []const u8) ?[]const u8 {
    if (arg.len > key.len + 2 and std.mem.startsWith(u8, arg, "--") and
        std.mem.startsWith(u8, arg[2..], key) and arg[2 + key.len] == '=')
    {
        return arg[2 + key.len + 1 ..];
    }
    return null;
}

/// 取 `--<key>=<value>` 解析成整数；不是该参数返回 null，不是整数返回 `error.BadFlagValue`。
pub fn flagInt(comptime T: type, arg: []const u8, comptime key: []const u8) error{BadFlagValue}!?T {
    const v = flagValue(arg, key) orelse return null;
    return std.fmt.parseInt(T, v, 10) catch error.BadFlagValue;
}

test "cli.flagValue：--key=value 精确匹配口径" {
    try std.testing.expectEqualStrings("3", flagValue("--id=3", "id").?);
    try std.testing.expectEqualStrings("a=b", flagValue("--x=a=b", "x").?); // value 里允许再出现 =
    try std.testing.expect(flagValue("--id", "id") == null); // 没有 =
    try std.testing.expect(flagValue("--idx=3", "id") == null); // key 只是前缀，不算命中
    try std.testing.expect(flagValue("-id=3", "id") == null); // 单个 -
    try std.testing.expect(flagValue("id=3", "id") == null); // 没有 --
    try std.testing.expectEqualStrings("", flagValue("--id=", "id").?); // 空值允许
}

test "cli.flagInt：整数解析与错误" {
    try std.testing.expectEqual(@as(?u32, 3), try flagInt(u32, "--id=3", "id"));
    try std.testing.expectEqual(@as(?i64, -7), try flagInt(i64, "--n=-7", "n"));
    try std.testing.expectEqual(@as(?u32, null), try flagInt(u32, "--port=7", "id"));
    try std.testing.expectError(error.BadFlagValue, flagInt(u32, "--id=x", "id"));
}
