//! 托管环境（星尘 Pek.RAgent / systemd / docker 等）启动期契约的公共实现。
//!
//! **为什么需要它**：被托管的进程有两个坑，每个项目各踩一遍成本极高 ——
//! 1. 托管方通常把子进程的 stdout/stderr 丢掉，线上只能看到「启动后进程退出」，
//!    错误原因彻底丢失 → 必须把致命原因**落盘**到 `{base}/Log/startup-error.log`；
//! 2. 出现「配置没填好」时若直接 `exit(2)`，托管方会按守卫周期反复拉起、每次都秒退，
//!    运维在面板上只看到一串「启动失败」→ 应该**照常监听**（探活通过、不再重启循环），
//!    只给一个说明页告诉运维缺什么、填在哪。
//!
//! 用法（两行）：
//! ```zig
//! const host = zzig.host.startup;
//! host.initLog(io, base);                 // 之后 host.eprint 同时写 stderr 与日志文件
//! // 配置未就绪时：
//! return host.serveGuide(gpa, io, .{ .headline = "配置未就绪：缺少 client_secret", ... });
//! ```

const std = @import("std");
const web = @import("../http/web.zig");
const router = @import("../http/router.zig");
const logs = @import("../logs/logger.zig");

// ============ 启动期错误落盘 ============

var log_path: ?[]const u8 = null;
var log_buf: [std.fs.max_path_bytes]u8 = undefined;

/// 设置 `{base}/Log/startup-error.log`（幂等）。设置后 `eprint` 会同时写 stderr 与该文件。
pub fn initLog(io: std.Io, base: []const u8) void {
    if (log_path != null) return;
    var b1: [std.fs.max_path_bytes]u8 = undefined;
    const dir = std.fmt.bufPrint(&b1, "{s}/Log", .{base}) catch return;
    std.Io.Dir.cwd().createDirPath(io, dir) catch {};
    const path = std.fmt.bufPrint(&log_buf, "{s}/startup-error.log", .{dir}) catch return;
    log_path = path;
}

/// 当前启动错误日志路径（未调用 `initLog` 时为空）。
pub fn logPath() ?[]const u8 {
    return log_path;
}

/// 写一条启动期信息：stderr（前台运行可见）+ 启动错误日志（托管运行可见）。
///
/// 文件用「读旧内容 + 追加 + 整体重写」实现：`std.Io.File` 没有 `seekTo`，
/// 而启动期错误量极小，重写开销可忽略。
pub fn eprint(io: std.Io, text: []const u8) void {
    std.Io.File.stderr().writeStreamingAll(io, text) catch {};
    const path = log_path orelse return;
    const a = std.heap.page_allocator;
    const prev = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(256 * 1024)) catch "";
    defer if (prev.len > 0) a.free(prev);
    const joined = std.mem.concat(a, u8, &.{ prev, text }) catch return;
    defer a.free(joined);
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = joined }) catch {};
}

/// 致命错误：落盘 + 退出（退出码 2）。托管方日志里至少能看到原因。
pub fn fatal(io: std.Io, base: []const u8, text: []const u8) noreturn {
    initLog(io, base);
    eprint(io, text);
    std.process.exit(2);
}
// ============ 启动里程碑（崩溃/秒退时定位停在哪一步）============

var trace_path: ?[]const u8 = null;
var trace_buf: [std.fs.max_path_bytes]u8 = undefined;

/// 设置 `{base}/Log/startup-trace.log`（幂等）。之后 `tracef` 会往它追加里程碑。
pub fn initTrace(io: std.Io, base: []const u8) void {
    if (trace_path != null) return;
    var b1: [std.fs.max_path_bytes]u8 = undefined;
    const dir = std.fmt.bufPrint(&b1, "{s}/Log", .{base}) catch return;
    std.Io.Dir.cwd().createDirPath(io, dir) catch {};
    const path = std.fmt.bufPrint(&trace_buf, "{s}/startup-trace.log", .{dir}) catch return;
    trace_path = path;
}

/// 追加一条启动里程碑（带毫秒时间）。**崩溃/被托管方杀掉时，最后一条就是它走到的地方**。
///
/// 为什么需要：托管方吞掉 stderr，若进程在初始化早期 panic，`startup-error.log` 也来不及写，
/// 运维只能看到「进程已退出」。有了里程碑，至少能看出停在 config / db / schema / listen 哪一步。
pub fn tracef(io: std.Io, comptime fmt: []const u8, args: anytype) void {
    const path = trace_path orelse return;
    const a = std.heap.page_allocator;
    var line_buf: [1024]u8 = undefined;
    const ms = std.Io.Timestamp.now(io, .real).toMilliseconds();
    const body = std.fmt.bufPrint(&line_buf, fmt, args) catch return;
    const line = std.fmt.allocPrint(a, "{d} {s}\n", .{ ms, body }) catch return;
    defer a.free(line);
    const prev = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(256 * 1024)) catch "";
    defer if (prev.len > 0) a.free(prev);
    const joined = std.mem.concat(a, u8, &.{ prev, line }) catch return;
    defer a.free(joined);
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = joined }) catch {};
}
// ============ 文件日志：按天落盘 ============

pub const LoggingOptions = struct {
    /// 日志配置文件（`Config/logger.toml`）。不存在时由 `Logger` 用内置模板生成。
    config_file: ?[]const u8 = null,
    /// 是否同时把日志 tee 到 stderr（托管方抓 stderr 时用；默认关，避免重复输出）。
    tee_stderr: bool = false,
};

