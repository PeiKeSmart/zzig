#Requires -Version 5.1
<#
.SYNOPSIS
  Zig 生态通用打包库（**dot-source 使用**，不独立运行）。

.DESCRIPTION
  从 HlktechFenLiu / ZigHttpServer / YunJianBangCom 三个项目的 build-package.ps1 里
  抽出的公共件：版本递增（唯一来源 build.zig.zon）、内容指纹 + 版本守卫、静态资源预压缩、
  目录打 zip（带重试）、SHA256SUMS、外部命令调用。

  用法（项目 tools/build-package.ps1 顶部）：
    . (Join-Path (Split-Path -Parent $PSScriptRoot) 'zzig\tools\pack-lib.ps1')

  约定：
  · **版本唯一来源是 build.zig.zon 的 `.version`**：源码里不要再写死版本号，
    需要版本号的二进制用 build_options 注入（见 ZigHttpServer / YunJianBangCom 的 build.zig）；
  · 版本守卫：同版本但打包内容变了 → 直接失败（-Force 才放行）；
  · 所有 .ps1 含中文，必须存 UTF-8 **with BOM**（PS 5.1 按 ANSI 读无 BOM 会乱码/语法错）。

.NOTES
  这些坑都是实测踩出来的，别「优化」掉：
  · Compress-Archive 在文件被杀软/索引器短暂占用时会直接 PermissionDenied → 用 .NET ZipFile + 重试；
  · 静态预压缩跳过已压缩格式与 < 1 KB 的文件（压完反而更大）；
  · 指纹里**不能**包含 build.zig.zon（它自身带版本号，一旦升版指纹必变，守卫就失效）。
#>

$ErrorActionPreference = 'Stop'

# ——————————————————————————————————————————————————————————————
# 1. 版本（唯一来源 build.zig.zon）
# ——————————————————————————————————————————————————————————————

function Read-ZigVersion([string]$ZonPath) {
    if (-not (Test-Path $ZonPath)) { throw "找不到 build.zig.zon：$ZonPath" }
    $text = [IO.File]::ReadAllText($ZonPath, [Text.Encoding]::UTF8)
    $m = [regex]::Match($text, '\.version\s*=\s*"([0-9]+)\.([0-9]+)\.([0-9]+)"')
    if (-not $m.Success) { throw "build.zig.zon 里找不到 .version = `"x.y.z`"：$ZonPath" }
    return [pscustomobject]@{
        Major = [int]$m.Groups[1].Value
        Minor = [int]$m.Groups[2].Value
        Patch = [int]$m.Groups[3].Value
        Text  = "$($m.Groups[1].Value).$($m.Groups[2].Value).$($m.Groups[3].Value)"
        Match = $m
    }
}

# 递增并写回（只改 `.version` 一处）。返回 @{ Old; New }
function Set-ZigVersionBump([string]$ZonPath, [ValidateSet('patch', 'minor', 'major')][string]$Bump = 'patch') {
    $v = Read-ZigVersion $ZonPath
    $major = $v.Major; $minor = $v.Minor; $patch = $v.Patch
    switch ($Bump) {
        'major' { $major++; $minor = 0; $patch = 0 }
        'minor' { $minor++; $patch = 0 }
        default { $patch++ }
    }
    $new = "$major.$minor.$patch"
    $text = [IO.File]::ReadAllText($ZonPath, [Text.Encoding]::UTF8)
    $updated = $text.Substring(0, $v.Match.Index) + ('.version = "' + $new + '"') + $text.Substring($v.Match.Index + $v.Match.Length)
    [IO.File]::WriteAllText($ZonPath, $updated, (New-Object Text.UTF8Encoding($false)))
    return [pscustomobject]@{ Old = $v.Text; New = $new }
}

# ——————————————————————————————————————————————————————————————
# 2. 内容指纹 + 版本守卫
# ——————————————————————————————————————————————————————————————

# 计算「打包内容」指纹：文件全路径 + 内容 sha256 再整体 sha256。
# Roots / ExtraFiles 由项目给出；**不要**把 build.zig.zon 放进 ExtraFiles。
function Get-PackageFingerprint([string]$Root, [string[]]$Roots, [string[]]$ExtraFiles) {
    $files = @()
    foreach ($r in $Roots) {
        if (-not $r) { continue }
        $p = if ([IO.Path]::IsPathRooted($r)) { $r } else { Join-Path $Root $r }
        if (Test-Path $p) { $files += Get-ChildItem $p -Recurse -File -ErrorAction SilentlyContinue }
    }
    foreach ($e in $ExtraFiles) {
        if (-not $e) { continue }
        $p = if ([IO.Path]::IsPathRooted($e)) { $e } else { Join-Path $Root $e }
        if (Test-Path $p) { $files += Get-Item $p }
    }
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $sb = New-Object Text.StringBuilder
        foreach ($f in ($files | Sort-Object FullName)) {
            $h = [BitConverter]::ToString($sha.ComputeHash([IO.File]::ReadAllBytes($f.FullName))).Replace('-', '')
            [void]$sb.Append($f.FullName.ToLower()).Append(':').Append($h).Append("`n")
        }
        return [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($sb.ToString()))).Replace('-', '')
    } finally { $sha.Dispose() }
}

