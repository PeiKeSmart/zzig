//! SurrealDB 驱动（**HTTP `/sql` 接口**，默认端口 8000）。
//!
//! SurrealDB 的「原生」入口就是 SurrealQL：`POST /sql`，body 是**纯文本 SurrealQL**，
//! 名字空间 / 库走请求头 `surreal-ns` / `surreal-db`，鉴权走 HTTP Basic（`root:root`）。
//!
//! ## 协议要点（都按官方 HTTP 接口文档与 4.x 实测）
//! - 请求：`POST http://host:8000/sql`，头 `Accept: application/json`、
//!   `Content-Type: text/plain`、`surreal-ns`、`surreal-db`；
//! - 响应：**逐语句**的 JSON 数组 ——
//!   `[{"status":"OK","time":"…","result":…},{"status":"ERR","time":"…","result":"错误文本"}]`；
//!   **任一语句 `ERR` 即整体失败**（错误文案带语句序号，便于定位）；
//! - 查询结果：`result` 是记录数组（对象数组）；标量数组 → 单列 `value`；
//!   单对象 → 单行；`NONE`/`null` → 无行集（DDL / `REMOVE` 即如此）；
//! - 版本：`GET /version` 回 `surrealdb-4.1.0-nightly-…` 纯文本。
//!
//! ## 两个容易踩的点
//! 1. **没有预处理语句**：`?` 一律客户端内联，但**不能用 SQL 标准字面量**
//!    （`''` 双写不是 SurrealQL 的转义，浮点不带 `f` 会被当成 decimal）——
//!    本驱动有专门的 `surrealLiteralAlloc`；
//! 2. **记录 id 与 `Id` 字段是两回事**：`id` 是 SurrealDB 自己的记录键（回出来是
//!    `"表名:值"` 这样的字符串），业务主键列叫 `Id` 时它就是普通字段。
//!
//! ## 已知边界
//! - 无自增列语义（`DEFINE SEQUENCE` + `sequence::nextval()` 才是自增）→ `lastInsertId()` 恒 0；
//! - 事务：`Session.beginTransaction` 对它报 `error.Unsupported`（本驱动不做 `BEGIN`/`COMMIT`）。

const std = @import("std");
const http = @import("../http/http.zig");
const compat = @import("../compat.zig");
const Value = @import("value.zig").Value;
const Row = @import("row.zig").Row;

pub const default_port: u16 = 8000;

pub const Options = struct {
    host: []const u8 = "127.0.0.1",
    port: u16 = default_port,
    /// SurrealDB 默认账号就是 `root`
    user: []const u8 = "root",
    password: []const u8 = "root",
    /// 名字空间（请求头 `surreal-ns`）
    namespace: []const u8 = "",
    /// 库（请求头 `surreal-db`）
    database: []const u8 = "",
    tls: bool = false,
    timeout_ms: u64 = 30_000,
    /// 自定义 base URL（形如 `http://host:8000`；非空时忽略 host/port/tls）
    base_url: []const u8 = "",
};

pub const Error = error{
    HttpFailed,
    Protocol,
    Server,
};

pub const Ok = struct {
    affected_rows: u64 = 0,
};

pub const Rows = struct {
    rows: []const Row,
};

pub const Result = union(enum) {
    ok: Ok,
    rows: Rows,
};

