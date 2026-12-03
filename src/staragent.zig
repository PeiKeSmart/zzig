//! 星尘（Pek.RAgent）本地控制接口客户端（生态通用）。
//!
//! 星尘给每个子服务提供两个**本地回环**接口：
//!   · `GET /star/services` —— 它当前托管的子服务名列表；
//!   · `GET /RestartService?serviceName=<名字>` —— 由它 stop + start（一次调用，子服务不必自杀）。
//!
//! 两个坑（2026-12-03 线上实测）：
//!   1. **端口不一定是 5501**：真实端口在 `<星尘目录>/Config/StarAgent.config` 的 `<LocalPort>`；
//!   2. **端口可能被配成 HTTPS**：同一文件里 `<Tls>true</Tls>` 时，明文请求只会拿到 301，
//!      而本库的 HTTP 客户端**不支持跳过证书校验**（自签证书无法信任）→ 必须让星尘放行回环明文
//!      （`plain_allow_loopback_prefixes`，见 `plain_loopback_line`）。
//!
//! 本模块只做「定位/解析星尘配置」与「按真实端口调接口并**分类**返回失败原因」；
//! 面向用户的提示文案、服务名纠正策略、鉴权与路由都留给调用方。

const std = @import("std");
const http = @import("http/http.zig");
const fsio = @import("file/fsio.zig");
const compat = @import("compat.zig");

/// 星尘配置里与本地控制接口相关的部分。
pub const ServerConfig = struct {
    /// 找到的配置文件绝对路径（空串 = 没找到）
    path: []const u8 = "",
    /// `<LocalPort>`（0 = 没读到）
    local_port: u16 = 0,
    /// `<Tls>true</Tls>`：该端口拒收明文，明文请求会被 301 到 HTTPS
    tls: bool = false,
    /// 是否已有回环明文放行（`PlainAllowLoopbackPrefixes` 里同时含 `/RestartService` 与 `/star`）
    loopback_plain: bool = false,
};

/// 调星尘接口的结果，**按失败层次分类**（调用方据此给不同文案，不要混成「操作失败」）。
pub const Outcome = union(enum) {
    /// 成功；携带星尘返回的原文（可能是中文消息）
    ok: []const u8,
    /// 星尘处理了但没返回 `"Success":true`（带原文片段，供调用方展示）
    rejected: []const u8,
    /// 该端口要求 HTTPS（301/308）：需要星尘放行回环明文，或换到明文端口
    need_https: u16,
    /// 端口上不是明文 HTTP（TLS 握手失败等）
    not_plain_http: []const u8,
    /// 15 秒内没响应
    timeout,
    /// 连不上（拒绝连接 / 主机不可达等）
    connect_failed: []const u8,
};

// ───────────────────────────── 配置定位与解析 ─────────────────────────────

// ── 子服务**自己的**配置里应有的两项（每个接入星尘的项目都要有，键名统一在这里） ──
//
// 为什么要放在公共库：所有子服务都要「知道星尘端口」和「自己注册的服务名」。
// 各项目自己写键名/默认值 → 口径必然漂移（有人写 AgentPort、有人写 StarAgentPort，
// 默认端口有人写 5500 有人写 5501）。统一从 zzig 取，模板只需贴一次 [`config_snippet`]。

/// 子服务配置里的键名：星尘本地控制端口
pub const config_key_port = "StarAgentPort";
/// 子服务配置里的键名：本服务在星尘里注册的名字（留空 = 用程序名）
pub const config_key_service = "StarAgentService";
/// 星尘默认控制端口（Rust 版 5501；C# 版为 5500）。配置值等于它即视为「没手改过」。
pub const default_port: u16 = 5501;

/// 可直接贴进项目 TOML 的标准片段（含注释），保证各项目字段名与默认值一致。
pub const config_snippet =
    \\# 星尘（Pek.RAgent）本地控制端口 —— 后台「重启服务」靠它调 GET /RestartService
    \\# 安装脚本会根据星尘 Config/StarAgent.config 的 <LocalPort> 自动写入；也可以手工改
    \\# 手工改成非 5501 后，程序不再自动更正（只在日志提示与星尘实际端口不一致）；热加载生效
    \\StarAgentPort = 5501
    \\
    \\# 本服务在星尘里注册的子服务名；留空 = 用程序名
    \\# 名字不对时重启接口会列出星尘当前托管的所有服务名；热加载生效
    \\StarAgentService = ""
    \\
;

/// 配置里的端口是否仍是默认值（= 用户没手改）→ 决定运行期探测到真实端口时要不要回写。
pub fn isDefaultPort(port: u16) bool {
    return port == default_port;
}

/// 星尘开了 TLS、但还没放行回环明文 —— 此时调 `/RestartService` 只会拿到 301。
pub fn needLoopbackPlain(cfg: ServerConfig) bool {
    return cfg.tls and !cfg.loopback_plain;
}

