#Requires -Version 5.1
<#
.SYNOPSIS
  把「元件邦」（src\yunjianbang）安装到本机星尘（Pek.RAgent）托管。

.DESCRIPTION
  单项目部署脚本，结构与 BYD / BYD3 仓库的 deploy 引擎一致（去掉多 Profile 概念）。

  两种部署形态：
    standard（默认）            整个应用直接放站点目录，星尘**就地拉起**入口程序；
    shadow（需要 -PackagePath）  zip 解压到 {站点目录}\..\shadow\{名称}-{MD5} 运行，覆盖 zip 即升级。

  星尘向子进程注入环境变量 BasePath=<工作目录>（C# / Rust 版同一契约）。本程序按
  --base > BasePath > 当前目录 定位运行目录，因此两种模式下 Config / Data / Log
  都在站点目录，升级不丢数据（对应 src\main.zig 的 base 解析）。

  默认值（均可用同名参数覆盖）：
    星尘子服务    yunjianbang（入口 yunjianbang.exe）
    站点目录      C:\YunJianBang
    监听地址      由程序配置 Config\YunJianBang.toml 决定（默认 127.0.0.1:8610）
    健康检查      http://127.0.0.1:8610/healthz

.EXAMPLE
  # 干跑：只打印安装计划
  powershell -ExecutionPolicy Bypass -File deploy\install-to-ragent.ps1 -DryRun

.EXAMPLE
  # 从源码构建（zig build，ReleaseFast）后安装
  powershell -ExecutionPolicy Bypass -File deploy\install-to-ragent.ps1 -Publish

.EXAMPLE
  # 同步已有发布目录（tools\build-package.ps1 产物解压目录），再注册并启动
  powershell -ExecutionPolicy Bypass -File deploy\install-to-ragent.ps1 -FromDir 'D:\publish\YunJianBang-v0.2.0-win-x64'

.EXAMPLE
  # 监听地址与健康检查不一致时，用 -Urls 覆盖（追加为 --listen）
  powershell -ExecutionPolicy Bypass -File deploy\install-to-ragent.ps1 -FromDir 'D:\publish\YunJianBang-v0.2.0-win-x64' -Urls '0.0.0.0'

.EXAMPLE
  # zip 影子模式
  powershell -ExecutionPolicy Bypass -File deploy\install-to-ragent.ps1 -PackagePath 'D:\out\YunJianBang.zip' -Mode shadow

.EXAMPLE
  # 从星尘注销（停止 + 移除条目，保留文件）
  powershell -ExecutionPolicy Bypass -File deploy\install-to-ragent.ps1 -Unregister

.NOTES
  脚本含中文，必须以 UTF-8 with BOM 保存（PowerShell 5.1 按 GBK 读无 BOM 会报语法错误）。
#>
param(
    # 星尘子服务名
    [string]$ServiceName,
    # 入口 exe 文件名（目录模式下用于在站点目录定位入口）
    [string]$EntryExe,
    # 站点目录（应用 + 配置/数据同一处）
    [string]$SiteDir,
    # 就绪检查地址（-HealthCheck none 或空串 = 跳过）
    [string]$HealthCheck,
    # 应用目录来源：同步到站点目录（可选）
    [string]$FromDir,
    # 部署包（zip，影子模式；与 -FromDir 二选一）
    [string]$PackagePath,
    # 部署模式：**默认 shadow（全局规范：升级一律走影子）**。两种形态都是影子运行：
    #   有 zip（-PackagePath 或站点目录已有 <名称>.zip）→ 星尘解压到 ..\shadow\<名称>-<hash>
    #   只有目录 → 星尘把整个目录复制到 ..\shadow\<名称>-<hash> 运行（数据留站点目录）
    # 要就地运行（不推荐）才传 -Mode standard。
    [ValidateSet('standard', 'shadow')]
    [string]$Mode = 'shadow',
    # 从源码构建（zig build -Doptimize=ReleaseFast --prefix <-FromDir>）
    [switch]$Publish,
    # 构建优化档（仅 -Publish 生效）
    [string]$Optimize = 'ReleaseFast',
    # 旧运行目录：迁移 Config/Data/Log（只补缺失）
    [string]$MigrateFrom,
    # 星尘程序路径（省略则自动探测）
    [string]$AgentExe,
    # 附加启动参数（可选）
    [string]$Args,
    # 覆盖监听地址（追加为程序的 --listen；不是 ASP.NET 的 --urls）
    [string]$Urls,
    # 跳过目录同步（站点目录已就位）
    [switch]$SkipSync,
    # 只就位文件，不注册进星尘
    [switch]$NoRegister,
    # 从星尘注销该服务（停止 + 移除条目，保留文件）
    [switch]$Unregister,
    # 干跑：只打印计划，不执行
    [switch]$DryRun,
    # 星尘开了 TLS 时，自动把 /ipdb;/RestartService;/star 合并进 PlainAllowLoopbackPrefixes
    # （会先备份 StarAgent.config；改完需重启星尘一次生效）
    [switch]$AllowLoopbackPlain
)

$ErrorActionPreference = 'Stop'

