//! RP 的**会话 cookie**（`base64url(json).base64url(HMAC-SHA256)`）与**待完成登录表**。
//!
//! # 为什么不用 JWT
//!
//! 这个 cookie **只在本进程内被自己读**，没有任何第三方要验它 ——
//! 用 JWT 只会让人误以为「这枚令牌可以拿去调别的东西」。两段式签名格式最短，
//! 也把「这是本应用自己的会话」说清楚了。
//!
//! # 为什么不自己签 access_token
//!
//! RP **没有任何签发权**：真令牌只有 IdP 能发。cookie 里装的就是 IdP 发来的
//! `access_token`（外加 `sub` 便于本地查库）。这样即使 RP 被完全攻破，
//! 攻击者拿到的也只是**某个用户那一小段时间**的令牌，而不是「能代表任何人」
//! 的签发能力。
//!
//! # 待完成登录（state → PKCE verifier）
//!
//! 存在进程内（与 IdP 的授权码同一取舍）：单实例足够；多实例部署时把
//! [`PendingStore`] 换成共享存储即可，切换点只有 `put` / `take`。

const std = @import("std");
const compat = @import("../compat.zig");

/// 会话内容。`sub` 是 IdP 的稳定标识（如 `acme:12`），用于本地查成员档案。
pub const Payload = struct {
    access_token: []const u8,
    sub: []const u8 = "",
    expires_at: i64 = 0,
};

/// 用配置里的 `session_secret` 派生 32 字节签名密钥。
///
/// **不要**直接用 secret 原文当密钥：长度不定、可能含编码问题；SHA256 归一化后
/// 正好 32 字节，也避免「短密钥撑起 HMAC」这种弱配置。
pub fn keyFromSecret(secret: []const u8) [32]u8 {
    var key: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(secret, &key, .{});
    return key;
}

/// 生成一个进程级随机密钥（`session_secret` 留空时用：重启即掉登录，最安全）。
pub fn randomKey(io: std.Io) [32]u8 {
    var key: [32]u8 = undefined;
    io.random(&key);
    return key;
}

/// 签名并编码。
pub fn encode(allocator: std.mem.Allocator, key: [32]u8, payload: Payload) ![]u8 {
    var json: std.ArrayList(u8) = .empty;
    defer json.deinit(allocator);
    try json.appendSlice(allocator, "{\"at\":");
    try appendJsonString(&json, allocator, payload.access_token);
    try json.appendSlice(allocator, ",\"sub\":");
    try appendJsonString(&json, allocator, payload.sub);
    const exp_text = try std.fmt.allocPrint(allocator, ",\"exp\":{d}}}", .{payload.expires_at});
    defer allocator.free(exp_text);
    try json.appendSlice(allocator, exp_text);

    const b64 = std.base64.url_safe_no_pad.Encoder;
    const body = try allocator.alloc(u8, b64.calcSize(json.items.len));
    defer allocator.free(body);
    _ = b64.encode(body, json.items);

    var mac: [32]u8 = undefined;
    std.crypto.auth.hmac.sha2.HmacSha256.create(&mac, body, &key);
    const sig = try allocator.alloc(u8, b64.calcSize(mac.len));
    defer allocator.free(sig);
    _ = b64.encode(sig, &mac);

    return std.fmt.allocPrint(allocator, "{s}.{s}", .{ body, sig });
}