pub const Conn = struct {
    gpa: std.mem.Allocator,
    port: u16 = default_port,
    tls: bool = false,
    timeout_ms: u64 = 30_000,
    host: []u8 = &.{},
    user: []u8 = &.{},
    password: []u8 = &.{},
    namespace: []u8 = &.{},
    database: []u8 = &.{},
    base_url: []u8 = &.{},
    client: std.http.Client,
    err_buf: [512]u8 = undefined,
    err_len: usize = 0,
    last_rows: u64 = 0,
    /// 是否已在服务端确保 ns/db 存在（SurrealDB 4.x 不隐式建库：
    /// ns/db 不存在时 `INFO FOR DB` / `DEFINE TABLE` 全报 `NotFound`）
    ensured: bool = false,

    pub fn open(gpa: std.mem.Allocator, opts: Options) !Conn {
        var self = Conn{
            .gpa = gpa,
            .port = opts.port,
            .tls = opts.tls,
            .timeout_ms = opts.timeout_ms,
            .client = .{ .allocator = gpa, .io = compat.currentIo() },
        };
        errdefer self.client.deinit();

        self.host = try gpa.dupe(u8, opts.host);
        errdefer gpa.free(self.host);
        self.user = try gpa.dupe(u8, opts.user);
        errdefer gpa.free(self.user);
        self.password = try gpa.dupe(u8, opts.password);
        errdefer gpa.free(self.password);
        self.namespace = try gpa.dupe(u8, opts.namespace);
        errdefer gpa.free(self.namespace);
        self.database = try gpa.dupe(u8, opts.database);
        errdefer gpa.free(self.database);
        self.base_url = try gpa.dupe(u8, opts.base_url);
        return self;
    }

    fn freeStrings(self: *Conn) void {
        if (self.host.len > 0) self.gpa.free(self.host);
        if (self.user.len > 0) self.gpa.free(self.user);
        if (self.password.len > 0) self.gpa.free(self.password);
        if (self.namespace.len > 0) self.gpa.free(self.namespace);
        if (self.database.len > 0) self.gpa.free(self.database);
        if (self.base_url.len > 0) self.gpa.free(self.base_url);
        self.host = &.{};
        self.user = &.{};
        self.password = &.{};
        self.namespace = &.{};
        self.database = &.{};
        self.base_url = &.{};
    }

    pub fn deinit(self: *Conn) void {
        self.client.deinit();
        self.freeStrings();
    }

    pub fn lastError(self: *const Conn) []const u8 {
        return self.err_buf[0..self.err_len];
    }

    /// SurrealDB 没有自增列语义：恒 0。
    pub fn lastInsertId(self: *const Conn) i64 {
        _ = self;
        return 0;
    }

    fn setError(self: *Conn, comptime fmt: []const u8, args: anytype) void {
        const text = std.fmt.bufPrint(&self.err_buf, fmt, args) catch {
            self.err_len = @min(self.err_buf.len, 200);
            return;
        };
        self.err_len = text.len;
    }

    fn baseAlloc(self: *const Conn, a: std.mem.Allocator) ![]u8 {
        if (self.base_url.len > 0) return a.dupe(u8, std.mem.trimEnd(u8, self.base_url, "/"));
        if (self.tls) return std.fmt.allocPrint(a, "https://{s}:{d}", .{ self.host, self.port });
        return std.fmt.allocPrint(a, "http://{s}:{d}", .{ self.host, self.port });
    }

    /// 发 `POST /sql`，回响应体（调用方 arena 拥有）。
    fn postSqlAlloc(self: *Conn, a: std.mem.Allocator, sql: []const u8) ![]u8 {
        const base = try self.baseAlloc(a);
        const url = try std.fmt.allocPrint(a, "{s}/sql", .{base});

        // Basic 鉴权（`user:password` → base64）
        const raw_auth = try std.fmt.allocPrint(a, "{s}:{s}", .{ self.user, self.password });
        const enc = std.base64.standard.Encoder;
        const buf = try a.alloc(u8, enc.calcSize(raw_auth.len));
        _ = enc.encode(buf, raw_auth);
        const auth = try std.fmt.allocPrint(a, "Basic {s}", .{buf});

        const resp = http.fetchBytesWithTimeout(a, &self.client, .{
            .url = url,
            .method = .POST,
            .payload = sql,
            .extra_headers = &.{
                .{ .name = "Accept", .value = "application/json" },
                .{ .name = "Content-Type", .value = "text/plain" },
                .{ .name = "Authorization", .value = auth },
                .{ .name = "surreal-ns", .value = self.namespace },
                .{ .name = "surreal-db", .value = self.database },
            },
        }, self.timeout_ms, 20) catch |e| {
            self.setError("SurrealDB 请求失败（{s}）：{s}", .{ url, @errorName(e) });
            std.debug.print("[zzig.surreal] {s}\n", .{self.lastError()});
            return e;
        };

        const code = @backingInt(resp.status);
        if (code < 200 or code >= 300) {
            self.setError("SurrealDB 返回 HTTP {d}：{s}", .{ code, truncate(resp.body, 400) });
            std.debug.print("[zzig.surreal] {s}\n", .{self.lastError()});
            return Error.HttpFailed;
        }
        return a.dupe(u8, resp.body) catch |e| e;
    }

    /// 首次请求前确保名字空间 / 库存在（`DEFINE NAMESPACE/DATABASE IF NOT EXISTS`，幂等）。
    ///
    /// 实测（SurrealDB 4.1.0-nightly）：带指向不存在 ns/db 的 `surreal-ns` / `surreal-db` 头
    /// 单独发这两条 `DEFINE … IF NOT EXISTS` 可以成功（不必先切上下文）。
    fn ensureScope(self: *Conn, arena: std.mem.Allocator) !void {
        if (self.ensured) return;
        const ns = try quoteIdentAlloc(arena, self.namespace);
        const db = try quoteIdentAlloc(arena, self.database);
        const sql = try std.fmt.allocPrint(arena, "DEFINE NAMESPACE IF NOT EXISTS {s}; DEFINE DATABASE IF NOT EXISTS {s}", .{ ns, db });
        const body = try self.postSqlAlloc(arena, sql);
        _ = try self.parseRoot(arena, body);
        self.ensured = true;
    }

    /// 执行写语句 / DDL，返回影响行数（`result` 数组长度；`NONE` 记 0）。
    pub fn exec(self: *Conn, arena: std.mem.Allocator, sql: []const u8, params: []const Value) !u64 {
        try self.ensureScope(arena);
        const text = try surrealInlineParamsAlloc(arena, sql, params);
        const body = try self.postSqlAlloc(arena, text);
        return switch (try self.parseRoot(arena, body)) {
            .ok => 0,
            .rows => |rows| rows.rows.len,
        };
    }

    pub fn queryAlloc(self: *Conn, arena: std.mem.Allocator, sql: []const u8, params: []const Value) !Result {
        try self.ensureScope(arena);
        const text = try surrealInlineParamsAlloc(arena, sql, params);
        const body = try self.postSqlAlloc(arena, text);
        return self.parseRoot(arena, body);
    }

    /// 探活：`RETURN true`。
    pub fn ping(self: *Conn) !void {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        _ = self.queryAlloc(arena.allocator(), "RETURN true", &.{}) catch |e| {
            self.setError("SurrealDB 探活失败（RETURN true）：{s}", .{@errorName(e)});
            return e;
        };
    }

    /// 服务端版本（`GET /version` 回 `surrealdb-4.1.0-nightly-…` 纯文本）。
    pub fn serverVersionAlloc(self: *Conn, a: std.mem.Allocator) ![]u8 {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const inner = arena.allocator();
        const base = try self.baseAlloc(inner);
        const url = try std.fmt.allocPrint(inner, "{s}/version", .{base});
        const resp = http.fetchBytesWithTimeout(inner, &self.client, .{ .url = url, .method = .GET }, self.timeout_ms, 20) catch |e| {
            self.setError("SurrealDB 版本请求失败（{s}）：{s}", .{ url, @errorName(e) });
            return a.dupe(u8, "");
        };
        if (@backingInt(resp.status) != 200) return a.dupe(u8, "");
        return a.dupe(u8, std.mem.trim(u8, resp.body, " \t\r\n"));
    }

    /// 解析 `/sql` 响应：任一语句 ERR 即失败；返回**最后一条**语句的结果。
    fn parseRoot(self: *Conn, a: std.mem.Allocator, body: []const u8) !Result {
        var parsed = std.json.parseFromSlice(std.json.Value, a, body, .{}) catch {
            self.setError("SurrealDB 响应不是合法 JSON：{s}", .{truncate(body, 240)});
            std.debug.print("[zzig.surreal] {s}\n", .{self.lastError()});
            return Error.Protocol;
        };
        defer parsed.deinit();

        const items = switch (parsed.value) {
            .array => |arr| arr,
            else => {
                self.setError("SurrealDB 响应不是语句数组：{s}", .{truncate(body, 240)});
                return Error.Protocol;
            },
        };

        var last: ?std.json.Value = null;
        for (items.items, 0..) |item, index| {
            const obj = switch (item) {
                .object => |o| o,
                else => {
                    self.setError("SurrealDB 响应第 {d} 项不是对象：{s}", .{ index, truncate(body, 200) });
                    return Error.Protocol;
                },
            };
            const status = if (obj.get("status")) |s| (if (s == .string) s.string else "") else "";
            const result = obj.get("result") orelse std.json.Value.null;
            if (!std.mem.eql(u8, status, "OK")) {
                const msg = switch (result) {
                    .string => |s| s,
                    else => "(无错误文本)",
                };
                self.setError("SurrealDB 第 {d} 条语句执行失败：{s}", .{ index + 1, truncate(msg, 300) });
                std.debug.print("[zzig.surreal] {s}\n", .{self.lastError()});
                return Error.Server;
            }
            last = result;
        }

        const value = last orelse return .{ .ok = .{} };
        const rows = try jsonValueToRows(a, value);
        self.last_rows = rows.len;
        if (rows.len == 0) return .{ .ok = .{} };
        return .{ .rows = .{ .rows = rows } };
    }
};

