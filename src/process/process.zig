//! 进程工具模块 - 提供外部进程执行和输出读取功能
//!
//! 设计目标：
//! 1. 跨平台：支持 Windows、Linux、macOS
//! 2. 轻量级：基于 std.process.Child 的薄包装
//! 3. 易用性：简化常见的外部命令执行场景
//! 4. 安全性：自动处理退出码和输出清理

const std = @import("std");

/// 进程执行结果
pub const ProcessResult = struct {
    stdout: []u8,
    stderr: []u8,
    exit_code: u8,
};

/// 执行外部命令并读取输出
/// 命令成功执行（退出码为 0）时返回修剪后的 stdout
/// 命令失败时返回 ProcessFailed 错误
///
/// 参数:
/// - allocator: 内存分配器
/// - io: Zig 0.17 的 `std.Io`（`std.process.run` 需要；服务里传 `init.io`，测试传 `std.testing.io`）
/// - exe: 可执行文件路径或名称
/// - args: 命令参数列表（不含 argv[0]）
///
/// 返回:
/// - 修剪后的 stdout 字符串（去除首尾空白、换行符），由调用方负责释放
/// - 失败时返回 ProcessFailed 错误
pub fn runAndReadOutput(allocator: std.mem.Allocator, io: std.Io, exe: []const u8, args: []const []const u8) ![]u8 {
    const res = try runWithResult(allocator, io, exe, args);
    defer allocator.free(res.stderr);
    defer allocator.free(res.stdout);
    if (res.exit_code != 0) return error.ProcessFailed;
    const trimmed = std.mem.trim(u8, res.stdout, " \r\n\t");
    return allocator.dupe(u8, trimmed);
}

/// 执行外部命令并获取完整结果（包括 stdout、stderr、退出码）
/// 不自动判断退出码，由调用方自行处理
///
/// 参数:
/// - allocator: 内存分配器
/// - io: Zig 0.17 的 `std.Io`
/// - exe: 可执行文件路径或名称
/// - args: 命令参数列表（不含 argv[0]）
///
/// 返回:
/// - ProcessResult 结构体，包含 stdout、stderr 和 exit_code
///   stdout 和 stderr 由调用方负责释放
pub fn runWithResult(allocator: std.mem.Allocator, io: std.Io, exe: []const u8, args: []const []const u8) !ProcessResult {
    var argv = try allocator.alloc([]const u8, 1 + args.len);
    defer allocator.free(argv);
    argv[0] = exe;
    for (args, 0..) |a, i| argv[i + 1] = a;
    // Zig 0.17：`std.process.Child.run` 已移除，改为 `std.process.run(gpa, io, options)`；
    // `argv` 是完整向量（含 argv[0]），`exe` 缺省 `.detect` 从 argv[0] 解析。
    const res = try std.process.run(allocator, io, .{ .argv = argv });
    // Zig 0.17 的 `Child.Term` 成员是小写（`.exited` / `.signal` / `.stopped` / `.unknown`），
    // 老代码写的 `.Exited` 在该版本已经不存在。
    const exit_code: u8 = switch (res.term) {
        .exited => |code| code,
        else => {
            allocator.free(res.stdout);
            allocator.free(res.stderr);
            return error.ProcessFailed;
        },
    };
    return ProcessResult{
        .stdout = res.stdout,
        .stderr = res.stderr,
        .exit_code = exit_code,
    };
}

// ============================================================================
// 运行目录（base）解析 —— 星尘（Pek.RAgent）托管契约
// ============================================================================

/// 解析服务运行目录：环境变量 `BasePath` > `fallback`（通常是 `"."`）。
///
/// 为什么这是一个「全生态契约」而不是各项目的小事：
/// 星尘拉起子服务时会注入 `BasePath=<工作目录>`（C# 与 Rust 版行为一致，见
/// `Pek.RAgent` 的 `deploy.rs` 组装 envs 与 `server.rs` 的 `BasePath`）。而 **shadow 模式**
/// 下进程的当前目录是 `../shadow/<名称>-<hash>` —— 每次升级都会换名重建。
/// 只认 cwd 的程序会把配置 / SQLite / 日志写进随时被删的影子目录，一升级数据全丢
/// （2026-12-08 在元件邦实测踩到）。
///
/// 调用方的优先级应当是：命令行 `--base`（显式）> 本函数（`BasePath`）> 默认值，
/// 所以本函数只在「没显式给 --base」时调用。
///
/// 返回值指向 `environ_map` 内部内存（或 `fallback`），调用方无需释放。
pub fn baseDir(environ_map: *const std.process.Environ.Map, fallback: []const u8) []const u8 {
    if (environ_map.get("BasePath")) |raw| {
        // 环境变量偶尔会带引号或首尾空白（Windows 尤其），去掉再判空
        const trimmed = std.mem.trim(u8, raw, " \t\"'");
        if (trimmed.len > 0) return trimmed;
    }
    return fallback;
}

// ============================================================================
// 测试用例
// ============================================================================

test "baseDir：优先取 BasePath，空白回退，无变量回退" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();

    // 没有变量 → fallback
    try std.testing.expectEqualStrings(".", baseDir(&env, "."));
    try std.testing.expectEqualStrings("/www/App", baseDir(&env, "/www/App"));

    // 正常值
    try env.put("BasePath", "/www/YunJianBang");
    try std.testing.expectEqualStrings("/www/YunJianBang", baseDir(&env, "."));

    // 带引号 / 首尾空白 → 去掉
    try env.put("BasePath", "  \"D:\\www\\App\"  ");
    try std.testing.expectEqualStrings("D:\\www\\App", baseDir(&env, "."));

    // 纯空白 → 回退（不能把空串当运行目录，否则配置会写到当前目录）
    try env.put("BasePath", "   ");
    try std.testing.expectEqualStrings(".", baseDir(&env, "."));
}

test "runAndReadOutput executes echo command" {
    const allocator = std.testing.allocator;
    const result = runAndReadOutput(allocator, std.testing.io, "echo", &.{"hello"}) catch |err| {
        // 在某些平台上 echo 可能不存在或路径不同，跳过测试
        if (err == error.FileNotFound) return;
        return err;
    };
    defer allocator.free(result);
    try std.testing.expectEqualStrings("hello", result);
}
