const std = @import("std");

/// 进程工具（外部命令执行、输出读取）
pub const Process = @import("process/process.zig");

/// 字符串处理
pub const Strings = @import("string/strings.zig");

/// 结构化日志处理（支持多级别、时间戳、跨平台）
pub const Logger = @import("logs/logger.zig");

/// 带固定前缀的日志门面：`zzig.log_tag.Tagged("[name]")` → `log.info(...)`（前缀编译期拼好）
pub const log_tag = @import("logs/tag.zig");

/// 异步日志处理（高性能、无阻塞、适用于高并发场景）
pub const AsyncLogger = @import("logs/async_logger.zig");

/// 异步日志配置文件支持
pub const AsyncLoggerConfig = @import("logs/async_logger_config.zig");

/// 随机数处理
pub const Randoms = @import("random/randoms.zig");

/// 文件及文件夹处理
pub const File = @import("file/file.zig");

/// HTTP、表单编码与压缩响应辅助
pub const Http = @import("http/http.zig");
/// `multipart/form-data` 解析（文件上传：导入 Excel / 头像）
pub const multipart = @import("http/multipart.zig");

/// HTTP 增强工具（重试机制、表单处理、网络错误处理）
pub const HttpEnhanced = @import("http/enhanced.zig");

/// 极简 HTTP/1.1 服务端（监听+线程+上限；鉴权/限流在业务层）
pub const http_server = @import("http/server.zig");
/// 明文 HTTP/1.1 **客户端侧**基础件：keep-alive 连接池（带计数）+ 响应头解析 + 读缓冲 +
/// chunked 增量解码 + 「能不能还池」判定（不含 TLS / h2）
pub const http_client = @import("http/client.zig");
/// HTTP 流式响应契约（SSE 等 chunked 长连接）
pub const http_stream = @import("http/stream.zig");

