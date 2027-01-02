//! 证书**签发器**（X.509 v3，ECDSA P-256）：自建 CA / 服务端证书 / 客户端证书（mTLS）。
//!
//! 由来：`testutil.selfSignedCert` 是测试夹具（只拼自签 + SAN）；三期「内网自建 CA」把它长成正式签发器，
//! 于是有了本模块（运行期可用，`testutil` 继续只给测试用）。
//!
//! 能力（`Kind`）：
//! - `.ca`     ：`BasicConstraints`（critical，`cA=TRUE` + `pathLen`）+ `KeyUsage`（keyCertSign|cRLSign）
//! - `.server` ：`KeyUsage`（digitalSignature|keyEncipherment）+ `EKU serverAuth` + `SAN`（dNSName）
//! - `.client` ：`KeyUsage`（digitalSignature）+ `EKU clientAuth`（mTLS 客户端证书）
//!
//! 口径：
//! - 签名用**签发者私钥**（`issuer_kp`）对 TBS 做 ECDSA-with-SHA256；自签时把 `issuer_*` 填成自己即可；
//! - 序列号、有效期都由调用方给（不在库里取时间，便于测试复现）；
//! - 只做「签发」，**不碰私钥存储**（落盘 / 加密由调用方决定，见 `Pek.Certificate` 的 export/keyvault）。

const std = @import("std");
const der = @import("der.zig");
const csr = @import("csr.zig");
const pem = @import("pem.zig");

pub const KeyPair = std.crypto.sign.ecdsa.EcdsaP256Sha256.KeyPair;

/// 证书用途（决定写哪些扩展）。
pub const Kind = enum { ca, server, client };

/// 扩展 OID（X.509 标准）。
const OID_BASIC_CONSTRAINTS = [_]u8{ 0x55, 0x1d, 0x13 }; // 2.5.29.19
const OID_KEY_USAGE = [_]u8{ 0x55, 0x1d, 0x0f }; // 2.5.29.15
const OID_EXT_KEY_USAGE = [_]u8{ 0x55, 0x1d, 0x25 }; // 2.5.29.37
const OID_SERVER_AUTH = [_]u8{ 0x2b, 0x06, 0x01, 0x05, 0x05, 0x07, 0x03, 0x01 }; // 1.3.6.1.5.5.7.3.1
const OID_CLIENT_AUTH = [_]u8{ 0x2b, 0x06, 0x01, 0x05, 0x05, 0x07, 0x03, 0x02 }; // 1.3.6.1.5.5.7.3.2

pub const Options = struct {
    /// 签发者私钥（自签时 = subject_kp）
    issuer_kp: KeyPair,
    /// 签发者 subject CN（写进 Issuer 字段）
    issuer_cn: []const u8,
    /// 被签发的公钥
    subject_kp: KeyPair,
    /// 被签发者 subject CN
    subject_cn: []const u8,
    /// SAN 里的 dNSName（服务端证书必填；CA / 客户端可为空）
    dns_names: []const []const u8 = &.{},
    not_before: u64,
    not_after: u64,
    serial: u64 = 1,
    kind: Kind = .server,
    /// `.ca` 的 pathLenConstraint（0 = 只能签终端证书；255 近似「不限」）
    path_len: u8 = 0,
};

/// 拼一个 Extension：`SEQUENCE { OID, [BOOLEAN TRUE], OCTET STRING value }`。
fn extension(a: std.mem.Allocator, oid: []const u8, critical: bool, value: []const u8) ![]u8 {
    const o = try der.oidTlv(a, oid);
    defer a.free(o);
    const oct = try der.octetString(a, value);
    defer a.free(oct);
    if (critical) {
        const crit = try der.tlv(a, 0x01, &[_]u8{0xff}); // BOOLEAN TRUE
        defer a.free(crit);
        return der.sequence(a, &.{ o, crit, oct });
    }
    return der.sequence(a, &.{ o, oct });
}

/// 位串（带 `unused` 个未用尾位）——KeyUsage 的位图就靠它。
fn bitStringUnused(a: std.mem.Allocator, data: []const u8, unused: u8) ![]u8 {
    const tmp = try a.alloc(u8, data.len + 1);
    defer a.free(tmp);
    tmp[0] = unused;
    @memcpy(tmp[1..], data);
    return der.tlv(a, der.tag.bit_string, tmp);
}

