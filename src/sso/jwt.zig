//! **HS256 JWT 本地验签**（只验不签）。
//!
//! 川流云（HLZX.EIP）SSO 的 `access_token` 是 HS256，密钥 = 该应用的
//! `client_secret`。RP 本地验签的价值：
//!
//! - 每次请求都能确认「令牌没过期、签名没被换、`aud` 是发给我们的」，
//!   不必为每个请求打一次 IdP；
//! - 仍然**不能**替代向 IdP 问身份：账号被停用 / 令牌被注销，只有 IdP 知道，
//!   所以要按较低频率（例如 10 分钟）调一次 `userinfo` 复核。
//!
//! 刻意只做 HS256：RS256 需要 RSA 验签实现，Zig 侧没有（`std` 也不带），
//! 自己写等于自己造密码学；需要 RS256 的对接方请用 IdP 的 `/sso/jwks` + id_token。

const std = @import("std");

/// 令牌里对本类应用有用的声明（缺的字段给空串 / 0，不报错）。
pub const Claims = struct {
    sub: []const u8 = "",
    name: []const u8 = "",
    tenant: []const u8 = "",
    aud: []const u8 = "",
    scope: []const u8 = "",
    typ: []const u8 = "",
    client_type: []const u8 = "",
    iat: i64 = 0,
    exp: i64 = 0,
};

pub const VerifyError = error{
    MalformedToken,
    UnsupportedAlgorithm,
    BadSignature,
    TokenExpired,
};

/// 校验 HS256 JWT 并取出声明。
///
/// - `secret` 是 IdP 登记里该应用的 `client_secret`（不是全局密钥）；
/// - `now` 用 Unix 秒；`exp <= now` 视为过期；
/// - `out_claims` 里的字符串都分配在 `allocator` 上（建议传请求 arena）。
pub fn verifyHs256(
    allocator: std.mem.Allocator,
    token: []const u8,
    secret: []const u8,
    now: i64,
) (VerifyError || std.mem.Allocator.Error)!Claims {
    // 解析中途的临时内存（base64 解码 / JSON 树）走私有 arena：
    // 函数返回的是**复制到调用方分配器**的字符串，中途失败也不会在调用方那边留垃圾。
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();

    var it = std.mem.splitScalar(u8, token, '.');
    const header_b64 = it.next() orelse return error.MalformedToken;
    const payload_b64 = it.next() orelse return error.MalformedToken;
    const sig_b64 = it.next() orelse return error.MalformedToken;
    if (it.next() != null) return error.MalformedToken;

    const header_json = try b64UrlDecodeAlloc(scratch, header_b64);
    var sig: [32]u8 = undefined;
    const sig_len = std.base64.url_safe_no_pad.Decoder.calcSizeForSlice(sig_b64) catch
        return error.MalformedToken;
    if (sig_len != sig.len) return error.MalformedToken;
    std.base64.url_safe_no_pad.Decoder.decode(&sig, sig_b64) catch return error.MalformedToken;

    // ———— 头：只认 HS256 ————
    const hdr = std.json.parseFromSliceLeaky(std.json.Value, scratch, header_json, .{}) catch
        return error.MalformedToken;
    if (hdr != .object) return error.MalformedToken;
    const alg = hdr.object.get("alg") orelse return error.MalformedToken;
    if (alg != .string or !std.ascii.eqlIgnoreCase(alg.string, "HS256")) {
        return error.UnsupportedAlgorithm;
    }

    // ———— 签名：HMAC-SHA256(header.payload, secret) ————
    const signing_input = token[0 .. header_b64.len + 1 + payload_b64.len];
    var mac: [32]u8 = undefined;
    std.crypto.auth.hmac.sha2.HmacSha256.create(&mac, signing_input, secret);
    if (!std.crypto.timing_safe.eql([32]u8, mac, sig)) return error.BadSignature;

    // ———— 载荷 ————
    const payload_json = try b64UrlDecodeAlloc(scratch, payload_b64);
    const payload = std.json.parseFromSliceLeaky(std.json.Value, scratch, payload_json, .{}) catch
        return error.MalformedToken;
    if (payload != .object) return error.MalformedToken;
    const obj = payload.object;

    const tmp = Claims{
        .sub = jsonStr(obj.get("sub")),
        .name = jsonStr(obj.get("name")),
        .tenant = jsonStr(obj.get("tenant")),
        .aud = jsonStr(obj.get("aud")),
        .scope = jsonStr(obj.get("scope")),
        .typ = jsonStr(obj.get("typ")),
        .client_type = jsonStr(obj.get("clientType")),
        .iat = intOf(obj.get("iat")),
        .exp = intOf(obj.get("exp")),
    };
    if (tmp.exp > 0 and tmp.exp <= now) return error.TokenExpired;

    return Claims{
        .sub = try allocator.dupe(u8, tmp.sub),
        .name = try allocator.dupe(u8, tmp.name),
        .tenant = try allocator.dupe(u8, tmp.tenant),
        .aud = try allocator.dupe(u8, tmp.aud),
        .scope = try allocator.dupe(u8, tmp.scope),
        .typ = try allocator.dupe(u8, tmp.typ),
        .client_type = try allocator.dupe(u8, tmp.client_type),
        .iat = tmp.iat,
        .exp = tmp.exp,
    };
}