/// Web 应用栈（对齐 ASP.NET Core / DH.RustBase 的 MVC 约定）
///
/// - `web.App`：装配路由 + 控制器 + 视图 + 静态资源，并桥接 `http_server`；
/// - `web.Controller`：动作分发 `/{prefix}/{action}` + 参数绑定（路由→查询→表单→JSON）；
/// - `web.view`：Razor 子集视图引擎（`Views/{Controller}/{Action}.cshtml`、`Areas/{Area}/Views`、
///   布局/分区/Partial、模板缓存）；
/// - `web.static_files`：`wwwroot` 静态资源（MIME / 默认文档 / ETag 304 / 目录穿越防护 /
///   区域多根 / 嵌入资源 / SPA 回退）；
/// - `web.Value`：视图模型值（对象/列表/标量 + JSON 解析/序列化 + C# 口径文本化）。
///
/// 用法：
/// ```zig
/// var app = try zzig.web.App.init(allocator, io, .{});
/// defer app.deinit();
///
/// var home = try zzig.web.Controller.init(allocator, io, "home");
/// defer home.deinit();
/// try home.get("index", HomeController.index);
/// try app.mountController(&home);
///
/// try app.run("127.0.0.1", 8080, .{});
/// ```
pub const web = struct {
    pub const router = @import("http/router.zig");
    pub const controller = @import("http/controller.zig");
    pub const view = @import("http/view.zig");
    pub const static_files = @import("http/static_files.zig");
    pub const value = @import("http/value.zig");
    /// schema.org / JSON-LD 构造器（Article / CollectionPage + BreadcrumbList）
    pub const structured_data = @import("http/structured_data.zig");
    /// SEO head 组装（C# `PekHtmlHelper` 的等价物：title/desc/keywords 分片累加 + canonical/hreflang/og/twitter）
    pub const pek_html = @import("http/pek_html.zig");
    /// 本机 HTTP 头探针（真发请求 + 抠 <head> 事实：SEO 体检 / 上线自检）
    pub const head_probe = @import("http/head_probe.zig");
    /// 通用页面基建（区域路由 / 规范地址 / 安全头 / 简版错误页 / 耗时占位）
    pub const page_kit = @import("http/page_kit.zig");
    /// 随包资源（视图推 <96><101> 静态清单 / 校验 / .gz 预压缩 / ?v= 指纹）
    pub const assets = @import("http/assets.zig");
    /// 机器可读资源（robots.txt / sitemap.xml / llms.txt 的纯文本生成）
    pub const machine_resources = @import("http/machine_resources.zig");
    /// 图形验证码（内存 TTL 存储 + SVG 渲染，一次性消费，零第三方依赖）
    pub const captcha = @import("http/captcha.zig");
    /// `multipart/form-data` 解析（文件上传：导入 Excel / 头像）
    pub const multipart = @import("http/multipart.zig");
    pub const App = @import("http/web.zig").App;
    pub const Options = @import("http/web.zig").Options;

    pub const Value = @import("http/value.zig").Value;
    pub const Field = @import("http/value.zig").Field;
    pub const ObjectBuilder = @import("http/value.zig").ObjectBuilder;
    pub const Ctx = @import("http/router.zig").Ctx;
    pub const Request = @import("http/router.zig").Request;
    pub const Response = @import("http/router.zig").Response;
    pub const Handler = @import("http/router.zig").Handler;
    pub const handler = @import("http/router.zig").handler;
    pub const middleware = @import("http/router.zig").middleware;

    pub const Controller = @import("http/controller.zig").Controller;
    pub const ActionResult = @import("http/controller.zig").ActionResult;
    pub const arg = @import("http/controller.zig").arg;
    pub const argInt = @import("http/controller.zig").argInt;
    pub const argBool = @import("http/controller.zig").argBool;
    pub const jsonResult = @import("http/controller.zig").jsonResult;
    /// C# `DGResult` 兼容输出（PascalCase + `WriteIndented` + 非 ASCII 转义）。
    pub const DGResult = @import("http/dg_result.zig");
    pub const viewResult = @import("http/controller.zig").viewResult;
    pub const viewNamed = @import("http/controller.zig").viewNamed;

    pub const ViewRenderer = @import("http/view.zig").ViewRenderer;
    pub const ComponentRegistry = @import("http/view.zig").ComponentRegistry;
    pub const ComponentContext = @import("http/view.zig").ComponentContext;
    pub const ComponentResult = @import("http/view.zig").ComponentResult;
    pub const ComponentFn = @import("http/view.zig").ComponentFn;
    pub const StaticFiles = @import("http/static_files.zig").StaticFiles;
};

/// 网络工具（CIDR 解析、IP 处理、接口检测）
pub const Net = @import("net/net.zig");
/// 控制台工具（UTF-8 编码、ANSI 颜色支持、跨平台兼容）
pub const Console = @import("console/console.zig");

/// 菜单与输入读取工具（跨平台、支持默认值、零外部依赖）
pub const Menu = @import("menu/menu.zig");

/// 单键输入工具（跨平台、无需按 Enter、支持 Windows / Linux / macOS）
pub const Input = @import("input/input.zig");

/// MPMC 队列（多生产者多消费者无锁队列）
pub const MPMCQueue = @import("logs/mpmc_queue.zig").MPMCQueue;

/// 结构化日志（JSON 格式）
pub const StructuredLog = @import("logs/structured_log.zig");

/// 性能剖析器（零开销、采样模式、热点识别）
pub const profiler = struct {
    pub const Profiler = @import("profiler/profiler.zig").Profiler;
    pub const ProfilerConfig = @import("profiler/profiler.zig").ProfilerConfig;
    pub const Metrics = @import("profiler/profiler.zig").Metrics;
};

/// Zig 版本兼容辅助
pub const compat = @import("compat.zig");

/// 星尘（Pek.RAgent）本地控制接口：定位/解析其配置、查托管列表、请求重启。
/// 端口与协议都从星尘配置读，不写死 5501（2026-12-03 线上踩坑）。
pub const staragent = @import("staragent.zig");

/// 显式 io 文件工具（多线程/服务端场景，不走进程级 currentIo）
pub const fsio = @import("file/fsio.zig");

/// 路径安全与 glob 匹配（排除规则通用）
pub const glob = @import("file/glob.zig");