/// SurrealQL 标识符引用（反引号；内部反引号双写）。
fn quoteIdentAlloc(a: std.mem.Allocator, ident: []const u8) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(a);
    try out.append(a, '`');
    for (ident) |c| {
        if (c == '`') try out.append(a, '`');
        try out.append(a, c);
    }
    try out.append(a, '`');
    return out.toOwnedSlice(a);
}

fn truncate(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var end = max;
    while (end > 0 and (s[end] & 0xC0) == 0x80) end -= 1;
    return s[0..end];
}

// ── 结果集转换 ──────────────────────────────────────────────────────────────

/// 语句 `result` → 行集（记录数组取所有对象键的并集，缺列补 null；
/// 标量数组 → 单列 `value`；单对象 → 单行；`null` → 零行）。
fn jsonValueToRows(a: std.mem.Allocator, value: std.json.Value) ![]const Row {
    switch (value) {
        .array => |arr| {
            if (arr.items.len == 0) return &.{};

            // 对象数组：先按出现顺序收集列名并集
            var names: std.ArrayListUnmanaged([]const u8) = .empty;
            var has_object = false;
            for (arr.items) |item| {
                if (item != .object) continue;
                has_object = true;
                var it = item.object.iterator();
                while (it.next()) |kv| {
                    if (!containsName(names.items, kv.key_ptr.*)) {
                        try names.append(a, kv.key_ptr.*);
                    }
                }
            }

            if (!has_object) {
                // 标量数组 → 单列 `value`
                var rows = try a.alloc(Row, arr.items.len);
                for (arr.items, 0..) |item, i| {
                    var vals = try a.alloc(Value, 1);
                    vals[0] = try jsonToValue(a, item);
                    rows[i] = .{ .names = &.{"value"}, .values = vals };
                }
                return rows;
            }

            var rows = try a.alloc(Row, arr.items.len);
            for (arr.items, 0..) |item, i| {
                var vals = try a.alloc(Value, names.items.len);
                for (names.items, 0..) |name, j| {
                    vals[j] = switch (item) {
                        .object => |o| if (o.get(name)) |v| try jsonToValue(a, v) else .null,
                        else => .null,
                    };
                }
                rows[i] = .{ .names = names.items, .values = vals };
            }
            return rows;
        },
        .object => |o| {
            var names = try a.alloc([]const u8, o.count());
            var vals = try a.alloc(Value, o.count());
            var i: usize = 0;
            var it = o.iterator();
            while (it.next()) |kv| {
                names[i] = kv.key_ptr.*;
                vals[i] = try jsonToValue(a, kv.value_ptr.*);
                i += 1;
            }
            var rows = try a.alloc(Row, 1);
            rows[0] = .{ .names = names, .values = vals };
            return rows;
        },
        else => return &.{},
    }
}

