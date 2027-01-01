//! `pki.acme.Transport` 的**生产实现**：`std.http.Client` + TLS，并且**能读响应头**。
//!
//! 为什么不用 `zzig.Http.fetchBytes`：它只回 `{ status, body }`，拿不到 ACME 必需的
//! `Replay-Nonce` 与 `Location` 两个响应头。这里用 `client.request` + `receiveHead` +
//! `iterateHeaders` 自己读头。
//!
//! 约束：
//! - 不开压缩（`accept_encoding = .omit`）：ACME 报文很小，省掉解压分支；
//! - 不自动跟随重定向（`redirect_behavior = .unhandled`）：ACME 的 URL 都是精确的；
//! - 响应体有上限（默认 1 MiB），超了报 `error.AcmeResponseTooLarge`，不无限吃内存；
//! - 不设超时（Zig 0.17 的 `HostName.connect` 没有统一 deadline）——超时由调用方的并发/定时器层控制。
//!
//! ★ 单测口径（实测 2027-01-01）：**进程内起本机回环服务端 + `std.http.Client` 打过去会挂死**
//!   （Windows + Zig 0.17.1；服务端 accept 后读不到字节，换 `std.testing.io` / 独立 `Threaded` /
//!    共用 `Threaded` 三种组合都一样；同一套服务端 + 裸 socket 客户端则是通的 —— 同 `zzig` 自己的
//!    `http/server.zig` 测试写法）。所以这里只做「构造 + 句柄」的静态校验，
//!    **真正的 HTTP 往返要接真实 ACME 端点验证**（命令与预期写进 `docs/pki_acme.md`）。

const std = @import("std");
const acme = @import("acme.zig");

pub const Options = struct {
    user_agent: []const u8 = "zzig.pki/1.0 (ACME client)",
    max_body_bytes: usize = 1024 * 1024,
};

pub const HttpTransport = struct {
    client: std.http.Client,
    opts: Options,

    /// `io` 用当前线程/运行时的 io；`backing` 是 `http.Client` 内部连接池等用的分配器。
    pub fn init(io: std.Io, backing: std.mem.Allocator, opts: Options) HttpTransport {
        return .{ .client = .{ .allocator = backing, .io = io }, .opts = opts };
    }

    pub fn deinit(self: *HttpTransport) void {
        self.client.deinit();
        self.* = undefined;
    }

    /// 交给 `pki.acme.Client.init(backing, t.transport(), …)` 的传输句柄。
    pub fn transport(self: *HttpTransport) acme.Transport {
        return .{ .ctx = self, .call = call };
    }

    fn call(ctx: *anyopaque, a: std.mem.Allocator, req: acme.Request) anyerror!acme.Response {
        const self: *HttpTransport = @ptrCast(@alignCast(ctx));

        const uri = try std.Uri.parse(req.url);
        const method: std.http.Method = switch (req.method) {
            .GET => .GET,
            .HEAD => .HEAD,
            .POST => .POST,
        };

        var r = try self.client.request(method, uri, .{
            .redirect_behavior = .unhandled,
            .headers = .{
                .user_agent = .{ .override = self.opts.user_agent },
                .content_type = if (req.content_type) |ct| .{ .override = ct } else .default,
                .accept_encoding = .omit,
            },
        });
        defer r.deinit();

        if (req.body) |payload| {
            r.transfer_encoding = .{ .content_length = payload.len };
            var body = try r.sendBodyUnflushed(&.{});
            try body.writer.writeAll(payload);
            try body.end();
            try r.connection.?.flush();
        } else {
            try r.sendBodiless();
        }

        var redirect_buf: [8 * 1024]u8 = undefined;
        var resp = try r.receiveHead(&redirect_buf);

        var headers: std.ArrayList(acme.Header) = .empty;
        errdefer {
            for (headers.items) |h| {
                a.free(h.name);
                a.free(h.value);
            }
            headers.deinit(a);
        }
        var it = resp.head.iterateHeaders();
        while (it.next()) |h| {
            try headers.append(a, .{
                .name = try a.dupe(u8, h.name),
                .value = try a.dupe(u8, h.value),
            });
        }

        var transfer_buf: [64]u8 = undefined;
        const reader = resp.reader(&transfer_buf);
        const body_bytes = reader.allocRemaining(a, .limited(self.opts.max_body_bytes)) catch |e| switch (e) {
            error.StreamTooLong => return error.AcmeResponseTooLarge,
            else => return e,
        };
        errdefer a.free(body_bytes);

        return .{
            .status = @intFromEnum(resp.head.status),
            .body = body_bytes,
            .headers = try headers.toOwnedSlice(a),
        };
    }
};

test "pki.http_transport: 能构造并交出 Transport 句柄（不做网络 I/O）" {
    var t = HttpTransport.init(std.testing.io, std.testing.allocator, .{});
    defer t.deinit();
    const tr = t.transport();
    try std.testing.expect(tr.ctx == @as(*anyopaque, &t));
    try std.testing.expectEqual(@as(usize, 1024 * 1024), t.opts.max_body_bytes);
}