/// URL 查询串编解码
pub const url = @import("net/url.zig");

/// Cookie 请求头解析（`Cookie: a=1; b=2`）
pub const cookie = @import("net/cookie.zig");

/// OAuth2 / OIDC **RP** 通用件：PKCE、HS256 本地验签、IdP 客户端、会话 cookie、待完成登录表。
/// 面向川流云（HLZX.EIP）SSO，但任何标准授权码流程都能用。
pub const sso = @import("sso.zig");
/// TOTP / HOTP（2FA 动态口令，RFC 6238）通用件。
pub const totp = @import("totp.zig");

/// 原生 socket 读超时（Windows AFD / POSIX setsockopt）+ TCP_NODELAY
pub const socket_timeout = @import("net/socket_timeout.zig");
/// `Accept-Language` 解析与语言挑选（多语言站点的通用能力）
pub const accept_language = @import("net/accept_language.zig");

/// 主机:端口 解析（"host:port" / "[::1]:7302"）→ HostPort / IpAddress
pub const hostport = @import("net/hostport.zig");

/// 带超时的 TCP connect（显式传 io；Windows 不支持 `ConnectOptions.timeout`，会 panic）
pub const connect = @import("net/connect.zig");

/// 长度前缀帧长连接件（`[u32 len][payload]`，Conn 持读写缓冲）
pub const framing = @import("net/framing.zig");

/// 命令行参数小工具（`--key=value`）：flagValue / flagInt
pub const cli_args = @import("cli/args.zig");
/// URL 规范化（SEO：同一内容只能有一个地址；前缀与后缀由调用方给）
pub const url_canon = @import("net/url_canon.zig");
/// 同步 WebSocket 客户端（RFC 6455 握手 + 帧收发；SurrealDB 驱动等同步调用方用）。
pub const websocket = @import("net/websocket.zig");
/// TLS 证书到期探测（握手读叶子证书 notBefore/notAfter，不做信任链校验）
pub const tls_cert = @import("net/tls_cert.zig");

/// ASCII 大小写不敏感的前缀/后缀/子串判定
pub const ascii = @import("text/ascii.zig");

/// 人民币金额转大写（财税口径：整数分运算、零的规则与银行写法一致）
pub const rmb = @import("text/rmb.zig");

/// 汉字转拼音（**显示口径**，EzPinyin 兼容：小写 + 词组消歧；拼音码请用 `zcode.pinyin`）
pub const pinyin = @import("text/pinyin.zig");

/// 联系方式类文本：手机号 / 邮箱校验与脱敏（账号体系通用件）
pub const contact = @import("text/contact.zig");

/// 哈希小工具（SHA-256 十六进制、常量时间比较）
pub const hash = @import("crypto/hash_util.zig");

/// 口令散列（`$算法$盐$散列`，与 C# `NewLife.Security.SaltPasswordProvider` / Rust `dhrust::sign::password` 字节级互通）
/// 来源：Pek.SSO `src/password.zig`（2027-01-01 下沉到公共库）；算法 md5 / sha1 / sha512 / md5+sha1 / md5+sha512。
pub const password = @import("crypto/password.zig");

/// RSA PKCS#1 v1.5 签名/验签（SHA-1/256/384/512；支付宝 RSA2、微信支付 APIv3 用）。
/// 来源：WuKong-Lite `src/tools/rsa.zig`（同一套实现下沉到公共库，避免各项目再写一份）。
pub const rsa_pkcs1 = @import("crypto/rsa_pkcs1.zig");

/// KeeLoq 分组密码（HCS30x 跳码遥控 / RKE：64 位密钥、528 轮；64 位分组与 32 位跳码两种口径）
pub const keeloq = @import("crypto/keeloq.zig");

/// 滚动码防重放校验器（配合 `keeloq`：前跳/迟到/重放/超窗/失败锁定；窗口位图零分配）
pub const rolling = @import("crypto/rolling_code.zig");

/// HCS30x 载荷层（明文 fix / 32 位跳码 / 判别位 / 计数器的拆分合并；不含 RF 时序与位序）
pub const hcs30x = @import("crypto/hcs30x.zig");

