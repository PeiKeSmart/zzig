//! 显式传入 `std.Io` 的文件系统工具。
//!
//! 为什么单列：`zzig.compat` 的 Dir/File 走进程级 `currentIo()`，跨线程使用会 panic；
//! 服务端/多线程项目需要把 io 作为显式参数传递，这一层就是那些重复代码的收口。

const std = @import("std");

pub fn cwd() std.Io.Dir {
    return std.Io.Dir.cwd();
}

/// 0.17 的 `readStreaming` 用 `error.EndOfStream` 表示 EOF（不是返回 0）。
pub fn readChunk(io: std.Io, file: std.Io.File, buf: []u8) !usize {
    return file.readStreaming(io, &.{buf}) catch |e| switch (e) {
        error.EndOfStream => 0,
        else => return e,
    };
}

pub fn readFileAlloc(io: std.Io, allocator: std.mem.Allocator, path: []const u8, max_bytes: usize) ![]u8 {
    var file = try cwd().openFile(io, path, .{});
    defer file.close(io);

    if (file.length(io)) |len| {
        if (len > max_bytes) return error.FileTooBig;

        // ★ `len == 0` **不能**直接返回空切片：`/proc`、`/sys` 这类伪文件的 `st_size` 恒为 0，
        //   但读出来的内容并不空。2026-12-09 实测（WSL）：
        //   `stat -c %s /proc/self/stat` = 0、`/proc/self/io` = 0、`/proc/uptime` = 0。
        //   以前这里按 size 分配 0 字节 → 返回空切片 → 后台「服务状态」卡的 CPU/内存/运行时长
        //   在 Linux 上恒为 0（Windows 走 Win32 API，所以本地开发看不出来）。
        //   现在长度未知或为 0 一律退化成按块读，真·空文件多一次读到 EOF，代价可忽略。
        if (len > 0) {
            const buf = try allocator.alloc(u8, @intCast(len));
            errdefer allocator.free(buf);

            var read: usize = 0;
            while (read < buf.len) {
                const n = try readChunk(io, file, buf[read..]);
                if (n == 0) break;
                read += n;
            }
            return buf[0..read];
        }
    } else |_| {}

    // 拿不到长度（伪文件 st_size=0 / 某些挂载对 stat 返回非常规 errno）：
    // 退化成「按块读到上限」，至少不会因为一个 stat 就把整份配置判死。
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(allocator);
    var chunk: [8192]u8 = undefined;
    while (true) {
        const n = try readChunk(io, file, &chunk);
        if (n == 0) break;
        if (list.items.len + n > max_bytes) return error.FileTooBig;
        try list.appendSlice(allocator, chunk[0..n]);
    }
    return list.toOwnedSlice(allocator);
}

pub fn writeFile(io: std.Io, path: []const u8, bytes: []const u8) !void {
    var file = try cwd().createFile(io, path, .{});
    defer file.close(io);
    try file.writeStreamingAll(io, bytes);
}

/// 原子写：先写 `<path>.tmp`，再替换目标（Windows 上先删目标再改名）。
/// 失败时清掉 `.tmp`，不把半成品留在用户目录里。
pub fn writeFileAtomic(io: std.Io, allocator: std.mem.Allocator, path: []const u8, bytes: []const u8) !void {
    const tmp = try std.fmt.allocPrint(allocator, "{s}.tmp", .{path});
    defer allocator.free(tmp);
    errdefer cwd().deleteFile(io, tmp) catch {};
    try writeFile(io, tmp, bytes);
    try replaceFile(io, tmp, path);
}

/// 原子写 + **落盘（fsync）**：写 `<path>.tmp` → `sync` → 替换目标。
/// 用于崩溃后必须保住的元数据（如 Raft 硬状态 term/voted_for、WAL 检查点）；
/// 普通配置写仍用 `writeFileAtomic`（不付 fsync 开销）。
pub fn writeFileDurable(io: std.Io, allocator: std.mem.Allocator, path: []const u8, bytes: []const u8) !void {
    const tmp = try std.fmt.allocPrint(allocator, "{s}.tmp", .{path});
    defer allocator.free(tmp);
    errdefer cwd().deleteFile(io, tmp) catch {};
    var file = try cwd().createFile(io, tmp, .{});
    defer file.close(io);
    try file.writeStreamingAll(io, bytes);
    try file.sync(io);
    try replaceFile(io, tmp, path);
}

/// 递归建目录（等价 `Dir.createDirPath`，但**不依赖 statx**）。
///
/// ★ 为什么不用 `std.Io.Dir.createDirPath`：
///   Zig 0.17 的 `createDirPath` 在遇到 `PathAlreadyExists` 时会调用 `filePathKind`
///   判断是不是目录；Linux 上该判断走 `statx`。内核 < 4.11（CentOS 7 / 3.10 等）
///   没有 `statx` → `ENOSYS` → Zig 映射成 `error.Unexpected`，表现为
///   「加载日志配置 Config/logger.toml 失败（Unexpected）」「加载配置失败（...）：Unexpected」。
///   这里在已存在时改用 `openDir`（openat + O_DIRECTORY，老内核也有）验证是目录，语义不变。
pub fn makePath(io: std.Io, path: []const u8) !void {
    const dir = cwd();
    var it = std.fs.path.componentIterator(path);
    var component = it.last() orelse return error.BadPathName;
    while (true) {
        dir.createDir(io, component.path, .default_dir) catch |err| switch (err) {
            error.PathAlreadyExists => {
                var d = dir.openDir(io, component.path, .{}) catch |open_err| switch (open_err) {
                    error.NotDir => return error.NotDir,
                    else => return open_err,
                };
                d.close(io);
            },
            error.FileNotFound => {
                component = it.previous() orelse return err;
                continue;
            },
            else => return err,
        };
        component = it.next() orelse return;
    }
}