/// 让星尘接受「回环明文」的配置项（写进 `<星尘>/Config/StarAgent.config`）。
///
/// 星尘的默认值是 `/ipdb`（本机 IP 库镜像内置项），所以**不能插一行新标签**（会重复），
/// 而是把 `/RestartService` `/star` 合并进该项的值。
pub const plain_loopback_tag = "PlainAllowLoopbackPrefixes";
/// 旧/别名写法（早期文档与脚本用过）
pub const plain_loopback_tag_legacy = "plain_allow_loopback_prefixes";
/// 子服务调星尘所需的前缀（加上内置的 `/ipdb`）
pub const plain_loopback_line =
    "<" ++ plain_loopback_tag ++ ">/ipdb;/RestartService;/star</" ++ plain_loopback_tag ++ ">";

/// 逗号 / 分号 / 换行分隔的前缀表里是否含某项（去空白后全等）。
pub fn hasPrefix(list: []const u8, want: []const u8) bool {
    var it = std.mem.splitAny(u8, list, ";,\n");
    while (it.next()) |item| {
        if (std.mem.eql(u8, std.mem.trim(u8, item, " \t\r"), want)) return true;
    }
    return false;
}

/// 把 `/RestartService` 与 `/star` 合并进前缀表（保留用户额外项，去重；`/ipdb` 始终在前）。
pub fn mergePrefixes(a: std.mem.Allocator, raw: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try out.writer.writeAll("/ipdb;/RestartService;/star");
    var it = std.mem.splitAny(u8, raw, ";,\n");
    while (it.next()) |item| {
        const t = std.mem.trim(u8, item, " \t\r");
        if (t.len == 0) continue;
        if (std.mem.eql(u8, t, "/ipdb") or std.mem.eql(u8, t, "/RestartService") or std.mem.eql(u8, t, "/star")) continue;
        try out.writer.print(";{s}", .{t});
    }
    return out.toOwnedSlice();
}

/// 在 `text` 里替换 `<tag>...</tag>` 的内容；找不到标签返回 null。
fn replaceTagValue(a: std.mem.Allocator, text: []const u8, tag: []const u8, value: []const u8) !?[]const u8 {
    var open_buf: [96]u8 = undefined;
    var close_buf: [96]u8 = undefined;
    const open = std.fmt.bufPrint(&open_buf, "<{s}>", .{tag}) catch return null;
    const close = std.fmt.bufPrint(&close_buf, "</{s}>", .{tag}) catch return null;
    const i = std.mem.indexOf(u8, text, open) orelse return null;
    const start = i + open.len;
    const j = std.mem.indexOfPos(u8, text, start, close) orelse return null;
    return try std.fmt.allocPrint(a, "{s}{s}{s}", .{ text[0..start], value, text[j..] });
}

/// 把放行前缀写进星尘配置文本（**幂等**）：
/// 已有该项 → 合并到值里；已有旧写法 → 同样处理；都没有 → 在 `</StarAgent>`（兼容 `</Config>`）前插入。
pub fn addLoopbackPlainText(a: std.mem.Allocator, text: []const u8) ![]const u8 {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const at = arena.allocator();
    if (tagInner(text, plain_loopback_tag)) |raw| {
        if (hasPrefix(raw, "/RestartService") and hasPrefix(raw, "/star")) return a.dupe(u8, text);
        const merged = try mergePrefixes(at, raw);
        if (try replaceTagValue(at, text, plain_loopback_tag, merged)) |out| return a.dupe(u8, out);
    }
    if (tagInner(text, plain_loopback_tag_legacy)) |raw| {
        if (hasPrefix(raw, "/RestartService") and hasPrefix(raw, "/star")) return a.dupe(u8, text);
        const merged = try mergePrefixes(at, raw);
        if (try replaceTagValue(at, text, plain_loopback_tag_legacy, merged)) |out| return a.dupe(u8, out);
    }
    const anchor = std.mem.lastIndexOf(u8, text, "</StarAgent>") orelse
        std.mem.lastIndexOf(u8, text, "</Config>");
    if (anchor) |i| {
        return std.fmt.allocPrint(a, "{s}  {s}\n{s}", .{ text[0..i], plain_loopback_line, text[i..] });
    }
    return std.fmt.allocPrint(a, "{s}\n{s}\n", .{ text, plain_loopback_line });
}

/// 修补星尘配置的结果（调用方据此给不同文案）。
pub const PatchResult = enum {
    /// 配置里已有放行键，未改动文件
    already,
    /// 已插入并写回（原文件已备份为 `<path>.bak`）
    patched,
    /// 找不到配置文件（`cfg.path` 为空或文件不存在）
    no_config,
};

