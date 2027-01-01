//! 续期判定与「下一次唤醒时刻」（到期窗口驱动，不做周期性全量扫描）。
//!
//! 口径（用户偏好「非必要不做周期性全量劳作」）：
//! - 证书还剩 > `renew_before_secs`（默认 30 天）→ `keep`，**不查盘不请求**；
//! - 进入窗口（≤ 30 天）→ `due`；
//! - 已过期 → `expired`（照样要重签）。
//! - 失败退避：1h 起，指数翻倍，上限 24h。

const std = @import("std");

pub const DAY: u64 = 24 * 3600;

pub const Policy = struct {
    /// 到期前多久开始续期
    renew_before_secs: u64 = 30 * DAY,
    /// 失败后的首次退避
    retry_base_secs: u64 = 3600,
    /// 退避上限
    retry_max_secs: u64 = 24 * 3600,
};

pub const Decision = enum { keep, due, expired };

pub fn evaluate(not_after: u64, now: u64, policy: Policy) Decision {
    if (now >= not_after) return .expired;
    if (not_after - now <= policy.renew_before_secs) return .due;
    return .keep;
}

/// 进入续期窗口的时刻（epoch 秒）；`not_after` 小于窗口时返回 0（早就该续了）。
pub fn dueAt(not_after: u64, policy: Policy) u64 {
    return if (not_after > policy.renew_before_secs) not_after - policy.renew_before_secs else 0;
}

/// 距离「必须醒来续期」还有多少秒（0 = 现在就该干）。
pub fn sleepSeconds(not_after: u64, now: u64, policy: Policy) u64 {
    const due = dueAt(not_after, policy);
    return if (due > now) due - now else 0;
}

/// 第 `failures` 次失败后的退避秒数（`failures` 从 1 开始）。
pub fn retryDelay(failures: u32, policy: Policy) u64 {
    if (failures == 0) return 0;
    var d: u64 = policy.retry_base_secs;
    var i: u32 = 1;
    while (i < failures) : (i += 1) {
        if (d >= policy.retry_max_secs) return policy.retry_max_secs;
        d *= 2;
    }
    return @min(d, policy.retry_max_secs);
}

/// 一批证书里，下一次必须醒来处理的时刻（epoch 秒）；空列表返回 `null`（不安排唤醒）。
///
/// 口径：已经进窗口 / 已过期的证书 `dueAt <= now`，下次唤醒就是「立刻」（返回 `now`）；
/// 否则取最小的 `dueAt`。调度器拿这个值去设定时器，**期间不扫描、不读盘**。
pub fn nextWakeAt(not_afters: []const u64, now: u64, policy: Policy) ?u64 {
    var best: ?u64 = null;
    for (not_afters) |na| {
        const due = dueAt(na, policy);
        const wake = if (due <= now) now else due;
        if (best == null or wake < best.?) best = wake;
    }
    return best;
}

/// `nextWakeAt` 的秒数形式（`null` = 没有证书需要安排；`0` = 现在就该干）。
pub fn nextSleepSeconds(not_afters: []const u64, now: u64, policy: Policy) ?u64 {
    const wake = nextWakeAt(not_afters, now, policy) orelse return null;
    return wake - now;
}

test "renewal: 30 天窗口边界" {
    const p: Policy = .{};
    const not_after: u64 = 1_800_000_000;

    // 还剩 31 天 → keep
    try std.testing.expectEqual(Decision.keep, evaluate(not_after, not_after - 31 * DAY, p));
    // 正好 30 天 → due（窗口含边界）
    try std.testing.expectEqual(Decision.due, evaluate(not_after, not_after - 30 * DAY, p));
    // 还剩 1 天 → due
    try std.testing.expectEqual(Decision.due, evaluate(not_after, not_after - DAY, p));
    // 已过期 → expired
    try std.testing.expectEqual(Decision.expired, evaluate(not_after, not_after, p));
    try std.testing.expectEqual(Decision.expired, evaluate(not_after, not_after + 10, p));
}

test "renewal: dueAt / sleepSeconds 给出下一次唤醒时刻" {
    const p: Policy = .{};
    const not_after: u64 = 1_800_000_000;
    const due = dueAt(not_after, p);
    try std.testing.expectEqual(not_after - 30 * DAY, due);

    // 还早：睡到 due
    try std.testing.expectEqual(30 * DAY, sleepSeconds(not_after, not_after - 60 * DAY, p));
    // 已到期窗口：立刻醒（0）
    try std.testing.expectEqual(@as(u64, 0), sleepSeconds(not_after, not_after - 10 * DAY, p));
    // 已过期：也是 0
    try std.testing.expectEqual(@as(u64, 0), sleepSeconds(not_after, not_after + DAY, p));

    // 证书剩余寿命不足窗口 → dueAt 夹到 0
    try std.testing.expectEqual(@as(u64, 0), dueAt(10 * DAY, p));
}

test "renewal: 失败退避 1h 起翻倍、上限 24h" {
    const p: Policy = .{};
    try std.testing.expectEqual(@as(u64, 0), retryDelay(0, p));
    try std.testing.expectEqual(@as(u64, 3600), retryDelay(1, p));
    try std.testing.expectEqual(@as(u64, 7200), retryDelay(2, p));
    try std.testing.expectEqual(@as(u64, 14400), retryDelay(3, p));
    try std.testing.expectEqual(@as(u64, 28800), retryDelay(4, p));
    try std.testing.expectEqual(@as(u64, 57600), retryDelay(5, p)); // 16h
    try std.testing.expectEqual(@as(u64, 24 * 3600), retryDelay(6, p)); // 32h → 封顶 24h
    try std.testing.expectEqual(@as(u64, 24 * 3600), retryDelay(50, p));
}

test "renewal: nextWakeAt 取最小到期窗口（多张证书）" {
    const p: Policy = .{};
    const now: u64 = 1_800_000_000;

    // 空列表 → 不安排唤醒
    try std.testing.expect(nextWakeAt(&.{}, now, p) == null);
    try std.testing.expect(nextSleepSeconds(&.{}, now, p) == null);

    // 三张都还早：取最早进入窗口的那张
    const soon: u64 = now + 40 * DAY; // 10 天后进窗口
    const later: u64 = now + 80 * DAY; // 50 天后进窗口
    const latest: u64 = now + 100 * DAY;
    try std.testing.expectEqual(soon - 30 * DAY, nextWakeAt(&.{ later, latest, soon }, now, p).?);
    try std.testing.expectEqual(@as(u64, 10 * DAY), nextSleepSeconds(&.{ later, latest, soon }, now, p).?);

    // 有一张已经进窗口 → 立刻（now）
    const due_now: u64 = now + 5 * DAY;
    try std.testing.expectEqual(now, nextWakeAt(&.{ later, due_now }, now, p).?);
    try std.testing.expectEqual(@as(u64, 0), nextSleepSeconds(&.{ later, due_now }, now, p).?);

    // 有一张已经过期 → 也是立刻
    const expired: u64 = now - DAY;
    try std.testing.expectEqual(now, nextWakeAt(&.{ later, expired }, now, p).?);
}