# 首行启动提示：若执行后连这行都没有，说明脚本未被实际执行（执行策略/文件被拦截）
Write-Host ("[yunjianbang 部署] 脚本启动 {0}  PID={1}  {2}" -f $PSVersionTable.PSVersion, $PID, (Get-Date -Format 'HH:mm:ss'))

$repoRoot = Split-Path $PSScriptRoot -Parent

# =============================================================================
# ★ 项目常量（**把本模板复制到你的项目 deploy\ 后，改这一段就够了**）
# =============================================================================
$ConstTitle = '元件邦'                                 # 展示名（只用于提示）
$ConstServiceName = 'yunjianbang'                      # 星尘子服务名
$ConstEntryExe = 'yunjianbang.exe'                     # 入口程序文件名
$ConstSiteDir = 'C:\YunJianBang'                       # 站点目录（配置/数据/日志落点）
$ConstHealth = 'http://127.0.0.1:8610/healthz'         # 就绪检查地址
$ConstRuntimeDirs = @('Config', 'Data', 'Log')          # 升级不覆盖的顶层目录
$ConstConfigFile = 'Config\YunJianBang.toml'            # 首启要校验的配置文件（空 = 不校验）
$ConstSecretKey = 'client_secret'                      # 该文件里必须非空的键（空 = 不校验）
# =============================================================================

# ---- 执行位置判定：同一份脚本，放哪里都能用 ----
#   A) 发布/打包目录（脚本与程序放在一起）：站点目录 = 本目录，自动 -SkipSync；
#   A2) 脚本在应用目录的子目录里（如 <应用目录>\deploy\）：站点目录 = 上一级；
#   B) 仓库 deploy 目录：只有脚本与文档 → 站点目录 = 默认 C:\YunJianBang（源码发布 + 同步）。
# 判定特征：入口 exe / 部署 zip 任一存在（元件邦是单二进制 + wwwroot，没有 dll/runtimeconfig）。
# 注意：**不要**用 Model.xml 当特征 —— 仓库根也有它，会把「仓库 deploy 目录」误判成发布目录。
# 显式 -SiteDir 永远优先。
function Test-PublishedLayout([string]$dir, [string]$entryExe) {
    if (-not $dir) { return $false }
    $markers = @('yunjianbang.exe', 'YunJianBang.zip', 'yunjianbang.zip')
    if ($entryExe) { $markers += $entryExe }
    foreach ($m in $markers) {
        if (Test-Path (Join-Path $dir $m)) { return $true }
    }
    return $false
}
$parentDir = Split-Path $PSScriptRoot -Parent
$siteFromParent = $false
$isPublishedLayout = Test-PublishedLayout -dir $PSScriptRoot -entryExe $EntryExe
if (-not $isPublishedLayout -and $parentDir -and $parentDir -ne $PSScriptRoot -and
    (Test-PublishedLayout -dir $parentDir -entryExe $EntryExe)) {
    $isPublishedLayout = $true
    $siteFromParent = $true
}
$defaultSiteDir = if ($isPublishedLayout) { $(if ($siteFromParent) { $parentDir } else { $PSScriptRoot }) } else { $ConstSiteDir }

# =============================================================================
# ★ 项目常量（**把本模板复制到你的项目 deploy\ 后，改这一段就够了**）
#   下面注释与提示里出现的「元件邦 / yunjianbang / 8610」只是示例文案，
#   行为只由这几个常量与参数决定。
# =============================================================================

# ---- 默认值（显式传入的参数优先）----
$defaults = [ordered]@{
    ServiceName = $ConstServiceName
    EntryExe    = $ConstEntryExe
    SiteDir     = $defaultSiteDir
    HealthCheck = $ConstHealth
}
foreach ($key in $defaults.Keys) {
    if (-not $PSBoundParameters.ContainsKey($key)) { Set-Variable -Name $key -Value $defaults[$key] }
}

# -HealthCheck none / - ：显式跳过就绪检查（空字符串在部分调用方式下会被丢弃）
if ($HealthCheck -eq 'none' -or $HealthCheck -eq '-') { $HealthCheck = '' }

if ($isPublishedLayout -and -not $PSBoundParameters.ContainsKey('SkipSync') -and
    -not $FromDir -and -not $PackagePath -and -not $Publish) {
    $SkipSync = $true
}

# 相对路径按仓库根解析；绝对路径原样使用
$zipName = "$ServiceName.zip"
$zipPath = Join-Path $SiteDir $zipName
$agentPort = 5501

# 组装启动参数：显式 -Urls 时追加为程序的 --listen（元件邦不是 ASP.NET：没有 --urls）
$appArgs = $Args
if ($Urls) {
    $appArgs = if ($appArgs) { "$appArgs --listen $Urls" } else { "--listen $Urls" }
}

# 站点目录中属于「配置与运行时数据」的顶层目录：同步程序文件时一律跳过，绝不覆盖
$runtimeDirs = $ConstRuntimeDirs

# 首次配置由**程序自己生成**（内置默认模板，缺键自愈），不从发布目录 seed
$seedDirs = @()

function Write-Step([string]$text) {
    Write-Host ''
    Write-Host "==> $text" -ForegroundColor Cyan
}

function Write-Info([string]$text) { Write-Host "    $text" }
function Write-Warn([string]$text) { Write-Host "    [警告] $text" -ForegroundColor Yellow }

