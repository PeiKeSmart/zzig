//! 明文 HTTP/1.1 **客户端侧**的基础件（纯 `std`，不含 TLS、不含 h2）：
//! 连接池 + 响应头解析 + 三种定界读正文（Content-Length / chunked / EOF）+ chunked 增量解码。
//!
//! 为什么下沉到这里（§45 的重复）：
//! - `Pek.CDN` 回源（`origin.zig`）一份：keep-alive 池 + 定界读 + `ChunkedDecoder` 状态机；
//! - `Pek.CDN` 的 HTTP/2 网关上游（`h2_front.zig`）又写了一份：读缓冲 + chunked 解析 + 还池判定；
//! - `zzig.pki.http_transport` 里还有半份（响应定界 / 完整性判定，但 `Connection: close`）。
//! 所以把「**池 + 读缓冲 + 头解析 + chunked 状态机 + 能还池的判定**」这五件放公共库，
//! 消费方各自只留业务（拼请求、挑头、写缓存、h2 帧转写）。
//!
//! 口径（都是踩过的坑）：
//! - keep-alive 连接**只有**同时满足三条才能还池：① 响应头没说要关（`Connection: close`）；
//!   ② 正文按 Content-Length / chunked 完整读完（EOF 定界的不行，对端已经关了）；
//!   ③ 读缓冲里**没有多余字节**（多出来 = 协议错位，不能给下一个请求用）。
//!   判定直接用 [`reusable`]。
//! - 池里的连接可能已被对端空闲超时关掉 → **调用方要能容忍**：写请求 / 读响应头失败就
//!   `discard()` 丢掉它，再现开一条重试一次（见 `Pek.CDN/src/h2_front.zig`、`origin.openStream`）。
//! - 计数（`reused` / `created` / `discarded` / `returned`）是**原子累计**，给 `/__pekcdn/status`
//!   这类观测口用；`reused` 只表示「从池里借到」，不代表能用（可能随即 `discarded`）。
//! - 锁用 `std.Io.Mutex`（`lockUncancelable(io)` / `unlock(io)`）。

const std = @import("std");

// ───────────────────────── 读缓冲 + 响应头 ─────────────────────────

/// 一条已连上的明文连接 + 读缓冲。
///
/// `readHead()` 之后正文可能已经有一部分落在缓冲里（`avail()`），
/// 正文用 [`chunkSome`] 取（**会推进 `pos`**，返回的切片只在下次读之前有效）。
pub const Reader = struct {
    io: std.Io,
    stream: std.Io.net.Stream,
    buf: [16 * 1024]u8 = undefined,
    pos: usize = 0,
    len: usize = 0,

    pub fn init(io: std.Io, stream: std.Io.net.Stream) Reader {
        return .{ .io = io, .stream = stream };
    }

    /// 缓冲里还没被取走的字节
    pub fn avail(self: *const Reader) []const u8 {
        return self.buf[self.pos..self.len];
    }

    fn compact(self: *Reader) void {
        if (self.pos == 0) return;
        const remain = self.len - self.pos;
        if (remain > 0) std.mem.copyForwards(u8, self.buf[0..remain], self.buf[self.pos..self.len]);
        self.pos = 0;
        self.len = remain;
    }

    /// 再读一段进缓冲；返回 false = 对端关了 / 读失败（`avail()` 里原有的字节仍然可用）
    fn more(self: *Reader) bool {
        self.compact();
        if (self.len == self.buf.len) return false;
        var slices: [1][]u8 = .{self.buf[self.len..]};
        const n = self.stream.read(self.io, &slices) catch return false;
        if (n == 0) return false;
        self.len += n;
        return true;
    }

    /// 读整段响应头（到 `\r\n\r\n` 为止，含它）；正文仍留在缓冲里给后面的读
    pub fn readHead(self: *Reader, a: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
        while (true) {
            const have = self.avail();
            if (std.mem.indexOf(u8, have, "\r\n\r\n")) |i| {
                try out.appendSlice(a, have[0 .. i + 4]);
                self.pos += i + 4;
                return;
            }
            // 没找到：留下最后 3 字节（分隔符可能被切断），其余搬进 head，再去读
            const keep = @min(have.len, 3);
            const move = have.len - keep;
            if (move > 0) {
                try out.appendSlice(a, have[0..move]);
                self.pos += move;
            }
            if (out.items.len > 64 * 1024) return error.HeadTooBig;
            if (!self.more()) return error.Closed;
        }
    }

    /// 最多取 `want` 字节（返回缓冲里的切片，不跨读缓冲边界）——**同时推进 `pos`**
    pub fn chunkSome(self: *Reader, want: usize) ![]const u8 {
        if (self.avail().len == 0 and !self.more()) return error.Closed;
        const have = self.avail();
        const n = @min(have.len, want);
        self.pos += n;
        return have[0..n];
    }
};