# 版本守卫：同一 (版本, 目标集合) 下内容变了就失败，除非 -Force。
# 返回 @{ Action = 'new'|'same'|'forced'; Prev; Fingerprint }
function Test-PackVersionGuard {
    param(
        [string]$ManifestPath,
        [string]$Version,
        [string]$Round = '',
        [string]$Fingerprint,
        [switch]$Force
    )
    $prev = $null
    if (Test-Path $ManifestPath) {
        try { $prev = Get-Content $ManifestPath -Raw -Encoding UTF8 | ConvertFrom-Json } catch { $prev = $null }
    }
    $action = 'new'
    if ($prev -and "$($prev.Version)" -eq $Version -and "$($prev.Round)" -eq $Round) {
        if ("$($prev.Fingerprint)" -eq $Fingerprint) {
            $action = 'same'
        } elseif ($Force) {
            $action = 'forced'
        } else {
            $short = { param($s) if ($s) { $s.Substring(0, [Math]::Min(12, $s.Length)) } else { '' } }
            throw ("版本守卫：版本仍是 $Version，但打包内容已变化" +
                "（指纹 $(& $short "$($prev.Fingerprint)") → $(& $short $Fingerprint)）。" +
                '请让版本递升；确实要同版本重打请显式加 -Force')
        }
    }
    New-Item -ItemType Directory -Path (Split-Path -Parent $ManifestPath) -Force | Out-Null
    [IO.File]::WriteAllText($ManifestPath, (@{
                Version     = $Version
                Round       = $Round
                Fingerprint = $Fingerprint
                Time        = (Get-Date).ToString('s')
            } | ConvertTo-Json -Compress), (New-Object Text.UTF8Encoding($false)))
    return [pscustomobject]@{ Action = $action; Fingerprint = $Fingerprint }
}

# ——————————————————————————————————————————————————————————————
# 3. 静态预压缩 / 压缩包 / 校验和
# ——————————————————————————————————————————————————————————————

# 为静态资源生成同名 `.gz`（zzig 的 StaticFiles 会按 Accept-Encoding 直出，带 Vary）。
function New-GzipVariants([string]$Path, [int]$MinBytes = 1024) {
    Add-Type -AssemblyName System.IO.Compression -ErrorAction Stop
    $skip = @('.gz', '.br', '.zip', '.7z', '.rar',
        '.jpg', '.jpeg', '.png', '.gif', '.webp', '.ico',
        '.woff', '.woff2', '.ttf', '.otf', '.eot',
        '.mp4', '.webm', '.mp3', '.pdf')
    $count = 0; $raw = 0; $gz = 0
    Get-ChildItem $Path -Recurse -File | Where-Object {
        $skip -notcontains $_.Extension.ToLowerInvariant() -and $_.Length -ge $MinBytes
    } | ForEach-Object {
        $in = [IO.File]::OpenRead($_.FullName)
        try {
            $out = [IO.File]::Create("$($_.FullName).gz")
            try {
                $stream = New-Object IO.Compression.GZipStream($out, [IO.Compression.CompressionLevel]::Optimal)
                try { $in.CopyTo($stream) } finally { $stream.Dispose() }
            } finally { $out.Dispose() }
        } finally { $in.Dispose() }
        $count++; $raw += $_.Length; $gz += (Get-Item "$($_.FullName).gz").Length
    }
    return [pscustomobject]@{ Count = $count; RawBytes = $raw; GzBytes = $gz }
}

