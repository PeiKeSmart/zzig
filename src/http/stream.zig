//! HTTP 流式响应（HTTP/1.1 chunked）：SSE 等长连接响应的最小跨层契约。
//!
//! `router.Response.stream` 非空时，服务端忽略 `body`/`file`，写完响应头后
//! 以 chunked 分块逐段调用 `write`；回调返回（或写失败）即发送结束块并关闭连接。
//! 回调里 `sink.writeAll()` 每次立即 flush，避免事件被缓冲拖住。

const std = @import("std");

pub const Sink = struct {
    ctx: *anyopaque,
    writeFn: *const fn (ctx: *anyopaque, bytes: []const u8) anyerror!void,

    pub fn writeAll(self: *Sink, bytes: []const u8) anyerror!void {
        return self.writeFn(self.ctx, bytes);
    }
};

pub const Body = struct {
    ctx: ?*anyopaque = null,
    write: *const fn (ctx: ?*anyopaque, sink: *Sink) anyerror!void,
};