/// 响应头的关键字段（其余头由消费方自己扫 `head_bytes[head.first_line_len + 2 ..]`）
pub const Head = struct {
    status: u16,
    /// 状态行里的原因短语（**切片进传入的 `head_bytes`**，别让它先死）
    status_txt: []const u8,
    content_length: ?u64 = null,
    chunked: bool = false,
    /// 响应头带 `Connection: close`（上游不打算复用这条连接）
    close: bool = false,
    /// 状态行长度（不含 CRLF）
    first_line_len: usize = 0,
};

pub const HeadError = error{ BadStatusLine, BadStatus };

/// 解析响应头（`HTTP/1.1 200 OK\r\n<headers>\r\n\r\n`，末尾空行可有可无）
pub fn parseHead(head_bytes: []const u8) HeadError!Head {
    const first_end = std.mem.indexOf(u8, head_bytes, "\r\n") orelse head_bytes.len;
    var sp = std.mem.splitScalar(u8, head_bytes[0..first_end], ' ');
    _ = sp.next() orelse return error.BadStatusLine; // HTTP/1.1
    const status_txt = sp.next() orelse return error.BadStatusLine;
    const status = std.fmt.parseInt(u16, status_txt, 10) catch return error.BadStatus;

    var out = Head{ .status = status, .status_txt = status_txt, .first_line_len = first_end };
    const rest_start = if (first_end + 2 <= head_bytes.len) first_end + 2 else head_bytes.len;
    var it = std.mem.splitSequence(u8, head_bytes[rest_start..], "\r\n");
    while (it.next()) |line| {
        if (line.len == 0) continue;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        const val = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (std.ascii.eqlIgnoreCase(name, "content-length")) {
            out.content_length = std.fmt.parseInt(u64, val, 10) catch null;
        } else if (std.ascii.eqlIgnoreCase(name, "transfer-encoding")) {
            if (containsIgnoreCase(val, "chunked")) out.chunked = true;
        } else if (std.ascii.eqlIgnoreCase(name, "connection")) {
            if (containsIgnoreCase(val, "close")) out.close = true;
        }
    }
    return out;
}

/// 这条连接能不能还池：响应头没说要关 + 正文已按协议定界读完 + 读缓冲里没多余字节
pub fn reusable(r: *const Reader, head_keep_alive: bool, delimited: bool) bool {
    return head_keep_alive and delimited and r.avail().len == 0;
}

fn containsIgnoreCase(hay: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (hay.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= hay.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(hay[i .. i + needle.len], needle)) return true;
    }
    return false;
}

// ───────────────────────── chunked 解码 ─────────────────────────

