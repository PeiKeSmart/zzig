//! OAuth2 / OIDC **RP 客户端**（本库当「依赖方」用，不签任何令牌）。
//!
//! 目标实现是川流云（HLZX.EIP）的 `/sso/*`，但它就是标准授权码流程 + PKCE，
//! 换成任何兼容 OIDC 的 IdP 都能用。
//!
//! # 三条硬口径（改这里之前先读）
//!
//! 1. **`client_secret` 只在服务端出现**：只在换令牌那一次（HTTP Basic），
//!    绝不下发到浏览器，也不写进任何 URL。
//! 2. **`redirect_uri` 由本库按配置拼**，不允许调用方临时传：IdP 做精确匹配，
//!    多一个斜杠就是 `redirect_uri mismatch`，这是接入期最常见的故障。
//! 3. **失败要把 IdP 的原文带回去**：`*Response` 系列函数返回 `status + body`，
//!    业务层可以原样展示 / 记日志 —— 只说「登录失败」等于让运维去猜。
//!
//! # 用法
//!
//! ```zig
//! var cli = zzig.sso.Client.init(allocator, io, .{
//!     .api_base = "https://www.chuanliuyun.com",
//!     .client_id = "yunjianbang",
//!     .client_secret = "...",
//!     .redirect_uri = "https://yunjianbang.example.com/callback",
//! });
//! const url = try cli.authorizeUrl(arena, state, nonce, challenge);
//! ```

const std = @import("std");
const http = @import("../http/http.zig");
const url = @import("../net/url.zig");

/// IdP / 应用配置。字符串由调用方持有（通常来自配置加载器，进程级常驻）。
pub const Options = struct {
    /// IdP 基址（不带结尾斜杠）
    api_base: []const u8,
    client_id: []const u8,
    client_secret: []const u8 = "",
    /// 与 IdP 登记里**逐字符一致**的回调地址
    redirect_uri: []const u8 = "",
    scopes: []const u8 = "openid profile",
    user_agent: []const u8 = "zzig-sso/1.0",
};

/// `/sso/token` 的原始响应（排障用：字段改名 / 错误格式变化能一眼看出来）。
pub const HttpResult = struct {
    status: std.http.Status,
    body: []const u8,
};

/// 令牌响应（只取 RP 要用的字段）。
pub const Tokens = struct {
    access_token: []const u8,
    refresh_token: []const u8 = "",
    id_token: []const u8 = "",
    token_type: []const u8 = "Bearer",
    scope: []const u8 = "",
    expires_in: i64 = 7200,
    raw: []const u8 = "",
};

/// `/sso/userinfo` 的身份（缺的字段为空串）。
pub const UserInfo = struct {
    sub: []const u8 = "",
    name: []const u8 = "",
    preferred_username: []const u8 = "",
    tenant: []const u8 = "",
    client_id: []const u8 = "",
    scope: []const u8 = "",
    mobile: []const u8 = "",
    mail: []const u8 = "",
    avatar: []const u8 = "",
    frame: []const u8 = "",
    role: []const u8 = "",
};