/// 初始化文件日志：`{base}/Log/yyyy_MM_dd.log`（按天切分，与星尘/Rust 项目同一口径）。
///
/// **为什么必须走这里**：`Logger` 的 `LogPath = "Log"` 是相对**进程工作目录**的；
/// 被星尘/计划任务拉起时 cwd 不一定是站点目录，日志就会落到意想不到的地方，
/// 运维在站点目录里根本看不到「应用自己的按天日志」。
pub fn initLogging(io: std.Io, gpa: std.mem.Allocator, base: []const u8, opts: LoggingOptions) !void {
    logs.setLogBaseDir(base);
    try logs.init(io, gpa, opts.config_file);
    if (opts.tee_stderr) _ = logs.teeStderr(io);
}

// ============ 配置未就绪：向导模式 ============

pub const GuideOptions = struct {
    /// 页面标题（应用名）
    app_title: []const u8,
    /// 一句话结论，如「配置未就绪：缺少 client_secret」
    headline: []const u8,
    /// 段落说明（可空）
    summary: []const u8 = "",
    /// 配置文件路径（显示给运维）
    config_path: []const u8 = "",
    /// 有序操作步骤（纯文本，按序号渲染）
    steps: []const []const u8 = &.{},
    listen_host: []const u8,
    listen_port: u16,
};

var guide_opts: GuideOptions = undefined;

/// 以「配置向导」模式监听：只提供 `/`（说明页）与 `/healthz`，其余路径 404。
///
/// 目的：托管方探活通过、不再反复拉起；运维打开域名就能看到该填什么。
pub fn serveGuide(gpa: std.mem.Allocator, io: std.Io, opts: GuideOptions) !void {
    guide_opts = opts;
    var app = try web.App.init(gpa, io, .{});
    defer app.deinit();
    try app.get("/healthz", router.handler(guideHealth));
    try app.get("/", router.handler(guidePage));
    try app.run(opts.listen_host, opts.listen_port, .{});
}

fn guideHealth(_: *router.Ctx) anyerror!router.Response {
    return router.Response.json("{\"ok\":true,\"configured\":false}");
}

fn guidePage(c: *router.Ctx) anyerror!router.Response {
    const a = c.arena;
    const o = guide_opts;
    var out: std.ArrayList(u8) = .empty;
    const w = &out;

    try w.appendSlice(a, "<!doctype html><html lang=\"zh-CN\"><head><meta charset=\"utf-8\">");
    try w.appendSlice(a, "<meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">");
    try w.appendSlice(a, "<title>");
    try escapeInto(w, a, o.app_title);
    try w.appendSlice(a, " · 配置未就绪</title><style>");
    try w.appendSlice(a,
        \\body{font:15px/1.75 system-ui,-apple-system,"Segoe UI",sans-serif;max-width:760px;margin:8vh auto;padding:0 20px;color:#1f2328}
        \\h1{font-size:20px;margin-bottom:4px}code{background:#f3f4f6;padding:2px 6px;border-radius:4px;font-size:13px}
        \\ol{padding-left:22px}li{margin:6px 0}.muted{color:#6b7280;font-size:13px}
        \\
    );
    try w.appendSlice(a, "</style></head><body><h1>");
    try escapeInto(w, a, o.headline);
    try w.appendSlice(a, "</h1>");

    if (o.summary.len > 0) {
        try w.appendSlice(a, "<p>");
        try escapeInto(w, a, o.summary);
        try w.appendSlice(a, "</p>");
    }

    if (o.steps.len > 0) {
        try w.appendSlice(a, "<ol>");
        for (o.steps) |s| {
            try w.appendSlice(a, "<li>");
            try escapeInto(w, a, s);
            try w.appendSlice(a, "</li>");
        }
        try w.appendSlice(a, "</ol>");
    }

    try w.appendSlice(a, "<p class=\"muted\">");
    if (o.config_path.len > 0) {
        try w.appendSlice(a, "配置文件：<code>");
        try escapeInto(w, a, o.config_path);
        try w.appendSlice(a, "</code>；");
    }
    try w.appendSlice(a, "当前监听：");
    try escapeInto(w, a, o.listen_host);
    try w.appendSlice(a, "。修好后重启本服务，本页会自动变成正常站点。</p>");
    try w.appendSlice(a, "</body></html>");

    return router.Response.html(try out.toOwnedSlice(a));
}

fn escapeInto(w: *std.ArrayList(u8), a: std.mem.Allocator, text: []const u8) !void {
    for (text) |ch| {
        switch (ch) {
            '&' => try w.appendSlice(a, "&amp;"),
            '<' => try w.appendSlice(a, "&lt;"),
            '>' => try w.appendSlice(a, "&gt;"),
            '"' => try w.appendSlice(a, "&quot;"),
            else => try w.append(a, ch),
        }
    }
}

// ============ 测试 ============

const testing = std.testing;

test "startup：eprint 在未 initLog 时只写 stderr，不崩" {
    eprint(std.testing.io, "x");
}

test "startup：escapeInto 转义 HTML 元字符" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out: std.ArrayList(u8) = .empty;
    try escapeInto(&out, a, "<a>&\"");
    try testing.expectEqualStrings("&lt;a&gt;&amp;&quot;", out.items);
}
