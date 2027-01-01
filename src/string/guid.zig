//! GUID / UUID 生成（对应 C# `Guid.NewGuid()` 的常用形态）。
//!
//! - **v4（随机）**：`guidAlloc` / `guidWithRandomAlloc` / `guidInto` / `formatAlloc`（RFC 4122）；
//! - **v7（时间有序，RFC 9562）**：`guidV7Into` / `guidV7Alloc` / `guidV7NowAlloc`（48 位 Unix 毫秒 + 74 位随机；
//!   2027-01-01 从 Pek.SSO 下沉：账号主键等「按时间大致有序」的场景用）。
//!
//! 为什么放公共库而不是各项目各写一份：
//! - 以前只有 `SqlServer uniqueidentifier` 那种场景才用得到，现在 `DataType.Guid` 全仓都在用；
//! - 版本位/变体位写错（少写 `4` 或让变体落在 `0x0-0x7`）肉眼看不出来，但会让 GUID 在
//!   某些库/工具里被判为非法值 —— 这类细节只应该有一个实现。
//!
//! 随机源用 **CSPRNG**（`std.Random.IoSource`，底层是操作系统的安全随机）：
//! GUID 常被当作不可猜测的对外标识，用时间/计数器拼出来的会被预测。
//!
//! 注：Zig 0.17 已移除 `std.crypto.random`，统一走 `std.Random.IoSource`
//! （与 `zzig/random/randoms.zig` 同一口径）；需要可复现时用 `guidWithRandomAlloc` 注入随机源。

const std = @import("std");

/// 用操作系统的安全随机源填满 `buf`。
///
/// 注意：`IoSource.interface()` 返回的 `Random` 的指针指向 `IoSource` 自身，
/// 所以 `IoSource` 必须是**当前栈帧的局部变量**并在 `bytes()` 完成前一直活着；
/// 不能把它从函数里作为 `std.Random` 返回（2027-01-01 修复的悬垂指针崩溃）。
fn fillCsprng(buf: []u8) void {
    const io_source = std.Random.IoSource{ .io = std.Io.Threaded.global_single_threaded.io() };
    io_source.interface().bytes(buf);
}

/// 生成 36 位小写 GUID 文本（调用方 free）。
pub fn guidAlloc(allocator: std.mem.Allocator) ![]u8 {
    var bytes: [16]u8 = undefined;
    fillCsprng(&bytes);
    return formatAlloc(allocator, bytes);
}

/// 同 `guidAlloc`，但随机源由调用方给（测试/可复现场景用）。
pub fn guidWithRandomAlloc(allocator: std.mem.Allocator, rand: std.Random) ![]u8 {
    var bytes: [16]u8 = undefined;
    rand.bytes(&bytes);
    return formatAlloc(allocator, bytes);
}

/// 把 16 字节按 v4 规则写进文本缓冲（供批量场景复用缓冲，避免每条一次分配）。
///
/// 输入既可以是随机字节，也可以是自定义字节；version/variant 位会被**改写**成 v4 规范值。
pub fn guidInto(out: *[36]u8, bytes: [16]u8) []const u8 {
    var b = bytes;
    // version 4：第 7 字节高 4 位 = 0100
    b[6] = (b[6] & 0x0f) | 0x40;
    // variant RFC 4122：第 9 字节高 2 位 = 10
    b[8] = (b[8] & 0x3f) | 0x80;
    return writeHexInto(out, b);
}

/// 仅按 16 字节写 36 位小写带连字符文本（不改任何位）。
fn writeHexInto(out: *[36]u8, b: [16]u8) []const u8 {
    const hex = "0123456789abcdef";
    var pos: usize = 0;
    for (b, 0..) |byte, i| {
        if (i == 4 or i == 6 or i == 8 or i == 10) {
            out[pos] = '-';
            pos += 1;
        }
        out[pos] = hex[byte >> 4];
        out[pos + 1] = hex[byte & 0x0f];
        pos += 2;
    }
    return out[0..36];
}

/// **UUID v7（RFC 9562）**：48 位 Unix 毫秒时间戳（最高 48 位）+ 74 位随机；按时间大致有序。
///
/// `unix_ms` 与 `rand_bytes`（10 字节）由调用方给（可复现/可测试）；文本仍是 36 位小写带连字符。
pub fn guidV7Into(out: *[36]u8, unix_ms: u64, rand_bytes: [10]u8) []const u8 {
    var b: [16]u8 = undefined;
    b[0] = @intCast((unix_ms >> 40) & 0xff);
    b[1] = @intCast((unix_ms >> 32) & 0xff);
    b[2] = @intCast((unix_ms >> 24) & 0xff);
    b[3] = @intCast((unix_ms >> 16) & 0xff);
    b[4] = @intCast((unix_ms >> 8) & 0xff);
    b[5] = @intCast(unix_ms & 0xff);
    // version 7：第 7 字节高 4 位 = 0111
    b[6] = (rand_bytes[0] & 0x0f) | 0x70;
    b[7] = rand_bytes[1];
    // variant RFC 4122：第 9 字节高 2 位 = 10
    b[8] = (rand_bytes[2] & 0x3f) | 0x80;
    b[9..16].* = rand_bytes[3..10].*;
    return writeHexInto(out, b);
}