/// 把放行回环明文写进星尘配置（**幂等**，先备份 `<path>.bak` 再原子替换）。
/// 只改配置，**不会重启星尘** —— 必须由调用方提示「重启星尘一次使放行生效」。
pub fn ensureLoopbackPlain(io: std.Io, a: std.mem.Allocator, cfg: ServerConfig) !PatchResult {
    if (cfg.path.len == 0) return .no_config;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const at = arena.allocator();
    const text = fsio.readFileAlloc(io, at, cfg.path, 1 << 20) catch |err| switch (err) {
        error.FileNotFound => return .no_config,
        else => return err,
    };

    const patched = try addLoopbackPlainText(at, text);
    if (std.mem.eql(u8, patched, text)) return .already;
    // 备份失败就不改原文件（宁可不动，也不要留下不可回滚的配置）
    const bak = try std.fmt.allocPrint(at, "{s}.bak", .{cfg.path});
    try fsio.writeFile(io, bak, text);
    try fsio.writeFileAtomic(io, at, cfg.path, patched);
    return .patched;
}

pub fn parseConfig(text: []const u8) ServerConfig {
    var cfg = ServerConfig{};
    if (tagInner(text, "LocalPort")) |raw| {
        cfg.local_port = std.fmt.parseInt(u16, std.mem.trim(u8, raw, " \t\r\n"), 10) catch 0;
    }
    if (tagInner(text, "Tls")) |raw| {
        cfg.tls = std.ascii.eqlIgnoreCase(std.mem.trim(u8, raw, " \t\r\n"), "true");
    }
    cfg.loopback_plain = blk: {
        const raw = tagInner(text, plain_loopback_tag) orelse
            tagInner(text, plain_loopback_tag_legacy) orelse break :blk false;
        break :blk hasPrefix(raw, "/RestartService") and hasPrefix(raw, "/star");
    };
    return cfg;
}

/// 取 `<tag>...</tag>` 之间的内容（星尘配置是 XML 片段风格）。
pub fn tagInner(text: []const u8, tag: []const u8) ?[]const u8 {
    var open_buf: [96]u8 = undefined;
    var close_buf: [96]u8 = undefined;
    const open = std.fmt.bufPrint(&open_buf, "<{s}>", .{tag}) catch return null;
    const close = std.fmt.bufPrint(&close_buf, "</{s}>", .{tag}) catch return null;
    const i = std.mem.indexOf(u8, text, open) orelse return null;
    const start = i + open.len;
    const j = std.mem.indexOfPos(u8, text, start, close) orelse return null;
    return text[start..j];
}

/// 在常见安装位置找星尘配置（读到第一个能打开的即返回）。
/// 只用于「把端口/协议查准、把提示写准」，找不到也不影响调用方原流程。
pub fn locateConfig(io: std.Io, a: std.mem.Allocator) ServerConfig {
    const builtin = @import("builtin");
    const candidates: []const []const u8 = if (builtin.os.tag == .windows)
        &.{
            "C:\\StarAgent\\Config\\StarAgent.config",
            "D:\\StarAgent\\Config\\StarAgent.config",
            "C:\\Program Files\\StarAgent\\Config\\StarAgent.config",
        }
    else
        &.{
            "/www/StarAgent/Config/StarAgent.config",
            "/opt/StarAgent/Config/StarAgent.config",
            "/www/staragent/Config/StarAgent.config",
            "/usr/local/StarAgent/Config/StarAgent.config",
            "/root/StarAgent/Config/StarAgent.config",
        };
    for (candidates) |p| {
        const text = fsio.readFileAlloc(io, a, p, 1 << 20) catch continue;
        var cfg = parseConfig(text);
        cfg.path = p;
        return cfg;
    }
    return .{};
}

// ───────────────────────────── 接口客户端 ─────────────────────────────

