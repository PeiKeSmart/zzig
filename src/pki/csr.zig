//! PKCS#10 证书签名请求（CSR）生成：ECDSA P-256 + SAN。
//!
//! 结构（RFC 2986）：
//! ```
//! CertificationRequest ::= SEQUENCE {
//!   certificationRequestInfo CertRequestInfo,   -- 被签名的字节
//!   signatureAlgorithm       AlgorithmIdentifier, -- ecdsa-with-SHA256
//!   signature                BIT STRING            -- DER(SEQUENCE { r, s })
//! }
//! CertRequestInfo ::= SEQUENCE {
//!   version      INTEGER 0,
//!   subject      Name,
//!   subjectPKInfo SubjectPublicKeyInfo,
//!   attributes   [0] IMPLICIT SET OF Attribute   -- extensionRequest → subjectAltName
//! }
//! ```
//! ACME 的 `finalize` 要的就是这里的 DER（再 b64url 编码）。

const std = @import("std");
const der = @import("der.zig");

pub const KeyPair = std.crypto.sign.ecdsa.EcdsaP256Sha256.KeyPair;
const Signature = std.crypto.sign.ecdsa.EcdsaP256Sha256.Signature;

pub const Options = struct {
    /// 主题 CN（可空；空则 subject 为空 Name）
    common_name: []const u8 = "",
    /// SAN 的 dNSName 列表（LE 要求至少给一个；通配符写 `*.example.com`）
    dns_names: []const []const u8 = &.{},
};

/// X.500 Name：只放一个 CN（RDN = SET { SEQUENCE { OID commonName, UTF8String } }）。
pub fn name(a: std.mem.Allocator, common_name: []const u8) ![]u8 {
    if (common_name.len == 0) return der.sequence(a, &.{});
    const cn = try der.oidTlv(a, &der.oid.common_name);
    defer a.free(cn);
    const val = try der.utf8String(a, common_name);
    defer a.free(val);
    const atv = try der.sequence(a, &.{ cn, val });
    defer a.free(atv);
    const rdn = try der.set(a, &.{atv});
    defer a.free(rdn);
    return der.sequence(a, &.{rdn});
}

/// SubjectPublicKeyInfo：`{ SEQUENCE { id-ecPublicKey, prime256v1 }, BIT STRING(0x04||X||Y) }`
pub fn spki(a: std.mem.Allocator, kp: KeyPair) ![]u8 {
    const alg = try der.oidTlv(a, &der.oid.ec_public_key);
    defer a.free(alg);
    const curve = try der.oidTlv(a, &der.oid.prime256v1);
    defer a.free(curve);
    const alg_id = try der.sequence(a, &.{ alg, curve });
    defer a.free(alg_id);
    const sec1 = kp.public_key.toUncompressedSec1();
    const bits = try der.bitString(a, &sec1);
    defer a.free(bits);
    return der.sequence(a, &.{ alg_id, bits });
}

pub fn sanExtension(a: std.mem.Allocator, dns_names: []const []const u8) ![]u8 {
    var items: std.ArrayList([]const u8) = .empty;
    defer {
        for (items.items) |it| a.free(it);
        items.deinit(a);
    }
    for (dns_names) |d| {
        const t = try der.contextPrimitive(a, 2, d); // [2] IMPLICIT IA5String dNSName
        try items.append(a, t);
    }
    const gns = try der.sequence(a, items.items);
    defer a.free(gns);
    const oct = try der.octetString(a, gns);
    defer a.free(oct);
    const o = try der.oidTlv(a, &der.oid.subject_alt_name);
    defer a.free(o);
    return der.sequence(a, &.{ o, oct });
}

