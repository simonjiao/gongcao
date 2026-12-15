#!/usr/bin/bash
set -euo pipefail

# gongcao 统一任务读写 CLI（Local-First SQLite WAL + 文件系统产物仓）
# Agent 与各阶段循环统一通过本脚本读写任务描述、进展、产物、锚定点与人工裁决，
# 不区分任务来源是纯本地创建还是远端同步（如 GitHub）。

SCRIPT_DIR="$(cd -- "$([[ "${BASH_SOURCE[0]}" == */* ]] && printf '%s' "${BASH_SOURCE[0]%/*}" || printf '.')" && pwd)"

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" || $# -eq 0 ]]; then
  cat >&2 <<'EOF'
用法:
  [REPO=<owner/repo>] [TASK_ROLE=<role>] ./task.sh <子命令> [参数...]

常用子命令:
  init                                        初始化 SQLite 数据库与表结构
  create --title <t> [--description <d>] [--base-branch <b>] [--base-sha <sha>] [--no-git-anchor]
                                              创建本地或外部同步任务（本地任务默认自动锚定 base_branch + base_sha）
  update <id> [--title ...] [--description ...] 更新任务描述/元信息（host/human/sync）
  get <id>                                    读取任务详情（JSON）
  list [--states s1,s2] [--format json|table] 列出任务队列
  context <id> [--format json|md]             一次性拉取完整任务上下文（描述+锚点+决策+产物+进展）

  set-state <id> <state> [--reason ...]       状态机流转（host/human/sync）
  claim --worker <w> --stage <s> [--states ...] [--to-state ...] [--lease-sec 1800]
                                              原子抢占下一个可执行任务（含过期租约回收）
  heartbeat <id> --worker <w>                 续期租约
  release <id> [--worker <w>] [--to-state ...] 释放租约

  anchor set <id> <key> <value>               写入锚定点（签核/SHA类锚点仅 host/human/sync 可写）
  anchor get <id> <key>                       读取单个锚定点值
  anchor list <id>                            列出任务所有锚定点
  anchor del <id> <key>                       删除锚定点（host/human/sync）

  progress add <id> --summary <text> [...]    追加结构化进展记录（Agent 可写）
  progress list <id> [--limit 50]             读取进展时间线

  artifact add <id> <file> [--stage e2e] ...  挂载并哈希校验产物文件（Agent 可写）
  artifact list <id> [--stage ...] [--kind ...] 列出任务产物
  gallery <id>                                为任务图片产物生成 visual-review.html 人工看图页

  decide <id> <approve|request_changes|note> [--sha <sha>] [--body <text>] [--auto-transition]
                                              记录人工看图/评审裁决，可选自动推进状态（host/human/sync）
  decisions <id> [--unconsumed]               查看裁决与人工反馈
  consume-decision <decision_id>              标记人工裁决已消费（host/human/sync）

环境变量:
  GONGCAO_HOME         主目录，默认 ~/.gongcao
  REPO                 仓库标识 owner/repo（用于定位默认 STATE_ROOT）
  REPO_SLUG            显式覆盖目录 slug（优先于 REPO 自动转换）
  STATE_ROOT           显式指定状态目录，默认 ~/.gongcao/state/<repo_slug>
  TASK_DB              显式指定 SQLite 文件，默认 $STATE_ROOT/tasks.db
  TASK_ARTIFACTS_DIR   显式指定产物根目录，默认 $STATE_ROOT/artifacts
  TASK_ROLE            调用者角色（默认 human；受限角色如 agent-dev / agent-review / agent-e2e 仅可读写工作进展、产物与非受保护锚点）

示例:
  REPO=simonjiao/image_roi_edit ./task.sh create --title "修复右上角 ROI 边缘发灰" --description "输出 Before/After 对比图"
  REPO=simonjiao/image_roi_edit TASK_ROLE=agent-dev ./task.sh context 1 --format md
  REPO=simonjiao/image_roi_edit TASK_ROLE=agent-e2e ./task.sh artifact add 1 ./compare-case1.png --stage e2e --round 1
  REPO=simonjiao/image_roi_edit ./task.sh gallery 1
  REPO=simonjiao/image_roi_edit ./task.sh decide 1 request_changes --sha abc1234 --body "边缘仍有羽化锯齿" --auto-transition
EOF
  exit 0
fi

PYTHON_BIN="$(type -P python3 2>/dev/null || true)"
if [[ -z "$PYTHON_BIN" || ! -x "$PYTHON_BIN" ]]; then
  printf '错误：缺少 python3。\n' >&2
  exit 1
fi

GONGCAO_HOME="${GONGCAO_HOME:-${HOME}/.gongcao}"
REPOS_ROOT="${REPOS_ROOT:-${GONGCAO_HOME}/repos}"
STATE_BASE="${STATE_BASE:-${GONGCAO_HOME}/state}"

_slug="${REPO_SLUG:-}"
if [[ -z "$_slug" && -n "${REPO:-}" ]]; then
  _slug="${REPO//\//__}"
fi
if [[ -z "$_slug" ]]; then
  if _git_top="$(git -C "${REPO_DIR:-.}" rev-parse --show-toplevel 2>/dev/null)"; then
    _slug="${_git_top##*/}"
  else
    _slug="$(basename -- "$(pwd)")"
  fi
fi
_slug="${_slug//[^a-zA-Z0-9._-]/_}"

if [[ -z "${STATE_ROOT:-}" ]]; then
  STATE_ROOT="${STATE_BASE}/${_slug}"
fi

# 精准定位目标 Git 仓库（用于 create 自动锚定 base_branch + base_sha；
# 传了 REPO 但未传 REPO_DIR 时仅探测 ~/.gongcao/repos/<slug|short>，绝不误锚当前目录的其他仓库）
_resolved_repo_dir=""
if [[ -n "${REPO_DIR:-}" ]]; then
  _resolved_repo_dir="$REPO_DIR"
elif [[ -n "${REPO:-}" ]]; then
  _short="${REPO##*/}"
  _short="${_short//[^a-zA-Z0-9._-]/_}"
  if [[ -e "${REPOS_ROOT}/${_slug}/.git" ]]; then
    _resolved_repo_dir="${REPOS_ROOT}/${_slug}"
  elif [[ -e "${REPOS_ROOT}/${_short}/.git" ]]; then
    _resolved_repo_dir="${REPOS_ROOT}/${_short}"
  fi
else
  _resolved_repo_dir="$(pwd)"
fi

_default_base_branch="${BASE_BRANCH:-}"
if [[ -z "$_default_base_branch" && -f "${SCRIPT_DIR}/lib/workflow-config.sh" ]]; then
  # 静默读取项目 workflow.env 中可能声明的 BASE_BRANCH
  _wf_base="$(
    SCRIPT_DIR="$SCRIPT_DIR" GONGCAO_HOME="$GONGCAO_HOME" REPO_SLUG="$_slug" bash -c '
      source "$SCRIPT_DIR/lib/workflow-config.sh"
      load_project_workflow_config "$REPO_SLUG" >/dev/null 2>&1 || true
      printf "%s" "${BASE_BRANCH:-}"
    ' 2>/dev/null || true
  )"
  [[ -n "$_wf_base" ]] && _default_base_branch="$_wf_base"
fi

TASK_DB="${TASK_DB:-${STATE_ROOT}/tasks.db}"
TASK_ARTIFACTS_DIR="${TASK_ARTIFACTS_DIR:-${STATE_ROOT}/artifacts}"

TASK_REPO_DIR="$_resolved_repo_dir" \
TASK_DEFAULT_BASE_BRANCH="$_default_base_branch" \
exec "$PYTHON_BIN" -B "${SCRIPT_DIR}/lib/task_store.py" \
  --db "$TASK_DB" \
  --artifacts-dir "$TASK_ARTIFACTS_DIR" \
  "$@"
