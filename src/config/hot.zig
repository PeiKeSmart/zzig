//! 配置热加载（**通用**）：变化驱动的 `stat` 节流 + 解析失败保旧 + 版本宽限回收 + 请求中间件。
//!
//! 为什么进框架：这套「stat 节流 → 只在变化时读盘解析 → 原子切换指针 → 旧版本留一段宽限期」
//! 在多个 Zig 站点里各写了一份（本项目与兄弟站 `Pek.ZTools/src/hot_config.zig` 同款），
//! 差异只有「配置结构体」与「怎么解析」。于是把机器留在这里，业务只提供三件事：
//!
//! 1. `T`：配置结构体（由 `parse` 负责分配、`destroy` 负责释放）；
//! 2. `parse` / `destroy` 回调（**解析失败不许崩**，返回 error 即保留旧配置）；
//! 3. 模板文本 + 缺键补齐（`zzig.config.toml_template`）与可选 `on_change` 回调。
//!
//! 口径（对齐「资源与带宽惯例」）：
//! - **变化驱动**：最多每 `retry_seconds` 秒做一次 `stat`（mtime + size），无变化不读盘、不解析；
//! - **解析失败保留旧配置**（打日志说明原因），不会把站点打挂；
//! - **每份配置各自一个 arena**，切换后旧版本保留 `retention_seconds` 秒（并发请求能安全读到旧切片）；
//! - **时钟不可用时不做节流**：某些平台 `nowUnix()` 恒为 0 的历史 bug 会让 `0 < next` 永远成立、
//!   热加载被静默关死，这里显式兜住。
//!
//! ```zig
//! pub const HotConfig = zzig.config.hot.Hot(Settings);
//!
//! self.hot = try HotConfig.init(.{
//!     .allocator = allocator,
//!     .io = io,
//!     .path = path,
//!     .template = template,          // 缺文件时按它生成
//!     .hooks = .{ .ctx = self, .parse = parseSettings, .destroy = destroySettings },
//! });
//! ```

const std = @import("std");
const FileText = @import("file.zig").FileText;
const fsio = @import("../file/fsio.zig");
const Logger = @import("../logs/logger.zig");
const DateTime = @import("../time/datetime.zig").DateTime;
const router = @import("../http/router.zig");

/// 默认检查间隔（秒）：无变化时一个请求只做一次整数比较。
pub const DEFAULT_RETRY_SECONDS: i64 = 2;
/// 默认旧版本保留时长（秒）：超过且已非当前版本则回收（防长期编辑导致内存无界）。
pub const DEFAULT_RETENTION_SECONDS: i64 = 600;

