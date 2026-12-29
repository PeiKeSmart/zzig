---
name: Zig项目规范
description: "Use when: 改 Zig 代码/构建、设计并发模型、做串口或硬件调测时。"
applyTo: "**/*.zig,**/build.zig,**/build.zig.zon"
---

# Zig项目规范（用户级 · 按技术栈按需加载）

## Zig 项目：异步与并发必须进设计（用户偏好 · 全 Zig 项目）

- **每个 Zig 项目在架构阶段就要给异步/并发一个明确结论**（用不用、为什么、什么平台能真异步），不能默认「同步阻塞 + 每连接一线程」就算完。用户 2026-11-12 原话：**「ziglang的实现都必须要考虑异步」**。
- **先分清平台能力，别把「做不了」当「不用考虑」**：Zig 0.17 的 std 在 Windows 上 socket 读是同步 `deviceIoControl`（`operateTimeout` 报 `ConcurrencyUnavailable`），真异步要自己做 **AFD overlapped + IOCP**；POSIX 侧 std 才有 epoll/io_uring。
- **参考 `E:\Code\Zig\lighting`**（`zio` 运行时 + `std.Io` 双后端，Linux io_uring 峰值 710k QPS）：学它的**模型与基准方法论**，不抄代码、不给零依赖项目引 zio。
- **定方案必须给四组实测数**：单请求延迟、长连接 QPS、短连接 QPS、并发连接上限。经验值：每连接一线程 ≈ **86~147 us** 固定成本（创建+销毁；128 KiB 栈优于 16 MiB）；小包协议不关 Nagle 会差 **10 倍**。
- **落地顺序（由易到难）**：① 关 `TCP_NODELAY`（gRPC / WebSocket / 长连接必做）→ ② 线程栈压小 + 线程池化 → ③ 事件驱动（IOCP / epoll）→ ④ 全异步状态机改造。

## 串口 / 硬件调测（用户偏好 · 全项目适用）

- **凡是要用串口调测设备硬件，一律直接用本机的 ZZCOM（`G:\Code\Zig\ZZCOM`），不要临时写脚本、不要装第三方串口工具、不要让用户手工点界面**。用户 2026-11-08 原话：「如果要使用串口来调测设备硬件的话是不是直接使用当前我们这个串口项目」。
- **优先走它的 MCP，让 AI 自己收发**：
  - **stdio**（推荐，客户端直接拉起）：`G:\Code\Zig\ZZCOM\zig-out\bin\zzcom-mcp-x64.exe`（32 位用 `-x86`）。
  - **HTTP**（GUI 内嵌，需 `zzcom.ini` 里 `mcp=1`、`mcp_port`、`mcp_token`）：`POST http://127.0.0.1:<port>/mcp`，头 `Authorization: Bearer <token>`，先 `initialize` 再 `tools/list` / `tools/call`。
  - 工具：`serial_list_ports` / `serial_open` / `serial_close` / `serial_write`（`text` 或 `hex`，`newline` 0无 1CR 2LF 3CRLF）/ `serial_read`（`timeout_ms`、`max_bytes`）/ `serial_status` / `serial_set_lines`（DTR/RTS）。