pub const Client = struct {
    a: std.mem.Allocator,
    port: u16,
    http_client: std.http.Client,

    pub fn init(a: std.mem.Allocator, io: std.Io, port: u16) Client {
        return .{ .a = a, .port = port, .http_client = .{ .allocator = a, .io = io } };
    }

    pub fn deinit(self: *Client) void {
        self.http_client.deinit();
    }

    /// 读星尘托管的子服务名（`GET /star/services`）。拿不到就返回空 —— **绝不因此阻断后续动作**。
    pub fn fetchServiceNames(self: *Client) []const []const u8 {
        const a = self.a;
        const url = std.fmt.allocPrint(a, "http://127.0.0.1:{d}/star/services", .{self.port}) catch return &.{};
        const resp = http.fetchBytesWithTimeout(a, &self.http_client, .{
            .url = url,
            .method = .GET,
            .user_agent = "zzig-staragent/1.0",
            .redirect_behavior = .unhandled,
        }, 8_000, 50) catch return &.{};
        // 301/308 表示该端口要 HTTPS：不跟随（跟随会跳进 TLS，错误会变成看似「连不上」）
        if (resp.status.class() == .redirect) return &.{};
        const parsed = std.json.parseFromSlice(std.json.Value, a, resp.body, .{}) catch return &.{};
        defer parsed.deinit();
        if (parsed.value != .array) return &.{};
        var out: std.ArrayListUnmanaged([]const u8) = .empty;
        for (parsed.value.array.items) |item| {
            const obj = switch (item) {
                .object => |o| o,
                else => continue,
            };
            inline for (.{ "Name", "name", "ServiceName", "serviceName" }) |key| {
                if (obj.get(key)) |v| {
                    if (v == .string) {
                        out.append(a, v.string) catch {};
                        break;
                    }
                }
            }
        }
        return out.items;
    }

    /// 只取某个本地路径的 HTTP 状态码（不跟随重定向）。用于**诊断** 301：
    /// `/ipdb` 是星尘内置放行项——若它也 301，说明配置没被加载（未重启/旧版）；
    /// 若它可明文访问而 `/RestartService` 仍 301，说明星尘**只认内置 /ipdb**（旧版不读配置）。
    pub fn statusOf(self: *Client, path: []const u8) ?u16 {
        const a = self.a;
        const url = std.fmt.allocPrint(a, "http://127.0.0.1:{d}{s}", .{ self.port, path }) catch return null;
        const resp = http.fetchBytesWithTimeout(a, &self.http_client, .{
            .url = url,
            .method = .GET,
            .user_agent = "zzig-staragent/1.0",
            .redirect_behavior = .unhandled,
        }, 5_000, 64) catch return null;
        return @backingInt(resp.status);
    }

    /// 请求星尘重启指定子服务。失败按层次分类返回（见 `Outcome`）。
    pub fn restart(self: *Client, service_name: []const u8) Outcome {
        const a = self.a;
        const url = std.fmt.allocPrint(
            a,
            "http://127.0.0.1:{d}/RestartService?serviceName={s}",
            .{ self.port, service_name },
        ) catch return .{ .connect_failed = "URL 分配失败" };

        const resp = http.fetchBytesWithTimeout(a, &self.http_client, .{
            .url = url,
            .method = .GET,
            .user_agent = "zzig-staragent/1.0",
            .redirect_behavior = .unhandled,
        }, 15_000, 100) catch |err| {
            return switch (err) {
                error.TlsInitializationFailed, error.CertificateBundleLoadFailure => .{ .not_plain_http = @errorName(err) },
                error.RequestTimeout => .timeout,
                else => .{ .connect_failed = @errorName(err) },
            };
        };

        if (resp.status.class() == .redirect) return .{ .need_https = @backingInt(resp.status) };

        // 星尘返回 `{"Success":true,"Message":"服务重启成功","ServiceName":"..."}`
        // ★ 字段首字母是**大写**且可能带空格 → 去空白 + 转小写再查 `"success":true`。
        const compact = a.alloc(u8, resp.body.len) catch return .{ .rejected = resp.body };
        var n: usize = 0;
        for (resp.body) |ch| {
            if (ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n') continue;
            compact[n] = std.ascii.toLower(ch);
            n += 1;
        }
        if (std.mem.indexOf(u8, compact[0..n], "\"success\":true") != null) return .{ .ok = resp.body };
        return .{ .rejected = resp.body };
    }
};

/// 在星尘返回的名字里找与 `wanted` 等价的（大小写不敏感；`wanted` 可带或不带扩展名）。
/// 命中返回星尘里的**实际名字**，供调用方按真名重启。
pub fn matchService(wanted: []const u8, names: []const []const u8) ?[]const u8 {
    const eqIgnoreCase = std.ascii.eqlIgnoreCase;
    for (names) |n| {
        if (eqIgnoreCase(n, wanted)) return n;
    }
    // 去掉 `.exe` 再比一次（星尘里可能登记成带扩展名的形式）
    const base = if (std.mem.endsWith(u8, wanted, ".exe")) wanted[0 .. wanted.len - 4] else wanted;
    for (names) |n| {
        const nb = if (std.mem.endsWith(u8, n, ".exe")) n[0 .. n.len - 4] else n;
        if (eqIgnoreCase(nb, base)) return n;
    }
    return null;
}

// ─────────────────────── 本地 UDP RPC（绕开 TLS / 301）───────────────────────
//
// 星尘的 `<LocalPort>` 同时是 **UDP 控制端口**（HTTP 只是 Web 面板）；UDP 不走 TLS，
// 所以不管星尘开没开 HTTPS、放行配置是否生效，重启都能走这条通道。
//
// 报文与 `DH.RustBase::net::api_rpc`（C# StarAgent 字节级互通）一致：
//   头：[flag=(mode<<6)|1][seq][u16LE len]（len==0xFFFF 时跟 u32LE 扩展）
//   请求 payload：[7bit actionLen][action][u32LE argsLen][argsJson]
//   响应 payload：[7bit actionLen][action]（错误模式再跟 i32LE）[u32LE dataLen][dataJson]

/// 重启子服务的动作名（与 C# / Rust 星尘一致）。
pub const rpc_restart_action = "RestartService";

/// 业务结果（对应 C# `ServiceOperationResult`）。
pub const RpcReply = struct {
    success: bool,
    message: []const u8 = "",
    service_name: []const u8 = "",
};

/// UDP RPC 调用结果（按层次分类，便于调用方给准确文案）。
pub const RpcOutcome = union(enum) {
    ok: RpcReply,
    /// 星尘回了但业务失败（服务不存在等）
    rejected: RpcReply,
    /// 超时未收到响应
    timeout,
    /// 报文**已发出**，但本环境不支持并发、无法等待确认（不假装成功，由调用方决定怎么说）
    unconfirmed,
    /// 发送/接收失败（无 UDP 服务、权限、地址错误等）
    failed: []const u8,
    /// 收到报文但解析不了（版本不匹配/非星尘端口）
    bad_reply: []const u8,
};

fn append7bit(list: *std.ArrayListUnmanaged(u8), a: std.mem.Allocator, value: u32) !void {
    var v = value;
    while (true) {
        var b: u8 = @intCast(v & 0x7F);
        v >>= 7;
        if (v != 0) b |= 0x80;
        try list.append(a, b);
        if (v == 0) break;
    }
}

fn read7bit(data: []const u8, pos: *usize) ?u32 {
    var shift: u5 = 0;
    var acc: u32 = 0;
    while (true) {
        if (pos.* >= data.len) return null;
        const b = data[pos.*];
        pos.* += 1;
        acc |= @as(u32, b & 0x7F) << shift;
        if (b & 0x80 == 0) return acc;
        if (shift > 21) return null;
        shift += 7;
    }
}

fn appendU32Le(list: *std.ArrayListUnmanaged(u8), a: std.mem.Allocator, v: u32) !void {
    var buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &buf, v, .little);
    try list.appendSlice(a, &buf);
}