pub fn Hot(comptime T: type) type {
    return struct {
        const Self = @This();

        /// 业务侧钩子（`ctx` 由调用方保管，回调在热加载线程 / 请求线程内同步调用）。
        pub const Hooks = struct {
            /// **解析 / 释放**钩子的上下文（必须与 `on_change_ctx` 分开）
            ctx: ?*anyopaque = null,
            /// 解析配置；返回的 `*T` 由 `destroy` 释放。**失败必须返回 error 而不是 panic**。
            parse: *const fn (ctx: ?*anyopaque, allocator: std.mem.Allocator, text: []const u8) anyerror!*T,
            /// 释放 `parse` 返回的对象（含其内部 arena）。
            destroy: *const fn (ctx: ?*anyopaque, allocator: std.mem.Allocator, value: *T) void,
            /// 切换**之前**调用（先应用新值、再让新指针生效，避免片刻不一致）。
            on_change: ?*const fn (ctx: ?*anyopaque, value: *const T) void = null,
            /// 变更回调**自己的**上下文。
            ///
            /// ★ 2026-12-11 修：早期 `watchChanges` 直接覆盖 `hooks.ctx`，于是注册变更回调后，
            /// 下一轮热加载把「业务对象」当成解析钩子的 ctx 强转 → 实测 defaults 全变垃圾长度，
            /// 日志报「配置解析失败（保持当前配置）：OutOfMemory」，表现为**改任何配置都不生效**
            /// （HaiLinXCom / YuanJianBangCom / Pek.ZTools 三个项目同样受影响）。
            on_change_ctx: ?*anyopaque = null,
        };

        pub const Options = struct {
            allocator: std.mem.Allocator,
            io: std.Io,
            /// 配置文件绝对路径
            path: []const u8,
            /// 文件缺失时写出的模板内容（可为空串 = 不生成）
            template: []const u8 = "",
            hooks: Hooks,
            retry_seconds: i64 = DEFAULT_RETRY_SECONDS,
            retention_seconds: i64 = DEFAULT_RETENTION_SECONDS,
            /// 配置文件体积上限（字节，0 = 不限制）。运行配置正常只有几 KB；
            /// 超过它多半是「被重复追加 / 写进了二进制」—— 直接拒绝解析并保留旧配置，
            /// 不把一份垃圾交给解析器一路分配到 OOM（2026-12-09 线上只看到 OutOfMemory，没有任何上下文）。
            /// 注：这是**语义上限**（告警/拒绝解析阈值），不是读取上限；`FileText` 自身仍有 4 MB 硬顶。
            max_bytes: usize = 256 * 1024,
            /// 日志前缀（如 `[hailinxcom]`），便于多实例日志区分
            log_tag: []const u8 = "[config]",
        };

        /// 配置版本（`created_at` 用于宽限期回收）。
        const Version = struct { value: *T, created_at: i64 };

        allocator: std.mem.Allocator,
        io: std.Io,
        path: []u8,
        file: FileText,
        hooks: Hooks,
        retry_seconds: i64,
        retention_seconds: i64,
        max_bytes: usize,
        log_tag: []const u8,
        mutex: std.Io.Mutex = .init,
        versions: std.ArrayList(Version) = .empty,
        /// 当前生效版本（原子切换；旧版本在 `retention_seconds` 内保留）
        current: std.atomic.Value(*T),
        next_check_at: std.atomic.Value(i64) = .init(0),

        /// 统一解析入口：体积上限 + 失败上下文（体积 / 首行 / 错误名）。
        ///
        /// 失败一律返回 error（调用方保留旧配置），**日志在这里打一次**，业务侧不再重复。
        /// 为什么是自由函数：`init` 时 `self` 还没构造完，不能用方法。
        fn parseChecked(
            hooks: Hooks,
            allocator: std.mem.Allocator,
            log_tag: []const u8,
            path: []const u8,
            max_bytes: usize,
            source_text: []const u8,
        ) anyerror!*T {
            if (max_bytes > 0 and source_text.len > max_bytes) {
                Logger.err(
                    "{s} 配置文件异常膨胀（{d} 字节 > 上限 {d}）：{s}；已保留当前配置，请检查是否被重复追加",
                    .{ log_tag, source_text.len, max_bytes, path },
                );
                return error.ConfigTooLarge;
            }
            return hooks.parse(hooks.ctx, allocator, source_text) catch |err| {
                const first_line = blk: {
                    const end = std.mem.indexOfScalar(u8, source_text, '\n') orelse source_text.len;
                    break :blk source_text[0..@min(end, 120)];
                };
                Logger.err(
                    "{s} 配置解析失败：{s}（{d} 字节，首行「{s}」，{s}）；保持当前配置",
                    .{ log_tag, path, source_text.len, first_line, @errorName(err) },
                );
                return err;
            };
        }

        /// 打开（缺失时按 `template` 生成）并解析当前配置。
        pub fn init(opts: Options) !*Self {
            const allocator = opts.allocator;
            const self = try allocator.create(Self);
            errdefer allocator.destroy(self);

            const path = try allocator.dupe(u8, opts.path);
            errdefer allocator.free(path);

            var file = try FileText.open(opts.io, allocator, path, opts.template, .{ .create_on_missing = true });
            errdefer file.deinit();

            const initial = try parseChecked(opts.hooks, allocator, opts.log_tag, path, opts.max_bytes, file.current());
            errdefer opts.hooks.destroy(opts.hooks.ctx, allocator, initial);

            self.* = .{
                .allocator = allocator,
                .io = opts.io,
                .path = path,
                .file = file,
                .hooks = opts.hooks,
                .retry_seconds = opts.retry_seconds,
                .retention_seconds = opts.retention_seconds,
                .max_bytes = opts.max_bytes,
                .log_tag = opts.log_tag,
                .current = .init(initial),
            };
            try self.versions.append(allocator, .{ .value = initial, .created_at = DateTime.nowUnix() });
            return self;
        }

        pub fn deinit(self: *Self) void {
            for (self.versions.items) |item| self.hooks.destroy(self.hooks.ctx, self.allocator, item.value);
            self.versions.deinit(self.allocator);
            self.file.deinit();
            self.allocator.free(self.path);
            self.allocator.destroy(self);
        }

        /// 当前生效的配置（永不为 null；切换过程中读到的是旧版本，安全）。
        pub fn settings(self: *const Self) *const T {
            return self.current.load(.acquire);
        }

        /// 注册（或替换）变更回调。
        ///
        /// `ctx` 是**变更回调自己的**上下文，存在 `on_change_ctx` 里，
        /// 不会碰解析钩子的 `hooks.ctx`（见 `Hooks.on_change_ctx` 的事故说明）。
        pub fn watchChanges(self: *Self, ctx: ?*anyopaque, func: *const fn (ctx: ?*anyopaque, value: *const T) void) void {
            self.hooks.on_change_ctx = ctx;
            self.hooks.on_change = func;
        }

        /// 按节流周期检查一次；有变化则应用并回调。**返回是否真的换了配置**（供只关心结果的调用方用）。
        pub fn maybeReload(self: *Self) bool {
            const now = DateTime.nowUnix();
            const next = self.next_check_at.load(.monotonic);
            // `now == 0` 说明平台时钟不可用（历史 bug：Linux 上 nowUnix 恒为 0）——
            // 此时**不做节流**，否则 `0 < next` 永远成立，热加载会被静默关死。
            if (now > 0 and now < next) return false;
            if (now > 0) {
                if (self.next_check_at.cmpxchgStrong(next, now + self.retry_seconds, .monotonic, .monotonic) != null) return false;
            }

            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);

            const changed = self.file.reloadIfChanged(.{}) catch |err| {
                if (err == error.FileTooBig) {
                    Logger.err("{s} 配置文件超过读取上限（{d} 字节）：{s}；继续使用当前配置，请检查是否被重复追加", .{ self.log_tag, self.max_bytes, self.path });
                } else {
                    Logger.err("{s} 配置检查失败（继续使用当前配置）：{s}（{s}）", .{ self.log_tag, self.path, @errorName(err) });
                }
                return false;
            };
            if (!changed) return false;

            const next_value = parseChecked(self.hooks, self.allocator, self.log_tag, self.path, self.max_bytes, self.file.current()) catch return false;

            self.versions.append(self.allocator, .{
                .value = next_value,
                .created_at = DateTime.nowUnix(),
            }) catch |err| {
                self.hooks.destroy(self.hooks.ctx, self.allocator, next_value);
                Logger.err("{s} 配置切换失败（{s}）", .{ self.log_tag, @errorName(err) });
                return false;
            };

            // 先应用（区域切换等副作用），再切换指针：避免片刻「链接指向新值、路由还是旧值」。
            if (self.hooks.on_change) |func| func(self.hooks.on_change_ctx, next_value);
            self.current.store(next_value, .release);
            Logger.info("{s} 配置已热加载：{s}", .{ self.log_tag, self.path });
            self.sweepRetired();
            return true;
        }

        /// 底层 `FileText` 的提示（如「缺键已按模板补齐」）。调用方打完日志后请 `clearNotes()`。
        /// 当前配置文件文本（只读；修改请用 `saveAndReload`）。
        pub fn text(self: *Self) []const u8 {
            return self.file.current();
        }

        /// 写入新文本并**立即**解析应用（跳过 stat 节流）。
        ///
        /// 用途：面板保存配置后要马上生效；`maybeReload` 受 `retry_seconds` 节流，
        /// 刚保存时可能读不到变化。解析失败时**不改文件生效态**（但文件已落盘，需调用方提示）。
        pub fn saveAndReload(self: *Self, new_text: []const u8) !void {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);

            try self.file.save(new_text);
            const next_value = try parseChecked(self.hooks, self.allocator, self.log_tag, self.path, self.max_bytes, self.file.current());
            errdefer self.hooks.destroy(self.hooks.ctx, self.allocator, next_value);

            try self.versions.append(self.allocator, .{
                .value = next_value,
                .created_at = DateTime.nowUnix(),
            });
            if (self.hooks.on_change) |func| func(self.hooks.on_change_ctx, next_value);
            self.current.store(next_value, .release);
            self.next_check_at.store(0, .monotonic);
            self.sweepRetired();
        }

        pub fn notes(self: *Self) []const []u8 {
            return self.file.notes.items;
        }

        /// 清空提示（`FileText` 自己的内存，调用方无需释放）。
        pub fn clearNotes(self: *Self) void {
            self.file.clearNotes();
        }

        /// 回收超出宽限期的旧版本（当前版本永不回收）。
        fn sweepRetired(self: *Self) void {
            const current = self.current.load(.acquire);
            const cutoff = DateTime.nowUnix() - self.retention_seconds;
            var index: usize = 0;
            while (index < self.versions.items.len) {
                const item = self.versions.items[index];
                if (item.value != current and item.created_at < cutoff) {
                    self.hooks.destroy(self.hooks.ctx, self.allocator, item.value);
                    _ = self.versions.orderedRemove(index);
                    continue;
                }
                index += 1;
            }
        }

        /// 中间件：每个请求节流检查一次（无变化时只做一次内存时间比较）。
        pub fn middleware(self: *Self) router.Middleware {
            return .{ .ctx = @ptrCast(self), .call = middlewareCall };
        }

        fn middlewareCall(raw: ?*anyopaque, c: *router.Ctx, next: router.Next) anyerror!router.Response {
            const self: *Self = @ptrCast(@alignCast(raw orelse return error.MissingContext));
            _ = self.maybeReload();
            return next.run(c);
        }
    };
}

