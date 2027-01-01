# zzig.pki · 证书 / CSR / JWS / ACME 公共件

> 来源：`Pek.Certificate`（2027-01-01 下沉，用户：「要考虑下沉复用哦」）。
> 需要证书相关能力的项目直接 `@import("zzig").pki.xxx`，**不要在项目里再写第二份**。

## 模块一览

| 模块 | 用途 | 关键 API |
|---|---|---|
| `pki.der` | 最小 DER 编码 + 结构校验 | `der.tlv` / `sequence` / `set` / `integer` / `bitString` / `oidTlv` / `time` / `validate` |
| `pki.pem` | PEM 编解码（忽略 CRLF、多段链） | `pem.decodeFirst` / `decodeAll` / `encodeAlloc` |
| `pki.x509` | 证书解析（复用 `std.crypto.Certificate`） | `x509.parse` / `parseChainPem`；`Info.matchesDomain` / `validAt` / `fingerprintHexAlloc` / `serialHexAlloc` |
| `pki.jws` | JWK（EC P-256）指纹 + ES256 扁平 JWS | `jws.Jwk.fromPublicKey` / `thumbprint`；`jws.signFlattened` |
| `pki.csr` | PKCS#10 CSR（ECDSA P-256 + SAN） | `csr.buildDer` / `buildPem` |
| `pki.keyvault` | 私钥静态加密（AES-256-GCM，AAD 防调包） | `keyvault.sealWithNonce` / `seal` / `open`；`keyToHexAlloc` / `keyFromHex` |
| `pki.renewal` | 续期判定 + 下次唤醒时刻 | `renewal.evaluate` / `dueAt` / `sleepSeconds` / `retryDelay` / `nextWakeAt` / `nextSleepSeconds`（多张证书取最小窗口） |
| `pki.acme` | ACME v2 客户端（传输层可注入） | `acme.Client.init` / `ensureDirectory` / `newAccount` / `newOrder` / `getAuthorization` / `respondChallenge` / `finalizeOrder` / `getOrder` / `downloadCertificate` / `revokeCertificate` |
| `pki.http_transport` | `acme.Transport` 的生产实现（**自建最小 HTTPS/1.1 客户端** + **逐地址回退**，读 `Replay-Nonce` / `Location` 响应头） | `http_transport.HttpTransport.init(io, backing, .{})` → `.transport()` |
| `pki.testutil` | 测试夹具：自签证书 DER（仅测试用） | `testutil.selfSignedCert` / `testKeyPair` |

## 最小示例（ACME 签发，脚本化假服务见 `src/pki/acme.zig` 的测试）

```zig
const pki = @import("zzig").pki;

var client = try pki.acme.Client.init(gpa, transport, "https://acme-v02.api.letsencrypt.org/directory", account_kp);
defer client.deinit();

try client.newAccount(&.{}, true);              // kid = Location
const order = try client.newOrder(&.{ "example.com", "*.example.com" });
const authz = try client.getAuthorization(order.authorizations[0]);
const ch = authz.findChallenge("dns-01").?;    // 通配符必须 dns-01
const txt = try pki.acme.dns01TxtValue(gpa, try pki.acme.keyAuthorization(gpa, ch.token, thumbprint));
// …把 TXT 写进 DNS，等生效…
try client.respondChallenge(ch.url);
// 轮询由调用方控制（库内不做阻塞 sleep）：getAuthorization 单次查询
const csr_der = try pki.csr.buildDer(gpa, cert_kp, .{ .common_name = "example.com", .dns_names = &.{"example.com", "*.example.com"} });
try client.finalizeOrder(order, csr_der);
const done = try client.getOrder(order.url);
const chain_pem = try client.downloadCertificate(done.certificate_url);
```

## 口径（踩过的坑）
- **签名**：ES256 是 `r‖s` 64 字节（不是 DER）；`jws.signFlattened` 已处理。
- **JWK 指纹**：RFC 7638 规范 JSON 键序固定 `crv,kty,x,y`，顺序变了指纹就变。
- **POST-as-GET**：ACME 查资源必须 POST 且 payload 为 `""`（不是 GET）。
- **nonce**：每次响应都吃 `Replay-Nonce`；`badNonce` 自动重试一次。
- **轮询不要在库里做**：`getOrder` / `getAuthorization` 只查一次，节奏与上限由调度器控制（禁止阻塞）。
- **`ArenaAllocator` 按值拷贝早于分配 = 泄漏**：`acme.Client.init` 已按「先落地再分配」写。
- **`http_transport` 不走 `std.http.Client`（2027-01-01 修正）**：改为自建最小 HTTPS/1.1（`zzig.tls_client` + 手写请求头/解析），
  并对 DNS 解析出的地址**逐个**做 TCP+TLS 握手、失败换下一个（`HttpTransport.call` → `resolve` → `tryAddress`）。
  只支持 `https://`；`Connection: close` 每请求一条连接；正文支持 `Content-Length` / `chunked` / 读到 EOF，`HEAD` 无体；
  不跟重定向、不压缩、正文上限 `Options.max_body_bytes`（超限 `error.AcmeResponseTooLarge`）；库内不设超时（节奏由调度层控）。