fn containsName(items: []const []const u8, name: []const u8) bool {
    for (items) |it| {
        if (std.mem.eql(u8, it, name)) return true;
    }
    return false;
}

/// JSON 值 → `Value`：标量直映；数组/对象序列化成紧凑 JSON 文本（向量字段即 `[1,2,3]`）。
fn jsonToValue(a: std.mem.Allocator, value: std.json.Value) !Value {
    return switch (value) {
        .null => .null,
        .bool => |b| .{ .boolean = b },
        .integer => |i| .{ .int = i },
        .float => |f| .{ .float = f },
        .number_string => |s| blk: {
            if (std.fmt.parseInt(i64, s, 10)) |v| break :blk .{ .int = v } else |_| {}
            if (std.fmt.parseFloat(f64, s)) |v| break :blk .{ .float = v } else |_| {}
            break :blk .{ .text = try a.dupe(u8, s) };
        },
        .string => |s| .{ .text = try a.dupe(u8, s) },
        .array, .object => blk: {
            var out: std.ArrayListUnmanaged(u8) = .empty;
            try writeJsonCompact(a, &out, value);
            break :blk .{ .text = try out.toOwnedSlice(a) };
        },
    };
}

fn writeJsonCompact(a: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), value: std.json.Value) !void {
    switch (value) {
        .null => try out.appendSlice(a, "null"),
        .bool => |b| try out.appendSlice(a, if (b) "true" else "false"),
        .integer => |i| {
            var nb: [32]u8 = undefined;
            try out.appendSlice(a, std.fmt.bufPrint(&nb, "{d}", .{i}) catch "");
        },
        .float => |f| {
            var nb: [64]u8 = undefined;
            try out.appendSlice(a, std.fmt.bufPrint(&nb, "{d}", .{f}) catch "");
        },
        .number_string => |s| try out.appendSlice(a, s),
        .string => |s| {
            try out.append(a, '"');
            for (s) |c| {
                switch (c) {
                    '"' => try out.appendSlice(a, "\\\""),
                    '\\' => try out.appendSlice(a, "\\\\"),
                    '\n' => try out.appendSlice(a, "\\n"),
                    '\r' => try out.appendSlice(a, "\\r"),
                    '\t' => try out.appendSlice(a, "\\t"),
                    else => try out.append(a, c),
                }
            }
            try out.append(a, '"');
        },
        .array => |arr| {
            try out.append(a, '[');
            for (arr.items, 0..) |item, i| {
                if (i > 0) try out.append(a, ',');
                try writeJsonCompact(a, out, item);
            }
            try out.append(a, ']');
        },
        .object => |o| {
            try out.append(a, '{');
            var it = o.iterator();
            var i: usize = 0;
            while (it.next()) |kv| {
                if (i > 0) try out.append(a, ',');
                i += 1;
                try writeJsonCompact(a, out, .{ .string = kv.key_ptr.* });
                try out.append(a, ':');
                try writeJsonCompact(a, out, kv.value_ptr.*);
            }
            try out.append(a, '}');
        },
    }
}