// ————— 单测：用最小结构体验证「解析失败保旧 / 变化才切换 / 旧版本回收不越界」————

const TestSettings = struct {
    arena: std.heap.ArenaAllocator,
    name: []const u8,
};

fn testParse(_: ?*anyopaque, allocator: std.mem.Allocator, text: []const u8) anyerror!*TestSettings {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    const name = blk: {
        // 极简解析：`Name = xxx` 行；没有就用整段文本
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            const trimmed = std.mem.trim(u8, line, " \t\r");
            if (std.mem.startsWith(u8, trimmed, "Name = ")) break :blk try a.dupe(u8, trimmed["Name = ".len..]);
        }
        break :blk try a.dupe(u8, std.mem.trim(u8, text, " \t\r\n"));
    };
    if (std.mem.eql(u8, name, "BAD")) return error.BadConfig;
    const value = try a.create(TestSettings);
    value.* = .{ .arena = arena, .name = name };
    return value;
}

fn testDestroy(_: ?*anyopaque, _: std.mem.Allocator, value: *TestSettings) void {
    value.arena.deinit();
}

/// 解析钩子的上下文（用于断言：注册变更回调不得把它换掉）
const ParseCtx = struct { seen: ?*anyopaque = null };

fn recordingParse(ctx: ?*anyopaque, allocator: std.mem.Allocator, text: []const u8) anyerror!*TestSettings {
    if (ctx) |raw| {
        const probe: *ParseCtx = @ptrCast(@alignCast(raw));
        probe.seen = raw;
    }
    return testParse(null, allocator, text);
}

