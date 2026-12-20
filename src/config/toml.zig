//! TOML 子集：解析为通用表 + 反射解码到结构体。
//!
//! 只覆盖配置场景需要的语法（不做完整 TOML 规范）：
//! - `#` 注释、`key = value`、点号键 `a.b = 1`；
//! - 字符串（`"..."` 转义 / `'...'` 原样）、整数、布尔、数组（可嵌套）；
//! - `[table]` 与 `[[array-of-tables]]`；
//! - 解码时忽略未知键，结构体缺省字段用默认值。
//!
//! 用途：需要运维手写注释的配置（对齐 DH.RustBase 的 TomlConfig 思路）。

const std = @import("std");

pub const Value = union(enum) {
    string: []const u8,
    integer: i64,
    boolean: bool,
    array: []Value,
    table: *Table,
};

pub const Table = std.StringHashMapUnmanaged(Value);

pub const Error = error{ InvalidToml, OutOfMemory };

pub fn parse(allocator: std.mem.Allocator, text: []const u8) Error!*Table {
    var p = Parser{ .a = allocator, .s = text };
    return p.parseRoot();
}

/// 按 key 取值（**大小写不敏感**：TOML 本身区分大小写，但手写配置常有 `siteName` / `SiteName` 混用）。
///
/// 先哈希精确查找（常见路径），未命中再线性扫描做 `eqlIgnoreCase` 兜底——
/// 兜底只在「键名大小写写错」时走，不会拖慢正常配置。
pub fn lookup(table: *const Table, key: []const u8) ?Value {
    if (table.get(key)) |value| return value;
    var iterator = table.iterator();
    while (iterator.next()) |entry| {
        if (std.ascii.eqlIgnoreCase(entry.key_ptr.*, key)) return entry.value_ptr.*;
    }
    return null;
}

/// 取布尔值；键不存在或类型不是布尔时返回 `null`（调用方保留默认值）。
pub fn getBool(table: *const Table, key: []const u8) ?bool {
    const value = lookup(table, key) orelse return null;
    return if (std.meta.activeTag(value) == .boolean) value.boolean else null;
}

/// 取整数；键不存在或类型不是整数时返回 `null`。
pub fn getInt(table: *const Table, key: []const u8) ?i64 {
    const value = lookup(table, key) orelse return null;
    return if (std.meta.activeTag(value) == .integer) value.integer else null;
}

/// 取字符串（借用解析结果，生命周期同配置文本）；不存在或类型不符返回 `null`。
pub fn getStr(table: *const Table, key: []const u8) ?[]const u8 {
    const value = lookup(table, key) orelse return null;
    return if (std.meta.activeTag(value) == .string) value.string else null;
}

/// 取字符串数组；不存在或类型不符返回 `null`。
///
/// 数组里非字符串元素**跳过**（手写配置容错：`[\/api", 123]` 不应整份配置失效）。
/// 返回的切片由 `a` 分配、元素借用配置文本。
pub fn getStrList(a: std.mem.Allocator, table: *const Table, key: []const u8) !?[]const []const u8 {
    const value = lookup(table, key) orelse return null;
    if (std.meta.activeTag(value) != .array) return null;
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(a);
    for (value.array) |item| {
        if (std.meta.activeTag(item) != .string) continue;
        try out.append(a, item.string);
    }
    return try out.toOwnedSlice(a);
}

pub fn decode(comptime T: type, allocator: std.mem.Allocator, table: *Table) !T {
    return decodeValue(T, allocator, .{ .table = table });
}

