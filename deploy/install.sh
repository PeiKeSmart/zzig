#!/usr/bin/env bash
# YuanJianBang（Zig 版）安装入口（Linux / macOS）：注册到本机星尘并启动。
# 薄封装：原样转调同目录（或上级 deploy 目录）的 install-to-ragent.sh，参数全透传。
#
#   ./install.sh --dry-run
#   ./install.sh --site-dir /www/YuanJianBang
#   ./install.sh --agent-exe /www/staragent/pek-ragent
#   ./install.sh --unregister
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
engine="$here/install-to-ragent.sh"
if [ ! -f "$engine" ]; then engine="$here/../deploy/install-to-ragent.sh"; fi
if [ ! -f "$engine" ]; then
    echo "[失败] 缺少安装引擎 install-to-ragent.sh（本目录或 ../deploy）" >&2
    exit 1
fi
exec bash "$engine" "$@"