# 把目录打成 zip（保留顶层目录）。用 .NET ZipFile 而非 Compress-Archive：
# Compress-Archive 在文件被杀软/索引器短暂占用时会直接 PermissionDenied（实测踩过）。
function New-ZipFromDirectory {
    param([string]$Dir, [string]$Zip, [int]$Retries = 3, [switch]$Flat)
    Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction Stop
    for ($i = 1; $i -le $Retries; $i++) {
        try {
            if (Test-Path $Zip) { Remove-Item $Zip -Force }
            [IO.Compression.ZipFile]::CreateFromDirectory(
                $Dir, $Zip, [IO.Compression.CompressionLevel]::Optimal, (-not $Flat))
            return
        } catch {
            if ($i -eq $Retries) { throw "压缩失败（$Zip）：$($_.Exception.Message)" }
            Start-Sleep -Milliseconds 400
        }
    }
}

# 写 SHA256SUMS.txt（格式：`<sha256>  <文件名>`，与 sha256sum -c 兼容）
function Write-Sha256Sums([string]$OutFile, [System.IO.FileInfo[]]$Files) {
    $lines = foreach ($f in $Files) {
        $h = (Get-FileHash $f.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
        "$h  $($f.Name)"
    }
    [IO.File]::WriteAllText($OutFile, (($lines -join "`n") + "`n"), (New-Object Text.UTF8Encoding($false)))
}

# ——————————————————————————————————————————————————————————————
# 4. 外部命令（PS 5.1：$ErrorActionPreference='Stop' 会把外部程序的正常 stderr 当终止错误）
# ——————————————————————————————————————————————————————————————

function Invoke-External {
    param([string]$Exe, [string[]]$Arguments, [string]$WorkingDirectory = '.')
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        Push-Location $WorkingDirectory
        $output = & $Exe @Arguments 2>&1
        $code = $LASTEXITCODE
    } finally {
        Pop-Location
        $ErrorActionPreference = $prev
    }
    return [pscustomobject]@{ ExitCode = $code; Output = ($output | Out-String) }
}

# 判断一次 `Start-Process` 编译是否成功。
# ★ PS 5.1 下进程对象 `ExitCode` 可能是 $null（不是 0）—— `$null -ne 0` 为真会把
#   已经编好的平台判成失败（2026-12-08 实踩）。所以用「退出码 + stderr error: + 产物存在」三重判定。
function Test-BuildOk {
    param(
        [System.Diagnostics.Process]$Process,
        [string]$ErrPath,
        [string]$ExePath,
        [int]$MinBytes = 1MB
    )
    $code = $null
    try { $Process.Refresh(); $code = $Process.ExitCode } catch { $code = $null }
    $hasErr = $false
    if ($ErrPath -and (Test-Path $ErrPath)) {
        $hasErr = [bool](Select-String -Path $ErrPath -Pattern '^\s*error:|^error:' -ErrorAction SilentlyContinue)
    }
    $hasExe = ($ExePath -and (Test-Path $ExePath) -and ((Get-Item $ExePath).Length -gt $MinBytes))
    if ($hasErr) {
        $tail = (Get-Content $ErrPath -Encoding UTF8 -ErrorAction SilentlyContinue | Select-Object -Last 12) -join ' | '
        return [pscustomobject]@{ Ok = $false; Why = "stderr 有编译错误：$tail" }
    }
    if ($null -ne $code -and $code -ne 0) { return [pscustomobject]@{ Ok = $false; Why = "exit=$code" } }
    if (-not $hasExe) { return [pscustomobject]@{ Ok = $false; Why = "产物缺失或过小：$ExePath" } }
    if ($null -eq $code) {
        Write-Host "  （$([IO.Path]::GetFileName($ExePath)) 退出码不可读，已按产物与错误输出判定：OK）" -ForegroundColor DarkGray
    }
    return [pscustomobject]@{ Ok = $true; Why = '' }
}

# 包内反向自检：运行期配置/数据/日志绝不能进包（全局规范：可自愈配置不进仓库与发布包）。
# 返回违规文件列表（空 = 通过）。
function Get-PackForbiddenFiles([string]$Stage) {
    $files = Get-ChildItem $Stage -Recurse -File -ErrorAction SilentlyContinue
    $bad = @()
    foreach ($f in $files) {
        $rel = $f.FullName.Substring($Stage.Length).TrimStart('\', '/')
        if ($rel -match '^(?i:Config)[\\/][^\\/]+\.toml$') { $bad += $f; continue }
        if ($rel -match '^(?i:Data|Log)[\\/]') { $bad += $f; continue }
        if ($f.Extension -eq '.db' -or $f.Extension -eq '.db-shm' -or $f.Extension -eq '.db-wal') { $bad += $f }
    }
    return $bad
}
