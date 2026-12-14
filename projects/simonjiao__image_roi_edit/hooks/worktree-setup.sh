#!/usr/bin/bash
set -euo pipefail

# 为 image_roi_edit 的每个 git worktree 挂载共享 Python venv（及可选字体目录），避免重复安装依赖。
WT_DIR="${WT_DIR:?缺少 WT_DIR}"
SHARED_VENV="${IMAGE_ROI_EDIT_VENV:-${HOME}/.local/share/gongcao-venvs/simonjiao__image_roi_edit}"

if [[ ! -d "$SHARED_VENV" && -n "${REPO_ROOT:-}" && -d "${REPO_ROOT}/.venv" ]]; then
  SHARED_VENV="${REPO_ROOT}/.venv"
fi

if [[ -d "$SHARED_VENV" && ! -e "${WT_DIR}/.venv" ]]; then
  ln -s "$SHARED_VENV" "${WT_DIR}/.venv"
fi

if [[ -n "${IMAGE_ROI_EDIT_FONTS_DIR:-}" && -d "${IMAGE_ROI_EDIT_FONTS_DIR}" && ! -e "${WT_DIR}/fonts" ]]; then
  ln -s "${IMAGE_ROI_EDIT_FONTS_DIR}" "${WT_DIR}/fonts"
fi
