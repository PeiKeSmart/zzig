//! 滚动码（rolling code）防重放校验器 —— 配合 `keeloq` 的密码原语使用。
//!
//! KeeLoq 只保证「码不可伪造」，**不负责**「同一个码不许用第二次」。接收端必须自己维护
//! 每台遥控器的计数器状态，否则抓到一次空中码重放就能开门。本模块就是这个状态机：
//!
//! - **前跳**  `counter == last + 1 .. last + window` → 接受，并推进 `last`；
//! - **迟到**  窗口内、但从未出现过的旧码（无线乱序） → 接受，**不**推进 `last`；
//! - **重放**  同一个码第二次到达（窗口内已出现过，或等于 `last`） → 拒绝；
//! - **超窗**  落后超过窗口 / 前跳超过窗口 → 拒绝（可能是拙劣的暴力试码）；
//! - **锁定**  连续失败达到 `max_fails` → 冻结 `lock_secs` 秒（期间合法码也拒绝）。
//!
//! 16 位计数器按**模 2^16** 计算距离（HCS30x 的计数器就是 16 位，会环绕）。
//!
//! 状态机零分配：窗口 ≤ 32 时用一个 `u64` 位图（bit0 = `last`，bit k = `last - k`）。
//!
//! ```zig
//! const keeloq = @import("zzig").keeloq;
//! const rolling = @import("zzig").rolling;
//!
//! var v = rolling.Verifier.init(.{}); // window=16, max_fails=5, lock_secs=60
//! const code = keeloq.decrypt32(hop_from_air, device_key);
//! const counter: u16 = @truncate(code);
//! switch (v.verify(counter, unix_now)) {
//!     .accepted => try openDoor(),
//!     .replayed, .out_of_window => logSuspicious(),
//!     .locked => {},
//! }
//! ```
//!
//! **首次使用**：未初始化时第一次 `verify` 一律接受并记录（接收端重启后应把 `last`
//! 持久化并回填，见 `restore`；否则「重启即信任第一帧」会被重放利用）。

const std = @import("std");

/// 校验结论。
pub const Decision = enum {
    /// 合法新码（前跳或窗口内的迟到码），可以执行动作
    accepted,
    /// 同一个码第二次到达
    replayed,
    /// 落后超过窗口，或前跳超过窗口
    out_of_window,
    /// 连续失败过多，处于锁定期
    locked,
};

/// 参数（`window` 会被夹到 1..32：位图只有 64 位，且窗口开太大等于给重放留门）。
pub const Config = struct {
    /// 接受的最大前跳步数 / 迟到窗口（建议 16~32）
    window: u16 = 16,
    /// 连续失败多少次后锁定（0 = 永不锁定）
    max_fails: u32 = 5,
    /// 锁定时长（秒）
    lock_secs: u64 = 60,
};

