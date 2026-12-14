#!/usr/bin/bash
set -euo pipefail

# image_roi_edit 宿主机幂等 E2E 清理：回收当前 PR/实例遗留的临时 Web 进程与临时输出目录。
INSTANCE_ID="${E2E_INSTANCE_ID:-}"
E2E_WT="${E2E_WT:-}"

if [[ -n "$E2E_WT" ]] && command -v pkill >/dev/null 2>&1; then
  pkill -f -- "${E2E_WT}/scripts/roi_image_edit_web.py" >/dev/null 2>&1 || true
fi

if [[ -n "$INSTANCE_ID" ]]; then
  rm -rf -- "/tmp/gongcao-image-roi-edit-${INSTANCE_ID}" 2>/dev/null || true
fi