fn readU32Le(data: []const u8, pos: *usize) ?u32 {
    if (pos.* + 4 > data.len) return null;
    const v = std.mem.readInt(u32, data[pos.*..][0..4], .little);
    pos.* += 4;
    return v;
}

/// 构建 UDP RPC 请求报文（纯函数，可单测）。
pub fn buildRpcRequest(a: std.mem.Allocator, action: []const u8, args_json: []const u8) ![]u8 {
    var payload: std.ArrayListUnmanaged(u8) = .empty;
    defer payload.deinit(a);
    try append7bit(&payload, a, @intCast(action.len));
    try payload.appendSlice(a, action);
    try appendU32Le(&payload, a, @intCast(args_json.len));
    try payload.appendSlice(a, args_json);

    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(a);
    try out.append(a, 0x01); // mode=0（请求）| kind=1（packet）
    try out.append(a, 1); // seq
    if (payload.items.len >= 0xFFFF) {
        try out.appendSlice(a, &[_]u8{ 0xFF, 0xFF });
        try appendU32Le(&out, a, @intCast(payload.items.len));
    } else {
        var lb: [2]u8 = undefined;
        std.mem.writeInt(u16, &lb, @intCast(payload.items.len), .little);
        try out.appendSlice(a, &lb);
    }
    try out.appendSlice(a, payload.items);
    return out.toOwnedSlice(a);
}

/// 解析 UDP RPC 响应报文（纯函数，可单测）。`Success` 字段缺席即 false（对齐 C# 序列化语义）。
pub fn parseRpcReply(a: std.mem.Allocator, bytes: []const u8) ?RpcReply {
    if (bytes.len < 4) return null;
    const mode = bytes[0] >> 6;
    if (mode != 2 and mode != 3) return null;
    var len: usize = std.mem.readInt(u16, bytes[2..4], .little);
    var off: usize = 4;
    if (len == 0xFFFF) {
        if (bytes.len < 8) return null;
        len = std.mem.readInt(u32, bytes[4..8], .little);
        off = 8;
    }
    if (bytes.len < off + len) return null;
    const payload = bytes[off .. off + len];

    var pos: usize = 0;
    const action_len = read7bit(payload, &pos) orelse return null;
    if (pos + action_len > payload.len) return null;
    pos += action_len;
    if (mode == 3) {
        if (pos + 4 > payload.len) return null;
        pos += 4; // 错误码
    }

    var reply = RpcReply{ .success = mode == 2 };
    if (readU32Le(payload, &pos)) |dl| {
        if (dl > 0 and pos + dl <= payload.len) {
            const json = payload[pos .. pos + dl];
            if (std.json.parseFromSlice(std.json.Value, a, json, .{})) |parsed| {
                defer parsed.deinit();
                if (parsed.value == .object) {
                    const obj = parsed.value.object;
                    var has_success = false;
                    inline for (.{ "Success", "success" }) |k| {
                        if (obj.get(k)) |v| {
                            if (v == .bool) {
                                reply.success = v.bool;
                                has_success = true;
                            }
                        }
                    }
                    if (!has_success) reply.success = false;
                    inline for (.{ "Message", "message" }) |k| {
                        if (obj.get(k)) |v| {
                            if (v == .string) reply.message = a.dupe(u8, v.string) catch "";
                        }
                    }
                    inline for (.{ "ServiceName", "serviceName" }) |k| {
                        if (obj.get(k)) |v| {
                            if (v == .string) reply.service_name = a.dupe(u8, v.string) catch "";
                        }
                    }
                }
            } else |_| {
                reply.message = a.dupe(u8, json) catch "";
            }
        }
    }
    return reply;
}