- **串口是独占资源**：MCP 占用时不要在 GUI 里再开同一个口；需要人工看界面就用 GUI 的同一实例（HTTP MCP），需要脚本/Agent 长时间占用就用 stdio 版。
- **产物缺失先构建**：`zig-out\bin\` 下没有 exe 时在项目根跑 `zig build`（Zig 0.17.0；产物 GUI 子系统、Win7+、不链 libc/UCRT）。
- **开不了口按顺序排查**：`serial_list_ports` 看枚举 → 是否被其它进程占用（`zzcom.log` / `zzcom-mcp.log` 里有具体错误与错误码）→ 再怀疑线序/供电/波特率。
- **报告结论要带实测数据**：实际发送的字节（hex）、收到的原始字节、超时值；不要只写「通信正常」这类无证据结论。

## HTTP 状态码与错误日志（用户偏好 · 全 Zig 项目）

- 用户 **2026-12-29** 原话：「那就应该所有的都不要直接用 200 吧，用 200 会给 seo 搜索引擎错误的信息」；「所有的错误都必须在 zzig 定义的日志文件中显示出来」。
- **按语义给状态码（不要用 200 掩盖错误）**：
  - 找不到资源 / 地址错 / 已下架 → **404**（确认永久移除才用 410）；**不得用 200 软 404**（搜索引擎会当正常页收录）。
  - 服务端故障（读库失败、渲染异常、未捕获错误）→ **500**；给用户看页面可以，但状态码必须是 500 + `noindex`；**禁止 `catch &.{}` / `catch null` 把 DB 错吞成空列表/空页面继续 200** —— 读库失败要 `log.err` 后向上抛（zzig `serverHandler` 统一回 500）。
  - 维护 / 临时不可用 → **503 + `Retry-After`**。
  - 内容真实存在的业务提示（未配置 / 未启用等）可以用 200，但带 `noindex`；它不是「错误伪装 200」。
  - 反代把 4xx/5xx 变成 502（如 nginx `error_page 404 /404.html` 指向失效目标）→ **先修反代配置**，别用 200 绕（用户 2026-12-29 实锤：线上 404 → nginx 502，直连应用是干净 404）。
- **错误必须进 zzig 日志文件**（`Log/yyyy_MM_dd.log`，由 `zzig.Logger` 管理）：业务 `log.err / log.warn`（`log_tag`）与框架 `logger.err` 同一管道；**禁止 `catch {}` / `catch null` / `catch 0` 静默吞错**，至少一条带「做什么 + 为什么（@errorName）+ 上下文（id/路径）」的 warn/err。
- 历史口径（2026-12-21，已收窄为「仅非错误的内容提示」）：用户原话「关键是页面不能用 503 状态码吧，为什么不直接是 200 状态码并显示具体的提示信息？」；反例 TrafficStatistics.Zig `/member/login` 503 提示页 → 被反代变 502。

## 后台 MVC 守卫：统一用 `admin_area.pageGuard`（用户偏好 · 全 Zig MVC 项目）

- **凡是用 `Pek.ZDsMallUI` 的 Zig MVC 项目，后台控制器一律用库的 `admin_area.pageGuard(XxxController, adminOf, action)`**，不许在各控制器里复制一份本地 `guard`（用户 2026-12-22 原话：「接入 YuanJianBangCom 的 `admin_area.pageGuard`（RBAC + 请求级串行锁） 这个应该其他的MVC项目也都要有吧」）。
- `pageGuard` 一次做完：计时起点（`markRequestStart`）/ 区域校验 / **请求级串行锁**（后台共用一条 `zcode.Session` 必须串行）/ 未登录 302（带 `returnUrl`）/ **RBAC 默认恒开**（页面级 + 动作级）。
- 写法：`fn guard(comptime action: ...) ... { return admin_area.pageGuard(XxxController, adminOf, action); }` + `fn adminOf(controller: *XxxController) *admin_area.AdminArea { return controller.ui.admin(); }`；多入口守卫（如 `Fileman` 的 `guardIndex` / `guardEdit` / `guardSave`）同样逐个包 `pageGuard`；单参 `guard(raw, c)` 固定动作的直接 `pageGuard(..., XxxController.index)`。
- **唯一例外**：JSON 接口（如 AI 助手 `POST`、SSE 流）未登录要返回 401 JSON 而不是 302 —— 在 `pageGuard` 外包一层判 `currentUser(c).len == 0`，其余仍走 `pageGuard`；SSE 长连接不要占串行锁。
- 内置「管理员」角色空权限由库启动时 `role_seed.ensureAdminRolePermissions` 按 `Menu` 表补默认（只补空、不覆盖）；其它角色去「角色权限管理」勾。
- 已接入项目（2026-12-22）：`YuanJianBangCom`、`PeiKeSmartCom`、`HaiLinXCom`、`Pek.ZTools`（591-tools/src）、`TrafficStatistics.Zig`。

<!-- 版本：2026.12.29.1（content 变更请递增；本文件按 applyTo 按需加载，勿把细则塞回 "**" 版） -->
