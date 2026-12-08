//! OAuth2 / OIDC **RP（依赖方）** 通用件（Zig）。
//!
//! 起因：川流云（HLZX.EIP）SSO 接入时，开放平台门户（Rust 主项目旁的 Zig 子工程）
//! 与云建帮社区都要实现同一套「授权码 + PKCE + 会话 cookie」。
//! 按「同一逻辑出现第二份就下沉」的约定，统一放进 zzig：
//!
//! | 子模块 | 作用 |
//! |---|---|
//! | [`pkce`] | `code_verifier` / `S256` 挑战、`state` / `nonce` 随机串 |
//! | [`jwt`] | HS256 JWT **本地验签**（只验不签，用于每请求廉价校验） |
//! | [`client`] | IdP 客户端：authorize / token / refresh / userinfo / introspect / logout |
//! | [`session`] | 会话 cookie 签名/验签 + `PendingStore`（state → verifier） |
//!
//! 刻意**不做**的事：
//! - 不签 access_token / id_token（RP 没有签发权）；
//! - 不做 RSA 验签（Zig 侧没有 PKCS#1 v1.5，自己写等于自己造密码学）；
//! - 不持有全局状态（随机数与网络 IO 都由调用方传 `std.Io`）。

pub const pkce = @import("sso/pkce.zig");
pub const jwt = @import("sso/jwt.zig");
pub const client = @import("sso/client.zig");
pub const session = @import("sso/session.zig");

pub const Client = client.Client;
pub const Options = client.Options;
pub const Tokens = client.Tokens;
pub const UserInfo = client.UserInfo;
pub const Claims = jwt.Claims;
pub const PendingStore = session.PendingStore;
pub const Session = session.Payload;

// 跨文件 import 的 test 块不会被自动收集；以本文件为根跑单测时靠这里拉进来。
test {
    _ = @import("sso/pkce.zig");
    _ = @import("sso/jwt.zig");
    _ = @import("sso/session.zig");
    _ = @import("sso/client.zig");
}
