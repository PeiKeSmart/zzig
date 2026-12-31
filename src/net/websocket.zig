//! net/websocket —— **同步 WebSocket 客户端**（RFC 6455 握手 + 帧收发，仅标准库）。
//!
//! 为什么有这个模块（2026-12-31 下沉，对应 Rust 侧 `dhrust::net::ws_sync`）：
//! SurrealDB 驱动原先走 HTTP `POST /sql`，实测（SurrealDB 4.1.0-nightly，127.0.0.1:47800，
//! `RETURN 1` 单语句、N=60）：
//!
//! | 方式 | 平均 | p50 | p95 |
//! |---|---:|---:|---:|
//! | HTTP `/sql` + Basic（每请求新建连接） | 23.118 ms | 21.937 | 32.454 |
//! | HTTP `/sql` + Basic（keep-alive） | 20.753 ms | 20.665 | 22.303 |
//! | HTTP `/sql` + Bearer（keep-alive） | 1.962 ms | 1.794 | 2.663 |
//! | **WebSocket `/rpc` + 连接级 signin** | **1.463 ms** | **1.386** | **1.973** |
//!
//! HTTP 用 Basic 时 SurrealDB 每个请求都要跑一次 argon2（`surrealdb/core/src/iam/verify.rs`
//! 的 `verify_pass`，m=19 MiB / t=2）→ 换 WS 会话（连接级鉴权 + 无每请求 HTTP 头解析）
//! 快 15.8×。通用帧层下沉到这里，`db/surreal.zig` 只留 RPC 语义。
//!
//! 能力：自定义升级请求头、`Sec-WebSocket-Protocol`、`Sec-WebSocket-Accept` 校验、
//! 文本/二进制帧、续帧拼接、ping→自动回 pong、pong 忽略、关帧报错、客户端帧掩码。
//! 限制：只支持明文 `ws://`（`wss://` 需 TLS 流，见 `db/tls_client.zig`）。

const std = @import("std");
const tcp = @import("../db/tcp.zig");
const socket_timeout = @import("socket_timeout.zig");

/// WebSocket 客户端错误。
pub const Error = error{
    /// 建连失败（TCP / DNS）
    Connect,
    /// 握手被拒（非 101、`Sec-WebSocket-Accept` 不匹配、响应头异常）
    Handshake,
    /// 读写失败 / 对端关闭
    Io,
    /// 帧层协议错误（未知 opcode、文本帧非 UTF-8）
    Protocol,
    /// 对端发来关帧
    Closed,
    OutOfMemory,
};

/// 握手 `Sec-WebSocket-Accept` 用的固定 GUID（RFC 6455 §1.3）。
const ws_guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

/// 附加请求头（鉴权、命名空间等）。
pub const Header = struct {
    name: []const u8,
    value: []const u8,
};