const RecvState = struct {
    msg: ?std.Io.net.IncomingMessage = null,
    err: ?anyerror = null,
    done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
};

fn recvWorker(sock: *const std.Io.net.Socket, io: std.Io, buf: []u8, st: *RecvState) void {
    defer st.done.store(true, .release);
    const msg = sock.receive(io, buf) catch |err| {
        st.err = err;
        return;
    };
    st.msg = msg;
}

/// 走 UDP 调星尘本地 RPC（**不受 HTTPS/301 影响**）。`timeout_ms` 为整体等待上限。
///
/// ⚠️ 为什么不用 `sendTimeout` / `receiveTimeout`：
/// 这两个 API 内部走 `io.operateTimeout`，**要求 io 具备并发能力**；而本生态默认 io 是
/// `std.Io.Threaded.global_single_threaded`（`compat.zig:8`），实测直接返回
/// `error.ConcurrencyUnavailable`（2026-12-03 线上：「重启：UDP RPC 失败（端口 5501，ConcurrencyUnavailable）」）。
/// 自建 `Threaded` io 也一样报错，所以这里改成：
///   ① `sock.send`（UDP 发送瞬时返回，不依赖并发）；
///   ② 收包放到 `io.concurrent` 里，主线程轮询完成标志 + 自己算超时；
///   ③ 环境连并发都不支持 → 返回 `.unconfirmed`（**只保证已发出**，由调用方如实告知用户）。
pub fn rpcInvoke(
    a: std.mem.Allocator,
    port: u16,
    action: []const u8,
    args_json: []const u8,
    timeout_ms: u64,
) RpcOutcome {
    const req = buildRpcRequest(a, action, args_json) catch return .{ .failed = "报文分配失败" };

    var threaded = std.Io.Threaded.init(std.heap.page_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const target: std.Io.net.IpAddress = .{ .ip4 = std.Io.net.Ip4Address.loopback(port) };
    // ★ 本地必须绑**任意端口（0）**，绝不能绑 `port`：
    //   星尘自己就在 `port` 的 UDP 上监听，本地再绑同一端口会直接 `AddressInUse`。
    //   2026-12-03 线上实测踩到：日志「重启：UDP RPC 失败（端口 5501，AddressInUse），改用 HTTP 流程」。
    const local: std.Io.net.IpAddress = .{ .ip4 = std.Io.net.Ip4Address.loopback(localBindPort(port)) };
    const sock = local.bind(io, .{ .mode = .dgram }) catch |err| return .{ .failed = @errorName(err) };
    defer sock.close(io);

    sock.send(io, &target, req) catch |err| return .{ .failed = @errorName(err) };

    const buf = a.alloc(u8, 64 * 1024) catch return .{ .failed = "响应缓冲分配失败" };
    var state = RecvState{};
    // `io.concurrent` 的错误集合只有 `ConcurrencyUnavailable`（+ 个别实现可能 OOM）
    var future = io.concurrent(recvWorker, .{ &sock, io, buf, &state }) catch |err| {
        if (err == error.ConcurrencyUnavailable) return .unconfirmed;
        return .{ .failed = @errorName(err) };
    };

    const deadline = compat.nanoTimestamp() + @as(i128, @intCast(timeout_ms)) * std.time.ns_per_ms;
    while (!state.done.load(.acquire)) {
        if (compat.nanoTimestamp() >= deadline) {
            future.cancel(io);
            return .timeout;
        }
        compat.sleep(20 * std.time.ns_per_ms);
    }
    future.await(io);

    if (state.err) |err| return .{ .failed = @errorName(err) };
    const msg = state.msg orelse return .{ .failed = "无响应数据" };
    const reply = parseRpcReply(a, msg.data) orelse return .{ .bad_reply = "响应无法解析" };
    return if (reply.success) .{ .ok = reply } else .{ .rejected = reply };
}

/// UDP 客户端**本地**绑定端口：恒为 0（系统分配任意空闲端口）。
///
/// 抽成函数是为了让单测能守住这条口径——把这里改成 `remote_port` 就是 2026-12-03 那次事故
/// （星尘占着该端口，`bind` 直接 `AddressInUse`，UDP 通道永远走不通）。
pub fn localBindPort(remote_port: u16) u16 {
    _ = remote_port;
    return 0;
}

/// 走 UDP 让星尘重启指定子服务。
pub fn restartViaRpc(a: std.mem.Allocator, port: u16, service: []const u8) RpcOutcome {
    const args = std.fmt.allocPrint(a, "{{\"serviceName\":\"{s}\"}}", .{service}) catch
        return .{ .failed = "参数分配失败" };
    return rpcInvoke(a, port, rpc_restart_action, args, 20_000);
}

// ───────────────────────────── 单测 ─────────────────────────────

test "parseConfig：LocalPort / Tls / 明文放行键" {
    const text =
        \\<?xml version="1.0" encoding="utf-8"?>
        \\<Config>
        \\  <LocalPort>5599</LocalPort>
        \\  <Tls>true</Tls>
        \\</Config>
    ;
    const cfg = parseConfig(text);
    try std.testing.expectEqual(@as(u16, 5599), cfg.local_port);
    try std.testing.expect(cfg.tls);
    try std.testing.expect(!cfg.loopback_plain);
}

test "parseConfig：Tls=false 且已放行回环明文" {
    const text = "<LocalPort>5501</LocalPort><Tls>false</Tls>" ++
        "<PlainAllowLoopbackPrefixes>/ipdb;/RestartService;/star</PlainAllowLoopbackPrefixes>";
    const cfg = parseConfig(text);
    try std.testing.expectEqual(@as(u16, 5501), cfg.local_port);
    try std.testing.expect(!cfg.tls);
    try std.testing.expect(cfg.loopback_plain);
}

test "parseConfig：只有 /ipdb 不算放行（默认值就是它）" {
    const text = "<Tls>true</Tls><PlainAllowLoopbackPrefixes>/ipdb</PlainAllowLoopbackPrefixes>";
    const cfg = parseConfig(text);
    try std.testing.expect(cfg.tls);
    try std.testing.expect(!cfg.loopback_plain);
    try std.testing.expect(needLoopbackPlain(cfg));
}

test "parseConfig：缺字段时不炸（0 / false）" {
    const cfg = parseConfig("<Config></Config>");
    try std.testing.expectEqual(@as(u16, 0), cfg.local_port);
    try std.testing.expect(!cfg.tls);
    try std.testing.expect(!cfg.loopback_plain);
}

test "matchService：大小写与 .exe 后缀都能对上" {
    const names = [_][]const u8{ "Other", "HlktechFenLiu.exe" };
    try std.testing.expectEqualStrings("HlktechFenLiu.exe", matchService("hlktechfenliu", &names).?);
    try std.testing.expectEqualStrings("HlktechFenLiu.exe", matchService("HlktechFenLiu", &names).?);
    try std.testing.expect(matchService("NotThere", &names) == null);
}

test "needLoopbackPlain：只有 Tls=true 且未放行才需要" {
    try std.testing.expect(needLoopbackPlain(.{ .tls = true, .loopback_plain = false }));
    try std.testing.expect(!needLoopbackPlain(.{ .tls = true, .loopback_plain = true }));
    try std.testing.expect(!needLoopbackPlain(.{ .tls = false, .loopback_plain = false }));
}

test "config_snippet：含两个标准键且默认端口一致" {
    try std.testing.expect(std.mem.indexOf(u8, config_snippet, config_key_port) != null);
    try std.testing.expect(std.mem.indexOf(u8, config_snippet, config_key_service) != null);
    try std.testing.expect(std.mem.indexOf(u8, config_snippet, "StarAgentPort = 5501") != null);
    // 片段里的默认值与 default_port 必须同步（改一个忘另一个会让「未手改」判定失效）
    var buf: [48]u8 = undefined;
    const expect_line = std.fmt.bufPrint(&buf, "{s} = {d}", .{ config_key_port, default_port }) catch unreachable;
    try std.testing.expect(std.mem.indexOf(u8, config_snippet, expect_line) != null);
}

test "isDefaultPort：默认 5501 才算未手改" {
    try std.testing.expect(isDefaultPort(5501));
    try std.testing.expect(!isDefaultPort(5502));
    try std.testing.expect(!isDefaultPort(0));
}

test "addLoopbackPlainText：已有值则合并（不插重复标签）" {
    const input = "<StarAgent>\n  <PlainAllowLoopbackPrefixes>/ipdb</PlainAllowLoopbackPrefixes>\n</StarAgent>\n";
    const got = try addLoopbackPlainText(std.testing.allocator, input);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings(
        "<StarAgent>\n  <PlainAllowLoopbackPrefixes>/ipdb;/RestartService;/star</PlainAllowLoopbackPrefixes>\n</StarAgent>\n",
        got,
    );
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, got, "</PlainAllowLoopbackPrefixes>"));
}