/// 把 TOML 表**解码进已有的结构体值**（写成 `*T`：**就地只写可解码字段**，缺键保留原值）。
///
/// 与 [`decode`] 的差别（为什么还需要它 —— 对齐 `DH.RustBase` 的 serde 派生思路）：
/// - **key 映射**：`decode` 要求字段名与 TOML 键逐字一致；配置里键是 PascalCase（`AdminArea`），
///   Zig 字段是 snake_case（`admin_area`）→ 这里用 [`keyMatches`] 归一化（去 `_`、忽略大小写）匹配；
/// - **以 `dst` 现值为默认**：配置里删掉一行不会把字段变成空/0（热加载传「上一版的值」就得到
///   「缺键回退到上一版」的语义）；[`decode`] 用 `.{}` 初始化，缺键只能用结构体的静态默认值；
/// - **字符串复制进 `allocator`**：结果不依赖配置文本的存活期；
/// - **不可解码的字段不动**（如运行期的 `arena: ArenaAllocator`）；
/// - 未知键忽略（配置里可能有别的模块/注释用的键）。
///
/// ★ 为何是 `*T` 而不是返回值：若结构体里带 `ArenaAllocator` 这种「分配期间 state 会变」的字段，
/// 值返回再整句赋值会把字段覆盖成分配前的旧拷贝（拿不到新 buffer → 释放时泄漏，
/// 2026-12-20 本项目实测 14 个 leak）。就地写字段则根本不碰那个字段。
///
/// 支持的类型：`bool` / `int` / `[]const u8` / 枚举（按名字、忽略大小写）。
/// 以后加配置项：**结构体加一个字段就行**，不用再写逐项解析。
pub fn decodeInto(comptime T: type, a: std.mem.Allocator, table: *const Table, dst: *T) !void {
    const info = @typeInfo(T).@"struct";
    inline for (info.field_names, info.field_types) |name, FT| {
        if (comptime isDecodable(FT)) {
            if (findFieldValue(table, name)) |raw| {
                @field(dst.*, name) = try decodeFieldValue(FT, a, raw);
            }
        }
    }
}

/// 把 `src` 里与 `Dest` 同名同型的字段复制进 `dst`（**就地写字段**，字符串复制到 `a`）。
///
/// 用途：`Defaults` → `Settings` 这类「同形结构之间的搬运」，免得每加一个字段就多加一行
/// `try arena.dupe(u8, defaults.xxx)`。非同名字段 / 不可解码字段（如 `arena`）**不动**。
pub fn copyInto(comptime Dest: type, a: std.mem.Allocator, dst: *Dest, src: anytype) !void {
    const Src = @TypeOf(src);
    const info = @typeInfo(Dest).@"struct";
    inline for (info.field_names, info.field_types) |name, FT| {
        if (comptime isDecodable(FT)) {
            if (@hasField(Src, name)) {
                const sf = @field(src, name);
                if (comptime @TypeOf(sf) == FT) {
                    switch (@typeInfo(FT)) {
                        .pointer => @field(dst.*, name) = try a.dupe(u8, sf),
                        else => @field(dst.*, name) = sf,
                    }
                }
            }
        }
    }
}

/// 字段名与 TOML 键是否指同一个选项（归一化：去掉 `_`、忽略大小写）。
///
/// `admin_area` ↔ `AdminArea`、`db_connection` ↔ `DbConnection` 都算命中。
fn keyMatches(table_key: []const u8, field_name: []const u8) bool {
    var i: usize = 0;
    var j: usize = 0;
    while (true) {
        while (i < table_key.len and table_key[i] == '_') i += 1;
        while (j < field_name.len and field_name[j] == '_') j += 1;
        if (i >= table_key.len or j >= field_name.len) break;
        if (std.ascii.toLower(table_key[i]) != std.ascii.toLower(field_name[j])) return false;
        i += 1;
        j += 1;
    }
    while (i < table_key.len and table_key[i] == '_') i += 1;
    while (j < field_name.len and field_name[j] == '_') j += 1;
    return i >= table_key.len and j >= field_name.len;
}

fn findFieldValue(table: *const Table, field_name: []const u8) ?Value {
    if (table.get(field_name)) |v| return v; // 精确命中（快路径）
    var it = table.iterator();
    while (it.next()) |entry| {
        if (keyMatches(entry.key_ptr.*, field_name)) return entry.value_ptr.*;
    }
    return null;
}

fn isDecodable(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .bool, .int, .@"enum" => true,
        .pointer => |p| p.size == .slice and p.child == u8,
        else => false,
    };
}

fn decodeFieldValue(comptime FT: type, a: std.mem.Allocator, v: Value) !FT {
    return switch (@typeInfo(FT)) {
        .bool => if (v == .boolean) v.boolean else error.InvalidToml,
        .int => if (v == .integer) @intCast(v.integer) else error.InvalidToml,
        .pointer => |p| blk: {
            if (p.size != .slice or p.child != u8) @compileError("decodeInto：只支持 []const u8 切片字段");
            if (v != .string) return error.InvalidToml;
            break :blk try a.dupe(u8, v.string);
        },
        .@"enum" => |e| blk: {
            if (v != .string) return error.InvalidToml;
            inline for (e.fields) |ef| {
                if (std.ascii.eqlIgnoreCase(ef.name, v.string)) break :blk @fromBackingInt(@intCast(ef.value));
            }
            return error.InvalidToml;
        },
        else => @compileError("decodeInto：不支持的类型 " ++ @typeName(FT)),
    };
}