/// `Transfer-Encoding: chunked` 的**增量**解码器（状态机；喂多少解多少，不要求整段在内存里）
///
/// 状态：`size_line`（`<hex>[;ext]\r\n`）→ `data`（正文 N 字节）→ `data_crlf`（`\r\n`）
/// → 回到 `size_line`；长度为 0 的块后面是 `trailers`（若干行 + 空行）→ `done`。
pub const ChunkedDecoder = struct {
    pub const Error = error{ InvalidChunked, LineTooLong };

    state: State = .size_line,
    remaining: u64 = 0,
    /// 已解出的明文字节数
    total: u64 = 0,
    done: bool = false,
    line_buf: [96]u8 = undefined,
    line_len: usize = 0,

    const State = enum { size_line, data, data_crlf, trailers, done };

    /// 喂一段原始字节，解出的明文追加进 `out`；返回**消费了多少字节**（`done` 之后不再消费）
    ///
    /// 消费不完（`done` 之后还有剩）说明对端在终止块后多写了东西 → 调用方**不要**还池。
    pub fn feed(
        self: *ChunkedDecoder,
        in: []const u8,
        out: *std.ArrayList(u8),
        alloc: std.mem.Allocator,
    ) (Error || std.mem.Allocator.Error)!usize {
        return self.feedInner(in, out, alloc);
    }

    /// 只推进状态机、**不收集明文**（给「chunked 是否收全 / 格式对不对」这类判定用，不需要分配器）
    pub fn feedSkip(self: *ChunkedDecoder, in: []const u8) Error!usize {
        return self.feedInner(in, null, std.heap.page_allocator) catch |e| switch (e) {
            error.OutOfMemory => unreachable, // 没有 out 就不会分配
            else => |x| return x,
        };
    }

    fn feedInner(
        self: *ChunkedDecoder,
        in: []const u8,
        out: ?*std.ArrayList(u8),
        alloc: std.mem.Allocator,
    ) (Error || std.mem.Allocator.Error)!usize {
        var i: usize = 0;
        while (i < in.len and !self.done) {
            switch (self.state) {
                .data => {
                    const want: usize = @intCast(@min(self.remaining, in.len - i));
                    if (out) |o| try o.appendSlice(alloc, in[i..][0..want]);
                    self.total += want;
                    self.remaining -= want;
                    i += want;
                    if (self.remaining == 0) {
                        self.state = .data_crlf;
                        self.line_len = 0;
                    }
                },
                .size_line, .data_crlf, .trailers => {
                    const ch = in[i];
                    i += 1;
                    if (ch != '\n') {
                        if (self.line_len >= self.line_buf.len) return error.LineTooLong;
                        self.line_buf[self.line_len] = ch;
                        self.line_len += 1;
                        continue;
                    }
                    var line = self.line_buf[0..self.line_len];
                    self.line_len = 0;
                    if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
                    switch (self.state) {
                        .size_line => {
                            const text = std.mem.trim(u8, line, " \t");
                            const semi = std.mem.indexOfScalar(u8, text, ';') orelse text.len;
                            const size = std.fmt.parseInt(u64, text[0..semi], 16) catch return error.InvalidChunked;
                            if (size == 0) {
                                self.state = .trailers;
                            } else {
                                self.remaining = size;
                                self.state = .data;
                            }
                        },
                        .data_crlf => self.state = .size_line,
                        .trailers => {
                            if (line.len == 0) {
                                self.done = true;
                                self.state = .done;
                            }
                        },
                        .data, .done => unreachable,
                    }
                },
                .done => {},
            }
        }
        return i;
    }
};

// ───────────────────────── 连接池 ─────────────────────────

/// HTTP/1.1 keep-alive 连接池（**一个对端地址一个池**；要按源站分桶由消费方自己 map）
///
/// 口径：
/// - `acquire()` 拿一条空闲连接；没有 → `null`（调用方自己 `connect` 新建，然后 `noteCreated()`）
/// - `release()` 归还：超过 `max_idle` 的直接关掉（不无限攒连接）
/// - `discard()` 借到的那条已经死掉（对端空闲超时关了 / 写失败 / 读不到响应头）→ 关掉，不入池
/// - 计数是原子累计，`max_idle` 是**每个池**的上限
pub const ConnPool = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    mu: std.Io.Mutex = .init,
    idle: std.ArrayList(std.Io.net.Stream) = .empty,
    max_idle: usize = 8,
    /// 从池里借到过一条（不代表能用）
    reused: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    /// 现开的新连接（池里没有 / 池里那条已死）
    created: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    /// 借到但已死 → 丢掉
    discarded: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    /// 读完、确认可复用 → 还池
    returned: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),

    pub fn init(io: std.Io, gpa: std.mem.Allocator) ConnPool {
        return .{ .io = io, .gpa = gpa };
    }

    pub fn deinit(self: *ConnPool) void {
        self.mu.lockUncancelable(self.io);
        for (self.idle.items) |s| s.close(self.io);
        self.idle.deinit(self.gpa);
        self.mu.unlock(self.io);
    }

    /// 借一条空闲连接（借到计 `reused`）；没有 → `null`
    pub fn acquire(self: *ConnPool) ?std.Io.net.Stream {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (self.idle.items.len == 0) return null;
        _ = self.reused.fetchAdd(1, .monotonic);
        return self.idle.pop();
    }

    /// 借到的那条已经死掉 → 记 `discarded` 并关掉
    pub fn discard(self: *ConnPool, s: std.Io.net.Stream) void {
        _ = self.discarded.fetchAdd(1, .monotonic);
        s.close(self.io);
    }

    /// 新开了一条连接
    pub fn noteCreated(self: *ConnPool) void {
        _ = self.created.fetchAdd(1, .monotonic);
    }

    /// 读完、确认可复用 → 还池（满 `max_idle` 就关掉）
    pub fn release(self: *ConnPool, s: std.Io.net.Stream) void {
        _ = self.returned.fetchAdd(1, .monotonic);
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (self.idle.items.len >= self.max_idle) {
            s.close(self.io);
            return;
        }
        self.idle.append(self.gpa, s) catch {
            s.close(self.io);
        };
    }

    pub fn idleCount(self: *ConnPool) usize {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        return self.idle.items.len;
    }
};

