//! ACME v2 客户端（RFC 8555）。
//!
//! 设计要点：
//! - **传输层可注入**（`Transport`）：生产用 `transport_std.zig`（`std.http.Client` + TLS），
//!   单元测试用脚本化假服务（见文件末尾），所以核心逻辑（JWS / nonce / kid / POST-as-GET / 状态机）离线可测。
//! - **单次查询，不做阻塞等待**：`getOrder` / `getAuthorization` 只发一次请求，轮询节奏与次数上限
//!   由调用方（调度器）控制 —— 符合「禁止阻塞、任何命令都要有上限」的口径。
//! - 每次响应都吃 `Replay-Nonce`；`badNonce`（400 + urn:ietf:params:acme:error:badNonce）自动重试一次。
//! - 所有字符串都分配在客户端自带 arena 里，`deinit()` 一次释放。

const std = @import("std");
const jws = @import("jws.zig");
const Ecdsa = std.crypto.sign.ecdsa.EcdsaP256Sha256;
const KeyPair = Ecdsa.KeyPair;

pub const Method = enum { GET, HEAD, POST };

pub const Request = struct {
    method: Method,
    url: []const u8,
    body: ?[]const u8 = null,
    content_type: ?[]const u8 = null,
};

pub const Header = struct { name: []const u8, value: []const u8 };

pub const Response = struct {
    status: u16,
    body: []u8,
    headers: []Header,

    /// 头名大小写不敏感查值。
    pub fn header(self: Response, name: []const u8) ?[]const u8 {
        for (self.headers) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
        }
        return null;
    }
};

pub const Transport = struct {
    ctx: *anyopaque,
    call: *const fn (ctx: *anyopaque, a: std.mem.Allocator, req: Request) anyerror!Response,
};

/// 解析 `Retry-After`（RFC 9110 §10.2.3）—— **只认「整数秒」写法**；
/// HTTP-date 写法与垃圾一律返回 `null`（调用方退回自己的退避：1s、2s…）。
///
/// 为什么只认秒：ACME 的 429 / 503 都是服务器自己算的「几秒后再来」，见到的都是整数秒；
/// HTTP-date 要解析 IMF-fixdate + 时钟对齐，收益低、易错。
pub fn retryAfterSecs(resp: Response) ?u32 {
    const v = resp.header("Retry-After") orelse return null;
    const t = std.mem.trim(u8, v, " \t\r\n");
    if (t.len == 0) return null;
    return std.fmt.parseInt(u32, t, 10) catch null;
}

/// 睡觉的可注入接口：`acme.Client` 自己不带 io / 定时器（纯协议层，方便单测）
pub const Sleeper = struct {
    ctx: *anyopaque,
    /// 睡 `ms` 毫秒（实现里就是 `zzig.compat.sleep` / 测试里记数组）
    sleep_ms: *const fn (ctx: *anyopaque, ms: u32) void,
};

pub const Error = error{
    AcmeBadStatus,
    AcmeBadJson,
    AcmeMissingField,
    NoNonce,
};

pub const Status = enum { pending, ready, processing, valid, invalid, revoked, expired, deactivated, unknown };

fn parseStatus(s: []const u8) Status {
    const info = @typeInfo(Status).@"enum";
    inline for (info.field_names, info.field_values) |name, value| {
        if (std.mem.eql(u8, s, name)) return @fromBackingInt(@intCast(value));
    }
    return .unknown;
}

pub const Directory = struct {
    new_nonce: []const u8,
    new_account: []const u8,
    new_order: []const u8,
    revoke_cert: []const u8 = "",
};

pub const Order = struct {
    url: []const u8,
    status: Status = .unknown,
    finalize_url: []const u8 = "",
    certificate_url: []const u8 = "",
    authorizations: []const []const u8 = &.{},
};

pub const Challenge = struct {
    type: []const u8 = "",
    url: []const u8 = "",
    status: Status = .unknown,
    token: []const u8 = "",
    error_hint: []const u8 = "",
};

pub const Authorization = struct {
    url: []const u8,
    status: Status = .unknown,
    identifier: []const u8 = "",
    wildcard: bool = false,
    challenges: []const Challenge = &.{},

    pub fn findChallenge(self: Authorization, kind: []const u8) ?Challenge {
        for (self.challenges) |c| {
            if (std.mem.eql(u8, c.type, kind)) return c;
        }
        return null;
    }
};

/// HTTP-01 的 `keyAuthorization` = `token + "." + thumbprint`。
pub fn keyAuthorization(a: std.mem.Allocator, token: []const u8, thumbprint_b64: []const u8) ![]u8 {
    return std.fmt.allocPrint(a, "{s}.{s}", .{ token, thumbprint_b64 });
}

/// DNS-01 的 TXT 值 = `base64url(SHA-256(keyAuthorization))`。
pub fn dns01TxtValue(a: std.mem.Allocator, key_authorization: []const u8) ![]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(key_authorization, &digest, .{});
    return jws.b64urlAlloc(a, &digest);
}

/// DNS-01 记录名 = `_acme-challenge.<去掉通配符前缀的域名>`。
pub fn dns01RecordName(a: std.mem.Allocator, domain: []const u8) ![]u8 {
    const d = if (std.mem.startsWith(u8, domain, "*.")) domain[2..] else domain;
    return std.fmt.allocPrint(a, "_acme-challenge.{s}", .{d});
}

