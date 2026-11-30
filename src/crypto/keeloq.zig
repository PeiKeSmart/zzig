//! KeeLoq 分组密码（Microchip HCS30x 跳码遥控 / RKE 场景）。
//!
//! 结构：64 位密钥 + 528 轮非线性反馈移位寄存器。每轮取 5 个状态位组成查表索引，
//! 查 32 位真值表常量 `0x3A5C742E`（`NLF_TABLE`）；轮密钥按 `key[r % 64]` 循环取用。
//!
//! 提供两种字长（同一算法的两种落地口径）：
//! - `encrypt64` / `decrypt64`：标准 64 位分组（学术口径，状态寄存器 64 位）；
//! - `encrypt32` / `decrypt32`：HCS30x 实际报文中的 32 位跳码（hop code），
//!   与 Flipper Zero `lib/subghz/protocols/keeloq_common.c` 的
//!   `subghz_protocol_keeloq_common_encrypt/decrypt` 逐位一致。
//!
//! 配对（learning）辅助：`normalLearning` / `secureLearning`（厂商密钥 → 该遥控器的密钥）。
//!
//! 纯函数、零分配；528 轮为纯位运算，适合嵌入式与高频调用。

const std = @import("std");

/// KeeLoq 固定轮数。
pub const ROUNDS: u32 = 528;
/// 非线性函数 NLF 的 32 位真值表（索引 = 5 个状态位依次组成的 0..31）。
pub const NLF_TABLE: u32 = 0x3A5C742E;

/// 加密方向的 NLF 取值：状态位 1/9/20/26/31 依次作索引 bit0..bit4。
inline fn nlfEnc(comptime T: type, x: T) T {
    const b0: u5 = @intCast((x >> 1) & 1);
    const b1: u5 = @intCast((x >> 9) & 1);
    const b2: u5 = @intCast((x >> 20) & 1);
    const b3: u5 = @intCast((x >> 26) & 1);
    const b4: u5 = @intCast((x >> 31) & 1);
    const idx: u5 = b0 | (b1 << 1) | (b2 << 2) | (b3 << 3) | (b4 << 4);
    return @intCast((NLF_TABLE >> idx) & 1);
}

/// 解密方向的 NLF 取值：右移 1 位后的位 0/8/19/25/30（对应锁存前的 1/9/20/26/31）。
inline fn nlfDec(comptime T: type, x: T) T {
    const b0: u5 = @intCast(x & 1);
    const b1: u5 = @intCast((x >> 8) & 1);
    const b2: u5 = @intCast((x >> 19) & 1);
    const b3: u5 = @intCast((x >> 25) & 1);
    const b4: u5 = @intCast((x >> 30) & 1);
    const idx: u5 = b0 | (b1 << 1) | (b2 << 2) | (b3 << 3) | (b4 << 4);
    return @intCast((NLF_TABLE >> idx) & 1);
}

fn encryptWord(comptime T: type, block: T, key: u64) T {
    const msb: std.math.Log2Int(T) = @bitSizeOf(T) - 1;
    var x: T = block;
    var round: u32 = 0;
    while (round < ROUNDS) : (round += 1) {
        const key_bit: T = @intCast((key >> @as(u6, @intCast(round & 63))) & 1);
        // 回馈位 = 状态 bit0 ⊕ bit16 ⊕ 轮密钥位 ⊕ NLF
        const feedback: T = (x & 1) ^ ((x >> 16) & 1) ^ key_bit ^ nlfEnc(T, x);
        x = (x >> 1) | (feedback << msb);
    }
    return x;
}

fn decryptWord(comptime T: type, block: T, key: u64) T {
    const msb: std.math.Log2Int(T) = @bitSizeOf(T) - 1;
    // 右移 1 位后，加密轮里的 bit16 必然落在 bit15（与字长无关）；回馈位本身在 MSB。
    const b16: std.math.Log2Int(T) = 15;
    var x: T = block;
    var round: u32 = 0;
    while (round < ROUNDS) : (round += 1) {
        const key_bit: T = @intCast((key >> @as(u6, @intCast((15 -% round) & 63))) & 1);
        const feedback: T = ((x >> msb) ^ (x >> b16) ^ key_bit ^ nlfDec(T, x)) & 1;
        x = (x << 1) | feedback;
    }
    return x;
}

/// 加密 64 位分组（标准 KeeLoq 分组密码口径）。
pub fn encrypt64(block: u64, key: u64) u64 {
    return encryptWord(u64, block, key);
}

/// 解密 64 位分组。
pub fn decrypt64(block: u64, key: u64) u64 {
    return decryptWord(u64, block, key);
}

/// 加密 32 位跳码（HCS30x 报文；`hop` 通常是 `按键<<28 | 序列号低 10 位<<16 | 计数器`）。
pub fn encrypt32(hop: u32, key: u64) u32 {
    return encryptWord(u32, hop, key);
}

/// 解密 32 位跳码。
pub fn decrypt32(hop: u32, key: u64) u32 {
    return decryptWord(u32, hop, key);
}