test "addLoopbackPlainText：保留用户额外前缀" {
    const input = "<Config><PlainAllowLoopbackPrefixes>/ipdb;/health</PlainAllowLoopbackPrefixes></Config>";
    const got = try addLoopbackPlainText(std.testing.allocator, input);
    defer std.testing.allocator.free(got);
    try std.testing.expect(std.mem.indexOf(u8, got, "/ipdb;/RestartService;/star;/health") != null);
}

test "addLoopbackPlainText：已含所需前缀时幂等" {
    const input = "<StarAgent>\n  <PlainAllowLoopbackPrefixes>/ipdb;/star;/RestartService</PlainAllowLoopbackPrefixes>\n</StarAgent>\n";
    const got = try addLoopbackPlainText(std.testing.allocator, input);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings(input, got);
}

test "addLoopbackPlainText：没有该项时插在 </StarAgent> 之前" {
    const input = "<StarAgent>\n  <LocalPort>5599</LocalPort>\n</StarAgent>\n";
    const got = try addLoopbackPlainText(std.testing.allocator, input);
    defer std.testing.allocator.free(got);
    try std.testing.expect(std.mem.indexOf(u8, got, plain_loopback_line).? < std.mem.indexOf(u8, got, "</StarAgent>").?);
}

// ── UDP RPC：报文的编码/解码（纯函数）──

