//! PKI / ACME 公共件（证书、CSR、JWS、私钥静态加密、续期判定、ACME v2 客户端）。
//!
//! 来源：`Pek.Certificate`（2027-01-01 按用户要求「要考虑下沉复用」下沉到公共库）。
//! 凡是要「自动证书 / 解析证书 / 签 CSR / 存私钥 / 算续期」的 Zig 项目，直接
//! `@import("zzig").pki.xxx`，**不要在项目里再写第二份**（改公共库 + 回归消费方）。
//!
//! 依赖：只用 `std`（`std.crypto` / `std.json` / `std.http`），不引第三方。
//! 与 `zzig.tls_cert`（握手读叶子证书有效期）互补：那边管「探测别人」，这边管「自己签发与保管」。

pub const der = @import("der.zig");
pub const pem = @import("pem.zig");
pub const x509 = @import("x509.zig");
pub const jws = @import("jws.zig");
pub const csr = @import("csr.zig");
pub const certbuild = @import("certbuild.zig");
pub const keyvault = @import("keyvault.zig");
pub const renewal = @import("renewal.zig");
pub const acme = @import("acme.zig");
/// `acme.Transport` 的生产实现（`std.http.Client` + TLS，读 Replay-Nonce / Location 响应头）。
pub const http_transport = @import("http_transport.zig");
/// 测试夹具（自签证书生成器）：给消费方的单测/回归做「证书字符串」用，不参与运行期。
pub const testutil = @import("testutil.zig");

test {
    _ = der;
    _ = pem;
    _ = x509;
    _ = jws;
    _ = csr;
    _ = certbuild;
    _ = keyvault;
    _ = renewal;
    _ = acme;
    _ = http_transport;
}