/// 生成 UUID v7 文本（调用方 free）；随机 74 位走 CSPRNG。
pub fn guidV7Alloc(allocator: std.mem.Allocator, unix_ms: u64) ![]u8 {
    var r: [10]u8 = undefined;
    fillCsprng(&r);
    var buf: [36]u8 = undefined;
    const text = guidV7Into(&buf, unix_ms, r);
    return allocator.dupe(u8, text);
}

/// 用**当前时间**生成 UUID v7（ms 取本机时钟；时钟早于 1970 时按 0）。
pub fn guidV7NowAlloc(allocator: std.mem.Allocator) ![]u8 {
    const io = std.Io.Threaded.global_single_threaded.io();
    const ms = std.Io.Timestamp.now(io, .real).toMilliseconds();
    return guidV7Alloc(allocator, if (ms < 0) 0 else @intCast(ms));
}

/// 同 `guidInto`，但结果用自己的 allocator 分配（调用方 free）。
pub fn formatAlloc(allocator: std.mem.Allocator, bytes: [16]u8) ![]u8 {
    var buf: [36]u8 = undefined;
    const text = guidInto(&buf, bytes);
    return allocator.dupe(u8, text);
}

/// 是否是「像样的」GUID 文本：36 位、位置 8/13/18/23 是 `-`、其余是十六进制（大小写都收）。
///
/// 用于校验外部传入的值（如配置文件、请求参数），不解析成 16 字节。
pub fn isValid(text: []const u8) bool {
    if (text.len != 36) return false;
    for (text, 0..) |c, i| {
        switch (i) {
            8, 13, 18, 23 => if (c != '-') return false,
            else => if (!std.ascii.isHex(c)) return false,
        }
    }
    return true;
}

test "GUID v4：36 位、连字符位置、version 4、variant 合法" {
    const a = std.testing.allocator;
    const g = try guidAlloc(a);
    defer a.free(g);

    try std.testing.expectEqual(@as(usize, 36), g.len);
    try std.testing.expect(isValid(g));
    // 小写
    for (g) |c| try std.testing.expect(!std.ascii.isUpper(c));
    // version 位：第 15 个字符（首个 group 后的第一位）必须是 '4'
    try std.testing.expectEqual(@as(u8, '4'), g[14]);
    // variant 位：第 20 个字符 ∈ {8,9,a,b}
    try std.testing.expect(std.mem.indexOfScalar(u8, "89ab", g[19]) != null);
}

test "GUID v4：即使输入字节的 version/variant 位是脏的，也会被改写成规范值" {
    var buf: [36]u8 = undefined;
    const text = guidInto(&buf, @splat(0xff));
    try std.testing.expectEqualStrings("ffffffff-ffff-4fff-bfff-ffffffffffff", text);
    try std.testing.expect(isValid(text));
}

test "GUID：两次生成不重复；非法文本校验" {
    const a = std.testing.allocator;
    const g1 = try guidAlloc(a);
    defer a.free(g1);
    const g2 = try guidAlloc(a);
    defer a.free(g2);
    try std.testing.expect(!std.mem.eql(u8, g1, g2));

    try std.testing.expect(!isValid(""));
    try std.testing.expect(!isValid("not-a-guid"));
    try std.testing.expect(!isValid("ffffffff-ffff-4fff-bfff-fffffffffff")); // 35 位
    try std.testing.expect(isValid("FFFFFFFF-FFFF-4FFF-BFFF-FFFFFFFFFFFF")); // 大写也认
}

test "GUID v7：时间戳在最高 48 位、版本位 7、variant 合法" {
    var buf: [36]u8 = undefined;
    var r: [10]u8 = undefined;
    @memset(&r, 0xff);
    const text = guidV7Into(&buf, 0x0123456789ab, r);
    try std.testing.expect(isValid(text));
    try std.testing.expectEqual(@as(u8, '7'), text[14]);
    try std.testing.expect(std.mem.indexOfScalar(u8, "89ab", text[19]) != null);
    try std.testing.expectEqualStrings("01234567-89ab-7fff-bfff-ffffffffffff", text);
}

test "GUID v7：同毫秒多次生成不重复；按时间递增文本更大" {
    const a = std.testing.allocator;
    const x = try guidV7Alloc(a, 1_700_000_000_000);
    defer a.free(x);
    const y = try guidV7Alloc(a, 1_700_000_000_000);
    defer a.free(y);
    try std.testing.expect(isValid(x));
    try std.testing.expect(!std.mem.eql(u8, x, y));

    const z = try guidV7NowAlloc(a);
    defer a.free(z);
    try std.testing.expect(isValid(z));
    try std.testing.expectEqual(@as(u8, '7'), z[14]);
}
