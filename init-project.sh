#!/usr/bin/bash
set -euo pipefail

# 初始化一个新受管项目在 gongcao 中的配置骨架（projects/<owner>__<repo>/）。
# 用法：
#   ./init-project.sh <owner/repo> [--preset standard|human-eval|full-delivery|fast-track|pr-gate] [--stack python|node|java|generic] [--force]

SCRIPT_DIR="$(cd -- "$([[ "${BASH_SOURCE[0]}" == */* ]] && printf '%s' "${BASH_SOURCE[0]%/*}" || printf '.')" && pwd)"

usage() {
  cat >&2 <<'EOF'
用法:
  ./init-project.sh <owner/repo> [选项]

选项:
  --preset <name>   工作流预设: standard (默认) | human-eval | full-delivery | fast-track | pr-gate
  --stack <type>    技术栈模板: generic (默认) | python | node | java
  --force           覆盖已存在的文件（默认跳过已存在文件，保护手工编辑）
  -h, --help        显示帮助

示例:
  ./init-project.sh acme/web-app --preset standard --stack node
  ./init-project.sh acme/vision-tool --preset human-eval --stack python
EOF
}

REPO_ARG=""
PRESET="standard"
STACK="generic"
FORCE=0

while (( $# > 0 )); do
  case "$1" in
    --preset)
      PRESET="${2:?缺少 --preset 参数}"
      shift 2
      ;;
    --stack)
      STACK="${2:?缺少 --stack 参数}"
      shift 2
      ;;
    --force)
      FORCE=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    -*)
      printf '错误：未知参数 %q\n' "$1" >&2
      usage
      exit 2
      ;;
    *)
      if [[ -z "$REPO_ARG" ]]; then
        REPO_ARG="$1"
      else
        printf '错误：多余的位置参数 %q\n' "$1" >&2
        usage
        exit 2
      fi
      shift
      ;;
  esac
done

if [[ -z "$REPO_ARG" || "$REPO_ARG" != */* ]]; then
  printf '错误：请提供形如 <owner/repo> 的仓库名。\n' >&2
  usage
  exit 2
fi

case "$PRESET" in
  full-delivery|standard|human-eval|fast-track|pr-gate) ;;
  *)
    printf '错误：无效的 --preset=%q（支持 full-delivery|standard|human-eval|fast-track|pr-gate）。\n' "$PRESET" >&2
    exit 2
    ;;
esac

case "$STACK" in
  generic|python|node|java) ;;
  *)
    printf '错误：无效的 --stack=%q（支持 generic|python|node|java）。\n' "$STACK" >&2
    exit 2
    ;;
esac

REPO_SLUG="${REPO_ARG//\//__}"
REPO_SLUG="${REPO_SLUG//[^a-zA-Z0-9._-]/_}"
TARGET_DIR="${SCRIPT_DIR}/projects/${REPO_SLUG}"
HOOKS_DIR="${TARGET_DIR}/hooks"

mkdir -p "$TARGET_DIR" "$HOOKS_DIR"

write_if_needed() {
  local dest="$1"
  local mode="${2:-644}"
  if [[ -f "$dest" && "$FORCE" != "1" ]]; then
    printf '  [跳过] %s（已存在，传 --force 可覆盖）\n' "$dest"
    cat >/dev/null
    return 0
  fi
  cat > "$dest"
  chmod "$mode" "$dest"
  printf '  [创建] %s\n' "$dest"
}

dev_gate_mode="none"
diff_test_globs=""
if [[ "$STACK" == "python" || "$STACK" == "node" || "$STACK" == "java" ]]; then
  dev_gate_mode="hook"
fi
case "$STACK" in
  python) diff_test_globs="tests/**" ;;
  node) diff_test_globs="**/*.test.*,**/*.spec.*,tests/**" ;;
  java) diff_test_globs="**/src/test/**" ;;
esac

dev_concurrency="2"
max_inflight=""
if [[ "$PRESET" == "human-eval" ]]; then
  dev_concurrency="1"
  max_inflight='MAX_INFLIGHT_PRS="1"'
fi

printf '初始化项目配置目录: %s (preset=%s, stack=%s)\n' "$TARGET_DIR" "$PRESET" "$STACK"

