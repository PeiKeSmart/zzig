//! `pki.acme.Transport` 的**生产实现**：自建最小 HTTPS/1.1 客户端（TLS 用 `zzig.tls_client`）。
//!
//! 为什么不用 `std.http.Client`（2027-01-01 实测，见 `docs/pki_acme.md`）：
//!   `std.http.Client` 走 `HostName.connect`，它把 DNS 解析出的所有地址**并发连一遍**、交出最先 TCP 连上的那个；
//!   在「部分边缘 IP 不可用」的网络里（例如本机打 Let's Encrypt：7 个 IPv4 里 6 个坏，同机 `curl --resolve` 也 000），
//!   抢到坏 IP 就是 `TlsAlert handshake_failure`。所以这里改成 **先解析全部地址 → 逐个地址 TCP + TLS 握手（失败换下一个）**。
//!   顺带解决另一个问题：`zzig.Http.fetchBytes` 只回 `{status, body}`，拿不到 ACME 必需的 `Replay-Nonce` / `Location` 头。
//!
//! 边界（只做 ACME 需要的）：
//! - 只支持 `https://`；TLS 走 `zzig.tls_client`（**CA 校验证书链 + 主机名**，SNI = URL 主机名）；
//! - HTTP/1.1、`Connection: close`（每个请求一条连接，不池化）；
//! - 响应体三种：`Content-Length` / `Transfer-Encoding: chunked` / 读到 EOF；`HEAD` 无体；
//! - 不跟重定向、不发压缩、响应体上限 `max_body_bytes`（超限 `error.AcmeResponseTooLarge`）；
//! - 不设超时（由调用方的并发 / 定时器层控制，库内不 sleep）。

const std = @import("std");
const acme = @import("acme.zig");
const tls_client = @import("../db/tls_client.zig");

pub const Options = struct {
    user_agent: []const u8 = "zzig.pki/1.0 (ACME client)",
    max_body_bytes: usize = 1024 * 1024,
};