pub const Client = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    opts: Options,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, opts: Options) Client {
        return .{ .allocator = allocator, .io = io, .opts = opts };
    }

    /// 拼 `/sso/authorize` 的完整地址（带 PKCE / state / nonce）。
    ///
    /// `nonce` 可传空串（IdP 不会回填，但仍建议传：标准 OIDC 客户端会比对它）。
    pub fn authorizeUrl(
        self: Client,
        allocator: std.mem.Allocator,
        state: []const u8,
        nonce: []const u8,
        challenge: []const u8,
    ) ![]u8 {
        const redirect_enc = try url.encode(allocator, self.opts.redirect_uri);
        defer allocator.free(redirect_enc);
        const scope_enc = try url.encode(allocator, self.opts.scopes);
        defer allocator.free(scope_enc);
        const state_enc = try url.encode(allocator, state);
        defer allocator.free(state_enc);
        const challenge_enc = try url.encode(allocator, challenge);
        defer allocator.free(challenge_enc);
        const client_enc = try url.encode(allocator, self.opts.client_id);
        defer allocator.free(client_enc);

        if (nonce.len > 0) {
            const nonce_enc = try url.encode(allocator, nonce);
            defer allocator.free(nonce_enc);
            return std.fmt.allocPrint(
                allocator,
                "{s}/sso/authorize?response_type=code&client_id={s}&redirect_uri={s}" ++
                    "&scope={s}&state={s}&nonce={s}&code_challenge={s}&code_challenge_method=S256",
                .{ self.opts.api_base, client_enc, redirect_enc, scope_enc, state_enc, nonce_enc, challenge_enc },
            );
        }
        return std.fmt.allocPrint(
            allocator,
            "{s}/sso/authorize?response_type=code&client_id={s}&redirect_uri={s}" ++
                "&scope={s}&state={s}&code_challenge={s}&code_challenge_method=S256",
            .{ self.opts.api_base, client_enc, redirect_enc, scope_enc, state_enc, challenge_enc },
        );
    }

    /// 授权码 → 令牌（原始响应）。
    pub fn exchangeCodeResponse(
        self: Client,
        allocator: std.mem.Allocator,
        code: []const u8,
        verifier: []const u8,
    ) !HttpResult {
        const code_enc = try url.encode(allocator, code);
        defer allocator.free(code_enc);
        const redirect_enc = try url.encode(allocator, self.opts.redirect_uri);
        defer allocator.free(redirect_enc);
        const verifier_enc = try url.encode(allocator, verifier);
        defer allocator.free(verifier_enc);

        const body = try std.fmt.allocPrint(
            allocator,
            "grant_type=authorization_code&code={s}&redirect_uri={s}&code_verifier={s}",
            .{ code_enc, redirect_enc, verifier_enc },
        );
        defer allocator.free(body);
        return self.tokenRequest(allocator, body);
    }

    /// 授权码 → 令牌（非 2xx 直接报错，成功才解析）。
    pub fn exchangeCode(
        self: Client,
        allocator: std.mem.Allocator,
        code: []const u8,
        verifier: []const u8,
    ) !Tokens {
        const r = try self.exchangeCodeResponse(allocator, code, verifier);
        if (!isSuccess(r.status)) return error.TokenEndpointFailed;
        return parseTokens(allocator, r.body);
    }

    /// `refresh_token` → 新 access_token（IdP 不轮换 refresh，与 C# 口径一致）。
    pub fn refresh(self: Client, allocator: std.mem.Allocator, refresh_token: []const u8) !Tokens {
        const rt_enc = try url.encode(allocator, refresh_token);
        defer allocator.free(rt_enc);
        const body = try std.fmt.allocPrint(
            allocator,
            "grant_type=refresh_token&refresh_token={s}",
            .{rt_enc},
        );
        defer allocator.free(body);

        const r = try self.tokenRequest(allocator, body);
        if (!isSuccess(r.status)) return error.TokenEndpointFailed;
        return parseTokens(allocator, r.body);
    }

    /// 取用户信息（**权限的权威答案**：能反映停用 / 改密 / 主体到期）。
    pub fn userinfo(self: Client, allocator: std.mem.Allocator, access_token: []const u8) !UserInfo {
        const r = try self.userinfoResponse(allocator, access_token);
        if (r.status != .ok) return error.UserinfoFailed;
        return parseUserInfo(allocator, r.body);
    }

    /// 取用户信息的原始响应。
    pub fn userinfoResponse(
        self: Client,
        allocator: std.mem.Allocator,
        access_token: []const u8,
    ) !HttpResult {
        const u = try std.fmt.allocPrint(allocator, "{s}/sso/userinfo", .{self.opts.api_base});
        defer allocator.free(u);
        const auth = try std.fmt.allocPrint(allocator, "Bearer {s}", .{access_token});
        defer allocator.free(auth);

        const headers = [_]std.http.Header{
            .{ .name = "authorization", .value = auth },
            .{ .name = "accept", .value = "application/json" },
        };
        var client = std.http.Client{ .allocator = allocator, .io = self.io };
        defer client.deinit();
        const resp = try http.fetchBytes(allocator, &client, .{
            .url = u,
            .method = .GET,
            .extra_headers = &headers,
            .user_agent = self.opts.user_agent,
        });
        return .{ .status = resp.status, .body = resp.body };
    }

    /// 令牌只校验（资源服务器用）：`{active:true,...}`。
    pub fn introspect(self: Client, allocator: std.mem.Allocator, access_token: []const u8) !bool {
        const u = try std.fmt.allocPrint(allocator, "{s}/sso/auth", .{self.opts.api_base});
        defer allocator.free(u);
        const auth = try std.fmt.allocPrint(allocator, "Bearer {s}", .{access_token});
        defer allocator.free(auth);

        const headers = [_]std.http.Header{
            .{ .name = "authorization", .value = auth },
            .{ .name = "accept", .value = "application/json" },
        };
        var client = std.http.Client{ .allocator = allocator, .io = self.io };
        defer client.deinit();
        const resp = try http.fetchBytes(allocator, &client, .{
            .url = u,
            .method = .GET,
            .extra_headers = &headers,
            .user_agent = self.opts.user_agent,
        });
        if (resp.status != .ok) return false;

        const v = std.json.parseFromSliceLeaky(std.json.Value, allocator, resp.body, .{}) catch return false;
        const root = if (v == .object and v.object.get("info")) |info|
            (if (info == .object) info else return false)
        else
            v;
        const active = root.object.get("active") orelse return false;
        return switch (active) {
            .bool => |b| b,
            else => false,
        };
    }

    /// 拼 IdP 的登出地址（会真的吊销令牌 + 跳回白名单地址）。
    pub fn logoutUrl(
        self: Client,
        allocator: std.mem.Allocator,
        access_token: []const u8,
        post_logout_redirect_uri: []const u8,
    ) ![]u8 {
        const tok_enc = try url.encode(allocator, access_token);
        defer allocator.free(tok_enc);
        const back_enc = try url.encode(allocator, post_logout_redirect_uri);
        defer allocator.free(back_enc);
        const client_enc = try url.encode(allocator, self.opts.client_id);
        defer allocator.free(client_enc);

        if (access_token.len == 0) {
            return std.fmt.allocPrint(
                allocator,
                "{s}/sso/logout?client_id={s}&post_logout_redirect_uri={s}",
                .{ self.opts.api_base, client_enc, back_enc },
            );
        }
        return std.fmt.allocPrint(
            allocator,
            "{s}/sso/logout?access_token={s}&client_id={s}&post_logout_redirect_uri={s}",
            .{ self.opts.api_base, tok_enc, client_enc, back_enc },
        );
    }

    fn tokenRequest(self: Client, allocator: std.mem.Allocator, form_body: []const u8) !HttpResult {
        const u = try std.fmt.allocPrint(allocator, "{s}/sso/token", .{self.opts.api_base});
        defer allocator.free(u);

        // 用 Basic 而不是 body 里的 client_secret：反代 / APM 常记 body，Basic 头不会落进日志。
        //
        // ★ 缓冲必须活到 `fetchBytes` 返回：早期把它放在 `if` 块里配 `defer free`，
        //   作用域结束就把内存还了，头部值变成垃圾字节（实测主项目报「无效的应用标识」）。
        var basic_owned: ?[]u8 = null;
        defer if (basic_owned) |b| allocator.free(b);

        var extra: std.ArrayList(std.http.Header) = .empty;
        defer extra.deinit(allocator);
        if (self.opts.client_secret.len > 0) {
            const basic = try basicAuthAlloc(allocator, self.opts.client_id, self.opts.client_secret);
            basic_owned = basic;
            try extra.append(allocator, .{ .name = "authorization", .value = basic });
        }

        var client = std.http.Client{ .allocator = allocator, .io = self.io };
        defer client.deinit();
        const resp = try http.fetchBytes(allocator, &client, .{
            .url = u,
            .method = .POST,
            .payload = form_body,
            .headers = .{ .content_type = .{ .override = "application/x-www-form-urlencoded" } },
            .extra_headers = extra.items,
            .user_agent = self.opts.user_agent,
        });
        return .{ .status = resp.status, .body = resp.body };
    }
};

