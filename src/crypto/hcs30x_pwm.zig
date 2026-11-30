//! HCS30x 的 **PWM 脉冲层**（编码/解码），配合 `hcs30x` 的载荷层使用。
//!
//! 规则取自 Flipper Zero 的 KeeLoq 收/发实现（`keeloq.c` + `blocks/decoder.c`）：
//!
//! - **前导**：至少 3 组 `(短高, 短低)`（参考实现发 11 组）；
//! - **同步**：`短高` + `10 × 短低`；
//! - **数据位**：`1` → `短高 + 长低`；`0` → `长高 + 短低`；
//! - **位序**：64 位组合字 `fix << 32 | hop` 的 **bit0 先发**（LSB first）；
//! - 默认时基 `短 = 400 µs`、`长 = 800 µs`、容差 `±140 µs`（不同遥控器可能不同，用 `Timings` 调）。
//!
//! 只做**脉冲序列 ⇄ 64 位字**，不做射频解调/AGC；Manchest​er 变体未实现。
//!
//! ```zig
//! const pwm = @import("zzig").hcs30x.pwm;
//! const frame = ...; // hcs30x.Frame
//! const enc = pwm.encode(frame.word64(), .{});
//! // 把 enc.pulses[0..enc.len] 按顺序发射 / 送去调制
//! const got = pwm.decode(enc.pulses[0..enc.len], .{}).?;
//! std.debug.assert(got.word == frame.word64());
//! ```

const std = @import("std");

/// 时基与容差（微秒）。
pub const Timings = struct {
    short_us: u32 = 400,
    long_us: u32 = 800,
    delta_us: u32 = 140,
};

/// 一个电平段：`high` 为真表示高电平。
pub const Pulse = struct {
    high: bool,
    duration_us: u32,
};

/// 一帧最大脉冲数：前导 11×2 + 同步 2 + 数据 64×2。
pub const max_pulses: usize = 11 * 2 + 2 + 64 * 2;

/// 编码结果（定长缓冲 + 实际长度）。
pub const Encoded = struct {
    pulses: [max_pulses]Pulse = undefined,
    len: usize = 0,
};

/// 解码结果：64 位组合字（`fix << 32 | hop`）与有效位数（恒为 64）。
pub const Decoded = struct {
    word: u64,
    bits: u8,
};

inline fn near(a: u32, b: u32, delta: u32) bool {
    const d = if (a > b) a - b else b - a;
    return d <= delta;
}

/// 把 64 位组合字编码成 PWM 脉冲序列（写入调用方缓冲；长度不足返回 `null`）。
pub fn encodeInto(word: u64, t: Timings, out: []Pulse) ?usize {
    if (out.len < max_pulses) return null;
    var n: usize = 0;

    // 前导：11 组 (短高, 短低)
    var k: usize = 0;
    while (k < 11) : (k += 1) {
        out[n] = .{ .high = true, .duration_us = t.short_us };
        n += 1;
        out[n] = .{ .high = false, .duration_us = t.short_us };
        n += 1;
    }

    // 同步：短高 + 10×短低
    out[n] = .{ .high = true, .duration_us = t.short_us };
    n += 1;
    out[n] = .{ .high = false, .duration_us = t.short_us * 10 };
    n += 1;

    // 数据：bit0 先发
    var i: u32 = 0;
    while (i < 64) : (i += 1) {
        const one = (word >> @intCast(i)) & 1 == 1;
        if (one) {
            out[n] = .{ .high = true, .duration_us = t.short_us };
            n += 1;
            out[n] = .{ .high = false, .duration_us = t.long_us };
            n += 1;
        } else {
            out[n] = .{ .high = true, .duration_us = t.long_us };
            n += 1;
            out[n] = .{ .high = false, .duration_us = t.short_us };
            n += 1;
        }
    }
    return n;
}

/// 便捷版：返回定长编码结果。
pub fn encode(word: u64, t: Timings) Encoded {
    var out: Encoded = .{};
    out.len = encodeInto(word, t, &out.pulses) orelse 0;
    return out;
}

