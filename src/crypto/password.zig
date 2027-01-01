//! 口令散列（对齐 C# `NewLife.Security.SaltPasswordProvider` / Rust `dhrust::sign::password`，**字节级互通**）。
//!
//! 存储格式：`$算法$盐$散列`，例：`$md5+sha1$abCD12./xyZ9012Q$FAXHeXyCpOSOPugOqcHia+ZVMOw=`
//!
//! | 算法 | 定义（对齐 C#） |
//! |---|---|
//! | `md5` | `MD5( MD5(密码).ToUpperHex + 盐 )` 十六进制大写 |
//! | `sha1` | `Base64(HMACSHA1(key=盐, msg=密码UTF8))` |
//! | `sha512` | `Base64(HMACSHA512(key=盐, msg=密码UTF8))` |
//! | `md5+sha1` | `Base64(HMACSHA1(key=盐, msg=MD5原始16字节))` |
//! | `md5+sha512` | `Base64(HMACSHA512(key=盐, msg=MD5原始16字节))` |
//!
//! **默认算法：`sha512`**（同 C# `SaltPasswordProvider` 缺省 / `dhrust::sign::password` 的 `DEFAULT_ALGORITHM`）；
//! 项目若统一用 `md5+sha1`（如 HLZX.EIP / Pek.SSO）由调用方显式传算法名。
//! 老值（明文 / 32 位 MD5 十六进制、`$sha512$…`）仍能验证，登录成功时由调用方写回升级值（`verifyAndUpgrade`）。
//!
//! 黄金向量（盐 `abCD12./xyZ9012Q` / 口令 `New#life`，与 C#/Rust 侧 `password-interop.ps1` 同源）见文件末尾单测。
//! 来源：Pek.SSO `src/password.zig`（2027-01-01 下沉到公共库，避免各项目再写一份）。

const std = @import("std");
const Md5 = std.crypto.hash.Md5;
const HmacSha1 = std.crypto.auth.hmac.HmacSha1;
const HmacSha512 = std.crypto.auth.hmac.sha2.HmacSha512;
const argon2 = std.crypto.pwhash.argon2;
const b64 = std.base64.standard;

pub const Algorithm = enum { md5, sha1, sha512, md5_sha1, md5_sha512 };

/// 强散列前缀（Argon2id，PHC 字符串）：`$argon2id$v=19$m=19456,t=2,p=1$<盐b64>$<散列b64>`。
/// 与 `$算法$盐$散列`（C#/Rust 互通的老格式）互不冲突：前缀不同、段数不同。
/// **新口令一律用它**（2027-01-01，安全加固）；老的 `md5+sha1` 等仍能验证，登录成功即升级（`verifyAndUpgradeStrong`）。
/// 长度：PHC 编码约 98 字节（列宽 128 装得下）。
pub const STRONG_PREFIX = "$argon2id$";
/// OWASP 推荐参数（Argon2id，t=2，m=19 MiB，p=1）。
pub const STRONG_PARAMS = argon2.Params.owasp_2id;
/// 强散列字符串缓冲上限（PHC 编码最长约 100 字节；留余量）。
pub const STRONG_MAX_LEN: usize = 128;

/// 默认算法（同 C# `SaltPasswordProvider` 缺省 / `dhrust::sign::password` 的 `DEFAULT_ALGORITHM`）。
pub const DEFAULT_ALGORITHM: Algorithm = .sha512;

/// 盐值字符集（与 C# `SaltPasswordProvider._cs` 逐字符一致，含末尾 `./`）。
pub const SALT_CHARSET: []const u8 = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789./";
/// 随机盐长度（C# 固定 16）。
pub const SALT_LENGTH: usize = 16;

pub fn nameOf(alg: Algorithm) []const u8 {
    return switch (alg) {
        .md5 => "md5",
        .sha1 => "sha1",
        .sha512 => "sha512",
        .md5_sha1 => "md5+sha1",
        .md5_sha512 => "md5+sha512",
    };
}