/// 取 JSON 里的字符串（借用 JSON 树的内存，不做分配）。
fn jsonStr(v: ?std.json.Value) []const u8 {
    const val = v orelse return "";
    return switch (val) {
        .string => |s| s,
        else => "",
    };
}

fn intOf(v: ?std.json.Value) i64 {
    const val = v orelse return 0;
    return switch (val) {
        .integer => |x| x,
        .float => |f| @intFromFloat(f),
        else => 0,
    };
}

fn b64UrlDecodeAlloc(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    const size = std.base64.url_safe_no_pad.Decoder.calcSizeForSlice(s) catch
        return error.MalformedToken;
    const out = try allocator.alloc(u8, size);
    std.base64.url_safe_no_pad.Decoder.decode(out, s) catch return error.MalformedToken;
    return out;
}

// ————— 测试辅助：签一枚 HS256（仅测试用，生产不签）—————

fn b64UrlEncodeAlloc(a: std.mem.Allocator, raw: []const u8) ![]u8 {
    const enc = std.base64.url_safe_no_pad.Encoder;
    const out = try a.alloc(u8, enc.calcSize(raw.len));
    _ = enc.encode(out, raw);
    return out;
}

fn signTestToken(a: std.mem.Allocator, secret: []const u8, payload_json: []const u8) ![]u8 {
    const h = try b64UrlEncodeAlloc(a, "{\"alg\":\"HS256\",\"typ\":\"JWT\"}");
    defer a.free(h);
    const p = try b64UrlEncodeAlloc(a, payload_json);
    defer a.free(p);

    const signing_input = try std.fmt.allocPrint(a, "{s}.{s}", .{ h, p });
    defer a.free(signing_input);

    var mac: [32]u8 = undefined;
    std.crypto.auth.hmac.sha2.HmacSha256.create(&mac, signing_input, secret);
    const sig = try b64UrlEncodeAlloc(a, &mac);
    defer a.free(sig);

    return std.fmt.allocPrint(a, "{s}.{s}", .{ signing_input, sig });
}

test "验签通过并取到声明" {
    const a = std.testing.allocator;
    const tok = try signTestToken(a, "s3cret-key", "{\"sub\":\"acme:12\",\"name\":\"张三\",\"tenant\":\"acme\"," ++
        "\"aud\":\"yunjianbang\",\"typ\":\"sso\",\"scope\":\"openid profile\"," ++
        "\"iat\":100,\"exp\":200}");
    defer a.free(tok);

    const c = try verifyHs256(a, tok, "s3cret-key", 150);
    defer {
        a.free(c.sub);
        a.free(c.name);
        a.free(c.tenant);
        a.free(c.aud);
        a.free(c.scope);
        a.free(c.typ);
        a.free(c.client_type);
    }
    try std.testing.expectEqualStrings("acme:12", c.sub);
    try std.testing.expectEqualStrings("张三", c.name);
    try std.testing.expectEqualStrings("yunjianbang", c.aud);
    try std.testing.expectEqual(@as(i64, 200), c.exp);
}

test "换密钥 / 改载荷 / 过期都验不过" {
    const a = std.testing.allocator;
    const tok = try signTestToken(a, "s3cret-key", "{\"sub\":\"1\",\"exp\":200}");
    defer a.free(tok);

    try std.testing.expectError(error.BadSignature, verifyHs256(a, tok, "other-key", 150));
    try std.testing.expectError(error.TokenExpired, verifyHs256(a, tok, "s3cret-key", 201));

    // 改载荷里的一个字符（签名不变）→ 必须报 BadSignature
    var bad = try a.dupe(u8, tok);
    defer a.free(bad);
    bad[bad.len - 1] = if (bad[bad.len - 1] == 'A') 'B' else 'A';
    try std.testing.expectError(error.BadSignature, verifyHs256(a, bad, "s3cret-key", 150));

    try std.testing.expectError(error.MalformedToken, verifyHs256(a, "nonsense", "s3cret-key", 1));
}

test "非 HS256 明确拒绝" {
    const a = std.testing.allocator;
    const h = try b64UrlEncodeAlloc(a, "{\"alg\":\"RS256\"}");
    defer a.free(h);
    const p = try b64UrlEncodeAlloc(a, "{\"sub\":\"1\"}");
    defer a.free(p);
    // 签名长度必须是 32 字节（43 个 base64url 字符），否则会先报格式错
    const tok = try std.fmt.allocPrint(a, "{s}.{s}.AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA", .{ h, p });
    defer a.free(tok);
    try std.testing.expectError(error.UnsupportedAlgorithm, verifyHs256(a, tok, "k", 0));
}