// ───────────────────────────── 单测 ─────────────────────────────

const testing = std.testing;

test "parseHead：status / content-length / chunked / connection: close" {
    const raw = "HTTP/1.1 206 Partial Content\r\nContent-Type: text/plain\r\nContent-Length: 5\r\nConnection: close\r\n\r\n";
    const h = try parseHead(raw);
    try testing.expectEqual(@as(u16, 206), h.status);
    try testing.expectEqualStrings("206", h.status_txt);
    try testing.expectEqual(@as(?u64, 5), h.content_length);
    try testing.expect(!h.chunked);
    try testing.expect(h.close);
    try testing.expectEqual(@as(usize, "HTTP/1.1 206 Partial Content".len), h.first_line_len);

    const chunked_raw = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nconnection: keep-alive\r\n\r\n";
    const h2 = try parseHead(chunked_raw);
    try testing.expect(h2.chunked);
    try testing.expect(!h2.close);
    try testing.expectEqual(@as(?u64, null), h2.content_length);

    try testing.expectError(error.BadStatusLine, parseHead("garbage"));
    try testing.expectError(error.BadStatus, parseHead("HTTP/1.1 abc OK\r\n\r\n"));
}

test "reusable：三条缺一不可（没说要关 / 定界读完 / 缓冲无多余字节）" {
    var r: Reader = .{ .io = undefined, .stream = undefined };
    r.pos = 0;
    r.len = 0;
    try testing.expect(reusable(&r, true, true));
    try testing.expect(!reusable(&r, false, true)); // 响应头说要关
    try testing.expect(!reusable(&r, true, false)); // EOF 定界 / 没读完
    // 缓冲里多出 1 字节 → 协议错位，不能还池
    r.buf[0] = 'x';
    r.len = 1;
    try testing.expect(!reusable(&r, true, true));
}

test "ChunkedDecoder 增量解码：一次喂完 / 逐字节喂 / 非法长度" {
    const raw = "5\r\nhello\r\n6;x=1\r\n world\r\n0\r\nX-Trailer: 1\r\n\r\n";
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    {
        var dec: ChunkedDecoder = .{};
        var out: std.ArrayList(u8) = .empty;
        const used = try dec.feed(raw, &out, a);
        try testing.expectEqual(raw.len, used);
        try testing.expect(dec.done);
        try testing.expectEqualStrings("hello world", out.items);
        try testing.expectEqual(@as(u64, 11), dec.total);
    }
    {
        var dec: ChunkedDecoder = .{};
        var out: std.ArrayList(u8) = .empty;
        for (raw, 0..) |_, idx| {
            const used = try dec.feed(raw[idx .. idx + 1], &out, a);
            try testing.expectEqual(@as(usize, 1), used);
        }
        try testing.expect(dec.done);
        try testing.expectEqualStrings("hello world", out.items);
    }
    {
        var dec: ChunkedDecoder = .{};
        var out: std.ArrayList(u8) = .empty;
        try testing.expectError(error.InvalidChunked, dec.feed("zz\r\n", &out, a));
    }
    // 终止块之后还有多余字节 → `feed` 不会消费它（调用方据此判定「不能还池」）
    {
        var dec: ChunkedDecoder = .{};
        var out: std.ArrayList(u8) = .empty;
        const with_tail = "0\r\n\r\nGARBAGE";
        const used = try dec.feed(with_tail, &out, a);
        try testing.expect(dec.done);
        try testing.expectEqual(with_tail.len - "GARBAGE".len, used);
    }
    // `feedSkip`：不收集明文、不要分配器，只判「收全了没 / 格式对不对」+ 带 trailer 也算收全
    {
        var dec: ChunkedDecoder = .{};
        try testing.expectEqual(raw.len, try dec.feedSkip(raw));
        try testing.expect(dec.done);
        try testing.expectEqual(@as(u64, 11), dec.total);

        var d2: ChunkedDecoder = .{};
        try testing.expect(!blk: {
            _ = d2.feedSkip("5\r\nhel") catch break :blk false;
            break :blk d2.done;
        });
        var d3: ChunkedDecoder = .{};
        try testing.expectError(error.InvalidChunked, d3.feedSkip("zz\r\n"));
    }
}