/// `CertificationRequestInfo`（被签名的那段 TLV）。
pub fn buildCertificationRequestInfo(a: std.mem.Allocator, kp: KeyPair, opts: Options) ![]u8 {
    const version = try der.integerU64(a, 0);
    defer a.free(version);

    const subject = try name(a, opts.common_name);
    defer a.free(subject);

    const pub_info = try spki(a, kp);
    defer a.free(pub_info);

    // attributes [0] IMPLICIT SET OF Attribute { extensionRequest → Extensions }
    const san = try sanExtension(a, opts.dns_names);
    defer a.free(san);
    const exts = try der.sequence(a, &.{san});
    defer a.free(exts);
    const ext_req_oid = try der.oidTlv(a, &der.oid.extension_request);
    defer a.free(ext_req_oid);
    const ext_req_vals = try der.set(a, &.{exts});
    defer a.free(ext_req_vals);
    const attr = try der.sequence(a, &.{ ext_req_oid, ext_req_vals });
    defer a.free(attr);
    const attributes = try der.contextConstructed(a, 0, attr); // [0] IMPLICIT（内容直接是 Attribute）
    defer a.free(attributes);

    return der.sequence(a, &.{ version, subject, pub_info, attributes });
}

/// 完整 CSR（DER）。
pub fn buildDer(a: std.mem.Allocator, kp: KeyPair, opts: Options) ![]u8 {
    const cri = try buildCertificationRequestInfo(a, kp, opts);
    defer a.free(cri);

    const sig_alg_oid = try der.oidTlv(a, &der.oid.ecdsa_with_sha256);
    defer a.free(sig_alg_oid);
    const alg_id = try der.sequence(a, &.{sig_alg_oid});
    defer a.free(alg_id);

    const sig = try kp.sign(cri, null);
    var der_sig_buf: [Signature.der_encoded_length_max]u8 = undefined;
    const der_sig = sig.toDer(&der_sig_buf);
    const sig_bits = try der.bitString(a, der_sig);
    defer a.free(sig_bits);

    return der.sequence(a, &.{ cri, alg_id, sig_bits });
}

/// 完整 CSR（PEM，`CERTIFICATE REQUEST`）。
pub fn buildPem(a: std.mem.Allocator, kp: KeyPair, opts: Options) ![]u8 {
    const pem = @import("pem.zig");
    const d = try buildDer(a, kp, opts);
    defer a.free(d);
    return pem.encodeAlloc(a, "CERTIFICATE REQUEST", d);
}

// ———————————————————————— 测试 ————————————————————————

const testutil = @import("testutil.zig");
const Elem = std.crypto.Certificate.der.Element;

fn content(bytes: []const u8, e: Elem) []const u8 {
    return bytes[e.slice.start..e.slice.end];
}

test "csr: 结构正确（version 0 / CN / SAN / extensionRequest）" {
    const a = std.testing.allocator;
    const kp = testutil.testKeyPair();
    const cri = try buildCertificationRequestInfo(a, kp, .{
        .common_name = "example.com",
        .dns_names = &.{ "example.com", "*.example.com" },
    });
    defer a.free(cri);

    try der.validate(cri);
    const seq = try Elem.parse(cri, 0);
    try std.testing.expectEqual(@as(u8, 0x30), cri[0]);

    // ① version INTEGER 0
    const version = try Elem.parse(cri, seq.slice.start);
    try std.testing.expectEqual(@as(u8, 0x02), cri[version.slice.start - 2]);
    try std.testing.expectEqualSlices(u8, &.{0}, content(cri, version));

    // ② subject 里必须出现 CN 的 OID 与值
    const subject = try Elem.parse(cri, version.slice.end);
    try std.testing.expect(std.mem.indexOf(u8, content(cri, subject), &der.oid.common_name) != null);
    try std.testing.expect(std.mem.indexOf(u8, content(cri, subject), "example.com") != null);

    // ③ attributes 里必须出现 extensionRequest OID、SAN OID 与两个域名
    const spki_elem = try Elem.parse(cri, subject.slice.end);
    const attrs = try Elem.parse(cri, spki_elem.slice.end);
    try std.testing.expectEqual(@as(u8, 0xa0), cri[attrs.slice.start - 2]);
    const a_content = content(cri, attrs);
    try std.testing.expect(std.mem.indexOf(u8, a_content, &der.oid.extension_request) != null);
    try std.testing.expect(std.mem.indexOf(u8, a_content, &der.oid.subject_alt_name) != null);
    try std.testing.expect(std.mem.indexOf(u8, a_content, "example.com") != null);
    try std.testing.expect(std.mem.indexOf(u8, a_content, "*.example.com") != null);
}

