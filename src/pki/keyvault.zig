//! 私钥静态加密（AES-256-GCM）。
//!
//! 落盘格式：`sealed = nonce(12) || ciphertext(N) || tag(16)`。
//! AAD 由调用方传入（约定为 `证书名 + "\n" + 域名逗号列表`），用来**防调包**：
//! 把 A 证书的密文换到 B 证书行上，解密会直接失败。
//!
//! 本模块不碰文件系统：密钥文件（`Config/cert-store.key`）的读写与首启生成在接入层做，
//! 保证「纯内存可测」。密钥文件**不进仓库、不进发布包**。

const std = @import("std");
const Aes = std.crypto.aead.aes_gcm.Aes256Gcm;

pub const key_len: usize = Aes.key_length; // 32
pub const nonce_len: usize = Aes.nonce_length; // 12
pub const tag_len: usize = Aes.tag_length; // 16

pub const Key = [key_len]u8;

pub const SealError = error{
    InvalidSealed,
    AuthenticationFailed,
};

/// 生成本地密钥（32 字节随机）。
pub fn generateKey(io: std.Io) Key {
    var k: Key = undefined;
    io.random(&k);
    return k;
}

pub fn randomNonce(io: std.Io) [nonce_len]u8 {
    var n: [nonce_len]u8 = undefined;
    io.random(&n);
    return n;
}

pub fn keyToHexAlloc(a: std.mem.Allocator, key: Key) ![]u8 {
    const hex = "0123456789abcdef";
    const out = try a.alloc(u8, key_len * 2);
    for (key, 0..) |b, i| {
        out[i * 2] = hex[b >> 4];
        out[i * 2 + 1] = hex[b & 0x0f];
    }
    return out;
}

pub fn keyFromHex(text_in: []const u8) !Key {
    const text = std.mem.trim(u8, text_in, " \t\r\n");
    if (text.len != key_len * 2) return error.InvalidKeyHex;
    var out: Key = undefined;
    for (&out, 0..) |*b, i| {
        const hi = try hexVal(text[i * 2]);
        const lo = try hexVal(text[i * 2 + 1]);
        b.* = (hi << 4) | lo;
    }
    return out;
}

fn hexVal(ch: u8) !u8 {
    return switch (ch) {
        '0'...'9' => ch - '0',
        'a'...'f' => ch - 'a' + 10,
        'A'...'F' => ch - 'A' + 10,
        else => error.InvalidKeyHex,
    };
}

/// 用指定 nonce 加密（测试可复现）。返回 `nonce || ciphertext || tag`。
pub fn sealWithNonce(a: std.mem.Allocator, key: Key, nonce: [nonce_len]u8, plaintext: []const u8, aad: []const u8) ![]u8 {
    const out = try a.alloc(u8, nonce_len + plaintext.len + tag_len);
    errdefer a.free(out);
    @memcpy(out[0..nonce_len], &nonce);
    const ct = out[nonce_len .. nonce_len + plaintext.len];
    var tag: [tag_len]u8 = undefined;
    Aes.encrypt(ct, &tag, plaintext, aad, nonce, key);
    @memcpy(out[nonce_len + plaintext.len ..], &tag);
    return out;
}

/// 随机 nonce 加密（生产用）。
pub fn seal(a: std.mem.Allocator, io: std.Io, key: Key, plaintext: []const u8, aad: []const u8) ![]u8 {
    return sealWithNonce(a, key, randomNonce(io), plaintext, aad);
}

/// 解密。AAD / 密钥不对 / 被改过 → `error.AuthenticationFailed`；长度不够 → `error.InvalidSealed`。
pub fn open(a: std.mem.Allocator, key: Key, sealed: []const u8, aad: []const u8) ![]u8 {
    if (sealed.len < nonce_len + tag_len) return error.InvalidSealed;
    var nonce: [nonce_len]u8 = undefined;
    @memcpy(&nonce, sealed[0..nonce_len]);
    const ct_len = sealed.len - nonce_len - tag_len;
    const ct = sealed[nonce_len .. nonce_len + ct_len];
    var tag: [tag_len]u8 = undefined;
    @memcpy(&tag, sealed[nonce_len + ct_len ..][0..tag_len]);

    const out = try a.alloc(u8, ct_len);
    errdefer a.free(out);
    try Aes.decrypt(out, ct, tag, aad, nonce, key);
    return out;
}

