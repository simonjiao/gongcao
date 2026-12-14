#!/usr/bin/bash
set -euo pipefail

# image_roi_edit 宿主机 E2E 轻量预检：
#   exit 0  -> 环境就绪，进入完整 E2E 验收与对比图生成
#   exit 10 -> 仓库脚本/入口缺失，零 Token 退回 Dev 补齐
#   其他    -> 宿主机 Python/图像库依赖缺失，转 blocked
E2E_WT="${E2E_WT:?缺少 E2E_WT}"
cd -- "$E2E_WT"

if [[ ! -f "${E2E_WT}/scripts/roi_image_edit_cli.py" ]]; then
  printf '仓库缺少 CLI 入口 scripts/roi_image_edit_cli.py。\n' >&2
  exit 10
fi

PY_BIN=""
if [[ -x "${E2E_WT}/.venv/bin/python" ]]; then
  PY_BIN="${E2E_WT}/.venv/bin/python"
elif [[ -n "${IMAGE_ROI_EDIT_VENV:-}" && -x "${IMAGE_ROI_EDIT_VENV}/bin/python" ]]; then
  PY_BIN="${IMAGE_ROI_EDIT_VENV}/bin/python"
elif command -v python3 >/dev/null 2>&1; then
  PY_BIN="$(command -v python3)"
else
  printf '宿主机未找到 python3 或共享虚拟环境（IMAGE_ROI_EDIT_VENV）。\n' >&2
  exit 1
fi

export PYTHONPATH="${E2E_WT}/src${PYTHONPATH:+:${PYTHONPATH}}"

"$PY_BIN" - <<'PY'
import sys
missing = []
versions = {}
for mod in ("PIL", "numpy", "cv2"):
    try:
        m = __import__(mod)
        versions[mod] = getattr(m, "__version__", "ok")
    except Exception as exc:
        missing.append(f"{mod}: {exc}")
if missing:
    print("缺少必需图像依赖:", "; ".join(missing), file=sys.stderr)
    sys.exit(1)
print(f"python={sys.version.split()[0]} PIL={versions['PIL']} numpy={versions['numpy']} cv2={versions['cv2']}")
PY

"$PY_BIN" scripts/roi_image_edit_cli.py --help >/dev/null
printf 'CLI smoke check ok (python=%s)\n' "$PY_BIN"
