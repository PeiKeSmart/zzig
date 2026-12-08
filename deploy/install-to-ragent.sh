#!/bin/sh
# =============================================================================
# 把「元件邦」（YuanJianBang）安装到本机星尘（Pek.RAgent）托管（Linux）
# -----------------------------------------------------------------------------
# 两种部署形态（与 Windows 脚本一致）：
#
#   --mode standard（默认）：整个应用直接放在站点目录，星尘就地拉起入口程序
#       （C# 星尘在没有 zip 时影子模式同样降级为标准模式，行为一致）
#       升级：停子服务 -> 覆盖程序文件 -> 启动（本脚本可重复执行）
#
#   --mode shadow：部署包 YunJianBang.zip 放站点目录，星尘解压到 ../shadow/{名称}-{MD5} 运行
#       升级：覆盖 YunJianBang.zip 即完成（ReloadOnChange 自动重启）
#
# 星尘向子进程注入环境变量 `BasePath=<工作目录>`（C# / Rust 版同一契约）。本程序按
# `--base` > `BasePath` > 当前目录 定位运行目录，因此两种模式下 Config / Data / Log
# 都在站点目录，升级不丢数据（对应 src/main.zig 的 base 解析）。
#
# 用法：
#   sudo sh install-to-ragent.sh --dir /www/YunJianBang                       # 站点目录已放好应用
#   sudo sh install-to-ragent.sh --from-dir ./publish --dir /www/YunJianBang  # 同步发布目录到站点目录
#   sudo sh install-to-ragent.sh --package ./YunJianBang.zip --mode shadow  # zip 影子模式
#   sudo sh install-to-ragent.sh --dir /www/YunJianBang --unregister          # 从星尘注销
#
# 选项：
#   --dir <目录>         站点目录（默认 /www/YunJianBang）
#  --from-dir <目录>    应用目录来源：同步到站点目录（跳过 Config/Data/Log）
#  --package <zip>      zip 部署包（shadow 模式）
#  --mode <模式>        standard（默认，目录就地）/ shadow（zip 影子）
#  --name <名称>        星尘子服务名（默认 yunjianbang）
#  --entry <文件>       入口程序文件名（默认 yunjianbang；不是 .exe 就写无扩展名）
#  --args "<参数>"      启动参数（可选）
#  --urls <地址>        覆盖监听地址（追加为 `--listen <地址>`）
#  --health <URL>       就绪检查地址（默认 http://127.0.0.1:8610/healthz）
#   --agent-exe <路径>   指定星尘程序（跳过自动探测）
#   --no-register        只就位文件，不注册进星尘
#   --unregister         从星尘注销（停止 + 移除条目，保留文件）
#   --dry-run            只打印计划，不执行
#   -h | --help          显示帮助
#
# 前置条件：服务器已装 Pek.RAgent（Rust 版 pek-ragent）；8610 端口未被占用；
#          川流云已建好应用（client_id / 回调地址）并拿到 client_secret。
# =============================================================================
set -e

# =============================================================================
# ★ 项目常量（**把本模板复制到你的项目 deploy/ 后，改这一段就够了**）
#   下面注释里出现的「元件邦 / yunjianbang / 8610」只是示例文案，
#   不影响行为；行为只由这几个变量决定。
# =============================================================================
APP_TITLE="元件邦"                        # 展示名（只用于提示文案）
NAME="yunjianbang"                       # 星尘子服务名（默认入口名同此）
DIR="/www/YunJianBang"                   # 站点目录（配置/数据/日志的落点）
ENTRY_NAME="yunjianbang"                 # 入口程序文件名（Linux 无扩展名）
HEALTH="http://127.0.0.1:8610/healthz"    # 就绪检查地址（应与程序 listen_port 一致）
RUNTIME_DIRS="Config Data Log"            # 升级时不覆盖的顶层目录
CONFIG_FILE="Config/YunJianBang.toml"    # 首启要校验的配置文件（空 = 不校验）
CONFIG_SECRET_KEY="client_secret"        # 该文件里必须非空的键（空 = 不校验）
# =============================================================================

FROM_DIR=""
PKG=""
# **默认 standard（目录就地）—— 与参考项目 HlktechFenLiu 一致**：
# 应用已就位时直接跑本脚本就能注册成功；要 zip 影子部署再传 --mode shadow +
# --package（或把 <名称>.zip 放到站点目录）。
MODE="standard"
ARGS=""
URLS=""
AGENT_EXE=""
ALLOW_LOOPBACK_PLAIN=0
DO_REGISTER=1
DO_UNREGISTER=0
DRY_RUN=0
DIR_EXPLICIT=0

