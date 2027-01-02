//! 退出信号接入（**可移植**：Windows `SetConsoleCtrlHandler` + POSIX `sigaction`）。
//!
//! 下沉来源：`Pek.RDB\spike-zig\src\shutdown.zig`（那边是宿主参考实现，逻辑与此一致）。
//! 与 `zzig.http_server.installGracefulShutdown` / `installExitLogging` 的分工：
//! - 那两个**只在 Linux 生效**，且是「信号一到就 `stop()` / 立刻 `exit`」；
//! - 本模块是**标志位**方案：信号只负责「喊停」，**收尾永远在主循环里做**
//!   （落盘 / flush / 释放句柄 / 关连接 / 回退出码），因此 Windows 也能用。
//!
//! ## 用法
//!
//! ```zig
//! zzig.shutdown.install();
//! while (!zzig.shutdown.requested()) { ... 正常干活 ... }
//! // 退出循环后做事：flush / close / 停服务器线程 ...
//! ```
//!
//! ## 平台差异（决定处理器里能不能干活）
//!
//! - **Windows**：`SetConsoleCtrlHandler` 的回调在**另一个线程**上跑，理论上可以做真实
//!   IO；但本模块仍只置标志 —— 在别人的线程里 `fsync` 会跟主线程抢锁，得不偿失。
//!   覆盖 Ctrl+C / Ctrl+Break / 关窗口 / 注销 / 关机五类。
//! - **POSIX**：信号处理器只允许 async-signal-safe 操作，**只能置原子标志**，
//!   绝不能在里面 `flush` / `fsync` / 分配内存。
//!
//! **主循环要「可被打断」**：长 `sleep` 必须切成小段反复查 `requested()`，
//! 否则信号来了也要等睡完（见 `sleepInterruptible`）。

const std = @import("std");
const builtin = @import("builtin");
const logger = @import("logs/logger.zig");

var requested_flag: std.atomic.Value(bool) = .init(false);
var installed: bool = false;

/// 真的有「系统信号」这回事的平台。
///
/// 不能用「非 Windows 就当 POSIX」：`freestanding` / `wasm` / `uefi` 等目标也有
/// `builtin.os.tag != .windows`，但它们根本没有进程信号 —— 在那些目标上
/// `std.posix.SIG` 就是 `void`。用类型本身当判据，比手写平台白名单可靠。
const has_posix_signals = std.posix.SIG != void;

/// 是否收到过退出请求（幂等，可反复查）。
pub fn requested() bool {
    return requested_flag.load(.seq_cst);
}

/// 置位退出请求。信号处理器与测试共用这一条写入路径 ——
/// 只有一处写，才不会出现「某一类信号忘了置标志」这种漏。
pub fn request() void {
    requested_flag.store(true, .seq_cst);
}

/// 清掉退出请求（**仅供测试**与「用户取消退出」场景）。
pub fn reset() void {
    requested_flag.store(false, .seq_cst);
}

