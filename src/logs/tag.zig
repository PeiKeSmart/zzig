//! 带固定前缀的日志门面（**前缀的唯一真相源**）。
//!
//! 为什么进框架：`"[hailinxcom] ..."` 这类字面量在每个站点里都散落上百处
//! （本站 22 个文件 120 处），换项目名 / 换前缀就得全仓扫一遍，还容易漏。
//! 现在前缀只在 `Tagged(TAG)` 的 comptime 参数写一次，业务侧调用 `log.info(...)`。
//!
//! ```zig
//! // 项目侧（src/log_tag.zig）：
//! const zzig = @import("zzig");
//! pub const TAG = "[hailinxcom]";
//! const Inner = zzig.log_tag.Tagged(TAG);
//! pub const debug = Inner.debug;   // …info / warn / err / fatal
//! ```
//!
//! 约定：
//! - `tag` 必须形如 `"[name]"`（带方括号、不含空格）—— 不合规**编译期**报错，不会拖到运行期；
//! - 消息本身**不要再手写前缀**，否则会出现两个前缀；
//! - 需要「把前缀当参数传」的 API（`zzig.config.hot` 的 `log_tag`、`zzig.web.assets` 的 `log_tag`）
//!   直接传 `TAG`；
//! - 前缀拼接走 `std.fmt.comptimePrint`，**运行时零开销**（字符串在编译期就定位好）。

const std = @import("std");
const Logger = @import("logger.zig");

pub fn Tagged(comptime tag: []const u8) type {
    if (tag.len < 3 or tag[0] != '[' or tag[tag.len - 1] != ']' or std.mem.indexOfScalar(u8, tag, ' ') != null) {
        @compileError("日志前缀必须形如 \"[name]\"（带方括号、不含空格）：" ++ tag);
    }
    return struct {
        /// 进程日志前缀（含方括号）。星尘多子服务共用一个日志目录时靠它区分来源。
        pub const TAG = tag;

        /// 把业务消息拼成「前缀 + 空格 + 消息」（编译期完成）。
        fn full(comptime fmt: []const u8) []const u8 {
            return std.fmt.comptimePrint("{s} {s}", .{ TAG, fmt });
        }

        pub fn debug(comptime fmt: []const u8, args: anytype) void {
            Logger.debug(full(fmt), args);
        }

        pub fn info(comptime fmt: []const u8, args: anytype) void {
            Logger.info(full(fmt), args);
        }

        pub fn warn(comptime fmt: []const u8, args: anytype) void {
            Logger.warn(full(fmt), args);
        }

        pub fn err(comptime fmt: []const u8, args: anytype) void {
            Logger.err(full(fmt), args);
        }

        pub fn fatal(comptime fmt: []const u8, args: anytype) void {
            Logger.fatal(full(fmt), args);
        }
    };
}

test "zzig.log_tag：前缀形状固定、拼接结果正确（运行时零分配）" {
    const Log = Tagged("[demo]");
    try std.testing.expectEqualStrings("[demo]", Log.TAG);
    try std.testing.expectEqualStrings("[demo] 你好", Log.full("你好"));
    // 带格式化参数也只是编译期拼接前缀 + 运行期一次格式化，不额外分配
    try std.testing.expectEqualStrings("[demo] n={d}", Log.full("n={d}"));
}