# 首次安装的配置由**程序自己生成**（内置默认模板，缺键自愈），不从发布目录 seed
# 保留该变量与 seed_dir()：与参考脚本结构一致；本工程 SEED_DIRS 为空，不会被调用
SEED_DIRS=""

usage() {
    cat <<'EOF'
用法：
  sudo sh install-to-ragent.sh [--from-dir <应用目录> | --package <YunJianBang.zip>] --dir <站点目录>

选项：
  --dir <目录>         站点目录（默认 /www/YunJianBang）
  --from-dir <目录>    应用目录来源：同步到站点目录
  --package <zip>      zip 部署包（shadow 模式）
  --mode <模式>        standard（默认）/ shadow
  --name <名称>        星尘子服务名（默认 yunjianbang）
  --entry <文件>       入口程序文件名（默认 yunjianbang）
  --args "<参数>"      启动参数（可选）
  --urls <地址>        覆盖监听地址（追加为 `--listen <地址>`）
  --health <URL>       就绪检查地址（默认 http://127.0.0.1:8610/healthz）
  --agent-exe <路径>   指定星尘程序（跳过自动探测）
  --allow-loopback-plain  星尘开了 TLS 时自动放行回环明文（会先备份 StarAgent.config）
  --no-register        只就位文件，不注册进星尘
  --unregister         从星尘注销（停止 + 移除条目，保留文件）
  --dry-run            只打印计划，不执行
  -h | --help          显示帮助
EOF
    exit 0
}

while [ $# -gt 0 ]; do
    case "$1" in
        --dir)       [ -n "${2:-}" ] || { echo "错误：--dir 缺少参数" >&2; exit 2; }; DIR=$2; DIR_EXPLICIT=1; shift 2 ;;
        --from-dir)  [ -n "${2:-}" ] || { echo "错误：--from-dir 缺少参数" >&2; exit 2; }; FROM_DIR=$2; shift 2 ;;
        --package)   [ -n "${2:-}" ] || { echo "错误：--package 缺少参数" >&2; exit 2; }; PKG=$2; shift 2 ;;
        --mode)      [ -n "${2:-}" ] || { echo "错误：--mode 缺少参数" >&2; exit 2; }; MODE=$2; shift 2 ;;
        --name)      [ -n "${2:-}" ] || { echo "错误：--name 缺少参数" >&2; exit 2; }; NAME=$2; shift 2 ;;
        --entry)     [ -n "${2:-}" ] || { echo "错误：--entry 缺少参数" >&2; exit 2; }; ENTRY_NAME=$2; shift 2 ;;
        --args)      ARGS=${2:-}; shift 2 ;;
        --urls)      URLS=${2:-}; shift 2 ;;
        --health)    HEALTH=${2:-}; shift 2 ;;
        --agent-exe) AGENT_EXE=${2:-}; shift 2 ;;
        --allow-loopback-plain) ALLOW_LOOPBACK_PLAIN=1; shift ;;
        --no-register) DO_REGISTER=0; shift ;;
        --unregister) DO_UNREGISTER=1; shift ;;
        --dry-run) DRY_RUN=1; shift ;;
        -h|--help) usage ;;
        *) echo "未知参数：$1（-h 查看用法）" >&2; exit 2 ;;
    esac
done

case "$MODE" in
    standard|shadow) ;;
    *) echo "错误：--mode 只支持 standard / shadow" >&2; exit 2 ;;
esac