/// 每台遥控器一个实例（跟着设备记录一起持久化）。
pub const Verifier = struct {
    window: u16,
    max_fails: u32,
    lock_secs: u64,
    /// 最近一次被接受的计数器
    last: u16 = 0,
    /// 位图：bit0 = `last`，bit k = `last - k`（k < window）
    seen: u64 = 0,
    /// 是否已见过第一个合法码
    initialized: bool = false,
    /// 连续失败次数（成功即清零）
    fails: u32 = 0,
    /// 锁定截止时间（unix 秒）
    lock_until: u64 = 0,

    pub fn init(cfg: Config) Verifier {
        return .{
            .window = @min(@max(cfg.window, 1), 32),
            .max_fails = cfg.max_fails,
            .lock_secs = cfg.lock_secs,
        };
    }

    /// 从持久化状态恢复（接收端重启后必须调用，否则会被「首帧即信任」绕过）。
    pub fn restore(last: u16) Verifier {
        return restoreWith(.{}, last);
    }

    /// 同上，但用自定义参数恢复（窗口/锁定策略必须与掉电前一致）。
    pub fn restoreWith(cfg: Config, last: u16) Verifier {
        var v = Verifier.init(cfg);
        v.last = last;
        v.seen = 1; // 只知 last 本身已用过；窗口内更早的码视为未知（会在 verify 中按迟到处理）
        v.initialized = true;
        return v;
    }

    /// 校验一个（已解密出的）16 位计数器。
    pub fn verify(self: *Verifier, counter: u16, now_secs: u64) Decision {
        // 锁定期：到点自动解除（失败计数一并清零，避免解锁后一次失败就再锁）
        if (self.lock_until != 0 and now_secs >= self.lock_until) {
            self.lock_until = 0;
            self.fails = 0;
        }
        if (now_secs < self.lock_until) return .locked;

        if (!self.initialized) {
            self.initialized = true;
            self.last = counter;
            self.seen = 1;
            self.fails = 0;
            return .accepted;
        }

        // 模 2^16 的前跳距离（含环绕）
        const forward: u16 = counter -% self.last;
        if (forward == 0) return self.fail(.replayed, now_secs);

        if (forward <= self.window) {
            // 前跳：位图整体左移 forward 位（老记录随窗口滚出），新位置标记为已用。
            // 被跳过的中间值保持「未出现」，允许它们稍后迟到到达（无线乱序）。
            self.seen = (self.seen << shift(forward)) | 1;
            self.last = counter;
            self.fails = 0;
            return .accepted;
        }

        // 窗口内的迟到码：距离在 (0, window) 之内，且从未出现过才接受（不推进 last）
        const behind: u16 = self.last -% counter;
        if (behind > 0 and behind < self.window) {
            const mask = @as(u64, 1) << shift(behind);
            if (self.seen & mask != 0) return self.fail(.replayed, now_secs);
            self.seen |= mask;
            self.fails = 0;
            return .accepted;
        }

        // 落后超窗 / 前跳超窗：都按可疑处理
        return self.fail(.out_of_window, now_secs);
    }

    /// 最近一次被接受的计数器（持久化用）。
    pub fn lastAccepted(self: *const Verifier) u16 {
        return self.last;
    }

    /// 是否处于锁定期（只读查询，不推进状态）。
    pub fn isLocked(self: *const Verifier, now_secs: u64) bool {
        return self.lock_until != 0 and now_secs < self.lock_until;
    }

    fn fail(self: *Verifier, decision: Decision, now_secs: u64) Decision {
        if (self.max_fails > 0) {
            self.fails +|= 1;
            if (self.fails >= self.max_fails and self.lock_secs > 0) {
                self.lock_until = now_secs +| self.lock_secs;
            }
        }
        return decision;
    }

    fn shift(n: u16) u6 {
        return @intCast(n);
    }
};

const testing = std.testing;

test "rolling: 首次接受、顺序推进、重放拒绝" {
    var v = Verifier.init(.{});
    try testing.expectEqual(Decision.accepted, v.verify(100, 0));
    try testing.expectEqual(Decision.accepted, v.verify(101, 0));
    try testing.expectEqual(Decision.accepted, v.verify(102, 0));
    try testing.expectEqual(@as(u16, 102), v.lastAccepted());
    // 同一个码再来
    try testing.expectEqual(Decision.replayed, v.verify(102, 0));
    try testing.expectEqual(Decision.replayed, v.verify(101, 0));
    try testing.expectEqual(Decision.replayed, v.verify(100, 0));
}

test "rolling: 前跳窗口内接受、超窗拒绝" {
    var v = Verifier.init(.{ .window = 16 });
    _ = v.verify(100, 0);
    try testing.expectEqual(Decision.accepted, v.verify(116, 0)); // 跳 16（= window）
    try testing.expectEqual(@as(u16, 116), v.lastAccepted());
    try testing.expectEqual(Decision.out_of_window, v.verify(133, 0)); // 跳 17
    try testing.expectEqual(Decision.out_of_window, v.verify(99, 0)); // 落后 17
}

test "rolling: 窗口内的迟到码（无线乱序）可以接受，且不推进 last" {
    var v = Verifier.init(.{ .window = 16 });
    _ = v.verify(100, 0);
    _ = v.verify(105, 0); // 前跳 5：101..104 视为「未出现」
    try testing.expectEqual(@as(u16, 105), v.lastAccepted());
    // 101 迟到（从未出现）→ 接受，但 last 不回退
    try testing.expectEqual(Decision.accepted, v.verify(101, 0));
    try testing.expectEqual(@as(u16, 105), v.lastAccepted());
    // 再迟到一次同一个 101 → 重放
    try testing.expectEqual(Decision.replayed, v.verify(101, 0));
}