/// 校验并解码。签名不对 / 过期 / 格式错一律返回 `null`
/// （**不区分原因**：不给攻击者「签名对了但过期」的探测面）。
pub fn decode(allocator: std.mem.Allocator, key: [32]u8, token: []const u8, now: i64) !?Payload {
    const dot = std.mem.indexOfScalar(u8, token, '.') orelse return null;
    const body = token[0..dot];
    const sig_b64 = token[dot + 1 ..];
    if (body.len == 0 or sig_b64.len == 0) return null;

    const b64 = std.base64.url_safe_no_pad;
    var sig_buf: [32]u8 = undefined;
    const sig_len = b64.Decoder.calcSizeForSlice(sig_b64) catch return null;
    if (sig_len != sig_buf.len) return null;
    b64.Decoder.decode(&sig_buf, sig_b64) catch return null;

    var mac: [32]u8 = undefined;
    std.crypto.auth.hmac.sha2.HmacSha256.create(&mac, body, &key);
    if (!std.crypto.timing_safe.eql([32]u8, mac, sig_buf)) return null;

    // 临时解析走私有 arena；返回给调用方的两个字符串复制到它自己的分配器上。
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();

    const json_len = b64.Decoder.calcSizeForSlice(body) catch return null;
    const json = try scratch.alloc(u8, json_len);
    b64.Decoder.decode(json, body) catch return null;

    const v = std.json.parseFromSliceLeaky(std.json.Value, scratch, json, .{}) catch return null;
    if (v != .object) return null;

    const at = strOf(v.object.get("at")) orelse return null;
    const exp = intOf(v.object.get("exp")) orelse return null;
    if (exp <= now) return null;

    return Payload{
        .access_token = try allocator.dupe(u8, at),
        .sub = try allocator.dupe(u8, strOf(v.object.get("sub")) orelse ""),
        .expires_at = exp,
    };
}

/// 构造 `Set-Cookie` 头的值。
///
/// `HttpOnly`：JS 读不到（XSS 偷不走）；`SameSite=Lax`：够用于跨站跳回，
/// 又挡住跨站表单。`secure` 只在确实全程 HTTPS 时开 —— 本地 http 调试开了就登录不了。
pub fn cookieHeader(
    allocator: std.mem.Allocator,
    name: []const u8,
    value: []const u8,
    max_age_seconds: i64,
    secure: bool,
) ![]u8 {
    return std.fmt.allocPrint(
        allocator,
        "{s}={s}; Path=/; HttpOnly; SameSite=Lax; Max-Age={d}{s}",
        .{ name, value, @max(@as(i64, 0), max_age_seconds), if (secure) "; Secure" else "" },
    );
}

/// 清 cookie 的头值（`Max-Age=0`）。
pub fn clearCookieHeader(allocator: std.mem.Allocator, name: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, "{s}=; Path=/; HttpOnly; SameSite=Lax; Max-Age=0", .{name});
}

fn appendJsonString(out: *std.ArrayList(u8), allocator: std.mem.Allocator, s: []const u8) !void {
    try out.append(allocator, '"');
    for (s) |c| {
        switch (c) {
            '"' => try out.appendSlice(allocator, "\\\""),
            '\\' => try out.appendSlice(allocator, "\\\\"),
            '\n' => try out.appendSlice(allocator, "\\n"),
            '\r' => try out.appendSlice(allocator, "\\r"),
            '\t' => try out.appendSlice(allocator, "\\t"),
            // 其余控制字符（0x00~0x1f，已排除 \t \n \r）
            0...8, 11, 12, 14...0x1f => {
                var buf: [6]u8 = undefined;
                const text = std.fmt.bufPrint(&buf, "\\u{x:0>4}", .{c}) catch unreachable;
                try out.appendSlice(allocator, text);
            },
            else => try out.append(allocator, c),
        }
    }
    try out.append(allocator, '"');
}

fn strOf(v: ?std.json.Value) ?[]const u8 {
    const val = v orelse return null;
    return switch (val) {
        .string => |s| s,
        else => null,
    };
}

fn intOf(v: ?std.json.Value) ?i64 {
    const val = v orelse return null;
    return switch (val) {
        .integer => |x| x,
        else => null,
    };
}