test "csr: 签名可被 std 验签通过（独立实现交叉校验）" {
    const a = std.testing.allocator;
    const kp = testutil.testKeyPair();
    const opts: Options = .{ .common_name = "example.com", .dns_names = &.{"example.com"} };

    const cri = try buildCertificationRequestInfo(a, kp, opts);
    defer a.free(cri);
    const csr_der = try buildDer(a, kp, opts);
    defer a.free(csr_der);
    try der.validate(csr_der);

    // CSR = SEQUENCE { CRI, algId, signature BIT STRING }
    const top = try Elem.parse(csr_der, 0);
    const cri_in_csr = try Elem.parse(csr_der, top.slice.start);
    try std.testing.expectEqualSlices(u8, content(cri, try Elem.parse(cri, 0)), content(csr_der, cri_in_csr));

    const alg_id = try Elem.parse(csr_der, cri_in_csr.slice.end);
    try std.testing.expect(std.mem.indexOf(u8, content(csr_der, alg_id), &der.oid.ecdsa_with_sha256) != null);

    const sig_bits = try Elem.parse(csr_der, alg_id.slice.end);
    try std.testing.expectEqual(@as(u8, 0x03), csr_der[sig_bits.slice.start - 2]);
    const bits_content = content(csr_der, sig_bits);
    try std.testing.expectEqual(@as(u8, 0), bits_content[0]); // unused bits = 0
    const sig_der = bits_content[1..];

    const sig = try Signature.fromDer(sig_der);
    try sig.verify(cri, kp.public_key);
}

test "csr: 篡改 CRI 后验签失败" {
    const a = std.testing.allocator;
    const kp = testutil.testKeyPair();
    const opts: Options = .{ .common_name = "example.com", .dns_names = &.{"example.com"} };
    const cri = try buildCertificationRequestInfo(a, kp, opts);
    defer a.free(cri);
    const csr_der = try buildDer(a, kp, opts);
    defer a.free(csr_der);

    const top = try Elem.parse(csr_der, 0);
    const cri_in_csr = try Elem.parse(csr_der, top.slice.start);
    const alg_id = try Elem.parse(csr_der, cri_in_csr.slice.end);
    const sig_bits = try Elem.parse(csr_der, alg_id.slice.end);
    const sig_der = content(csr_der, sig_bits)[1..];
    const sig = try Signature.fromDer(sig_der);

    // 把 CN 改掉一个字符 → 原签名必须验不过
    const off = std.mem.indexOf(u8, cri, "example.com").?;
    const tampered = try a.dupe(u8, cri);
    defer a.free(tampered);
    tampered[off] = 'E';
    try std.testing.expectError(error.SignatureVerificationFailed, sig.verify(tampered, kp.public_key));
}

test "csr: PEM 输出可被 pem 模块解回（DER 一致）" {
    const a = std.testing.allocator;
    const pem = @import("pem.zig");
    const kp = testutil.testKeyPair();
    const opts: Options = .{ .common_name = "example.com", .dns_names = &.{"example.com"} };

    const d = try buildDer(a, kp, opts);
    defer a.free(d);
    const text = try buildPem(a, kp, opts);
    defer a.free(text);
    try std.testing.expect(std.mem.startsWith(u8, text, "-----BEGIN CERTIFICATE REQUEST-----\n"));
    const back = (try pem.decodeFirst(a, "CERTIFICATE REQUEST", text)) orelse return error.TestExpectedEqual;
    defer a.free(back);
    try std.testing.expectEqualSlices(u8, d, back);
}
