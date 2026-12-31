//! 长度前缀帧（`[u32 len][payload...]`，小端）的长连接读写件。
//!
//! 为什么进公共库：多个项目的 TCP 长连接都自己写一遍「读 4 字节长度 → 读负载 →
//! 写长度 → 写负载」（zgrpc / ZRedis client / ZigRouter tunnel 都有类似代码），
//! 读缓冲、粘包、长度上限、EOF 判定口径不一。这里收口成一份：
//! - `Conn` 持读 / 写缓冲，同一连接多帧不丢粘包数据
//! - 一帧 = 单个 payload（语义由调用方定，例如首字节当类型）
//! - 超长帧返回 `error.FrameTooLarge`，对端正常关闭返回 null

const std = @import("std");

pub const default_max_payload: usize = 64 * 1024 * 1024;

pub const Conn = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    max_payload: usize,
    reader: std.Io.net.Stream.Reader,
    writer: std.Io.net.Stream.Writer,
    rbuf: [16 * 1024]u8,
    wbuf: [16 * 1024]u8,

    /// 初始化（`Conn` 必须已稳定在最终地址上，例如堆分配，不能栈上拷贝）
    pub fn init(
        self: *Conn,
        gpa: std.mem.Allocator,
        io: std.Io,
        stream: std.Io.net.Stream,
        max_payload: usize,
    ) void {
        self.gpa = gpa;
        self.io = io;
        self.max_payload = if (max_payload == 0) default_max_payload else max_payload;
        self.reader = stream.reader(io, &self.rbuf);
        self.writer = stream.writer(io, &self.wbuf);
    }

    /// 读一帧负载（调用方负责 `gpa.free`）；对端正常关闭返回 null
    pub fn readFrame(self: *Conn) !?[]u8 {
        var hdr: [4]u8 = undefined;
        const n = try self.reader.interface.readSliceShort(&hdr);
        if (n == 0) return null; // 对端关闭
        if (n < hdr.len) try self.reader.interface.readSliceAll(hdr[n..]);

        const payload_len = std.mem.readInt(u32, &hdr, .little);
        if (payload_len > self.max_payload) return error.FrameTooLarge;

        const payload = try self.gpa.alloc(u8, payload_len);
        errdefer self.gpa.free(payload);
        if (payload_len > 0) try self.reader.interface.readSliceAll(payload);
        return payload;
    }

    /// 写一帧：`[u32 总长][parts...]`（各段依次拼接，只 flush 一次）
    pub fn writeFrame(self: *Conn, parts: []const []const u8) !void {
        var total: usize = 0;
        for (parts) |p| total += p.len;
        if (total > self.max_payload) return error.FrameTooLarge;

        var hdr: [4]u8 = undefined;
        std.mem.writeInt(u32, &hdr, @intCast(total), .little);
        try self.writer.interface.writeAll(&hdr);
        for (parts) |p| {
            if (p.len > 0) try self.writer.interface.writeAll(p);
        }
        try self.writer.interface.flush();
    }
};

test "net.framing：回环连接上多段写 → 一帧读回" {
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const port = server.socket.address.getPort();

    const Ctx = struct {
        srv: *std.Io.net.Server,
        io: std.Io,
        gpa: std.mem.Allocator,

        fn run(ctx: *@This()) void {
            const s = ctx.srv.accept(ctx.io) catch return;
            defer s.close(ctx.io);
            const c = ctx.gpa.create(Conn) catch return;
            defer ctx.gpa.destroy(c);
            c.init(ctx.gpa, ctx.io, s, 0);

            const got = (c.readFrame() catch return) orelse return;
            defer ctx.gpa.free(got);
            c.writeFrame(&.{ got, "!" }) catch return;
        }
    };
    var ctx = Ctx{ .srv = &server, .io = io, .gpa = gpa };
    const t = try std.Thread.spawn(.{}, Ctx.run, .{&ctx});
    defer t.join();

    const caddr = try std.Io.net.IpAddress.parse("127.0.0.1", port);
    const stream = try caddr.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    const conn = try gpa.create(Conn);
    defer gpa.destroy(conn);
    conn.init(gpa, io, stream, 0);

    try conn.writeFrame(&.{ "a", "bc" });
    const reply = (try conn.readFrame()) orelse return error.NoReply;
    defer gpa.free(reply);
    try std.testing.expectEqualStrings("abc!", reply);
}