/// PKI / ACME 公共件（DER / PEM / X.509 / JWS(ES256) / CSR / 私钥加密 / 续期判定 / ACME v2 客户端）
/// 来源：Pek.Certificate `src/*`（2027-01-01 下沉到公共库）；项目里不要再写第二份。
pub const pki = @import("pki/pki.zig");

/// QR 码生成（纯 Zig，零依赖：容量选版 / 掩码 / SVG 渲染）
pub const qr = @import("image/qr.zig");
/// Data Matrix 生成（复用 `qr.Matrix` 与同一套 SVG 渲染口径）
pub const datamatrix = @import("image/datamatrix.zig");

/// 线程相关：定时器、弹性线程池、Cron
pub const threading = struct {
    pub const timer = @import("threading/timer.zig");
    /// 定时器调度器（多分组）：`start` / `startNamed` / `createNamed` / `get` / `shutdownAll`
    pub const Scheduler = timer.Scheduler;
    pub const Timer = timer.Timer;
    pub const TimerTracer = timer.Tracer;
    pub const createScheduler = timer.createNamed;
    pub const getScheduler = timer.get;
    pub const shutdownSchedulers = timer.shutdownAll;
    /// 轻量级 Cron 表达式（秒 分 时 日 月 周，周支持 #n / #Ln）
    pub const cron = @import("threading/cron.zig");
    pub const Cron = cron.Cron;
    /// 弹性线程池：**短任务**才走池；长连接/流式请用独立线程 + `markAsLongTask()`
    pub const pool = @import("threading/pool.zig");
    pub const Pool = pool.Pool;
    pub const PoolOptions = pool.Options;
    pub const markAsLongTask = pool.markAsLongTask;
    /// 通用定时作业注册表（**与存储无关**）：任务注册 + 全量同步 + 执行后回调
    pub const jobs = @import("threading/jobs.zig");
    pub const JobRegistry = jobs.Registry;
    pub const JobSpec = jobs.JobSpec;
    pub const JobOutcome = jobs.Outcome;
    pub const JobTask = jobs.Task;
};

/// 企业微信机器人 Webhook 推送
pub const wecom = @import("wecom/wecom.zig");

/// Office 文档（最小可靠实现）：xlsx 导出/模板（inlineStr，不引第三方库）
pub const office = struct {
    pub const xlsx = @import("office/xlsx.zig");
    pub const XlsxWriter = xlsx.Writer;
    pub const XlsxCell = xlsx.Cell;
};

/// 配置：TOML 子集解析 + 文本热加载（版本戳 / 原子写 / 缺失生成）
pub const config = struct {
    pub const toml = @import("config/toml.zig");
    /// TOML 模板渲染（带注释；声明表驱动，注释与键值写在同一处）
    pub const toml_template = @import("config/toml_template.zig");
    /// 文本级键读写（保留注释与其它行；面板回写单个开关用）
    pub const text_keys = @import("config/text_keys.zig");
    /// 配置热加载（stat 节流 + 解析失败保旧 + 版本宽限回收 + 请求中间件）
    pub const hot = @import("config/hot.zig");
    pub const FileText = @import("config/file.zig").FileText;
    pub const FileOptions = @import("config/file.zig").Options;
    pub const getStamp = @import("config/file.zig").getStamp;
    /// 配置自愈（坏文件备份为 `.bad` 后按模板重建，避免服务被坏配置永久卡死）
    pub const selfheal = @import("config/selfheal.zig");
};

/// 托管环境契约（启动期致命原因落盘 + 配置未就绪的向导模式）
pub const host = struct {
    pub const startup = @import("host/startup.zig");
};