/// 普通学习（Normal Learning）：由序列号与厂商密钥推出该遥控器的密钥。
///
/// 取序列号低 28 位，分别拼接 `0x2……`、`0x6……` 两个前缀解密，高/低 32 位合成 64 位密钥。
pub fn normalLearning(serial: u32, key: u64) u64 {
    const s = serial & 0x0FFF_FFFF;
    const k1 = decryptWord(u32, s | 0x2000_0000, key);
    const k2 = decryptWord(u32, s | 0x6000_0000, key);
    return (@as(u64, k2) << 32) | @as(u64, k1);
}

/// 安全学习（Secure Learning）：序列号与随机种子分别解密，各取一半合成密钥。
pub fn secureLearning(serial: u32, seed: u32, key: u64) u64 {
    const k1 = decryptWord(u32, serial & 0x0FFF_FFFF, key);
    const k2 = decryptWord(u32, seed, key);
    return (@as(u64, k1) << 32) | @as(u64, k2);
}

const testing = std.testing;

test "keeloq: 64 位分组加解密互逆" {
    const key: u64 = 0x5CECA28E550F5971;
    const blocks = [_]u64{
        0x0000000000000000,
        0x0123456789ABCDEF,
        0xFFFFFFFFFFFFFFFF,
        0xF741E2DB00000000,
        0xDEADBEEFCAFEBABE,
    };
    for (blocks) |b| {
        try testing.expectEqual(b, decrypt64(encrypt64(b, key), key));
    }
    // 全 0 密钥下同样互逆
    for (blocks) |b| {
        try testing.expectEqual(b, decrypt64(encrypt64(b, 0), 0));
    }
}

test "keeloq: 32 位跳码加解密互逆" {
    const key: u64 = 0x5CECA28E550F5971;
    const hops = [_]u32{ 0x00000000, 0x12345678, 0xFFFFFFFF, 0x0B0A1234, 0x8FFF0001 };
    for (hops) |h| {
        try testing.expectEqual(h, decrypt32(encrypt32(h, key), key));
    }
}

test "keeloq: 与参考实现一致的基准向量" {
    // 期望值来自独立 Python 实现（同一份 Flipper Zero 参考代码转写），三端对拍用；
    // 同时校验两个不动点：全 0 与全 1 在对应密钥下保持不变。
    const key: u64 = 0x5CECA28E550F5971;

    try testing.expectEqual(@as(u64, 0x0000000000000000), encrypt64(0x0000000000000000, 0));
    try testing.expectEqual(@as(u64, 0x1FB035038319F3A7), encrypt64(0x0123456789ABCDEF, 0));
    try testing.expectEqual(@as(u64, 0xAEDA2FB1D787561A), encrypt64(0xFFFFFFFFFFFFFFFF, 0));
    try testing.expectEqual(@as(u64, 0xFFFFFFFFFFFFFFFF), encrypt64(0xFFFFFFFFFFFFFFFF, 0xFFFFFFFFFFFFFFFF));
    try testing.expectEqual(@as(u64, 0xF76F9B821CB7371A), encrypt64(0x0000000000000000, key));
    try testing.expectEqual(@as(u64, 0xFBC320B6B40169C4), encrypt64(0x0123456789ABCDEF, key));
    try testing.expectEqual(@as(u64, 0x3A31E9FBC550B0EA), encrypt64(0xF741E2DB00000000, key));

    try testing.expectEqual(@as(u32, 0x00000000), encrypt32(0x00000000, 0));
    try testing.expectEqual(@as(u32, 0x4F84E711), encrypt32(0x12345678, 0));
    try testing.expectEqual(@as(u32, 0xFFFFFFFF), encrypt32(0xFFFFFFFF, 0xFFFFFFFFFFFFFFFF));
    try testing.expectEqual(@as(u32, 0xFC944CD9), encrypt32(0x00000000, key));
    try testing.expectEqual(@as(u32, 0x289CF474), encrypt32(0x12345678, key));
    try testing.expectEqual(@as(u32, 0xD02CB3C6), encrypt32(0x0B0A1234, key));
}

test "keeloq: NLF 真值表位序" {
    // 索引 0 → 0；仅 bit1 置位 → 索引 1 → 1；bit1+bit9 → 索引 3 → 1（0x3A5C742E 的 bit3）
    try testing.expectEqual(@as(u32, 0), nlfEnc(u32, 0));
    try testing.expectEqual(@as(u32, 1), nlfEnc(u32, 1 << 1));
    try testing.expectEqual(@as(u32, 1), nlfEnc(u32, (1 << 1) | (1 << 9)));
    try testing.expectEqual(@as(u32, 0), nlfEnc(u32, 1 << 31)); // 索引 16 → bit16 = 0
}

test "keeloq: 学习（normal / secure）基准向量" {
    const key: u64 = 0x5CECA28E550F5971;
    try testing.expectEqual(@as(u64, 0xB1C39B834B7AD419), normalLearning(0x0A0B0C0D, key));
    try testing.expectEqual(@as(u64, 0x1079078F07149FB9), secureLearning(0x0A0B0C0D, 0x11223344, key));
    // 序列号超出 28 位的高位必须被忽略
    try testing.expectEqual(normalLearning(0x0A0B0C0D, key), normalLearning(0xFA0B0C0D, key));
}
