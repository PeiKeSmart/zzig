# zzig 一键回归：格式化（仅改动文件）-> 全量单测 -> 汇总报告（退出码 0/1，可直接接 CI）。
#
# - 阈值内置且**只能抬高**：`-MinTests` 默认等于当前基线（380 = `-Fresh` 全量执行的稳定总数）；
#   **保守提醒**：zig 命中缓存时只统计本次真正执行的步骤（总数会偏小），因此基线只在 `-Fresh` 下校验；
#   普通模式（快）只判「构建全部成功」，并打印本次实际计数供参考；
# - 格式化默认只检查 `git status` 里改动/新增的 `.zig`（仓库里有一批历史未格式化文件，
#   顺手全盘格式化属于「大面积格式化」——需要时显式 `-FmtAll`）；
# - 报告落 `artifacts/regression/report-<时间戳>.txt`，原始输出同目录另存；
# - 失败/跳过都会显式打印原因，禁止静默通过。
param(
    [int]$MinTests = 380,
    [switch]$FmtAll,
    [switch]$Fresh
)

$ErrorActionPreference = 'Continue'
$root = Split-Path -Parent $PSScriptRoot
Set-Location $root

$ts = Get-Date -Format 'yyyyMMdd-HHmmss'
$reportDir = Join-Path $root 'artifacts\regression'
New-Item -ItemType Directory -Force -Path $reportDir | Out-Null
$report = Join-Path $reportDir "report-$ts.txt"

function Log([string]$line) {
    $line | Tee-Object -FilePath $report -Append | Out-Host
}

$fails = 0
Log "== zzig 回归 @ $ts =="
Log "root     : $root"
Log "minTests : $MinTests"
if ($Fresh) { Log "fresh    : 是（临时本地缓存，强制重跑测试步骤）" }
Log ""

# 1) 格式化
$fmtTargets = @()
if ($FmtAll) {
    $fmtTargets = @('src')
}
else {
    $gitOk = $true
    $changed = @()
    $changed += & git diff --name-only -- '*.zig' 2>$null
    $changed += & git diff --cached --name-only -- '*.zig' 2>$null
    $changed += & git ls-files -o --exclude-standard -- '*.zig' 2>$null
    if ($LASTEXITCODE -ne 0) { $gitOk = $false }
    if (-not $gitOk) {
        Log "[SKIP] 取不到 git 改动清单（非 git 仓库？）；如需检查请显式 -FmtAll"
    }
    else {
        $fmtTargets = @($changed | Where-Object { $_ } | Sort-Object -Unique | Where-Object { Test-Path (Join-Path $root $_) })
    }
}

if ($fmtTargets.Count -eq 0) {
    Log "[SKIP] 本次没有改动的 .zig 文件，跳过格式化检查"
}
else {
    $fmtOut = & zig fmt --check @fmtTargets 2>&1 | Out-String
    $fmtCode = $LASTEXITCODE
    if ($fmtCode -eq 0) {
        Log "[PASS] zig fmt --check（$($fmtTargets.Count) 个改动文件）"
    }
    else {
        Log "[FAIL] zig fmt --check 未通过（exit $fmtCode），需要格式化的文件："
        Log $fmtOut.Trim()
        $fails++
    }
}

# 2) 全量单测：stdout / stderr 分开落文件（PS 管道会把 stderr 包成 ErrorRecord 而截断内容）
$outLog = Join-Path $reportDir "zig-test-$ts.stdout.log"
$errLog = Join-Path $reportDir "zig-test-$ts.stderr.log"
$zigArgs = @('build', 'test', '--summary', 'all')
$tempCache = $null
if ($Fresh) {
    # 本地缓存换个空目录 → run 步骤无命中，测试会真实执行；编译步骤仍命中全局缓存，不至于太慢。
    $tempCache = Join-Path $env:TEMP ("zzig-regression-cache-" + $ts)
    $zigArgs += @('--cache-dir', $tempCache)
}
$proc = Start-Process -FilePath 'zig' -ArgumentList $zigArgs `
    -NoNewWindow -Wait -PassThru -RedirectStandardOutput $outLog -RedirectStandardError $errLog
$testCode = $proc.ExitCode
if ($tempCache -and (Test-Path $tempCache)) {
    Remove-Item $tempCache -Recurse -Force -ErrorAction SilentlyContinue
}
$text = ''
if (Test-Path $outLog) { $text += (Get-Content $outLog -Encoding UTF8 -Raw) }
if (Test-Path $errLog) { $text += "`n" + (Get-Content $errLog -Encoding UTF8 -Raw) }

$m = [regex]::Match($text, '(\d+)/(\d+) tests passed')
if ($testCode -ne 0) {
    Log "[FAIL] zig build test（exit $testCode）"
    Log "       输出：$outLog / $errLog"
    $fails++
}
elseif (-not $m.Success) {
    # 全缓存命中时 zig 只打「steps succeeded」，不重复报测试计数（缓存键含源码哈希，等价上次通过）
    if ($text -match 'Build Summary: \d+/\d+ steps succeeded' -and $text -match 'cached') {
        Log "[PASS] zig build test：构建成功（全部命中缓存，测试未重跑；需真实计数与基线校验用 -Fresh）"
    }
    else {
        Log "[FAIL] 未能解析测试汇总（输出格式变了？）"
        Log "       输出：$outLog / $errLog"
        $fails++
    }
}
else {
    $passed = [int]$m.Groups[1].Value
    $total = [int]$m.Groups[2].Value
    if (-not $Fresh) {
        # 缓存命中会少统计部分步骤（总数偏小），与全量基线不可比；只判构建成功
        Log "[PASS] zig build test：本次执行 $passed/$total 通过（普通模式不校验基线；需校验用 -Fresh）"
    }
    elseif ($passed -lt $MinTests) {
        Log "[FAIL] 通过数 $passed < 基线 $MinTests（测试数只允许抬高，不允许下降）"
        $fails++
    }
    else {
        Log "[PASS] zig build test（Fresh）：$passed/$total 通过（基线 $MinTests）"
    }
}

Log ""
if ($fails -eq 0) {
    Log "RESULT: PASS（0 失败）"
    Log "报告：$report"
    exit 0
}
Log "RESULT: FAIL（$fails 项失败）"
Log "报告：$report"
exit 1
