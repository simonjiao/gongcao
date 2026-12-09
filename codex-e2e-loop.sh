#!/usr/bin/bash
set -euo pipefail

# 兼容旧入口：主脚本已更名为 ./e2e-loop.sh（默认引擎 agy，兼容 E2E_ENGINE / AGENT_ENGINE）。
SCRIPT_DIR="$(cd -- "$([[ "${BASH_SOURCE[0]}" == */* ]] && printf '%s' "${BASH_SOURCE[0]%/*}" || printf '.')" && pwd)"
export E2E_ENGINE="${E2E_ENGINE:-${AGENT_ENGINE:-codex}}"
exec /usr/bin/bash "${SCRIPT_DIR}/e2e-loop.sh" "$@"