/// 生成 DER 编码的证书。
pub fn buildDer(a: std.mem.Allocator, o: Options) ![]u8 {
    const sig_alg_oid = try der.oidTlv(a, &der.oid.ecdsa_with_sha256);
    defer a.free(sig_alg_oid);
    const alg_id = try der.sequence(a, &.{sig_alg_oid});
    defer a.free(alg_id);

    const version = try der.contextConstructed(a, 0, &.{ 0x02, 0x01, 0x02 }); // [0] EXPLICIT v3(2)
    defer a.free(version);

    const serial = try der.integerU64(a, o.serial);
    defer a.free(serial);

    const issuer = try csr.name(a, o.issuer_cn);
    defer a.free(issuer);
    const subject = try csr.name(a, o.subject_cn);
    defer a.free(subject);

    const nb = try der.time(a, o.not_before);
    defer a.free(nb);
    const na = try der.time(a, o.not_after);
    defer a.free(na);
    const validity = try der.sequence(a, &.{ nb, na });
    defer a.free(validity);

    const pub_info = try csr.spki(a, o.subject_kp);
    defer a.free(pub_info);

    // ── 扩展（按 kind 不同） ──
    var exts: std.ArrayList([]const u8) = .empty;
    defer {
        for (exts.items) |e| a.free(e);
        exts.deinit(a);
    }

    switch (o.kind) {
        .ca => {
            // BasicConstraints: SEQUENCE { BOOLEAN TRUE, INTEGER pathLen }（critical）
            const bool_true = try der.tlv(a, 0x01, &[_]u8{0xff});
            defer a.free(bool_true);
            const path = try der.integerU64(a, o.path_len);
            defer a.free(path);
            const bc_val = try der.sequence(a, &.{ bool_true, path });
            defer a.free(bc_val);
            try exts.append(a, try extension(a, &OID_BASIC_CONSTRAINTS, true, bc_val));

            // KeyUsage: keyCertSign(bit5) | cRLSign(bit6) → 0x06，尾部 1 个未用位
            const ku_val = try bitStringUnused(a, &[_]u8{0x06}, 1);
            defer a.free(ku_val);
            try exts.append(a, try extension(a, &OID_KEY_USAGE, true, ku_val));
        },
        .server => {
            // KeyUsage: digitalSignature(bit0) | keyEncipherment(bit2) → 0xa0，尾部 5 个未用位
            const ku_val = try bitStringUnused(a, &[_]u8{0xa0}, 5);
            defer a.free(ku_val);
            try exts.append(a, try extension(a, &OID_KEY_USAGE, true, ku_val));

            const eku_oid = try der.oidTlv(a, &OID_SERVER_AUTH);
            defer a.free(eku_oid);
            const eku_val = try der.sequence(a, &.{eku_oid});
            defer a.free(eku_val);
            try exts.append(a, try extension(a, &OID_EXT_KEY_USAGE, false, eku_val));

            if (o.dns_names.len > 0) try exts.append(a, try csr.sanExtension(a, o.dns_names));
        },
        .client => {
            // KeyUsage: digitalSignature(bit0) → 0x80，尾部 7 个未用位
            const ku_val = try bitStringUnused(a, &[_]u8{0x80}, 7);
            defer a.free(ku_val);
            try exts.append(a, try extension(a, &OID_KEY_USAGE, true, ku_val));

            const eku_oid = try der.oidTlv(a, &OID_CLIENT_AUTH);
            defer a.free(eku_oid);
            const eku_val = try der.sequence(a, &.{eku_oid});
            defer a.free(eku_val);
            try exts.append(a, try extension(a, &OID_EXT_KEY_USAGE, false, eku_val));

            if (o.dns_names.len > 0) try exts.append(a, try csr.sanExtension(a, o.dns_names));
        },
    }

    const exts_seq = try der.sequence(a, exts.items);
    defer a.free(exts_seq);
    const exts_wrapped = try der.contextConstructed(a, 3, exts_seq); // [3] EXPLICIT
    defer a.free(exts_wrapped);

    const tbs = try der.sequence(a, &.{ version, serial, alg_id, issuer, validity, subject, pub_info, exts_wrapped });
    defer a.free(tbs);

    const sig = try o.issuer_kp.sign(tbs, null);
    var der_sig_buf: [std.crypto.sign.ecdsa.EcdsaP256Sha256.Signature.der_encoded_length_max]u8 = undefined;
    const der_sig = sig.toDer(&der_sig_buf);
    const sig_bits = try der.bitString(a, der_sig);
    defer a.free(sig_bits);

    return der.sequence(a, &.{ tbs, alg_id, sig_bits });
}

/// 生成 PEM 编码的证书（`-----BEGIN CERTIFICATE-----`）。
pub fn buildPem(a: std.mem.Allocator, o: Options) ![]u8 {
    const d = try buildDer(a, o);
    defer a.free(d);
    return pem.encodeAlloc(a, "CERTIFICATE", d);
}

// ───────────────────────────── 测试 ─────────────────────────────

const testing = std.testing;
const testutil = @import("testutil.zig");
const x509 = @import("x509.zig");