/// 按名字解析算法（大小写不敏感）；不认识返回 `null`。
pub fn parseAlgorithm(name: []const u8) ?Algorithm {
    const t = std.mem.trim(u8, name, " \t\r\n");
    if (std.ascii.eqlIgnoreCase(t, "md5")) return .md5;
    if (std.ascii.eqlIgnoreCase(t, "sha1")) return .sha1;
    if (std.ascii.eqlIgnoreCase(t, "sha512")) return .sha512;
    if (std.ascii.eqlIgnoreCase(t, "md5+sha1")) return .md5_sha1;
    if (std.ascii.eqlIgnoreCase(t, "md5+sha512")) return .md5_sha512;
    return null;
}

fn b64EncodeAlloc(allocator: std.mem.Allocator, src: []const u8) ![]u8 {
    const n = b64.Encoder.calcSize(src.len);
    const buf = try allocator.alloc(u8, n);
    _ = b64.Encoder.encode(buf, src);
    return buf;
}

/// 计算散列体（不含 `$算法$盐$` 前缀）。调用方负责 `allocator.free`。
pub fn computeBody(allocator: std.mem.Allocator, alg: Algorithm, password: []const u8, salt: []const u8) ![]u8 {
    switch (alg) {
        .md5 => {
            var m1: [16]u8 = undefined;
            Md5.hash(password, &m1, .{});
            const hex1 = std.fmt.bytesToHex(m1, .upper); // [32]u8
            const joined = try std.mem.concat(allocator, u8, &.{ &hex1, salt });
            defer allocator.free(joined);
            var m2: [16]u8 = undefined;
            Md5.hash(joined, &m2, .{});
            const hex2 = std.fmt.bytesToHex(m2, .upper);
            return try allocator.dupe(u8, &hex2);
        },
        .sha1 => {
            var d: [20]u8 = undefined;
            HmacSha1.create(&d, password, salt);
            return try b64EncodeAlloc(allocator, &d);
        },
        .sha512 => {
            var d: [64]u8 = undefined;
            HmacSha512.create(&d, password, salt);
            return try b64EncodeAlloc(allocator, &d);
        },
        .md5_sha1 => {
            var m: [16]u8 = undefined;
            Md5.hash(password, &m, .{});
            var d: [20]u8 = undefined;
            HmacSha1.create(&d, &m, salt);
            return try b64EncodeAlloc(allocator, &d);
        },
        .md5_sha512 => {
            var m: [16]u8 = undefined;
            Md5.hash(password, &m, .{});
            var d: [64]u8 = undefined;
            HmacSha512.create(&d, &m, salt);
            return try b64EncodeAlloc(allocator, &d);
        },
    }
}

/// 生成随机盐（16 位，字符集见 [`SALT_CHARSET`]）。
pub fn randomSalt(io: std.Io) [SALT_LENGTH]u8 {
    var out: [SALT_LENGTH]u8 = undefined;
    var src = std.Random.IoSource{ .io = io };
    const rnd = src.interface();
    for (&out) |*c| c.* = SALT_CHARSET[rnd.uintLessThan(usize, SALT_CHARSET.len)];
    return out;
}

/// 用指定盐生成 `$算法$盐$散列`（确定性）。
pub fn hashWithSalt(allocator: std.mem.Allocator, alg: Algorithm, password: []const u8, salt: []const u8) ![]u8 {
    const body = try computeBody(allocator, alg, password, salt);
    defer allocator.free(body);
    return try std.fmt.allocPrint(allocator, "${s}${s}${s}", .{ nameOf(alg), salt, body });
}

/// 生成新口令散列（随机 16 位盐）。
pub fn hash(allocator: std.mem.Allocator, io: std.Io, alg: Algorithm, password: []const u8) ![]u8 {
    const salt = randomSalt(io);
    return hashWithSalt(allocator, alg, password, &salt);
}

fn trimText(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r\n");
}

fn eqExact(a: []const u8, b: []const u8) bool {
    const x = trimText(a);
    const y = trimText(b);
    if (x.len != y.len) return false;
    // 定长比较（避免按字节提前返回）
    var diff: u8 = 0;
    for (x, y) |cx, cy| diff |= cx ^ cy;
    return diff == 0;
}

fn eqIgnoreCase(a: []const u8, b: []const u8) bool {
    const x = trimText(a);
    const y = trimText(b);
    if (x.len != y.len) return false;
    var diff: u8 = 0;
    for (x, y) |cx, cy| diff |= std.ascii.toLower(cx) ^ std.ascii.toLower(cy);
    return diff == 0;
}

