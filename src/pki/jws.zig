//! JWK（EC P-256）+ ES256 扁平 JWS —— ACME（RFC 8555）的签名层。
//!
//! 规范依据：
//! - RFC 7515（JWS 扁平 JSON 序列化）：`{"protected":"…","payload":"…","signature":"…"}`
//! - RFC 7518 §3.4：ES256 = ECDSA P-256 + SHA-256，签名是 **r‖s 定长 64 字节**（不是 DER）
//! - RFC 7638（JWK 指纹）：成员按字典序 `crv,kty,x,y` 拼 JSON → SHA-256 → b64url
//!
//! 签名/验签/哈希全部走 `std.crypto`（`EcdsaP256Sha256` / `Sha256`），不引第三方。

const std = @import("std");
const Ecdsa = std.crypto.sign.ecdsa.EcdsaP256Sha256;
const KeyPair = Ecdsa.KeyPair;
const PublicKey = Ecdsa.PublicKey;

pub fn b64urlAlloc(a: std.mem.Allocator, data: []const u8) ![]u8 {
    const enc = std.base64.url_safe_no_pad.Encoder;
    const out = try a.alloc(u8, enc.calcSize(data.len));
    _ = enc.encode(out, data);
    return out;
}

pub fn b64urlDecodeAlloc(a: std.mem.Allocator, text: []const u8) ![]u8 {
    const dec = std.base64.url_safe_no_pad.Decoder;
    const out = try a.alloc(u8, try dec.calcSizeForSlice(text));
    errdefer a.free(out);
    try dec.decode(out, text);
    return out;
}

/// EC P-256 公钥的 JWK（只留 ACME 用到的 x / y）。
pub const Jwk = struct {
    x: [32]u8,
    y: [32]u8,

    pub fn fromPublicKey(pk: PublicKey) Jwk {
        const sec1 = pk.toUncompressedSec1(); // 0x04 || X || Y
        return .{ .x = sec1[1..33].*, .y = sec1[33..65].* };
    }

    /// RFC 7638 规范 JSON：键序固定 `crv, kty, x, y`（键序变了指纹就变了）。
    pub fn canonicalJson(self: Jwk, a: std.mem.Allocator) ![]u8 {
        const x = try b64urlAlloc(a, &self.x);
        defer a.free(x);
        const y = try b64urlAlloc(a, &self.y);
        defer a.free(y);
        return std.fmt.allocPrint(a, "{{\"crv\":\"P-256\",\"kty\":\"EC\",\"x\":\"{s}\",\"y\":\"{s}\"}}", .{ x, y });
    }

    /// RFC 7638 指纹（ACME 里算 `keyAuthorization` 要用）。
    pub fn thumbprint(self: Jwk, a: std.mem.Allocator) ![32]u8 {
        const json = try self.canonicalJson(a);
        defer a.free(json);
        var out: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(json, &out, .{});
        return out;
    }

    pub fn thumbprintB64Url(self: Jwk, a: std.mem.Allocator) ![]u8 {
        const tp = try self.thumbprint(a);
        return b64urlAlloc(a, &tp);
    }
};

pub fn jsonEscapeAppend(a: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    for (s) |ch| switch (ch) {
        '"' => try out.appendSlice(a, "\\\""),
        '\\' => try out.appendSlice(a, "\\\\"),
        '\n' => try out.appendSlice(a, "\\n"),
        '\r' => try out.appendSlice(a, "\\r"),
        '\t' => try out.appendSlice(a, "\\t"),
        else => {
            if (ch < 0x20) {
                var buf: [6]u8 = undefined;
                const t = try std.fmt.bufPrint(&buf, "\\u{x:0>4}", .{ch});
                try out.appendSlice(a, t);
            } else {
                try out.append(a, ch);
            }
        },
    };
}

pub const SignOptions = struct {
    /// 请求 URL（ACME 要求放进 protected header 的 `url`）
    url: []const u8,
    /// 一次性 nonce（`Replay-Nonce`）
    nonce: []const u8,
    /// 账户 URL；为 `null` 时嵌入 `jwk`（只有 newAccount 用 jwk）
    kid: ?[]const u8 = null,
};

