//! macOS / BSD 目标下的**语义检查**（不产出机器码，只让 Zig 做完整类型与 comptime 分析）。
//!
//! 为什么单独写一个：本站开发在 Windows、部署在 Linux，无法直接跑 macOS，
//! 但 `server.zig` 的 `sendFileBsd` 分支必须保证能编过 —— 这里把它的关键要素
//! （extern 声明、`std.posix.errno` 分支、`poll` 等待）单独拿出来，
//! 用 `zig build-obj -target aarch64-macos -fno-emit-bin` 检查一遍。
//!
//! 运行方式（在 zzig 仓库根）：
//!   zig build-obj artifacts/macos_check.zig -target aarch64-macos -fno-emit-bin
//!   zig build-obj artifacts/macos_check.zig -target x86_64-macos  -fno-emit-bin

const std = @import("std");

/// 与 `src/http/server.zig` 里的声明保持一致（BSD 签名：len 是 in/out）。
extern "c" fn sendfile(
    fd: c_int,
    s: c_int,
    offset: i64,
    len: *i64,
    hdtr: ?*anyopaque,
    flags: c_int,
) c_int;

pub fn main() void {
    var want: i64 = 1 << 20;
    const rc = sendfile(0, 1, 0, &want, null, 0);
    switch (std.posix.errno(@as(isize, rc))) {
        .AGAIN => {
            // 与 server.zig 同款：等可写再继续，绝不忙等
            var fds = [1]std.posix.pollfd{.{ .fd = 1, .events = std.posix.POLL.OUT, .revents = 0 }};
            _ = std.posix.poll(&fds, 30_000) catch {};
        },
        .INTR => {},
        .PIPE, .CONNRESET => {},
        else => |e| std.mem.doNotOptimizeAway(@tagName(e)),
    }
    std.mem.doNotOptimizeAway(want);
}