fn looksLikeMd5Hex(s: []const u8) bool {
    if (s.len != 32) return false;
    for (s) |c| {
        if (!std.ascii.isHex(c)) return false;
    }
    return true;
}

fn hexDecode32(text: []const u8) ?[16]u8 {
    if (!looksLikeMd5Hex(text)) return null;
    var out: [16]u8 = undefined;
    var i: usize = 0;
    while (i < 16) : (i += 1) {
        const hi = std.fmt.charToDigit(text[i * 2], 16) catch return null;
        const lo = std.fmt.charToDigit(text[i * 2 + 1], 16) catch return null;
        out[i] = (hi << 4) | lo;
    }
    return out;
}

/// 校验口令（兼容旧式明文 / 32 位 MD5 十六进制，以及所有 `$算法$盐$散列` 变体）。
///
/// 不修改任何数据；需要「验证通过后升级旧格式」请用 [`verifyAndUpgrade`]。
pub fn verify(allocator: std.mem.Allocator, password: []const u8, stored_raw: []const u8) bool {
    const stored = trimText(stored_raw);
    if (stored.len == 0) return false;

    // 1) 旧式：不含 `$`（明文或 MD5 十六进制，大小写不敏感）
    if (std.mem.indexOfScalar(u8, stored, '$') == null) {
        if (eqIgnoreCase(stored, password)) return true;
        var m: [16]u8 = undefined;
        Md5.hash(password, &m, .{});
        const hex = std.fmt.bytesToHex(m, .lower);
        return eqIgnoreCase(stored, &hex);
    }

    // 2) `$算法$盐$散列`（必须正好 4 段，首段为空）
    var it = std.mem.splitScalar(u8, stored, '$');
    const p0 = it.next() orelse return false;
    if (p0.len != 0) return false;
    const alg_name = it.next() orelse return false;
    const salt = it.next() orelse return false;
    const want = it.next() orelse return false;
    if (it.next() != null) return false;

    const alg = parseAlgorithm(alg_name) orelse return false;

    // 标准分支
    const body = computeBody(allocator, alg, password, salt) catch return false;
    defer allocator.free(body);
    if (eqExact(want, body)) return true;

    // 3) 兼容分支（对齐 Rust `PasswordProvider::verify`）
    switch (alg) {
        .md5 => {
            // 前端算好的 MD5：`(password + salt).MD5()` 大写（大小写不敏感比较）
            const joined = std.mem.concat(allocator, u8, &.{ password, salt }) catch return false;
            defer allocator.free(joined);
            var m: [16]u8 = undefined;
            Md5.hash(joined, &m, .{});
            const hex = std.fmt.bytesToHex(m, .upper);
            if (eqIgnoreCase(want, &hex)) return true;

            if (looksLikeMd5Hex(password)) {
                var up: [32]u8 = undefined;
                for (password, 0..) |c, i| up[i] = std.ascii.toUpper(c);
                const joined2 = std.mem.concat(allocator, u8, &.{ &up, salt }) catch return false;
                defer allocator.free(joined2);
                var m2: [16]u8 = undefined;
                Md5.hash(joined2, &m2, .{});
                const hex2 = std.fmt.bytesToHex(m2, .upper);
                if (eqIgnoreCase(want, &hex2)) return true;
            }
            return false;
        },
        // 兼容：password 直接 HMAC（旧版算法从 sha512 换成 md5+sha512 的历史值）
        // 以及 password 是 32 位十六进制（前端 MD5）→ 先还原字节再 HMAC
        .md5_sha1, .md5_sha512 => {
            const is_sha1 = alg == .md5_sha1;
            var d1: [64]u8 = undefined;
            if (is_sha1) {
                var t: [20]u8 = undefined;
                HmacSha1.create(&t, password, salt);
                @memcpy(d1[0..20], &t);
            } else {
                HmacSha512.create(&d1, password, salt);
            }
            const enc1 = b64EncodeAlloc(allocator, if (is_sha1) d1[0..20] else d1[0..64]) catch return false;
            defer allocator.free(enc1);
            if (eqExact(want, enc1)) return true;

            if (hexDecode32(password)) |raw| {
                var d2: [64]u8 = undefined;
                if (is_sha1) {
                    var t: [20]u8 = undefined;
                    HmacSha1.create(&t, &raw, salt);
                    @memcpy(d2[0..20], &t);
                } else {
                    HmacSha512.create(&d2, &raw, salt);
                }
                const enc2 = b64EncodeAlloc(allocator, if (is_sha1) d2[0..20] else d2[0..64]) catch return false;
                defer allocator.free(enc2);
                if (eqExact(want, enc2)) return true;
            }
            return false;
        },
        else => return false,
    }
}

