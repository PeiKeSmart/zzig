# 星尘（Pek.RAgent）安装模板

把 Zig 服务注册成本机星尘的子服务并拉起。**这是一份模板**：复制到你的项目 `deploy/` 后，
**只改顶部的「项目常量」块**即可，其余逻辑不用动。

```text
deploy/
├─ install.sh              Linux 入口（薄封装，转调引擎，参数全透传）
├─ install-to-ragent.sh    引擎（Linux / macOS）
├─ install.ps1             Windows 入口（薄封装）
├─ install-to-ragent.ps1   引擎（Windows）
└─ README.md               本文件（项目里可替换成自己的部署说明）
```

## 用法

```bash
# Linux：放到 <应用>/deploy/ 下，或直接 ./deploy/install.sh
chmod +x install.sh install-to-ragent.sh <入口程序>
./install.sh --dry-run
./install.sh --from-dir ./<发布目录>          # 同步程序文件到站点目录并注册
./install.sh --unregister                    # 注销（保留文件）
```

```powershell
# Windows
powershell -ExecutionPolicy Bypass -File deploy\install.ps1 -DryRun
powershell -ExecutionPolicy Bypass -File deploy\install.ps1 -FromDir 'D:\pkg\<发布目录>'
powershell -ExecutionPolicy Bypass -File deploy\install.ps1 -Unregister
```

## 要改的常量（两份脚本一一对应）

| 常量（sh / ps1） | 含义 |
|---|---|
| `APP_TITLE` / `$ConstTitle` | 展示名，只用于提示文案 |
| `NAME` / `$ConstServiceName` | 星尘子服务名 |
| `DIR` / `$ConstSiteDir` | 站点目录（配置 / 数据 / 日志的落点） |
| `ENTRY_NAME` / `$ConstEntryExe` | 入口程序文件名 |
| `HEALTH` / `$ConstHealth` | 就绪检查地址（必须与程序 `listen_port` 一致） |
| `RUNTIME_DIRS` / `$ConstRuntimeDirs` | 升级时**不覆盖**的顶层目录 |
| `CONFIG_FILE` / `$ConstConfigFile` | 首启要校验的配置文件；**留空 = 不校验** |
| `CONFIG_SECRET_KEY` / `$ConstSecretKey` | 该文件里必须非空的键；留空 = 不校验 |

> 提示文案里出现的项目名（如「元件邦 / yunjianbang / 8610」）不影响行为，可按需全局替换。

## 设计要点（别改坏）

1. **默认 `shadow`（全局规范：升级一律走影子，覆盖程序即重启、不用停服）**。
   两种形态都是影子运行，**目录已就位时直接 `./install.sh` 就能装**：
   · 有 `<名称>.zip`（或 `--package`）→ 星尘解压到 `../shadow/<名称>-<hash>`；
   · 只有目录 → 星尘把**整个目录**复制到 `../shadow/<名称>-<hash>` 运行
     （配置/数据靠 `BasePath` 留在站点目录）。
   只有显式 `--mode standard` 才就地运行（不推荐，仅排障用）。
2. **数据落点靠 `BasePath`**：星尘对子服务注入 `BasePath=<工作目录>`；影子模式下进程 cwd 是
   `../shadow/<名称>-<hash>`（每次升级换名重建）。程序必须按 `--base` > `BasePath` > cwd 定位
   运行目录 —— **Zig 项目直接用 `zzig.Process.baseDir(init.environ_map, ".")`**，不要各写一遍。
3. **配置不随包、不随脚本**：程序首启自生成配置（缺键自愈），脚本只在
   `CONFIG_FILE`/`CONFIG_SECRET_KEY` 非空时校验关键项是否已填。
4. **注册走「面板接口 → 命令行」回退**：`POST /star/addService` + `startService`；接口不可达或
   返回非 `code:0` 时自动退 `pek-ragent -AddService <名称> <入口> <目录> [参数]`。
5. **就绪检查用 `curl --retry`**，不在脚本里 `sleep` 轮询。

## 相关

- 打包：`zzig/tools/pack-lib.ps1`（版本递增 / 指纹守卫 / 静态 `.gz` / zip / SHA256SUMS）。
- 来源：`HlktechFenLiu/zig/deploy/`（C# 项目版）；本模板是 Zig 版，去掉了 .NET 运行时检查、
  `appsettings` seed 等 C# 专属段落，并把项目差异收进常量块。
