//! 主机名 → TCP 连接：**IP 字面量与 DNS 域名一起处理**。
//!
//! ★ 为什么必须包一层：Zig 0.17 的 `std.Io.net.IpAddress.resolve` **只解析 IP 字面量**
//!   （IPv4 / 带 scope 的 IPv6），名字虽叫 resolve 但**不做 DNS**；传域名会直接
//!   返回 `error.ParseFailed`。域名必须走 `std.Io.net.HostName.connect`。
//!
//! 2026-12-02 线上实测（阿里云 RDS）：切库保存时日志
//! `[zzig.mysql] 解析主机失败：host=denghao.rwlb.rds.aliyuncs.com port=3306 原因=ParseFailed`，
//! 面板保存被「目标库连接失败」拦下，现象很像「保存成功了但重启又回 SQLite」。
//!
//! MySQL / PostgreSQL / TDS / MongoDB 四个驱动统一走这里，避免各自复制一份逻辑。

const std = @import("std");

/// `host` 可以是 IP 字面量或域名。域名会做 DNS 查询，并**并发尝试**所有解析结果
/// （`HostName.connect` 内部用 `connectMany`，第一个连上的即返回）。
pub fn connect(io: std.Io, host: []const u8, port: u16) !std.Io.net.Stream {
    const options: std.Io.net.IpAddress.ConnectOptions = .{ .mode = .stream, .protocol = .tcp };

    // 1) IP 字面量（含 IPv6 scope）：快路径，不做 DNS。
    if (std.Io.net.IpAddress.resolve(io, host, port)) |address| {
        return std.Io.net.IpAddress.connect(&address, io, options);
    } else |_| {
        // 不是字面量 → 按域名处理（下面的 HostName.init 会校验合法性并给出明确错误）
    }

    // 2) 域名：HostName.init 校验 RFC 1123（非法主机名在这里就报 InvalidHostName，
    //    而不是去连一个不存在的地址）。
    const name = try std.Io.net.HostName.init(host);
    return std.Io.net.HostName.connect(name, io, port, options);
}

test "tcp.connect: 非法主机名给出明确错误" {
    const testing = std.testing;
    const io = testing.io;
    try testing.expectError(error.InvalidHostName, connect(io, "-bad-host", 1));
}

test "tcp.connect: 域名走 DNS（localhost 不会报 InvalidHostName）" {
    const testing = std.testing;
    const io = testing.io;
    // 1 端口上没人监听：期望是「连不上」或「解析不到」，
    // 关键是不能把合法域名当成非法字面量（旧实现在这里就是 ParseFailed）。
    if (connect(io, "localhost", 1)) |stream| {
        var s = stream;
        s.close(io);
    } else |err| {
        try testing.expect(err != error.InvalidHostName);
    }
}