fn decodeValue(comptime T: type, a: std.mem.Allocator, v: Value) !T {
    return switch (@typeInfo(T)) {
        .bool => v.boolean,
        .int => @intCast(v.integer),
        .@"struct" => blk: {
            const info = @typeInfo(T).@"struct";
            const t = v.table;
            var out: T = .{};
            inline for (info.field_names, info.field_types) |name, FT| {
                if (t.get(name)) |fv| {
                    @field(out, name) = try decodeValue(FT, a, fv);
                }
            }
            break :blk out;
        },
        .pointer => |p| blk: {
            if (p.size != .slice) @compileError("TOML 只支持切片字段");
            const C = p.child;
            if (C == u8) break :blk v.string;
            if (v != .array) return error.InvalidToml;
            const out = try a.alloc(C, v.array.len);
            for (v.array, 0..) |item, i| out[i] = try decodeValue(C, a, item);
            break :blk out;
        },
        else => @compileError("TOML 不支持的类型: " ++ @typeName(T)),
    };
}

const Parser = struct {
    a: std.mem.Allocator,
    s: []const u8,
    i: usize = 0,
    line: usize = 1,

    fn parseRoot(self: *Parser) Error!*Table {
        const root = try self.newTable();
        var current = root;

        while (true) {
            self.skipBlankAndComments();
            if (self.i >= self.s.len) break;

            if (self.s[self.i] == '[') {
                current = try self.parseHeader(root);
            } else {
                try self.parseKeyValue(current);
            }
        }
        return root;
    }

    fn newTable(self: *Parser) Error!*Table {
        const t = try self.a.create(Table);
        t.* = .empty;
        return t;
    }

    fn skipBlankAndComments(self: *Parser) void {
        while (self.i < self.s.len) {
            const c = self.s[self.i];
            if (c == ' ' or c == '\t' or c == '\r') {
                self.i += 1;
            } else if (c == '\n') {
                self.i += 1;
                self.line += 1;
            } else if (c == '#') {
                while (self.i < self.s.len and self.s[self.i] != '\n') self.i += 1;
            } else break;
        }
    }

    fn skipInlineSpace(self: *Parser) void {
        while (self.i < self.s.len and (self.s[self.i] == ' ' or self.s[self.i] == '\t' or self.s[self.i] == '\r')) self.i += 1;
    }

    fn parseHeader(self: *Parser, root: *Table) Error!*Table {
        const is_array = std.mem.startsWith(u8, self.s[self.i..], "[[");
        self.i += if (is_array) 2 else 1;

        var segs: [32][]const u8 = undefined;
        const n = try self.parseKeyPath(&segs);
        self.skipInlineSpace();
        const close = if (is_array) "]]" else "]";
        if (!std.mem.startsWith(u8, self.s[self.i..], close)) return error.InvalidToml;
        self.i += close.len;

        if (!is_array) {
            return self.descend(root, segs[0..n]);
        }

        const parent = if (n > 1) try self.descend(root, segs[0 .. n - 1]) else root;
        const key = segs[n - 1];
        const t = try self.newTable();
        if (parent.getPtr(key)) |slot| {
            if (slot.* != .array) return error.InvalidToml;
            const old = slot.array;
            const grown = try self.a.alloc(Value, old.len + 1);
            @memcpy(grown[0..old.len], old);
            grown[old.len] = .{ .table = t };
            slot.* = .{ .array = grown };
        } else {
            const arr = try self.a.alloc(Value, 1);
            arr[0] = .{ .table = t };
            try parent.put(self.a, key, .{ .array = arr });
        }
        return t;
    }

    fn descend(self: *Parser, root: *Table, segs: []const []const u8) Error!*Table {
        var cur = root;
        for (segs) |seg| {
            if (cur.getPtr(seg)) |slot| {
                switch (slot.*) {
                    .table => |t| cur = t,
                    .array => |arr| {
                        if (arr.len == 0) return error.InvalidToml;
                        cur = arr[arr.len - 1].table;
                    },
                    else => return error.InvalidToml,
                }
            } else {
                const t = try self.newTable();
                try cur.put(self.a, seg, .{ .table = t });
                cur = t;
            }
        }
        return cur;
    }

    fn parseKeyValue(self: *Parser, table: *Table) Error!void {
        var segs: [32][]const u8 = undefined;
        const n = try self.parseKeyPath(&segs);
        self.skipInlineSpace();
        if (self.i >= self.s.len or self.s[self.i] != '=') return error.InvalidToml;
        self.i += 1;
        self.skipInlineSpace();

        const v = try self.parseValue();
        self.skipInlineSpace();
        if (self.i < self.s.len and self.s[self.i] == '#') {
            while (self.i < self.s.len and self.s[self.i] != '\n') self.i += 1;
        }
        if (self.i < self.s.len and self.s[self.i] != '\n') return error.InvalidToml;

        const target = if (n > 1) try self.descend(table, segs[0 .. n - 1]) else table;
        try target.put(self.a, segs[n - 1], v);
    }

    fn parseKeyPath(self: *Parser, out: *[32][]const u8) Error!usize {
        var n: usize = 0;
        while (true) {
            self.skipInlineSpace();
            if (n >= out.len) return error.InvalidToml;
            out[n] = try self.parseKey();
            n += 1;
            self.skipInlineSpace();
            if (self.i < self.s.len and self.s[self.i] == '.') {
                self.i += 1;
                continue;
            }
            break;
        }
        return n;
    }

    fn parseKey(self: *Parser) Error![]const u8 {
        if (self.i >= self.s.len) return error.InvalidToml;
        if (self.s[self.i] == '"' or self.s[self.i] == '\'') return self.parseString();

        const start = self.i;
        while (self.i < self.s.len) : (self.i += 1) {
            const c = self.s[self.i];
            if (std.ascii.isAlphanumeric(c) or c == '_' or c == '-') continue;
            break;
        }
        if (self.i == start) return error.InvalidToml;
        return self.s[start..self.i];
    }

    fn parseValue(self: *Parser) Error!Value {
        if (self.i >= self.s.len) return error.InvalidToml;
        const c = self.s[self.i];
        if (c == '"' or c == '\'') return .{ .string = try self.parseString() };
        if (c == '[') return self.parseArray();

        const start = self.i;
        while (self.i < self.s.len and self.s[self.i] != '\n' and self.s[self.i] != '#' and self.s[self.i] != ',' and self.s[self.i] != ']') self.i += 1;
        const raw = std.mem.trim(u8, self.s[start..self.i], " \t\r");
        if (raw.len == 0) return error.InvalidToml;
        if (std.mem.eql(u8, raw, "true")) return .{ .boolean = true };
        if (std.mem.eql(u8, raw, "false")) return .{ .boolean = false };

        var buf: [64]u8 = undefined;
        var len: usize = 0;
        for (raw) |ch| {
            if (ch == '_') continue;
            if (len >= buf.len) return error.InvalidToml;
            buf[len] = ch;
            len += 1;
        }
        const num = std.fmt.parseInt(i64, buf[0..len], 10) catch return error.InvalidToml;
        return .{ .integer = num };
    }

    fn parseArray(self: *Parser) Error!Value {
        self.i += 1; // '['
        var list: std.ArrayList(Value) = .empty;
        defer list.deinit(self.a);

        while (true) {
            self.skipInlineSpace();
            if (self.i < self.s.len and self.s[self.i] == '\n') {
                self.i += 1;
                self.line += 1;
                continue;
            }
            if (self.i < self.s.len and self.s[self.i] == '#') {
                while (self.i < self.s.len and self.s[self.i] != '\n') self.i += 1;
                continue;
            }
            if (self.i >= self.s.len) return error.InvalidToml;
            if (self.s[self.i] == ']') {
                self.i += 1;
                break;
            }
            try list.append(self.a, try self.parseValue());
            self.skipInlineSpace();
            if (self.i < self.s.len and self.s[self.i] == ',') {
                self.i += 1;
                continue;
            }
            if (self.i < self.s.len and self.s[self.i] == ']') {
                self.i += 1;
                break;
            }
            return error.InvalidToml;
        }
        return .{ .array = try list.toOwnedSlice(self.a) };
    }

    fn parseString(self: *Parser) Error![]const u8 {
        const quote = self.s[self.i];
        self.i += 1;
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.a);

        while (self.i < self.s.len) {
            const c = self.s[self.i];
            self.i += 1;
            if (c == quote) return out.toOwnedSlice(self.a);
            if (c == '\n') return error.InvalidToml;
            if (quote == '"' and c == '\\') {
                if (self.i >= self.s.len) return error.InvalidToml;
                const e = self.s[self.i];
                self.i += 1;
                switch (e) {
                    'n' => try out.append(self.a, '\n'),
                    'r' => try out.append(self.a, '\r'),
                    't' => try out.append(self.a, '\t'),
                    '"' => try out.append(self.a, '"'),
                    '\\' => try out.append(self.a, '\\'),
                    else => return error.InvalidToml,
                }
                continue;
            }
            try out.append(self.a, c);
        }
        return error.InvalidToml;
    }
};

