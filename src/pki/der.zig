//! 最小 DER 编码器（只覆盖 X.509 / PKCS#10 需要的类型）。
//!
//! 解码侧**不重复造**：复用 `std.crypto.Certificate.der.Element`（见 `x509.zig` / `csr.zig` 的校验用例）。
//! 本模块只用标准库 `std.crypto` / `std.time.epoch`，不引第三方依赖。

const std = @import("std");

pub const tag = struct {
    pub const boolean: u8 = 0x01;
    pub const integer: u8 = 0x02;
    pub const bit_string: u8 = 0x03;
    pub const octet_string: u8 = 0x04;
    pub const null_: u8 = 0x05;
    pub const object_identifier: u8 = 0x06;
    pub const utf8_string: u8 = 0x0C;
    pub const printable_string: u8 = 0x13;
    pub const ia5_string: u8 = 0x16;
    pub const utc_time: u8 = 0x17;
    pub const generalized_time: u8 = 0x18;
    pub const sequence: u8 = 0x30;
    pub const set: u8 = 0x31;
};

/// OID 的**内容字节**（不含 tag / 长度）。用 1.2.840… 的标准 DER 编码值。
pub const oid = struct {
    /// 2.5.4.3 commonName
    pub const common_name = [_]u8{ 0x55, 0x04, 0x03 };
    /// 2.5.4.10 organizationName
    pub const organization_name = [_]u8{ 0x55, 0x04, 0x0a };
    /// 2.5.29.17 subjectAltName
    pub const subject_alt_name = [_]u8{ 0x55, 0x1d, 0x11 };
    /// 1.2.840.113549.1.9.14 extensionRequest（PKCS#9）
    pub const extension_request = [_]u8{ 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x09, 0x0e };
    /// 1.2.840.10045.2.1 id-ecPublicKey
    pub const ec_public_key = [_]u8{ 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01 };
    /// 1.2.840.10045.3.1.7 prime256v1（P-256）
    pub const prime256v1 = [_]u8{ 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07 };
    /// 1.2.840.10045.4.3.2 ecdsa-with-SHA256
    pub const ecdsa_with_sha256 = [_]u8{ 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x04, 0x03, 0x02 };
};

fn writeHeader(buf: *[16]u8, t: u8, content_len: usize) []const u8 {
    buf[0] = t;
    if (content_len < 0x80) {
        buf[1] = @intCast(content_len);
        return buf[0..2];
    }
    var n: usize = 0;
    var v = content_len;
    while (v > 0) : (v >>= 8) n += 1;
    buf[1] = @intCast(0x80 | n);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        buf[2 + n - 1 - i] = @truncate(content_len >> @intCast(8 * i));
    }
    return buf[0 .. 2 + n];
}

/// DER 结构校验（长度越界 / 头不完整直接报 `InvalidDer`）。
///
/// 为什么要它：`std.crypto.Certificate.parse` 按「输入是合法 DER」的前提直接下标访问，
/// 遇到乱码输入会越界 panic 而不是返回错误；上传/导入的外部证书必须先过这一关。
pub fn validate(bytes: []const u8) !void {
    try validateRange(bytes, 0, bytes.len, 0);
}

fn validateRange(bytes: []const u8, start: usize, end: usize, depth: u32) !void {
    if (depth > 32) return error.InvalidDer;
    var i = start;
    var count: usize = 0;
    while (i < end) {
        count += 1;
        if (i + 2 > end) return error.InvalidDer;
        const id = bytes[i];
        i += 1;
        const size_byte = bytes[i];
        i += 1;
        var len: usize = 0;
        if ((size_byte >> 7) == 0) {
            len = size_byte;
        } else {
            const n: usize = size_byte & 0x7f;
            if (n == 0 or n > 4 or i + n > end) return error.InvalidDer;
            var k: usize = 0;
            while (k < n) : (k += 1) {
                len = (len << 8) | bytes[i + k];
            }
            i += n;
        }
        if (i + len > end) return error.InvalidDer;
        const constructed = (id & 0x20) != 0;
        if (constructed) try validateRange(bytes, i, i + len, depth + 1);
        i += len;
    }
    if (count == 0) return error.InvalidDer;
}