/// 动态队列（自动扩容的 SPSC 队列）
pub const logs = struct {
    /// 日志级别与行格式的**单一来源**（对齐 DH.NCore `LogLevel` / `Setting.LogLineFormat`）
    pub const level = @import("logs/level.zig");

    pub const DynamicQueue = @import("logs/dynamic_queue.zig").DynamicQueue;
    pub const DynamicQueueConfig = @import("logs/dynamic_queue.zig").DynamicQueueConfig;

    /// 日志轮转管理器（多策略轮转 + 异步压缩）
    pub const RotationManager = @import("logs/rotation_manager.zig").RotationManager;
    pub const AdvancedRotationConfig = @import("logs/rotation_manager.zig").AdvancedRotationConfig;
    pub const RotationStrategy = @import("logs/rotation_manager.zig").RotationStrategy;

    /// DH.RustBase 风格文本日志（按天文件 + 行格式 + 控制台着色）
    pub const TextFileLog = @import("logs/text_file_log.zig").TextFileLog;
    pub const TextLogOptions = @import("logs/text_file_log.zig").Options;
    pub const formatLine = @import("logs/text_file_log.zig").formatLine;
    pub const parseLevel = @import("logs/text_file_log.zig").parseLevel;
};

/// JSON 解析器（JSMN-like，流式解析，紧凑格式，SIMD 优化）
pub const json = struct {
    /// 从 jsmn_zig 模块导入所有核心类型
    const jsmn = @import("json/jsmn_zig.zig");
    pub const Helpers = @import("json/helpers.zig");
    pub const Query = @import("json/query.zig");

    /// JSON 解析器主类型（根据配置生成）
    pub const Jsmn = jsmn.Jsmn;

    /// JSON 解析器配置结构
    pub const Config = jsmn.Config;

    /// 默认配置（紧凑格式，SIMD 优化，完整功能）
    pub const jsmn_default_config = jsmn.jsmn_default_config;

    /// JSON 解析器构建器（支持链式配置）
    pub const JsonParser = jsmn.Jsmn(jsmn.jsmn_default_config()).JsonParser;

    /// JSON 查询错误类型
    pub const QueryError = Query.Error;

    /// JSON 查询器类型
    pub const JsonQuery = Query.JsonQuery;

    /// **一次解析、多次取值**（同一份 JSON 取多个字段时用它；
    /// `JsonQuery` 每次 get 都会重新解析）
    pub const JsonDoc = Query.JsonDoc;

    /// 便捷函数：使用默认配置创建解析器实例
    pub fn createParser() type {
        return Jsmn(jsmn_default_config());
    }

    /// 便捷函数：为嵌入式环境创建解析器（紧凑模式，无 SIMD）
    pub fn createEmbeddedParser() type {
        return Jsmn(.{
            .compact_tokens = true,
            .use_simd = false,
            .tiny_mode = true,
            .enable_helpers = false,
        });
    }

    /// 便捷函数：为桌面/服务器创建解析器（标准格式，SIMD 优化）
    pub fn createDesktopParser() type {
        return Jsmn(.{
            .compact_tokens = false,
            .use_simd = true,
            .tiny_mode = false,
            .enable_helpers = true,
        });
    }

    /// 便捷函数：快速从 JSON 中提取字符串值
    pub fn quickGetString(allocator: std.mem.Allocator, json_str: []const u8, key: []const u8) Query.Error![]u8 {
        return Query.quickGetString(allocator, json_str, key);
    }

    /// 便捷函数：从 JSON 数组中查找并提取字符串值
    pub fn quickGetStringFromArray(
        allocator: std.mem.Allocator,
        json_str: []const u8,
        options: struct {
            array_key: []const u8 = "",
            match_key: []const u8,
            match_value: []const u8,
            target_key: []const u8,
        },
    ) Query.Error![]u8 {
        return Query.quickGetStringFromArray(allocator, json_str, .{
            .array_key = options.array_key,
            .match_key = options.match_key,
            .match_value = options.match_value,
            .target_key = options.target_key,
        });
    }

    /// 便捷函数：JSON 字符串转义反转
    pub fn unescapeJsonStringAlloc(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
        return Helpers.unescapeJsonStringAlloc(allocator, s);
    }
};

