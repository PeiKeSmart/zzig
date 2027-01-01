//! 带超时的 TCP connect（跨平台，含 Windows）。
//!
//! 为什么需要：Zig 0.17 Windows 的 `netConnectIpWindows` 没实现 `timeout`
//! （`ConnectOptions.timeout != .none` 直接 `@panic("TODO implement netConnectIpWindows with timeout")`），
//! 所以不能给 `IpAddress.connect` 传 timeout。
//! `zzig.compat.net.connectTcpWithTimeout` 已有「并发 connect + 轮询超时」的做法，但走进程级
//! `currentIo()`（zzig 自己的约定：多线程服务端要用显式 io 的版本，见 `file/fsio.zig` 头注释）。
//! 这里给出**显式传 io** 的版本：
//! - `io.concurrent` 起一个 worker 去阻塞 connect，调用方按 `poll_interval_ms` 轮询等结果
//! - 超时返回 `error.ConnectTimeout`；并发不可用（单线程 io）时**降级为阻塞 connect**（不 panic）
//! - 结果的回收用原子状态机（pending → done → taken / cancelled），超时后由 worker 自己关连接 + 释放槽位，
//!   不会出现「调用方已返回、worker 还往栈上写结果」的悬垂问题

const std = @import("std");

/// 解析主机名为**全部**地址（IP 字面量直接一条；域名走 DNS 拿全量列表）。
///
/// 为什么不直接用 `std.Io.net.HostName.connect`：它并发连所有地址、交出最先 TCP 连上的那个；
/// 在「部分边缘 IP 不可用」的网络里会抢到坏 IP（2027-01-01 实测 Let's Encrypt：7 个 IPv4 里 6 个坏，
/// 抢到就 `TlsAlert handshake_failure`，见 `docs/pki_acme.md`）。要逐地址尝试就要先拿全量。
pub fn listAddresses(
    io: std.Io,
    gpa: std.mem.Allocator,
    host: []const u8,
    port: u16,
    out: *std.ArrayList(std.Io.net.IpAddress),
) !void {
    if (std.Io.net.IpAddress.resolve(io, host, port)) |ip| {
        try out.append(gpa, ip);
        return;
    } else |_| {}

    const hn = try std.Io.net.HostName.init(host);
    var buf: [32]std.Io.net.HostName.LookupResult = undefined;
    var q: std.Io.Queue(std.Io.net.HostName.LookupResult) = .init(&buf);
    var cname_buf: [std.Io.net.HostName.max_len]u8 = undefined;
    try std.Io.net.HostName.lookup(hn, io, &q, .{ .port = port, .canonical_name_buffer = &cname_buf });
    while (q.getOne(io)) |r| {
        switch (r) {
            .address => |addr| try out.append(gpa, addr),
            .canonical_name => {},
        }
    } else |_| {}
    if (out.items.len == 0) return error.UnknownHostName;
}

/// 逐地址 TCP 连接：按 `listAddresses` 的顺序逐个尝试，**第一个连上的就返回**。
/// 全部失败返回最后一个错误。要「连上 + 握手」作为一个整体失败再换下一个时，
/// 用 `listAddresses` 自己写循环（如 `pki.http_transport`），不要用本函数。
pub fn connectFallback(
    io: std.Io,
    gpa: std.mem.Allocator,
    host: []const u8,
    port: u16,
) !std.Io.net.Stream {
    var addrs: std.ArrayList(std.Io.net.IpAddress) = .empty;
    defer addrs.deinit(gpa);
    try listAddresses(io, gpa, host, port, &addrs);

    var last_err: anyerror = error.NoResolvedAddress;
    for (addrs.items) |*addr| {
        if (std.Io.net.IpAddress.connect(addr, io, .{ .mode = .stream, .protocol = .tcp })) |s| {
            return s;
        } else |e| {
            last_err = e;
        }
    }
    return last_err;
}

