//! SurrealDB 驱动（**默认 WebSocket `/rpc`，HTTP `/sql` 回退**，默认端口 8000）。
//!
//! SurrealDB 的「原生」入口就是 SurrealQL：WS `/rpc` 的 `query` / HTTP `POST /sql`，
//! 名字空间 / 库走 `surreal-ns` / `surreal-db`，鉴权在 WS 上是**连接级** `signin`
//! （一个连接只做一次），HTTP 上是每请求 Basic。
//!
//! ## 为何默认 WS（本机实测，SurrealDB 4.1.0-nightly，`RETURN 1` 单语句）
//! | 方式 | 平均 |
//! |---|---:|
//! | HTTP `/sql` + Basic（新建连接） | 23.118 ms |
//! | HTTP `/sql` + Basic（keep-alive） | 20.753 ms |
//! | HTTP `/sql` + Bearer（keep-alive） | 1.962 ms |
//! | **WebSocket `/rpc` + 连接级 signin** | **1.463 ms** |
//!
//! HTTP 用 Basic 时每个请求都要跑一次 argon2（`verify_pass`，m=19 MiB / t=2）→ 换 WS 会话
//! 快 15.8×。帧层在 [`../net/websocket.zig`]，本文件只留 RPC 语义。
//! 连接串写 `Transport=http` 可强制只用 HTTP（WS 握手失败也自动回退 HTTP）。
//!
//! ## 协议要点（都按官方文档与 4.x 实测）
//! - 请求：`POST http://host:8000/sql` 或 WS `/rpc`（JSON 负载，`Sec-WebSocket-Protocol: json`）；
//! - 响应：**逐语句**的结果 ——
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
//!   （WS 的 `begin/commit/cancel` 是真事务，尚未接到本驱动的会话层）。

const std = @import("std");
const http = @import("../http/http.zig");
const websocket = @import("../net/websocket.zig");
const compat = @import("../compat.zig");
const Value = @import("value.zig").Value;
const Row = @import("row.zig").Row;
const Decimal = @import("../number/decimal.zig").Decimal;

pub const default_port: u16 = 8000;