/// 签名结果（三段都是 b64url 文本，各自独立分配）。
pub const Signed = struct {
    protected_b64: []u8,
    payload_b64: []u8,
    signature_b64: []u8,

    pub fn deinit(self: *Signed, a: std.mem.Allocator) void {
        a.free(self.protected_b64);
        a.free(self.payload_b64);
        a.free(self.signature_b64);
        self.* = undefined;
    }

    /// 签名输入：`base64url(protected) + "." + base64url(payload)`（验签用同一串）。
    pub fn signingInputAlloc(self: Signed, a: std.mem.Allocator) ![]u8 {
        return std.fmt.allocPrint(a, "{s}.{s}", .{ self.protected_b64, self.payload_b64 });
    }

    /// 扁平 JSON 请求体（直接当 POST body 发）。
    pub fn toJsonAlloc(self: Signed, a: std.mem.Allocator) ![]u8 {
        return std.fmt.allocPrint(
            a,
            "{{\"protected\":\"{s}\",\"payload\":\"{s}\",\"signature\":\"{s}\"}}",
            .{ self.protected_b64, self.payload_b64, self.signature_b64 },
        );
    }
};

/// 生成 ES256 扁平 JWS。`payload_json` 为空串表示 **POST-as-GET**（payload 编码成空串 `""`）。
pub fn signFlattened(a: std.mem.Allocator, kp: KeyPair, opts: SignOptions, payload_json: []const u8) !Signed {
    const jwk = Jwk.fromPublicKey(kp.public_key);

    var hdr: std.ArrayList(u8) = .empty;
    defer hdr.deinit(a);
    try hdr.appendSlice(a, "{\"alg\":\"ES256\"");
    if (opts.kid) |kid| {
        try hdr.appendSlice(a, ",\"kid\":\"");
        try jsonEscapeAppend(a, &hdr, kid);
        try hdr.append(a, '"');
    } else {
        try hdr.appendSlice(a, ",\"jwk\":");
        const j = try jwk.canonicalJson(a);
        defer a.free(j);
        try hdr.appendSlice(a, j);
    }
    try hdr.appendSlice(a, ",\"nonce\":\"");
    try jsonEscapeAppend(a, &hdr, opts.nonce);
    try hdr.appendSlice(a, "\",\"url\":\"");
    try jsonEscapeAppend(a, &hdr, opts.url);
    try hdr.appendSlice(a, "\"}");

    const h64 = try b64urlAlloc(a, hdr.items);
    errdefer a.free(h64);
    const p64 = try b64urlAlloc(a, payload_json);
    errdefer a.free(p64);

    const input = try std.fmt.allocPrint(a, "{s}.{s}", .{ h64, p64 });
    defer a.free(input);

    const sig = try kp.sign(input, null);
    const sig_raw = sig.toBytes(); // r‖s，64 字节（RFC 7518 §3.4）
    const s64 = try b64urlAlloc(a, &sig_raw);

    return .{ .protected_b64 = h64, .payload_b64 = p64, .signature_b64 = s64 };
}

/// 取 JWS 的签名段并还原成 std 的 Signature（验签 / 测试用）。
pub fn signatureFromB64(signature_b64: []const u8) !Ecdsa.Signature {
    const dec = std.base64.url_safe_no_pad.Decoder;
    var raw: [Ecdsa.Signature.encoded_length]u8 = undefined;
    try dec.decode(&raw, signature_b64);
    return Ecdsa.Signature.fromBytes(raw);
}

// ———————————————————————— 测试 ————————————————————————

const testutil = @import("testutil.zig");

test "jws: base64url（无填充）往返" {
    const a = std.testing.allocator;
    const enc = try b64urlAlloc(a, "hello?");
    defer a.free(enc);
    try std.testing.expectEqualStrings("aGVsbG8_", enc); // `?` → `_`，无 `=`

    const dec = try b64urlDecodeAlloc(a, enc);
    defer a.free(dec);
    try std.testing.expectEqualStrings("hello?", dec);
}