pub fn isSuccess(status: std.http.Status) bool {
    const code = @backingInt(status);
    return code >= 200 and code < 300;
}

/// `Authorization: Basic base64(client_id:client_secret)`（RFC 6749 §2.3.1 的标准写法）。
pub fn basicAuthAlloc(
    allocator: std.mem.Allocator,
    client_id: []const u8,
    client_secret: []const u8,
) ![]u8 {
    const raw = try std.fmt.allocPrint(allocator, "{s}:{s}", .{ client_id, client_secret });
    defer allocator.free(raw);

    const enc = std.base64.standard.Encoder;
    const out = try allocator.alloc(u8, "Basic ".len + enc.calcSize(raw.len));
    @memcpy(out[0.."Basic ".len], "Basic ");
    _ = enc.encode(out["Basic ".len..], raw);
    return out;
}

/// 解析 `/sso/token` 的响应。
///
/// 用 `std.json` 而不是手抠字符串：字段顺序、转义、数字类型都由库处理；
/// **但原文一定保留在 `raw`** —— 出错时业务层要能看到 IdP 到底回了什么。
pub fn parseTokens(allocator: std.mem.Allocator, text: []const u8) !Tokens {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();

    const v = std.json.parseFromSliceLeaky(std.json.Value, scratch, text, .{}) catch
        return error.MalformedTokenResponse;
    if (v != .object) return error.MalformedTokenResponse;

    // 兼容两种回信：标准 OAuth2 的**裸对象**，以及主项目 `{state, info:{…}}` 信封
    // （川流云 `/sso/token` 实测走的是后者；只看顶层会恒「没有 access_token」）。
    const obj = blk: {
        if (v.object.get("info")) |info| {
            if (info == .object) break :blk info.object;
        }
        break :blk v.object;
    };

    const access_token = jsonStr(obj.get("access_token"));
    if (access_token.len == 0) return error.NoAccessToken;

    const expires_in: i64 = blk: {
        const e = obj.get("expires_in") orelse break :blk 7200;
        break :blk switch (e) {
            .integer => |x| x,
            else => 7200,
        };
    };

    return Tokens{
        .access_token = try allocator.dupe(u8, access_token),
        .refresh_token = try dupStr(allocator, obj.get("refresh_token")),
        .id_token = try dupStr(allocator, obj.get("id_token")),
        .token_type = try dupStr(allocator, obj.get("token_type")),
        .scope = try dupStr(allocator, obj.get("scope")),
        .expires_in = expires_in,
        .raw = try allocator.dupe(u8, text),
    };
}

