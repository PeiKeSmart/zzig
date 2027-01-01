//! 测试夹具：用本仓库的 DER 编码器拼一张**自签证书**（ECDSA P-256 + SAN），
//! 再交给 `std.crypto.Certificate.parse` / `Parsed.verify` 做**独立实现**的交叉校验。
//!
//! 只在测试里用（不参与运行期）。三期「内网自建 CA」会在这里长成正式的签发器。

const std = @import("std");
const der = @import("der.zig");
const csr = @import("csr.zig");

pub const KeyPair = std.crypto.sign.ecdsa.EcdsaP256Sha256.KeyPair;

/// 固定的 P-256 测试密钥（seed 取 1..32，确定性，便于复现测试）。
pub fn testKeyPair() KeyPair {
    var seed: [KeyPair.seed_length]u8 = undefined;
    for (&seed, 0..) |*b, i| b.* = @intCast((i % 255) + 1);
    return KeyPair.generateDeterministic(seed) catch @panic("test seed invalid");
}

/// 自签 X.509 v3 证书（DER）。
pub fn selfSignedCert(
    a: std.mem.Allocator,
    kp: KeyPair,
    common_name: []const u8,
    dns_names: []const []const u8,
    not_before: u64,
    not_after: u64,
) ![]u8 {
    const sig_alg_oid = try der.oidTlv(a, &der.oid.ecdsa_with_sha256);
    defer a.free(sig_alg_oid);
    const alg_id = try der.sequence(a, &.{sig_alg_oid});
    defer a.free(alg_id);

    const version = try der.contextConstructed(a, 0, &.{ 0x02, 0x01, 0x02 }); // [0] EXPLICIT v3(2)
    defer a.free(version);

    const serial = try der.integerU64(a, 0x0123456789);
    defer a.free(serial);

    const issuer = try csr.name(a, common_name);
    defer a.free(issuer);
    const subject = try csr.name(a, common_name);
    defer a.free(subject);

    const nb = try der.time(a, not_before);
    defer a.free(nb);
    const na = try der.time(a, not_after);
    defer a.free(na);
    const validity = try der.sequence(a, &.{ nb, na });
    defer a.free(validity);

    const pub_info = try csr.spki(a, kp);
    defer a.free(pub_info);

    const ext = try csr.sanExtension(a, dns_names);
    defer a.free(ext);
    const exts = try der.sequence(a, &.{ext});
    defer a.free(exts);
    const exts_wrapped = try der.contextConstructed(a, 3, exts); // [3] EXPLICIT
    defer a.free(exts_wrapped);

    const tbs = try der.sequence(a, &.{ version, serial, alg_id, issuer, validity, subject, pub_info, exts_wrapped });
    defer a.free(tbs);

    const sig = try kp.sign(tbs, null);
    var der_sig_buf: [std.crypto.sign.ecdsa.EcdsaP256Sha256.Signature.der_encoded_length_max]u8 = undefined;
    const der_sig = sig.toDer(&der_sig_buf);
    const sig_bits = try der.bitString(a, der_sig);
    defer a.free(sig_bits);

    return der.sequence(a, &.{ tbs, alg_id, sig_bits });
}