fn testOnChange(ctx: ?*anyopaque, value: *const TestSettings) void {
    const counter: *usize = @ptrCast(@alignCast(ctx orelse return));
    counter.* = value.name.len;
}

test "zzig.config.hot：只改文件才切换，解析失败保留旧配置" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(path);

    const config_path = try std.fmt.allocPrint(a, "{s}/app.toml", .{path});
    defer a.free(config_path);

    var changed_len: usize = 0;
    var parse_ctx = ParseCtx{};
    const HotTest = Hot(TestSettings);
    const hot = try HotTest.init(.{
        .allocator = a,
        .io = std.testing.io,
        .path = config_path,
        .template = "Name = first\n",
        .retry_seconds = 0,
        .hooks = .{ .ctx = &parse_ctx, .parse = recordingParse, .destroy = testDestroy },
    });
    defer hot.deinit();

    // ★ 回归（2026-12-11）：注册变更回调**不得**覆盖解析钩子的 ctx。
    // 早期 `watchChanges` 写的是 `hooks.ctx`，导致下一次热加载把业务对象当 HookCtx 强转，
    // 实测报「配置解析失败（保持当前配置）：OutOfMemory」（改任何配置都不生效）。
    hot.watchChanges(&changed_len, testOnChange);

    // 首次解析**不触发** on_change（回调只在「真的变了」时来），当前值立即可读。
    try std.testing.expectEqualStrings("first", hot.settings().name);
    try std.testing.expectEqual(@as(usize, 0), changed_len);

    // 无变化：不切换
    _ = hot.maybeReload();
    try std.testing.expectEqualStrings("first", hot.settings().name);

    // 正常改值：切换 + 回调
    try fsio.writeFile(io, config_path, "Name = second\n");
    _ = hot.maybeReload();
    try std.testing.expectEqualStrings("second", hot.settings().name);
    try std.testing.expectEqual(@as(usize, 6), changed_len);
    // 解析钩子每轮拿到的都必须是自己那份 ctx（没被 watchChanges 换掉）
    try std.testing.expect(parse_ctx.seen == @as(?*anyopaque, &parse_ctx));

    // 改坏：保留上一次成功解析的配置
    try fsio.writeFile(io, config_path, "Name = BAD\n");
    _ = hot.maybeReload();
    try std.testing.expectEqualStrings("second", hot.settings().name);
}

test "zzig.config.hot：配置超过 max_bytes 时报错并保留旧配置（不交给解析器）" {
    // 2026-12-09 线上实测：文件被写坏（重复追加）后，日志只有
    // 「配置解析失败（保持当前配置）：…（OutOfMemory）」，没有任何体积信息。
    // 现在 `max_bytes` 同时限制 FileText 读取与解析入口，超限直接报 ConfigTooLarge/FileTooBig。
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(path);

    const config_path = try std.fmt.allocPrint(a, "{s}/big.toml", .{path});
    defer a.free(config_path);

    const HotTest = Hot(TestSettings);
    const hot = try HotTest.init(.{
        .allocator = a,
        .io = io,
        .path = config_path,
        .template = "Name = first\n",
        .retry_seconds = 0,
        .max_bytes = 1024,
        .hooks = .{ .parse = testParse, .destroy = testDestroy },
    });
    defer hot.deinit();
    try std.testing.expectEqualStrings("first", hot.settings().name);

    const blob = try a.alloc(u8, 4096);
    defer a.free(blob);
    @memset(blob, '#');
    try fsio.writeFile(io, config_path, blob);

    try std.testing.expect(!hot.maybeReload());
    try std.testing.expectEqualStrings("first", hot.settings().name);
}