/// 待完成登录：`state` → `{code_verifier, nonce, next}`。
///
/// `verifier` / `nonce` / `next` / key **都必须自己 dupe**：调用方通常传的是
/// 请求 arena 里的切片，请求一结束就失效；直接存下来，下一个请求查到的就是
/// 一块被别人复用的内存（现象：明明同一次登录却报「state 不匹配」）。
pub const PendingStore = struct {
    allocator: std.mem.Allocator,
    mutex: compat.Mutex = .{},
    map: std.StringHashMapUnmanaged(Entry) = .empty,

    const Entry = struct {
        verifier: []u8,
        nonce: []u8,
        next: []u8,
        expires_at: i64,
    };

    /// `take` 的成功结果（调用方拥有内存，需 `deinit`）。
    pub const Pending = struct {
        verifier: []u8,
        nonce: []u8,
        next: []u8,

        pub fn deinit(self: Pending, allocator: std.mem.Allocator) void {
            allocator.free(self.verifier);
            allocator.free(self.nonce);
            allocator.free(self.next);
        }
    };

    pub fn init(allocator: std.mem.Allocator) PendingStore {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *PendingStore) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        var it = self.map.iterator();
        while (it.next()) |e| {
            self.allocator.free(e.key_ptr.*);
            self.allocator.free(e.value_ptr.verifier);
            self.allocator.free(e.value_ptr.nonce);
            self.allocator.free(e.value_ptr.next);
        }
        self.map.deinit(self.allocator);
    }

    /// 记录一次待完成登录（顺手清掉过期项：登录频率低，一次全表扫足够，不做定时任务）。
    pub fn put(
        self: *PendingStore,
        state: []const u8,
        verifier: []const u8,
        nonce: []const u8,
        next: []const u8,
        ttl_seconds: i64,
        now: i64,
    ) !void {
        const a = self.allocator;
        const key = try a.dupe(u8, state);
        errdefer a.free(key);
        const ver = try a.dupe(u8, verifier);
        errdefer a.free(ver);
        const non = try a.dupe(u8, nonce);
        errdefer a.free(non);
        const nxt = try a.dupe(u8, next);
        errdefer a.free(nxt);

        self.mutex.lock();
        defer self.mutex.unlock();

        self.sweepLocked(now);

        // ★ 必须用 `getOrPut` 而不是 `fetchPut`：`HashMap` 更新已有键时**保留旧 key**，
        // 传入的新 key 不会被表持有。用 `fetchPut` 再去 free 返回的旧 key，表里
        // 就留下悬垂指针，`deinit` 时会二次释放（已踩过）。
        const gop = try self.map.getOrPut(a, key);
        if (gop.found_existing) {
            a.free(key); // 表里保留的是旧 key，这个新 key 用不上
            a.free(gop.value_ptr.verifier);
            a.free(gop.value_ptr.nonce);
            a.free(gop.value_ptr.next);
        }
        gop.value_ptr.* = .{
            .verifier = ver,
            .nonce = non,
            .next = nxt,
            .expires_at = now + ttl_seconds,
        };
    }

    /// 取出并删除；过期 / 不存在返回 `null`。
    pub fn take(self: *PendingStore, state: []const u8, now: i64) ?Pending {
        self.mutex.lock();
        defer self.mutex.unlock();

        const kv = self.map.fetchRemove(state) orelse return null;
        const a = self.allocator;
        a.free(kv.key);
        if (kv.value.expires_at <= now) {
            a.free(kv.value.verifier);
            a.free(kv.value.nonce);
            a.free(kv.value.next);
            return null;
        }
        return .{
            .verifier = kv.value.verifier,
            .nonce = kv.value.nonce,
            .next = kv.value.next,
        };
    }

    /// 当前记录数（诊断 / 测试用）。
    pub fn count(self: *PendingStore) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.map.count();
    }

    fn sweepLocked(self: *PendingStore, now: i64) void {
        var dead: std.ArrayList([]const u8) = .empty;
        defer dead.deinit(self.allocator);

        var it = self.map.iterator();
        while (it.next()) |e| {
            if (e.value_ptr.expires_at <= now) {
                dead.append(self.allocator, e.key_ptr.*) catch {};
            }
        }
        for (dead.items) |k| {
            if (self.map.fetchRemove(k)) |kv| {
                self.allocator.free(kv.key);
                self.allocator.free(kv.value.verifier);
                self.allocator.free(kv.value.nonce);
                self.allocator.free(kv.value.next);
            }
        }
    }
};