/// 构造一个星尘风格的响应报文，供解析测试。
fn makeRpcReply(a: std.mem.Allocator, mode: u8, action: []const u8, json: []const u8) ![]u8 {
    var payload: std.ArrayListUnmanaged(u8) = .empty;
    defer payload.deinit(a);
    try append7bit(&payload, a, @intCast(action.len));
    try payload.appendSlice(a, action);
    if (mode == 3) {
        var code: [4]u8 = undefined;
        std.mem.writeInt(i32, &code, 500, .little);
        try payload.appendSlice(a, &code);
    }
    try appendU32Le(&payload, a, @intCast(json.len));
    try payload.appendSlice(a, json);

    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(a);
    try out.append(a, (mode << 6) | 0x01);
    try out.append(a, 1);
    var lb: [2]u8 = undefined;
    std.mem.writeInt(u16, &lb, @intCast(payload.items.len), .little);
    try out.appendSlice(a, &lb);
    try out.appendSlice(a, payload.items);
    return out.toOwnedSlice(a);
}

test "buildRpcRequest：头/序号/7bit 动作名/参数长度" {
    const req = try buildRpcRequest(std.testing.allocator, rpc_restart_action, "{\"serviceName\":\"X\"}");
    defer std.testing.allocator.free(req);
    // flag=(0<<6)|1=1，seq=1
    try std.testing.expectEqual(@as(u8, 0x01), req[0]);
    try std.testing.expectEqual(@as(u8, 1), req[1]);
    // action 长度 = 1 字节 7bit
    try std.testing.expectEqual(@as(u8, @intCast(rpc_restart_action.len)), req[4]);
    try std.testing.expectEqualStrings(rpc_restart_action, req[5 .. 5 + rpc_restart_action.len]);
    const args_len = std.mem.readInt(u32, req[5 + rpc_restart_action.len ..][0..4], .little);
    try std.testing.expectEqual(@as(u32, 19), args_len); // {"serviceName":"X"}
}

test "parseRpcReply：Success=true 与中文消息" {
    const a = std.testing.allocator;
    const bytes = try makeRpcReply(a, 2, rpc_restart_action, "{\"Success\":true,\"Message\":\"服务重启成功\",\"ServiceName\":\"HlktechFenLiu\"}");
    defer a.free(bytes);
    const reply = parseRpcReply(a, bytes) orelse return error.ParseFailed;
    defer {
        if (reply.message.len > 0) a.free(reply.message);
        if (reply.service_name.len > 0) a.free(reply.service_name);
    }
    try std.testing.expect(reply.success);
    try std.testing.expectEqualStrings("服务重启成功", reply.message);
    try std.testing.expectEqualStrings("HlktechFenLiu", reply.service_name);
}

test "parseRpcReply：Success 缺席即失败（C# 省略默认值语义）" {
    const a = std.testing.allocator;
    const bytes = try makeRpcReply(a, 2, rpc_restart_action, "{\"Message\":\"服务不存在\",\"ServiceName\":\"X\"}");
    defer a.free(bytes);
    const reply = parseRpcReply(a, bytes) orelse return error.ParseFailed;
    defer {
        if (reply.message.len > 0) a.free(reply.message);
        if (reply.service_name.len > 0) a.free(reply.service_name);
    }
    try std.testing.expect(!reply.success);
    try std.testing.expectEqualStrings("服务不存在", reply.message);
}

test "parseRpcReply：错误模式（mode=3）带 i32 错误码" {
    const a = std.testing.allocator;
    const bytes = try makeRpcReply(a, 3, rpc_restart_action, "{\"Message\":\"boom\"}");
    defer a.free(bytes);
    const reply = parseRpcReply(a, bytes) orelse return error.ParseFailed;
    defer {
        if (reply.message.len > 0) a.free(reply.message);
        if (reply.service_name.len > 0) a.free(reply.service_name);
    }
    try std.testing.expect(!reply.success);
    try std.testing.expectEqualStrings("boom", reply.message);
}

test "localBindPort：本地端口必须是 0（不能绑星尘端口，否则 AddressInUse）" {
    // 2026-12-03 线上事故：把本地 socket 绑到 5501（星尘自己就在该 UDP 端口监听）
    // → bind 直接 AddressInUse → UDP 通道永远走不通 → 回落 HTTP → 页面只看到「服务器处理异常」。
    try std.testing.expectEqual(@as(u16, 0), localBindPort(5501));
    try std.testing.expect(localBindPort(5501) != 5501);
    try std.testing.expectEqual(@as(u16, 0), localBindPort(0));
}
