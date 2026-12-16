#!/usr/bin/bash
set -euo pipefail

# image_roi_edit 宿主机 Dev 交接门禁：
#   1) 使用 worktree 内的共享 .venv（或系统 python3）执行全量 unittest；
#   2) 校验 CLI 入口可正常解析（--help）且无语法错误；
#   3) 输出结构化 JSON 报告与精简 Markdown 摘要供 Review 复核。
WT_DIR="${WT_DIR:?缺少 WT_DIR}"
HEAD_SHA="${HEAD_SHA:-}"
ISSUE_NUM="${ISSUE_NUM:-}"
GATE_REPORT_FILE="${GATE_REPORT_FILE:-}"
GATE_SUMMARY_FILE="${GATE_SUMMARY_FILE:-}"

cd -- "$WT_DIR"

PY_BIN=""
if [[ -x "${WT_DIR}/.venv/bin/python" ]]; then
  PY_BIN="${WT_DIR}/.venv/bin/python"
elif [[ -n "${IMAGE_ROI_EDIT_VENV:-}" && -x "${IMAGE_ROI_EDIT_VENV}/bin/python" ]]; then
  PY_BIN="${IMAGE_ROI_EDIT_VENV}/bin/python"
elif command -v python3 >/dev/null 2>&1; then
  PY_BIN="$(command -v python3)"
else
  printf '错误：未找到可用的 python3 或共享 .venv。\n' >&2
  exit 1
fi

export PYTHONPATH="${WT_DIR}/src${PYTHONPATH:+:${PYTHONPATH}}"

printf '[dev-gate] python=%s\n' "$PY_BIN"
"$PY_BIN" --version

cli_entry="${WT_DIR}/scripts/roi_image_edit_cli.py"
if [[ ! -f "$cli_entry" ]]; then
  printf '错误：缺少必需的 CLI 入口文件 %s。\n' "$cli_entry" >&2
  exit 1
fi
cli_help_passed=0
if ! "$PY_BIN" "$cli_entry" --help >/dev/null; then
  printf '错误：CLI 入口自检失败：%s --help\n' "$cli_entry" >&2
  exit 1
fi
cli_help_passed=1

test_out="$(mktemp)"
trap 'rm -f -- "$test_out"' EXIT

if ! "$PY_BIN" -m unittest discover -s tests >"$test_out" 2>&1; then
  cat "$test_out"
  exit 1
fi

cat "$test_out"
summary_line="$(grep -E '^Ran [0-9]+ tests? in ' "$test_out" | tail -n 1 || true)"
ok_line="$(tail -n 3 "$test_out" | tr '\n' ' ' | sed 's/[[:space:]]*$//')"

if [[ -n "$GATE_REPORT_FILE" ]] && command -v jq >/dev/null 2>&1; then
  cli_status="failed"
  (( cli_help_passed == 1 )) && cli_status="passed"
  jq -n \
    --arg status "passed" \
    --arg sha "$HEAD_SHA" \
    --arg issue "$ISSUE_NUM" \
    --arg python "$PY_BIN" \
    --arg summary "${summary_line:-unittest passed}" \
    --arg tail "$ok_line" \
    --arg cli_check "$cli_status" \
    '{
      status: $status,
      head_sha: $sha,
      issue_number: $issue,
      python: $python,
      unittest_summary: $summary,
      cli_check: $cli_check,
      result_tail: $tail
    }' > "$GATE_REPORT_FILE"
fi

if [[ -n "$GATE_SUMMARY_FILE" ]]; then
  cli_summary_status="FAIL"
  (( cli_help_passed == 1 )) && cli_summary_status="PASS"
  cat > "$GATE_SUMMARY_FILE" <<EOF
- Python: \`${PY_BIN}\`
- 单元测试: \`python -m unittest discover -s tests\` -> **PASS** (${summary_line:-ok})
- CLI 入口自检: \`scripts/roi_image_edit_cli.py --help\` -> **${cli_summary_status}**
EOF
fi