/// 传输方式（默认 WS；`http` 为回退）。
pub const Transport = enum { ws, http };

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
    /// 传输方式：默认 WebSocket `/rpc`（实测快 15.8×）；`http` 强制 HTTP `/sql`
    transport: Transport = .ws,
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
    /// WebSocket 连接（`null` = 未建/已断）；`ws_disabled` 后不再尝试
    ws: ?websocket.Conn = null,
    /// `true` = 永久回退 HTTP（没配 WS 目标、或建连/鉴权失败）
    ws_disabled: bool = false,
    /// WS RPC 请求 id 计数器
    ws_next_id: u64 = 0,

    pub fn open(gpa: std.mem.Allocator, opts: Options) !Conn {
        var self = Conn{
            .gpa = gpa,
            .port = opts.port,
            .tls = opts.tls,
            .timeout_ms = opts.timeout_ms,
            .client = .{ .allocator = gpa, .io = compat.currentIo() },
            .ws_disabled = opts.transport == .http or opts.tls or (opts.base_url.len > 0 and !std.mem.startsWith(u8, opts.base_url, "http://")),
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
        if (self.ws) |*ws| ws.deinit();
        self.ws = null;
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
        _ = try self.rawStatementsAlloc(arena, sql);
        self.ensured = true;
    }

    /// 发语句（不做 ensure）：**WS 优先**，WS 不可用/断开回退 HTTP `/sql`。
    fn rawStatementsAlloc(self: *Conn, a: std.mem.Allocator, sql: []const u8) !Result {
        if (try self.wsQueryOrNull(a, sql)) |res| return res;
        const body = try self.postSqlAlloc(a, sql);
        return self.parseRoot(a, body);
    }

    /// 走 WebSocket `/rpc` 的 `query`；返回 `null` = 回退 HTTP（已打日志）。
    fn wsQueryOrNull(self: *Conn, a: std.mem.Allocator, sql: []const u8) !?Result {
        if (self.ws_disabled) return null;
        // 参数 JSON：`["<sql>"]`（字符串转义用 writeJsonCompact）
        var params: std.ArrayListUnmanaged(u8) = .empty;
        defer params.deinit(a);
        try params.append(a, '[');
        try writeJsonCompact(a, &params, .{ .string = sql });
        try params.append(a, ']');

        var attempt: usize = 0;
        while (attempt < 2) : (attempt += 1) {
            if (self.ws == null and !self.wsConnect(a)) return null;
            const value = try self.wsCall(a, "query", params.items);
            if (value) |result| return try self.parseStatementsValue(a, result);
            // 连接级失败（wsCall 已断开并打日志）：重连一次
        }
        return null;
    }

    /// 建立 WS 连接并做连接级鉴权（`signin` → `use ns db`）；失败永久回退 HTTP。
    fn wsConnect(self: *Conn, a: std.mem.Allocator) bool {
        if (self.ws_disabled) return false;
        const io = self.client.io;
        self.ws = websocket.Conn.connect(
            io,
            self.gpa,
            self.host,
            self.port,
            "/rpc",
            "json",
            &.{
                .{ .name = "surreal-ns", .value = self.namespace },
                .{ .name = "surreal-db", .value = self.database },
            },
            @intCast(@min(self.timeout_ms, std.math.maxInt(u32))),
        ) catch |e| {
            self.ws_disabled = true;
            self.setError(
                "SurrealDB WebSocket 建连失败（{s}:{d} ns={s} db={s}）：{s}，已改用 HTTP /sql",
                .{ self.host, self.port, self.namespace, self.database, @errorName(e) },
            );
            std.debug.print("[zzig.surreal] {s}\n", .{self.lastError()});
            return false;
        };

        // signin：参数 [{user, pass}]
        var signin: std.ArrayListUnmanaged(u8) = .empty;
        defer signin.deinit(a);
        signin.appendSlice(a, "[{\"user\":") catch {
            self.dropWs();
            return false;
        };
        writeJsonCompact(a, &signin, .{ .string = self.user }) catch {
            self.dropWs();
            return false;
        };
        signin.appendSlice(a, ",\"pass\":") catch {
            self.dropWs();
            return false;
        };
        writeJsonCompact(a, &signin, .{ .string = self.password }) catch {
            self.dropWs();
            return false;
        };
        signin.appendSlice(a, "}]") catch {
            self.dropWs();
            return false;
        };

        const signed = self.wsCall(a, "signin", signin.items) catch {
            self.dropWs();
            return false;
        };
        const ok = signed != null;
        if (!ok) {
            self.ws_disabled = true;
            self.dropWs();
            return false;
        }

        // use：参数 [ns, db]（root 令牌本身不带 ns/db）
        var use_params: std.ArrayListUnmanaged(u8) = .empty;
        defer use_params.deinit(a);
        use_params.append(a, '[') catch {
            self.dropWs();
            return false;
        };
        writeJsonCompact(a, &use_params, .{ .string = self.namespace }) catch {
            self.dropWs();
            return false;
        };
        use_params.append(a, ',') catch {
            self.dropWs();
            return false;
        };
        writeJsonCompact(a, &use_params, .{ .string = self.database }) catch {
            self.dropWs();
            return false;
        };
        use_params.append(a, ']') catch {
            self.dropWs();
            return false;
        };
        const used = self.wsCall(a, "use", use_params.items) catch {
            self.dropWs();
            return false;
        };
        if (used == null) {
            self.dropWs();
            return false;
        }
        return true;
    }

    /// 在 WS 连接上做一次 RPC：回 `result` 值；**连接级失败回 `null`**（已断开连接并打日志），
    /// 服务端业务错误（响应带 `error`）报 `Error.Server`。
    fn wsCall(self: *Conn, a: std.mem.Allocator, method: []const u8, params_json: []const u8) !?std.json.Value {
        const ws = if (self.ws) |*c| c else return null;
        self.ws_next_id += 1;
        const id = self.ws_next_id;

        var req: std.ArrayListUnmanaged(u8) = .empty;
        defer req.deinit(a);
        var numbuf: [32]u8 = undefined;
        try req.appendSlice(a, "{\"id\":");
        try req.appendSlice(a, std.fmt.bufPrint(&numbuf, "{d}", .{id}) catch "0");
        try req.appendSlice(a, ",\"method\":");
        try writeJsonCompact(a, &req, .{ .string = method });
        try req.appendSlice(a, ",\"params\":");
        try req.appendSlice(a, params_json);
        try req.append(a, '}');

        ws.sendText(req.items) catch |e| {
            self.setError("SurrealDB WebSocket 发送失败（method={s}）：{s}", .{ method, @errorName(e) });
            std.debug.print("[zzig.surreal] {s}\n", .{self.lastError()});
            self.dropWs();
            return null;
        };
        const text = ws.recvTextAlloc(a) catch |e| {
            self.setError("SurrealDB WebSocket 接收失败（method={s}）：{s}", .{ method, @errorName(e) });
            std.debug.print("[zzig.surreal] {s}\n", .{self.lastError()});
            self.dropWs();
            return null;
        };

        const parsed = std.json.parseFromSlice(std.json.Value, a, text, .{}) catch {
            self.setError("SurrealDB WS 响应不是合法 JSON：{s}", .{truncate(text, 240)});
            std.debug.print("[zzig.surreal] {s}\n", .{self.lastError()});
            return Error.Protocol;
        };
        const obj = switch (parsed.value) {
            .object => |o| o,
            else => {
                self.setError("SurrealDB WS 响应不是对象：{s}", .{truncate(text, 240)});
                return Error.Protocol;
            },
        };
        if (obj.get("error")) |errv| {
            const msg = switch (errv) {
                .object => |eo| (if (eo.get("message")) |m| (if (m == .string) m.string else "") else ""),
                .string => |s| s,
                else => "",
            };
            self.setError("SurrealDB RPC {s} 失败：{s}", .{ method, truncate(msg, 300) });
            std.debug.print("[zzig.surreal] {s}\n", .{self.lastError()});
            return Error.Server;
        }
        return obj.get("result") orelse std.json.Value.null;
    }

    /// 丢掉 WS 连接（下次请求重建）。
    fn dropWs(self: *Conn) void {
        if (self.ws) |*ws| ws.deinit();
        self.ws = null;
    }

    /// 执行写语句 / DDL，返回影响行数（`result` 数组长度；`NONE` 记 0）。
    pub fn exec(self: *Conn, arena: std.mem.Allocator, sql: []const u8, params: []const Value) !u64 {
        try self.ensureScope(arena);
        const text = try surrealInlineParamsAlloc(arena, sql, params);
        return switch (try self.rawStatementsAlloc(arena, text)) {
            .ok => 0,
            .rows => |rows| rows.rows.len,
        };
    }

    pub fn queryAlloc(self: *Conn, arena: std.mem.Allocator, sql: []const u8, params: []const Value) !Result {
        try self.ensureScope(arena);
        const text = try surrealInlineParamsAlloc(arena, sql, params);
        return self.rawStatementsAlloc(arena, text);
    }

    /// 探活：`RETURN true`。
    /// **原生批量插入**（WS `insert [table, [{…}, …]]`，JSON 对象数组，跳过 SurrealQL 文本解析）。
    ///
    /// 实测（`bench_surreal_insert.py`，8000 行，debug 版 SurrealDB）：文本 `INSERT … VALUES`
    /// ≈ 2000 行/秒；RPC `insert` 批 2000 行 ≈ 8784 行/秒（**4.4×**）。
    ///
    /// 值映射（实测 SCHEMAFULL 接受度，见 [`canInsertRowsNative`]）：
    /// 标量直映；`decimal` 仅当 f64 往返无损才走（否则回退文本保精度）；`datetime` → ISO 串；
    /// 文本形如 `[1,0,0,0]` → JSON 数组（向量列）；**`null` 不写键**（实测 option<T> 列拒显式 null）；
    /// `blob` 不可无损 → 调用方应回退文本。
    ///
    /// `columns` 与每行 `values` 按位置对齐（`columns[i]` ↔ `row[i]`）。
    pub fn insertRowsNative(
        self: *Conn,
        arena: std.mem.Allocator,
        table: []const u8,
        columns: []const []const u8,
        rows: []const []const Value,
    ) !u64 {
        try self.ensureScope(arena);
        if (!self.canInsertRowsNative(columns, rows)) return error.Unsupported;

        var params: std.ArrayListUnmanaged(u8) = .empty;
        try params.append(arena, '[');
        try writeJsonCompact(arena, &params, .{ .string = table });
        try params.appendSlice(arena, ",[");
        for (rows, 0..) |row, ri| {
            if (ri > 0) try params.append(arena, ',');
            try params.append(arena, '{');
            var first = true;
            for (columns, 0..) |col, ci| {
                const v: Value = if (ci < row.len) row[ci] else .null;
                // `null` 不写键：实测 SurrealDB 的 option<T> 列拒显式 null
                if (v.isNull()) continue;
                if (!first) try params.append(arena, ',');
                first = false;
                try writeJsonCompact(arena, &params, .{ .string = col });
                try params.append(arena, ':');
                if (!try appendValueJson(arena, &params, v)) return error.Unsupported;
            }
            try params.append(arena, '}');
        }
        try params.appendSlice(arena, "]]");

        const result = (try self.wsCall(arena, "insert", params.items)) orelse {
            self.setError("SurrealDB 原生批量插入需要 WebSocket /rpc 连接（表 {s}）", .{table});
            return error.HttpFailed;
        };
        return switch (result) {
            .array => |arr| arr.items.len,
            else => 0,
        };
    }

    /// 这批值能否走 [`insertRowsNative`]（WS 可用 + 每个值都能**无损**转 JSON）。
    pub fn canInsertRowsNative(self: *const Conn, columns: []const []const u8, rows: []const []const Value) bool {
        if (columns.len == 0 or rows.len == 0) return false;
        if (!self.wsReady()) return false;
        for (rows) |row| {
            for (row) |v| {
                if (!valueJsonSafe(v)) return false;
            }
        }
        return true;
    }

    /// WS 是否可用（未禁用且配置了目标）。
    fn wsReady(self: *const Conn) bool {
        return !self.ws_disabled;
    }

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

    /// 解析 `/sql` 响应体：[`parseStatementsValue`]。
    fn parseRoot(self: *Conn, a: std.mem.Allocator, body: []const u8) !Result {
        const parsed = std.json.parseFromSlice(std.json.Value, a, body, .{}) catch {
            self.setError("SurrealDB 响应不是合法 JSON：{s}", .{truncate(body, 240)});
            std.debug.print("[zzig.surreal] {s}\n", .{self.lastError()});
            return Error.Protocol;
        };
        defer parsed.deinit();
        return self.parseStatementsValue(a, parsed.value);
    }

    /// 逐语句结果数组（HTTP `/sql` 响应体与 WS `query` 的 `result` 形状一致）：
    /// 任一语句 ERR 即失败；返回**最后一条**语句的结果。
    fn parseStatementsValue(self: *Conn, a: std.mem.Allocator, value: std.json.Value) !Result {
        const items = switch (value) {
            .array => |arr| arr,
            else => {
                self.setError("SurrealDB 响应不是语句数组：{s}", .{truncate(valueTextAlloc(a, value), 240)});
                return Error.Protocol;
            },
        };

        var last: ?std.json.Value = null;
        for (items.items, 0..) |item, index| {
            const obj = switch (item) {
                .object => |o| o,
                else => {
                    self.setError("SurrealDB 响应第 {d} 项不是对象：{s}", .{ index, truncate(valueTextAlloc(a, item), 200) });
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

        const last_value = last orelse return .{ .ok = .{} };
        const rows = try jsonValueToRows(a, last_value);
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

/// 把 JSON 值渲成紧凑文本（仅错误提示用；分配失败回空串）。
fn valueTextAlloc(a: std.mem.Allocator, value: std.json.Value) []const u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    writeJsonCompact(a, &out, value) catch return "";
    return out.items;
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

/// 该值能否**无损**转 JSON（走 [`Conn::insertRowsNative`] 的前提；实测 SCHEMAFULL 接受度见那里的注释）。
fn valueJsonSafe(v: Value) bool {
    return switch (v) {
        .null, .boolean, .int, .float, .text, .datetime => true,
        // 仅当 f64 往返无损才走原生；否则回退 SQL 文本（`type::decimal('…')` 保精度）
        .decimal => |d| decimalLossless(d),
        // 实测 bytes 列拒 base64 串 → 含二进制的批走 SQL 文本
        .blob => false,
    };
}

/// `Decimal` → f64 是否**无损**（`0.10` 与 `0.1` 视为相等；超过 f64 精度返回 false）。
fn decimalLossless(d: Decimal) bool {
    const f = d.toF64();
    if (!std.math.isFinite(f)) return false;
    var buf: [64]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "{d}", .{f}) catch return false;
    const back = Decimal.parse(text) catch return false;
    return back.eql(d);
}

/// 把一个 `Value` 追加为 JSON 值（文本若形如 `[1,0,0,0]` → JSON 数组，供向量列）。
/// 返回 `false` 表示该值不可无损（调用方应回退 SQL 文本）。
fn appendValueJson(a: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), v: Value) !bool {
    switch (v) {
        .null => try out.appendSlice(a, "null"),
        .boolean => |b| try out.appendSlice(a, if (b) "true" else "false"),
        .int => |i| {
            var nb: [32]u8 = undefined;
            try out.appendSlice(a, std.fmt.bufPrint(&nb, "{d}", .{i}) catch "");
        },
        .float => |f| {
            if (!std.math.isFinite(f)) return false;
            var nb: [64]u8 = undefined;
            try out.appendSlice(a, std.fmt.bufPrint(&nb, "{d}", .{f}) catch "");
        },
        .decimal => |d| {
            if (!decimalLossless(d)) return false;
            var nb: [64]u8 = undefined;
            try out.appendSlice(a, std.fmt.bufPrint(&nb, "{d}", .{d.toF64()}) catch "");
        },
        .text => |t| {
            // 向量列存成文本 `[1, 0, 0, 0]` → 展开成 JSON 数组（否则 array<float,N> 列被拒）
            const trimmed = std.mem.trim(u8, t, " \t\r\n");
            if (trimmed.len > 2 and trimmed[0] == '[' and trimmed[trimmed.len - 1] == ']') {
                const parsed = std.json.parseFromSlice(std.json.Value, a, trimmed, .{}) catch null;
                if (parsed) |p| {
                    if (p.value == .array and p.value.array.items.len > 0) {
                        var all_numbers = true;
                        for (p.value.array.items) |item| {
                            if (item != .integer and item != .float and item != .number_string) {
                                all_numbers = false;
                                break;
                            }
                        }
                        if (all_numbers) {
                            try writeJsonCompact(a, out, p.value);
                            return true;
                        }
                    }
                }
            }
            try writeJsonCompact(a, out, .{ .string = t });
        },
        .datetime => |dt| {
            const text = try dt.formatAlloc(a);
            const iso = try toIsoAlloc(a, text);
            try writeJsonCompact(a, out, .{ .string = iso });
        },
        .blob => return false,
    }
    return true;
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