# ---- 执行位置判定：同一份脚本，放哪里都能用 ----
#   A) 发布/打包目录（脚本与程序放在一起）：站点目录 = 脚本所在目录；
#   A2) 脚本在应用目录的子目录里（如 <应用目录>/deploy/）：站点目录 = 上一级；
#   B) 仓库 deploy 目录：站点目录 = 默认 /www/YunJianBang。
# 显式 --dir 永远优先。
SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
PARENT_DIR=$(dirname "$SCRIPT_DIR")
is_published_layout() {
    d=$1; e=$2
    for f in "$d/$e" "$d/$e.exe" "$d/yunjianbang" "$d/yunjianbang.exe" \
             "$d/YunJianBang.zip" "$d/yunjianbang.zip"; do
        [ -f "$f" ] && return 0
    done
    return 1
}
# 入口缺失时的可操作提示
entry_missing_hint() {
    echo "      站点目录里没有入口程序：$1" >&2
    if [ "$PARENT_DIR" != "$SCRIPT_DIR" ] && is_published_layout "$PARENT_DIR" "$ENTRY_NAME"; then
        echo "      上级目录是应用目录：$PARENT_DIR（把脚本放到该目录根，或加 --dir '$PARENT_DIR'）" >&2
    fi
    echo "      处置：① --from-dir <发布目录>（同步程序文件）；② --dir <应用目录>（应用已就位）；③ --no-register（只就位文件）" >&2
}
PUBLISHED_LAYOUT=0
SITE_FROM_PARENT=0
if is_published_layout "$SCRIPT_DIR" "$ENTRY_NAME"; then
    PUBLISHED_LAYOUT=1
elif [ "$PARENT_DIR" != "$SCRIPT_DIR" ] && is_published_layout "$PARENT_DIR" "$ENTRY_NAME"; then
    PUBLISHED_LAYOUT=1
    SITE_FROM_PARENT=1
fi
if [ "$DIR_EXPLICIT" = 0 ] && [ "$PUBLISHED_LAYOUT" = 1 ]; then
    if [ "$SITE_FROM_PARENT" = 1 ]; then DIR="$PARENT_DIR"; else DIR="$SCRIPT_DIR"; fi
fi

# 显式 --urls 时追加为程序的 `--listen`（元件邦不是 ASP.NET：没有 --urls 参数）
if [ -n "$URLS" ]; then
    ARGS="${ARGS:+$ARGS }--listen $URLS"
fi

# 影子部署包默认名（与 tools/build-package.ps1 产物一致）
ZIP_NAME="$NAME.zip"
ZIP_PATH="$DIR/$ZIP_NAME"
AGENT_PORT=5501

# ---- 星尘探测（Rust 版优先）----
detect_agent_exe() {
    if [ -n "$AGENT_EXE" ]; then
        if [ -f "$AGENT_EXE" ]; then printf '%s\n' "$AGENT_EXE"; return 0; fi
        echo "警告：--agent-exe 指定的文件不存在：$AGENT_EXE" >&2
    fi
    if command -v systemctl >/dev/null 2>&1; then
        for unit in StarAgentRust StarAgent staragent; do
            exe=$(systemctl show -p ExecStart --value "$unit" 2>/dev/null | sed -n 's/.*path=\([^ ;]*\).*/\1/p' | head -n 1)
            if [ -n "$exe" ] && [ -f "$exe" ]; then printf '%s\n' "$exe"; return 0; fi
        done
    fi
    if command -v pidof >/dev/null 2>&1; then
        pid=$(pidof pek-ragent 2>/dev/null | awk '{print $1}')
        if [ -n "$pid" ]; then
            exe=$(readlink -f "/proc/$pid/exe" 2>/dev/null || true)
            if [ -n "$exe" ] && [ -f "$exe" ]; then printf '%s\n' "$exe"; return 0; fi
        fi
    fi
    for p in /www/Agent/pek-ragent /opt/staragent/pek-ragent /opt/StarAgentRust/pek-ragent /usr/local/bin/pek-ragent; do
        if [ -f "$p" ]; then printf '%s\n' "$p"; return 0; fi
    done
    return 1
}

# ---- 面板接口（端口/TLS 读自 Config/StarAgent.config；接口失败自动回退命令行）----
agent_api_init() {
    agent_dir=$(dirname "$AGENT")
    if [ -L "$AGENT" ]; then agent_dir=$(dirname "$(readlink -f "$AGENT" 2>/dev/null || echo "$AGENT")"); fi
    agent_cfg="$agent_dir/Config/StarAgent.config"
    AGENT_CFG="$agent_cfg"
    AGENT_PORT=$(sed -n 's:.*<LocalPort>[[:space:]]*\([0-9][0-9]*\)[[:space:]]*</LocalPort>.*:\1:p' "$agent_cfg" 2>/dev/null | head -n 1)
    [ -n "$AGENT_PORT" ] || AGENT_PORT=5501
    AGENT_SCHEME=http
    if sed -n 's:.*<Tls>[[:space:]]*\([Tt][Rr][Uu][Ee]\)[[:space:]]*</Tls>.*:true:p' "$agent_cfg" 2>/dev/null | grep -q true; then
        AGENT_SCHEME=https
    fi
    AGENT_BASE="$AGENT_SCHEME://127.0.0.1:$AGENT_PORT"
}

