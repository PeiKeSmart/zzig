//! HCS30x（Microchip KeeLoq 遥控）**载荷层**：明文 `fix`、32 位跳码 `hop` 与
//! 序列号 / 按键 / 计数器的拆分合并。
//!
//! ## 已核实的语义（对照 Flipper Zero `lib/subghz/protocols/keeloq_common.c` 与其 keeloq 解码器）
//!
//! - 空中明文 `fix`（32 位）= `按键(4 位) << 28 | 序列号低 28 位`；
//! - 跳码 `hop`（32 位）= `encrypt32( 按键(4)<<28 | (序列号低 10 位)<<16 | 计数器(16), 设备密钥 )`；
//! - 接收端解密后：`按键 = plain >> 28`、`判别位 = (plain >> 16) & 0x3FF`、`计数器 = plain & 0xFFFF`；
//!   HCS200 只有 8 位判别位（`& 0xFF`），HCS300/301 是 10 位（判别位为 0 也算匹配）。
//!
//! ## 明确**不包含**的部分（不猜）
//!
//! RF 层：23 位前导、10 位同步头、PWM（te / 2te）或 Manchester 编码，以及 66 位数据段
//! （hop + serial + function + VLOW + RPT）的**位序** —— 这些随遥控器型号与接收芯片/波形而异，
//! 必须按实测确定；本模块只保证「字段 = 位区间」这一层，位序确认后在其上叠加即可。
//!
//! ```zig
//! const hcs = @import("zzig").hcs30x;
//! // 发送端：从 fix + 计数器造一帧跳码
//! const frame = hcs.Frame{ .fix = .{ .button = 1, .serial = 0x2AB }, .hop = 0 };
//! const plain = hcs.HopPlain{ .button = frame.fix.button, .serial_low = @truncate(frame.fix.serial), .counter = 7 };
//! const hop = plain.encode(device_key);
//! // 接收端：解密 → 校验序列号判别位 → 计数器交给 rolling 防重放
//! const got = hcs.HopPlain.decode(hop, device_key);
//! if (hcs.serialMatches(frame.fix, got)) _ = verifier.verify(got.counter, now);
//! ```

const std = @import("std");
const keeloq = @import("keeloq.zig");

/// PWM 脉冲层（前置/同步/数据位的时序编码与解码）。
pub const pwm = @import("hcs30x_pwm.zig");

/// 序列号掩码（28 位）
pub const serial_mask: u32 = 0x0FFF_FFFF;
/// 10 位判别位掩码（HCS300/301）
pub const discriminator_mask: u32 = 0x3FF;
/// 8 位判别位掩码（HCS200 兼容）
pub const discriminator_mask8: u32 = 0xFF;
/// 计数器掩码
pub const counter_mask: u32 = 0xFFFF;

/// 空中明文部分：按键 + 28 位序列号。
pub const Fix = struct {
    /// 按键（4 位，0..15）
    button: u4,
    /// 序列号（只取低 28 位；高位会被忽略）
    serial: u32,

    pub fn fromBits(raw: u32) Fix {
        return .{ .button = @truncate(raw >> 28), .serial = raw & serial_mask };
    }

    pub fn bits(self: Fix) u32 {
        return (@as(u32, self.button) << 28) | (self.serial & serial_mask);
    }
};

/// 跳码的明文结构（`keeloq.decrypt32` 的结果）。
pub const HopPlain = struct {
    /// 按键（4 位）
    button: u4,
    /// 序列号判别位（10 位；HCS200 只用低 8 位）
    serial_low: u10,
    /// 滚动计数器（16 位，会环绕）
    counter: u16,

    /// 拼成 32 位跳码明文（未经加密）。
    pub fn plainBits(self: HopPlain) u32 {
        return (@as(u32, self.button) << 28) |
            (@as(u32, self.serial_low) << 16) |
            @as(u32, self.counter);
    }

    /// 加密成空中跳码。
    pub fn encode(self: HopPlain, key: u64) u32 {
        return keeloq.encrypt32(self.plainBits(), key);
    }

    /// 从空中跳码解密出各字段（**不含合法性判断**：调用方还要核对判别位与计数器）。
    pub fn decode(hop: u32, key: u64) HopPlain {
        const plain = keeloq.decrypt32(hop, key);
        return .{
            .button = @truncate(plain >> 28),
            .serial_low = @truncate((plain >> 16) & discriminator_mask),
            .counter = @truncate(plain & counter_mask),
        };
    }
};

/// 组合帧：明文部分（按键 + 序列号）与跳码。
pub const Frame = struct {
    fix: Fix,
    hop: u32,

    /// 64 位组合字 `fix << 32 | hop`（与 Flipper / 生态的解码口径一致）。
    pub fn word64(self: Frame) u64 {
        return (@as(u64, self.fix.bits()) << 32) | @as(u64, self.hop);
    }

    pub fn fromWord64(word: u64) Frame {
        return .{ .fix = Fix.fromBits(@truncate(word >> 32)), .hop = @truncate(word) };
    }
};