test "jws: JWK 规范 JSON 与 RFC 7638 指纹" {
    const a = std.testing.allocator;
    const kp = testutil.testKeyPair();
    const jwk = Jwk.fromPublicKey(kp.public_key);

    const json = try jwk.canonicalJson(a);
    defer a.free(json);

    // 键序固定（字典序）且 x/y 是 43 字符（32 字节无填充）
    try std.testing.expect(std.mem.startsWith(u8, json, "{\"crv\":\"P-256\",\"kty\":\"EC\",\"x\":\""));
    const x_start = std.mem.indexOf(u8, json, "\"x\":\"").? + 5;
    const x = json[x_start .. x_start + 43];
    try std.testing.expectEqual(@as(u8, '"'), json[x_start + 43]);
    try std.testing.expectEqual(@as(usize, 43), x.len);
    // 32 字节 → base64url 43 字符，解回来必须正好 32 字节
    const x_raw = try b64urlDecodeAlloc(a, x);
    defer a.free(x_raw);
    try std.testing.expectEqual(@as(usize, 32), x_raw.len);
    try std.testing.expectEqualSlices(u8, &jwk.x, x_raw);

    // 指纹 = SHA-256(规范 JSON)
    const tp = try jwk.thumbprint(a);
    var expect: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(json, &expect, .{});
    try std.testing.expectEqualSlices(u8, &expect, &tp);

    const tp_b64 = try jwk.thumbprintB64Url(a);
    defer a.free(tp_b64);
    try std.testing.expectEqual(@as(usize, 43), tp_b64.len);
}

test "jws: ES256 签名可被 std 验签通过；header 带 jwk（newAccount）" {
    const a = std.testing.allocator;
    const kp = testutil.testKeyPair();
    const payload = "{\"termsOfServiceAgreed\":true}";
    var signed = try signFlattened(a, kp, .{
        .url = "https://acme.example/new-account",
        .nonce = "nonce-123",
    }, payload);
    defer signed.deinit(a);

    const input = try signed.signingInputAlloc(a);
    defer a.free(input);

    const sig = try signatureFromB64(signed.signature_b64);
    try sig.verify(input, kp.public_key);

    const hdr_json = try b64urlDecodeAlloc(a, signed.protected_b64);
    defer a.free(hdr_json);
    try std.testing.expect(std.mem.indexOf(u8, hdr_json, "\"alg\":\"ES256\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, hdr_json, "\"jwk\":{\"crv\":\"P-256\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, hdr_json, "\"kid\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, hdr_json, "\"url\":\"https://acme.example/new-account\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, hdr_json, "\"nonce\":\"nonce-123\"") != null);

    const pl = try b64urlDecodeAlloc(a, signed.payload_b64);
    defer a.free(pl);
    try std.testing.expectEqualStrings(payload, pl);
}

test "jws: 带 kid 的签名 + POST-as-GET（空 payload）" {
    const a = std.testing.allocator;
    const kp = testutil.testKeyPair();
    var signed = try signFlattened(a, kp, .{
        .url = "https://acme.example/order/1",
        .nonce = "n2",
        .kid = "https://acme.example/acct/7",
    }, "");
    defer signed.deinit(a);

    try std.testing.expectEqualStrings("", signed.payload_b64); // 空 payload 编码成空串

    const input = try signed.signingInputAlloc(a);
    defer a.free(input);
    const sig = try signatureFromB64(signed.signature_b64);
    try sig.verify(input, kp.public_key);

    const hdr_json = try b64urlDecodeAlloc(a, signed.protected_b64);
    defer a.free(hdr_json);
    try std.testing.expect(std.mem.indexOf(u8, hdr_json, "\"kid\":\"https://acme.example/acct/7\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, hdr_json, "\"jwk\"") == null);

    // 扁平 JSON 结构可被 std.json 解析出三段
    const body = try signed.toJsonAlloc(a);
    defer a.free(body);
    var parsed = try std.json.parseFromSlice(std.json.Value, a, body, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try std.testing.expect(obj.get("protected") != null);
    try std.testing.expect(obj.get("payload") != null);
    try std.testing.expect(obj.get("signature") != null);
}

test "jws: 篡改签名后验签必须失败" {
    const a = std.testing.allocator;
    const kp = testutil.testKeyPair();
    var signed = try signFlattened(a, kp, .{
        .url = "https://acme.example/x",
        .nonce = "n",
    }, "{}");
    defer signed.deinit(a);

    signed.payload_b64[0] = if (signed.payload_b64[0] == 'e') 'f' else 'e';

    const input = try signed.signingInputAlloc(a);
    defer a.free(input);
    const sig = try signatureFromB64(signed.signature_b64);
    try std.testing.expectError(error.SignatureVerificationFailed, sig.verify(input, kp.public_key));
}