pub const Client = struct {
    arena: std.heap.ArenaAllocator,
    t: Transport,
    directory_url: []const u8,
    kp: KeyPair,
    jwk: jws.Jwk,
    dir: ?Directory = null,
    nonce: ?[]const u8 = null,
    kid: ?[]const u8 = null,
    /// 最近一次失败的说明（做什么 + 为什么 + 上下文），日志直接用
    last_error: []const u8 = "",
    /// §57：**429 / 503 时按 `Retry-After` 退避再试**。`null` = 不退避（行为与以前一模一样）
    sleeper: ?Sleeper = null,
    /// 单次退避的上限（秒）：`Retry-After` 再大也只睡这么多（别被对端指挥着睡一小时）
    retry_after_cap_secs: u32 = 30,
    /// 一条请求最多因 429 / 503 退避重试几次（退避完还失败就把响应交给上层判错）
    retry_after_max: u8 = 2,

    pub fn init(backing: std.mem.Allocator, t: Transport, directory_url: []const u8, kp: KeyPair) !Client {
        // 注意：不能在结构体字面量里「先拷 .arena 再分配」——字段按顺序求值，
        // 那样 arena 的 used_list 会被拷成空，后续分配变成泄漏（实测漏 1 块）。
        // 所以先落地，再用 &self.arena 分配。
        var self = Client{
            .arena = std.heap.ArenaAllocator.init(backing),
            .t = t,
            .directory_url = &.{},
            .kp = kp,
            .jwk = jws.Jwk.fromPublicKey(kp.public_key),
        };
        self.directory_url = try self.a().dupe(u8, directory_url);
        return self;
    }

    pub fn deinit(self: *Client) void {
        self.arena.deinit();
        self.* = undefined;
    }

    fn a(self: *Client) std.mem.Allocator {
        return self.arena.allocator();
    }

    fn snippet(body: []const u8) []const u8 {
        return if (body.len > 200) body[0..200] else body;
    }

    fn fail(self: *Client, resp: Response, what: []const u8) anyerror {
        var type_str: []const u8 = "";
        var detail: []const u8 = snippet(resp.body);
        if (std.json.parseFromSlice(std.json.Value, self.a(), resp.body, .{})) |parsed| {
            if (strField(parsed.value, "type")) |t| type_str = try self.a().dupe(u8, t);
            if (strField(parsed.value, "detail")) |d| detail = try self.a().dupe(u8, d);
        } else |_| {}

        self.last_error = std.fmt.allocPrint(
            self.a(),
            "ACME {s} 失败（HTTP {d}）：{s}{s}{s}",
            .{ what, resp.status, type_str, if (type_str.len > 0) " " else "", detail },
        ) catch "ACME 请求失败";
        return Error.AcmeBadStatus;
    }

    fn missing(self: *Client, what: []const u8) Error {
        self.last_error = std.fmt.allocPrint(self.a(), "ACME 响应缺少字段：{s}", .{what}) catch "ACME 响应缺少字段";
        return Error.AcmeMissingField;
    }

    fn parseJson(self: *Client, body: []const u8) !std.json.Value {
        const parsed = std.json.parseFromSlice(std.json.Value, self.a(), body, .{}) catch {
            self.last_error = std.fmt.allocPrint(
                self.a(),
                "ACME 响应不是合法 JSON（{d} 字节，片段：{s}）",
                .{ body.len, snippet(body) },
            ) catch "ACME 响应不是合法 JSON";
            return Error.AcmeBadJson;
        };
        // 不 deinit：解析结果都在客户端 arena 里，deinit() 时统一释放
        return parsed.value;
    }

    // ———— 基础请求 ————

    fn absorbNonce(self: *Client, resp: Response) !void {
        if (resp.header("Replay-Nonce")) |n| {
            self.nonce = try self.a().dupe(u8, n);
        }
    }

    /// 取一个可用的 nonce（一次性，用完即弃）。
    fn takeNonce(self: *Client) ![]const u8 {
        if (self.nonce) |n| {
            self.nonce = null;
            return n;
        }
        try self.fetchNonce();
        const n = self.nonce orelse return Error.NoNonce;
        self.nonce = null;
        return n;
    }

    /// HEAD `newNonce` 取一个新的 nonce。
    pub fn fetchNonce(self: *Client) !void {
        const d = try self.ensureDirectory();
        const resp = try self.t.call(self.t.ctx, self.a(), .{ .method = .HEAD, .url = d.new_nonce });
        try self.absorbNonce(resp);
        if (self.nonce == null) {
            self.last_error = std.fmt.allocPrint(
                self.a(),
                "ACME HEAD newNonce 没有返回 Replay-Nonce（HTTP {d}，url={s}）",
                .{ resp.status, d.new_nonce },
            ) catch "缺 Replay-Nonce";
            return Error.NoNonce;
        }
    }

    pub fn ensureDirectory(self: *Client) !Directory {
        if (self.dir) |d| return d;
        const resp = try self.t.call(self.t.ctx, self.a(), .{ .method = .GET, .url = self.directory_url });
        try self.absorbNonce(resp);
        if (resp.status != 200) return self.fail(resp, "GET directory");

        const v = try self.parseJson(resp.body);
        const nn = strField(v, "newNonce") orelse return self.missing("newNonce");
        const na = strField(v, "newAccount") orelse return self.missing("newAccount");
        const no = strField(v, "newOrder") orelse return self.missing("newOrder");
        const d = Directory{
            .new_nonce = try self.a().dupe(u8, nn),
            .new_account = try self.a().dupe(u8, na),
            .new_order = try self.a().dupe(u8, no),
            .revoke_cert = if (strField(v, "revokeCert")) |s| try self.a().dupe(u8, s) else "",
        };
        self.dir = d;
        return d;
    }

    /// 发一次 JWS POST。两种自动重试（**各记各的**，互不挤占）：
    /// - `badNonce`（RFC 8555 §6.5）：重签一次（换新 nonce）；
    /// - §57 **429 / 503（限流）**：有 `sleeper` 就按 `Retry-After`（缺则 1s、2s…）**先睡再重签**，
    ///   最多 `retry_after_max` 次；单次睡眠不超过 `retry_after_cap_secs`。
    fn post(self: *Client, url: []const u8, payload_json: []const u8, use_jwk: bool) !Response {
        var nonce_retried = false;
        var rate_retries: u8 = 0;
        while (true) {
            const nonce = try self.takeNonce();
            const signed = try jws.signFlattened(self.a(), self.kp, .{
                .url = url,
                .nonce = nonce,
                .kid = if (use_jwk) null else self.kid,
            }, payload_json);
            const body = try signed.toJsonAlloc(self.a());
            const resp = try self.t.call(self.t.ctx, self.a(), .{
                .method = .POST,
                .url = url,
                .body = body,
                .content_type = "application/jose+json",
            });
            try self.absorbNonce(resp);
            if (resp.status >= 400 and !nonce_retried and isBadNonce(resp.body)) {
                nonce_retried = true;
                continue;
            }
            if (resp.status == 429 or resp.status == 503) {
                if (self.sleeper) |sl| {
                    if (rate_retries < self.retry_after_max) {
                        const want = retryAfterSecs(resp) orelse (@as(u32, 1) << @as(u5, @intCast(rate_retries)));
                        const wait = @min(want, self.retry_after_cap_secs);
                        std.log.warn("ACME 请求被限流（HTTP {d}）：等 {d}s 后重试（第 {d}/{d} 次；url={s}）", .{
                            resp.status, wait, rate_retries + 1, self.retry_after_max, url,
                        });
                        if (wait > 0) sl.sleep_ms(sl.ctx, wait * 1000);
                        rate_retries += 1;
                        continue;
                    }
                }
            }
            return resp;
        }
    }

    // ———— 账户 ————

    /// 注册（或找回）账户；成功后 `kid` = 响应头 `Location`。
    pub fn newAccount(self: *Client, contacts: []const []const u8, tos_agreed: bool) !void {
        const d = try self.ensureDirectory();
        var p: std.ArrayList(u8) = .empty;
        try p.appendSlice(self.a(), "{\"termsOfServiceAgreed\":");
        try p.appendSlice(self.a(), if (tos_agreed) "true" else "false");
        if (contacts.len > 0) {
            try p.appendSlice(self.a(), ",\"contact\":[");
            for (contacts, 0..) |c, i| {
                if (i > 0) try p.append(self.a(), ',');
                try p.append(self.a(), '"');
                try jws.jsonEscapeAppend(self.a(), &p, c);
                try p.append(self.a(), '"');
            }
            try p.append(self.a(), ']');
        }
        try p.append(self.a(), '}');

        const resp = try self.post(d.new_account, p.items, true);
        if (resp.status != 200 and resp.status != 201) return self.fail(resp, "POST newAccount");
        const loc = resp.header("Location") orelse return self.missing("Location（账户 URL）");
        self.kid = try self.a().dupe(u8, loc);
    }

    // ———— 订单 ————

    pub fn newOrder(self: *Client, domains: []const []const u8) !Order {
        const d = try self.ensureDirectory();
        var p: std.ArrayList(u8) = .empty;
        try p.appendSlice(self.a(), "{\"identifiers\":[");
        for (domains, 0..) |dom, i| {
            if (i > 0) try p.append(self.a(), ',');
            try p.appendSlice(self.a(), "{\"type\":\"dns\",\"value\":\"");
            try jws.jsonEscapeAppend(self.a(), &p, dom);
            try p.appendSlice(self.a(), "\"}");
        }
        try p.appendSlice(self.a(), "]}");

        const resp = try self.post(d.new_order, p.items, false);
        if (resp.status != 201) return self.fail(resp, "POST newOrder");
        const loc = resp.header("Location") orelse return self.missing("Location（订单 URL）");
        const url = try self.a().dupe(u8, loc);
        return try self.parseOrder(url, resp.body);
    }

    /// 单次查询订单状态（POST-as-GET，不阻塞）。
    pub fn getOrder(self: *Client, order_url: []const u8) !Order {
        const resp = try self.post(order_url, "", false);
        if (resp.status != 200) return self.fail(resp, "POST-as-GET order");
        return try self.parseOrder(order_url, resp.body);
    }

    fn parseOrder(self: *Client, url: []const u8, body: []const u8) !Order {
        const v = try self.parseJson(body);
        const st = strField(v, "status") orelse return self.missing("order.status");

        var authz: std.ArrayList([]const u8) = .empty;
        if (jsonField(v, "authorizations")) |arr| {
            if (arr == .array) {
                for (arr.array.items) |it| {
                    if (it == .string) try authz.append(self.a(), try self.a().dupe(u8, it.string));
                }
            }
        }

        return .{
            .url = url,
            .status = parseStatus(st),
            .finalize_url = if (strField(v, "finalize")) |s| try self.a().dupe(u8, s) else "",
            .certificate_url = if (strField(v, "certificate")) |s| try self.a().dupe(u8, s) else "",
            .authorizations = try authz.toOwnedSlice(self.a()),
        };
    }

    // ———— 授权 / 挑战 ————

    pub fn getAuthorization(self: *Client, url: []const u8) !Authorization {
        const resp = try self.post(url, "", false);
        if (resp.status != 200) return self.fail(resp, "POST-as-GET authorization");
        const v = try self.parseJson(resp.body);

        var ch: std.ArrayList(Challenge) = .empty;
        if (jsonField(v, "challenges")) |arr| {
            if (arr == .array) {
                for (arr.array.items) |it| {
                    if (it != .object) continue;
                    var c = Challenge{
                        .type = try self.dupeField(it, "type"),
                        .url = try self.dupeField(it, "url"),
                        .token = try self.dupeField(it, "token"),
                    };
                    if (strField(it, "status")) |s| c.status = parseStatus(s);
                    if (jsonField(it, "error")) |e| {
                        if (strField(e, "detail")) |d| c.error_hint = try self.a().dupe(u8, d);
                    }
                    try ch.append(self.a(), c);
                }
            }
        }

        var identifier: []const u8 = "";
        if (jsonField(v, "identifier")) |idv| {
            if (strField(idv, "value")) |s| identifier = try self.a().dupe(u8, s);
        }
        var wildcard = false;
        if (jsonField(v, "wildcard")) |w| {
            if (w == .bool) wildcard = w.bool;
        }

        return .{
            .url = url,
            .status = if (strField(v, "status")) |s| parseStatus(s) else .unknown,
            .identifier = identifier,
            .wildcard = wildcard,
            .challenges = try ch.toOwnedSlice(self.a()),
        };
    }

    /// 触发挑战校验（POST `{}`）。
    pub fn respondChallenge(self: *Client, challenge_url: []const u8) !void {
        const resp = try self.post(challenge_url, "{}", false);
        if (resp.status != 200) return self.fail(resp, "POST challenge");
    }

    // ———— 签发 / 取链 / 吊销 ————

    pub fn finalizeOrder(self: *Client, order: Order, csr_der: []const u8) !void {
        if (order.finalize_url.len == 0) return self.missing("order.finalize");
        const csr_b64 = try jws.b64urlAlloc(self.a(), csr_der);
        const payload = try std.fmt.allocPrint(self.a(), "{{\"csr\":\"{s}\"}}", .{csr_b64});
        const resp = try self.post(order.finalize_url, payload, false);
        if (resp.status != 200) return self.fail(resp, "POST finalize");
    }

    /// 取证书链（PEM 文本）。`cert_url` 取自 `order.certificate_url`。
    pub fn downloadCertificate(self: *Client, cert_url: []const u8) ![]const u8 {
        const resp = try self.post(cert_url, "", false);
        if (resp.status != 200) return self.fail(resp, "POST-as-GET certificate");
        return try self.a().dupe(u8, resp.body);
    }

    pub fn revokeCertificate(self: *Client, cert_der: []const u8, reason: ?u32) !void {
        const d = try self.ensureDirectory();
        if (d.revoke_cert.len == 0) return self.missing("directory.revokeCert");
        const b64 = try jws.b64urlAlloc(self.a(), cert_der);
        const payload = if (reason) |r|
            try std.fmt.allocPrint(self.a(), "{{\"certificate\":\"{s}\",\"reason\":{d}}}", .{ b64, r })
        else
            try std.fmt.allocPrint(self.a(), "{{\"certificate\":\"{s}\"}}", .{b64});
        const resp = try self.post(d.revoke_cert, payload, false);
        if (resp.status != 200) return self.fail(resp, "POST revokeCert");
    }

    fn dupeField(self: *Client, v: std.json.Value, key: []const u8) ![]const u8 {
        if (strField(v, key)) |s| return try self.a().dupe(u8, s);
        return "";
    }
};