test "rolling: 位图随窗口滚动，老码被挤出后按超窗拒绝" {
    var v = Verifier.init(.{ .window = 16 });
    _ = v.verify(100, 0);
    var c: u16 = 100;
    while (c < 116) : (c += 1) {
        try testing.expectEqual(Decision.accepted, v.verify(c + 1, 0));
    }
    // 此时 last = 116，窗口覆盖 101..116；100 已滚出
    try testing.expectEqual(@as(u16, 116), v.lastAccepted());
    try testing.expectEqual(Decision.out_of_window, v.verify(100, 0));
    try testing.expectEqual(Decision.replayed, v.verify(116, 0));
}

test "rolling: 16 位计数器环绕" {
    var v = Verifier.init(.{ .window = 16 });
    _ = v.verify(65530, 0);
    try testing.expectEqual(Decision.accepted, v.verify(5, 0)); // 环绕后前跳 11
    try testing.expectEqual(@as(u16, 5), v.lastAccepted());
    // 环绕前的 65530 已在窗口内 → 重放
    try testing.expectEqual(Decision.replayed, v.verify(65530, 0));
    // 65529 落后 12（< 16）且从未出现 → 迟到接受
    try testing.expectEqual(Decision.accepted, v.verify(65529, 0));
}

test "rolling: 连续失败触发锁定，到期自动解除" {
    var v = Verifier.init(.{ .window = 16, .max_fails = 3, .lock_secs = 60 });
    _ = v.verify(100, 1000);
    _ = v.verify(500, 1000); // fail 1（超窗）
    _ = v.verify(100, 1000); // fail 2（重放）
    try testing.expectEqual(Decision.out_of_window, v.verify(700, 1000)); // fail 3 → 锁定
    // 锁定期内，连合法码也拒绝
    try testing.expectEqual(Decision.locked, v.verify(101, 1000));
    try testing.expectEqual(Decision.locked, v.verify(101, 1059));
    try testing.expect(v.isLocked(1059));
    // 到期后恢复；失败计数清零，单次失败不会再立刻锁
    try testing.expectEqual(Decision.accepted, v.verify(101, 1060));
    try testing.expect(!v.isLocked(1060));
    try testing.expectEqual(Decision.out_of_window, v.verify(1000, 1060));
    try testing.expectEqual(Decision.accepted, v.verify(102, 1060));
}

test "rolling: 成功会清零失败计数" {
    var v = Verifier.init(.{ .window = 16, .max_fails = 3, .lock_secs = 60 });
    _ = v.verify(100, 0);
    _ = v.verify(500, 0); // fail 1
    _ = v.verify(500, 0); // fail 2
    try testing.expectEqual(Decision.accepted, v.verify(101, 0)); // 成功 → 清零
    _ = v.verify(500, 0); // 又是 fail 1
    try testing.expectEqual(Decision.accepted, v.verify(102, 0));
}

test "rolling: window 参数被夹到 1..32" {
    try testing.expectEqual(@as(u16, 1), Verifier.init(.{ .window = 0 }).window);
    try testing.expectEqual(@as(u16, 32), Verifier.init(.{ .window = 500 }).window);
}

test "rolling: 与 keeloq 串联（解密出的计数器进校验器）" {
    const keeloq = @import("keeloq.zig");
    const key: u64 = 0x5CECA28E550F5971;

    var v = Verifier.init(.{});
    var counter: u16 = 7;
    var round: usize = 0;
    while (round < 3) : (round += 1) {
        // 发送侧：按键 1 + 计数器 → 32 位跳码
        const fix: u32 = (@as(u32, 1) << 28) | (@as(u32, 0x2AB) << 16) | @as(u32, counter);
        const hop = keeloq.encrypt32(fix, key);
        // 接收侧：解密 → 取低 16 位计数器 → 校验
        const plain = keeloq.decrypt32(hop, key);
        try testing.expectEqual(fix, plain);
        try testing.expectEqual(Decision.accepted, v.verify(@truncate(plain), 0));
        counter += 1;
    }
    // 重放最后一帧
    const fix: u32 = (@as(u32, 1) << 28) | (@as(u32, 0x2AB) << 16) | @as(u32, counter - 1);
    const plain = keeloq.decrypt32(keeloq.encrypt32(fix, key), key);
    try testing.expectEqual(Decision.replayed, v.verify(@truncate(plain), 0));
}