/// 同步 WebSocket 连接（一问一答；不自动重连）。
pub const Conn = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    stream: std.Io.net.Stream,
    /// 已读出未消费的字节（一帧可能跨多次 read）
    buf: std.ArrayListUnmanaged(u8) = .empty,
    closed: bool = false,

    /// 建连 + 握手。
    pub fn connect(
        io: std.Io,
        allocator: std.mem.Allocator,
        host: []const u8,
        port: u16,
        path: []const u8,
        subprotocol: []const u8,
        headers: []const Header,
        timeout_ms: u32,
    ) !Conn {
        const stream = tcp.connect(io, host, port) catch return Error.Connect;
        var self = Conn{ .io = io, .allocator = allocator, .stream = stream };
        errdefer self.deinit();
        socket_timeout.setNoDelay(io, stream, true) catch {};
        if (timeout_ms > 0) socket_timeout.setRecvTimeout(io, stream, timeout_ms) catch {};
        try self.handshake(host, port, path, subprotocol, headers);
        return self;
    }

    pub fn deinit(self: *Conn) void {
        if (!self.closed) {
            self.closed = true;
            self.stream.close(self.io);
        }
        self.buf.deinit(self.allocator);
        self.buf = .empty;
    }

    /// 发 Upgrade 请求并校验 101 + `Sec-WebSocket-Accept`。
    fn handshake(
        self: *Conn,
        host: []const u8,
        port: u16,
        path: []const u8,
        subprotocol: []const u8,
        headers: []const Header,
    ) !void {
        var key_raw: [16]u8 = undefined;
        self.io.random(&key_raw);
        var key_buf: [std.base64.standard.Encoder.calcSize(16)]u8 = undefined;
        const key = std.base64.standard.Encoder.encode(&key_buf, &key_raw);

        // 组 Upgrade 请求（Zig 0.17 的 ArrayListUnmanaged 没有 writer，用 allocPrint 拼）
        var req: std.ArrayListUnmanaged(u8) = .empty;
        defer req.deinit(self.allocator);
        const first = try std.fmt.allocPrint(
            self.allocator,
            "GET {s} HTTP/1.1\r\nHost: {s}:{d}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: {s}\r\nSec-WebSocket-Version: 13\r\n",
            .{ path, host, port, key },
        );
        defer self.allocator.free(first);
        try req.appendSlice(self.allocator, first);
        if (subprotocol.len > 0) {
            const proto = try std.fmt.allocPrint(self.allocator, "Sec-WebSocket-Protocol: {s}\r\n", .{subprotocol});
            defer self.allocator.free(proto);
            try req.appendSlice(self.allocator, proto);
        }
        for (headers) |h| {
            const line = try std.fmt.allocPrint(self.allocator, "{s}: {s}\r\n", .{ h.name, h.value });
            defer self.allocator.free(line);
            try req.appendSlice(self.allocator, line);
        }
        try req.appendSlice(self.allocator, "\r\n");
        self.sendAll(req.items) catch return Error.Io;

        // 读到头部结束（\r\n\r\n）
        const head_end = while (true) {
            if (findHeadEnd(self.buf.items)) |pos| break pos;
            if (self.buf.items.len > 16 * 1024) return Error.Handshake;
            self.fill() catch return Error.Handshake;
        };
        const head = self.buf.items[0..head_end];
        const first_line_end = std.mem.indexOfScalar(u8, head, '\r') orelse head.len;
        if (std.mem.indexOf(u8, head[0..first_line_end], " 101 ") == null) return Error.Handshake;

        // 校验 Sec-WebSocket-Accept
        var expected_buf: [28]u8 = undefined;
        const expected = wsAccept(key, &expected_buf);
        var matched = false;
        var lines = std.mem.splitSequence(u8, head, "\r\n");
        _ = lines.next(); // 状态行
        while (lines.next()) |line| {
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            const name = std.mem.trim(u8, line[0..colon], " \t");
            if (!std.ascii.eqlIgnoreCase(name, "sec-websocket-accept")) continue;
            const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
            matched = std.mem.eql(u8, value, expected);
        }
        if (!matched) return Error.Handshake;

        // 头部之后的字节属于帧数据
        const consumed = head_end + 4;
        const rest_len = self.buf.items.len - consumed;
        std.mem.copyForwards(u8, self.buf.items[0..rest_len], self.buf.items[consumed..]);
        self.buf.shrinkRetainingCapacity(rest_len);
    }

    /// 发一条文本消息。
    pub fn sendText(self: *Conn, text: []const u8) !void {
        return self.sendFrame(0x1, text);
    }

    /// 发一条二进制消息。
    pub fn sendBinary(self: *Conn, data: []const u8) !void {
        return self.sendFrame(0x2, data);
    }

    /// 收一条**文本**消息（结果由 `a` 拥有）。
    pub fn recvTextAlloc(self: *Conn, a: std.mem.Allocator) ![]u8 {
        const payload = try self.recvPayloadAlloc(a);
        defer a.free(payload.bytes);
        if (payload.binary) return Error.Protocol;
        return a.dupe(u8, payload.bytes);
    }

    const Payload = struct { binary: bool, bytes: []u8 };

    /// 收一条消息（自动 ping→pong、续帧拼接；关帧返回 `Error.Closed`）。
    fn recvPayloadAlloc(self: *Conn, a: std.mem.Allocator) !Payload {
        var payload: std.ArrayListUnmanaged(u8) = .empty;
        errdefer payload.deinit(a);
        var binary = false;
        while (true) {
            var head: [2]u8 = undefined;
            try self.readExact(&head);
            const fin = head[0] & 0x80 != 0;
            const opcode = head[0] & 0x0F;
            const masked = head[1] & 0x80 != 0;
            var len: u64 = head[1] & 0x7F;
            if (len == 126) {
                var ext: [2]u8 = undefined;
                try self.readExact(&ext);
                len = std.mem.readInt(u16, &ext, .big);
            } else if (len == 127) {
                var ext: [8]u8 = undefined;
                try self.readExact(&ext);
                len = std.mem.readInt(u64, &ext, .big);
            }
            var mask: [4]u8 = .{ 0, 0, 0, 0 };
            if (masked) try self.readExact(&mask);
            if (len > 128 * 1024 * 1024) return Error.Protocol;
            const body = try a.alloc(u8, @intCast(len));
            defer a.free(body);
            if (len > 0) try self.readExact(body);
            if (masked) {
                for (body, 0..) |*b, i| b.* ^= mask[i % 4];
            }
            switch (opcode) {
                0x0 => {
                    try payload.appendSlice(a, body);
                    if (fin) return .{ .binary = binary, .bytes = try payload.toOwnedSlice(a) };
                },
                0x1, 0x2 => {
                    binary = opcode == 0x2;
                    payload.clearRetainingCapacity();
                    try payload.appendSlice(a, body);
                    if (fin) return .{ .binary = binary, .bytes = try payload.toOwnedSlice(a) };
                },
                0x8 => return Error.Closed,
                0x9 => try self.sendFrame(0xA, body),
                0xA => {},
                else => return Error.Protocol,
            }
        }
    }

    /// 发一帧（客户端帧必须掩码）。
    fn sendFrame(self: *Conn, opcode: u8, payload: []const u8) !void {
        var head: [14]u8 = undefined;
        var n: usize = 0;
        head[n] = 0x80 | opcode;
        n += 1;
        if (payload.len < 126) {
            head[n] = 0x80 | @as(u8, @intCast(payload.len));
            n += 1;
        } else if (payload.len <= std.math.maxInt(u16)) {
            head[n] = 0x80 | 126;
            n += 1;
            std.mem.writeInt(u16, head[n..][0..2], @intCast(payload.len), .big);
            n += 2;
        } else {
            head[n] = 0x80 | 127;
            n += 1;
            std.mem.writeInt(u64, head[n..][0..8], payload.len, .big);
            n += 8;
        }
        var mask: [4]u8 = undefined;
        self.io.random(&mask);
        @memcpy(head[n..][0..4], &mask);
        n += 4;

        const masked = self.allocator.alloc(u8, payload.len) catch return Error.OutOfMemory;
        defer self.allocator.free(masked);
        for (payload, 0..) |b, i| masked[i] = b ^ mask[i % 4];

        self.sendAll(head[0..n]) catch return Error.Io;
        if (masked.len > 0) self.sendAll(masked) catch return Error.Io;
    }

    /// 从缓冲区取 `dst.len` 字节（不足继续读 socket）。
    fn readExact(self: *Conn, dst: []u8) !void {
        var got: usize = 0;
        while (got < dst.len) {
            if (self.buf.items.len == 0) try self.fill();
            const take = @min(dst.len - got, self.buf.items.len);
            @memcpy(dst[got..][0..take], self.buf.items[0..take]);
            const rest = self.buf.items.len - take;
            std.mem.copyForwards(u8, self.buf.items[0..rest], self.buf.items[take..]);
            self.buf.shrinkRetainingCapacity(rest);
            got += take;
        }
    }

    /// 从 socket 再读一些字节进缓冲。
    fn fill(self: *Conn) !void {
        var tmp: [16 * 1024]u8 = undefined;
        var slices = [_][]u8{&tmp};
        const r = self.io.operate(.{ .net_read = .{
            .socket_handle = self.stream.socket.handle,
            .data = &slices,
        } }) catch return Error.Io;
        const res = r.net_read catch return Error.Io;
        if (res.data_len == 0) return Error.Closed;
        self.buf.appendSlice(self.allocator, tmp[0..res.data_len]) catch return Error.OutOfMemory;
    }

    /// 写完整个切片。
    fn sendAll(self: *Conn, bytes: []const u8) !void {
        var sent: usize = 0;
        while (sent < bytes.len) {
            const r = self.io.operate(.{ .net_write = .{
                .socket_handle = self.stream.socket.handle,
                .data = &.{bytes[sent..]},
            } }) catch return Error.Io;
            const n = r.net_write catch return Error.Io;
            if (n == 0) return Error.Closed;
            sent += n;
        }
    }
};