// ———— JSON 取值小工具 ————

fn jsonField(v: std.json.Value, key: []const u8) ?std.json.Value {
    if (v != .object) return null;
    return v.object.get(key);
}

fn strField(v: std.json.Value, key: []const u8) ?[]const u8 {
    const f = jsonField(v, key) orelse return null;
    return switch (f) {
        .string => |s| s,
        else => null,
    };
}

fn isBadNonce(body: []const u8) bool {
    if (body.len == 0 or body.len > 4096) return false;
    const parsed = std.json.parseFromSlice(std.json.Value, std.heap.page_allocator, body, .{}) catch return false;
    defer parsed.deinit();
    const t = strField(parsed.value, "type") orelse return false;
    return std.mem.endsWith(u8, t, "badNonce");
}

// ———————————————————————— 测试（脚本化假 ACME 服务） ————————————————————————

const testutil = @import("testutil.zig");

const Fake = struct {
    base: []const u8 = "https://acme.test",
    nonce_seq: usize = 0,
    order_status: []const u8 = "pending",
    authz_status: []const u8 = "pending",
    order_queries: usize = 0,
    authz_queries: usize = 0,
    bad_nonce_once: bool = false,
    last_nonce: []const u8 = "",
    posts: usize = 0,
    last_kid: []const u8 = "",
    last_jwk_present: bool = false,
    last_url: []const u8 = "",

    fn url(self: *Fake, a: std.mem.Allocator, tail: []const u8) ![]u8 {
        return std.fmt.allocPrint(a, "{s}{s}", .{ self.base, tail });
    }

    fn hdrs(a: std.mem.Allocator, items: []const Header) ![]Header {
        const out = try a.alloc(Header, items.len);
        @memcpy(out, items);
        return out;
    }

    fn nextNonce(self: *Fake, a: std.mem.Allocator) ![]u8 {
        self.nonce_seq += 1;
        return std.fmt.allocPrint(a, "nonce-{d}", .{self.nonce_seq});
    }

    fn orderJson(self: *Fake, a: std.mem.Allocator) ![]u8 {
        const cert_field = if (std.mem.eql(u8, self.order_status, "valid"))
            try std.fmt.allocPrint(a, ",\"certificate\":\"{s}/cert/1\"", .{self.base})
        else
            "";
        return std.fmt.allocPrint(
            a,
            "{{\"status\":\"{s}\",\"finalize\":\"{s}/finalize/1\",\"authorizations\":[\"{s}/authz/1\"]{s}}}",
            .{ self.order_status, self.base, self.base, cert_field },
        );
    }

    fn authzJson(self: *Fake, a: std.mem.Allocator) ![]u8 {
        return std.fmt.allocPrint(
            a,
            "{{\"status\":\"{s}\",\"identifier\":{{\"type\":\"dns\",\"value\":\"example.com\"}}," ++
                "\"challenges\":[" ++
                "{{\"type\":\"http-01\",\"url\":\"{s}/challenge/1\",\"token\":\"tok-1\",\"status\":\"{s}\"}}," ++
                "{{\"type\":\"dns-01\",\"url\":\"{s}/challenge/2\",\"token\":\"tok-2\",\"status\":\"pending\"}}" ++
                "]}}",
            .{ self.authz_status, self.base, self.authz_status, self.base },
        );
    }

    fn call(ctx: *anyopaque, a: std.mem.Allocator, req: Request) anyerror!Response {
        const self: *Fake = @ptrCast(@alignCast(ctx));

        // 校验 JWS（只有 POST 才带）
        if (req.method == .POST) {
            self.posts += 1;
            const body = req.body orelse return error.TestUnexpectedResult;
            var parsed = try std.json.parseFromSlice(std.json.Value, a, body, .{});
            defer parsed.deinit();
            const prot = switch (parsed.value.object.get("protected") orelse return error.TestUnexpectedResult) {
                .string => |s| s,
                else => return error.TestUnexpectedResult,
            };
            const hdr_json = try jws.b64urlDecodeAlloc(a, prot);
            defer a.free(hdr_json);
            const hp = try std.json.parseFromSlice(std.json.Value, a, hdr_json, .{});
            defer hp.deinit();
            const obj = hp.value.object;
            self.last_jwk_present = obj.get("jwk") != null;
            self.last_kid = switch (obj.get("kid") orelse .null) {
                .string => |s| try a.dupe(u8, s),
                else => "",
            };
            self.last_url = switch (obj.get("url") orelse return error.TestUnexpectedResult) {
                .string => |s| try a.dupe(u8, s),
                else => return error.TestUnexpectedResult,
            };
            const nonce = switch (obj.get("nonce") orelse return error.TestUnexpectedResult) {
                .string => |s| try a.dupe(u8, s),
                else => return error.TestUnexpectedResult,
            };
            if (nonce.len == 0) return error.TestUnexpectedResult;
            self.last_nonce = nonce;

            if (self.bad_nonce_once and std.mem.endsWith(u8, req.url, "/new-order")) {
                self.bad_nonce_once = false;
                const n = try self.nextNonce(a);
                return .{
                    .status = 400,
                    .body = try a.dupe(u8, "{\"type\":\"urn:ietf:params:acme:error:badNonce\",\"detail\":\"nonce was already used\"}"),
                    .headers = try hdrs(a, &.{.{ .name = "Replay-Nonce", .value = n }}),
                };
            }
        }

        if (std.mem.endsWith(u8, req.url, "/directory")) {
            const n = try self.nextNonce(a);
            const body = try std.fmt.allocPrint(
                a,
                "{{\"newNonce\":\"{s}/new-nonce\",\"newAccount\":\"{s}/new-account\",\"newOrder\":\"{s}/new-order\",\"revokeCert\":\"{s}/revoke-cert\"}}",
                .{ self.base, self.base, self.base, self.base },
            );
            return .{ .status = 200, .body = body, .headers = try hdrs(a, &.{.{ .name = "Replay-Nonce", .value = n }}) };
        }
        if (std.mem.endsWith(u8, req.url, "/new-nonce")) {
            const n = try self.nextNonce(a);
            return .{ .status = 200, .body = try a.dupe(u8, ""), .headers = try hdrs(a, &.{.{ .name = "Replay-Nonce", .value = n }}) };
        }
        if (std.mem.endsWith(u8, req.url, "/new-account")) {
            const n = try self.nextNonce(a);
            const loc = try self.url(a, "/acct/1");
            return .{
                .status = 201,
                .body = try a.dupe(u8, "{\"status\":\"valid\"}"),
                .headers = try hdrs(a, &.{ .{ .name = "Location", .value = loc }, .{ .name = "Replay-Nonce", .value = n } }),
            };
        }
        if (std.mem.endsWith(u8, req.url, "/new-order")) {
            const n = try self.nextNonce(a);
            const loc = try self.url(a, "/order/1");
            return .{
                .status = 201,
                .body = try self.orderJson(a),
                .headers = try hdrs(a, &.{ .{ .name = "Location", .value = loc }, .{ .name = "Replay-Nonce", .value = n } }),
            };
        }
        if (std.mem.endsWith(u8, req.url, "/order/1")) {
            self.order_queries += 1;
            const n = try self.nextNonce(a);
            return .{ .status = 200, .body = try self.orderJson(a), .headers = try hdrs(a, &.{.{ .name = "Replay-Nonce", .value = n }}) };
        }
        if (std.mem.endsWith(u8, req.url, "/authz/1")) {
            self.authz_queries += 1;
            const n = try self.nextNonce(a);
            return .{ .status = 200, .body = try self.authzJson(a), .headers = try hdrs(a, &.{.{ .name = "Replay-Nonce", .value = n }}) };
        }
        if (std.mem.indexOf(u8, req.url, "/challenge/") != null) {
            self.authz_status = "valid";
            const n = try self.nextNonce(a);
            return .{
                .status = 200,
                .body = try a.dupe(u8, "{\"type\":\"http-01\",\"status\":\"valid\"}"),
                .headers = try hdrs(a, &.{.{ .name = "Replay-Nonce", .value = n }}),
            };
        }
        if (std.mem.endsWith(u8, req.url, "/finalize/1")) {
            self.order_status = "valid";
            const n = try self.nextNonce(a);
            return .{ .status = 200, .body = try self.orderJson(a), .headers = try hdrs(a, &.{.{ .name = "Replay-Nonce", .value = n }}) };
        }
        if (std.mem.endsWith(u8, req.url, "/cert/1")) {
            const n = try self.nextNonce(a);
            return .{
                .status = 200,
                .body = try a.dupe(u8, "-----BEGIN CERTIFICATE-----\nAA==\n-----END CERTIFICATE-----\n"),
                .headers = try hdrs(a, &.{.{ .name = "Replay-Nonce", .value = n }}),
            };
        }
        if (std.mem.endsWith(u8, req.url, "/revoke-cert")) {
            const n = try self.nextNonce(a);
            return .{ .status = 200, .body = try a.dupe(u8, ""), .headers = try hdrs(a, &.{.{ .name = "Replay-Nonce", .value = n }}) };
        }
        return error.TestUnexpectedRequest;
    }

    fn transport(self: *Fake) Transport {
        return .{ .ctx = self, .call = call };
    }
};