pub const HttpTransport = struct {
    io: std.Io,
    backing: std.mem.Allocator,
    opts: Options,
    ca_lock: std.Io.RwLock = .init,
    ca_bundle: std.crypto.Certificate.Bundle = .empty,
    ca_loaded: bool = false,
    /// 每个地址尝试失败的摘要（「做什么 + 为什么」），日志 / 排查用
    last_error: []const u8 = "",

    pub fn init(io: std.Io, backing: std.mem.Allocator, opts: Options) HttpTransport {
        return .{ .io = io, .backing = backing, .opts = opts };
    }

    pub fn deinit(self: *HttpTransport) void {
        if (self.ca_loaded) self.ca_bundle.deinit(self.backing);
        self.* = undefined;
    }

    /// 交给 `pki.acme.Client.init(backing, t.transport(), …)` 的传输句柄。
    pub fn transport(self: *HttpTransport) acme.Transport {
        return .{ .ctx = self, .call = call };
    }

    fn call(ctx: *anyopaque, a: std.mem.Allocator, req: acme.Request) anyerror!acme.Response {
        const self: *HttpTransport = @ptrCast(@alignCast(ctx));

        const uri = std.Uri.parse(req.url) catch return error.InvalidUrl;
        if (!std.mem.eql(u8, uri.scheme, "https")) return error.UnsupportedScheme;
        const host = (uri.host orelse return error.InvalidUrl).percent_encoded;
        const port: u16 = uri.port orelse 443;

        // ① 解析全部地址（A/AAAA；IP 字面量直接一条）
        var addrs: std.ArrayList(std.Io.net.IpAddress) = .empty;
        defer addrs.deinit(self.backing);
        self.resolve(host, port, &addrs) catch |e| {
            self.last_error = std.fmt.allocPrint(self.backing, "解析 {s} 失败：{s}", .{ host, @errorName(e) }) catch "解析主机失败";
            return e;
        };

        // ② 逐个地址尝试（TLS 握手失败就换下一个）
        var tried: usize = 0;
        var last_err: anyerror = error.NoResolvedAddress;
        for (addrs.items) |addr| {
            tried += 1;
            if (self.tryAddress(a, addr, host, port, req, uri)) |resp| {
                return resp;
            } else |e| {
                last_err = e;
                self.noteAddrFailure(a, host, addr, e);
                continue;
            }
        }
        return last_err;
    }

    fn noteAddrFailure(self: *HttpTransport, a: std.mem.Allocator, host: []const u8, addr: std.Io.net.IpAddress, e: anyerror) void {
        var abuf: [80]u8 = undefined;
        var aw = std.Io.Writer.fixed(&abuf);
        addr.format(&aw) catch {};
        const prev = if (self.last_error.len > 0) self.last_error else "";
        self.last_error = std.fmt.allocPrint(a, "{s}地址 {s}（{s}）尝试失败：{s}；", .{ prev, abuf[0..aw.end], host, @errorName(e) }) catch "地址尝试失败";
    }

    /// 解析主机名 → 地址列表（用 `HostName.lookup` 拿全量，不用 `HostName.connect` 的「抢跑」）。
    fn resolve(self: *HttpTransport, host: []const u8, port: u16, out: *std.ArrayList(std.Io.net.IpAddress)) !void {
        if (std.Io.net.IpAddress.resolve(self.io, host, port)) |ip| {
            try out.append(self.backing, ip);
            return;
        } else |_| {}

        const hn = try std.Io.net.HostName.init(host);
        var buf: [32]std.Io.net.HostName.LookupResult = undefined;
        var q: std.Io.Queue(std.Io.net.HostName.LookupResult) = .init(&buf);
        var cname_buf: [std.Io.net.HostName.max_len]u8 = undefined;
        try std.Io.net.HostName.lookup(hn, self.io, &q, .{ .port = port, .canonical_name_buffer = &cname_buf });
        while (q.getOne(self.io)) |r| {
            switch (r) {
                .address => |addr| try out.append(self.backing, addr),
                .canonical_name => {},
            }
        } else |_| {}
        if (out.items.len == 0) return error.UnknownHostName;
    }

    fn ensureCaBundle(self: *HttpTransport) !void {
        if (self.ca_loaded) return;
        var bundle: std.crypto.Certificate.Bundle = .empty;
        const now = std.Io.Clock.real.now(self.io);
        bundle.rescan(self.backing, self.io, now) catch |e| switch (e) {
            error.Canceled => |c| return c,
            else => return error.CertificateBundleLoadFailure,
        };
        try self.ca_lock.lock(self.io);
        defer self.ca_lock.unlock(self.io);
        std.mem.swap(std.crypto.Certificate.Bundle, &self.ca_bundle, &bundle);
        bundle.deinit(self.backing);
        self.ca_loaded = true;
    }

    /// 连一个地址：TCP → TLS 握手 → 发请求 → 读响应。任何一步失败都由调用方换下一个地址。
    fn tryAddress(
        self: *HttpTransport,
        a: std.mem.Allocator,
        addr: std.Io.net.IpAddress,
        host: []const u8,
        port: u16,
        req: acme.Request,
        uri: std.Uri,
    ) !acme.Response {
        const stream = try std.Io.net.IpAddress.connect(&addr, self.io, .{ .mode = .stream, .protocol = .tcp });
        defer stream.close(self.io);

        const n = tls_client.Client.min_buffer_len;
        const sock_read = try a.alloc(u8, n);
        const sock_write = try a.alloc(u8, n);
        const tls_read = try a.alloc(u8, n);
        const tls_write = try a.alloc(u8, n);

        var sr = stream.reader(self.io, sock_read);
        var sw = stream.writer(self.io, sock_write);

        var entropy: [tls_client.Client.Options.entropy_len]u8 = undefined;
        self.io.random(&entropy);

        try self.ensureCaBundle();

        var alert: std.crypto.tls.Alert = undefined;
        var tls = tls_client.Client.init(&sr.interface, &sw.interface, .{
            .host = .{ .explicit = host },
            .ca = .{ .bundle = .{ .gpa = self.backing, .io = self.io, .lock = &self.ca_lock, .bundle = &self.ca_bundle } },
            .write_buffer = tls_write,
            .read_buffer = tls_read,
            .entropy = &entropy,
            .realtime_now = std.Io.Clock.real.now(self.io),
            // 我们发 Connection: close、按 Content-Length / chunked 判完整（截断攻击会被这一点兜住）
            .allow_truncation_attacks = true,
            .alert = &alert,
        }) catch |e| {
            if (e == error.TlsAlert) self.last_error = std.fmt.allocPrint(self.backing, "TLS 握手被对端拒绝：alert={s}/{s}", .{ @tagName(alert.level), @tagName(alert.description) }) catch "";
            return e;
        };

        // ③ 发请求
        const head = try buildRequestHead(a, host, port, uri, req.method, req.content_type, if (req.body) |b| b.len else null, self.opts.user_agent);
        tls.writer.writeAll(head) catch |e| return e;
        if (req.body) |body| tls.writer.writeAll(body) catch |e| return e;
        tls.writer.flush() catch |e| return e;
        sw.interface.flush() catch |e| return e;

        // ④ 读响应
        return try readResponse(a, &tls, req.method, self.opts.max_body_bytes);
    }
};

