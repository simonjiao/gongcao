#!/usr/bin/bash
set -euo pipefail

# 兼容旧入口：主脚本已更名为 ./review-loop.sh（默认引擎 agy，兼容 REVIEW_ENGINE / AGENT_ENGINE）。
SCRIPT_DIR="$(cd -- "$([[ "${BASH_SOURCE[0]}" == */* ]] && printf '%s' "${BASH_SOURCE[0]%/*}" || printf '.')" && pwd)"
export REVIEW_ENGINE="${REVIEW_ENGINE:-${AGENT_ENGINE:-codex}}"
exec /usr/bin/bash "${SCRIPT_DIR}/review-loop.sh" "$@"