/// 编码一个 TLV（tag + 长度 + 内容）。返回新分配的切片（调用方负责释放）。
pub fn tlv(a: std.mem.Allocator, t: u8, content: []const u8) ![]u8 {
    var hdr: [16]u8 = undefined;
    const h = writeHeader(&hdr, t, content.len);
    const out = try a.alloc(u8, h.len + content.len);
    @memcpy(out[0..h.len], h);
    @memcpy(out[h.len..], content);
    return out;
}

/// 顺序拼接（新分配）。
pub fn concat(a: std.mem.Allocator, parts: []const []const u8) ![]u8 {
    var total: usize = 0;
    for (parts) |p| total += p.len;
    const out = try a.alloc(u8, total);
    var off: usize = 0;
    for (parts) |p| {
        @memcpy(out[off..][0..p.len], p);
        off += p.len;
    }
    return out;
}

pub fn sequence(a: std.mem.Allocator, parts: []const []const u8) ![]u8 {
    const c = try concat(a, parts);
    defer a.free(c);
    return tlv(a, tag.sequence, c);
}

pub fn set(a: std.mem.Allocator, parts: []const []const u8) ![]u8 {
    const c = try concat(a, parts);
    defer a.free(c);
    return tlv(a, tag.set, c);
}

/// INTEGER：去掉前导 0，若最高位为 1 则补 0x00（避免被当成负数）。
pub fn integer(a: std.mem.Allocator, be: []const u8) ![]u8 {
    var i: usize = 0;
    while (i + 1 < be.len and be[i] == 0) i += 1;
    const body = be[i..];
    if (body.len == 0) return tlv(a, tag.integer, &.{0});
    if (body[0] & 0x80 != 0) {
        const tmp = try a.alloc(u8, body.len + 1);
        defer a.free(tmp);
        tmp[0] = 0;
        @memcpy(tmp[1..], body);
        return tlv(a, tag.integer, tmp);
    }
    return tlv(a, tag.integer, body);
}

pub fn integerU64(a: std.mem.Allocator, v: u64) ![]u8 {
    var b: [8]u8 = undefined;
    std.mem.writeInt(u64, &b, v, .big);
    return integer(a, &b);
}

pub fn bitString(a: std.mem.Allocator, data: []const u8) ![]u8 {
    const tmp = try a.alloc(u8, data.len + 1);
    defer a.free(tmp);
    tmp[0] = 0; // unused bits
    @memcpy(tmp[1..], data);
    return tlv(a, tag.bit_string, tmp);
}

pub fn octetString(a: std.mem.Allocator, data: []const u8) ![]u8 {
    return tlv(a, tag.octet_string, data);
}

pub fn utf8String(a: std.mem.Allocator, s: []const u8) ![]u8 {
    return tlv(a, tag.utf8_string, s);
}

pub fn ia5String(a: std.mem.Allocator, s: []const u8) ![]u8 {
    return tlv(a, tag.ia5_string, s);
}

pub fn oidTlv(a: std.mem.Allocator, content: []const u8) ![]u8 {
    return tlv(a, tag.object_identifier, content);
}

/// `[n] EXPLICIT` / constructed 上下文标签（如 `[0]` = 0xA0、`[3]` = 0xA3）。
pub fn contextConstructed(a: std.mem.Allocator, n: u5, content: []const u8) ![]u8 {
    return tlv(a, 0xa0 | @as(u8, n), content);
}

/// `[n] IMPLICIT` primitive 上下文标签（如 dNSName `[2]` = 0x82）。
pub fn contextPrimitive(a: std.mem.Allocator, n: u5, content: []const u8) ![]u8 {
    return tlv(a, 0x80 | @as(u8, n), content);
}

/// UTCTime（1950–2049）或 GeneralizedTime，UTC 以 `Z` 结尾。
pub fn time(a: std.mem.Allocator, epoch_secs: u64) ![]u8 {
    const es = std.time.epoch.EpochSeconds{ .secs = epoch_secs };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    const month: u32 = @as(u32, @backingInt(md.month));
    const day: u32 = @as(u32, md.day_index) + 1;
    const hh: u32 = @as(u32, ds.getHoursIntoDay());
    const mm: u32 = @as(u32, ds.getMinutesIntoHour());
    const ss: u32 = @as(u32, ds.getSecondsIntoMinute());
    const year: u32 = yd.year;

    if (year >= 1950 and year <= 2049) {
        const s = try std.fmt.allocPrint(a, "{d:0>2}{d:0>2}{d:0>2}{d:0>2}{d:0>2}{d:0>2}Z", .{ year % 100, month, day, hh, mm, ss });
        defer a.free(s);
        return tlv(a, tag.utc_time, s);
    }
    const s = try std.fmt.allocPrint(a, "{d:0>4}{d:0>2}{d:0>2}{d:0>2}{d:0>2}{d:0>2}Z", .{ year, month, day, hh, mm, ss });
    defer a.free(s);
    return tlv(a, tag.generalized_time, s);
}