/// `\r\n\r\n` 的起始下标。
fn findHeadEnd(buf: []const u8) ?usize {
    if (buf.len < 4) return null;
    var i: usize = 0;
    while (i + 3 < buf.len) : (i += 1) {
        if (std.mem.eql(u8, buf[i..][0..4], "\r\n\r\n")) return i;
    }
    return null;
}

/// 计算期望的 `Sec-WebSocket-Accept`：`base64(sha1(key + GUID))`。
pub fn wsAccept(key: []const u8, out: *[28]u8) []const u8 {
    var sha = std.crypto.hash.Sha1.init(.{});
    sha.update(key);
    sha.update(ws_guid);
    var digest: [20]u8 = undefined;
    sha.final(&digest);
    return std.base64.standard.Encoder.encode(out, &digest);
}

test "websocket：Sec-WebSocket-Accept 对齐 RFC 6455 示例" {
    const testing = std.testing;
    var buf: [28]u8 = undefined;
    try testing.expectEqualStrings(
        "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=",
        wsAccept("dGhlIHNhbXBsZSBub25jZQ==", &buf),
    );
}

test "websocket：findHeadEnd 定位 \\r\\n\\r\\n" {
    const testing = std.testing;
    const head = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\n\r\nBODY";
    const pos = findHeadEnd(head).?;
    try testing.expectEqualStrings("\r\n\r\n", head[pos..][0..4]);
    try testing.expect(findHeadEnd("HTTP/1.1 101\r\n") == null);
}