- **`http_transport` 的单测只测纯函数（`buildRequestHead` / `parseResponse` / `parseHeadMeta`）**：在 Windows + Zig 0.17.1 上，
  「进程内起本机 TCP/HTTP 服务端 + HTTP 客户端打过去」会挂死（服务端 accept 后读不到字节；
  换 `std.testing.io` / 独立 `Threaded` / 共用 `Threaded` 都一样）；而同一个服务端用**裸 socket** 客户端是通的。
  所以 HTTP 往返要接**真实 ACME 端点**验证，不要在单测里起回环。
- **调度用 `renewal.nextSleepSeconds`**：多张证书取最小窗口（已进窗口/已过期 → 0），空列表 → `null`（不安排唤醒）；
  期间不扫描、不读盘。

## 真实端点实测（2027-01-01）

| 端点 | 结果 |
|---|---|
| `https://acme.zerossl.com/v2/DV90` | ✅ `ensureDirectory` 解析成功；`newAccount` 收到 HTTP 400 `urn:ietf:params:acme:error:externalAccountRequired`（ZeroSSL 要 EAB，业务要求）→ 证明 **HTTPS 往返 / 响应头 / JWS POST 都通** |
| `https://acme-staging-v02.api.letsencrypt.org/directory`（**直连好 IP** `172.65.46.172` 或 IPv6） | ✅ TLS 握手成功（未改的 std TLS 客户端） |
| 同上端点走 **`HostName.connect`**（`std.http.Client` 内部就用它） | ❌ 多数时候 `TlsAlert fatal handshake_failure` |

- **根因（2027-01-01 实测）**：`HostName.connect` 会把 DNS 解析出的**所有地址并发连一遍**，交出最先 TCP 连上的那个；
  本机网络下 LE 的 7 个 IPv4 边缘地址里有 6 个是坏的（`curl --resolve <ip>` 打它们也是 000，回 alert），
  抢到坏 IP 就 `handshake_failure`。**不是 `std.crypto.tls` 与 LE 不兼容**（去掉 ML-KEM、加 ECDSA 套件都无效；直连好 IP 直接成功）。
- 结论：`pki.http_transport` / `zzig.Http` / `zzig.tls_cert.probe` 都受此影响（都是 `HostName.connect`）。
- **已修复（2027-01-01）**：`pki.http_transport` 改成自建 HTTPS/1.1 + **逐地址回退**后，
  `zig build acme-probe`（`Pek.Certificate`）打 LE staging：
  `OK directory`（`newNonce` / `newAccount` / `newOrder` 三个 URL 都解析出来）→ `OK newAccount`，
  `kid=https://acme-staging-v02.api.letsencrypt.org/acme/acct/404014604`，**退出码 0**。
  实测耗时：整个 `zig build acme-probe`（含编译检查 + 3 次 HTTPS 往返 + 一轮坏 IP 回退）**6331 ms**。
- **逐地址回退已下沉公共层（2027-01-01）**：`net.connect.listAddresses`（IP 字面量直连 / 域名 `HostName.lookup` 拿全量）
  与 `net.connect.connectFallback`（逐个地址 TCP，第一个连上的返回）；`pki.http_transport` 与 `net.tls_cert.probe` 都改用它。
  `tls_cert.probe` 的实测：修前打 LE staging 是 `TlsAlert handshake_failure`，修后 `tls_cert.probe OK`。
  仍走 `HostName.connect` 的只剩 `zzig.Http`（包着 `std.http.Client`，未改）。
- 探测/诊断工具（在 `Pek.Certificate` 仓库）：`zig build acme-probe`（默认 LE staging，`ACME_DIRECTORY=<url>` 可换）、
  `zig build dump-hello`（不联网，打印 ClientHello 结构，`ACME_HOST` 可改 SNI）。
