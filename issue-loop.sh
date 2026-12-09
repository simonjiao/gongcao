#!/usr/bin/bash
set -euo pipefail

# 通用开发循环入口：默认使用 DEV_ENGINE -> AGENT_ENGINE -> agy。
# 首次使用：./issue-loop.sh login（或指定 DEV_ENGINE=codex ./issue-loop.sh login）。
SCRIPT_DIR="$(cd -- "$([[ "${BASH_SOURCE[0]}" == */* ]] && printf '%s' "${BASH_SOURCE[0]%/*}" || printf '.')" && pwd)"
DEV_ENGINE="${DEV_ENGINE:-${AGENT_ENGINE:-agy}}"
exec /usr/bin/bash "${SCRIPT_DIR}/lib/issue-loop.sh" "$DEV_ENGINE" "$@"