// ———————————————————————— 测试 ————————————————————————

const test_key: Key = .{
    0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0a, 0x0b, 0x0c, 0x0d, 0x0e, 0x0f,
    0x10, 0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17, 0x18, 0x19, 0x1a, 0x1b, 0x1c, 0x1d, 0x1e, 0x1f,
};
const test_nonce: [nonce_len]u8 = .{ 0xa0, 0xa1, 0xa2, 0xa3, 0xa4, 0xa5, 0xa6, 0xa7, 0xa8, 0xa9, 0xaa, 0xab };
const test_priv = [_]u8{ 0xde, 0xad, 0xbe, 0xef, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0a, 0x0b, 0x0c };
const test_aad = "example.com\nexample.com,www.example.com";

test "keyvault: 加密→解密往返，布局为 nonce||ct||tag" {
    const a = std.testing.allocator;
    const sealed = try sealWithNonce(a, test_key, test_nonce, &test_priv, test_aad);
    defer a.free(sealed);

    try std.testing.expectEqual(nonce_len + test_priv.len + tag_len, sealed.len);
    try std.testing.expectEqualSlices(u8, &test_nonce, sealed[0..nonce_len]);
    // 密文不能等于明文
    try std.testing.expect(!std.mem.eql(u8, &test_priv, sealed[nonce_len .. nonce_len + test_priv.len]));

    const pt = try open(a, test_key, sealed, test_aad);
    defer a.free(pt);
    try std.testing.expectEqualSlices(u8, &test_priv, pt);
}

test "keyvault: 密文被改 → 解密失败" {
    const a = std.testing.allocator;
    const sealed = try sealWithNonce(a, test_key, test_nonce, &test_priv, test_aad);
    defer a.free(sealed);

    const tampered = try a.dupe(u8, sealed);
    defer a.free(tampered);
    tampered[nonce_len] ^= 0x01; // 翻 1 bit
    try std.testing.expectError(error.AuthenticationFailed, open(a, test_key, tampered, test_aad));

    const bad_tag = try a.dupe(u8, sealed);
    defer a.free(bad_tag);
    bad_tag[bad_tag.len - 1] ^= 0x01;
    try std.testing.expectError(error.AuthenticationFailed, open(a, test_key, bad_tag, test_aad));
}

test "keyvault: AAD 不符 / 密钥不符 → 解密失败（防调包）" {
    const a = std.testing.allocator;
    const sealed = try sealWithNonce(a, test_key, test_nonce, &test_priv, test_aad);
    defer a.free(sealed);

    try std.testing.expectError(error.AuthenticationFailed, open(a, test_key, sealed, "example.org\nexample.org"));

    var other_key = test_key;
    other_key[0] ^= 0xff;
    try std.testing.expectError(error.AuthenticationFailed, open(a, other_key, sealed, test_aad));
}

test "keyvault: 太短的密文报 InvalidSealed" {
    const a = std.testing.allocator;
    try std.testing.expectError(error.InvalidSealed, open(a, test_key, "short", test_aad));
}

test "keyvault: hex 往返与非法 hex" {
    const a = std.testing.allocator;
    const hex = try keyToHexAlloc(a, test_key);
    defer a.free(hex);
    try std.testing.expectEqual(@as(usize, 64), hex.len);
    const back = try keyFromHex(hex);
    try std.testing.expectEqualSlices(u8, &test_key, &back);
    // 带空白也接受（配置文件里常见换行）
    const with_nl = try keyFromHex("000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f\r\n");
    try std.testing.expectEqualSlices(u8, &test_key, &with_nl);
    try std.testing.expectError(error.InvalidKeyHex, keyFromHex("zz"));
    try std.testing.expectError(error.InvalidKeyHex, keyFromHex("0011"));
}