const testing = std.testing;

test "toml: 基本语法与数组表" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const text =
        \\# 注释
        \\listen = "0.0.0.0"
        \\port = 8610
        \\debug = true
        \\exclude = ["*.tmp", "node_modules"]
        \\
        \\[[servers]]
        \\name = "s1"
        \\url = "http://a:1"
        \\
        \\[[servers]]
        \\name = "s2"
        \\url = "http://b:1"
        \\enabled = false
    ;

    const root = try parse(a, text);

    const Cfg = struct {
        listen: []const u8 = "",
        port: u16 = 0,
        debug: bool = false,
        exclude: []const []const u8 = &.{},
        servers: []const struct {
            name: []const u8 = "",
            url: []const u8 = "",
            enabled: bool = true,
        } = &.{},
    };
    const cfg = try decode(Cfg, a, root);
    try testing.expectEqualStrings("0.0.0.0", cfg.listen);
    try testing.expectEqual(@as(u16, 8610), cfg.port);
    try testing.expect(cfg.debug);
    try testing.expectEqual(@as(usize, 2), cfg.exclude.len);
    try testing.expectEqual(@as(usize, 2), cfg.servers.len);
    try testing.expectEqualStrings("s2", cfg.servers[1].name);
    try testing.expect(!cfg.servers[1].enabled);
    try testing.expect(cfg.servers[0].enabled);
}