/// 安装退出信号处理器（幂等：重复调用不会重复注册）。
///
/// **注册失败不置位**：Windows 上 `SetConsoleCtrlHandler` 会返回 0 表示失败，
/// 此时保留 `installed = false`，调用方修好环境后可以重试。
/// （旧写法是「先置位再注册」，一旦失败就永远无法重试 —— 而没处理器等于强杀。）
pub fn install() void {
    if (installed) return;

    if (comptime builtin.os.tag == .windows) {
        // 返回 0 表示注册失败 —— 不该静默当成功：没有处理器就等于强杀。
        if (kernel32.SetConsoleCtrlHandler(&handleWindowsCtrl, 1) == 0) {
            logger.err("[zzig.shutdown] 注册控制台控制处理器失败（SetConsoleCtrlHandler=0）：" ++
                " Ctrl+C / 关窗口 / 关机时将直接终止进程，主循环来不及收尾（刷日志 / 关库）", .{});
            return; // 不置位，允许重试
        }
        installed = true;
        logger.info("[zzig.shutdown] 已安装退出信号处理（Windows：Ctrl+C / Ctrl+Break / 关窗口 / 注销 / 关机 → 置退出标志）", .{});
    } else if (comptime has_posix_signals) {
        const posix = std.posix;
        const act: posix.Sigaction = .{
            .handler = .{ .handler = handlePosixSignal },
            .mask = posix.sigemptyset(),
            .flags = posix.SA.RESTART,
        };
        posix.sigaction(.INT, &act, null);
        posix.sigaction(.TERM, &act, null);
        // 注意：`SIGHUP` 不接 —— 那是「终端断开」不是「该退出」，两者语义不同。
        installed = true;
        logger.info("[zzig.shutdown] 已安装退出信号处理（POSIX：SIGINT / SIGTERM → 置退出标志）", .{});
    } else {
        // freestanding / wasm / uefi 等：没有进程信号这回事，什么都不做。
        // 这些场景下「有序收尾」由宿主在关闭前自己调收尾函数。
    }
}

/// 可被打断的睡眠：把 `secs` 切成 ≤ `SLICE_MS` 的小段，每段醒来查一次退出标志。
///
/// 返回 true = 睡满（没收到退出请求）；false = 中途收到退出请求（调用方该收尾退出了）。
/// 为什么不用 `std.Io.sleep` 一次睡完：`daemon` 的 idle 重算是 300 秒，
/// 一次睡完就是「按 Ctrl+C 要等 5 分钟才退」。
pub const SLICE_MS: u64 = 250;

pub fn sleepInterruptible(io: std.Io, secs: u64) bool {
    if (secs == 0) return !requested();
    var left_ms = secs *| 1000;
    while (left_ms > 0) {
        if (requested()) return false;
        const step_ms: u64 = @min(left_ms, SLICE_MS);
        // 时长用 `Duration.fromMilliseconds`（`nanoseconds` 字段是 i96；
        // 自己乘 `ns_per_ms` 会在字面量 struct 的 peer 推断里踩整数宽度）。
        std.Io.sleep(io, std.Io.Duration.fromMilliseconds(@intCast(step_ms)), .awake) catch {};
        left_ms -= step_ms;
    }
    return !requested();
}

// ---------------------------------------------------------------- Windows

const kernel32 = struct {
    extern "kernel32" fn SetConsoleCtrlHandler(
        handler: ?*const fn (u32) callconv(.winapi) i32,
        add: i32,
    ) callconv(.winapi) i32;
};

/// 控制台控制事件代码（`wincon.h`）。
const CTRL_C: u32 = 0;
const CTRL_BREAK: u32 = 1;
const CTRL_CLOSE: u32 = 2;
const CTRL_LOGOFF: u32 = 5;
const CTRL_SHUTDOWN: u32 = 6;

fn handleWindowsCtrl(ctrl_type: u32) callconv(.winapi) i32 {
    switch (ctrl_type) {
        CTRL_C, CTRL_BREAK, CTRL_CLOSE, CTRL_LOGOFF, CTRL_SHUTDOWN => {},
        // 未知类型：不认领，交回默认处理程序
        else => return 0,
    }
    request();
    // 返回 1 = 已处理：**阻止系统直接杀进程**，给主循环一次收尾的机会。
    // 这是和 POSIX 最大的差别 —— Windows 上「认领」本身就是在争取退出时间。
    return 1;
}

// ---------------------------------------------------------------- POSIX

/// 信号处理器的参数类型 —— 不能硬写 `c_int`。
///
/// 0.17 里 `std.posix.SIG` 在 Linux 上是**枚举**，而不是整数；`Sigaction.handler` 的期望类型
/// 因此是 `*align(1) const fn (SIG__enum_1) callconv(.c) void`。硬写 `c_int` 在 Windows 上
/// 永远验不出来（那边走另一分支），**一交叉到 Linux 就报**类型不匹配。
const SigArg = if (has_posix_signals) sigArgOf(@FieldType(std.posix.Sigaction, "handler")) else c_int;