/// XML 处理模块（解析 + 写入 + DOM，纯 Zig 实现，无外部依赖）
///
/// 三层 API：
///   1. 底层扫描器  xml.Scanner         — 无分配、字节级扫描，适合嵌入式
///   2. 流式读取器  xml.Reader          — 事件驱动，SAX 风格，适合大文件
///   3. DOM 树      xml.Dom             — 解析后可随机访问，适合一般用途
///
/// 便捷函数：
///   xml.parse(alloc, src)             — 内存切片 → DOM Document
///   xml.parseFile(alloc, path)        — 文件路径 → DOM Document
///   xml.createWriter(alloc, out, opt) — 创建 XML Writer
///   xml.createAllocatingWriter(alloc, out, opt) — 为 std.Io.Writer.Allocating 创建安全 XML Writer
///   xml.writeToFile(doc, alloc, path, opt) — DOM→文件
///   xml.writeToFileStreaming(doc, alloc, path, opt) — DOM→流式文件写出
///   xml.Dom.documentWriteToFileStreaming(doc, alloc, path, opt) — DOM 命名空间下的流式文件写出
///   xml.writeContentToFile(alloc, path, opt, ctx, fn) — callback 风格 XML→文件
///   xml.writeContentToFileStreaming(alloc, path, opt, ctx, fn) — callback 风格 XML→流式文件
///   xml.WriterImpl.writeToFileStreaming(...) — callback 风格 XML→流式文件写出
///   xml.toString(doc, alloc, opt)     — DOM→字符串
pub const xml = @import("xml/xml.zig");

/// 通用字符串缓冲（`std.Io.Writer.Allocating` 封装：零碎拼接少一次临时分配）
pub const Buf = @import("text/buf.zig").Buf;

/// GUID / UUID（RFC 4122 v4 文本；`guidAlloc` / `guidInto` / `isValid`）
pub const Guid = @import("string/guid.zig");
/// C# `DGResult` 兼容输出（PascalCase + `WriteIndented` + 非 ASCII 转义）；
/// **要让 C# 老调用方继续能解析时才用**，普通新接口用 `web.jsonResult` 即可。
pub const DGResult = @import("http/dg_result.zig");
/// 通用十进制（尾数 + 缩放因子；解析/格式化/精确比较，不含算术）
pub const Decimal = @import("number/decimal.zig").Decimal;

/// 通用日期时间（无时区；`YYYY-MM-DD HH:MM:SS.fffffff` 文本口径；含当前时间/Unix 换算）
pub const DateTime = @import("time/datetime.zig").DateTime;

/// 数据库通用层：值模型 + 驱动。与具体 ORM 无关，任何要读写数据库的项目都可复用。
pub const db = struct {
    /// 字段值模型（Null/Bool/Int/Float/Decimal/Text/Blob/DateTime + 跨类型取值 + SQL 字面量）
    pub const Value = @import("db/value.zig").Value;
    /// SQLite 驱动（动态加载 `sqlite3.dll` / `winsqlite3.dll`，不链 libc）
    pub const sqlite = @import("db/sqlite.zig");
    /// SQLite **静态链接**函数表（消费方把 `sqlite3.c` 编进可执行文件后用 `sqlite.registerStatic(…)` 注册）。
    /// 用途：musl 全静态二进制没有动态加载器，`dlopen` 必然失败。
    pub const sqlite_static = @import("db/sqlite_static.zig");
    /// MySQL 驱动（纯 wire protocol，不依赖 libmysqlclient）
    pub const mysql = @import("db/mysql.zig");
    /// PostgreSQL 驱动（协议 3.0，纯 wire protocol，不依赖 libpq）
    pub const postgres = @import("db/postgres.zig");
    /// SQL Server 驱动（TDS 7.4，纯 wire protocol，不依赖 ODBC / sqlncli）
    pub const tds = @import("db/tds.zig");
    /// TDengine 驱动（REST `/rest/sql`，不依赖 libtaos）
    pub const tdengine = @import("db/tdengine.zig");
    /// InfluxDB 驱动（HTTP：Line Protocol 写入 + Flux/InfluxQL 查询）
    pub const influxdb = @import("db/influxdb.zig");
    /// ClickHouse 驱动（HTTP 8123，`default_format=JSONCompact`）
    pub const clickhouse = @import("db/clickhouse.zig");
    /// SurrealDB 驱动（HTTP `/sql`，SurrealQL 原生语法，默认端口 8000）
    pub const surreal = @import("db/surreal.zig");
    /// MongoDB 驱动（OP_MSG 线协议 + SCRAM-SHA-256；文档 API）
    pub const mongodb = @import("db/mongodb.zig");
    /// BSON 编解码（MongoDB 文档表示）
    pub const bson = @import("db/bson.zig");
    /// DuckDB 驱动（嵌入式，动态加载 duckdb.dll / libduckdb.so）
    pub const duckdb = @import("db/duckdb.zig");
    /// Oracle 驱动（OCI 动态加载 oci.dll / libclntsh.so，不链客户端库）
    pub const oracle = @import("db/oracle.zig");
    /// ODBC 驱动（动态加载 odbc32.dll / libodbc.so；覆盖 Access / SqlCe / DB2 / HANA / Firebird / 达梦 / IRIS）
    pub const odbc = @import("db/odbc.zig");
    /// 结果集行（各驱动共用）
    pub const Row = @import("db/row.zig").Row;
};