test "der: 长度编码（短 / 长形式）" {
    const a = std.testing.allocator;
    const short = try tlv(a, tag.octet_string, "abc");
    defer a.free(short);
    try std.testing.expectEqualSlices(u8, &.{ 0x04, 0x03, 'a', 'b', 'c' }, short);

    const body = try a.alloc(u8, 200);
    defer a.free(body);
    @memset(body, 0xAB);
    const long = try tlv(a, tag.octet_string, body);
    defer a.free(long);
    try std.testing.expectEqual(@as(u8, 0x04), long[0]);
    try std.testing.expectEqual(@as(u8, 0x81), long[1]);
    try std.testing.expectEqual(@as(u8, 200), long[2]);
    try std.testing.expectEqual(@as(usize, 203), long.len);

    const body2 = try a.alloc(u8, 300);
    defer a.free(body2);
    @memset(body2, 0xCD);
    const long2 = try tlv(a, tag.octet_string, body2);
    defer a.free(long2);
    try std.testing.expectEqual(@as(u8, 0x82), long2[1]);
    try std.testing.expectEqual(@as(u8, 0x01), long2[2]);
    try std.testing.expectEqual(@as(u8, 0x2C), long2[3]);
}

test "der: INTEGER 去前导零与补零" {
    const a = std.testing.allocator;

    const zero = try integerU64(a, 0);
    defer a.free(zero);
    try std.testing.expectEqualSlices(u8, &.{ 0x02, 0x01, 0x00 }, zero);

    const one = try integerU64(a, 1);
    defer a.free(one);
    try std.testing.expectEqualSlices(u8, &.{ 0x02, 0x01, 0x01 }, one);

    const high = try integerU64(a, 0x80);
    defer a.free(high);
    try std.testing.expectEqualSlices(u8, &.{ 0x02, 0x02, 0x00, 0x80 }, high);

    const with_zeros = try integer(a, &.{ 0x00, 0x00, 0x12, 0x34 });
    defer a.free(with_zeros);
    try std.testing.expectEqualSlices(u8, &.{ 0x02, 0x02, 0x12, 0x34 }, with_zeros);
}

test "der: time 用 UTCTime（2027-01-01T00:00:00Z）" {
    const a = std.testing.allocator;
    // 2027-01-01T00:00:00Z = 1798761600
    const t = try time(a, 1798761600);
    defer a.free(t);
    const expected = [_]u8{ 0x17, 0x0d } ++ "270101000000Z".*;
    try std.testing.expectEqualSlices(u8, &expected, t);
}

test "der: time 用 GeneralizedTime（2050 之后）" {
    const a = std.testing.allocator;
    // 2050-01-01T00:00:00Z = 2524608000
    const t = try time(a, 2524608000);
    defer a.free(t);
    const expected = [_]u8{ 0x18, 0x0f } ++ "20500101000000Z".*;
    try std.testing.expectEqualSlices(u8, &expected, t);
}

test "der: validate 接受合法 DER、拒绝越界与乱码" {
    try validate(&.{ 0x30, 0x03, 0x04, 0x01, 0x41 });
    try std.testing.expectError(error.InvalidDer, validate(&.{ 0x30, 0x05, 0x04, 0x01, 0x41 }));
    try std.testing.expectError(error.InvalidDer, validate("not a cert"));
    try std.testing.expectError(error.InvalidDer, validate(&.{}));
}

test "der: sequence / set / context 标签" {
    const a = std.testing.allocator;
    const inner = try oidTlv(a, &oid.common_name);
    defer a.free(inner);
    const s = try set(a, &.{inner});
    defer a.free(s);
    try std.testing.expectEqual(@as(u8, 0x31), s[0]);

    const ctx = try contextPrimitive(a, 2, "example.com");
    defer a.free(ctx);
    try std.testing.expectEqual(@as(u8, 0x82), ctx[0]);

    const c3 = try contextConstructed(a, 3, "");
    defer a.free(c3);
    try std.testing.expectEqualSlices(u8, &.{ 0xa3, 0x00 }, c3);
}