// ———————————————————————— 纯逻辑（可单测，不碰网络） ————————————————————————

/// 组请求头（纯函数，便于单测）。`body_len` 为 `null` = 不带 `Content-Length`。
pub fn buildRequestHead(
    a: std.mem.Allocator,
    host: []const u8,
    port: u16,
    uri: std.Uri,
    method: acme.Method,
    content_type: ?[]const u8,
    body_len: ?usize,
    user_agent: []const u8,
) ![]u8 {
    const method_str = switch (method) {
        .GET => "GET",
        .HEAD => "HEAD",
        .POST => "POST",
    };
    const path = if (uri.path.percent_encoded.len == 0) "/" else uri.path.percent_encoded;

    var aw: std.Io.Writer.Allocating = .init(a);
    const w = &aw.writer;
    try w.writeAll(method_str);
    try w.writeAll(" ");
    try w.writeAll(path);
    if (uri.query) |q| {
        try w.writeAll("?");
        try w.writeAll(q.percent_encoded);
    }
    try w.writeAll(" HTTP/1.1\r\nHost: ");
    try w.writeAll(host);
    if (port != 443) try w.print(":{d}", .{port});
    try w.writeAll("\r\nUser-Agent: ");
    try w.writeAll(user_agent);
    try w.writeAll("\r\nAccept: */*\r\nConnection: close\r\n");
    if (content_type) |ct| {
        try w.writeAll("Content-Type: ");
        try w.writeAll(ct);
        try w.writeAll("\r\n");
    }
    if (body_len) |bl| try w.print("Content-Length: {d}\r\n", .{bl});
    try w.writeAll("\r\n");
    return try aw.toOwnedSlice();
}

/// 响应头拆出来的元数据。
pub const HeadMeta = struct {
    /// `\r\n\r\n` 之后的正文起点（= 头块长度）
    head_end: usize,
    content_length: ?usize = null,
    chunked: bool = false,
    /// 正文是否已经完整（按 Content-Length / chunked / 未知则到 EOF）
    complete: bool,
};