/// §57 用的假传输：前 `n_429` 次 POST 回 429（带 `Retry-After`），之后回 200 空体
const RetryFake = struct {
    n_429: usize = 2,
    retry_after: []const u8 = "2",
    posts: usize = 0,
    /// 记下 sleeper 每次睡了多少毫秒（最多记 8 次）
    sleeps: [8]u32 = @splat(0),
    n_sleeps: usize = 0,

    fn sleepMs(ctx: *anyopaque, ms: u32) void {
        const self: *RetryFake = @ptrCast(@alignCast(ctx));
        if (self.n_sleeps < self.sleeps.len) self.sleeps[self.n_sleeps] = ms;
        self.n_sleeps += 1;
    }

    fn sleeper(self: *RetryFake) Sleeper {
        return .{ .ctx = @ptrCast(self), .sleep_ms = sleepMs };
    }

    fn call(ctx: *anyopaque, alloc: std.mem.Allocator, req: Request) anyerror!Response {
        const self: *RetryFake = @ptrCast(@alignCast(ctx));
        const nonce = try alloc.dupe(u8, "n-1");
        var hs: std.ArrayListUnmanaged(Header) = .empty;
        try hs.append(alloc, .{ .name = "Replay-Nonce", .value = nonce });
        if (req.method == .POST) {
            self.posts += 1;
            if (self.posts <= self.n_429) {
                try hs.append(alloc, .{ .name = "Retry-After", .value = try alloc.dupe(u8, self.retry_after) });
                return .{ .status = 429, .body = try alloc.dupe(u8, "{\"type\":\"urn:ietf:params:acme:error:rateLimited\"}"), .headers = hs.items };
            }
            return .{ .status = 201, .body = try alloc.dupe(u8, "{}"), .headers = hs.items };
        }
        if (req.method == .GET) {
            // 目录（ensureDirectory 要 newNonce / newAccount / newOrder）
            const dir_json = "{\"newNonce\":\"https://acme.test/new-nonce\",\"newAccount\":\"https://acme.test/new-account\",\"newOrder\":\"https://acme.test/new-order\"}";
            return .{ .status = 200, .headers = hs.items, .body = try alloc.dupe(u8, dir_json) };
        }
        return .{ .status = 200, .body = try alloc.dupe(u8, "{}"), .headers = hs.items };
    }

    fn transport(self: *RetryFake) Transport {
        return .{ .ctx = @ptrCast(self), .call = call };
    }
};