# 星尘开了 TLS 时：提示（或显式 --allow-loopback-plain 自动写入）「回环明文放行」。
# 注意：本工程配置里**没有** StarAgentPort 这类字段（星尘配置由 zzig.staragent 运行期定位），
#      安装期不往 Config/YunJianBang.toml 里塞未知键，避免把用户配置写脏。
sync_site_agent_settings() {
    [ "${AGENT_SCHEME:-http}" = "https" ] || return 0
    cfg="${AGENT_CFG:-}"
    # 星尘的放行项是 PlainAllowLoopbackPrefixes（默认值 /ipdb）；不能插第二个同名标签，只能合并值
    tag='PlainAllowLoopbackPrefixes'
    need='/ipdb;/RestartService;/star'
    line="<$tag>$need</$tag>"
    if [ -z "$cfg" ] || [ ! -f "$cfg" ]; then
        echo "      星尘控制端口启用了 TLS：请在星尘 Config/StarAgent.config 里把该项改为：" >&2
        echo "        $line" >&2
        return 0
    fi
    cur=$(sed -n "s:.*<$tag>\(.*\)</$tag>.*:\1:p" "$cfg" | head -n 1)
    has_item() { printf '%s' "$1" | tr ';,' '\n\n' | tr -d ' \t\r' | grep -qx "$2"; }
    if [ -n "$cur" ] && has_item "$cur" '/RestartService' && has_item "$cur" '/star'; then
        echo "      星尘配置已放行回环明文（$cfg 的 $tag）"
        return 0
    fi
    if [ "$ALLOW_LOOPBACK_PLAIN" != "1" ]; then
        echo "      星尘控制端口启用了 TLS，后台「重启服务」按钮将无法调用它。" >&2
        if [ -n "$cur" ]; then
            echo "      要让按钮可用，请把 $cfg 里的 <$tag> 改为：" >&2
        else
            echo "      要让按钮可用，请在 $cfg 里加入一行：" >&2
        fi
        echo "        $line" >&2
        echo "      （然后重启星尘；或重跑安装时加 --allow-loopback-plain 自动写入）" >&2
        return 0
    fi
    cp -f "$cfg" "$cfg.bak" 2>/dev/null || true
    if [ -n "$cur" ]; then
        # 合并：必需项在前，保留用户额外前缀
        merged="$need"
        for item in $(printf '%s' "$cur" | tr ';,' '  '); do
            case "$item" in
                /ipdb|/RestartService|/star) ;;
                *) merged="$merged;$item" ;;
            esac
        done
        sed -i "s:<$tag>.*</$tag>:<$tag>$merged</$tag>:" "$cfg"
    elif grep -q '</StarAgent>' "$cfg"; then
        sed -i "s:</StarAgent>:  $line\n</StarAgent>:" "$cfg"
    elif grep -q '</Config>' "$cfg"; then
        sed -i "s:</Config>:  $line\n</Config>:" "$cfg"
    else
        printf '\n%s\n' "$line" >> "$cfg"
    fi
    echo "      已在 $cfg 写入回环明文放行（备份 StarAgent.config.bak）"
    echo "      请重启星尘一次使放行生效；之后按钮即可长期使用"
}

# 调面板接口：api_curl <方法> <路径> [JSON 体]
# 输出响应体；HTTP 状态码写全局 API_CODE（000 = 连接失败）
api_curl() {
    if command -v curl >/dev/null 2>&1; then
        if [ -n "${3:-}" ]; then
            if ! api_raw=$(curl -sk -m 20 -X "$1" -H 'Content-Type: application/json' -d "$3" -w '\n%{http_code}' "$AGENT_BASE$2" 2>/dev/null); then
                API_CODE=000; API_BODY=""; return 1
            fi
        else
            if ! api_raw=$(curl -sk -m 20 -X "$1" -w '\n%{http_code}' "$AGENT_BASE$2" 2>/dev/null); then
                API_CODE=000; API_BODY=""; return 1
            fi
        fi
    else
        API_CODE=000; API_BODY=""; return 1
    fi
    API_CODE=$(printf '%s' "$api_raw" | tail -n 1)
    API_BODY=$(printf '%s' "$api_raw" | sed '$d')
    printf '%s' "$API_BODY"
    return 0
}