write_if_needed "${TARGET_DIR}/workflow.env" 644 <<EOF
# ${REPO_ARG} 工作流声明配置（Git 追踪；本机私有覆写见 ~/.gongcao/projects/${REPO_SLUG}/workflow.env）
WORKFLOW_PRESET="${PRESET}"
DEV_GATE_MODE="${dev_gate_mode}"
DEV_CONCURRENCY="${dev_concurrency}"
${max_inflight}
${diff_test_globs:+DIFF_TEST_GLOBS="${diff_test_globs}"}
EOF

write_if_needed "${TARGET_DIR}/common.md" 644 <<EOF
> **${REPO_ARG} 核心工程约束（注入全部阶段，保持精简）。**

- 保持改动最小化与向后兼容，禁止无依据地引入复杂抽象或外部依赖。
- 明确区分离线单元测试与真实集成/E2E 验收边界，验收证据须基于真实运行输出。
EOF

write_if_needed "${TARGET_DIR}/dev.md" 644 <<EOF
- 提交前在 worktree 中运行本项目单元测试与静态检查，确保无未跟踪垃圾文件。
- 涉及缺陷修复时补充最小可复现回归测试。
EOF

write_if_needed "${TARGET_DIR}/review.md" 644 <<EOF
- 核对改动是否严格对齐 Issue 范围、是否具备充分测试覆盖与清晰的回滚/兼容边界。
- 涉及核心运行时或用户可见行为的 PR 须明确给出 \`e2e_checks\` 必验清单。
EOF

write_if_needed "${TARGET_DIR}/e2e.md" 644 <<EOF
- 按 \`e2e_checks\` 执行真实端到端验证，并将日志、截图或对比产物保存到 \`\$ARTIFACTS_DIR\`。
- 若启用 \`human-eval\` 人工看图模式，请将关键对比图命名为 \`compare-*.png\` 以便自动内嵌到 PR 评论。
EOF

write_if_needed "${TARGET_DIR}/final-gate.md" 644 <<EOF
- 核对 Issue 验收条件、最终 diff、CI 状态与 QA 证据 SHA 一致性后再放行或暂停等待人工裁决。
EOF

if [[ "$STACK" == "python" ]]; then
  write_if_needed "${HOOKS_DIR}/worktree-setup.sh" 755 <<'EOF'
#!/usr/bin/bash
set -euo pipefail
WT_DIR="${WT_DIR:?缺少 WT_DIR}"
SHARED_VENV="${PROJECT_VENV:-${REPO_ROOT:-}/.venv}"
if [[ -d "$SHARED_VENV" && ! -e "${WT_DIR}/.venv" ]]; then
  ln -s "$SHARED_VENV" "${WT_DIR}/.venv"
fi
EOF
  write_if_needed "${HOOKS_DIR}/dev-gate.sh" 755 <<'EOF'
#!/usr/bin/bash
set -euo pipefail
WT_DIR="${WT_DIR:?缺少 WT_DIR}"
cd -- "$WT_DIR"
PY_BIN="${WT_DIR}/.venv/bin/python"
[[ -x "$PY_BIN" ]] || PY_BIN="$(command -v python3)"
export PYTHONPATH="${WT_DIR}/src${PYTHONPATH:+:${PYTHONPATH}}"
if [[ -x "${WT_DIR}/.venv/bin/pytest" ]]; then
  "${WT_DIR}/.venv/bin/pytest" -q
else
  "$PY_BIN" -m unittest discover -s tests
fi
EOF
elif [[ "$STACK" == "node" ]]; then
  write_if_needed "${HOOKS_DIR}/dev-gate.sh" 755 <<'EOF'
#!/usr/bin/bash
set -euo pipefail
WT_DIR="${WT_DIR:?缺少 WT_DIR}"
cd -- "$WT_DIR"
npm test
EOF
elif [[ "$STACK" == "java" ]]; then
  write_if_needed "${HOOKS_DIR}/dev-gate.sh" 755 <<'EOF'
#!/usr/bin/bash
set -euo pipefail
WT_DIR="${WT_DIR:?缺少 WT_DIR}"
cd -- "$WT_DIR"
if [[ -x ./mvnw ]]; then
  ./mvnw -B test
else
  mvn -B test
fi
EOF
fi

cat <<EOF

初始化完成！后续步骤：
  1. 按需调整 ${TARGET_DIR}/workflow.env 与 hooks/ 脚本
  2. （可选）在本机私有目录 ~/.gongcao/projects/${REPO_SLUG}/workflow.env 放置本机路径或私有参数
  3. 将 ${REPO_ARG} 加入 ~/.gongcao/fleet.json（可参考 fleet.example.json）并对齐启动：
       ./start-gongcao.sh reload
EOF