test "§57 429 + Retry-After：退避后重签重试（sleeper 收到 2000ms），次数有上限" {
    const a = std.testing.allocator;
    const kp = testutil.testKeyPair();

    var fake = RetryFake{ .n_429 = 2, .retry_after = "2" };
    var client = try Client.init(a, fake.transport(), "https://acme.test/dir", kp);
    defer client.deinit();
    client.sleeper = fake.sleeper();

    // 前两次 429，第三次 201 → post 应该睡两次（各 2000ms）然后成功
    const resp = try client.post("https://acme.test/new-order", "{}", true);
    try std.testing.expectEqual(@as(u16, 201), resp.status);
    try std.testing.expectEqual(@as(usize, 3), fake.posts);
    try std.testing.expectEqual(@as(usize, 2), fake.n_sleeps);
    try std.testing.expectEqual(@as(u32, 2000), fake.sleeps[0]);
    try std.testing.expectEqual(@as(u32, 2000), fake.sleeps[1]);

    // 单次睡眠有上限：Retry-After: 999 也只睡 retry_after_cap_secs
    var fake2 = RetryFake{ .n_429 = 1, .retry_after = "999" };
    var c2 = try Client.init(a, fake2.transport(), "https://acme.test/dir", kp);
    defer c2.deinit();
    c2.sleeper = fake2.sleeper();
    c2.retry_after_cap_secs = 5;
    const r2 = try c2.post("https://acme.test/new-order", "{}", true);
    try std.testing.expectEqual(@as(u16, 201), r2.status);
    try std.testing.expectEqual(@as(u32, 5000), fake2.sleeps[0]);

    // 没有 sleeper（其它消费方没装）：不退避，直接把 429 交给上层
    var fake3 = RetryFake{ .n_429 = 1, .retry_after = "1" };
    var c3 = try Client.init(a, fake3.transport(), "https://acme.test/dir", kp);
    defer c3.deinit();
    const r3 = try c3.post("https://acme.test/new-order", "{}", true);
    try std.testing.expectEqual(@as(u16, 429), r3.status);
    try std.testing.expectEqual(@as(usize, 1), fake3.posts);
}

