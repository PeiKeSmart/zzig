//! 配置文件自愈（生态统一口径）：读 → 解析 → 解析不了就备份重建。
//!
//! 配置会被运维用各种编辑器改（UTF-16、带 BOM、中文引号、被截断、写到一半断电）。
//! 一旦解析不了，若只是「报错退出」，服务就永远起不来，托管进程还会反复拉起失败
//! （2026-12-08 线上就卡在 `读取配置失败（Config/YunJianBang.toml）：Unexpected`，
//! 只有一个错误名，运维无从下手）。
//!
//! 规则只有一条：**只重建损坏的文件，绝不动能解析的内容** ——
//! 备份原文件到 `<路径>.bad`（已存在则顺延 `.bad-2` / `.bad-3` …）→
//! 按内置模板原子重建 → 用模板重新解析 → 继续启动。
//!
//! 重建后业务必填项通常是空的，调用方仍应「配置就绪才运行」；区别在于那时
//! 给得出可操作的下一步（填哪个键），而不是一个死循环。
//!
//! 与 `logs/logger.zig` 的坏配置处理**语义不同**：日志是「保留上一份生效配置继续跑」，
//! 本模块是「没有可用配置，重建模板」。两者别混用。

const std = @import("std");
const fsio = @import("../file/fsio.zig");

/// 自愈发生了什么（供调用方打印给运维）。
pub const Report = struct {
    /// 触发自愈的原因（错误名，如 `InvalidToml` / `IsDir` / `FileTooBig`）。
    reason: []const u8,
    /// 原文件备份路径；**空串 = 没能备份**（读都读不出来，或备份写入失败）。
    /// 由调用方传入的 allocator 持有。
    backup: []const u8 = "",
};

pub const Options = struct {
    /// 单文件上限，防误读超大文件（默认 1 MB）。
    max_bytes: usize = 1024 * 1024,
    /// 备份后缀（默认 `.bad`）。
    backup_suffix: []const u8 = ".bad",
    /// 备份文件重名时最多顺延多少次（`.bad-2` … `.bad-100`）。
    max_backup_attempts: usize = 100,
    /// 文件不存在时是否按模板生成。
    create_on_missing: bool = true,
};

pub fn Result(comptime T: type) type {
    return struct {
        value: T,
        /// `null` = 一切正常；非空 = 本轮做过自愈。
        report: ?Report = null,
    };
}

/// 读配置并解析；文件缺失按模板生成，坏文件备份后重建。
///
/// `parse` 是调用方的解析函数（`fn (allocator, text) !T`，也可传 `anytype` 闭包）。
/// 返回的 `T` 内字符串归 `allocator` 所有；`report.backup` 同样由 `allocator` 持有。
///
/// 错误：
/// - `error.FileNotFound`：`create_on_missing = false` 且文件不存在；
/// - `error.NotAFile`：路径存在但不是普通文件（目录 / 设备），**不会删除任何东西**；
/// - 重建写盘失败：原样传出文件系统错误（此时调用方应打印检查清单后退出）。
pub fn load(
    io: std.Io,
    allocator: std.mem.Allocator,
    comptime T: type,
    path: []const u8,
    template: []const u8,
    comptime parse: anytype,
    opts: Options,
) !Result(T) {
    const a = allocator;

    const stat: ?std.Io.File.Stat = fsio.statFile(io, path) catch null;
    if (stat) |st| {
        // 目录 / 设备文件：写不进去也不该乱动，交给调用方报「路径占位」。
        if (st.kind != .file) return error.NotAFile;
    } else if (opts.create_on_missing) {
        try fsio.ensureParent(io, path);
        try fsio.writeFileAtomic(io, a, path, template);
        return .{ .value = try parse(a, template) };
    } else {
        return error.FileNotFound;
    }

    const text = fsio.readFileAlloc(io, a, path, opts.max_bytes) catch |err| {
        return heal(io, a, T, path, template, parse, null, @errorName(err), opts);
    };
    const value = parse(a, text) catch |err| {
        return heal(io, a, T, path, template, parse, text, @errorName(err), opts);
    };
    return .{ .value = value };
}

fn heal(
    io: std.Io,
    a: std.mem.Allocator,
    comptime T: type,
    path: []const u8,
    template: []const u8,
    comptime parse: anytype,
    text: ?[]const u8,
    reason: []const u8,
    opts: Options,
) !Result(T) {
    const backup = if (text) |t| backupTo(a, io, path, t, opts) else "";
    try fsio.ensureParent(io, path);
    try fsio.writeFileAtomic(io, a, path, template);
    return .{
        .value = try parse(a, template),
        .report = .{ .reason = reason, .backup = backup },
    };
}