pub fn ensureParent(io: std.Io, path: []const u8) !void {
    if (std.fs.path.dirname(path)) |dir| {
        if (dir.len > 0) try makePath(io, dir);
    }
}

pub fn deleteFile(io: std.Io, path: []const u8) !void {
    try cwd().deleteFile(io, path);
}

pub fn rename(io: std.Io, from: []const u8, to: []const u8) !void {
    try std.Io.Dir.rename(cwd(), from, cwd(), to, io);
}

pub fn replaceFile(io: std.Io, from: []const u8, to: []const u8) !void {
    try ensureParent(io, to);
    cwd().deleteFile(io, to) catch |e| switch (e) {
        error.FileNotFound => {},
        else => return e,
    };
    try rename(io, from, to);
}

pub fn statFile(io: std.Io, path: []const u8) !std.Io.File.Stat {
    return cwd().statFile(io, path, .{});
}

pub fn exists(io: std.Io, path: []const u8) bool {
    _ = statFile(io, path) catch return false;
    return true;
}

pub fn openDirIterable(io: std.Io, path: []const u8) !std.Io.Dir {
    return cwd().openDir(io, path, .{ .iterate = true });
}

/// 解析为绝对路径（不要求目标已存在）。
pub fn absolutePath(io: std.Io, allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    if (std.fs.path.isAbsolute(path)) return allocator.dupe(u8, path);

    const cwd_abs = try cwd().realPathFileAlloc(io, ".", allocator);
    defer allocator.free(cwd_abs);
    return std.fs.path.resolve(allocator, &.{ cwd_abs, path });
}

test "fsio.readFileAlloc：st_size 为 0 的伪文件也要读到内容（Linux /proc）" {
    // 2026-12-09：`/proc/self/stat`、`/proc/self/io`、`/proc/uptime` 的 `st_size` 恒为 0
    // （WSL 实测 `stat -c %s` 全为 0）。旧实现按 size 分配 0 字节 → 返回空切片，
    // 导致后台「服务状态」卡在 Linux 上 CPU/内存/运行时长恒为 0。此用例守住这个行为。
    if (comptime @import("builtin").os.tag != .linux) return error.SkipZigTest;

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const allocator = arena_state.allocator();

    const stat = try readFileAlloc(std.testing.io, allocator, "/proc/self/stat", 4096);
    try std.testing.expect(stat.len > 0);
    try std.testing.expect(std.mem.indexOfScalar(u8, stat, ')') != null);

    const up = try readFileAlloc(std.testing.io, allocator, "/proc/uptime", 128);
    try std.testing.expect(up.len > 0);

    // 真·空文件仍应返回空（不能因为上面的改动把「读不到就报错」变成「读不到就乱返回」）
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_abs = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    const empty_abs = try std.fs.path.join(allocator, &.{ dir_abs, "empty.txt" });
    try writeFile(std.testing.io, empty_abs, "");
    const empty = try readFileAlloc(std.testing.io, allocator, empty_abs, 1024);
    try std.testing.expectEqual(@as(usize, 0), empty.len);
}

test "fsio.makePath：目录已存在/普通文件占位都不走 statx" {
    // 旧内核（CentOS 7 / 3.10）没有 statx；std 的 createDirPath 在目录已存在时
    // 会调 filePathKind(statx) → ENOSYS → error.Unexpected。这里覆盖两条路径：
    // 重复创建已存在目录必须成功；路径被普通文件占用必须报 NotDir。
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(base);
    const nested = try std.fs.path.join(std.testing.allocator, &.{ base, "a", "b" });
    defer std.testing.allocator.free(nested);

    try makePath(std.testing.io, nested);
    try makePath(std.testing.io, nested); // 已存在：PathAlreadyExists → openDir 验证
    try std.testing.expect(exists(std.testing.io, nested));

    const occupied = try std.fs.path.join(std.testing.allocator, &.{ base, "a", "file" });
    defer std.testing.allocator.free(occupied);
    try writeFile(std.testing.io, occupied, "x");
    try std.testing.expectError(error.NotDir, makePath(std.testing.io, occupied));
}

test "fsio.writeFileDurable：原子替换后内容正确、不留 .tmp" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const allocator = std.testing.allocator;
    const base = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(base);
    const path = try std.fs.path.join(allocator, &.{ base, "meta.bin" });
    defer allocator.free(path);

    // 首次写
    try writeFileDurable(std.testing.io, allocator, path, "v1");
    const got1 = try readFileAlloc(std.testing.io, allocator, path, 1024);
    defer allocator.free(got1);
    try std.testing.expectEqualStrings("v1", got1);

    // 覆盖写（替换已存在文件）
    try writeFileDurable(std.testing.io, allocator, path, "version-2");
    const got2 = try readFileAlloc(std.testing.io, allocator, path, 1024);
    defer allocator.free(got2);
    try std.testing.expectEqualStrings("version-2", got2);

    // 不留下 .tmp
    const tmp_leftover = try std.fmt.allocPrint(allocator, "{s}.tmp", .{path});
    defer allocator.free(tmp_leftover);
    try std.testing.expect(!exists(std.testing.io, tmp_leftover));
}