test "§57 retryAfterSecs：只认整数秒（HTTP-date / 垃圾 / 缺头 = null）" {
    const a = std.testing.allocator;
    var hs: [1]Header = undefined;

    hs[0] = .{ .name = "Retry-After", .value = " 7 " };
    try std.testing.expectEqual(@as(?u32, 7), retryAfterSecs(.{ .status = 429, .body = try a.dupe(u8, ""), .headers = hs[0..1] }));

    hs[0] = .{ .name = "retry-after", .value = "Wed, 21 Oct 2015 07:28:00 GMT" };
    try std.testing.expectEqual(@as(?u32, null), retryAfterSecs(.{ .status = 429, .body = try a.dupe(u8, ""), .headers = hs[0..1] }));

    hs[0] = .{ .name = "Retry-After", .value = "" };
    try std.testing.expectEqual(@as(?u32, null), retryAfterSecs(.{ .status = 429, .body = try a.dupe(u8, ""), .headers = hs[0..1] }));

    try std.testing.expectEqual(@as(?u32, null), retryAfterSecs(.{ .status = 429, .body = try a.dupe(u8, ""), .headers = &.{} }));
}

test "acme: 辅助函数（keyAuthorization / DNS-01 值 / 记录名）" {
    const a = std.testing.allocator;
    const kp = testutil.testKeyPair();
    const jwk = jws.Jwk.fromPublicKey(kp.public_key);
    const tp = try jwk.thumbprintB64Url(a);
    defer a.free(tp);

    const ka = try keyAuthorization(a, "tok-1", tp);
    defer a.free(ka);
    try std.testing.expect(std.mem.startsWith(u8, ka, "tok-1."));
    try std.testing.expectEqual(@as(usize, "tok-1.".len + 43), ka.len);

    const txt = try dns01TxtValue(a, ka);
    defer a.free(txt);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(ka, &digest, .{});
    const expect = try jws.b64urlAlloc(a, &digest);
    defer a.free(expect);
    try std.testing.expectEqualStrings(expect, txt);

    const n1 = try dns01RecordName(a, "*.example.com");
    defer a.free(n1);
    try std.testing.expectEqualStrings("_acme-challenge.example.com", n1);
    const n2 = try dns01RecordName(a, "example.com");
    defer a.free(n2);
    try std.testing.expectEqualStrings("_acme-challenge.example.com", n2);
}