test "toml: 点号键与非法输入" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const root = try parse(a, "a.b = 1\n[t]\nx = 2\n");
    try testing.expectEqual(@as(i64, 1), root.get("a").?.table.get("b").?.integer);
    try testing.expectEqual(@as(i64, 2), root.get("t").?.table.get("x").?.integer);

    try testing.expectError(error.InvalidToml, parse(a, "x = "));
    try testing.expectError(error.InvalidToml, parse(a, "x = \"unterminated"));
}

test "toml.decodeInto：snake_case 字段 ↔ PascalCase 键（缺键保留 base、类型不符报错）" {
    const Settings = struct {
        arena: std.heap.ArenaAllocator,
        admin_area: []const u8 = "",
        site_name: []const u8 = "",
        jwt_expire_minutes: i64 = 0,
        enabled: bool = false,
    };

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const root = try parse(a, "AdminArea = \"Pnl8x\"\nSiteName = \"示例\"\n");
    var out: Settings = .{ .arena = std.heap.ArenaAllocator.init(a), .jwt_expire_minutes = 720 };
    try decodeInto(Settings, a, root, &out);

    try testing.expectEqualStrings("Pnl8x", out.admin_area);
    try testing.expectEqualStrings("示例", out.site_name);
    // 缺键保留原值（不是清零）
    try testing.expectEqual(@as(i64, 720), out.jwt_expire_minutes);
    try testing.expect(!out.enabled);

    // 归一化匹配：`adminarea`（任意大小写 / 下划线差异）也认
    const root3 = try parse(a, "adminarea = \"biz\"\n");
    var out3: Settings = .{ .arena = std.heap.ArenaAllocator.init(a) };
    try decodeInto(Settings, a, root3, &out3);
    try testing.expectEqualStrings("biz", out3.admin_area);

    // 类型不符直接报错（不静默吞掉、不写坏字段）
    const bad = try parse(a, "jwt_expire_minutes = \"x\"\n");
    var out4: Settings = .{ .arena = std.heap.ArenaAllocator.init(a) };
    try testing.expectError(error.InvalidToml, decodeInto(Settings, a, bad, &out4));
}

test "toml.copyInto：同形结构搬运（字符串复制、非同名字段保留原值）" {
    const Src = struct { site_name: []const u8, count: i64 };
    const Dest = struct { site_name: []const u8 = "", count: i64 = 0, other: []const u8 = "keep" };

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var out: Dest = .{};
    try copyInto(Dest, a, &out, Src{ .site_name = "站", .count = 7 });
    try testing.expectEqualStrings("站", out.site_name);
    try testing.expectEqual(@as(i64, 7), out.count);
    try testing.expectEqualStrings("keep", out.other);
}
