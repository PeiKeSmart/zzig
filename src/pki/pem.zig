//! PEM 编解码（RFC 7468 的常见子集：CERTIFICATE / CERTIFICATE REQUEST / PRIVATE KEY）。
//!
//! 只做「找 -----BEGIN X----- … -----END X-----、去空白、base64 解码」，不解析内容。

const std = @import("std");

fn trimWs(a: std.mem.Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    for (s) |ch| switch (ch) {
        ' ', '\t', '\r', '\n' => {},
        else => try out.append(a, ch),
    };
    return out.toOwnedSlice(a);
}

/// 取第一个匹配的 PEM 块，返回 DER 字节；没有匹配返回 `null`。
pub fn decodeFirst(a: std.mem.Allocator, label: []const u8, text: []const u8) !?[]u8 {
    const begin = try std.fmt.allocPrint(a, "-----BEGIN {s}-----", .{label});
    defer a.free(begin);
    const end_marker = try std.fmt.allocPrint(a, "-----END {s}-----", .{label});
    defer a.free(end_marker);

    const b = std.mem.indexOf(u8, text, begin) orelse return null;
    const after = b + begin.len;
    const e = std.mem.indexOfPos(u8, text, after, end_marker) orelse return error.PemMissingFooter;
    const b64 = try trimWs(a, text[after..e]);
    defer a.free(b64);
    return try base64DecodeAlloc(a, b64);
}

/// 取全部匹配的 PEM 块（证书链用）。
pub fn decodeAll(a: std.mem.Allocator, label: []const u8, text: []const u8) ![][]u8 {
    const begin = try std.fmt.allocPrint(a, "-----BEGIN {s}-----", .{label});
    defer a.free(begin);
    const end_marker = try std.fmt.allocPrint(a, "-----END {s}-----", .{label});
    defer a.free(end_marker);

    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |it| a.free(it);
        out.deinit(a);
    }

    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, text, pos, begin)) |b| {
        const after = b + begin.len;
        const e = std.mem.indexOfPos(u8, text, after, end_marker) orelse return error.PemMissingFooter;
        const b64 = try trimWs(a, text[after..e]);
        defer a.free(b64);
        try out.append(a, try base64DecodeAlloc(a, b64));
        pos = e + end_marker.len;
    }
    return out.toOwnedSlice(a);
}

fn base64DecodeAlloc(a: std.mem.Allocator, b64_in: []const u8) ![]u8 {
    // 容错：缺 `=` 补齐到 4 的倍数（部分工具链生成的 PEM 会省掉填充）
    var tmp: ?[]u8 = null;
    defer if (tmp) |t| a.free(t);
    var b64: []const u8 = b64_in;
    if (b64.len % 4 != 0) {
        const pad = 4 - (b64.len % 4);
        const t = try a.alloc(u8, b64.len + pad);
        @memcpy(t[0..b64.len], b64);
        @memset(t[b64.len..], '=');
        tmp = t;
        b64 = t;
    }

    const dec = std.base64.standard.Decoder;
    const n = try dec.calcSizeForSlice(b64);
    const out = try a.alloc(u8, n);
    errdefer a.free(out);
    try dec.decode(out, b64);
    return out;
}

/// 编码成 PEM（每行 64 字符，`\n` 换行）。
pub fn encodeAlloc(a: std.mem.Allocator, label: []const u8, der: []const u8) ![]u8 {
    const enc = std.base64.standard.Encoder;
    const b64 = try a.alloc(u8, enc.calcSize(der.len));
    defer a.free(b64);
    const text = enc.encode(b64, der);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.appendSlice(a, "-----BEGIN ");
    try out.appendSlice(a, label);
    try out.appendSlice(a, "-----\n");
    var i: usize = 0;
    while (i < text.len) : (i += 64) {
        const take = @min(@as(usize, 64), text.len - i);
        try out.appendSlice(a, text[i..][0..take]);
        try out.append(a, '\n');
    }
    try out.appendSlice(a, "-----END ");
    try out.appendSlice(a, label);
    try out.appendSlice(a, "-----\n");
    return out.toOwnedSlice(a);
}

test "pem: cert 块解码（忽略 CRLF 与空白）" {
    const a = std.testing.allocator;
    const text =
        "junk before\r\n" ++
        "-----BEGIN CERTIFICATE-----\r\n" ++
        "aGVs\r\nbG8=\r\n" ++
        "-----END CERTIFICATE-----\r\n" ++
        "after";
    const der = (try decodeFirst(a, "CERTIFICATE", text)) orelse return error.TestExpectedEqual;
    defer a.free(der);
    try std.testing.expectEqualStrings("hello", der);
}

test "pem: 无匹配返回 null；缺尾返回错误" {
    const a = std.testing.allocator;
    try std.testing.expect((try decodeFirst(a, "CERTIFICATE", "nothing here")) == null);
    try std.testing.expectError(error.PemMissingFooter, decodeFirst(a, "CERTIFICATE", "-----BEGIN CERTIFICATE-----\naGk=\n"));
}

test "pem: 多段链解码" {
    const a = std.testing.allocator;
    const text =
        "-----BEGIN CERTIFICATE-----\naGk=\n-----END CERTIFICATE-----\n" ++
        "-----BEGIN CERTIFICATE-----\naGVsbG8=\n-----END CERTIFICATE-----\n";
    const blocks = try decodeAll(a, "CERTIFICATE", text);
    defer {
        for (blocks) |b| a.free(b);
        a.free(blocks);
    }
    try std.testing.expectEqual(@as(usize, 2), blocks.len);
    try std.testing.expectEqualStrings("hi", blocks[0]);
    try std.testing.expectEqualStrings("hello", blocks[1]);
}

test "pem: 编码后解码往返" {
    const a = std.testing.allocator;
    const der = [_]u8{ 0x30, 0x82, 0x01, 0x0a, 0x00, 0xff, 0xee };
    const text = try encodeAlloc(a, "CERTIFICATE REQUEST", &der);
    defer a.free(text);
    try std.testing.expect(std.mem.startsWith(u8, text, "-----BEGIN CERTIFICATE REQUEST-----\n"));
    const back = (try decodeFirst(a, "CERTIFICATE REQUEST", text)) orelse return error.TestExpectedEqual;
    defer a.free(back);
    try std.testing.expectEqualSlices(u8, &der, back);
}