test "acme: 完整签发流程（directory → account → order → 挑战 → finalize → 取链）" {
    const a = std.testing.allocator;
    const kp = testutil.testKeyPair();
    var fake = Fake{};
    var client = try Client.init(a, fake.transport(), "https://acme.test/directory", kp);
    defer client.deinit();

    // ① 账户（newAccount 用 jwk 而不是 kid）
    try client.newAccount(&.{}, true);
    try std.testing.expectEqualStrings("https://acme.test/acct/1", client.kid.?);
    try std.testing.expect(fake.last_jwk_present);
    try std.testing.expectEqualStrings("", fake.last_kid);
    try std.testing.expectEqualStrings("https://acme.test/new-account", fake.last_url);

    // ② 下单
    const order = try client.newOrder(&.{ "example.com", "www.example.com" });
    try std.testing.expectEqual(Status.pending, order.status);
    try std.testing.expectEqualStrings("https://acme.test/order/1", order.url);
    try std.testing.expectEqualStrings("https://acme.test/finalize/1", order.finalize_url);
    try std.testing.expectEqual(@as(usize, 1), order.authorizations.len);
    // 后续请求改用 kid
    try std.testing.expect(!fake.last_jwk_present);
    try std.testing.expectEqualStrings("https://acme.test/acct/1", fake.last_kid);

    // ③ 授权详情：两种挑战都在，http-01 可取到 token
    const authz = try client.getAuthorization(order.authorizations[0]);
    try std.testing.expectEqual(Status.pending, authz.status);
    try std.testing.expectEqualStrings("example.com", authz.identifier);
    try std.testing.expectEqual(@as(usize, 2), authz.challenges.len);
    const http01 = authz.findChallenge("http-01").?;
    try std.testing.expectEqualStrings("tok-1", http01.token);
    try std.testing.expect(authz.findChallenge("dns-01") != null);
    try std.testing.expect(authz.findChallenge("tls-alpn-01") == null);

    // ④ 触发挑战 → 再查授权变成 valid
    try client.respondChallenge(http01.url);
    const authz2 = try client.getAuthorization(order.authorizations[0]);
    try std.testing.expectEqual(Status.valid, authz2.status);

    // ⑤ finalize（CSR 的 DER 走 b64url）
    const csr_der = try @import("csr.zig").buildDer(a, kp, .{ .common_name = "example.com", .dns_names = &.{"example.com"} });
    defer a.free(csr_der);
    try client.finalizeOrder(order, csr_der);

    // ⑥ 轮询订单（单次查询）→ valid + certificate URL
    const o2 = try client.getOrder(order.url);
    try std.testing.expectEqual(Status.valid, o2.status);
    try std.testing.expectEqualStrings("https://acme.test/cert/1", o2.certificate_url);

    // ⑦ 取链
    const chain = try client.downloadCertificate(o2.certificate_url);
    try std.testing.expect(std.mem.startsWith(u8, chain, "-----BEGIN CERTIFICATE-----"));
}

test "acme: badNonce 自动重试一次（换新 nonce）" {
    const a = std.testing.allocator;
    const kp = testutil.testKeyPair();
    var fake = Fake{ .bad_nonce_once = true };
    var client = try Client.init(a, fake.transport(), "https://acme.test/directory", kp);
    defer client.deinit();

    try client.newAccount(&.{}, true);
    const order = try client.newOrder(&.{"example.com"});
    try std.testing.expectEqual(Status.pending, order.status);
    // new-account 1 次 + new-order 2 次（第一次 badNonce，第二次成功）
    try std.testing.expectEqual(@as(usize, 3), fake.posts);
    try std.testing.expect(fake.last_nonce.len > 0);
}