/// 解析散列里的算法名（旧式/异常返回 `null`）。
pub fn algorithmOf(stored_raw: []const u8) ?[]const u8 {
    const stored = trimText(stored_raw);
    var it = std.mem.splitScalar(u8, stored, '$');
    const p0 = it.next() orelse return null;
    if (p0.len != 0) return null;
    return it.next();
}

/// 该散列是否建议升级为 `alg`（旧式、结构异常、或算法与目标不同）。
/// ★ 已是强散列（Argon2id）的**绝不回退**到老算法（避免调用方用 `md5+sha1` 目标把它降级）。
pub fn needsUpgrade(stored_raw: []const u8, alg: Algorithm) bool {
    const stored = trimText(stored_raw);
    if (stored.len == 0) return true;
    if (isStrongHash(stored)) return false;
    const got = algorithmOf(stored) orelse return true;
    return !std.ascii.eqlIgnoreCase(got, nameOf(alg));
}

// ———————————————— 强散列（Argon2id，安全加固） ————————————————

/// 是不是强散列（Argon2id PHC 字符串）。
pub fn isStrongHash(stored_raw: []const u8) bool {
    return std.mem.startsWith(u8, trimText(stored_raw), STRONG_PREFIX);
}

/// 生成 Argon2id 强散列（调用方负责 `free`）。**所有新口令都用它**。
pub fn hashStrong(allocator: std.mem.Allocator, io: std.Io, password: []const u8) ![]u8 {
    var buf: [STRONG_MAX_LEN]u8 = undefined;
    const s = try argon2.strHash(password, .{
        .allocator = allocator,
        .params = STRONG_PARAMS,
        .mode = .argon2id,
    }, &buf, io);
    return allocator.dupe(u8, s);
}

/// 校验口令（强散列 + 老格式都支持）。`io` 只有 argon2id 分支会用到。
pub fn verifyWithIo(allocator: std.mem.Allocator, io: std.Io, password: []const u8, stored_raw: []const u8) bool {
    const stored = trimText(stored_raw);
    if (stored.len == 0) return false;
    if (isStrongHash(stored)) {
        argon2.strVerify(stored, password, .{ .allocator = allocator }, io) catch return false;
        return true;
    }
    return verify(allocator, password, stored);
}

/// 校验 + 需要时升级到 Argon2id（登录成功后把 `upgraded` 写回库；非强散列回 `null` 表示已是强散列）。
pub fn verifyAndUpgradeStrong(allocator: std.mem.Allocator, io: std.Io, password: []const u8, stored_raw: []const u8) !VerifyResult {
    if (!verifyWithIo(allocator, io, password, stored_raw)) return .{ .ok = false };
    if (!isStrongHash(stored_raw)) return .{ .ok = true, .upgraded = try hashStrong(allocator, io, password) };
    return .{ .ok = true };
}

pub const VerifyResult = struct {
    ok: bool,
    /// 通过且需要升级时给出新散列（调用方负责写库并 `free`）。
    upgraded: ?[]u8 = null,
};

/// 校验 + 按需给出新散列（对齐 C# `LoginCore` 的「验证通过即顺手升级」）。
pub fn verifyAndUpgrade(
    allocator: std.mem.Allocator,
    io: std.Io,
    alg: Algorithm,
    password: []const u8,
    stored: []const u8,
) !VerifyResult {
    if (!verify(allocator, password, stored)) return .{ .ok = false };
    if (needsUpgrade(stored, alg)) {
        return .{ .ok = true, .upgraded = try hash(allocator, io, alg, password) };
    }
    return .{ .ok = true };
}