/// 可复用的 TLS 客户端（上游 `std.crypto.tls.Client` 补丁版；供各协议自行套 stream）
pub const tls_client = @import("db/tls_client.zig");
/// 便捷别名：`zzig.sqlite` == `zzig.db.sqlite`
pub const sqlite = db.sqlite;
/// 便捷别名：`zzig.mysql` == `zzig.db.mysql`
pub const mysql = db.mysql;
/// 便捷别名：`zzig.postgres` == `zzig.db.postgres`
pub const postgres = db.postgres;
/// 便捷别名：`zzig.tds` == `zzig.db.tds`
pub const tds = db.tds;
/// 便捷别名：`zzig.tdengine` == `zzig.db.tdengine`
pub const tdengine = db.tdengine;
/// 便捷别名：`zzig.influxdb` == `zzig.db.influxdb`
pub const influxdb = db.influxdb;
/// 便捷别名：`zzig.clickhouse` == `zzig.db.clickhouse`
pub const clickhouse = db.clickhouse;
/// 便捷别名：`zzig.surreal` == `zzig.db.surreal`
pub const surreal = db.surreal;
/// 便捷别名：`zzig.mongodb` == `zzig.db.mongodb`
pub const mongodb = db.mongodb;
/// 便捷别名：`zzig.bson` == `zzig.db.bson`
pub const bson = db.bson;
/// 便捷别名：`zzig.duckdb` == `zzig.db.duckdb`
pub const duckdb = db.duckdb;
/// 便捷别名：`zzig.oracle` == `zzig.db.oracle`
pub const oracle = db.oracle;
/// 便捷别名：`zzig.odbc` == `zzig.db.odbc`
pub const odbc = db.odbc;

/// 动态库加载（Windows 无 `std.DynLib`，嵌入式驱动都走这里）
pub const dyn = @import("dyn.zig");

/// 退出信号接入（可移植：Windows `SetConsoleCtrlHandler` + POSIX `sigaction`）
///
/// 信号只负责「喊停」（置标志），**收尾在主循环里做**；`sleepInterruptible` 让长睡眠
/// 能被打断（否则 idle 睡 300 秒时按 Ctrl+C 要等 5 分钟才退）。
pub const shutdown = @import("shutdown.zig");