# 入口缺失时的可操作提示（比单纯报错好排查）
function Write-EntryMissingHint([string]$dir) {
    Write-Warn "站点目录里没有入口程序：$dir"
    if ($parentDir -and $parentDir -ne $PSScriptRoot -and (Test-PublishedLayout -dir $parentDir -entryExe $EntryExe)) {
        Write-Warn "上级目录是应用目录：$parentDir（把脚本放到该目录根，或加 -SiteDir '$parentDir'）"
    }
    Write-Warn '处置：① -FromDir <发布目录>（同步程序文件过去）；② -SiteDir <应用目录>（应用已就位）；③ -SkipSync（只注册/重启）'
}

# 同步应用目录到站点目录（跳过配置/运行时目录；相同大小且目标不旧则跳过）
function Sync-AppDir([string]$sourceDir, [string]$targetDir) {
    $root = (Resolve-Path $sourceDir).Path
    $copied = 0
    $skipped = 0
    Get-ChildItem $root -Recurse -File | ForEach-Object {
        $rel = $_.FullName.Substring($root.Length).TrimStart('\', '/')
        $top = ($rel -split '[\\/]')[0]
        if ($runtimeDirs -contains $top) { return }
        $target = Join-Path $targetDir $rel
        $parent = Split-Path $target -Parent
        if (-not (Test-Path $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
        if (Test-Path $target) {
            $ti = Get-Item $target
            if ($ti.Length -eq $_.Length -and $ti.LastWriteTimeUtc -ge $_.LastWriteTimeUtc) { $skipped++; return }
        }
        Copy-Item $_.FullName $target -Force
        $copied++
    }
    Write-Info ("同步完成：更新 {0} 个文件，跳过 {1} 个未变化文件" -f $copied, $skipped)
}

# 运行时目录「只补缺失」：首次安装补齐 Settings/Themes/App_Data/Plugins，之后不再覆盖
function Seed-RuntimeDir([string]$sourceDir, [string]$targetDir, [string]$label) {
    if (-not (Test-Path $sourceDir)) { return }
    $root = (Resolve-Path $sourceDir).Path
    if (-not (Test-Path $targetDir)) { New-Item -ItemType Directory -Path $targetDir -Force | Out-Null }
    $copied = 0
    Get-ChildItem $root -Recurse -File | ForEach-Object {
        $rel = $_.FullName.Substring($root.Length).TrimStart('\', '/')
        $target = Join-Path $targetDir $rel
        if (Test-Path $target) { return }
        $parent = Split-Path $target -Parent
        if (-not (Test-Path $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
        Copy-Item $_.FullName $target
        $copied++
    }
    if ($copied -gt 0) { Write-Info ("已初始化 {0}：{1} 个文件" -f $label, $copied) }
}

# 定位入口程序（优先 EntryExe → 子服务名同名 → 唯一 exe）
function Find-EntryExe([string]$dir, [string]$name, [string]$entryExe) {
    if (-not (Test-Path $dir)) { return $null }
    if ($entryExe) {
        $hit = Get-ChildItem $dir -File -Filter '*.exe' | Where-Object { $_.Name -eq $entryExe } | Select-Object -First 1
        if ($hit) { return $hit }
    }
    $exe = Get-ChildItem $dir -File -Filter '*.exe' | Where-Object { $_.BaseName -eq $name } | Select-Object -First 1
    if ($exe) { return $exe }
    $all = @(Get-ChildItem $dir -File -Filter '*.exe')
    if ($all.Count -eq 1) { return $all[0] }
    return $null
}

# ---- 星尘探测（Rust 版优先）----
function Resolve-AgentExe {
    if ($AgentExe) {
        if (-not (Test-Path $AgentExe)) { throw "指定的星尘程序不存在：$AgentExe" }
        return (Resolve-Path $AgentExe).Path
    }
    foreach ($svc in @('StarAgentRust', 'StarAgent')) {
        $sc = & sc.exe qc $svc 2>$null
        if ($LASTEXITCODE -ne 0 -or -not $sc) { continue }
        $line = ($sc | Where-Object { $_ -match 'BINARY_PATH_NAME' } | Select-Object -First 1)
        if (-not $line) { continue }
        $m = [regex]::Match([string]$line, 'BINARY_PATH_NAME\s*:\s*"?([^"]+?\.exe)"?')
        if ($m.Success -and (Test-Path $m.Groups[1].Value)) { return (Resolve-Path $m.Groups[1].Value).Path }
    }
    $proc = Get-Process -Name 'pek-ragent' -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($proc -and $proc.Path -and (Test-Path $proc.Path)) { return $proc.Path }
    foreach ($p in @('C:\StarAgent\pek-ragent.exe', 'C:\StarAgentRust\pek-ragent.exe', 'C:\Pek.RAgent\pek-ragent.exe',
            (Join-Path $env:ProgramFiles 'Pek.RAgent\pek-ragent.exe'))) {
        if (Test-Path $p) { return (Resolve-Path $p).Path }
    }
    return $null
}

# ---- 面板接口：端口/TLS 读自 <星尘目录>\Config\StarAgent.config ----
$script:agentBase = "http://127.0.0.1:$agentPort"
$script:agentTls = $false
$script:startFailed = $false
$script:runtimeMissing = ''

# 把星尘的真实控制端口写进本项目配置；星尘开了 TLS 时给出（或按开关自动写入）回环明文放行
#
# 为什么在安装期做：星尘目录在安装时是**确定**的（就在这儿注册服务），比运行期去猜路径可靠。
# 而 Zig 的 HTTP 客户端**不能跳过证书校验**，所以 `<Tls>true</Tls>` 的端口只能用「回环明文放行」解决。
function Sync-SiteAgentSettings([string]$siteDir) {
    if (-not $script:agentPort) {
        $agent = Resolve-AgentExe
        if ($agent) { Resolve-AgentApi -agentPath $agent }
    }
    # 注意：本工程配置里**没有** StarAgentPort 这类字段（星尘目录/端口由 zzig.staragent
    # 运行期定位）。参考脚本里「把控制端口写进站点配置」的整段删除 —— 安装期不往
    # Config\YunJianBang.toml 塞未知键，避免把用户配置写脏。
    if (-not $script:agentTls) { return }
    $cfg = if ($script:agentCfgPath) { $script:agentCfgPath } else { '' }
    # 星尘的放行项是 PlainAllowLoopbackPrefixes（默认值 /ipdb）；不能插第二个同名标签，只能合并值
    $tag = 'PlainAllowLoopbackPrefixes'
    $need = '/ipdb;/RestartService;/star'
    $line = "<$tag>$need</$tag>"
    if (-not $cfg -or -not (Test-Path $cfg)) {
        Write-Warn '星尘控制端口启用了 TLS：请在星尘的 Config/StarAgent.config 里把该项改为：'
        Write-Warn "  $line"
        Write-Warn '（然后重启星尘；否则后台「重启服务」按钮用不了）'
        return
    }
    $starText = [IO.File]::ReadAllText($cfg, [Text.Encoding]::UTF8)
    $m = [regex]::Match($starText, "<$tag>(.*?)</$tag>", 'Singleline,IgnoreCase')
    $items = @()
    if ($m.Success) {
        $items = @($m.Groups[1].Value -split '[;,\r\n]' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        if (($items -contains '/RestartService') -and ($items -contains '/star')) {
            Write-Info "星尘配置已放行回环明文（$cfg 的 $tag 含 /RestartService 与 /star）"
            return
        }
    }
    if (-not $AllowLoopbackPlain) {
        Write-Warn '星尘控制端口启用了 TLS，后台「重启服务」按钮将无法调用它。'
        if ($m.Success) {
            Write-Warn "要让按钮可用，请把 $cfg 里的 <$tag> 改为："
        } else {
            Write-Warn "要让按钮可用，请在 $cfg 里加入一行："
        }
        Write-Warn "  $line"
        Write-Warn '（然后重启星尘一次；或重跑安装时加 -AllowLoopbackPlain 让本脚本自动写入）'
        return
    }
    try {
        Copy-Item $cfg "$cfg.bak" -Force
        if ($m.Success) {
            # 合并：必需项在前，保留用户额外前缀
            $extra = @($items | Where-Object { $_ -notin @('/ipdb', '/RestartService', '/star') })
            $merged = (@('/ipdb', '/RestartService', '/star') + $extra) -join ';'
            $newText = $starText.Substring(0, $m.Index) + "<$tag>$merged</$tag>" + $starText.Substring($m.Index + $m.Length)
        } elseif ($starText -match '</StarAgent>') {
            $newText = [regex]::Replace($starText, '</StarAgent>', "  $line`r`n</StarAgent>", 'IgnoreCase')
        } elseif ($starText -match '</Config>') {
            $newText = [regex]::Replace($starText, '</Config>', "  $line`r`n</Config>", 'IgnoreCase')
        } else {
            $newText = $starText.TrimEnd() + "`r`n$line`r`n"
        }
        [IO.File]::WriteAllText($cfg, $newText, (New-Object Text.UTF8Encoding $true))
        Write-Info "已在 $cfg 写入回环明文放行（原文件备份为 StarAgent.config.bak）"
        Write-Warn '请重启星尘一次使放行生效；之后后台「重启服务」按钮即可长期使用'
    } catch { Write-Warn "改写 $cfg 失败：$($_.Exception.Message)（请手工把该项改为：$line）" }
}

function Resolve-AgentApi([string]$agentPath) {
    $script:agentTls = $false
    $port = $agentPort
    if ($agentPath) {
        $cfg = Join-Path (Split-Path $agentPath -Parent) 'Config\StarAgent.config'
        if (Test-Path $cfg) {
            try {
                $text = [IO.File]::ReadAllText($cfg, [Text.Encoding]::UTF8)
                $m = [regex]::Match($text, '<LocalPort>\s*(\d+)\s*</LocalPort>')
                if ($m.Success) { $port = [int]$m.Groups[1].Value }; $script:agentPort = $port; $script:agentCfgPath = $cfg
                if ([regex]::IsMatch($text, '<Tls>\s*true\s*</Tls>', 'IgnoreCase')) { $script:agentTls = $true }
            }
            catch { Write-Warn "读取星尘配置失败（$cfg）：$($_.Exception.Message)（按默认端口 $port 探测）" }
        }
    }
    $scheme = if ($script:agentTls) { 'https' } else { 'http' }
    $script:agentBase = "${scheme}://127.0.0.1:$port"
}

# 调面板接口：返回 @{ Code; Text }（Code=0 表示连不上）
function Invoke-AgentApi([string]$method, [string]$path, [string]$json) {
    $oldCb = [Net.ServicePointManager]::ServerCertificateValidationCallback
    if ($script:agentTls) {
        # 本机回环自签证书：跳过校验（对端就是自己）
        try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch { }
        [Net.ServicePointManager]::ServerCertificateValidationCallback = { $true }
    }
    try {
        $params = @{ Uri = "$script:agentBase$path"; Method = $method; UseBasicParsing = $true; TimeoutSec = 20 }
        if ($json) { $params.ContentType = 'application/json'; $params.Body = $json }
        $r = Invoke-WebRequest @params
        $script:lastApiCode = [int]$r.StatusCode
        return @{ Code = [int]$r.StatusCode; Text = [string]$r.Content }
    }
    catch {
        $code = 0; $text = ''
        $wresp = $_.Exception.PSObject.Properties['Response']
        if ($wresp -and $wresp.Value) {
            try {
                $code = [int]$wresp.Value.StatusCode
                $sr = New-Object IO.StreamReader($wresp.Value.GetResponseStream())
                $text = $sr.ReadToEnd(); $sr.Dispose()
            }
            catch { }
        }
        else { $text = $_.Exception.Message }
        $script:lastApiCode = $code
        return @{ Code = $code; Text = $text }
    }
    finally {
        if ($script:agentTls) { [Net.ServicePointManager]::ServerCertificateValidationCallback = $oldCb }
    }
}

function Test-AgentApi {
    $r = Invoke-AgentApi 'GET' '/api/status' $null
    return ($r.Code -eq 200)
}

function Format-ApiText([string]$text) {
    if (-not $text) { return '' }
    $t = ($text -replace '\s+', ' ').Trim()
    if ($t.Length -gt 300) { $t = $t.Substring(0, 300) + '…' }
    return $t
}

# ---- 从星尘注销 ----
if ($Unregister) {
    Write-Step "从星尘注销子服务（$ServiceName）"

    if ($DryRun) {
        $agent = Resolve-AgentExe
        if ($agent) { Resolve-AgentApi -agentPath $agent }
        Write-Info "[干跑] $(if ($agent) { $agent } else { 'pek-ragent（未探测到，实际执行需 -AgentExe）' }) -StopService $ServiceName"
        Write-Info "[干跑] POST $script:agentBase/star/removeService {serviceName: $ServiceName}"
        return
    }

    $agent = Resolve-AgentExe
    if (-not $agent) { throw '未探测到星尘：请用 -AgentExe 指定 pek-ragent.exe 路径' }
    Resolve-AgentApi -agentPath $agent

    & $agent -StopService $ServiceName 2>$null | Out-Null
    $r = Invoke-AgentApi 'POST' '/star/removeService' (@{ serviceName = $ServiceName } | ConvertTo-Json -Compress)
    Write-Info ("removeService → HTTP {0}：{1}" -f $r.Code, (Format-ApiText $r.Text))
    if ($r.Code -ne 200) {
        Write-Warn "接口未生效：请在星尘面板「子服务」页删除 [$ServiceName]，或编辑 $(Split-Path $agent -Parent)\Config\StarAgent.config"
    }
    Write-Info '文件保留：如不再需要可手工删除站点目录'
    return
}

# ---- 计划 ----
Write-Step '安装计划（元件邦）'
$layoutLabel = if (-not $isPublishedLayout) { '脚本所在目录（非打包目录）' } elseif ($siteFromParent) { '上级目录为发布/打包目录' } else { '发布/打包目录' }
Write-Info ("执行位置：{0}（{1}）" -f $layoutLabel, $PSScriptRoot)
# 元件邦是 Zig 项目：没有项目文件，-Publish 直接走 zig build
if ($Publish) { Write-Info "先构建：  zig build -Doptimize=$Optimize --prefix $(if ($FromDir) { $FromDir } else { Join-Path $SiteDir '.publish' })" }
Write-Info "站点目录：$SiteDir"
Write-Info "部署模式：$Mode$(if ($Mode -eq 'standard') { '（目录就地运行）' } else { '（zip/目录进影子运行，数据留站点目录）' })"
if ($FromDir) { Write-Info "应用来源：$FromDir（同步到站点目录）" }
if ($PackagePath) { Write-Info "部署包：  $PackagePath" }
Write-Info "子服务名：$ServiceName"
if ($Mode -eq 'shadow') { Write-Info "入口：    $zipPath（影子部署包）" }
elseif ($EntryExe) { Write-Info "入口程序：$EntryExe" }
if ($MigrateFrom) { Write-Info "迁移来源：$MigrateFrom" }
if ($HealthCheck) { Write-Info "健康检查：$HealthCheck" }
if ($Urls) { Write-Info "监听地址：$Urls（已追加 --listen）" }

if ($Mode -eq 'shadow' -and -not $PackagePath -and -not (Test-Path $zipPath)) {
    Write-Info "shadow 模式但没有部署包 → 按目录形态运行（星尘把站点目录复制到影子，数据留站点目录）"
}

if ($DryRun) {
    if ($Publish) { Write-Info "[干跑] zig build -Doptimize=$Optimize --prefix $(if ($FromDir) { $FromDir } else { Join-Path $SiteDir '.publish' })" }
    if ($FromDir) { Write-Info "[干跑] 同步 $FromDir -> $SiteDir（跳过 Config/Data/Log 等运行时目录）" }
    if ($PackagePath) { Write-Info "[干跑] 复制 $PackagePath -> $zipPath" }
    Write-Info "[干跑] 注册：POST <星尘面板接口，默认 127.0.0.1:5501>/star/addService { name: $ServiceName, mode: $Mode }"
    if ($HealthCheck) { Write-Info "[干跑] 就绪检查 $HealthCheck" }
    return
}

# ---- [1/5] 构建（可选）----
if ($Publish) {
    Write-Step '[1/5] 构建（zig build）'
    if (-not $FromDir) { $FromDir = Join-Path $SiteDir '.publish' }
    if (-not (Get-Command zig -ErrorAction SilentlyContinue)) { throw '未找到 zig 命令：请把 zig 加入 PATH' }
    if (-not (Test-Path $FromDir)) { New-Item -ItemType Directory -Path $FromDir -Force | Out-Null }

    $buildArgs = @('build', "-Doptimize=$Optimize", '--prefix', $FromDir)
    Write-Info ('zig ' + ($buildArgs -join ' '))
    $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { & zig @buildArgs; $code = $LASTEXITCODE } finally { $ErrorActionPreference = $prev }
    if ($code -ne 0) { throw "zig build 失败（退出码 $code）" }
    Write-Info '构建完成'
}

# ---- [2/5] 就位 ----
Write-Step '[2/5] 文件就位'
if (-not (Test-Path $SiteDir)) { New-Item -ItemType Directory -Path $SiteDir -Force | Out-Null }
# 站点目录必须是绝对路径：星尘按自身 base 解析相对路径，否则会去 Agent 目录找程序
$SiteDir = (Resolve-Path $SiteDir).Path
$zipPath = Join-Path $SiteDir $zipName

if ($PackagePath) {
    if (-not (Test-Path $PackagePath)) { throw "部署包不存在：$PackagePath" }
    Copy-Item $PackagePath $zipPath -Force
    Write-Info (("部署包已就位：{0}（{1:N1} MB）" -f $zipPath, ((Get-Item $zipPath).Length / 1MB)))
    $entryFile = $zipPath
}
elseif ($FromDir -and -not $SkipSync) {
    if (-not (Test-Path $FromDir)) { throw "应用来源不存在：$FromDir" }
    Sync-AppDir -sourceDir $FromDir -targetDir $SiteDir
    $exe = Find-EntryExe -dir $SiteDir -name $ServiceName -entryExe $EntryExe
    if (-not $exe) {
        Write-EntryMissingHint -dir $SiteDir
        throw "站点目录中未找到入口程序（$EntryExe / $ServiceName / 唯一 exe）：$SiteDir"
    }
    $entryFile = $exe.FullName
    Write-Info "入口程序：$entryFile"
}
else {
    if ($Mode -eq 'shadow' -and (Test-Path $zipPath)) {
        $entryFile = $zipPath
        Write-Info "使用既有部署包（影子解压运行）：$zipPath"
    }
    else {
        # 目录形态（shadow 且无 zip，或显式 standard）：shadow 时星尘会把整个目录
        # 复制到 ..\shadow\<名称>-<hash> 运行，配置/数据靠 BasePath 留在站点目录。
        $exe = Find-EntryExe -dir $SiteDir -name $ServiceName -entryExe $EntryExe
        if (-not $exe) {
            Write-EntryMissingHint -dir $SiteDir
            throw "站点目录中未找到入口程序（$EntryExe / $ServiceName / 唯一 exe）：$SiteDir（可加 -FromDir / -Publish / -SiteDir）"
        }
        $entryFile = $exe.FullName
        if ($Mode -eq 'shadow') { Write-Info "使用既有应用（目录形态，影子运行）：$entryFile" }
        else { Write-Info "使用既有应用（standard 就地运行）：$entryFile" }
    }
}

# ---- [3/5] 配置初始化与迁移 ----
Write-Step '[3/5] 配置初始化与迁移'

# 3.1 迁移旧站点数据（只补缺失；先于首次初始化，避免旧配置被发布目录里的模板覆盖）
if ($MigrateFrom) {
    if (-not (Test-Path $MigrateFrom)) { throw "迁移来源不存在：$MigrateFrom" }
    foreach ($d in @('Config', 'Data', 'Log')) {
        $src = Join-Path $MigrateFrom $d
        if (-not (Test-Path $src)) { continue }
        Seed-RuntimeDir -sourceDir $src -targetDir (Join-Path $SiteDir $d) -label $d
        Write-Info "已迁移：$d"
    }
}

# 3.2 首次配置：**由程序自己生成**（内置默认模板，缺键自愈）。安装脚本不复制任何
#     运行期配置文件（配置不进发布包，也不由安装脚本写 —— 避免「包里的默认值冲出线上配置」）。
$cfgPath = if ($ConstConfigFile) { Join-Path $SiteDir $ConstConfigFile } else { '' }
if ($cfgPath -and (Test-Path $cfgPath) -and $ConstSecretKey) {
    $cfgText = [IO.File]::ReadAllText($cfgPath, [Text.Encoding]::UTF8)
    # 键名用 [regex]::Escape 再拼，避免键里带正则元字符；值取双引号内内容
    $pattern = '(?m)^\s*' + [regex]::Escape($ConstSecretKey) + '\s*=\s*"([^"]*)"'
    $m = [regex]::Match($cfgText, $pattern)
    if ($m.Success -and $m.Groups[1].Value.Trim().Length -gt 0) {
        Write-Info "配置已存在：$cfgPath（$ConstSecretKey 已填）"
    } else {
        Write-Warn "$cfgPath 的 $ConstSecretKey 为空 —— 程序可能「配置未就绪，拒绝启动」。"
        Write-Warn "  先把 $ConstSecretKey 等必填项填好，再启动服务。"
    }
} elseif ($cfgPath -and (Test-Path (Join-Path $SiteDir $EntryExe))) {
    Write-Info '首次安装：运行一次程序生成配置模板…'
    try {
        $p = Start-Process -FilePath (Join-Path $SiteDir $EntryExe) -ArgumentList @('--base', $SiteDir) -PassThru -WindowStyle Hidden `
            -RedirectStandardOutput (Join-Path $env:TEMP 'yjb-init.out.txt') -RedirectStandardError (Join-Path $env:TEMP 'yjb-init.err.txt')
        if (-not $p.WaitForExit(15000)) { try { $p.Kill() } catch { } }
    } catch { Write-Warn "运行入口程序失败：$($_.Exception.Message)" }
    if (Test-Path $cfgPath) {
        Write-Info "已生成配置模板：$cfgPath"
        Write-Warn "请先填 $ConstSecretKey 等必填项，再启动服务。"
    } else {
        Write-Warn "未能自动生成配置模板（$cfgPath）：手动运行 `"$SiteDir\$EntryExe`" --base `"$SiteDir`" 看报错"
    }
} else {
    Write-Info '未配置 CONFIG_FILE / 站点目录尚无入口程序 → 跳过配置校验'
}

# 3.3 星尘控制端口：开了 TLS 时提示（或显式 -AllowLoopbackPlain 自动写入）回环明文放行
Sync-SiteAgentSettings -siteDir $SiteDir

# 本工程是 Zig 单二进制（SQLite 已静态编入）：**没有** .NET / ASP.NET Core 运行时依赖，
# 参考脚本里的「运行时检查 + -InstallRuntime」整段删除（无对应物）。

# ---- [4/5] 注册 ----
$agent = Resolve-AgentExe
if ($NoRegister) {
    Write-Step '[4/5] 跳过注册（-NoRegister）'
}
else {
    Write-Step '[4/5] 注册到星尘'

    if ($agent) {
        Resolve-AgentApi -agentPath $agent
        & $agent -StopService $ServiceName 2>$null | Out-Null
        Write-Info "已请求停止旧实例：$ServiceName"
    }

    if (-not $agent) {
        Write-Warn '未探测到本机星尘（Pek.RAgent）'
        Write-Info "请在星尘面板「子服务」页手动注册：名称 $ServiceName，程序 $entryFile，目录 $SiteDir，模式 $Mode"
    }
    elseif ((Split-Path $agent -Leaf) -notlike 'pek-ragent*') {
        Write-Warn "检测到非 Rust 版星尘：$agent"
        Write-Info "C# 版无当前注册接口：请在星尘面板注册 —— 名称 $ServiceName，程序 $entryFile，目录 $SiteDir"
    }
    else {
        Write-Info "面板接口：$script:agentBase"
        $registered = $false
        if (Test-AgentApi) {
            $body = @{
                name             = $ServiceName
                fileName         = $entryFile
                workingDirectory = $SiteDir
                mode             = $Mode
                enable           = $true
                reloadOnChange   = $true
            }
            if ($HealthCheck) { $body.healthCheck = $HealthCheck }
            if ($appArgs) { $body.arguments = $appArgs }
            $json = $body | ConvertTo-Json -Compress

            $r = Invoke-AgentApi 'POST' '/star/addService' $json
            Write-Info ("addService → HTTP {0}：{1}" -f $r.Code, (Format-ApiText $r.Text))
            if ($r.Code -eq 200 -and $r.Text -match '"code"\s*:\s*0') {
                $registered = $true
                # 启动子服务（接口是 POST；用 GET 会 404）
                $s = Invoke-AgentApi 'POST' '/star/startService' (@{ serviceName = $ServiceName } | ConvertTo-Json -Compress)
                Write-Info ("startService → HTTP {0}：{1}" -f $s.Code, (Format-ApiText $s.Text))
                if ($s.Code -ne 200 -or $s.Text -notmatch '"code"\s*:\s*0') {
                    $script:startFailed = $true
                    Write-Warn '启动未成功（应用启动后即退出）。排查顺序：'
                    Write-Warn "  1) 前台直跑看真实报错：cd $SiteDir; .\$(Split-Path $entryFile -Leaf)"
                    Write-Warn "  2) 配置未就绪（client_secret 为空 → exit 2）：填好 $SiteDir\Config\YunJianBang.toml 后重启子服务；"
                    Write-Warn "  3) 想留子进程日志：面板「子服务」→ 编辑 → 勾 Debug（输出落 $(Split-Path $agent -Parent)\Log\app-$ServiceName.log）"
                }
            }
            else {
                Write-Warn "面板接口未生效（HTTP $($r.Code)，响应可能因鉴权/版本差异为空）→ 自动回退命令行"
            }
        }
        else {
            Write-Warn "面板接口不可达（$script:agentBase/api/status，HTTP $script:lastApiCode）→ 自动回退命令行"
        }

        if (-not $registered) {
            $addArgs = @('-AddService', $ServiceName, $entryFile, $SiteDir)
            if ($appArgs) { $addArgs += $appArgs }
            Write-Info ('执行：' + $agent + ' ' + ($addArgs -join ' '))
            & $agent @addArgs
            if ($LASTEXITCODE -ne 0) { throw "星尘注册失败（退出码 $LASTEXITCODE）：检查 $(Split-Path $agent -Parent)\Config\StarAgent.config 的写权限" }
            Write-Warn "命令行注册默认 Mode=shadow；无 zip 时星尘会降级为标准模式（就地运行），需要显式 $Mode 请在面板「子服务」页修改"
        }
    }
}

# ---- 子服务状态确认（注册后到底有没有被拉起）----
if (-not $NoRegister -and (Test-AgentApi)) {
    try {
        $svc = Invoke-RestMethod -Uri "$($script:agentBase)/star/services" -TimeoutSec 10
        $item = @($svc.data.services) | Where-Object { $_.Name -eq $ServiceName } | Select-Object -First 1
        if ($item) {
            Write-Info ("星尘状态：运行={0}  进程={1}  健康={2}" -f $item.Running, $item.ProcessId, $item.Health)
            if (-not $item.Running) {
                Write-Warn '子服务未运行：看星尘面板「子服务」页的错误，或星尘日志（应用启动失败 / 配置缺失 / 端口冲突）。'
            }
            elseif ($item.HealthError) {
                Write-Warn ("健康异常：{0}" -f $item.HealthError)
            }
        }
        else {
            Write-Warn "星尘「子服务」列表里没有 [$ServiceName]：确认注册到了正确的星尘（Rust 版 5501）。"
        }
    }
    catch { Write-Warn "查询子服务状态失败（$($_.Exception.Message)）——注册本身已提交，可在面板确认" }
}

# ---- [5/5] 就绪检查（curl 自带重试，不在脚本里 sleep 轮询）----
if ($NoRegister -or -not $HealthCheck) {
    Write-Step '[5/5] 跳过就绪检查'
}
elseif ($script:startFailed) {
    Write-Step '[5/5] 跳过就绪检查（应用启动失败，先按 [4/5] 的排查处理后重跑）'
}
else {
    Write-Step "[5/5] 就绪检查（$HealthCheck，最多约 40 秒）"
    $curl = Get-Command curl.exe -ErrorAction SilentlyContinue
    if (-not $curl) { $curl = Get-Command curl -ErrorAction SilentlyContinue }
    $ok = $false
    if ($curl) {
        $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        try {
            & $curl.Source -s -m 3 -o NUL --retry 20 --retry-delay 2 --retry-connrefused $HealthCheck | Out-Null
            $ok = ($LASTEXITCODE -eq 0)
        } finally { $ErrorActionPreference = $prev }
    } else {
        try {
            $r = Invoke-WebRequest -Uri $HealthCheck -UseBasicParsing -TimeoutSec 5
            $ok = ($r.StatusCode -ge 200 -and $r.StatusCode -lt 500)
        } catch { $ok = $false }
    }
    if ($ok) { Write-Info '已就绪' } else {
        Write-Warn '暂未响应。常见原因：'
        Write-Warn '  1) 配置未就绪（client_secret 为空 → 程序 exit 2）：填好后重启子服务；'
        Write-Warn "  2) 监听地址/端口与健康检查不一致（$HealthCheck）—— 检查 $SiteDir\Config\YunJianBang.toml 的 listen_host/listen_port，或用 -Urls 指定；"
        Write-Warn '  3) 端口被占用 / 首次初始化建库较慢；'
        Write-Warn '  4) 启动失败 —— 看星尘日志与面板「子服务」页的状态/错误。'
    }
}

# ---- 汇总 ----
Write-Host ''
Write-Host '==============================================================' -ForegroundColor Green
Write-Host " $ServiceName 安装完成"
Write-Host "   站点目录：$SiteDir"
Write-Host "   入口：    $entryFile"
Write-Host "   模式：    $Mode"
if ($Mode -eq 'standard') {
    Write-Host "   升级：    重跑本脚本（或停服务 -> 覆盖程序文件 -> 启动）"
} else {
    Write-Host "   升级：    覆盖 $zipPath 后星尘自动重启"
}
if (-not $NoRegister -and $agent) { Write-Host "   托管：    已注册到星尘（$agent）" }
Write-Host '==============================================================' -ForegroundColor Green