// ———————————————— 测试 ————————————————

const testing = std.testing;

const GOLDEN_PASS = "New#life";
const GOLDEN_SALT = "abCD12./xyZ9012Q";

test "golden: md5" {
    const body = try computeBody(testing.allocator, .md5, GOLDEN_PASS, GOLDEN_SALT);
    defer testing.allocator.free(body);
    try testing.expectEqualStrings("F66328434CFAEF3EC9B394358D6D9C36", body);
}

test "golden: sha1" {
    const body = try computeBody(testing.allocator, .sha1, GOLDEN_PASS, GOLDEN_SALT);
    defer testing.allocator.free(body);
    try testing.expectEqualStrings("fNkn6u3ykPZM4OPL/y6r6Jof2mY=", body);
}

test "golden: sha512" {
    const body = try computeBody(testing.allocator, .sha512, GOLDEN_PASS, GOLDEN_SALT);
    defer testing.allocator.free(body);
    try testing.expectEqualStrings(
        "ctlLR2xz3b1a9ARbpCkOZEFLvc6A2pLG/BMTVq99TR1pr9JIMs70qKj/OMjohcBvU0+XAyRh6CsExEMfvybOKg==",
        body,
    );
}

test "golden: md5+sha1 (default)" {
    const body = try computeBody(testing.allocator, .md5_sha1, GOLDEN_PASS, GOLDEN_SALT);
    defer testing.allocator.free(body);
    try testing.expectEqualStrings("FAXHeXyCpOSOPugOqcHia+ZVMOw=", body);
}

test "strong: Argon2id 生成/校验，且不被 legacy 目标降级" {
    const a = testing.allocator;
    const io = testing.io;
    const h = try hashStrong(a, io, GOLDEN_PASS);
    defer a.free(h);
    try testing.expect(isStrongHash(h));
    try testing.expect(std.mem.startsWith(u8, h, STRONG_PREFIX));
    try testing.expect(h.len <= STRONG_MAX_LEN);
    try testing.expect(verifyWithIo(a, io, GOLDEN_PASS, h));
    try testing.expect(!verifyWithIo(a, io, "wrong-password", h));
    // 已是强散列 → 任何 legacy 目标都不应再「升级」（否则会把 argon2id 降级回 md5+sha1）
    try testing.expect(!needsUpgrade(h, .md5_sha1));
    try testing.expect(!needsUpgrade(h, .sha512));
    // verifyAndUpgradeStrong：强散列不再给新值；老散列给新值且新值能验通过
    const vr1 = try verifyAndUpgradeStrong(a, io, GOLDEN_PASS, h);
    try testing.expect(vr1.ok and vr1.upgraded == null);
    const legacy = try hashWithSalt(a, .md5_sha1, GOLDEN_PASS, GOLDEN_SALT);
    defer a.free(legacy);
    const vr2 = try verifyAndUpgradeStrong(a, io, GOLDEN_PASS, legacy);
    try testing.expect(vr2.ok);
    try testing.expect(vr2.upgraded != null);
    if (vr2.upgraded) |nh| {
        defer a.free(nh);
        try testing.expect(isStrongHash(nh));
        try testing.expect(verifyWithIo(a, io, GOLDEN_PASS, nh));
    }
    // 老格式仍能验（兼容）
    try testing.expect(verify(a, GOLDEN_PASS, legacy));
}

test "golden: md5+sha512" {
    const body = try computeBody(testing.allocator, .md5_sha512, GOLDEN_PASS, GOLDEN_SALT);
    defer testing.allocator.free(body);
    try testing.expectEqualStrings(
        "pO5mQ5rFhoYeCn+a6s1GhcvwqSgzbgWOuK3fC2VSaNQ1SGk5TSErph0jK5ThlAfkAbzdr9UM6Pe/xQ17Zk24Kw==",
        body,
    );
}