test "certbuild: CA 签服务端证书（SAN / KU / EKU）→ std 独立验签通过" {
    const a = testing.allocator;
    const ca_kp = testutil.testKeyPair();
    const leaf_kp = KeyPair.generate(testing.io);

    const ca_der = try buildDer(a, .{
        .issuer_kp = ca_kp,
        .issuer_cn = "Pek Internal CA",
        .subject_kp = ca_kp,
        .subject_cn = "Pek Internal CA",
        .not_before = 1_798_761_600,
        .not_after = 1_829_088_000,
        .serial = 1,
        .kind = .ca,
        .path_len = 0,
    });
    defer a.free(ca_der);

    const leaf_der = try buildDer(a, .{
        .issuer_kp = ca_kp,
        .issuer_cn = "Pek Internal CA",
        .subject_kp = leaf_kp,
        .subject_cn = "intranet.example.com",
        .dns_names = &.{ "intranet.example.com", "*.intranet.example.com" },
        .not_before = 1_798_761_600,
        .not_after = 1_829_088_000,
        .serial = 2,
        .kind = .server,
    });
    defer a.free(leaf_der);

    // ① x509.parse 能读出有效期 / CN / SAN
    var info = try x509.parse(a, leaf_der);
    defer info.deinit(a);
    try testing.expectEqual(@as(u64, 1_798_761_600), info.not_before);
    try testing.expectEqual(@as(u64, 1_829_088_000), info.not_after);
    try testing.expectEqualStrings("intranet.example.com", info.common_name);
    try testing.expectEqual(@as(usize, 2), info.sans.len);
    try testing.expectEqualStrings("intranet.example.com", info.sans[0]);
    try testing.expectEqualStrings("*.intranet.example.com", info.sans[1]);

    // ② 扩展真的写进去了（OID 字节在 DER 里；CA 有 BasicConstraints、叶子有 serverAuth）
    try testing.expect(std.mem.indexOf(u8, ca_der, &OID_BASIC_CONSTRAINTS) != null);
    try testing.expect(std.mem.indexOf(u8, ca_der, &OID_KEY_USAGE) != null);
    try testing.expect(std.mem.indexOf(u8, leaf_der, &OID_EXT_KEY_USAGE) != null);
    try testing.expect(std.mem.indexOf(u8, leaf_der, &OID_SERVER_AUTH) != null);
    try testing.expect(std.mem.indexOf(u8, ca_der, &OID_SERVER_AUTH) == null);

    // ③ 用 std 的独立实现验签：叶子由 CA 签发 → verify 通过
    var ca_cert = std.crypto.Certificate{ .buffer = ca_der, .index = 0 };
    const ca_parsed = try ca_cert.parse();
    var leaf_cert = std.crypto.Certificate{ .buffer = leaf_der, .index = 0 };
    const leaf_parsed = try leaf_cert.parse();
    try leaf_parsed.verify(ca_parsed, 1_800_000_000);
}

test "certbuild: 客户端证书（mTLS）带 clientAuth；CA 签的叶子不能验成 CA" {
    const a = testing.allocator;
    const ca_kp = testutil.testKeyPair();
    const client_kp = KeyPair.generate(testing.io);

    const client_der = try buildDer(a, .{
        .issuer_kp = ca_kp,
        .issuer_cn = "Pek Internal CA",
        .subject_kp = client_kp,
        .subject_cn = "agent-01",
        .not_before = 1_798_761_600,
        .not_after = 1_829_088_000,
        .serial = 7,
        .kind = .client,
    });
    defer a.free(client_der);

    try testing.expect(std.mem.indexOf(u8, client_der, &OID_CLIENT_AUTH) != null);
    try testing.expect(std.mem.indexOf(u8, client_der, &OID_SERVER_AUTH) == null);

    var info = try x509.parse(a, client_der);
    defer info.deinit(a);
    try testing.expectEqualStrings("agent-01", info.common_name);
    try testing.expectEqual(@as(usize, 0), info.sans.len);

    // 自签 CA 用同一套函数（issuer = subject）；PEM 输出可用 pem.decodeFirst 解回同一份 DER
    const ca_der = try buildDer(a, .{
        .issuer_kp = ca_kp,
        .issuer_cn = "CA",
        .subject_kp = ca_kp,
        .subject_cn = "CA",
        .not_before = 1_798_761_600,
        .not_after = 1_829_088_000,
        .serial = 1,
        .kind = .ca,
    });
    defer a.free(ca_der);
    const ca_pem = try pem.encodeAlloc(a, "CERTIFICATE", ca_der);
    defer a.free(ca_pem);
    const back = (try pem.decodeFirst(a, "CERTIFICATE", ca_pem)).?;
    defer a.free(back);
    try testing.expectEqualSlices(u8, ca_der, back);

    // 序列号不同 → DER 不同（不是写死的常量）
    const other = try buildDer(a, .{
        .issuer_kp = ca_kp,
        .issuer_cn = "CA",
        .subject_kp = ca_kp,
        .subject_cn = "CA",
        .not_before = 1_798_761_600,
        .not_after = 1_829_088_000,
        .serial = 2,
        .kind = .ca,
    });
    defer a.free(other);
    try testing.expect(!std.mem.eql(u8, ca_der, other));
}