/// ZIP 归档（store / deflate 两种方法；写多条目 + 读回）
pub const zip = @import("archive/zip.zig");
// 跨模块 import（test.zig → zzig 模块）不会收集。build.zig 里 `zzig-module-tests`
// 以本文件为根，靠这里把它们拉进来，否则驱动单测形同虚设。
test {
    // 日志：级别/行格式/文件头（未在此列出的文件，其 test 块不会被收集）
    _ = @import("logs/level.zig");
    _ = @import("logs/logger.zig");

    _ = @import("db/value.zig");
    _ = @import("db/row.zig");
    _ = @import("db/sqlite.zig");
    _ = @import("db/mysql.zig");
    _ = @import("db/mysql_loopback_test.zig");
    _ = @import("db/postgres.zig");
    _ = @import("db/postgres_loopback_test.zig");
    _ = @import("db/tds.zig");
    _ = @import("db/tds_loopback_test.zig");
    _ = @import("db/tdengine.zig");
    _ = @import("db/influxdb.zig");
    _ = @import("db/clickhouse.zig");
    _ = @import("db/surreal.zig");
    _ = @import("db/mongodb.zig");
    _ = @import("db/mongodb_loopback_test.zig");
    _ = @import("db/bson.zig");
    _ = @import("db/duckdb.zig");
    _ = @import("db/oracle.zig");
    _ = @import("db/odbc.zig");
    _ = @import("dyn.zig");
    _ = @import("shutdown.zig");
    _ = @import("db/inline.zig");
    _ = @import("db/http_loopback_test.zig");
    _ = @import("archive/zip.zig");
    _ = @import("http/server.zig");
    _ = @import("http/client.zig"); // 明文 HTTP/1.1 客户端侧：连接池 + 读缓冲 + 头解析 + chunked（漏了这里则其单测从不执行）
    _ = @import("http/value.zig");
    _ = @import("http/router.zig");
    _ = @import("http/static_files.zig");
    _ = @import("http/view.zig");
    _ = @import("http/controller.zig");
    _ = @import("http/web.zig");
    // C# `DGResult` 兼容输出（字段名/缩进/转义与 System.Text.Json 逐字节对齐）
    _ = @import("http/dg_result.zig");
    _ = @import("crypto/rsa.zig");
    _ = @import("crypto/rsa_pkcs1.zig");
    _ = @import("crypto/hash_util.zig");
    _ = @import("crypto/password.zig");
    _ = @import("crypto/keeloq.zig");
    _ = @import("string/guid.zig");
    _ = @import("crypto/rolling_code.zig");
    _ = @import("crypto/hcs30x.zig");
    _ = @import("crypto/hcs30x_pwm.zig");
    _ = @import("file/glob.zig");
    _ = @import("file/fsio.zig");
    _ = @import("net/url.zig");
    _ = @import("net/socket_timeout.zig");
    _ = @import("net/accept_language.zig");
    _ = @import("net/hostport.zig");
    _ = @import("net/connect.zig");
    _ = @import("net/framing.zig");
    _ = @import("cli/args.zig");
    _ = @import("net/url_canon.zig");
    _ = @import("net/websocket.zig");
    _ = @import("net/tls_cert.zig");
    _ = @import("sso/pkce.zig");
    _ = @import("sso/jwt.zig");
    _ = @import("sso/session.zig");
    _ = @import("sso/client.zig");
    _ = @import("totp.zig");
    _ = @import("http/structured_data.zig");
    _ = @import("http/pek_html.zig");
    _ = @import("http/page_kit.zig");
    _ = @import("http/head_probe.zig");
    _ = @import("http/assets.zig");
    _ = @import("http/machine_resources.zig");
    _ = @import("http/captcha.zig");
    _ = @import("http/multipart.zig");
    _ = @import("config/toml.zig");
    _ = @import("config/toml_template.zig");
    _ = @import("config/text_keys.zig");
    _ = @import("config/file.zig");
    _ = @import("config/hot.zig");
    _ = @import("config/selfheal.zig");
    _ = @import("host/startup.zig");
    _ = @import("logs/text_file_log.zig");
    _ = @import("threading/pool.zig");
    _ = @import("threading/timer.zig");
    _ = @import("threading/cron.zig");
    _ = @import("threading/jobs.zig");
    _ = @import("text/rmb.zig");
    _ = @import("text/pinyin.zig");
    _ = @import("text/contact.zig");
    _ = @import("wecom/wecom.zig");
    _ = @import("office/xlsx.zig");
    _ = @import("number/decimal.zig");
    _ = @import("time/datetime.zig");
    _ = @import("staragent.zig"); // 星尘配置解析 / 回环明文放行（漏了这里则其单测从不执行）
    _ = @import("pki/pki.zig"); // 证书 / CSR / JWS / ACME（2027-01-01 从 Pek.Certificate 下沉）
}