test "hashWithSalt format and verify round trip for every algorithm" {
    const algs = [_]Algorithm{ .md5, .sha1, .sha512, .md5_sha1, .md5_sha512 };
    for (algs) |alg| {
        const stored = try hashWithSalt(testing.allocator, alg, GOLDEN_PASS, GOLDEN_SALT);
        defer testing.allocator.free(stored);
        const expect = try std.fmt.allocPrint(testing.allocator, "${s}${s}$", .{ nameOf(alg), GOLDEN_SALT });
        defer testing.allocator.free(expect);
        try testing.expect(std.mem.startsWith(u8, stored, expect));
        try testing.expect(verify(testing.allocator, GOLDEN_PASS, stored));
        try testing.expect(!verify(testing.allocator, "wrong-pass", stored));
        try testing.expect(!needsUpgrade(stored, alg));
    }
}

test "verify golden md5+sha1 stored value" {
    const stored = "$md5+sha1$abCD12./xyZ9012Q$FAXHeXyCpOSOPugOqcHia+ZVMOw=";
    try testing.expect(verify(testing.allocator, "New#life", stored));
    try testing.expect(!verify(testing.allocator, "new#life", stored));
    try testing.expectEqualStrings("md5+sha1", algorithmOf(stored).?);
    try testing.expect(!needsUpgrade(stored, .md5_sha1));
    try testing.expect(needsUpgrade(stored, .sha512));
}

test "verify legacy: plaintext and md5 hex (case-insensitive)" {
    try testing.expect(verify(testing.allocator, "pass123", "pass123"));
    try testing.expect(!verify(testing.allocator, "pass123", "pass124"));
    // MD5("pass123") = 32250170a0dca92d53ec9624f336ca24
    try testing.expect(verify(testing.allocator, "pass123", "32250170a0dca92d53ec9624f336ca24"));
    try testing.expect(verify(testing.allocator, "pass123", "32250170A0DCA92D53EC9624F336CA24"));
    try testing.expect(needsUpgrade("32250170a0dca92d53ec9624f336ca24", .md5_sha1));
}

test "verify rejects malformed stored values" {
    try testing.expect(!verify(testing.allocator, "x", ""));
    try testing.expect(!verify(testing.allocator, "x", "$md5+sha1$salt"));
    try testing.expect(!verify(testing.allocator, "x", "md5+sha1$salt$body"));
    try testing.expect(!verify(testing.allocator, "x", "$bcrypt$salt$body"));
    try testing.expect(!verify(testing.allocator, "x", "$md5+sha1$salt$body$extra"));
}

test "randomSalt is 16 chars from charset and differs" {
    var threaded = std.Io.Threaded.init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const a = randomSalt(io);
    const b = randomSalt(io);
    for (a) |c| try testing.expect(std.mem.indexOfScalar(u8, SALT_CHARSET, c) != null);
    try testing.expect(!std.mem.eql(u8, &a, &b));

    const stored = try hash(testing.allocator, io, DEFAULT_ALGORITHM, "s3cret");
    defer testing.allocator.free(stored);
    try testing.expect(verify(testing.allocator, "s3cret", stored));
}

test "verifyAndUpgrade upgrades legacy and keeps current" {
    var threaded = std.Io.Threaded.init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    // 旧式 MD5 → 通过并给出升级值（按目标算法 md5+sha1，对齐 HLZX.EIP / Pek.SSO 的口径）
    const r1 = try verifyAndUpgrade(testing.allocator, io, .md5_sha1, "pass123", "32250170a0dca92d53ec9624f336ca24");
    try testing.expect(r1.ok);
    try testing.expect(r1.upgraded != null);
    const up = r1.upgraded.?;
    defer testing.allocator.free(up);
    try testing.expect(std.mem.startsWith(u8, up, "$md5+sha1$"));
    try testing.expect(verify(testing.allocator, "pass123", up));

    // 已是当前算法 → 不升级
    const r2 = try verifyAndUpgrade(testing.allocator, io, .md5_sha1, "New#life", "$md5+sha1$abCD12./xyZ9012Q$FAXHeXyCpOSOPugOqcHia+ZVMOw=");
    try testing.expect(r2.ok);
    try testing.expect(r2.upgraded == null);

    // 错误口令 → 不通过
    const r3 = try verifyAndUpgrade(testing.allocator, io, .md5_sha1, "bad", "32250170a0dca92d53ec9624f336ca24");
    try testing.expect(!r3.ok);
    try testing.expect(r3.upgraded == null);
}