// ── SurrealQL 字面量与参数内联 ──────────────────────────────────────────────

/// `Value` → **SurrealQL 字面量**（与 SQL 标准字面量不同！）。
///
/// 差异（都在 4.x 实测/语言测试里确认）：
/// - 文本：`'…'`，引号与反斜杠用 **反斜杠转义**（`''` 双写不是 SurrealQL 的转义）；
/// - 浮点：必须带 `f` 后缀（`1.5` 是 decimal 字面量，写进 `float` 字段会类型不符）；
/// - 十进制：`type::decimal('…')`（保精度，避免走 f64）；
/// - 二进制：`encoding::base64::decode('…')`；
/// - 时间：`type::datetime('YYYY-MM-DDTHH:MM:SSZ')`（ISO 8601）；
/// - NULL：`NULL`。
pub fn surrealLiteralAlloc(gpa: std.mem.Allocator, v: Value) ![]u8 {
    switch (v) {
        .null => return gpa.dupe(u8, "NULL"),
        .boolean => |b| return gpa.dupe(u8, if (b) "true" else "false"),
        .int => |i| return std.fmt.allocPrint(gpa, "{d}", .{i}),
        .float => |f| {
            var buf: [64]u8 = undefined;
            const text = std.fmt.bufPrint(&buf, "{d}", .{f}) catch return gpa.dupe(u8, "0f");
            // 整数形状的浮点也要带 `f`（否则 SurrealQL 当整数/decimal）
            return std.fmt.allocPrint(gpa, "{s}f", .{text});
        },
        .decimal => |d| {
            const text = try d.formatAlloc(gpa);
            defer gpa.free(text);
            return std.fmt.allocPrint(gpa, "type::decimal('{s}')", .{text});
        },
        .text => |t| return quoteSurrealAlloc(gpa, t),
        .blob => |b| {
            const enc = std.base64.standard.Encoder;
            const buf = try gpa.alloc(u8, enc.calcSize(b.len));
            defer gpa.free(buf);
            _ = enc.encode(buf, b);
            return std.fmt.allocPrint(gpa, "encoding::base64::decode('{s}')", .{buf});
        },
        .datetime => |dt| {
            const text = try dt.formatAlloc(gpa);
            defer gpa.free(text);
            // XCode 口径 `YYYY-MM-DD HH:MM:SS.fffffff` → ISO 8601
            const iso = try toIsoAlloc(gpa, text);
            defer gpa.free(iso);
            return std.fmt.allocPrint(gpa, "type::datetime('{s}')", .{iso});
        },
    }
}