/// 带超时的 TCP connect。`timeout_ms == 0` 表示不超时（直接阻塞 connect）。
pub fn tcpWithTimeout(
    io: std.Io,
    gpa: std.mem.Allocator,
    host: []const u8,
    port: u16,
    timeout_ms: u32,
    poll_interval_ms: u64,
) !std.Io.net.Stream {
    const address = try std.Io.net.IpAddress.parse(host, port);
    if (timeout_ms == 0) return std.Io.net.IpAddress.connect(&address, io, .{ .mode = .stream });

    const slot = try gpa.create(Slot);
    slot.* = .{ .gpa = gpa, .io = io, .address = address };

    var future = io.concurrent(worker, .{slot}) catch |err| {
        gpa.destroy(slot);
        // 单线程 io 没有并发：降级阻塞 connect（与 compat 版本同口径）。
        // （不用 switch：`concurrent` 的 error set 随 io 实现而变，某些 io 下 `else` 会被判 unreachable）
        if (err == error.ConcurrencyUnavailable) {
            return std.Io.net.IpAddress.connect(&address, io, .{ .mode = .stream });
        }
        return err;
    };

    const start = std.Io.Clock.real.now(io).nanoseconds;
    const timeout_ns: i96 = @as(i96, timeout_ms) * std.time.ns_per_ms;
    const interval_ns: u64 = if (poll_interval_ms == 0) 1 else poll_interval_ms;

    while (true) {
        if (slot.state.load(.acquire) == Slot.done) {
            if (slot.state.cmpxchgStrong(Slot.done, Slot.taken, .acq_rel, .acquire) == null) {
                _ = future.await(io);
                const result: anyerror!std.Io.net.Stream =
                    if (slot.stream) |s| s else slot.err orelse error.UnknownConnectError;
                gpa.destroy(slot);
                return result;
            }
            continue;
        }
        if (std.Io.Clock.real.now(io).nanoseconds - start >= timeout_ns) {
            if (slot.state.cmpxchgStrong(Slot.pending, Slot.cancelled, .acq_rel, .acquire) == null) {
                _ = future.cancel(io);
                return error.ConnectTimeout;
            }
            continue; // 刚好完成了：回到循环取结果
        }
        std.Io.sleep(io, .{ .nanoseconds = interval_ns * std.time.ns_per_ms }, .awake) catch {};
    }
}

const Slot = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    address: std.Io.net.IpAddress,
    state: std.atomic.Value(u8) = .init(pending),
    stream: ?std.Io.net.Stream = null,
    err: ?anyerror = null,

    const pending: u8 = 0;
    const done: u8 = 1;
    const taken: u8 = 2;
    const cancelled: u8 = 3;
};

fn worker(slot: *Slot) void {
    const stream = std.Io.net.IpAddress.connect(&slot.address, slot.io, .{ .mode = .stream }) catch |e| {
        slot.err = e;
        finish(slot);
        return;
    };
    slot.stream = stream;
    finish(slot);
}

fn finish(slot: *Slot) void {
    if (slot.state.cmpxchgStrong(Slot.pending, Slot.done, .acq_rel, .acquire)) |prev| {
        // 调用方已经超时放弃（cancelled）：worker 负责收尾（关掉迟到的连接 + 释放槽位）
        if (prev == Slot.cancelled) {
            if (slot.stream) |s| s.close(slot.io);
            slot.gpa.destroy(slot);
        }
    }
}

test "net.connect：回环连接成功；连不上返回错误而不是 panic" {
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    // 1) 成功路径
    const any = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var srv = try any.listen(io, .{ .reuse_address = true });
    defer srv.deinit(io);
    const port = srv.socket.address.getPort();
    const s = try tcpWithTimeout(io, gpa, "127.0.0.1", port, 2000, 10);
    s.close(io);

    // 2) 失败路径（端口刚被释放，没人监听）：返回错误即可，不许 panic
    const any2 = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var tmp_srv = try any2.listen(io, .{ .reuse_address = true });
    const closed_port = tmp_srv.socket.address.getPort();
    tmp_srv.deinit(io);
    if (tcpWithTimeout(io, gpa, "127.0.0.1", closed_port, 2000, 10)) |bad| {
        bad.close(io); // 端口被别的进程抢占了：也算连接成功，不算失败
    } else |_| {}

    // 3) timeout_ms = 0：直接阻塞 connect（不经过并发路径）
    const s2 = try tcpWithTimeout(io, gpa, "127.0.0.1", port, 0, 10);
    s2.close(io);
}

test "net.connect.listAddresses：IP 字面量直接一条，非法主机名报错" {
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var addrs: std.ArrayList(std.Io.net.IpAddress) = .empty;
    defer addrs.deinit(gpa);
    try listAddresses(io, gpa, "127.0.0.1", 443, &addrs);
    try std.testing.expectEqual(@as(usize, 1), addrs.items.len);
    try std.testing.expectEqual(@as(u16, 443), addrs.items[0].getPort());

    var bad: std.ArrayList(std.Io.net.IpAddress) = .empty;
    defer bad.deinit(gpa);
    try std.testing.expectError(error.InvalidHostName, listAddresses(io, gpa, "-bad-host", 443, &bad));
}

test "net.connect.connectFallback：IPv4 字面量连本机监听端口能通；端口没人听返回错误不 panic" {
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const any = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var srv = try any.listen(io, .{ .reuse_address = true });
    const port = srv.socket.address.getPort();

    const s = try connectFallback(io, gpa, "127.0.0.1", port);
    s.close(io);

    // 关掉监听后同一个端口没人听：预期报错；若被别的进程抢占连上也算连接成功（不算失败）
    srv.deinit(io);
    if (connectFallback(io, gpa, "127.0.0.1", port)) |bad| {
        bad.close(io);
    } else |_| {}
}