fn parseHeadMeta(raw: []const u8, method: acme.Method) ?HeadMeta {
    const i = std.mem.indexOf(u8, raw, "\r\n\r\n") orelse return null;
    const head_end = i + 4;

    var meta = HeadMeta{ .head_end = head_end, .complete = false };
    var it = std.mem.splitSequence(u8, raw[0 .. head_end - 4], "\r\n");
    _ = it.next(); // 状态行
    while (it.next()) |line| {
        if (line.len == 0) continue;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (std.ascii.eqlIgnoreCase(name, "content-length")) {
            meta.content_length = std.fmt.parseInt(usize, value, 10) catch null;
        } else if (std.ascii.eqlIgnoreCase(name, "transfer-encoding")) {
            if (asciiContainsIgnoreCase(value, "chunked")) meta.chunked = true;
        }
    }

    const body = raw[head_end..];
    if (method == .HEAD) {
        meta.complete = true;
    } else if (meta.chunked) {
        meta.complete = chunkedComplete(body);
    } else if (meta.content_length) |cl| {
        meta.complete = body.len >= cl;
    } else {
        meta.complete = false; // 未知长度：要读到 EOF 才算完整
    }
    return meta;
}

fn asciiContainsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (haystack.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

/// chunked 正文是否已经收全（见到 `0` 长度块 + 结尾空行）。
fn chunkedComplete(data: []const u8) bool {
    var i: usize = 0;
    while (true) {
        const eol = std.mem.indexOfPos(u8, data, i, "\r\n") orelse return false;
        const line = data[i..eol];
        const size_part = if (std.mem.indexOfScalar(u8, line, ';')) |semi| line[0..semi] else line;
        const size = std.fmt.parseInt(usize, std.mem.trim(u8, size_part, " \t"), 16) catch return false;
        i = eol + 2;
        if (size == 0) return std.mem.indexOfPos(u8, data, i, "\r\n") != null;
        if (i + size + 2 > data.len) return false;
        i += size + 2;
    }
}

fn dechunkAlloc(a: std.mem.Allocator, data: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var i: usize = 0;
    while (i < data.len) {
        const eol = std.mem.indexOfPos(u8, data, i, "\r\n") orelse return error.BadChunk;
        const line = data[i..eol];
        const size_part = if (std.mem.indexOfScalar(u8, line, ';')) |semi| line[0..semi] else line;
        const size = std.fmt.parseInt(usize, std.mem.trim(u8, size_part, " \t"), 16) catch return error.BadChunk;
        i = eol + 2;
        if (size == 0) break;
        if (i + size > data.len) return error.BadChunk;
        try out.appendSlice(a, data[i .. i + size]);
        i += size;
        if (i + 2 <= data.len and data[i] == '\r' and data[i + 1] == '\n') i += 2;
    }
    return try out.toOwnedSlice(a);
}

/// 把「完整 raw 响应」解成 `acme.Response`（纯函数，可单测）。
pub fn parseResponse(a: std.mem.Allocator, raw: []const u8, meta: HeadMeta, method: acme.Method, max_body: usize) !acme.Response {
    const head = raw[0 .. meta.head_end - 4];
    var it = std.mem.splitSequence(u8, head, "\r\n");
    const status_line = it.next() orelse return error.BadHttpResponse;

    var sp = std.mem.splitScalar(u8, status_line, ' ');
    _ = sp.next() orelse return error.BadHttpResponse;
    const code_str = sp.next() orelse return error.BadHttpResponse;
    const status = std.fmt.parseInt(u16, code_str, 10) catch return error.BadHttpResponse;

    var headers: std.ArrayList(acme.Header) = .empty;
    errdefer {
        for (headers.items) |h| {
            a.free(h.name);
            a.free(h.value);
        }
        headers.deinit(a);
    }
    while (it.next()) |line| {
        if (line.len == 0) continue;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        try appendHeader(a, &headers, name, value);
    }

    const raw_body = raw[meta.head_end..];
    var body: []u8 = undefined;
    if (method == .HEAD) {
        body = try a.dupe(u8, "");
    } else if (meta.chunked) {
        body = try dechunkAlloc(a, raw_body);
    } else if (meta.content_length) |cl| {
        if (cl > max_body) return error.AcmeResponseTooLarge;
        body = try a.dupe(u8, raw_body[0..@min(cl, raw_body.len)]);
    } else {
        if (raw_body.len > max_body) return error.AcmeResponseTooLarge;
        body = try a.dupe(u8, raw_body);
    }
    errdefer a.free(body);

    if (body.len > max_body) return error.AcmeResponseTooLarge;

    return .{
        .status = status,
        .body = body,
        .headers = try headers.toOwnedSlice(a),
    };
}

fn appendHeader(a: std.mem.Allocator, headers: *std.ArrayList(acme.Header), name: []const u8, value: []const u8) !void {
    const nc = try a.dupe(u8, name);
    errdefer a.free(nc);
    const vc = try a.dupe(u8, value);
    errdefer a.free(vc);
    try headers.append(a, .{ .name = nc, .value = vc });
}

/// 从 TLS 流读响应。读够（Content-Length / chunked 收全 / 对端关闭）为止。
fn readResponse(a: std.mem.Allocator, tls: *tls_client.Client, method: acme.Method, max_body: usize) !acme.Response {
    var raw: std.ArrayList(u8) = .empty;
    var meta: ?HeadMeta = null;
    var buf: [4096]u8 = undefined;

    while (true) {
        if (meta) |m| {
            if (m.complete) break;
        }
        if (raw.items.len > max_body + (64 * 1024)) return error.AcmeResponseTooLarge;

        const n = tls.reader.readSliceShort(&buf) catch |e| return e;
        if (n == 0) break; // 对端关连接
        try raw.appendSlice(a, buf[0..n]);
        meta = parseHeadMeta(raw.items, method);
    }

    const m = meta orelse {
        // 连响应头都没收全
        return error.BadHttpResponse;
    };
    if (!m.complete) {
        // 未知长度 + 对端关连接（Connection: close 的正常收法）→ 用现有数据当正文
        const fixed = HeadMeta{ .head_end = m.head_end, .content_length = null, .chunked = m.chunked, .complete = true };
        return try parseResponse(a, raw.items, fixed, method, max_body);
    }
    return try parseResponse(a, raw.items, m, method, max_body);
}

// ———————————————————————— 测试（纯逻辑，不碰网络） ————————————————————————

const testing = std.testing;

test "pki.http_transport: 能构造并交出 Transport 句柄（不做网络 I/O）" {
    var t = HttpTransport.init(std.testing.io, std.testing.allocator, .{});
    defer t.deinit();
    const tr = t.transport();
    try testing.expect(tr.ctx == @as(*anyopaque, &t));
    try testing.expectEqual(@as(usize, 1024 * 1024), t.opts.max_body_bytes);
}

test "pki.http_transport: 请求头组装（POST 带 Content-Type/Content-Length、Host 省略默认端口）" {
    const a = testing.allocator;
    const uri = try std.Uri.parse("https://acme.test/order/1?x=1");
    const head = try buildRequestHead(a, "acme.test", 443, uri, .POST, "application/jose+json", 12, "zzig.pki/test");
    defer a.free(head);

    try testing.expect(std.mem.startsWith(u8, head, "POST /order/1?x=1 HTTP/1.1\r\n"));
    try testing.expect(std.mem.indexOf(u8, head, "Host: acme.test\r\n") != null);
    try testing.expect(std.mem.indexOf(u8, head, "Content-Type: application/jose+json\r\n") != null);
    try testing.expect(std.mem.indexOf(u8, head, "Content-Length: 12\r\n") != null);
    try testing.expect(std.mem.indexOf(u8, head, "Connection: close\r\n") != null);
    try testing.expect(std.mem.endsWith(u8, head, "\r\n\r\n"));

    // 非 443 端口要带进 Host；GET 不带 Content-Length
    const uri2 = try std.Uri.parse("https://acme.test:8443/d");
    const head2 = try buildRequestHead(a, "acme.test", 8443, uri2, .GET, null, null, "ua");
    defer a.free(head2);
    try testing.expect(std.mem.indexOf(u8, head2, "Host: acme.test:8443\r\n") != null);
    try testing.expect(std.mem.indexOf(u8, head2, "Content-Length") == null);
}

test "pki.http_transport: 解析 Content-Length 响应（状态 + 头 + 正文）" {
    const a = testing.allocator;
    const raw =
        "HTTP/1.1 201 Created\r\n" ++
        "Location: https://acme.test/acct/1\r\n" ++
        "Replay-Nonce: n-42\r\n" ++
        "Content-Length: 15\r\n" ++
        "\r\n" ++
        "{\"status\":\"ok\"}";

    const meta = parseHeadMeta(raw, .POST).?;
    try testing.expect(meta.complete);
    try testing.expectEqual(@as(?usize, 15), meta.content_length);
    try testing.expect(!meta.chunked);

    const resp = try parseResponse(a, raw, meta, .POST, 1024);
    defer {
        for (resp.headers) |h| {
            a.free(h.name);
            a.free(h.value);
        }
        a.free(resp.headers);
        a.free(resp.body);
    }
    try testing.expectEqual(@as(u16, 201), resp.status);
    try testing.expectEqualStrings("https://acme.test/acct/1", resp.header("Location").?);
    try testing.expectEqualStrings("n-42", resp.header("Replay-Nonce").?);
    try testing.expectEqualStrings("{\"status\":\"ok\"}", resp.body);
}

test "pki.http_transport: 解析 chunked 响应（含结尾 0 块）" {
    const a = testing.allocator;
    const raw =
        "HTTP/1.1 200 OK\r\n" ++
        "Transfer-Encoding: chunked\r\n" ++
        "\r\n" ++
        "5\r\nhello\r\n" ++
        "6\r\n world\r\n" ++
        "0\r\n\r\n";

    const meta = parseHeadMeta(raw, .GET).?;
    try testing.expect(meta.chunked);
    try testing.expect(meta.complete);

    const resp = try parseResponse(a, raw, meta, .GET, 1024);
    defer {
        for (resp.headers) |h| {
            a.free(h.name);
            a.free(h.value);
        }
        a.free(resp.headers);
        a.free(resp.body);
    }
    try testing.expectEqual(@as(u16, 200), resp.status);
    try testing.expectEqualStrings("hello world", resp.body);

    // 没收全的 chunked 必须判「未完成」
    const partial = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhel";
    const pm = parseHeadMeta(partial, .GET).?;
    try testing.expect(!pm.complete);
}

test "pki.http_transport: 头没收全 → parseHeadMeta 返回 null；HEAD 无体" {
    try testing.expect(parseHeadMeta("HTTP/1.1 200 OK\r\nContent-Length: 3\r\n", .GET) == null);

    const a = testing.allocator;
    const raw = "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nReplay-Nonce: n-1\r\n\r\n";
    const meta = parseHeadMeta(raw, .HEAD).?;
    try testing.expect(meta.complete);
    const resp = try parseResponse(a, raw, meta, .HEAD, 1024);
    defer {
        for (resp.headers) |h| {
            a.free(h.name);
            a.free(h.value);
        }
        a.free(resp.headers);
        a.free(resp.body);
    }
    try testing.expectEqualStrings("", resp.body);
    try testing.expectEqualStrings("n-1", resp.header("Replay-Nonce").?);
}

test "pki.http_transport: 响应体超上限要报 AcmeResponseTooLarge" {
    const a = testing.allocator;
    const raw = "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello";
    const meta = parseHeadMeta(raw, .GET).?;
    try testing.expectError(error.AcmeResponseTooLarge, parseResponse(a, raw, meta, .GET, 4));
}

test "pki.http_transport: 状态行非法 → BadHttpResponse" {
    const a = testing.allocator;
    const raw = "BOGUS\r\n\r\n";
    const meta = parseHeadMeta(raw, .GET).?;
    try testing.expectError(error.BadHttpResponse, parseResponse(a, raw, meta, .GET, 1024));
}