test "ConnPool：借到记 reused、还池记 returned、已死丢弃记 discarded、超 max_idle 关掉" {
    const gpa = testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 18620);
    var listener = try addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);

    var cp = ConnPool.init(io, gpa);
    defer cp.deinit();

    // 池空 → acquire 拿不到，计数不动
    try testing.expect(cp.acquire() == null);
    try testing.expectEqual(@as(u64, 0), cp.reused.load(.monotonic));
    try testing.expectEqual(@as(usize, 0), cp.idleCount());

    // 现开一条（记 created）→ 还池（记 returned）
    const s1 = try std.Io.net.IpAddress.connect(&addr, io, .{ .mode = .stream });
    cp.noteCreated();
    cp.release(s1);
    try testing.expectEqual(@as(usize, 1), cp.idleCount());
    try testing.expectEqual(@as(u64, 1), cp.created.load(.monotonic));
    try testing.expectEqual(@as(u64, 1), cp.returned.load(.monotonic));

    // 再借 → reused +1，池又空了
    const got = cp.acquire() orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(u64, 1), cp.reused.load(.monotonic));
    try testing.expectEqual(@as(usize, 0), cp.idleCount());

    // 借到的那条「已死」→ discard：记 discarded，不进池、returned 不动
    cp.discard(got);
    try testing.expectEqual(@as(u64, 1), cp.discarded.load(.monotonic));
    try testing.expectEqual(@as(usize, 0), cp.idleCount());
    try testing.expectEqual(@as(u64, 1), cp.returned.load(.monotonic));

    // max_idle=1：第二条还进来时把旧的那条关掉（idleCount 仍为 1）
    cp.max_idle = 1;
    const a1 = try std.Io.net.IpAddress.connect(&addr, io, .{ .mode = .stream });
    cp.release(a1);
    const a2 = try std.Io.net.IpAddress.connect(&addr, io, .{ .mode = .stream });
    cp.release(a2);
    try testing.expectEqual(@as(usize, 1), cp.idleCount());
    try testing.expectEqual(@as(u64, 3), cp.returned.load(.monotonic));
}

test "Reader：readHead 读到 \\r\\n\\r\\n 为止，正文留在缓冲里给 chunkSome" {
    const gpa = testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 18621);
    var listener = try addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);

    const Server = struct {
        io: std.Io,
        listener: *std.Io.net.Server,
        fn run(self: @This()) void {
            var slices: [1][]u8 = undefined;
            _ = &slices;
            const sock = self.listener.accept(self.io) catch return;
            defer sock.close(self.io);
            var wbuf: [512]u8 = undefined;
            var sw = sock.writer(self.io, &wbuf);
            sw.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Length: 5\r\nConnection: keep-alive\r\n\r\nhello") catch {};
            sw.interface.flush() catch {};
        }
    };
    const th = try std.Thread.spawn(.{}, Server.run, .{Server{ .io = io, .listener = &listener }});

    const cli = try std.Io.net.IpAddress.connect(&addr, io, .{ .mode = .stream });
    defer cli.close(io);
    var r = Reader.init(io, cli);

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var head: std.ArrayList(u8) = .empty;
    try r.readHead(a, &head);
    const h = try parseHead(head.items);
    try testing.expectEqual(@as(u16, 200), h.status);
    try testing.expectEqual(@as(?u64, 5), h.content_length);
    try testing.expect(!h.close);

    // 正文（可能已经在缓冲里，也可能还要读）
    var body: std.ArrayList(u8) = .empty;
    while (body.items.len < 5) {
        const slice = r.chunkSome(5 - body.items.len) catch break;
        try body.appendSlice(a, slice);
    }
    try testing.expectEqualStrings("hello", body.items);
    th.join();
}