/// 从脉冲序列解码出一帧（找不到前导/同步、或数据不足 64 位都返回 `null`）。
pub fn decode(pulses: []const Pulse, t: Timings) ?Decoded {
    // 1) 找前导 + 同步头
    var i: usize = 0;
    var pre: u32 = 0;
    var found = false;
    while (i + 1 < pulses.len) {
        const a = pulses[i];
        const b = pulses[i + 1];
        if (!a.high or !near(a.duration_us, t.short_us, t.delta_us)) {
            i += 1;
            pre = 0;
            continue;
        }
        if (!b.high and near(b.duration_us, t.short_us, t.delta_us)) {
            pre += 1;
            i += 2;
            continue;
        }
        if (!b.high and near(b.duration_us, t.short_us * 10, t.delta_us * 10)) {
            if (pre >= 3) {
                found = true;
                i += 2;
                break;
            }
        }
        i += 1;
        pre = 0;
    }
    if (!found) return null;

    // 2) 读 64 位：先收到的进高位（与 Flipper `add_bit` 同口径）
    var raw: u64 = 0;
    var n: u8 = 0;
    while (n < 64) : (n += 1) {
        if (i + 1 >= pulses.len) return null;
        const hi = pulses[i];
        const lo = pulses[i + 1];
        if (!hi.high or lo.high) return null;
        const one = near(hi.duration_us, t.short_us, t.delta_us) and
            near(lo.duration_us, t.long_us, t.delta_us);
        const zero = near(hi.duration_us, t.long_us, t.delta_us) and
            near(lo.duration_us, t.short_us, t.delta_us);
        if (!one and !zero) return null;
        raw = (raw << 1) | @as(u64, @intFromBool(one));
        i += 2;
    }

    // 3) 收到的位序与「LSB 先发」相反，按参考实现同样反转回来
    return .{ .word = @bitReverse(raw), .bits = 64 };
}

const testing = std.testing;

test "hcs30x.pwm: 编解码往返" {
    const word: u64 = 0x2B0C_0D0E_FC94_4CD9;
    const enc = encode(word, .{});
    try testing.expectEqual(max_pulses, enc.len);

    const got = decode(enc.pulses[0..enc.len], .{}).?;
    try testing.expectEqual(word, got.word);
    try testing.expectEqual(@as(u8, 64), got.bits);
}

test "hcs30x.pwm: 前导/同步/首位的脉冲结构" {
    // word 的 bit0 = 1（0x…D9 的最低位为 1）
    const enc = encode(0x2B0C_0D0E_FC94_4CD9, .{});
    try testing.expect(enc.pulses[0].high);
    try testing.expectEqual(@as(u32, 400), enc.pulses[0].duration_us);
    try testing.expect(!enc.pulses[1].high);
    try testing.expectEqual(@as(u32, 400), enc.pulses[1].duration_us);
    // 同步：第 23 个是高，第 24 个是 4000 的低
    try testing.expect(enc.pulses[22].high);
    try testing.expectEqual(@as(u32, 400), enc.pulses[22].duration_us);
    try testing.expect(!enc.pulses[23].high);
    try testing.expectEqual(@as(u32, 4000), enc.pulses[23].duration_us);
    // 首位 = 1 → 短高 + 长低
    try testing.expect(enc.pulses[24].high);
    try testing.expectEqual(@as(u32, 400), enc.pulses[24].duration_us);
    try testing.expect(!enc.pulses[25].high);
    try testing.expectEqual(@as(u32, 800), enc.pulses[25].duration_us);
}

test "hcs30x.pwm: 容差内抖动可解，超容差拒绝" {
    const word: u64 = 0x0123_4567_89AB_CDEF;
    var enc = encode(word, .{});
    var jittered: [max_pulses]Pulse = undefined;
    for (enc.pulses[0..enc.len], 0..) |p, idx| {
        // ±100 µs 抖动（容差 140）
        const bump: i32 = if (idx % 2 == 0) 100 else -100;
        jittered[idx] = .{ .high = p.high, .duration_us = @intCast(@as(i32, @intCast(p.duration_us)) + bump) };
    }
    try testing.expectEqual(word, decode(jittered[0..enc.len], .{}).?.word);

    // 抖动 200 µs > 容差 → 解不出
    for (enc.pulses[0..enc.len], 0..) |p, idx| {
        const bump: i32 = if (idx % 2 == 0) 200 else -200;
        jittered[idx] = .{ .high = p.high, .duration_us = @intCast(@as(i32, @intCast(p.duration_us)) + bump) };
    }
    try testing.expect(decode(jittered[0..enc.len], .{}) == null);
}

test "hcs30x.pwm: 截断 / 无同步 / 空输入都返回 null" {
    const enc = encode(0x2B0C_0D0E_FC94_4CD9, .{});
    // 少 4 个脉冲（数据不完整）
    try testing.expect(decode(enc.pulses[0 .. enc.len - 4], .{}) == null);
    // 没有同步头（全是 400/400）
    var only_pre: [8]Pulse = undefined;
    for (&only_pre) |*p| p.* = .{ .high = true, .duration_us = 400 };
    try testing.expect(decode(&only_pre, .{}) == null);
    // 空
    try testing.expect(decode(&.{}, .{}) == null);
}

test "hcs30x.pwm: 与 hcs30x 载荷层串联" {
    const hcs = @import("hcs30x.zig");
    const frame = hcs.Frame{ .fix = .{ .button = 1, .serial = 0x0A0B_02AB }, .hop = 0xFC94_4CD9 };

    const enc = encode(frame.word64(), .{});
    const got = decode(enc.pulses[0..enc.len], .{}).?;
    const back = hcs.Frame.fromWord64(got.word);
    try testing.expectEqual(frame.fix.button, back.fix.button);
    try testing.expectEqual(frame.fix.serial, back.fix.serial);
    try testing.expectEqual(frame.hop, back.hop);
}