test "encode/decode 往返（含点号与中文）" {
    const a = std.testing.allocator;
    const key = keyFromSecret("test-secret");
    const tok = try encode(a, key, .{ .access_token = "aa.bb.cc-d_e", .sub = "acme:12", .expires_at = 2_000_000_000 });
    defer a.free(tok);

    const p = (try decode(a, key, tok, 1_900_000_000)) orelse return error.TestExpectedEqual;
    defer {
        a.free(p.access_token);
        a.free(p.sub);
    }
    try std.testing.expectEqualStrings("aa.bb.cc-d_e", p.access_token);
    try std.testing.expectEqualStrings("acme:12", p.sub);
    try std.testing.expectEqual(@as(i64, 2_000_000_000), p.expires_at);
}

test "过期 / 篡改 / 换密钥都解不出来" {
    const a = std.testing.allocator;
    const key = keyFromSecret("k1");
    const tok = try encode(a, key, .{ .access_token = "x", .expires_at = 1000 });
    defer a.free(tok);

    try std.testing.expect((try decode(a, key, tok, 1001)) == null);
    try std.testing.expect((try decode(a, keyFromSecret("k2"), tok, 500)) == null);

    var bad = try a.dupe(u8, tok);
    defer a.free(bad);
    bad[bad.len - 1] = if (bad[bad.len - 1] == 'A') 'B' else 'A';
    try std.testing.expect((try decode(a, key, bad, 500)) == null);

    try std.testing.expect((try decode(a, key, "nonsense", 500)) == null);
}

test "PendingStore 正常取出 / 过期 / 复用不泄漏" {
    const a = std.testing.allocator;
    var store = PendingStore.init(a);
    defer store.deinit();

    try store.put("st1", "ver1", "non1", "/", 300, 1000);
    try std.testing.expectEqual(@as(usize, 1), store.count());

    const p = store.take("st1", 1100) orelse return error.TestExpectedEqual;
    defer p.deinit(a);
    try std.testing.expectEqualStrings("ver1", p.verifier);
    try std.testing.expectEqualStrings("non1", p.nonce);
    try std.testing.expectEqualStrings("/", p.next);
    try std.testing.expectEqual(@as(usize, 0), store.count());

    // 过期
    try store.put("st2", "ver2", "non2", "", 300, 1000);
    try std.testing.expect(store.take("st2", 1400) == null);
    try std.testing.expectEqual(@as(usize, 0), store.count());

    // 同 state 覆盖：不能泄漏、也不该保留两个
    try store.put("st3", "v-old", "n-old", "", 300, 2000);
    try store.put("st3", "v-new", "n-new", "", 300, 2001);
    try std.testing.expectEqual(@as(usize, 1), store.count());
    const q = store.take("st3", 2002) orelse return error.TestExpectedEqual;
    defer q.deinit(a);
    try std.testing.expectEqualStrings("v-new", q.verifier);
}

test "cookieHeader 属性齐全、clear 置零" {
    const a = std.testing.allocator;
    const h = try cookieHeader(a, "yjb", "abc", 3600, true);
    defer a.free(h);
    try std.testing.expect(std.mem.indexOf(u8, h, "HttpOnly") != null);
    try std.testing.expect(std.mem.indexOf(u8, h, "SameSite=Lax") != null);
    try std.testing.expect(std.mem.indexOf(u8, h, "Max-Age=3600") != null);
    try std.testing.expect(std.mem.indexOf(u8, h, "Secure") != null);

    const c = try clearCookieHeader(a, "yjb");
    defer a.free(c);
    try std.testing.expect(std.mem.indexOf(u8, c, "Max-Age=0") != null);
}