/// 解析 `/sso/userinfo`：兼容「裸对象」与 `{state, info:{...}}` 两种回信。
pub fn parseUserInfo(allocator: std.mem.Allocator, text: []const u8) !UserInfo {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();

    const v = std.json.parseFromSliceLeaky(std.json.Value, scratch, text, .{}) catch
        return error.MalformedUserInfo;
    if (v != .object) return error.MalformedUserInfo;

    const obj = blk: {
        if (v.object.get("info")) |info| {
            if (info == .object) break :blk info.object;
        }
        break :blk v.object;
    };

    return UserInfo{
        .sub = try dupStr(allocator, obj.get("sub")),
        .name = try dupStr(allocator, obj.get("name")),
        .preferred_username = try dupStr(allocator, obj.get("preferred_username")),
        .tenant = try dupStr(allocator, obj.get("tenant")),
        .client_id = try dupStr(allocator, obj.get("client_id")),
        .scope = try dupStr(allocator, obj.get("scope")),
        .mobile = try dupStr(allocator, obj.get("mobile")),
        // 川流云口径：`mail`（部分版本/其它 IdP 用 `email`）
        .mail = blk: {
            const m = try dupStr(allocator, obj.get("mail"));
            if (m.len > 0) break :blk m;
            break :blk try dupStr(allocator, obj.get("email"));
        },
        .avatar = try dupStr(allocator, obj.get("avatar")),
        .frame = try dupStr(allocator, obj.get("frame")),
        .role = try dupStr(allocator, obj.get("role")),
    };
}

/// 取 JSON 里的字符串（借用 JSON 树内存，不分配）。
fn jsonStr(v: ?std.json.Value) []const u8 {
    const val = v orelse return "";
    return switch (val) {
        .string => |s| s,
        else => "",
    };
}