/// 单引号字符串字面量（反斜杠转义 `\` 与 `'`）。
fn quoteSurrealAlloc(gpa: std.mem.Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.append(gpa, '\'');
    for (text) |c| {
        switch (c) {
            '\'' => try out.appendSlice(gpa, "\\'"),
            '\\' => try out.appendSlice(gpa, "\\\\"),
            '\n' => try out.appendSlice(gpa, "\\n"),
            '\r' => try out.appendSlice(gpa, "\\r"),
            '\t' => try out.appendSlice(gpa, "\\t"),
            else => try out.append(gpa, c),
        }
    }
    try out.append(gpa, '\'');
    return out.toOwnedSlice(gpa);
}

/// XCode 时间文本 → ISO 8601（空格换 `T`，`Z` 结尾；已是 ISO 带时区的原样返回）。
fn toIsoAlloc(gpa: std.mem.Allocator, text: []const u8) ![]u8 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    const has_zone = std.mem.endsWith(u8, trimmed, "Z") or std.mem.indexOfScalar(u8, trimmed, '+') != null;
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(gpa);
    for (trimmed) |c| try out.append(gpa, if (c == ' ') 'T' else c);
    if (!has_zone) try out.append(gpa, 'Z');
    return out.toOwnedSlice(gpa);
}