# 面板接口是否可用（要求 HTTP 200）
agent_api_ok() {
    api_curl GET /api/status >/dev/null
    [ "$API_CODE" = "200" ]
}

# 响应体截断（日志可读）
shorten() {
    s=$(printf '%s' "$1" | tr '\n' ' ')
    if [ ${#s} -gt 300 ]; then s=$(printf '%s…' "$(printf '%s' "$s" | cut -c1-300)"); fi
    printf '%s' "$s"
}

# 回退：命令行注册（直接写 Config/StarAgent.config，不依赖面板接口）
cli_register() {
    echo "      改用命令行注册（直接写配置文件，不依赖面板接口）"
    rc=0
    if [ -n "$ARGS" ]; then
        "$AGENT" -AddService "$NAME" "$ENTRY" "$DIR" "$ARGS" || rc=$?
    else
        "$AGENT" -AddService "$NAME" "$ENTRY" "$DIR" || rc=$?
    fi
    if [ "$rc" -ne 0 ]; then
        echo "      命令行注册失败（退出码 $rc）：检查 $(dirname "$AGENT")/Config/StarAgent.config 的写权限" >&2
        exit 1
    fi
    echo "      命令行注册默认 Mode=shadow；无 zip 时星尘会降级为标准模式（就地运行），需要显式 standard 请在面板「子服务」页修改"
}

# 查找入口程序（--entry 指定名 -> 名称匹配 -> 唯一可执行文件）
find_entry() {
    d=$1; n=$2; prefer=$3
    if [ -n "$prefer" ] && [ -f "$d/$prefer" ]; then printf '%s\n' "$d/$prefer"; return 0; fi
    if [ -f "$d/$n" ]; then printf '%s\n' "$d/$n"; return 0; fi
    if [ -f "$d/$n.exe" ]; then printf '%s\n' "$d/$n.exe"; return 0; fi
    count=0; last=""
    for f in "$d"/*; do
        [ -f "$f" ] || continue
        case "$f" in
            *.dll|*.json|*.pdb|*.xml|*.sh|*.ps1|*.config|*.cmd) continue ;;
        esac
        if [ -x "$f" ]; then count=$((count + 1)); last=$f; fi
    done
    if [ "$count" = 1 ]; then printf '%s\n' "$last"; return 0; fi
    return 1
}

# 运行时目录「只补缺失」
# 运行时目录「只补缺失」（参考脚本原样保留；本工程首次配置由程序生成，SEED_DIRS 为空）
seed_dir() {
    src=$1; dst=$2; label=$3
    [ -d "$src" ] || return 0
    mkdir -p "$dst"
    ( cd "$src" && find . -type f ) | while IFS= read -r rel; do
        target="$dst/${rel#./}"
        if [ ! -f "$target" ]; then
            mkdir -p "$(dirname "$target")"
            cp -f "$src/${rel#./}" "$target"
            echo "      已初始化 ${label}：${rel#./}"
        fi
    done
}

# ---- 注销 ----
if [ "$DO_UNREGISTER" = 1 ]; then
    echo "注销子服务 [$NAME]（保留文件）…"
    AGENT=$(detect_agent_exe || true)
    [ -n "$AGENT" ] || { echo "未探测到星尘：请用 --agent-exe 指定 pek-ragent 路径" >&2; exit 1; }
    agent_api_init
    if [ "$DRY_RUN" = 1 ]; then
        echo "[干跑] $AGENT -StopService $NAME"
        echo "[干跑] POST $AGENT_BASE/star/removeService {\"serviceName\":\"$NAME\"}"
        exit 0
    fi
    "$AGENT" -StopService "$NAME" >/dev/null 2>&1 || true
    RESP=$(api_curl POST /star/removeService "{\"serviceName\":\"$NAME\"}")
    echo "      removeService → HTTP $API_CODE：$(shorten "$RESP")"
    if [ "$API_CODE" != "200" ]; then
        echo "      接口未生效：请在面板「子服务」页删除 [$NAME]，或编辑 $(dirname "$AGENT")/Config/StarAgent.config"
    fi
    echo "已请求星尘移除 [$NAME]（可在面板「子服务」页确认）；文件保留。"
    exit 0
fi

# ---- 计划 ----
echo "安装计划（元件邦）："
if [ "$SITE_FROM_PARENT" = 1 ]; then
    echo "  执行位置：上级目录为发布/打包目录（$PARENT_DIR）"
elif [ "$PUBLISHED_LAYOUT" = 1 ]; then
    echo "  执行位置：发布/打包目录（$SCRIPT_DIR）"
else
    echo "  执行位置：脚本所在目录（非打包目录）（$SCRIPT_DIR）"
fi
echo "  站点目录：$DIR"
echo "  部署模式：$MODE"
[ -n "$FROM_DIR" ] && echo "  应用来源：$FROM_DIR（同步到站点目录）"
[ -n "$PKG" ] && echo "  部署包：  $PKG"
echo "  子服务名：$NAME"
echo "  入口程序：$ENTRY_NAME"
echo "  就绪检查：$HEALTH"

if [ "$MODE" = "shadow" ] && [ -z "$PKG" ] && [ ! -f "$ZIP_PATH" ] && [ ! -f "$DIR/$ZIP_NAME" ]; then
    echo "提示：shadow 模式没有部署包，将在 [1/5] 自动降级为 standard（目录就地）" >&2
fi

if [ "$DRY_RUN" = 1 ]; then
    [ -n "$FROM_DIR" ] && echo "[干跑] 同步 $FROM_DIR -> $DIR（跳过 Config/Data/Log 等运行时目录）"
    [ -n "$PKG" ] && echo "[干跑] 复制 $PKG -> $ZIP_PATH"
    echo "[干跑] 注册：POST <星尘面板接口，默认 127.0.0.1:5501>/star/addService { mode: $MODE }"
    exit 0
fi

mkdir -p "$DIR"
# 站点目录必须是绝对路径：星尘按自身 base 解析相对路径，否则会去 Agent 目录找程序
DIR=$(cd "$DIR" && pwd)
ZIP_PATH="$DIR/$ZIP_NAME"
# 兼容旧名 yunjianbang.zip
if [ ! -f "$ZIP_PATH" ] && [ -f "$DIR/yunjianbang.zip" ]; then ZIP_PATH="$DIR/yunjianbang.zip"; fi

# ---- [1/5] 文件就位 ----
echo "[1/5] 文件就位"
if [ -n "$PKG" ]; then
    [ -f "$PKG" ] || { echo "错误：部署包不存在：$PKG" >&2; exit 1; }
    cp -f "$PKG" "$ZIP_PATH"
    echo "      部署包：$ZIP_PATH"
    ENTRY="$ZIP_PATH"
elif [ -n "$FROM_DIR" ]; then
    [ -d "$FROM_DIR" ] || { echo "错误：应用来源不存在：$FROM_DIR" >&2; exit 1; }
    ( cd "$FROM_DIR" && find . -type f ) | while IFS= read -r rel; do
        top=${rel#./}
        top=${top%%/*}
        skip=0
        for d in $RUNTIME_DIRS; do
            if [ "$top" = "$d" ]; then skip=1; break; fi
        done
        [ "$skip" = 1 ] && continue
        target="$DIR/${rel#./}"
        mkdir -p "$(dirname "$target")"
        cp -f "$FROM_DIR/${rel#./}" "$target"
    done
    ENTRY=$(find_entry "$DIR" "$NAME" "$ENTRY_NAME" || true)
    if [ -z "$ENTRY" ]; then
        echo "错误：站点目录中未找到入口程序（$ENTRY_NAME / $NAME / 唯一可执行文件）：$DIR" >&2
        entry_missing_hint "$DIR"
        exit 1
    fi
    chmod +x "$ENTRY" 2>/dev/null || true
    echo "      入口程序：$ENTRY"
else
    # 要求 shadow 但既没给 --package、站点目录也没有 <名称>.zip →
    # **自动降级 standard（就地运行）**，不报错退出。
    # 与星尘行为一致：没 zip 时影子模式本就降级为标准模式；
    # 也与参考项目「目录已就位直接跑」的用法一致。
    if [ "$MODE" = "shadow" ] && [ ! -f "$ZIP_PATH" ]; then
        echo "      提示：要求 shadow，但既没给 --package、站点目录也没有 $ZIP_NAME" >&2
        echo "            → 自动按 standard（目录就地）继续；要影子部署请重跑并加 --mode shadow --package <zip>" >&2
        MODE="standard"
    fi
    if [ "$MODE" = "shadow" ]; then
        ENTRY="$ZIP_PATH"
    else
        ENTRY=$(find_entry "$DIR" "$NAME" "$ENTRY_NAME" || true)
        if [ -z "$ENTRY" ]; then
            echo "错误：站点目录中未找到入口程序（$ENTRY_NAME / $NAME / 唯一可执行文件）：$DIR（可用 --from-dir 同步）" >&2
            entry_missing_hint "$DIR"
            exit 1
        fi
        chmod +x "$ENTRY" 2>/dev/null || true
        echo "      使用既有应用：$ENTRY"
    fi
fi

# 本工程是 Zig 单文件二进制（SQLite 已静态编入）：**没有** .NET / ASP.NET Core 运行时依赖，
# 参考脚本里的「运行时检查 + print_runtime_install_hint」整段删除（无对应物）。

# ---- [2/5] 配置初始化（模板由程序自己生成，绝不覆盖既有配置）----
echo "[2/5] 配置初始化"
if [ -z "$CONFIG_FILE" ] || [ -z "$CONFIG_SECRET_KEY" ]; then
    echo "      未配置 CONFIG_FILE / CONFIG_SECRET_KEY → 跳过配置校验（程序首启自生成配置）"
    CFG=""
else
    CFG="$DIR/$CONFIG_FILE"
fi
if [ -n "$CFG" ] && [ -f "$CFG" ]; then
    secret=$(sed -n "s:^[[:space:]]*$CONFIG_SECRET_KEY[[:space:]]*=[[:space:]]*\"\(.*\)\".*:\1:p" "$CFG" | head -n 1)
    if [ -n "$secret" ]; then
        echo "      配置已存在：$CFG（$CONFIG_SECRET_KEY 已填）"
    else
        echo "      [警告] $CFG 的 $CONFIG_SECRET_KEY 为空：程序可能「配置未就绪，拒绝启动」" >&2
        echo "             先把 $CONFIG_SECRET_KEY 填好，再启动服务。" >&2
    fi
elif [ -n "$CFG" ] && [ -f "$DIR/$ENTRY_NAME" ]; then
    # 程序首启会按内置模板写配置文件，然后因关键项为空退出 ——
    # 正好用它生成模板（一般不会监听端口）。
    echo "      首次安装：运行一次程序生成配置模板…"
    "$DIR/$ENTRY_NAME" --base "$DIR" >/dev/null 2>&1 || true
    if [ -f "$CFG" ]; then
        echo "      已生成配置模板：$CFG"
        echo "      [警告] 请先填 $CONFIG_SECRET_KEY 等必填项，再启动服务。" >&2
    else
        echo "      [警告] 未能生成配置模板（$CFG）：手动运行 \"$DIR/$ENTRY_NAME\" --base \"$DIR\" 看报错" >&2
    fi
else
    echo "      站点目录里没有 $ENTRY_NAME，跳过配置初始化（先完成 [1/5] 就位）"
fi

# ---- [3/5] 停止旧实例 ----
AGENT=$(detect_agent_exe || true)
if [ -n "$AGENT" ]; then agent_api_init; fi
# 星尘控制端口 / 后台「重启服务」前置：写入真实端口（必要时提示放行回环明文）
[ -n "$AGENT" ] && sync_site_agent_settings
START_FAILED=0
if [ "$DO_REGISTER" = 1 ] && [ -n "$AGENT" ]; then
    echo "[3/5] 停止旧实例：$NAME"
    "$AGENT" -StopService "$NAME" >/dev/null 2>&1 || true
else
    echo "[3/5] 跳过停止（未注册或未探测到星尘）"
fi

# ---- [4/5] 注册 ----
if [ "$DO_REGISTER" = 0 ]; then
    echo "[4/5] --no-register：跳过星尘注册"
elif [ -z "$AGENT" ]; then
    echo "[4/5] 未探测到星尘：跳过注册"
    echo "      请在星尘面板「子服务」页手动注册：名称 $NAME，程序 $ENTRY，目录 $DIR，模式 $MODE"
elif [ "$(basename "$AGENT")" != "pek-ragent" ] && [ "$(basename "$AGENT")" != "pek-ragent.exe" ]; then
    echo "[4/5] 检测到非 Rust 版星尘：$AGENT（无当前注册接口）"
    echo "      请在星尘面板注册：名称 $NAME，程序 $ENTRY，目录 $DIR"
else
    echo "[4/5] 注册到星尘：$AGENT（面板接口 $AGENT_BASE）"
    if agent_api_ok; then
        # 面板接口可设置 mode / healthCheck（命令行 -AddService 只写 shadow 默认值）
        BODY="{\"name\":\"$NAME\",\"fileName\":\"$ENTRY\",\"workingDirectory\":\"$DIR\",\"mode\":\"$MODE\",\"enable\":true,\"reloadOnChange\":true"
        [ -n "$HEALTH" ] && BODY="$BODY,\"healthCheck\":\"$HEALTH\""
        [ -n "$ARGS" ] && BODY="$BODY,\"arguments\":\"$ARGS\""
        BODY="$BODY}"
        RESP=$(api_curl POST /star/addService "$BODY")
        echo "      addService → HTTP $API_CODE：$(shorten "$RESP")"
        if [ "$API_CODE" = "200" ] && printf '%s' "$RESP" | grep -q '"code":[[:space:]]*0'; then
            # 启动子服务（接口是 POST；GET 会 404）
            START_RESP=$(api_curl POST /star/startService "{\"serviceName\":\"$NAME\"}")
            echo "      startService → HTTP $API_CODE：$(shorten "$START_RESP")"
            if [ "$API_CODE" != "200" ] || ! printf '%s' "$START_RESP" | grep -q '"code":[[:space:]]*0'; then
                START_FAILED=1
                echo "      启动未成功（应用启动后即退出）。排查顺序："
                echo "      1) 前台直跑看真实报错：cd $DIR && ./$(basename "$ENTRY") --base \"$DIR\""
                echo "      2) 配置未就绪（$CONFIG_SECRET_KEY 为空 → 进程退出）：填好 $DIR/$CONFIG_FILE 后重启子服务"
                echo "      3) 端口被占用 / listen_port 不是 8610：改上述配置，或加 --urls <监听地址>（追加为 --listen）"
                echo "      4) 想留子进程日志：面板「子服务」→ 编辑 → 勾 Debug（输出落 $(dirname "$AGENT")/Log/app-$NAME.log）"
            fi
        else
            echo "      面板接口未生效（HTTP $API_CODE，响应可能因鉴权/版本差异为空）→ 自动回退命令行"
            cli_register
        fi
    else
        echo "      面板接口不可达（$AGENT_BASE/api/status，HTTP $API_CODE）→ 自动回退命令行"
        cli_register
    fi
fi

# ---- [5/5] 就绪检查 ----
if [ "$DO_REGISTER" != 1 ] || [ -z "$HEALTH" ] || ! command -v curl >/dev/null 2>&1; then
    echo "[5/5] 跳过就绪检查"
elif [ "$START_FAILED" = 1 ]; then
    echo "[5/5] 跳过就绪检查（应用启动失败，先按 [4/5] 的排查处理后重跑）"
else
    echo "[5/5] 等待就绪（$HEALTH，最多约 40 秒）…"
    # 用 curl 自带重试（--retry-connrefused）；老版本 curl 不认该参数时自动退化，不用 sleep 轮询
    if curl -s -m 3 -o /dev/null --retry 20 --retry-delay 2 --retry-connrefused "$HEALTH" 2>/dev/null; then
        echo "      已就绪"
    else
        echo "      暂未响应（可能仍在启动，或等待星尘拉起）"
        echo "      常见原因：配置未就绪（client_secret 为空）/ 端口与健康检查不一致 / 首次初始化建库较慢"
        echo "      前台直跑可看到真实报错：cd $DIR && ./$(basename "$ENTRY") --base \"$DIR\""
    fi
fi

echo ""
echo "=============================================================="
if [ "$START_FAILED" = 1 ]; then
    echo " [$NAME] 已就位，但未就绪（应用未成功启动）"
    echo "   原因：应用启动后退出（前台直跑看报错：cd $DIR && ./$(basename "$ENTRY") --base \"$DIR\"）"
else
    echo " [$NAME] 安装完成"
fi
echo "   站点目录：$DIR"
echo "   入口：    $ENTRY"
echo "   模式：    $MODE"
if [ "$MODE" = "standard" ]; then
    echo "   升级：    重跑本脚本（或停服务 -> 覆盖程序文件 -> 启动）"
else
    echo "   升级：    覆盖 $ZIP_PATH 后星尘自动重启"
fi
echo "=============================================================="