/// 把坏内容另存为 `<path>.bad`（重名顺延 `.bad-2` …），返回备份路径；失败返回空串。
///
/// 不用时间戳：Zig 0.17 移除了 `std.time.timestamp()`，而序号已足够且不依赖时钟。
fn backupTo(
    a: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    text: []const u8,
    opts: Options,
) []const u8 {
    var i: usize = 0;
    while (i < opts.max_backup_attempts) : (i += 1) {
        const rel = if (i == 0)
            std.fmt.allocPrint(a, "{s}{s}", .{ path, opts.backup_suffix }) catch return ""
        else
            std.fmt.allocPrint(a, "{s}{s}-{d}", .{ path, opts.backup_suffix, i + 1 }) catch return "";
        if (fsio.exists(io, rel)) {
            a.free(rel);
            continue;
        }
        fsio.writeFileAtomic(io, a, rel, text) catch {
            a.free(rel);
            return "";
        };
        return rel;
    }
    return "";
}

// ============ 测试 ============

const testing = std.testing;

/// 测试用极简解析：只认 `k = v` 一行；引号必须成对闭合（用来模拟坏 TOML）。
const Toy = struct { k: []const u8 };

fn parseToy(a: std.mem.Allocator, text: []const u8) !Toy {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const t = std.mem.trim(u8, line, " \t\r");
        if (t.len == 0 or t[0] == '#') continue;
        const eq = std.mem.indexOfScalar(u8, t, '=') orelse return error.InvalidToml;
        const k = std.mem.trim(u8, t[0..eq], " \t");
        var v = std.mem.trim(u8, t[eq + 1 ..], " \t");
        if (v.len >= 1 and v[0] == '"') {
            if (v.len < 2 or v[v.len - 1] != '"') return error.InvalidToml;
            v = v[1 .. v.len - 1];
        }
        if (k.len == 0 or v.len == 0) return error.InvalidToml;
        return .{ .k = try a.dupe(u8, k) };
    }
    return error.InvalidToml;
}

fn tmpPath(a: std.mem.Allocator, dir: *std.testing.TmpDir, io: std.Io, name: []const u8) ![]u8 {
    const base = try dir.dir.realPathFileAlloc(io, ".", a);
    defer a.free(base);
    return std.fs.path.join(a, &.{ base, name });
}

test "selfheal：文件缺失按模板生成" {
    const io = std.testing.io;
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const path = try tmpPath(a, &dir, io, "a/c.toml");
    const r = try load(io, a, Toy, path, "k = v\n", parseToy, .{});
    try testing.expectEqualStrings("k", r.value.k);
    try testing.expect(r.report == null);
    try testing.expect(fsio.exists(io, path));
}

test "selfheal：坏内容备份为 .bad 并重建，重名顺延 .bad-2" {
    const io = std.testing.io;
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const path = try tmpPath(a, &dir, io, "c.toml");
    const bad = "k = \"未闭合\n";
    try fsio.writeFile(io, path, bad);

    const r1 = try load(io, a, Toy, path, "k = v\n", parseToy, .{});
    try testing.expectEqualStrings("k", r1.value.k);
    try testing.expect(r1.report != null);
    try testing.expectEqualStrings("InvalidToml", r1.report.?.reason);
    try testing.expectEqualStrings("c.toml.bad", std.fs.path.basename(r1.report.?.backup));
    try testing.expectEqualStrings(bad, try fsio.readFileAlloc(io, a, r1.report.?.backup, 4096));
    // 主配置已被重建
    try testing.expectEqualStrings("k = v\n", try fsio.readFileAlloc(io, a, path, 4096));

    // 再坏一次 → `.bad` 已存在，顺延到 `.bad-2`
    try fsio.writeFile(io, path, bad);
    const r2 = try load(io, a, Toy, path, "k = v\n", parseToy, .{});
    try testing.expectEqualStrings("c.toml.bad-2", std.fs.path.basename(r2.report.?.backup));
    // 第一份备份没被覆盖
    try testing.expectEqualStrings(bad, try fsio.readFileAlloc(io, a, r1.report.?.backup, 4096));
}

test "selfheal：路径是目录 → NotAFile，不删不动" {
    const io = std.testing.io;
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const path = try tmpPath(a, &dir, io, "asdir");
    try fsio.makePath(io, path);

    try testing.expectError(error.NotAFile, load(io, a, Toy, path, "k = v\n", parseToy, .{}));
    try testing.expect(fsio.exists(io, path)); // 目录还在
}

test "selfheal：create_on_missing = false 时缺失报 FileNotFound" {
    const io = std.testing.io;
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const path = try tmpPath(a, &dir, io, "none.toml");
    try testing.expectError(
        error.FileNotFound,
        load(io, a, Toy, path, "k = v\n", parseToy, .{ .create_on_missing = false }),
    );
}