fn sigArgOf(comptime HandlerField: type) type {
    const arm: type = switch (@typeInfo(HandlerField)) {
        .@"union" => @FieldType(HandlerField, "handler"),
        else => HandlerField,
    };
    const maybe_fn: type = switch (@typeInfo(arm)) {
        .optional => |o| o.child,
        else => arm,
    };
    const fn_type: type = switch (@typeInfo(maybe_fn)) {
        .pointer => |p| p.child,
        .@"fn" => maybe_fn,
        else => @compileError("Sigaction.handler 解不出函数类型：" ++ @typeName(maybe_fn)),
    };
    return switch (@typeInfo(fn_type)) {
        // 0.17：`Fn.params` 已改成 `param_types: []const ?type`（null = 泛型/anytype）
        .@"fn" => |f| f.param_types[0] orelse c_int,
        else => @compileError("Sigaction.handler 解不出函数类型：" ++ @typeName(fn_type)),
    };
}

fn handlePosixSignal(_: SigArg) callconv(.c) void {
    // async-signal-safe：只置一个原子标志，别的一律不做。
    request();
}

// ---------------------------------------------------------------- 测试

test "退出标志：request / requested / reset 单一路径" {
    reset();
    try std.testing.expect(!requested());
    request();
    try std.testing.expect(requested());
    // 重复置位幂等
    request();
    try std.testing.expect(requested());
    reset();
    try std.testing.expect(!requested());
}

test "退出标志：信号处理器置位后主循环能看见（模拟真实退出握手）" {
    reset();
    // 直接调处理器本体（等于「信号到了」），不依赖真的发信号：
    // 发真信号在 CI / 无控制台环境下不可移植，而这里要验的是**标志链**而不是信号投递。
    if (comptime builtin.os.tag == .windows) {
        try std.testing.expectEqual(@as(i32, 1), handleWindowsCtrl(CTRL_C));
    } else if (comptime has_posix_signals) {
        handlePosixSignal(if (@typeInfo(SigArg) == .@"enum")
            @as(SigArg, @fromBackingInt(@intCast(2))) // SIGINT
        else
            2);
    } else {
        request(); // 无信号平台：只能验标志本身
    }
    try std.testing.expect(requested());
    reset();
    try std.testing.expect(!requested());
}

test "退出标志：Windows 未识别的控制事件不认领（返回 0，交回默认处理）" {
    if (comptime builtin.os.tag != .windows) return;
    reset();
    try std.testing.expectEqual(@as(i32, 0), handleWindowsCtrl(99));
    try std.testing.expect(!requested());
}

test "信号注册：install() 幂等，且本机确实注册成功" {
    reset();
    install();
    install(); // 第二次必须是无副作用的空转
    try std.testing.expect(!requested());
    if (comptime builtin.os.tag == .windows) {
        // `install()` 内部的失败只记日志（不返回错误码），所以这里直接再问一次内核：
        // 能注册成功 = extern 声明、`callconv(.winapi)` 与 BOOL 宽度都写对了。
        try std.testing.expect(kernel32.SetConsoleCtrlHandler(&handleWindowsCtrl, 1) != 0);
    }
}

test "sleepInterruptible：没请求时睡满返回 true；有请求时立刻返回 false" {
    // 用 testing.io（不碰真实时钟地跑一小段）：这里只验「早期返回」语义，
    // 时长取 0 与极小值，避免测试变慢。
    const io = std.testing.io;
    reset();
    try std.testing.expect(sleepInterruptible(io, 0));
    request();
    try std.testing.expect(!sleepInterruptible(io, 0));
    try std.testing.expect(!sleepInterruptible(io, 60)); // 有请求 → 一段都不睡，立即 false
    reset();
}