/// 取 JSON 字符串并复制到调用方分配器（缺失 = 空串）。
fn dupStr(allocator: std.mem.Allocator, v: ?std.json.Value) ![]const u8 {
    return allocator.dupe(u8, jsonStr(v));
}

// ————— 纯函数测试（不起服务）—————

test "authorizeUrl 带齐 PKCE 参数且回调地址被编码" {
    const a = std.testing.allocator;
    var threaded = std.Io.Threaded.init(a, .{});
    const cli = Client.init(a, threaded.io(), .{
        .api_base = "https://www.chuanliuyun.com",
        .client_id = "yunjianbang",
        .client_secret = "s",
        .redirect_uri = "https://yjb.example.com/callback",
        .scopes = "openid profile",
    });
    const u = try cli.authorizeUrl(a, "st-1", "no-1", "ch-1");
    defer a.free(u);

    try std.testing.expect(std.mem.startsWith(u8, u, "https://www.chuanliuyun.com/sso/authorize?"));
    try std.testing.expect(std.mem.indexOf(u8, u, "code_challenge_method=S256") != null);
    try std.testing.expect(std.mem.indexOf(u8, u, "redirect_uri=https%3A%2F%2Fyjb.example.com%2Fcallback") != null);
    try std.testing.expect(std.mem.indexOf(u8, u, "state=st-1") != null);
    try std.testing.expect(std.mem.indexOf(u8, u, "nonce=no-1") != null);
}

test "parseTokens 取到字段，缺 access_token 报错" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t = try parseTokens(a, "{\"access_token\":\"at.1\",\"refresh_token\":\"rt.1\",\"id_token\":\"id.1\"," ++
        "\"expires_in\":7200,\"scope\":\"openid profile\",\"token_type\":\"Bearer\"}");
    try std.testing.expectEqualStrings("at.1", t.access_token);
    try std.testing.expectEqualStrings("rt.1", t.refresh_token);
    try std.testing.expectEqual(@as(i64, 7200), t.expires_in);

    try std.testing.expectError(
        error.NoAccessToken,
        parseTokens(a, "{\"error\":\"invalid_grant\",\"error_description\":\"code 已使用\"}"),
    );

    // 主项目 `{state, info}` 信封（川流云 /sso/token 实测口径）
    const env = try parseTokens(a, "{\"state\":\"success\",\"info\":{\"access_token\":\"at.env\",\"expires_in\":3600}}");
    try std.testing.expectEqualStrings("at.env", env.access_token);
    try std.testing.expectEqual(@as(i64, 3600), env.expires_in);
}

test "basicAuthAlloc 编出的头可被标准 base64 解回原文" {
    const a = std.testing.allocator;
    const h = try basicAuthAlloc(a, "yunjianbang", "s3cret");
    defer a.free(h);
    try std.testing.expect(std.mem.startsWith(u8, h, "Basic "));

    const payload = h["Basic ".len..];
    const size = std.base64.standard.Decoder.calcSizeForSlice(payload) catch
        return error.TestExpectedEqual;
    const buf = try a.alloc(u8, size);
    defer a.free(buf);
    try std.base64.standard.Decoder.decode(buf, payload);
    try std.testing.expectEqualStrings("yunjianbang:s3cret", buf);
}

test "parseUserInfo 兼容裸对象与 {info} 信封" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const info1 = try parseUserInfo(a, "{\"sub\":\"acme:1\",\"name\":\"张三\",\"tenant\":\"acme\",\"mail\":\"a@example.com\"}");
    try std.testing.expectEqualStrings("acme:1", info1.sub);
    try std.testing.expectEqualStrings("张三", info1.name);
    try std.testing.expectEqualStrings("a@example.com", info1.mail);

    const info2 = try parseUserInfo(a, "{\"state\":\"success\",\"info\":{\"sub\":\"acme:2\",\"name\":\"李四\",\"email\":\"b@example.com\"}}");
    try std.testing.expectEqualStrings("b@example.com", info2.mail);
    try std.testing.expectEqualStrings("acme:2", info2.sub);
    try std.testing.expectEqualStrings("李四", info2.name);
}
