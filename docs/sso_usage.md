# SSO（OAuth2 / OIDC 的 RP 端）使用指南

`zzig.sso` 是**依赖方（RP）**通用件：任何要接「授权码 + PKCE」登录的 Zig 服务都能用。
目标实现是川流云（HLZX.EIP）的 `/sso/*`，但换成标准 OIDC 的 IdP 同样适用。

代码：`src/sso.zig` → `src/sso/{pkce,jwt,client,session}.zig`；单测 `zig test src/sso.zig`（19 项）。

## 能力

| 子模块 | 作用 |
|---|---|
| `sso.pkce` | `randomUrlSafe`（verifier/state/nonce）、`challengeS256`、`verifyS256` |
| `sso.jwt` | HS256 **本地验签**（签名 / exp / aud / typ），只验不签 |
| `sso.client` | IdP 客户端：authorizeUrl / exchangeCode / refresh / userinfo / introspect / logoutUrl |
| `sso.session` | 会话 cookie（HMAC-SHA256）+ `PendingStore`（state → verifier，TTL + 淘汰） |

## 最小接入（浏览器跳转 + 回调）

```zig
const zzig = @import("zzig");

var cli = zzig.sso.Client.init(allocator, io, .{
    .api_base = "https://www.chuanliuyun.com",
    .client_id = "yunjianbang",
    .client_secret = "...",
    .redirect_uri = "https://yjb.example.com/callback",
    .scopes = "openid profile",
});

// /login：生成并暂存 PKCE，302 到授权端点
const verifier = try zzig.sso.pkce.randomUrlSafe(arena, io, 64);
const challenge = try zzig.sso.pkce.challengeS256(arena, verifier);
const state = try zzig.sso.pkce.randomUrlSafe(arena, io, 48);
const nonce = try zzig.sso.pkce.randomUrlSafe(arena, io, 48);
try pending.put(state, verifier, nonce, "/", 300, now);
const url = try cli.authorizeUrl(arena, state, nonce, challenge);

// /callback：校验 state → 换票 → 本地验签 → 问 IdP 要权威身份
const p = pending.take(state, now) orelse return error.BadState;
const r = try cli.exchangeCodeResponse(arena, code, p.verifier);
if (!zzig.sso.client.isSuccess(r.status)) return error.TokenFailed;
const tokens = try zzig.sso.client.parseTokens(arena, r.body);
const claims = try zzig.sso.jwt.verifyHs256(arena, tokens.access_token, client_secret, now);
const info = try cli.userinfo(arena, tokens.access_token);

// 写会话 cookie（里面是 IdP 的 access_token，不签任何令牌）
const cookie = try zzig.sso.session.encode(arena, key, .{
    .access_token = tokens.access_token, .sub = info.sub, .expires_at = claims.exp,
});
const header = try zzig.sso.session.cookieHeader(arena, "app_sess", cookie, ttl, true);
```

## 口径与坑

- **`/sso/token` 响应兼容两种形状**：裸对象与 `{state, info:{…}}` 信封（川流云走后者）。
- **Basic 缓冲必须活到请求返回**：不要把 `Authorization` 的缓冲放在会提前 `defer free`
  的作用域里（`basicAuthAlloc` 返回的串由调用方负责释放）。
- **本地验签只解决「没被换、没过期」**，账号停用/改密只有 IdP 知道：
  建议每 10 分钟调一次 `userinfo` 复核，而不是每个请求都打 IdP。
- **`state` 必须一次性**：`PendingStore.take` 取完即删；同一 `state` 覆盖写时旧值会被释放。
- **不要把 `client_secret` 放进 URL / 下发给浏览器**；换票用 HTTP Basic。
- `logoutUrl` 会真的吊销令牌并跳回白名单地址；只清本站会话就别调它。