/// 判别位是否匹配：10 位（HCS300/301）或 8 位（HCS200 兼容）任一命中即可；
/// 判别位为 0 也视为匹配（与 Flipper 的 `check_decrypt` 同口径）。
pub fn serialMatches(fix: Fix, plain: HopPlain) bool {
    const low10: u32 = fix.serial & discriminator_mask;
    if (low10 == @as(u32, plain.serial_low)) return true;
    const low8: u32 = fix.serial & discriminator_mask8;
    const hop8: u32 = @as(u32, plain.serial_low) & discriminator_mask8;
    if (low8 == hop8) return true;
    return hop8 == 0;
}

const testing = std.testing;

test "hcs30x: Fix 位段拆分/合并（序列号截断到 28 位）" {
    const f = Fix.fromBits(0xF2AB_1234);
    try testing.expectEqual(@as(u4, 0xF), f.button);
    try testing.expectEqual(@as(u32, 0x02AB_1234), f.serial);
    try testing.expectEqual(@as(u32, 0xF2AB_1234), f.bits());

    // 高 4 位以上的序列号位被丢弃
    const g = Fix{ .button = 3, .serial = 0xFFFF_FFFF };
    try testing.expectEqual(@as(u32, 0x3FFF_FFFF), g.bits());
}

test "hcs30x: 跳码编解码（与 keeloq 串联）" {
    const key: u64 = 0x5CECA28E550F5971;
    const plain = HopPlain{ .button = 1, .serial_low = 0x2AB, .counter = 7 };

    const hop = plain.encode(key);
    const got = HopPlain.decode(hop, key);
    try testing.expectEqual(plain.button, got.button);
    try testing.expectEqual(plain.serial_low, got.serial_low);
    try testing.expectEqual(plain.counter, got.counter);

    // 明文位布局：按键 28..31、判别位 16..25、计数器 0..15
    try testing.expectEqual(@as(u32, 0x12AB_0007), plain.plainBits());
}

test "hcs30x: 序列号判别位匹配（10 位 / 8 位 / 0）" {
    const fix = Fix{ .button = 1, .serial = 0x0A0B_02AB };

    // 10 位判别位相符
    try testing.expect(serialMatches(fix, .{ .button = 1, .serial_low = 0x2AB, .counter = 0 }));
    // 只有低 8 位相符（HCS200 口径）
    try testing.expect(serialMatches(fix, .{ .button = 1, .serial_low = 0x0AB, .counter = 0 }));
    // 判别位为 0 也接受（Flipper 同口径）
    try testing.expect(serialMatches(fix, .{ .button = 1, .serial_low = 0, .counter = 0 }));
    // 不符
    try testing.expect(!serialMatches(fix, .{ .button = 1, .serial_low = 0x155, .counter = 0 }));
}

test "hcs30x: 64 位组合字往返" {
    const frame = Frame{ .fix = .{ .button = 2, .serial = 0x0B0C_0D0E }, .hop = 0xFC944CD9 };
    const word = frame.word64();
    const back = Frame.fromWord64(word);
    try testing.expectEqual(frame.fix.button, back.fix.button);
    try testing.expectEqual(frame.fix.serial, back.fix.serial);
    try testing.expectEqual(frame.hop, back.hop);
    // 与 Flipper 口径一致：fix 在高 32 位
    try testing.expectEqual(@as(u64, 0x2B0C0D0E_FC944CD9), word);
}

test "hcs30x: 完整接收流程（解密 → 判别位 → rolling 防重放）" {
    const rolling = @import("rolling_code.zig");
    const key: u64 = 0x5CECA28E550F5971;

    const fix = Fix{ .button = 1, .serial = 0x0A0B_02AB };
    var v = rolling.Verifier.init(.{});

    var counter: u16 = 100;
    var round: usize = 0;
    while (round < 3) : (round += 1) {
        const plain = HopPlain{
            .button = fix.button,
            .serial_low = @truncate(fix.serial),
            .counter = counter,
        };
        const hop = plain.encode(key);

        // 接收端
        const got = HopPlain.decode(hop, key);
        try testing.expectEqual(fix.button, got.button);
        try testing.expect(serialMatches(fix, got));
        try testing.expectEqual(rolling.Decision.accepted, v.verify(got.counter, 0));
        counter += 1;
    }

    // 重放最后一帧 → 判别位仍对，但计数器已被用过
    const replay_plain = HopPlain{ .button = fix.button, .serial_low = @truncate(fix.serial), .counter = counter - 1 };
    const got = HopPlain.decode(replay_plain.encode(key), key);
    try testing.expect(serialMatches(fix, got));
    try testing.expectEqual(rolling.Decision.replayed, v.verify(got.counter, 0));
}