test "acme: 连续 badNonce 只重试一次，失败要写清上下文" {
    const a = std.testing.allocator;
    const kp = testutil.testKeyPair();
    var fake = Fake{};
    const AlwaysBad = struct {
        fake: *Fake,
        fn call(ctx: *anyopaque, alloc: std.mem.Allocator, req: Request) anyerror!Response {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (req.method == .POST and std.mem.endsWith(u8, req.url, "/new-order")) {
                const n = try self.fake.nextNonce(alloc);
                var hs = try alloc.alloc(Header, 1);
                hs[0] = .{ .name = "Replay-Nonce", .value = n };
                return .{
                    .status = 400,
                    .body = try alloc.dupe(u8, "{\"type\":\"urn:ietf:params:acme:error:badNonce\",\"detail\":\"always bad\"}"),
                    .headers = hs,
                };
            }
            return Fake.call(self.fake, alloc, req);
        }
    };
    var ab = AlwaysBad{ .fake = &fake };
    var c2 = try Client.init(a, .{ .ctx = &ab, .call = AlwaysBad.call }, "https://acme.test/directory", kp);
    defer c2.deinit();
    try c2.newAccount(&.{}, true);
    try std.testing.expectError(Error.AcmeBadStatus, c2.newOrder(&.{"example.com"}));
    try std.testing.expect(std.mem.indexOf(u8, c2.last_error, "badNonce") != null);
    try std.testing.expect(std.mem.indexOf(u8, c2.last_error, "HTTP 400") != null);
}

test "acme: 响应非 JSON / 目录缺字段，报错带上下文" {
    const a = std.testing.allocator;
    const kp = testutil.testKeyPair();

    const Broken = struct {
        fn call(ctx: *anyopaque, alloc: std.mem.Allocator, req: Request) anyerror!Response {
            _ = ctx;
            _ = req;
            return .{ .status = 200, .body = try alloc.dupe(u8, "not json"), .headers = &.{} };
        }
    };
    var client = try Client.init(a, .{ .ctx = undefined, .call = Broken.call }, "https://acme.test/directory", kp);
    defer client.deinit();
    try std.testing.expectError(Error.AcmeBadJson, client.ensureDirectory());
    try std.testing.expect(std.mem.indexOf(u8, client.last_error, "不是合法 JSON") != null);

    const Missing = struct {
        fn call(ctx: *anyopaque, alloc: std.mem.Allocator, req: Request) anyerror!Response {
            _ = ctx;
            _ = req;
            return .{ .status = 200, .body = try alloc.dupe(u8, "{\"newNonce\":\"https://acme.test/n\"}"), .headers = &.{} };
        }
    };
    var c2 = try Client.init(a, .{ .ctx = undefined, .call = Missing.call }, "https://acme.test/directory", kp);
    defer c2.deinit();
    try std.testing.expectError(Error.AcmeMissingField, c2.ensureDirectory());
    try std.testing.expect(std.mem.indexOf(u8, c2.last_error, "newAccount") != null);
}

test "acme: 目录响应没带 nonce 时走 HEAD newNonce" {
    const a = std.testing.allocator;
    const kp = testutil.testKeyPair();

    const S = struct {
        var head_calls: usize = 0;
        fn call(ctx: *anyopaque, alloc: std.mem.Allocator, req: Request) anyerror!Response {
            _ = ctx;
            if (req.method == .GET) {
                return .{
                    .status = 200,
                    .body = try alloc.dupe(u8, "{\"newNonce\":\"https://acme.test/new-nonce\",\"newAccount\":\"https://acme.test/new-account\",\"newOrder\":\"https://acme.test/new-order\"}"),
                    .headers = &.{},
                };
            }
            if (req.method == .HEAD and std.mem.endsWith(u8, req.url, "/new-nonce")) {
                head_calls += 1;
                var hs = try alloc.alloc(Header, 1);
                hs[0] = .{ .name = "Replay-Nonce", .value = try alloc.dupe(u8, "n-from-head") };
                return .{ .status = 200, .body = try alloc.dupe(u8, ""), .headers = hs };
            }
            if (req.method == .POST and std.mem.endsWith(u8, req.url, "/new-account")) {
                var hs = try alloc.alloc(Header, 1);
                hs[0] = .{ .name = "Location", .value = try alloc.dupe(u8, "https://acme.test/acct/9") };
                return .{ .status = 201, .body = try alloc.dupe(u8, "{}"), .headers = hs };
            }
            return error.TestUnexpectedRequest;
        }
    };
    S.head_calls = 0;

    var client = try Client.init(a, .{ .ctx = undefined, .call = S.call }, "https://acme.test/directory", kp);
    defer client.deinit();
    try client.newAccount(&.{}, true);
    try std.testing.expectEqual(@as(usize, 1), S.head_calls);
    try std.testing.expectEqualStrings("https://acme.test/acct/9", client.kid.?);
}

test "acme: 吊销证书的请求体走 revokeCert" {
    const a = std.testing.allocator;
    const kp = testutil.testKeyPair();
    var fake = Fake{};
    var client = try Client.init(a, fake.transport(), "https://acme.test/directory", kp);
    defer client.deinit();
    try client.newAccount(&.{}, true);
    const cert_der = [_]u8{ 0x30, 0x01, 0x02 };
    try client.revokeCertificate(&cert_der, 4);
    try std.testing.expectEqualStrings("https://acme.test/revoke-cert", fake.last_url);
}