/// 把 `?` 按出现顺序替换成 SurrealQL 字面量。
///
/// 扫描时**跳过** `'…'`（反斜杠转义）、`"…"`、`` `…` ``、`--` 行注释、`/* */` 块注释里的 `?` ——
/// 否则 `WHERE Note LIKE '%?%'` 这种 SQL 会被改坏。
pub fn surrealInlineParamsAlloc(a: std.mem.Allocator, sql: []const u8, params: []const Value) ![]u8 {
    if (params.len == 0) return a.dupe(u8, sql);

    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(a);

    var i: usize = 0;
    var next: usize = 0;
    while (i < sql.len) {
        const c = sql[i];
        switch (c) {
            '\'', '"', '`' => {
                const quote = c;
                try out.append(a, c);
                i += 1;
                while (i < sql.len) {
                    // 反斜杠转义：连同下一字节一起吞
                    if (sql[i] == '\\' and i + 1 < sql.len) {
                        try out.append(a, sql[i]);
                        try out.append(a, sql[i + 1]);
                        i += 2;
                        continue;
                    }
                    try out.append(a, sql[i]);
                    if (sql[i] == quote) {
                        if (i + 1 < sql.len and sql[i + 1] == quote) {
                            try out.append(a, sql[i + 1]);
                            i += 2;
                            continue;
                        }
                        i += 1;
                        break;
                    }
                    i += 1;
                }
            },
            '-' => {
                if (i + 1 < sql.len and sql[i + 1] == '-') {
                    while (i < sql.len and sql[i] != '\n') : (i += 1) try out.append(a, sql[i]);
                } else {
                    try out.append(a, c);
                    i += 1;
                }
            },
            '/' => {
                if (i + 1 < sql.len and sql[i + 1] == '*') {
                    try out.appendSlice(a, "/*");
                    i += 2;
                    while (i + 1 < sql.len and !(sql[i] == '*' and sql[i + 1] == '/')) : (i += 1) try out.append(a, sql[i]);
                    if (i + 1 < sql.len) {
                        try out.appendSlice(a, "*/");
                        i += 2;
                    }
                } else {
                    try out.append(a, c);
                    i += 1;
                }
            },
            '?' => {
                if (next >= params.len) {
                    try out.append(a, '?');
                    i += 1;
                    continue;
                }
                const lit = try surrealLiteralAlloc(a, params[next]);
                defer a.free(lit);
                try out.appendSlice(a, lit);
                next += 1;
                i += 1;
            },
            else => {
                try out.append(a, c);
                i += 1;
            },
        }
    }
    return out.toOwnedSlice(a);
}

// ── 测试 ────────────────────────────────────────────────────────────────────

const testing = std.testing;

test "SurrealQL 字面量：文本反斜杠转义、浮点 f 后缀、NULL" {
    const a = testing.allocator;

    const text = try surrealLiteralAlloc(a, .{ .text = "O'Reilly \\ x" });
    defer a.free(text);
    try testing.expectEqualStrings("'O\\'Reilly \\\\ x'", text);

    const flt = try surrealLiteralAlloc(a, .{ .float = 1.5 });
    defer a.free(flt);
    try testing.expectEqualStrings("1.5f", flt);

    const null_lit = try surrealLiteralAlloc(a, .null);
    defer a.free(null_lit);
    try testing.expectEqualStrings("NULL", null_lit);

    const b = try surrealLiteralAlloc(a, .{ .boolean = true });
    defer a.free(b);
    try testing.expectEqualStrings("true", b);
}

test "SurrealQL 参数内联：字符串与注释里的 ? 不动" {
    const a = testing.allocator;
    const got = try surrealInlineParamsAlloc(a, "CREATE t SET a = ?, b = 'x?y' -- z?\n", &.{
        .{ .int = 7 },
    });
    defer a.free(got);
    try testing.expect(std.mem.indexOf(u8, got, "a = 7, b = 'x?y' -- z?") != null);
}

test "SurrealDB 响应解析：记录数组取键并集、标量数组单列 value" {
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();

    const parsed = try std.json.parseFromSliceLeaky(
        std.json.Value,
        ar,
        "[{\"id\":\"t:1\",\"Code\":\"A\"},{\"id\":\"t:2\",\"Code\":\"B\",\"Amount\":3}]",
        .{},
    );
    const rows = try jsonValueToRows(ar, parsed);
    try testing.expectEqual(@as(usize, 2), rows.len);
    try testing.expectEqual(@as(usize, 3), rows[0].names.len);
    try testing.expectEqualStrings("id", rows[0].names[0]);
    try testing.expectEqualStrings("Code", rows[0].names[1]);
    try testing.expectEqualStrings("Amount", rows[0].names[2]);
    try testing.expect(rows[0].values[2] == .null);
    try testing.expectEqual(@as(i64, 3), rows[1].values[2].int);

    const scalars_json = try std.json.parseFromSliceLeaky(std.json.Value, ar, "[5,6]", .{});
    const scalars = try jsonValueToRows(ar, scalars_json);
    try testing.expectEqual(@as(usize, 2), scalars.len);
    try testing.expectEqualStrings("value", scalars[0].names[0]);
    try testing.expectEqual(@as(i64, 5), scalars[0].values[0].int);
}
