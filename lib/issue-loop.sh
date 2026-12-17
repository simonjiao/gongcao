#!/usr/bin/bash
set -euo pipefail

AUTO_RELOAD_ORIG_ARGS=("$@")
DEV_ENGINE="${1:-}"
shift || true
SCRIPT_DIR="$(cd -- "${BASH_SOURCE[0]%/*}/.." && pwd)"
GH_STATE_BIN="${SCRIPT_DIR}/gh-state.sh"
source "$SCRIPT_DIR/lib/release-handoff.sh"
source "$SCRIPT_DIR/lib/diff-metrics.sh"
source "$SCRIPT_DIR/lib/dev-lite-gate.sh"
source "$SCRIPT_DIR/lib/project-rules.sh"
source "$SCRIPT_DIR/lib/owner-notes.sh"
source "$SCRIPT_DIR/lib/workflow-config.sh"
if [[ -f "$SCRIPT_DIR/lib/agy-runner.sh" ]]; then
  source "$SCRIPT_DIR/lib/agy-runner.sh"
fi
if [[ -f "$SCRIPT_DIR/lib/auto-reload.sh" ]]; then
  source "$SCRIPT_DIR/lib/auto-reload.sh"
else
  auto_reload_init() { :; }
  auto_reload_check_and_exec() { :; }
fi
if [[ -f "$SCRIPT_DIR/lib/global-guard.sh" ]]; then
  source "$SCRIPT_DIR/lib/global-guard.sh"
else
  global_quota_get_reset_epoch() { printf '0'; }
  global_quota_record() { :; }
  global_quota_clear() { :; }
  global_run_with_agent_slot() { shift; "$@"; }
  global_release_all_guards() { :; }
fi
GONGCAO_HOME="${GONGCAO_HOME:-${HOME}/.gongcao}"

# 解析所需命令的绝对路径（一律全路径调用）
SEARCH_PATH="${PATH}:/home/linuxbrew/.linuxbrew/bin:/usr/local/bin:/usr/bin:/bin:${HOME}/.local/bin"
resolve_bin() {
  local resolved=""
  resolved="$(PATH="$SEARCH_PATH" type -P "$1" 2>/dev/null || true)"
  if [[ -z "$resolved" || ! -x "$resolved" ]]; then
    printf '错误：缺少必需命令 %s（已搜索：%s）\n' "$1" "$SEARCH_PATH" >&2
    return 1
  fi
  printf '%s' "$resolved"
}

case "$DEV_ENGINE" in
  agy)
    DEV_NAME=agy
    DEV_BIN="$(resolve_bin agy)"
    DEV_MODEL="${AGY_DEV_MODEL:-${AGY_MODEL:-gemini-4-neon-high}}"
    DEV_EFFORT="${AGY_EFFORT:-}"
    DEV_TIMEOUT="${PRINT_TIMEOUT:-40m}"
    AGY_MODE="${AGY_MODE:-accept-edits}"
    AGY_SKIP_PERMISSIONS="${AGY_SKIP_PERMISSIONS:-1}"
    SESSION_ID_FIELD=conversation_id
    SESSION_ID_LABEL="Conversation ID"
    SESSION_ID_FILE=agy_session_id
    RESUME_ARGS=(--conversation)
    ;;
  codex)
    DEV_NAME=Codex
    DEV_BIN="$(resolve_bin codex)"
    TIMEOUT_BIN="$(resolve_bin timeout)"
    DEV_MODEL="${CODEX_MODEL:-gpt-6.2-sol}"
    DEV_EFFORT="${CODEX_REASONING_EFFORT-xhigh}"
    DEV_REWORK_EFFORT="${CODEX_REWORK_REASONING_EFFORT-${DEV_EFFORT:+high}}"
    DEV_TIMEOUT="${CODEX_DEV_TIMEOUT:-40m}"
    SESSION_ID_FIELD=session_id
    SESSION_ID_LABEL="Session ID"
    SESSION_ID_FILE=codex_session_id
    RESUME_ARGS=(-a never -s workspace-write resume --include-non-interactive)
    ;;
  *)
    printf '错误：未知开发执行器 %q\n' "$DEV_ENGINE" >&2
    exit 2
    ;;
esac

MKDIR_BIN="$(resolve_bin mkdir)"
parse_loop_common_args "${DEV_ENGINE}-issue-loop.sh" "$@"
DEV_ACTION="$LOOP_ACTION"
profile_dir="${GONGCAO_HOME}/${DEV_ENGINE}"
case "$DEV_ACTION" in
  login)
    (umask 077 && "$MKDIR_BIN" -p "$profile_dir")
    ;;
  run)
    if [[ ! -d "$profile_dir" ]]; then
      printf '错误：请先运行 %s/%s-issue-loop.sh login 初始化专用目录 %s。\n' \
        "$SCRIPT_DIR" "$DEV_ENGINE" "$profile_dir" >&2
      exit 1
    fi
    ;;
  *)
    printf '用法：%s-issue-loop.sh [login|--once]\n' "$DEV_ENGINE" >&2
    exit 2
    ;;
esac
profile_dir="$(cd -- "$profile_dir" && pwd -P)"

if [[ "$DEV_ENGINE" == "agy" ]]; then
  agy_gemini_dir="${profile_dir}/.gemini"
  dev_command=("$DEV_BIN" "--gemini_dir=${agy_gemini_dir}" --app_data_dir=antigravity-cli)
  if [[ "$DEV_ACTION" == "login" ]]; then
    exec "$DEV_BIN" acp --gemini-dir "$agy_gemini_dir" --app-data-dir antigravity-cli --login
  fi
else
  dev_command=("$(resolve_bin env)" "CODEX_HOME=$profile_dir" "$DEV_BIN")
  if [[ "$DEV_ACTION" == "login" ]]; then
    exec "${dev_command[@]}" login
  fi
fi
"${SCRIPT_DIR}/check-deps.sh" --engine "$DEV_ENGINE"

JQ_BIN="$(resolve_bin jq)"
GIT_BIN="$(resolve_bin git)"
GREP_BIN="$(resolve_bin grep)"
TOUCH_BIN="$(resolve_bin touch)"
DATE_BIN="$(resolve_bin date)"
SLEEP_BIN="$(resolve_bin sleep)"
TEE_BIN="$(resolve_bin tee)"
CAT_BIN="$(resolve_bin cat)"
HEAD_BIN="$(resolve_bin head)"
TAIL_BIN="$(resolve_bin tail)"
FLOCK_BIN="$(resolve_bin flock)"
RM_BIN="$(resolve_bin rm)"
MV_BIN="$(resolve_bin mv)"
WC_BIN="$(resolve_bin wc)"
SORT_BIN="$(resolve_bin sort)"
ENV_BIN="$(resolve_bin env)"
SHA256SUM_BIN="$(resolve_bin sha256sum)"

# ===== 主工作目录与可调配置 =====
REPOS_ROOT="${REPOS_ROOT:-${GONGCAO_HOME}/repos}"
STATE_BASE="${STATE_BASE:-${GONGCAO_HOME}/state}"

REPO="${REPO:-}"                       # 目标 GitHub 仓库 "owner/repo"（留空默认从本地仓库识别）
REPO_NAME="${REPO_NAME:-}"             # 可选：直接指定 ~/.gongcao/repos/<REPO_NAME>
REPO_DIR="${REPO_DIR:-}"               # 可选：显式指定本地仓库路径；留空时按 REPO/REPO_NAME 定位到 ~/.gongcao/repos/
AUTO_CLONE="${AUTO_CLONE:-1}"          # 指定 REPO 且本地尚未克隆时，是否自动 clone 到 ~/.gongcao/repos/（1=是，0=否）
BASE_BRANCH="${BASE_BRANCH:-}"         # 创建 worktree/PR 的基准分支，留空自动探测 origin/HEAD 或当前 HEAD
BRANCH_PREFIX="${BRANCH_PREFIX:-agy/issue-}" # 仅作历史遗留分支兼容识别与清理使用；新分支统一使用无 Issue 编号的语义命名 <type>/<slug>
LABEL_PREFIX="${LABEL_PREFIX:-agy:}"
GIT_FETCH="${GIT_FETCH:-1}"            # 创建或同步 worktree 前是否尝试 git fetch origin（1=是，0=否）
AUTO_SYNC_BASE="${AUTO_SYNC_BASE:-1}"  # 启动/续跑前自动合并最新基准分支并交由开发 Agent 解决冲突
REMOTE_CONFLICT_STRATEGY="${REMOTE_CONFLICT_STRATEGY:-merge}" # 远端同名分支分叉/冲突处理策略：merge（自动分类收敛+冲突交Dev）| block（直接保留现场转blocked）
MAX_REMOTE_CONFLICT_RETRIES="${MAX_REMOTE_CONFLICT_RETRIES:-2}" # 推送期远端内容冲突自动回队列重试上限
PUSH_NETWORK_RETRIES="${PUSH_NETWORK_RETRIES:-2}" # git push 网络瞬断退避重试次数
GH_SYNC_ENABLED="${GH_SYNC_ENABLED:-1}" # 是否启用 GitHub 状态机与置顶评论（1=是，0=纯本地模式）
INIT_LABELS="${INIT_LABELS:-1}"        # 启动时是否幂等初始化 agy:* 标签（1=是，0=否）
AUTO_PUSH_PR="${AUTO_PUSH_PR:-1}"      # 有新 commit 时是否自动 push 分支并创建/更新 Draft PR（1=是，0=仅维护 Issue 状态）
DRY_RUN="${DRY_RUN:-0}"                # 1=演练模式（不修改远端 GitHub、不执行 git push）
ISSUE_STATE="${ISSUE_STATE:-open}"     # open | closed | all
ISSUE_LIMIT="${ISSUE_LIMIT:-20}"       # 每次拉取的最大 issue 数量
TODO_ALIAS_LABELS="${TODO_ALIAS_LABELS:-ready-for-agent}" # 逗号分隔，等同于 agy:todo 的入队标签
# 启用 GitHub 状态机时默认拉取人工放行的 agy:todo 与 ready-for-agent；显式传 FILTER_LABEL="" 可关闭标签过滤
if [[ "$GH_SYNC_ENABLED" == "1" ]]; then
  _default_todo_labels="${LABEL_PREFIX}todo"
  [[ -n "$TODO_ALIAS_LABELS" ]] && _default_todo_labels+=",${TODO_ALIAS_LABELS}"
  FILTER_LABEL="${FILTER_LABEL-${_default_todo_labels}}"
else
  FILTER_LABEL="${FILTER_LABEL-}"
fi
HANDLE_CHANGES_REQUESTED="${HANDLE_CHANGES_REQUESTED:-1}" # 是否自动接回评审/E2E/终审打回的 agy:changes-requested（1=是，0=否）
REVIEW_COMMENT_MARKER="${REVIEW_COMMENT_MARKER:-<!-- codex-review-comment -->}"
E2E_COMMENT_MARKER="${E2E_COMMENT_MARKER:-<!-- codex-e2e-comment -->}"
FINAL_GATE_COMMENT_MARKER="${FINAL_GATE_COMMENT_MARKER:-<!-- codex-final-gate-comment -->}"
POLL_INTERVAL="${POLL_INTERVAL:-60}"   # 无新 issue 时的轮询间隔（秒）
DEV_CONCURRENCY="${DEV_CONCURRENCY:-1}" # 允许并发运行的 Dev worker 槽位数（默认 1；设为 2+ 支持多 worker 并行）
DEV_WORKER_ID="${DEV_WORKER_ID:-}"      # 可选显式槽位号（1..DEV_CONCURRENCY）；留空自动抢占首个空闲槽位
MAX_INFLIGHT_PRS="${MAX_INFLIGHT_PRS:-0}" # 下游在途 PR 背压上限（>0 时，下游积压达到上限则暂缓认领新 todo；changes-requested 返工不受限）
MAX_BACKOFF="${MAX_BACKOFF:-900}"      # 连续拉取失败时的最大退避上限（秒，默认 15 分钟）
MAX_TIMEOUT_RETRIES="${MAX_TIMEOUT_RETRIES:-2}" # 超时后自动续接原会话的重试次数上限
MAX_SCHEMA_RETRIES="${MAX_SCHEMA_RETRIES:-1}"   # Codex 结构化输出不合规时续接原会话修正格式的重试次数上限
MAX_EVIDENCE_RETRIES="${MAX_EVIDENCE_RETRIES:-1}" # 返工缺少逐项阻塞关闭证据时续接原会话补齐的重试次数上限
MAX_SHRINK_RETRIES="${MAX_SHRINK_RETRIES:-1}"   # 改动超出参考预算或 QA 默认自查阈值时触发一次同会话去重/复用自查的次数上限
HARD_SIZE_MULTIPLIER_PCT="${HARD_SIZE_MULTIPLIER_PCT:-150}" # Issue 显式预算的硬上限倍率百分比（默认 150=1.5x；0 关闭硬拦）
MAX_HARD_SHRINK_RETRIES="${MAX_HARD_SHRINK_RETRIES:-1}"     # 超过显式预算硬上限时续接原会话按精确缺口压缩的重试次数上限（仍超则携带理由送审）
MAX_POLISH_RETRIES="${MAX_POLISH_RETRIES:-1}"               # 单轮开发内后置收尾重试总上限（合并证据补齐/硬精简/软自查，避免串行三连跑；0 不限）
DEV_SESSION_MAX_BYTES="${DEV_SESSION_MAX_BYTES:-1258291}"   # 跨轮返工时旧事件日志超过此字节数（默认约 1.2MB）自动归档并开新会话防超长 context 拖慢推理；0 关闭
MAX_WORKTREE_RETRIES="${MAX_WORKTREE_RETRIES:-3}"           # 连续准备 worktree 失败次数上限（达到后带 git 诊断转 blocked，防止 60s 无限空转）
MAX_QUOTA_RETRIES="${MAX_QUOTA_RETRIES:-6}"     # 触发 429/RESOURCE_EXHAUSTED 配额限流或可重试 API 报错时的自动等待重试次数上限
QUOTA_RETRY_BUFFER_SEC="${QUOTA_RETRY_BUFFER_SEC:-15}" # 配额重置倒计时额外缓冲秒数
QUOTA_DEFAULT_WAIT_SEC="${QUOTA_DEFAULT_WAIT_SEC:-120}" # 未解析出 Resets in 时的默认冷却等待秒数
QUOTA_INLINE_WAIT_MAX_SEC="${QUOTA_INLINE_WAIT_MAX_SEC:-300}" # 短冷却（<=300s）原地等待续接；超过则写入全局冷却文件并退回原队列
MAX_QUOTA_WAIT_SEC="${MAX_QUOTA_WAIT_SEC:-86400}"      # 自动冷却等待上限（默认 24 小时，仅超上限才转 blocked）

"$MKDIR_BIN" -p "$GONGCAO_HOME" "$REPOS_ROOT" "$STATE_BASE"

# 解析目标仓库目录（优先使用 ~/.gongcao/repos/）
if [[ -z "$REPO_DIR" ]]; then
  if [[ -n "$REPO" ]]; then
    _slug="${REPO//\//__}"
    _slug="${_slug//[^a-zA-Z0-9._-]/_}"
    _short="${REPO##*/}"
    _short="${_short//[^a-zA-Z0-9._-]/_}"
    if [[ -e "${REPOS_ROOT}/${_slug}/.git" ]]; then
      REPO_DIR="${REPOS_ROOT}/${_slug}"
    elif [[ -e "${REPOS_ROOT}/${_short}/.git" ]]; then
      REPO_DIR="${REPOS_ROOT}/${_short}"
    else
      REPO_DIR="${REPOS_ROOT}/${_slug}"
      if [[ "$AUTO_CLONE" == "1" ]]; then
        # clone 属于只读远端操作，即使在 DRY_RUN=1 演练模式下也需要本地仓库副本才能继续
        if [[ "$DRY_RUN" == "1" ]]; then
          printf '提示：DRY_RUN=1 仅跳过远端写操作，将先只读克隆 %s 到 %s 用于本地演练。\n' "$REPO" "$REPO_DIR" >&2
        fi
        GONGCAO_HOME="$GONGCAO_HOME" REPOS_ROOT="$REPOS_ROOT" REPO="$REPO" DRY_RUN=0 \
          "$GH_STATE_BIN" clone-repo "$REPO" "$REPO_DIR" >/dev/null
      fi
    fi
  elif [[ -n "$REPO_NAME" ]]; then
    REPO_DIR="${REPOS_ROOT}/${REPO_NAME}"
  else
    REPO_DIR="$(pwd)"
  fi
fi

# 校验目标仓库目录并获取主仓库根目录
if ! REPO_ROOT="$("$GIT_BIN" -C "$REPO_DIR" rev-parse --show-toplevel 2>/dev/null)"; then
  printf '错误：REPO_DIR (%s) 不是一个有效的 Git 仓库。\n' "$REPO_DIR" >&2
  printf '提示：可先克隆到 %s/<repo> 或传入 REPO=owner/repo 自动克隆。\n' "$REPOS_ROOT" >&2
  exit 1
fi

# 生成仓库标识，用于隔离不同仓库的状态、worktree 和会话记录
if [[ -n "$REPO" ]]; then
  REPO_SLUG="${REPO//\//__}"
else
  REPO_SLUG="${REPO_ROOT##*/}"
fi
REPO_SLUG="${REPO_SLUG//[^a-zA-Z0-9._-]/_}"

load_project_workflow_config "$REPO_SLUG" || exit 2
resolve_state_backend

# 持久化目录布局（统一位于 ~/.gongcao/state/<repo_slug>/）
STATE_ROOT="${STATE_ROOT:-${STATE_BASE}/${REPO_SLUG}}"
WORKTREE_ROOT="${WORKTREE_ROOT:-${STATE_ROOT}/worktrees}"
SESSIONS_ROOT="${SESSIONS_ROOT:-${STATE_ROOT}/sessions}"
E2E_ROOT="${E2E_ROOT:-${STATE_ROOT}/e2e}"
TMP_ROOT="${TMP_ROOT:-${STATE_ROOT}/tmp}"
STATE_FILE="${STATE_FILE:-${STATE_ROOT}/processed_issues.txt}"
REPO_GIT_LOCK="${STATE_ROOT}/repo-git.lock"
CLAIM_LOCK="${STATE_ROOT}/claim.lock"
ISSUE_LOCKS_DIR="${STATE_ROOT}/issue-locks"

"$MKDIR_BIN" -p "$STATE_ROOT" "$WORKTREE_ROOT" "$SESSIONS_ROOT" "$TMP_ROOT" "$ISSUE_LOCKS_DIR"
"$TOUCH_BIN" "$STATE_FILE" "$REPO_GIT_LOCK" "$CLAIM_LOCK"

if ! [[ "$DEV_CONCURRENCY" =~ ^[0-9]+$ ]] || (( DEV_CONCURRENCY < 1 )); then
  DEV_CONCURRENCY=1
fi
if [[ -n "$DEV_WORKER_ID" ]]; then
  if ! [[ "$DEV_WORKER_ID" =~ ^[0-9]+$ ]] || (( DEV_WORKER_ID < 1 )); then
    printf '错误：DEV_WORKER_ID=%q 无效，须为正整数。\n' "$DEV_WORKER_ID" >&2
    exit 2
  fi
  if (( DEV_WORKER_ID > DEV_CONCURRENCY )); then
    DEV_CONCURRENCY="$DEV_WORKER_ID"
  fi
fi
if ! [[ "$MAX_INFLIGHT_PRS" =~ ^[0-9]+$ ]]; then
  MAX_INFLIGHT_PRS=0
fi

# 按并发槽位加锁：槽位 1 沿用 issue-loop.lock（兼容单实例默认行为），槽位 2..N 使用独立槽位锁；
# 实际 Issue 认领由短临界区 claim.lock + 单 Issue 锁 issue-<N>.lock 串行防重抢。
DEV_WORKER_SLOT=""
if [[ -n "$DEV_WORKER_ID" ]]; then
  _slot_lock="${STATE_ROOT}/issue-loop.lock"
  (( DEV_WORKER_ID > 1 )) && _slot_lock="${STATE_ROOT}/issue-loop-worker-${DEV_WORKER_ID}.lock"
  exec {dev_lock_fd}>"$_slot_lock"
  if ! "$FLOCK_BIN" -n "$dev_lock_fd"; then
    printf '错误：%s 已有开发循环运行（槽位 %d 已占用）。\n' "$STATE_ROOT" "$DEV_WORKER_ID" >&2
    exit 1
  fi
  DEV_WORKER_SLOT="$DEV_WORKER_ID"
else
  _slot=1
  while (( _slot <= DEV_CONCURRENCY )); do
    _slot_lock="${STATE_ROOT}/issue-loop.lock"
    (( _slot > 1 )) && _slot_lock="${STATE_ROOT}/issue-loop-worker-${_slot}.lock"
    exec {dev_lock_fd}>"$_slot_lock"
    if "$FLOCK_BIN" -n "$dev_lock_fd"; then
      DEV_WORKER_SLOT="$_slot"
      break
    fi
    exec {dev_lock_fd}>&-
    _slot=$((_slot + 1))
  done
  if [[ -z "$DEV_WORKER_SLOT" ]]; then
    if (( DEV_CONCURRENCY == 1 )); then
      printf '错误：%s 已有开发循环运行。\n' "$STATE_ROOT" >&2
    else
      printf '错误：%s 已有开发循环运行（已达并发上限 %d）。\n' "$STATE_ROOT" "$DEV_CONCURRENCY" >&2
    fi
    exit 1
  fi
fi

issue_lock_fd=""
release_issue_lock() {
  if [[ -n "${issue_lock_fd:-}" ]]; then
    { exec {issue_lock_fd}>&-; } 2>/dev/null || true
    issue_lock_fd=""
  fi
}
release_dev_locks_for_reload() {
  release_issue_lock
  global_release_all_guards
  if [[ -n "${dev_lock_fd:-}" ]]; then
    { exec {dev_lock_fd}>&-; } 2>/dev/null || true
    dev_lock_fd=""
  fi
}
trap 'release_dev_locks_for_reload' EXIT
AUTO_RELOAD_PRE_EXEC_FN="release_dev_locks_for_reload"

# 判断是否完全以 GitHub 状态标签作为队列真相源（人工把标签改回 agy:todo 或 ready-for-agent 时可自动续接）
is_todo_queue_filter() {
  local filter="$1"
  [[ -n "$filter" ]] || return 1
  local -a filter_arr=() alias_arr=()
  local lbl="" alias_lbl="" matched=0
  IFS=',' read -r -a filter_arr <<<"$filter"
  IFS=',' read -r -a alias_arr <<<"$TODO_ALIAS_LABELS"
  local seen=0
  for lbl in "${filter_arr[@]}"; do
    lbl="${lbl#"${lbl%%[![:space:]]*}"}"
    lbl="${lbl%"${lbl##*[![:space:]]}"}"
    [[ -z "$lbl" ]] && continue
    seen=1
    matched=0
    if [[ "$lbl" == "${LABEL_PREFIX}todo" ]]; then
      matched=1
    else
      for alias_lbl in "${alias_arr[@]}"; do
        alias_lbl="${alias_lbl#"${alias_lbl%%[![:space:]]*}"}"
        alias_lbl="${alias_lbl%"${alias_lbl##*[![:space:]]}"}"
        if [[ -n "$alias_lbl" && "$lbl" == "$alias_lbl" ]]; then
          matched=1
          break
        fi
      done
    fi
    (( matched == 1 )) || return 1
  done
  (( seen == 1 ))
}

USE_LOCAL_DEDUP=1
if [[ "$GH_SYNC_ENABLED" == "1" && "$DRY_RUN" != "1" ]] && is_todo_queue_filter "$FILTER_LABEL"; then
  USE_LOCAL_DEDUP=0
fi

gh_state() {
  GONGCAO_HOME="$GONGCAO_HOME" \
  REPOS_ROOT="$REPOS_ROOT" \
  REPO_DIR="$REPO_ROOT" \
  REPO="$REPO" \
  REPO_SLUG="$REPO_SLUG" \
  STATE_ROOT="$STATE_ROOT" \
  TASK_BACKEND="${TASK_BACKEND:-github}" \
  LABEL_PREFIX="$LABEL_PREFIX" \
  TODO_ALIAS_LABELS="$TODO_ALIAS_LABELS" \
  DRY_RUN="$DRY_RUN" \
  "$GH_STATE_BIN" "$@"
}

printf '[%s] 启动 %s-issue-loop\n' "$("$DATE_BIN" '+%F %T')" "$DEV_ENGINE"
printf '  工作主目录 : %s\n' "$GONGCAO_HOME"
printf '  主仓库目录 : %s\n' "$REPO_ROOT"
printf '  状态根目录 : %s\n' "$STATE_ROOT"
printf '  Worktree 根: %s\n' "$WORKTREE_ROOT"
printf '  会话记录根 : %s\n' "$SESSIONS_ROOT"
printf '  执行器配置 : %s\n' "$profile_dir"
printf '  并发槽位   : worker %d/%d (MAX_INFLIGHT_PRS=%d)\n' "$DEV_WORKER_SLOT" "$DEV_CONCURRENCY" "$MAX_INFLIGHT_PRS"
printf '  过滤标签   : %s\n' "${FILTER_LABEL:-(无)}"
printf '  运行模型   : %s (effort=%s, timeout=%s, timeout_retries=%s, quota_retries=%s)\n' \
  "$DEV_MODEL" "${DEV_EFFORT:-(随模型默认)}" "$DEV_TIMEOUT" "$MAX_TIMEOUT_RETRIES" "$MAX_QUOTA_RETRIES"
if [[ "$DEV_ENGINE" == "agy" ]]; then
  printf '  agy 选项   : mode=%s, skip_permissions=%s\n' "$AGY_MODE" "$AGY_SKIP_PERMISSIONS"
fi
printf '  GitHub同步 : %s (AUTO_PUSH_PR=%s, DRY_RUN=%s)\n' "$GH_SYNC_ENABLED" "$AUTO_PUSH_PR" "$DRY_RUN"

LABELS_READY=0
if [[ "$GH_SYNC_ENABLED" == "1" && "$INIT_LABELS" == "1" ]]; then
  if gh_state init-labels; then
    LABELS_READY=1
  else
    printf '[%s] 警告：初始化状态标签失败（将在后续轮询中自动重试）\n' "$("$DATE_BIN" '+%F %T')" >&2
  fi
fi

calc_backoff() {
  local errors="$1"
  local shift=$(( errors > 0 ? errors - 1 : 0 ))
  (( shift > 4 )) && shift=4
  local wait_sec=$(( POLL_INTERVAL * (1 << shift) ))
  (( wait_sec > MAX_BACKOFF )) && wait_sec="$MAX_BACKOFF"
  printf '%s' "$wait_sec"
}

resolve_base_ref() {
  if [[ -n "$BASE_BRANCH" ]]; then
    printf '%s' "$BASE_BRANCH"
    return 0
  fi
  local origin_head=""
  if ! is_local_task_backend && origin_head="$("$GIT_BIN" -C "$REPO_ROOT" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null)"; then
    printf '%s' "$origin_head"
    return 0
  fi
  "$GIT_BIN" -C "$REPO_ROOT" rev-parse --abbrev-ref HEAD
}

# 将 origin/main 转成 PR 使用的裸分支名 main
strip_origin_prefix() {
  local ref="$1"
  printf '%s' "${ref#origin/}"
}

# 解析已有 worktree / 会话 / 遗留分支名（未找到时返回空）
resolve_existing_issue_branch() {
  local issue_num="$1"
  local session_dir="$2"
  local wt_dir="$3"
  local b=""

  if [[ -e "${wt_dir}/.git" ]]; then
    b="$("$GIT_BIN" -C "$wt_dir" rev-parse --abbrev-ref HEAD 2>/dev/null || true)"
    if [[ -n "$b" && "$b" != "HEAD" ]]; then
      printf '%s' "$b"
      return 0
    fi
  fi

  if [[ -s "${session_dir}/branch_name" ]]; then
    IFS= read -r b < "${session_dir}/branch_name" || true
    if [[ -n "$b" ]]; then
      printf '%s' "$b"
      return 0
    fi
  fi

  if [[ -s "${session_dir}/meta.json" ]]; then
    b="$("$JQ_BIN" -r '.branch // empty' "${session_dir}/meta.json" 2>/dev/null || true)"
    if [[ -n "$b" ]]; then
      printf '%s' "$b"
      return 0
    fi
  fi

  if "$GIT_BIN" -C "$REPO_ROOT" show-ref --verify --quiet "refs/heads/${BRANCH_PREFIX}${issue_num}" \
    || "$GIT_BIN" -C "$REPO_ROOT" show-ref --verify --quiet "refs/remotes/origin/${BRANCH_PREFIX}${issue_num}"; then
    printf '%s' "${BRANCH_PREFIX}${issue_num}"
    return 0
  fi
}

is_placeholder_or_legacy_branch() {
  local branch_name="$1"
  [[ "$branch_name" == _gongcao-wip/* || "$branch_name" == "${BRANCH_PREFIX}"* ]]
}

infer_branch_type() {
  local labels_text="$1"
  local title_text="$2"
  local commit_text="$3"

  local re_commit='^[[:space:]]*([a-zA-Z]+)(\([^)]*\))?:'
  if [[ "$commit_text" =~ $re_commit ]]; then
    local ctype="${BASH_REMATCH[1],,}"
    case "$ctype" in
      fix|feat|docs|refactor|test|chore|perf)
        printf '%s' "$ctype"
        return 0
        ;;
    esac
  fi

  local combined="${labels_text} ${title_text}"
  local low="${combined,,}"
  if [[ "$low" =~ (bug|修复|漏报|误报|缺陷|崩溃|错误|异常) ]]; then
    printf 'fix'
  elif [[ "$low" =~ (docs?|文档|手册|指南) ]]; then
    printf 'docs'
  elif [[ "$low" =~ (refactor|重构) ]]; then
    printf 'refactor'
  elif [[ "$low" =~ (test|测试|vitest|qa) ]]; then
    printf 'test'
  elif [[ "$low" =~ (perf|性能|优化) ]]; then
    printf 'perf'
  elif [[ "$low" =~ (chore|ci|build|依赖|配置) ]]; then
    printf 'chore'
  elif [[ "$low" =~ (feat|feature|新增|支持|能力) ]]; then
    printf 'feat'
  else
    printf 'fix'
  fi
}

sanitize_branch_slug() {
  local raw_text="$1"
  local issue_num="$2"

  local lower="${raw_text,,}"
  local normalized="${lower//[^a-z0-9]/-}"
  local -a parts=()
  local -a kept=()
  IFS='-' read -r -a parts <<<"$normalized"

  local i=0 tok="" next_tok=""
  while (( i < ${#parts[@]} )); do
    tok="${parts[$i]}"
    next_tok=""
    (( i + 1 < ${#parts[@]} )) && next_tok="${parts[$((i + 1))]}"

    if [[ -z "$tok" ]]; then
      i=$((i + 1))
      continue
    fi
    if [[ "$tok" == "issue" || "$tok" == "pr" ]] && [[ "$next_tok" =~ ^[0-9]+$ ]]; then
      i=$((i + 2))
      continue
    fi
    if [[ "$tok" =~ ^[0-9]+$ || "$tok" =~ ^issue[0-9]+$ || "$tok" =~ ^pr[0-9]+$ ]]; then
      i=$((i + 1))
      continue
    fi
    if [[ -n "$issue_num" && "$tok" == *"$issue_num"* ]]; then
      i=$((i + 1))
      continue
    fi
    kept+=("$tok")
    i=$((i + 1))
  done

  local joined=""
  local k
  for k in "${kept[@]}"; do
    if [[ -n "$joined" ]]; then
      joined+="-${k}"
    else
      joined="$k"
    fi
  done

  joined="${joined:0:48}"
  joined="${joined%-}"
  printf '%s' "$joined"
}

derive_semantic_branch() {
  local proposed="$1"
  local commit_msg="$2"
  local title="$3"
  local labels_text="$4"
  local issue_num="$5"
  local wt_dir="$6"
  local base_ref="$7"

  # 清理引号、反引号、空白及误带的前缀
  proposed="${proposed#refs/heads/}"
  proposed="${proposed//\`/}"
  proposed="${proposed//\"/}"
  proposed="${proposed//\'/}"
  proposed="${proposed#"${proposed%%[![:space:]]*}"}"
  proposed="${proposed%"${proposed##*[![:space:]]}"}"

  local btype="" raw_slug=""
  if [[ "$proposed" =~ ^([a-zA-Z]+)/(.+)$ ]]; then
    local ptype="${BASH_REMATCH[1],,}"
    local prest="${BASH_REMATCH[2]}"
    case "$ptype" in
      fix|feat|docs|refactor|test|chore|perf)
        btype="$ptype"
        raw_slug="$prest"
        ;;
      *)
        btype="$(infer_branch_type "$labels_text" "$title" "$commit_msg")"
        raw_slug="$proposed"
        ;;
    esac
  elif [[ -n "$proposed" ]]; then
    btype="$(infer_branch_type "$labels_text" "$title" "$commit_msg")"
    raw_slug="$proposed"
  else
    btype="$(infer_branch_type "$labels_text" "$title" "$commit_msg")"
    local re_desc='^[[:space:]]*[a-zA-Z]+(\(([^)]*)\))?:[[:space:]]*(.+)$'
    if [[ "$commit_msg" =~ $re_desc ]]; then
      local cscope="${BASH_REMATCH[2]}"
      local cdesc="${BASH_REMATCH[3]}"
      raw_slug="${cscope:+${cscope} }${cdesc}"
    else
      raw_slug="$title"
    fi
  fi

  local slug=""
  slug="$(sanitize_branch_slug "$raw_slug" "$issue_num")"

  if (( ${#slug} < 3 )) && [[ -n "$title" && "$raw_slug" != "$title" ]]; then
    slug="$(sanitize_branch_slug "$title" "$issue_num")"
  fi

  # 若标题/提交仍无可用英文词素（如纯中文标题且模型未输出分支名），则从改动文件名提取语义 slug
  if (( ${#slug} < 3 )); then
    local files_text="" f="" base_f="" f_count=0
    while IFS= read -r f; do
      [[ -z "$f" ]] && continue
      base_f="${f##*/}"
      base_f="${base_f%.*}"
      files_text+=" ${base_f}"
      f_count=$((f_count + 1))
      (( f_count >= 3 )) && break
    done < <("$GIT_BIN" -C "$wt_dir" diff --name-only "${base_ref}..HEAD" 2>/dev/null || true)
    if [[ -n "$files_text" ]]; then
      slug="$(sanitize_branch_slug "$files_text" "$issue_num")"
    fi
  fi

  local short_sha=""
  short_sha="$("$GIT_BIN" -C "$wt_dir" rev-parse --short=6 HEAD 2>/dev/null || printf 'update')"
  if (( ${#slug} < 3 )); then
    slug="change-${short_sha}"
  fi

  local cand="${btype}/${slug}"
  local cur_branch=""
  cur_branch="$("$GIT_BIN" -C "$wt_dir" rev-parse --abbrev-ref HEAD 2>/dev/null || true)"
  if [[ "$cand" != "$cur_branch" ]] && {
    "$GIT_BIN" -C "$REPO_ROOT" show-ref --verify --quiet "refs/heads/${cand}" \
      || "$GIT_BIN" -C "$REPO_ROOT" show-ref --verify --quiet "refs/remotes/origin/${cand}"
  }; then
    local short4="${short_sha:0:4}"
    [[ -z "$short4" ]] && short4="alt"
    cand="${btype}/${slug:0:43}"
    cand="${cand%-}-${short4}"
  fi

  if ! "$GIT_BIN" -C "$REPO_ROOT" check-ref-format --branch "$cand" >/dev/null 2>&1; then
    cand="${btype}/update-${short_sha}"
  fi

  printf '%s' "$cand"
}

ensure_worktree() {
  local issue_num="$1"
  local branch="$2"
  local base_ref="$3"
  local err_file="${4:-}"
  local wt_dir="${WORKTREE_ROOT}/issue-${issue_num}"

  # 使用文件锁保护主仓库 fetch/worktree 操作，防止与 review/e2e/cleanup 循环并发冲突
  (
    "$FLOCK_BIN" -x 9 || exit 1
    "$GIT_BIN" -C "$REPO_ROOT" worktree prune >/dev/null 2>&1 || true

    if [[ "$GIT_FETCH" == "1" ]] && "$GIT_BIN" -C "$REPO_ROOT" remote get-url origin >/dev/null 2>&1; then
      "$GIT_BIN" -C "$REPO_ROOT" fetch --prune origin >&2 || true
    fi

    if [[ ! -e "${wt_dir}/.git" ]]; then
      local wt_rc=0
      if [[ -n "$err_file" ]]; then
        : > "$err_file"
      fi
      if "$GIT_BIN" -C "$REPO_ROOT" show-ref --verify --quiet "refs/heads/${branch}"; then
        if [[ -n "$err_file" ]]; then
          "$GIT_BIN" -C "$REPO_ROOT" worktree add "$wt_dir" "$branch" 2>"$err_file" >&2 || wt_rc=$?
        else
          "$GIT_BIN" -C "$REPO_ROOT" worktree add "$wt_dir" "$branch" >&2 || wt_rc=$?
        fi
      elif "$GIT_BIN" -C "$REPO_ROOT" show-ref --verify --quiet "refs/remotes/origin/${branch}"; then
        if [[ -n "$err_file" ]]; then
          "$GIT_BIN" -C "$REPO_ROOT" worktree add --track -b "$branch" "$wt_dir" "origin/${branch}" 2>"$err_file" >&2 || wt_rc=$?
        else
          "$GIT_BIN" -C "$REPO_ROOT" worktree add --track -b "$branch" "$wt_dir" "origin/${branch}" >&2 || wt_rc=$?
        fi
      else
        if [[ -n "$err_file" ]]; then
          "$GIT_BIN" -C "$REPO_ROOT" worktree add -b "$branch" "$wt_dir" "$base_ref" 2>"$err_file" >&2 || wt_rc=$?
        else
          "$GIT_BIN" -C "$REPO_ROOT" worktree add -b "$branch" "$wt_dir" "$base_ref" >&2 || wt_rc=$?
        fi
      fi
      if (( wt_rc != 0 )); then
        if [[ -n "$err_file" && -s "$err_file" ]]; then
          "$CAT_BIN" "$err_file" >&2
        fi
        exit "$wt_rc"
      fi
    fi
  ) 9>"$REPO_GIT_LOCK" || return 1

  printf '%s' "$wt_dir"
}

read_remote_sync_field() {
  local session_dir="$1"
  local jq_expr="$2"
  local sync_file="${session_dir}/remote-sync.json"
  [[ -s "$sync_file" ]] || return 0
  "$JQ_BIN" -r "$jq_expr" "$sync_file" 2>/dev/null || true
}

write_remote_sync_state() {
  local session_dir="$1"
  local branch="$2"
  local remote_sha="$3"
  local conflict_retries="${4:-0}"
  local action="${5:-sync}"
  local sync_file="${session_dir}/remote-sync.json"
  local iso_now=""
  iso_now="$("$DATE_BIN" --iso-8601=seconds)"
  [[ "$conflict_retries" =~ ^[0-9]+$ ]] || conflict_retries=0
  "$MKDIR_BIN" -p "$session_dir"
  "$JQ_BIN" -n \
    --arg branch "$branch" \
    --arg sha "$remote_sha" \
    --argjson retries "$conflict_retries" \
    --arg action "$action" \
    --arg updated_at "$iso_now" \
    '{
      branch: $branch,
      last_synced_remote_sha: $sha,
      remote_conflict_retries: $retries,
      last_action: $action,
      updated_at: $updated_at
    }' > "${sync_file}.tmp"
  "$MV_BIN" "${sync_file}.tmp" "$sync_file"
}

abort_in_progress_git_ops() {
  local wt_dir="$1"
  local git_dir=""
  git_dir="$("$GIT_BIN" -C "$wt_dir" rev-parse --git-dir 2>/dev/null || true)"
  if [[ -n "$git_dir" && "$git_dir" != /* ]]; then
    git_dir="${wt_dir}/${git_dir}"
  fi
  if "$GIT_BIN" -C "$wt_dir" rev-parse -q --verify MERGE_HEAD >/dev/null 2>&1; then
    "$GIT_BIN" -C "$wt_dir" merge --abort >/dev/null 2>&1 || true
  fi
  if "$GIT_BIN" -C "$wt_dir" rev-parse -q --verify CHERRY_PICK_HEAD >/dev/null 2>&1; then
    "$GIT_BIN" -C "$wt_dir" cherry-pick --abort >/dev/null 2>&1 || true
  fi
  if [[ -n "$git_dir" && ( -d "${git_dir}/rebase-merge" || -d "${git_dir}/rebase-apply" ) ]] \
    || "$GIT_BIN" -C "$wt_dir" rev-parse -q --verify REBASE_HEAD >/dev/null 2>&1; then
    "$GIT_BIN" -C "$wt_dir" rebase --abort >/dev/null 2>&1 || true
  fi
}

collect_unmerged_files() {
  local wt_dir="$1"
  local conflict_list_file="$2"
  local tmp_file="${conflict_list_file}.tmp"
  {
    [[ -s "$conflict_list_file" ]] && "$CAT_BIN" "$conflict_list_file"
    "$GIT_BIN" -C "$wt_dir" diff --name-only --diff-filter=U 2>/dev/null || true
  } | "$GREP_BIN" -v '^$' | "$SORT_BIN" -u > "$tmp_file" || true
  "$MV_BIN" "$tmp_file" "$conflict_list_file"
}

backup_local_worktree_state() {
  local wt_dir="$1"
  local issue_num="$2"
  local session_dir="$3"
  local run_ts="$4"
  local reason="$5"
  local local_sha="" backup_ref="" dirty="" backup_dir="" stash_sha=""
  local_sha="$("$GIT_BIN" -C "$wt_dir" rev-parse HEAD 2>/dev/null || true)"
  backup_ref="refs/gongcao-backup/issue-${issue_num}/${run_ts}-${reason}"
  if [[ -n "$local_sha" ]]; then
    (
      "$FLOCK_BIN" -x 9
      "$GIT_BIN" -C "$REPO_ROOT" update-ref "$backup_ref" "$local_sha" >/dev/null 2>&1 || true
    ) 9>"$REPO_GIT_LOCK"
  fi
  dirty="$("$GIT_BIN" -C "$wt_dir" status --porcelain 2>/dev/null || true)"
  if [[ -n "$dirty" ]]; then
    backup_dir="${session_dir}/git-backups/${run_ts}-${reason}"
    "$MKDIR_BIN" -p "$backup_dir"
    printf '%s\n' "$dirty" > "${backup_dir}/status.txt"
    "$GIT_BIN" -C "$wt_dir" diff > "${backup_dir}/diff.patch" 2>/dev/null || true
    "$GIT_BIN" -C "$wt_dir" diff --cached > "${backup_dir}/diff-cached.patch" 2>/dev/null || true
    "$GIT_BIN" -C "$wt_dir" ls-files --others --exclude-standard > "${backup_dir}/untracked.txt" 2>/dev/null || true
    stash_sha="$("$GIT_BIN" -C "$wt_dir" stash create "gongcao-backup-${issue_num}-${run_ts}-${reason}" 2>/dev/null || true)"
    "$JQ_BIN" -n \
      --arg head "$local_sha" \
      --arg backup_ref "$backup_ref" \
      --arg stash_sha "$stash_sha" \
      --arg reason "$reason" \
      '{head:$head, backup_ref:$backup_ref, stash_sha:$stash_sha, reason:$reason}' > "${backup_dir}/backup-meta.json"
  fi
  printf '%s' "$backup_ref"
}

# 判定本地是否包含尚未等价进入 remote_sha 的有效提交：返回 0 表示有未入远端的本地提交，返回 1 表示无
has_unapplied_local_commits() {
  local wt_dir="$1"
  local remote_sha="$2"
  local local_sha="$3"
  local old_remote_sha="${4:-}"

  if [[ -n "$old_remote_sha" ]]; then
    if [[ "$local_sha" == "$old_remote_sha" ]] \
      || "$GIT_BIN" -C "$wt_dir" merge-base --is-ancestor "$local_sha" "$old_remote_sha" 2>/dev/null; then
      return 1
    fi
  fi

  local cherry_out=""
  cherry_out="$("$GIT_BIN" -C "$wt_dir" cherry "$remote_sha" "$local_sha" 2>/dev/null || true)"
  if ! printf '%s\n' "$cherry_out" | "$GREP_BIN" -q '^+ '; then
    return 1
  fi
  return 0
}

# 复用已有开发 worktree 时，核对本地 HEAD 与远端同名分支/PR 最新提交并按 2x2 拓扑规则收敛：
# - 一致或本地严格领先：保持本地；
# - 本地无未推送新提交：正常前进 -> ff-only；远端 force-push -> 备份 ref 后 reset --hard 对齐（脏改动 stash/pop）；
# - 本地有未推送新提交 + 远端正常前进：merge --no-edit（有冲突保留标记交本轮 Dev 解决）；
# - 本地有未推送新提交 + 远端 force-push：禁止 merge，尝试 rebase --onto；单提交冲突转 reset + cherry-pick --no-commit 交 Dev 解决；多提交冲突或无基线歧义转 blocked。
sync_worktree_with_remote() {
  local wt_dir="$1"
  local expected_branch="$2"
  local session_dir="$3"
  local issue_num="$4"
  local run_ts="$5"
  local diag_file="$6"
  local conflict_list_file="$7"
  local sync_note_file="$8"

  : > "$diag_file"
  : > "$sync_note_file"
  abort_in_progress_git_ops "$wt_dir"

  local remote_ref="refs/remotes/origin/${expected_branch}"
  if ! "$GIT_BIN" -C "$wt_dir" show-ref --verify --quiet "$remote_ref"; then
    return 0
  fi

  local local_sha="" remote_sha="" cur_branch="" dirty=""
  local old_remote_sha="" prev_retries=0
  local_sha="$("$GIT_BIN" -C "$wt_dir" rev-parse HEAD 2>/dev/null || true)"
  remote_sha="$("$GIT_BIN" -C "$wt_dir" rev-parse "$remote_ref" 2>/dev/null || true)"
  cur_branch="$("$GIT_BIN" -C "$wt_dir" rev-parse --abbrev-ref HEAD 2>/dev/null || true)"
  dirty="$("$GIT_BIN" -C "$wt_dir" status --porcelain 2>/dev/null || true)"
  old_remote_sha="$(read_remote_sync_field "$session_dir" '.last_synced_remote_sha // ""')"
  prev_retries="$(read_remote_sync_field "$session_dir" '.remote_conflict_retries // 0')"
  [[ "$prev_retries" =~ ^[0-9]+$ ]] || prev_retries=0
  if [[ -n "$old_remote_sha" ]] && ! "$GIT_BIN" -C "$wt_dir" cat-file -e "${old_remote_sha}^{commit}" 2>/dev/null; then
    old_remote_sha=""
  fi

  if [[ -z "$local_sha" || -z "$remote_sha" ]]; then
    return 0
  fi

  # 若当前停留在错误分支/detached HEAD：干净工作区自动切回预期分支，否则保留现场转 blocked
  if [[ "$cur_branch" != "$expected_branch" ]]; then
    if [[ "$REMOTE_CONFLICT_STRATEGY" != "block" && -z "$dirty" ]] \
      && "$GIT_BIN" -C "$wt_dir" show-ref --verify --quiet "refs/heads/${expected_branch}"; then
      backup_local_worktree_state "$wt_dir" "$issue_num" "$session_dir" "$run_ts" "branch-switch" >/dev/null
      if "$GIT_BIN" -C "$wt_dir" checkout "$expected_branch" >&2; then
        cur_branch="$expected_branch"
        local_sha="$("$GIT_BIN" -C "$wt_dir" rev-parse HEAD 2>/dev/null || true)"
      fi
    fi
    if [[ "$cur_branch" != "$expected_branch" ]]; then
      printf '开发 worktree 当前位于分支 `%s`（预期 `%s`），且与远端 `%s`（`%s`）不一致，已保留现场暂停自动推进。' \
        "$cur_branch" "$expected_branch" "$expected_branch" "${remote_sha:0:10}" > "$diag_file"
      return 1
    fi
  fi

  if [[ "$local_sha" == "$remote_sha" ]]; then
    write_remote_sync_state "$session_dir" "$expected_branch" "$remote_sha" "$prev_retries" "aligned"
    return 0
  fi

  # 本地严格领先远端（上次已有未推送提交）：保持本地进度不回退，并记录远端基线
  if "$GIT_BIN" -C "$wt_dir" merge-base --is-ancestor "$remote_sha" "$local_sha" 2>/dev/null; then
    write_remote_sync_state "$session_dir" "$expected_branch" "$remote_sha" "$prev_retries" "local-ahead"
    return 0
  fi

  # 情况 2：严格落后于远端（正常前进）
  if "$GIT_BIN" -C "$wt_dir" merge-base --is-ancestor "$local_sha" "$remote_sha" 2>/dev/null; then
    local behind_cnt=""
    behind_cnt="$("$GIT_BIN" -C "$wt_dir" rev-list --count "${local_sha}..${remote_sha}" 2>/dev/null || printf '?')"
    if [[ -n "$dirty" ]]; then
      if [[ "$REMOTE_CONFLICT_STRATEGY" == "block" ]]; then
        printf '开发 worktree（`%s`）落后远端 `origin/%s` 共 %s 个提交（本地 `%s` < 远端 `%s`），但工作区存在未提交改动，拒绝覆盖现场。请人工处理后重试。' \
          "$wt_dir" "$expected_branch" "$behind_cnt" "${local_sha:0:10}" "${remote_sha:0:10}" > "$diag_file"
        return 1
      fi
      local backup_ref=""
      backup_ref="$(backup_local_worktree_state "$wt_dir" "$issue_num" "$session_dir" "$run_ts" "ff-dirty")"
      printf '[%s] 检测到开发 worktree 落后远端 origin/%s 共 %s 个提交且存在未提交改动，已备份至 %s，执行 stash -> ff-only -> pop...\n' \
        "$("$DATE_BIN" '+%F %T')" "$expected_branch" "$behind_cnt" "$backup_ref" >&2
      if ! "$GIT_BIN" -C "$wt_dir" stash push -u -m "gongcao-sync-${issue_num}-${run_ts}" >&2; then
        printf '开发 worktree 暂存未提交改动失败（备份 `%s`），已保留现场暂停推进。' "$backup_ref" > "$diag_file"
        return 1
      fi
      if ! "$GIT_BIN" -C "$wt_dir" merge --ff-only "$remote_sha" >&2; then
        "$GIT_BIN" -C "$wt_dir" stash pop >/dev/null 2>&1 || true
        printf '开发 worktree 快进到远端 `origin/%s`（`%s`）失败，已恢复现场暂停推进。' \
          "$expected_branch" "${remote_sha:0:10}" > "$diag_file"
        return 1
      fi
      write_remote_sync_state "$session_dir" "$expected_branch" "$remote_sha" "$prev_retries" "ff-with-stash"
      if "$GIT_BIN" -C "$wt_dir" stash pop >&2; then
        printf '已将分支快进至最新远端 `origin/%s`（`%s`，共 %s 个新提交）并无冲突恢复本地未提交改动（备份 `%s`）。' \
          "$expected_branch" "${remote_sha:0:10}" "$behind_cnt" "$backup_ref" > "$sync_note_file"
        return 0
      fi
      collect_unmerged_files "$wt_dir" "$conflict_list_file"
      if [[ -s "$conflict_list_file" ]]; then
        "$GIT_BIN" -C "$wt_dir" stash drop -q >/dev/null 2>&1 || true
        printf '已快进至最新远端 `origin/%s`（`%s`），恢复本地未提交改动时产生冲突（已备份至 `%s`），请先完整解决以下冲突标记再继续开发与验证。' \
          "$expected_branch" "${remote_sha:0:10}" "$backup_ref" > "$sync_note_file"
        return 0
      fi
      printf '开发 worktree 快进至 `origin/%s`（`%s`）后恢复本地未提交改动失败（已备份至 `%s`），请人工处理。' \
        "$expected_branch" "${remote_sha:0:10}" "$backup_ref" > "$diag_file"
      return 1
    fi

    printf '[%s] 检测到开发 worktree 落后远端 origin/%s 共 %s 个提交（%s -> %s），执行安全快进...\n' \
      "$("$DATE_BIN" '+%F %T')" "$expected_branch" "$behind_cnt" "${local_sha:0:10}" "${remote_sha:0:10}" >&2
    if ! "$GIT_BIN" -C "$wt_dir" merge --ff-only "$remote_sha" >&2; then
      printf '开发 worktree 快进到远端 `origin/%s`（`%s`）失败，已保留现场暂停推进。' \
        "$expected_branch" "${remote_sha:0:10}" > "$diag_file"
      return 1
    fi
    local after_sha=""
    after_sha="$("$GIT_BIN" -C "$wt_dir" rev-parse HEAD 2>/dev/null || true)"
    if [[ "$after_sha" != "$remote_sha" ]]; then
      printf '开发 worktree 快进后实际 HEAD (`%s`) 与远端目标 (`%s`) 不一致，已暂停推进。' \
        "${after_sha:0:10}" "${remote_sha:0:10}" > "$diag_file"
      return 1
    fi
    write_remote_sync_state "$session_dir" "$expected_branch" "$remote_sha" "$prev_retries" "ff-only"
    return 0
  fi

  # 情况 3：历史分叉（既非祖先也非后代）
  if [[ "$REMOTE_CONFLICT_STRATEGY" == "block" ]]; then
    printf '开发 worktree（`%s`）本地提交 `%s` 与远端 `origin/%s`（`%s`）历史已分叉，已保留现场拒绝覆盖。请人工对账后再恢复自动开发。' \
      "$wt_dir" "${local_sha:0:10}" "$expected_branch" "${remote_sha:0:10}" > "$diag_file"
    return 1
  fi

  local remote_rewritten="unknown"
  if [[ -n "$old_remote_sha" ]]; then
    if "$GIT_BIN" -C "$wt_dir" merge-base --is-ancestor "$old_remote_sha" "$remote_sha" 2>/dev/null; then
      remote_rewritten="0"
    else
      remote_rewritten="1"
    fi
  fi

  local has_local_commits=0
  if has_unapplied_local_commits "$wt_dir" "$remote_sha" "$local_sha" "$old_remote_sha"; then
    has_local_commits=1
  fi

  local backup_ref=""
  backup_ref="$(backup_local_worktree_state "$wt_dir" "$issue_num" "$session_dir" "$run_ts" "diverge")"

  # 3a. 本地无尚未进入远端的新提交（包括远端 force-push/rebase 等价改写或本地停留在旧远端提交）-> 安全对齐到远端
  if (( has_local_commits == 0 )); then
    local did_stash=0
    if [[ -n "$dirty" ]]; then
      if ! "$GIT_BIN" -C "$wt_dir" stash push -u -m "gongcao-reset-${issue_num}-${run_ts}" >&2; then
        printf '远端 `origin/%s`（`%s`）已更新且本地存在未提交改动，暂存失败（备份 `%s`），已保留现场。' \
          "$expected_branch" "${remote_sha:0:10}" "$backup_ref" > "$diag_file"
        return 1
      fi
      did_stash=1
    fi
    printf '[%s] 检测到远端 origin/%s 历史已更新（%s -> %s）且本地无未入远端新提交，已备份至 %s 并对齐远端...\n' \
      "$("$DATE_BIN" '+%F %T')" "$expected_branch" "${local_sha:0:10}" "${remote_sha:0:10}" "$backup_ref" >&2
    if ! "$GIT_BIN" -C "$wt_dir" reset --hard "$remote_sha" >&2; then
      (( did_stash == 1 )) && "$GIT_BIN" -C "$wt_dir" stash pop >/dev/null 2>&1 || true
      printf '对齐本地分支到远端 `origin/%s`（`%s`）失败（备份 `%s`），已暂停推进。' \
        "$expected_branch" "${remote_sha:0:10}" "$backup_ref" > "$diag_file"
      return 1
    fi
    write_remote_sync_state "$session_dir" "$expected_branch" "$remote_sha" "$prev_retries" "reset-to-remote"
    if (( did_stash == 1 )); then
      if "$GIT_BIN" -C "$wt_dir" stash pop >&2; then
        printf '远端 `origin/%s` 已改写历史（`%s`），本地无未入远端提交，已备份原 HEAD 至 `%s`、对齐远端并无冲突恢复未提交改动。' \
          "$expected_branch" "${remote_sha:0:10}" "$backup_ref" > "$sync_note_file"
        return 0
      fi
      collect_unmerged_files "$wt_dir" "$conflict_list_file"
      if [[ -s "$conflict_list_file" ]]; then
        "$GIT_BIN" -C "$wt_dir" stash drop -q >/dev/null 2>&1 || true
        printf '远端 `origin/%s` 已改写历史（`%s`），对齐远端后恢复本地未提交改动产生冲突（备份 `%s`），请先解决冲突标记。' \
          "$expected_branch" "${remote_sha:0:10}" "$backup_ref" > "$sync_note_file"
        return 0
      fi
      printf '对齐远端 `origin/%s`（`%s`）后恢复未提交改动失败（备份 `%s`），请人工处理。' \
        "$expected_branch" "${remote_sha:0:10}" "$backup_ref" > "$diag_file"
      return 1
    fi
    return 0
  fi

  # 3b. 老 worktree 无历史基线且本地存在未等价提交 -> 无法区分本地新提交与远端删提交，保守转 blocked
  if [[ "$remote_rewritten" == "unknown" ]]; then
    local local_only_log=""
    local_only_log="$("$GIT_BIN" -C "$wt_dir" log --oneline -n 10 "${remote_sha}..${local_sha}" 2>/dev/null || true)"
    printf '开发 worktree（`%s`）本地提交 `%s` 与远端 `origin/%s`（`%s`）历史分叉，且缺少上次同步基线（`remote-sync.json`），无法安全区分本地新提交与远端刻意删除的提交；已备份至 `%s` 并保留现场，请人工对账后再恢复。%s' \
      "$wt_dir" "${local_sha:0:10}" "$expected_branch" "${remote_sha:0:10}" "$backup_ref" \
      "${local_only_log:+$'\n\n本地独有提交：'$'\n'"${local_only_log}"}" > "$diag_file"
    return 1
  fi

  # 3c. 远端正常前进 + 本地有新提交 -> 正常 merge origin/<branch>
  if [[ "$remote_rewritten" == "0" ]]; then
    local did_stash=0
    if [[ -n "$dirty" ]]; then
      if ! "$GIT_BIN" -C "$wt_dir" stash push -u -m "gongcao-merge-${issue_num}-${run_ts}" >&2; then
        printf '合并远端 `origin/%s` 前暂存本地未提交改动失败（备份 `%s`），已保留现场。' \
          "$expected_branch" "$backup_ref" > "$diag_file"
        return 1
      fi
      did_stash=1
    fi
    printf '[%s] 检测到本地与远端 origin/%s 正常双边分叉（%s vs %s），已备份至 %s，尝试自动 merge...\n' \
      "$("$DATE_BIN" '+%F %T')" "$expected_branch" "${local_sha:0:10}" "${remote_sha:0:10}" "$backup_ref" >&2
    if "$GIT_BIN" -C "$wt_dir" merge --no-edit "$remote_sha" >&2; then
      write_remote_sync_state "$session_dir" "$expected_branch" "$remote_sha" "$prev_retries" "merged-remote"
      if (( did_stash == 1 )); then
        if "$GIT_BIN" -C "$wt_dir" stash pop >&2; then
          printf '已自动合并远端 `origin/%s`（`%s`）并无冲突恢复未提交改动（备份 `%s`）。' \
            "$expected_branch" "${remote_sha:0:10}" "$backup_ref" > "$sync_note_file"
          return 0
        fi
        collect_unmerged_files "$wt_dir" "$conflict_list_file"
        if [[ -s "$conflict_list_file" ]]; then
          "$GIT_BIN" -C "$wt_dir" stash drop -q >/dev/null 2>&1 || true
          printf '已自动合并远端 `origin/%s`（`%s`），恢复本地未提交改动时产生冲突（备份 `%s`），请先解决冲突标记。' \
            "$expected_branch" "${remote_sha:0:10}" "$backup_ref" > "$sync_note_file"
          return 0
        fi
        printf '合并远端 `origin/%s` 后恢复本地未提交改动失败（备份 `%s`），请人工处理。' \
          "$expected_branch" "$backup_ref" > "$diag_file"
        return 1
      fi
      return 0
    fi

    collect_unmerged_files "$wt_dir" "$conflict_list_file"
    if (( did_stash == 1 )); then
      "$GIT_BIN" -C "$wt_dir" merge --abort >/dev/null 2>&1 || true
      : > "$conflict_list_file"
      "$GIT_BIN" -C "$wt_dir" stash pop >/dev/null 2>&1 || true
      printf '本地既有未推送提交（`%s`）又有未提交改动，合并远端 `origin/%s`（`%s`）产生冲突，已中止并恢复原现场（备份 `%s`），请人工处理。' \
        "${local_sha:0:10}" "$expected_branch" "${remote_sha:0:10}" "$backup_ref" > "$diag_file"
      return 1
    fi
    if [[ -s "$conflict_list_file" ]]; then
      printf '当前分支与远端同名分支 `origin/%s`（`%s`）存在双边新提交并产生合并冲突（备份 `%s`），请保留双方有效变更、完整解决全部冲突标记后再继续开发与内部验证。' \
        "$expected_branch" "${remote_sha:0:10}" "$backup_ref" > "$sync_note_file"
      return 0
    fi
    "$GIT_BIN" -C "$wt_dir" merge --abort >/dev/null 2>&1 || true
    printf '合并远端 `origin/%s`（`%s`）失败且未产生可识别冲突清单（备份 `%s`），已中止并暂停推进。' \
      "$expected_branch" "${remote_sha:0:10}" "$backup_ref" > "$diag_file"
    return 1
  fi

  # 3d. 远端发生 force-push 改写 + 本地有未推送新提交 -> 严禁 merge，精准移植 old_remote..local
  local did_stash=0
  if [[ -n "$dirty" ]]; then
    if ! "$GIT_BIN" -C "$wt_dir" stash push -u -m "gongcao-fp-${issue_num}-${run_ts}" >&2; then
      printf '远端 `origin/%s` 已被 force-push 改写且本地存在未提交改动，暂存失败（备份 `%s`），已保留现场。' \
        "$expected_branch" "$backup_ref" > "$diag_file"
      return 1
    fi
    did_stash=1
  fi

  local local_only_cnt=0
  local_only_cnt="$("$GIT_BIN" -C "$wt_dir" rev-list --count "${old_remote_sha}..${local_sha}" 2>/dev/null || printf '0')"
  printf '[%s] 检测到远端 origin/%s 发生 force-push（旧基线 %s -> 新远端 %s），本地有 %s 个新提交，已备份至 %s，尝试 rebase --onto 精准移植...\n' \
    "$("$DATE_BIN" '+%F %T')" "$expected_branch" "${old_remote_sha:0:10}" "${remote_sha:0:10}" "$local_only_cnt" "$backup_ref" >&2

  if "$GIT_BIN" -C "$wt_dir" rebase --onto "$remote_sha" "$old_remote_sha" >&2; then
    write_remote_sync_state "$session_dir" "$expected_branch" "$remote_sha" "$prev_retries" "rebased-onto-force-push"
    if (( did_stash == 1 )); then
      if "$GIT_BIN" -C "$wt_dir" stash pop >&2; then
        printf '检测到远端 `origin/%s` 发生 force-push，已将本地 %s 个增量提交无损移植到 `%s` 并恢复未提交改动（备份 `%s`）。' \
          "$expected_branch" "$local_only_cnt" "${remote_sha:0:10}" "$backup_ref" > "$sync_note_file"
        return 0
      fi
      collect_unmerged_files "$wt_dir" "$conflict_list_file"
      if [[ -s "$conflict_list_file" ]]; then
        "$GIT_BIN" -C "$wt_dir" stash drop -q >/dev/null 2>&1 || true
        printf '远端 `origin/%s` 发生 force-push，已移植本地增量至 `%s`，恢复未提交改动时产生冲突（备份 `%s`），请先解决冲突标记。' \
          "$expected_branch" "${remote_sha:0:10}" "$backup_ref" > "$sync_note_file"
        return 0
      fi
      printf '远端 force-push 移植本地提交后恢复未提交改动失败（备份 `%s`），请人工处理。' "$backup_ref" > "$diag_file"
      return 1
    fi
    return 0
  fi

  # rebase --onto 产生冲突：中止 rebase；单提交且工作区干净时，改用 reset + cherry-pick --no-commit 交 Dev 在只读 .git 下解决
  "$GIT_BIN" -C "$wt_dir" rebase --abort >/dev/null 2>&1 || true
  if (( did_stash == 0 )) && [[ "$local_only_cnt" == "1" ]]; then
    if "$GIT_BIN" -C "$wt_dir" reset --hard "$remote_sha" >&2; then
      write_remote_sync_state "$session_dir" "$expected_branch" "$remote_sha" "$prev_retries" "force-push-cherry-pick-conflict"
      if "$GIT_BIN" -C "$wt_dir" cherry-pick --no-commit "$local_sha" >&2; then
        return 0
      fi
      collect_unmerged_files "$wt_dir" "$conflict_list_file"
      if [[ -s "$conflict_list_file" ]]; then
        printf '远端 `origin/%s` 发生了 force-push（新提交 `%s`），移植本地单条新提交 `%s` 时产生冲突（已备份至 `%s`）；工作区已对齐到最新远端并保留冲突标记，请同时保留远端最新修改与本轮有效改动，完整解决全部冲突标记后再运行内部验证。' \
          "$expected_branch" "${remote_sha:0:10}" "${local_sha:0:10}" "$backup_ref" > "$sync_note_file"
        return 0
      fi
      "$GIT_BIN" -C "$wt_dir" cherry-pick --abort >/dev/null 2>&1 || true
    fi
  fi

  (( did_stash == 1 )) && "$GIT_BIN" -C "$wt_dir" stash pop >/dev/null 2>&1 || true
  local fp_commits=""
  fp_commits="$("$GIT_BIN" -C "$wt_dir" log --oneline -n 10 "${old_remote_sha}..${local_sha}" 2>/dev/null || true)"
  printf '远端 `origin/%s` 发生了 force-push（旧基线 `%s` -> 新远端 `%s`），移植本地 %s 个未推送提交时产生冲突（已备份至 `%s`，未执行破坏性覆盖）。请人工处理后恢复。%s' \
    "$expected_branch" "${old_remote_sha:0:10}" "${remote_sha:0:10}" "$local_only_cnt" "$backup_ref" \
    "${fp_commits:+$'\n\n待移植的本地提交：'$'\n'"${fp_commits}"}" > "$diag_file"
  return 1
}

check_dev_handoff() {
  local mode="${DEV_GATE_MODE:-none}"
  if (( dev_lite_required == 0 )) && [[ "$mode" != "hook" ]]; then
    return 0
  fi
  local sha report surefire_log surefire_summary selectors
  sha="$("$GIT_BIN" -C "$wt_dir" rev-parse HEAD)" || {
    dev_lite_note="无法读取待验证提交 SHA。"
    return 1
  }

  if [[ "$mode" == "hook" ]]; then
    if [[ -z "${DEV_GATE_CMD:-}" ]]; then
      dev_lite_note="DEV_GATE_MODE=hook 但未配置 DEV_GATE_CMD（或 projects/${REPO_SLUG}/hooks/dev-gate.sh）。"
      printf '%s\n' "$dev_lite_note" > "$session_dir/dev-gate-rework.md"
      return 1
    fi
    local gate_report="${session_dir}/dev-gate-${sha}.json"
    local gate_summary="${session_dir}/dev-gate-${sha}.summary.md"
    local gate_log="${session_dir}/dev-gate-${run_ts}-${sha}.log"
    "$RM_BIN" -f -- "$gate_report" "$gate_summary"
    if ! WT_DIR="$wt_dir" \
         HEAD_SHA="$sha" \
         ISSUE_NUM="$number" \
         REPO_SLUG="$REPO_SLUG" \
         REPO_ROOT="$REPO_ROOT" \
         STATE_ROOT="$STATE_ROOT" \
         SESSION_DIR="$session_dir" \
         GATE_REPORT_FILE="$gate_report" \
         GATE_SUMMARY_FILE="$gate_summary" \
         GATE_LOG_FILE="$gate_log" \
         bash -lc "$DEV_GATE_CMD" >"$gate_log" 2>&1; then
      local fail_tail=""
      fail_tail="$("$TAIL_BIN" -n 40 "$gate_log" 2>/dev/null || true)"
      dev_lite_note="宿主机 Dev Gate 未通过，候选 \`${sha}\`。已退回 Dev（日志：\`${gate_log}\`）。"
      if [[ -n "$fail_tail" ]]; then
        dev_lite_note+=$'\n```text\n'"${fail_tail:0:2000}"$'\n```'
      fi
      printf '%s\n' "$dev_lite_note" > "$session_dir/dev-gate-rework.md"
      return 1
    fi
    "$RM_BIN" -f -- "$session_dir/dev-gate-rework.md"
    if [[ ! -s "$gate_report" ]]; then
      "$JQ_BIN" -n --arg sha "$sha" --arg issue "$number" --arg log "$gate_log" \
        '{status:"passed", head_sha:$sha, issue_number:$issue, log_file:$log}' > "$gate_report"
    fi
    if [[ -s "$gate_summary" ]]; then
      dev_lite_note="宿主机 Dev Gate 通过，候选 \`${sha}\`。"$'\n'"$("$HEAD_BIN" -c 2400 "$gate_summary" 2>/dev/null || true)"
    else
      local ok_tail=""
      ok_tail="$("$TAIL_BIN" -n 15 "$gate_log" 2>/dev/null || true)"
      dev_lite_note="宿主机 Dev Gate 通过，候选 \`${sha}\`（日志：\`${gate_log}\`）。"
      if [[ -n "$ok_tail" ]]; then
        dev_lite_note+=$'\n```text\n'"${ok_tail:0:1200}"$'\n```'
      fi
      printf '%s\n' "$dev_lite_note" > "$gate_summary"
    fi
    return 0
  fi

  dev_lite_note="无法读取 Dev Lite 待验证提交。"
  report="${session_dir}/dev-lite-${run_ts}-${sha}.json"
  if ! run_dev_lite_gate "$wt_dir" "$number" "$report" "$sha" "$dev_lite_cases" "${dev_lite_surefire:-}" 2>"${report%.json}.log"; then
    dev_lite_note="Dev Lite 未通过，候选 \`${sha}\`。已退回 Dev。请核对本轮用例 \`${dev_lite_cases}\`、测试输出 \`${report%.json}.tap\`（如已执行）、定向 Surefire 日志 \`${report%.json}.surefire.log\`（如已执行）和日志 \`${report%.json}.log\`。"
    printf '%s\n' "$dev_lite_note" > "$session_dir/dev-lite-rework.md"
    return 1
  fi
  "$RM_BIN" -f "$session_dir/dev-lite-rework.md"
  dev_lite_note="Dev Lite 通过，候选 \`${sha}\`。已通过 \`qa/dev-lite.sh up\` 实测 MySQL 夹具、Flyway、经前端代理登录及会话和 Source API；本次改动的 Lite 用例通过。"$'\n'"$("$GREP_BIN" -E '^ok [0-9]+( |$)' "${report%.json}.tap" || true)"
  surefire_log="${report%.json}.surefire.log"
  if [[ -n "${dev_lite_surefire:-}" && -s "$surefire_log" ]]; then
    selectors="$(parse_dev_lite_surefire_selectors "$dev_lite_surefire" 2>/dev/null || true)"
    surefire_summary="$("$GREP_BIN" -E 'Tests run: [1-9][0-9]*, Failures: 0, Errors: 0, Skipped: 0' "$surefire_log" | "$TAIL_BIN" -n 1 || true)"
    dev_lite_note+=$'\n'"宿主机隔离回环 Surefire 通过（\`${selectors}\`）：${surefire_summary}"
  fi
}

# 推送分支并在遭遇 non-fast-forward 时按 2x2 拓扑规则自动收敛：
# 返回码：0=推送成功；2=可返工的远端冲突或收敛后的 Dev Lite 失败（回 changes-requested）；1=阻塞（权限/保护分支/网络耗尽/多提交 force-push 冲突/超上限）
push_branch_with_conflict_handling() {
  local wt_dir="$1"
  local branch="$2"
  local session_dir="$3"
  local issue_num="$4"
  local run_ts="$5"
  local diag_file="$6"
  local conflict_files_out="$7"

  : > "$diag_file"
  : > "$conflict_files_out"

  if [[ "$DRY_RUN" == "1" ]]; then
    printf '[DRY_RUN] %s -C %q push -u origin %q\n' "$GIT_BIN" "$wt_dir" "$branch" >&2
    return 0
  fi

  local push_err_file="${session_dir}/git-push-err-${run_ts}.log"
  local max_net=0
  [[ "$PUSH_NETWORK_RETRIES" =~ ^[0-9]+$ ]] && max_net="$PUSH_NETWORK_RETRIES"
  local net_attempt=0
  local push_err=""
  while true; do
    : > "$push_err_file"
    if "$GIT_BIN" -C "$wt_dir" push -u origin "$branch" 2>"$push_err_file"; then
      local pushed_sha=""
      pushed_sha="$("$GIT_BIN" -C "$wt_dir" rev-parse HEAD 2>/dev/null || true)"
      [[ -n "$pushed_sha" ]] && write_remote_sync_state "$session_dir" "$branch" "$pushed_sha" 0 "pushed"
      return 0
    fi
    push_err="$("$CAT_BIN" "$push_err_file" 2>/dev/null || true)"
    printf '%s\n' "$push_err" >&2

    # 1. 权限 / 分支保护 / 仓库错误：立即阻断，不做无效合并重试
    if printf '%s' "$push_err" | "$GREP_BIN" -qiE 'permission denied|authentication failed|could not read username|repository not found|protected branch|pre-receive hook declined|denied to|403|401'; then
      printf '推送分支 `%s` 被远端拒绝（权限/认证/保护分支限制）：\n```\n%s\n```' "$branch" "${push_err:0:800}" > "$diag_file"
      return 1
    fi

    # 2. 非快进冲突：跳出网络重试循环进入远端冲突收敛
    if printf '%s' "$push_err" | "$GREP_BIN" -qiE 'non-fast-forward|fetch first|\[rejected\]|updates were rejected'; then
      break
    fi

    # 3. 网络瞬断退避重试
    net_attempt=$((net_attempt + 1))
    if (( net_attempt <= max_net )); then
      local backoff=$((net_attempt * 2))
      printf '[%s] 警告：git push origin %s 失败（网络/瞬断第 %d/%d 次），%ss 后重试...\n' \
        "$("$DATE_BIN" '+%F %T')" "$branch" "$net_attempt" "$max_net" "$backoff" >&2
      "$SLEEP_BIN" "$backoff"
      continue
    fi
    printf '本地已生成提交，但 `git push origin %s` 在重试 %d 次后仍失败：\n```\n%s\n```' \
      "$branch" "$max_net" "${push_err:0:800}" > "$diag_file"
    return 1
  done

  # 处理 non-fast-forward：若关闭自动收敛则直接 blocked
  if [[ "$REMOTE_CONFLICT_STRATEGY" == "block" ]]; then
    printf '本地已生成提交，但 `git push origin %s` 遇到远端分支更新（non-fast-forward），当前策略 `REMOTE_CONFLICT_STRATEGY=block` 已暂停推送，请人工处理。' "$branch" > "$diag_file"
    return 1
  fi

  (
    "$FLOCK_BIN" -x 9
    "$GIT_BIN" -C "$REPO_ROOT" fetch --prune origin "$branch" >&2 || "$GIT_BIN" -C "$REPO_ROOT" fetch --prune origin >&2 || true
  ) 9>"$REPO_GIT_LOCK"

  local remote_ref="refs/remotes/origin/${branch}"
  local local_sha="" remote_sha="" old_remote_sha="" prev_retries=0
  local_sha="$("$GIT_BIN" -C "$wt_dir" rev-parse HEAD 2>/dev/null || true)"
  remote_sha="$("$GIT_BIN" -C "$wt_dir" rev-parse "$remote_ref" 2>/dev/null || true)"
  old_remote_sha="$(read_remote_sync_field "$session_dir" '.last_synced_remote_sha // ""')"
  prev_retries="$(read_remote_sync_field "$session_dir" '.remote_conflict_retries // 0')"
  [[ "$prev_retries" =~ ^[0-9]+$ ]] || prev_retries=0
  if [[ -n "$old_remote_sha" ]] && ! "$GIT_BIN" -C "$wt_dir" cat-file -e "${old_remote_sha}^{commit}" 2>/dev/null; then
    old_remote_sha=""
  fi

  if [[ -z "$remote_sha" ]]; then
    printf '推送被拒为 non-fast-forward，但拉取后仍未发现 `origin/%s`，请人工排查。' "$branch" > "$diag_file"
    return 1
  fi

  local backup_ref=""
  backup_ref="$(backup_local_worktree_state "$wt_dir" "$issue_num" "$session_dir" "$run_ts" "push-nff")"

  local remote_rewritten="unknown"
  if [[ -n "$old_remote_sha" ]]; then
    if "$GIT_BIN" -C "$wt_dir" merge-base --is-ancestor "$old_remote_sha" "$remote_sha" 2>/dev/null; then
      remote_rewritten="0"
    else
      remote_rewritten="1"
    fi
  else
    # 首次推送即撞上远端已有同名分支且非快进：无历史基线，不能猜
    remote_rewritten="unknown"
  fi

  local local_only_cnt=0
  if [[ -n "$old_remote_sha" ]]; then
    local_only_cnt="$("$GIT_BIN" -C "$wt_dir" rev-list --count "${old_remote_sha}..${local_sha}" 2>/dev/null || printf '0')"
  fi

  local converged=0
  local conflict_mode="merge"
  if [[ "$remote_rewritten" == "0" ]]; then
    printf '[%s] 推送遇 non-fast-forward（远端正常前进至 %s），尝试本地干净 merge 后重推...\n' \
      "$("$DATE_BIN" '+%F %T')" "${remote_sha:0:10}" >&2
    if "$GIT_BIN" -C "$wt_dir" merge --no-edit "$remote_sha" >&2; then
      converged=1
    else
      collect_unmerged_files "$wt_dir" "$conflict_files_out"
      "$GIT_BIN" -C "$wt_dir" merge --abort >/dev/null 2>&1 || true
    fi
  elif [[ "$remote_rewritten" == "1" ]]; then
    conflict_mode="force-push"
    printf '[%s] 推送遇 non-fast-forward（远端发生 force-push 至 %s），尝试 rebase --onto 精准移植本地 %s 个提交后重推...\n' \
      "$("$DATE_BIN" '+%F %T')" "${remote_sha:0:10}" "$local_only_cnt" >&2
    if "$GIT_BIN" -C "$wt_dir" rebase --onto "$remote_sha" "$old_remote_sha" >&2; then
      converged=1
    else
      collect_unmerged_files "$wt_dir" "$conflict_files_out"
      "$GIT_BIN" -C "$wt_dir" rebase --abort >/dev/null 2>&1 || true
    fi
  else
    printf '推送 `origin/%s`（远端 `%s`）遇到 non-fast-forward，且缺少上次同步基线（备份 `%s`），为避免覆盖远端历史已转人工处理。' \
      "$branch" "${remote_sha:0:10}" "$backup_ref" > "$diag_file"
    return 1
  fi

  if (( converged == 1 )); then
    if ! check_dev_handoff; then
      printf '%s\n' "$dev_lite_note" > "$diag_file"
      return 2
    fi
    if "$GIT_BIN" -C "$wt_dir" push -u origin "$branch" 2>"$push_err_file"; then
      local new_pushed_sha=""
      new_pushed_sha="$("$GIT_BIN" -C "$wt_dir" rev-parse HEAD 2>/dev/null || true)"
      [[ -n "$new_pushed_sha" ]] && write_remote_sync_state "$session_dir" "$branch" "$new_pushed_sha" 0 "pushed-after-${conflict_mode}"
      printf '[%s] 已自动收敛远端分支并成功重推 origin/%s (%s)\n' "$("$DATE_BIN" '+%F %T')" "$branch" "${new_pushed_sha:0:10}" >&2
      return 0
    fi
    push_err="$("$CAT_BIN" "$push_err_file" 2>/dev/null || true)"
    printf '本地已无冲突收敛远端 `origin/%s`（备份 `%s`），但重试 `git push` 仍失败：\n```\n%s\n```' \
      "$branch" "$backup_ref" "${push_err:0:800}" > "$diag_file"
    return 1
  fi

  # force-push 且本地超过 1 个提交冲突：不自动拆解多提交冲突，保留备份转 blocked
  if [[ "$conflict_mode" == "force-push" && "$local_only_cnt" != "1" ]]; then
    printf '推送期间远端 `origin/%s` 发生了 force-push（新提交 `%s`），移植本地 %s 个提交产生冲突（备份 `%s`），已保留现场交人工处理。' \
      "$branch" "${remote_sha:0:10}" "$local_only_cnt" "$backup_ref" > "$diag_file"
    return 1
  fi

  local max_conf=0
  [[ "$MAX_REMOTE_CONFLICT_RETRIES" =~ ^[0-9]+$ ]] && max_conf="$MAX_REMOTE_CONFLICT_RETRIES"
  local next_retries=$((prev_retries + 1))
  write_remote_sync_state "$session_dir" "$branch" "$old_remote_sha" "$next_retries" "push-conflict-requeue"

  local cf_md=""
  if [[ -s "$conflict_files_out" ]]; then
    while IFS= read -r _cf; do
      [[ -z "$_cf" ]] && continue
      cf_md+="- \`${_cf}\`"$'\n'
    done < "$conflict_files_out"
  fi

  if (( next_retries <= max_conf )); then
    printf '推送分支 `%s` 时检测到远端新增/改写提交（`%s`，类型：`%s`）并与本地改动产生内容冲突（第 %d/%d 次自动回队列；备份 `%s`）。已自动退回队列，下一轮将续接原开发会话解决冲突并重新验证后推送。%s' \
      "$branch" "${remote_sha:0:10}" "$conflict_mode" "$next_retries" "$max_conf" "$backup_ref" \
      "${cf_md:+$'\n\n#### 冲突文件\n'"${cf_md}"}" > "$diag_file"
    return 2
  fi

  printf '推送分支 `%s` 连续遇到远端分支内容冲突且已达到自动重试上限（%d/%d 次，远端 `%s`，备份 `%s`），已保留现场转人工处理。%s' \
    "$branch" "$next_retries" "$max_conf" "${remote_sha:0:10}" "$backup_ref" \
    "${cf_md:+$'\n\n#### 冲突文件\n'"${cf_md}"}" > "$diag_file"
  return 1
}

# 同步主干基准分支到当前 worktree；若发生冲突则保留冲突标记和文件清单。
prepare_base_merge() {
  local wt_dir="$1"
  local base_ref="$2"
  local conflict_list_file="$3"

  : > "$conflict_list_file"
  [[ "$AUTO_SYNC_BASE" == "1" ]] || return 0

  # 若上次残留未完成的 merge 状态，先中止回退再基于最新主干重新合并
  if "$GIT_BIN" -C "$wt_dir" rev-parse -q --verify MERGE_HEAD >/dev/null 2>&1; then
    "$GIT_BIN" -C "$wt_dir" merge --abort >/dev/null 2>&1 || true
  fi

  # 如果目标基准分支已包含在当前 HEAD 历史中，无需合并
  if "$GIT_BIN" -C "$wt_dir" merge-base --is-ancestor "$base_ref" HEAD 2>/dev/null; then
    return 0
  fi

  # 若工作区已有未提交改动，暂不自动 merge 以免覆盖现场
  local dirty=""
  dirty="$("$GIT_BIN" -C "$wt_dir" status --porcelain 2>/dev/null || true)"
  if [[ -n "$dirty" ]]; then
    printf '[%s] 提示：worktree 存在未提交改动，暂跳过自动合并 %s\n' "$("$DATE_BIN" '+%F %T')" "$base_ref" >&2
    return 0
  fi

  printf '[%s] 检测到主干 %s 有新提交，尝试自动合并到当前分支...\n' "$("$DATE_BIN" '+%F %T')" "$base_ref" >&2
  if "$GIT_BIN" -C "$wt_dir" merge --no-edit "$base_ref" >&2; then
    printf '[%s] 已干净合并主干 %s\n' "$("$DATE_BIN" '+%F %T')" "$base_ref" >&2
    return 0
  fi

  # 发生合并冲突时，收集未合并文件清单。
  "$GIT_BIN" -C "$wt_dir" diff --name-only --diff-filter=U > "$conflict_list_file" 2>/dev/null || true
  if [[ -s "$conflict_list_file" ]]; then
    printf '[%s] 合并 %s 产生冲突，将交由 %s 解决（冲突文件已记录）\n' "$("$DATE_BIN" '+%F %T')" "$base_ref" "$DEV_NAME" >&2
    return 0
  fi

  # 非典型 merge 失败且无冲突清单时回退，避免遗留异常状态
  "$GIT_BIN" -C "$wt_dir" merge --abort >/dev/null 2>&1 || true
  return 1
}

extract_session_id() {
  local events_file="$1"
  local query
  if [[ "$DEV_ENGINE" == "codex" ]]; then
    query='select(.type == "thread.started") | .thread_id // empty'
  else
    query='.conversation_id // .conversationId // .session_id // .sessionId // .step_update.conversation_id // .result.conversation_id // empty'
  fi

  local id=""
  while IFS= read -r line; do
    [[ -n "$line" ]] && id="$line"
  done < <("$JQ_BIN" -R -r "fromjson? | ($query) | strings" "$events_file")
  printf '%s' "$id"
}

run_agy_attempt() {
  local -a args=(
    -p "$current_prompt"
    --mode "$AGY_MODE"
    --sandbox
    --print-timeout "$DEV_TIMEOUT"
    --output-format stream-json
    --log-file "${session_dir}/agy-cli-${run_ts}-try${attempt}.log"
    --model "$DEV_MODEL"
  )
  if [[ "$AGY_SKIP_PERMISSIONS" == "1" ]]; then
    args+=(--dangerously-skip-permissions)
  fi
  if [[ -n "$DEV_EFFORT" ]]; then
    args+=(--effort "$DEV_EFFORT")
  fi
  if [[ -n "${DEV_EXTRA_ADD_DIRS:-}" ]]; then
    local _ed=""
    local -a _ed_list=()
    IFS=':' read -r -a _ed_list <<<"$DEV_EXTRA_ADD_DIRS"
    for _ed in "${_ed_list[@]}"; do
      [[ -n "$_ed" && -d "$_ed" ]] && args+=(--add-dir "$_ed")
    done
  fi
  if [[ -n "$current_session_id" ]]; then
    args=(--conversation "$current_session_id" "${args[@]}")
  fi
  local dev_tmux_dir="${dev_tmpdir}/tmux" dev_guarded_path=""
  "$MKDIR_BIN" -p -m 700 "$dev_tmux_dir"
  dev_guarded_path="$(gongcao_prepare_agent_tmux_guard "$dev_tmux_dir")"
  cd -- "$wt_dir" && "$ENV_BIN" -u TMUX -u TMUX_PANE "PATH=${dev_guarded_path}" "TMUX_TMPDIR=${dev_tmux_dir}" "TMPDIR=${dev_tmpdir}" "${dev_command[@]}" "${args[@]}"
}

run_codex_attempt() {
  local -a args=(
    -a never exec
    -c 'approval_policy="never"'
    -s workspace-write
    --add-dir "$dev_tmpdir"
    --json --color never
    --output-schema "$codex_schema_file"
    -o "$attempt_result_file"
    -m "$DEV_MODEL"
  )
  local eff="${DEV_ATTEMPT_EFFORT-$DEV_EFFORT}"
  if [[ -n "$eff" ]]; then
    args+=(-c "model_reasoning_effort=\"${eff}\"")
  fi
  if [[ -n "${DEV_EXTRA_ADD_DIRS:-}" ]]; then
    local _ed=""
    local -a _ed_list=()
    IFS=':' read -r -a _ed_list <<<"$DEV_EXTRA_ADD_DIRS"
    for _ed in "${_ed_list[@]}"; do
      [[ -n "$_ed" && -d "$_ed" ]] && args+=(--add-dir "$_ed")
    done
  fi
  if [[ -n "$current_session_id" ]]; then
    args+=(resume "$current_session_id")
  fi
  local dev_tmux_dir="${dev_tmpdir}/tmux" dev_guarded_path=""
  "$MKDIR_BIN" -p -m 700 "$dev_tmux_dir"
  dev_guarded_path="$(gongcao_prepare_agent_tmux_guard "$dev_tmux_dir")"
  cd -- "$wt_dir" &&
    "$TIMEOUT_BIN" --signal=TERM --kill-after=30s "$DEV_TIMEOUT" "$ENV_BIN" -u TMUX -u TMUX_PANE "PATH=${dev_guarded_path}" "TMUX_TMPDIR=${dev_tmux_dir}" "TMPDIR=${dev_tmpdir}" "${dev_command[@]}" "${args[@]}" - <<<"$current_prompt"
}

write_codex_schema() {
  "$CAT_BIN" <<'EOF'
{
  "type": "object",
  "properties": {
    "status": {"type": "string", "enum": ["completed", "blocked"]},
    "summary": {"type": "string"},
    "blocked_reason": {"type": "string"},
    "commit_message": {"type": "string"},
    "branch_name": {"type": "string"},
    "blocker_resolutions": {
      "type": "array",
      "items": {
        "type": "object",
        "properties": {
          "id": {"type": "string"},
          "precondition_covered": {"type": "string"},
          "test_or_check": {"type": "string"},
          "result": {"type": "string"},
          "regression": {
            "type": ["object", "null"],
            "additionalProperties": false,
            "required": ["base", "test_id", "assertion", "old_exit", "old_output", "candidate_exit", "candidate_output"],
            "properties": {
              "base": {"type":"string"}, "test_id": {"type":"string"}, "assertion": {"type":"string"},
              "old_exit": {"type":"integer"}, "old_output": {"type":"string"},
              "candidate_exit": {"type":"integer"}, "candidate_output": {"type":"string"}
            }
          }
        },
        "required": ["id", "precondition_covered", "test_or_check", "result", "regression"],
        "additionalProperties": false
      }
    },
    "verification_matrix": {
      "type": "array",
      "items": {
        "type": "object",
        "properties": {
          "target": {"type": "string"},
          "existing_entry": {"type": "string"},
          "gap": {"type": "string"},
          "action": {"type": "string", "enum": ["REUSE", "EXTEND", "NEW"]},
          "rationale": {"type": "string"}
        },
        "required": ["target", "existing_entry", "gap", "action", "rationale"],
        "additionalProperties": false
      }
    },
    "size_justification": {"type": "string"},
    "e2e_regression_guard": {"type": "string"}
  },
  "required": [
    "status",
    "summary",
    "blocked_reason",
    "commit_message",
    "branch_name",
    "blocker_resolutions",
    "verification_matrix",
    "size_justification",
    "e2e_regression_guard"
  ],
  "additionalProperties": false
}
EOF
}

validate_codex_result() {
  [[ -s "$1" ]] && "$JQ_BIN" -e -s '
    def filled: test("\\S");
    def valid_resolutions:
      if . == null then true
      elif type == "array" then
        all(type == "object" and ([.id, .precondition_covered, .test_or_check, .result] | all(type == "string")))
        and (map(.id) | length == (unique | length))
      else false
      end;
    def valid_matrix:
      if . == null then true
      elif type == "array" then
        all(type == "object"
          and ([.target, .existing_entry, .gap, .rationale] | all(type == "string"))
          and (.action == "REUSE" or .action == "EXTEND" or .action == "NEW"))
      else false
      end;
    length == 1 and (.[0] |
      ([.summary, .blocked_reason, .commit_message, .branch_name] | all(type == "string"))
      and (.size_justification == null or (.size_justification | type == "string"))
      and (.e2e_regression_guard == null or (.e2e_regression_guard | type == "string"))
      and (.blocker_resolutions | valid_resolutions)
      and (.verification_matrix | valid_matrix)
      and (
        (.status == "completed" and (.summary | filled) and .blocked_reason == "")
        or (.status == "blocked" and (.blocked_reason | filled))
      )
    )
  ' "$1" >/dev/null
}

# 从最新评审评论提取仍未关闭的阻塞项（优先读 codex-review-meta，缺失时兼容解析 Markdown 阻塞列表）
extract_review_blockers_json() {
  local review_comment="${1:-}"
  if [[ -z "$review_comment" ]]; then
    printf '[]'
    return 0
  fi

  local from_meta=""
  from_meta="$("$JQ_BIN" -Rsc '
    "<!-- codex-review-meta:" as $prefix
    | split("\n")
    | map(rtrimstr("\r") | select(startswith($prefix) and endswith(" -->")))
    | last
    | if . == null then ""
      else (ltrimstr($prefix) | rtrimstr(" -->") | (try fromjson catch null))
      end
    | if type != "object" then "__NO_META__"
      elif .verdict != "request_changes" then "[]"
      elif (.blocking_issues | type) == "array" and (.blocking_issues | length) > 0 then
        ([.blocking_issues[]
          | select((.id | type == "string") and (.id | test("\\S")))
          | {id: .id, verification: (.verification // ""), regression_base: (.regression_base // "")}] | tojson)
      else "__LEGACY_META__"
      end
  ' <<<"$review_comment" 2>/dev/null || printf '__NO_META__')"
  # 去除 jq -c 外层 JSON 字符串引号
  from_meta="$("$JQ_BIN" -r '.' <<<"$from_meta" 2>/dev/null || printf '__NO_META__')"

  if [[ "$from_meta" != "__NO_META__" && "$from_meta" != "__LEGACY_META__" ]]; then
    printf '%s' "$from_meta"
    return 0
  fi

  # 兼容旧版未在 meta 中内嵌 blocking_issues 的 request_changes 评审评论
  if [[ "$from_meta" == "__NO_META__" && "$review_comment" != *'`request_changes`'* ]]; then
    printf '[]'
    return 0
  fi

  local in_blockers=0 cur_id="" cur_ver="" line="" clean_line="" items_jsonl=""
  local re_blocker='^-[[:space:]]+\*\*\[(critical|major)\]\*\*[[:space:]]+`([a-z0-9][a-z0-9-]*)`'
  local re_verif='^[[:space:]]*-[[:space:]]*关闭条件[。：:][[:space:]]*(.*)$'
  while IFS= read -r line || [[ -n "$line" ]]; do
    clean_line="${line%$'\r'}"
    if [[ "$clean_line" == "#### 阻塞问题"* ]]; then
      in_blockers=1
      continue
    fi
    if (( in_blockers == 1 )); then
      if [[ "$clean_line" == "#### "* || "$clean_line" == "<details>"* || "$clean_line" == "<!-- codex-review-meta:"* ]]; then
        break
      fi
      if [[ "$clean_line" =~ $re_blocker ]]; then
        if [[ -n "$cur_id" ]]; then
          items_jsonl+="$("$JQ_BIN" -nc --arg id "$cur_id" --arg v "$cur_ver" '{id:$id, verification:$v}')"$'\n'
        fi
        cur_id="${BASH_REMATCH[2]}"
        cur_ver=""
      elif [[ -n "$cur_id" && "$clean_line" =~ $re_verif ]]; then
        cur_ver="${BASH_REMATCH[1]}"
      fi
    fi
  done <<<"$review_comment"
  if [[ -n "$cur_id" ]]; then
    items_jsonl+="$("$JQ_BIN" -nc --arg id "$cur_id" --arg v "$cur_ver" '{id:$id, verification:$v}')"$'\n'
  fi

  if [[ -z "$items_jsonl" ]]; then
    printf '[]'
  else
    "$JQ_BIN" -sc 'unique_by(.id)' <<<"$items_jsonl" 2>/dev/null || printf '[]'
  fi
}

# 从最新 E2E 验收评论的 codex-e2e-meta 提取 fail / return_to_dev 需关闭项
extract_e2e_action_items_json() {
  local e2e_comment="${1:-}"
  if [[ -z "$e2e_comment" ]]; then
    printf '[]'
    return 0
  fi
  "$JQ_BIN" -Rsr '
    "<!-- codex-e2e-meta:" as $prefix
    | split("\n")
    | map(rtrimstr("\r") | select(startswith($prefix) and endswith(" -->")))
    | last
    | if . == null then "[]"
      else (ltrimstr($prefix) | rtrimstr(" -->") | (try fromjson catch null))
      | if type != "object" then "[]"
        elif (.verdict != "fail" and .verdict != "return_to_dev") then "[]"
        elif (.action_items | type) == "array" and (.action_items | length) > 0 then
          ([.action_items[]
            | select((.id | type == "string") and (.id | test("\\S")))
            | {id: .id, regression_base: (.regression_base // ""), verification: (if ((.closure_criteria // "") | test("\\S")) then .closure_criteria else (.title // "") end)}]
           | unique_by(.id) | tojson)
        else "[]"
        end
      end
  ' <<<"$e2e_comment" 2>/dev/null || printf '[]'
}

# 确定性校验：返工完成时，每条预期阻塞 ID 都须提供非空的前置覆盖、对应测试与结果
check_blocker_evidence() {
  local result_file="$1"
  local expected_json="$2"
  local events_file="$3"
  local missing_report=""
  missing_report="$("$JQ_BIN" -r --argjson expected "$expected_json" '
    def filled: type == "string" and test("\\S");
    if .status != "completed" then ""
    else
      (.blocker_resolutions // []) as $res
      | ($expected + [$res[] | select(.regression != null) | {id, regression_base:.regression.base}]) as $conditions
      | [$conditions[] | . as $e
          | ([$res[] | select((.id // "") == $e.id)] | first) as $m
          | if $m == null then
              "- `" + $e.id + "`：缺少 blocker_resolutions 对应条目" + (if ($e.verification | filled) then "（关闭条件：" + $e.verification + "）" else "" end)
            else
              ([
                (if ($m.precondition_covered | filled) then empty else "precondition_covered（覆盖的前置状态/边界输入）" end),
                (if ($m.test_or_check | filled) then empty else "test_or_check（对应内部测试或检查）" end),
                (if ($m.result | filled) then empty else "result（执行结果）" end),
                (if ($e.regression_base // "") == "" and $m.regression == null then empty
                 elif ($m.regression | type == "object" and (($e.regression_base // "") == "" or .base == $e.regression_base)
                    and (.base | type == "string" and test("^[0-9a-f]{40}$"))
                    and ([.test_id,.assertion,.old_output,.candidate_output] | all(filled))
                    and (.old_exit | type == "number" and . > 0) and .candidate_exit == 0)
                 then empty else "regression（指定旧版目标断言失败、同一用例在候选通过的输出）" end)
              ]) as $miss
              | if ($miss | length) > 0 then
                  "- `" + $e.id + "`：缺少 " + ($miss | join("、")) + (if ($e.verification | filled) then "（关闭条件：" + $e.verification + "）" else "" end)
                else empty
                end
            end
        ] | unique | join("\n")
    end
  ' "$result_file" 2>/dev/null)" || { printf '无法解析返工证据\n'; return 1; }
  if [[ -n "$missing_report" ]]; then
    printf '%s\n' "$missing_report"
    return 1
  fi
  if "$JQ_BIN" -e '
    .status == "completed" and any(.blocker_resolutions[]?; .regression != null)
  ' "$result_file" >/dev/null; then
    # 逐条读取本次执行的命令事件，只保留尚未匹配的输出摘录。
    missing_report="$("$JQ_BIN" -nr --slurpfile result "$result_file" '
      [$result[0].blocker_resolutions[] | select(.regression != null) |
          {id, test_id:.regression.test_id, side:"旧版", code:.regression.old_exit, output:.regression.old_output},
          {id, test_id:.regression.test_id, side:"候选", code:.regression.candidate_exit, output:.regression.candidate_output}] as $proof
      | reduce (inputs | select(.type == "item.completed" and .item.type == "command_execution") | .item) as $run
          ($proof; map(select(. as $p | ($run.exit_code == $p.code and
            (($run.aggregated_output // "") | contains($p.test_id) and contains($p.output))) | not)))
      | .[] | "- " + .id + "：" + .side + "的用例标识、退出码和输出摘录未在同一执行记录中匹配"
    ' "$events_file")" || { printf '无法核对本轮命令记录\n'; return 1; }
    if [[ -n "$missing_report" ]]; then
      printf '%s\n' "$missing_report"
      return 1
    fi
  fi
  return 0
}

# 确定性校验：改动测试或 qa/ 文件时必须提交四列验证覆盖表；触发规模/QA基建复核信号时必须提交 size_justification
check_verification_and_size_evidence() {
  local result_file="$1"
  local metrics_json="$2"
  local test_budget="${3:-0}"
  local prod_budget="${4:-0}"
  local qa_budget="${5:-0}"

  if [[ -z "$metrics_json" ]]; then
    return 0
  fi

  local triggers=""
  triggers="$(evaluate_size_review_triggers "$JQ_BIN" "$metrics_json" "$test_budget" "$prod_budget" "$qa_budget")"

  local missing_report=""
  missing_report="$("$JQ_BIN" -r \
    --argjson metrics "$metrics_json" \
    --arg triggers "$triggers" '
    def filled: type == "string" and test("\\S");
    if .status != "completed" then ""
    else
      [
        (if ($metrics.test_or_qa_changed == true) then
          (.verification_matrix // []) as $m
          | if ($m | length) == 0 then
              "- 本轮修改或新增了测试/QA 文件（测试 +" + ($metrics.test.added|tostring) + " 行，QA +" + ($metrics.qa.added|tostring) + " 行），但 `verification_matrix` 为空；请逐项填写验证目标、已有入口及断言、覆盖缺口、REUSE/EXTEND/NEW 与必要性说明。"
            else
              ($m | to_entries | map(
                .key as $idx | .value as $v
                | ([
                    (if ($v.target | filled) then empty else "target（验证目标）" end),
                    (if ($v.existing_entry | filled) then empty else "existing_entry（已有入口及断言）" end),
                    (if ($v.gap | filled) then empty else "gap（覆盖缺口）" end),
                    (if ($v.rationale | filled) then empty else "rationale（必要性/漏检说明）" end)
                  ]) as $miss
                | if ($miss | length) > 0 then
                    "- `verification_matrix[" + ($idx|tostring) + "]` 缺少 " + ($miss | join("、"))
                  else empty end
              ) | join("\n"))
              | if length > 0 then . else empty end
            end
        else empty end),
        (if ($triggers | filled) and ((.size_justification // "") | filled | not) then
          "- 本轮改动触发了代码/测试/QA 规模或范围复核信号，但 `size_justification` 为空：\n"
          + ($triggers | split("\n") | map("  - " + .) | join("\n"))
          + "\n  请先核查是否可复用仓库既有模块/去重精简重复逻辑与低价值测试，或收回非必要的通用 QA 运行时改动；若确属必要，请在 `size_justification` 中逐项说明理由。"
        else empty end)
      ] | join("\n")
    end
  ' "$result_file" 2>/dev/null || true)"

  if [[ -n "$missing_report" ]]; then
    printf '%s\n' "$missing_report"
    return 1
  fi
  return 0
}

# 从 Agent 返回的 size_justification 中提取显式预算精简跳过声明：
# 要求存在 `SKIP_BUDGET_SHRINK: <具体依据>`（支持可选方括号/列表前缀及中英文冒号），
# 且依据不少于 12 个非空白字符、整体 size_justification 不少于 24 个非空白字符，防止无依据随手跳过。
extract_budget_shrink_skip_reason() {
  local result_file="$1"
  local reason=""
  reason="$("$JQ_BIN" -r '
    def nonws_len: gsub("\\s+"; "") | length;
    (.size_justification // "") as $raw
    | if ($raw | type) != "string" or ($raw | nonws_len) < 24 then ""
      else
        (
          $raw
          | split("\n")
          | map(
              capture("^\\s*(?:[-*]\\s+)?\\[?\\s*SKIP_BUDGET_SHRINK\\s*[:：]\\s*(?<reason>.+?)\\s*\\]?\\s*$"; "i")?
              | .reason
            )
          | map(select(type == "string" and (nonws_len >= 12)))
          | first // ""
        )
      end
  ' "$result_file" 2>/dev/null || true)"
  if [[ -n "$reason" ]]; then
    printf '%s\n' "$reason"
    return 0
  fi
  return 1
}

# 宿主机确定性软自查门禁：当完成态改动超出 Issue 参考预算（prod/test/qa）或未写 QA 预算时超出 QA 默认复核阈值，
# 触发一次同会话去重/复用自查（不强制砍到阈值以下，重点消除重复样板与平行实现）。
should_trigger_shrink_pass() {
  local result_file="$1"
  local metrics_json="$2"
  local test_budget="${3:-0}"
  local prod_budget="${4:-0}"
  local qa_budget="${5:-0}"
  local qa_limit="${QA_SIZE_REVIEW_THRESHOLD:-150}"

  [[ -n "$metrics_json" ]] || return 1
  [[ "$test_budget" =~ ^[0-9]+$ ]] || test_budget=0
  [[ "$prod_budget" =~ ^[0-9]+$ ]] || prod_budget=0
  [[ "$qa_budget" =~ ^[0-9]+$ ]] || qa_budget=0
  [[ "$qa_limit" =~ ^[0-9]+$ ]] || qa_limit=150

  local status=""
  status="$("$JQ_BIN" -r '.status // ""' "$result_file" 2>/dev/null || true)"
  [[ "$status" == "completed" ]] || return 1

  "$JQ_BIN" -e \
    --argjson prod_budget "$prod_budget" \
    --argjson test_budget "$test_budget" \
    --argjson qa_budget "$qa_budget" \
    --argjson qa_limit "$qa_limit" '
    def qa_effective: (if .prod.added == 0 then (.qa.added - (.qa_test.added // 0)) else .qa.added end);
    ($prod_budget > 0 and (.prod.added > $prod_budget))
    or ($test_budget > 0 and (.test.added > $test_budget) and ((.test.added + .qa.added) > .prod.added))
    or ($qa_budget > 0 and (qa_effective > $qa_budget))
    or ($qa_budget == 0 and (qa_effective > $qa_limit))
  ' <<<"$metrics_json" >/dev/null 2>&1
}

# 从本地最近一次 E2E result-*.json（优先）或远端 E2E 评论 Markdown 中提取上轮已通过的子场景列表（JSON 数组）
extract_e2e_passed_scenarios_json() {
  local pr_num="${1:-}"
  local e2e_comment="${2:-}"

  if [[ -n "$pr_num" && -d "${E2E_ROOT}/pr-${pr_num}" ]]; then
    local latest_rf="" _rf=""
    for _rf in "${E2E_ROOT}/pr-${pr_num}"/result-*.json; do
      [[ -s "$_rf" ]] && latest_rf="$_rf"
    done
    if [[ -n "$latest_rf" ]]; then
      local from_json=""
      if from_json="$("$JQ_BIN" -c '
        if type == "object" and (.verdict // "") != "pass" then
          [(.scenarios // [])[] | select(.status == "passed") | {id: (.id // ""), name: (.name // ""), details: ((.details // "")[0:180])}]
        else
          []
        end
      ' "$latest_rf" 2>/dev/null)"; then
        printf '%s' "$from_json"
        return 0
      fi
    fi
  fi

  if [[ -z "$e2e_comment" || "$e2e_comment" == *'`pass` ->'* ]]; then
    printf '[]'
    return 0
  fi

  local in_table=0 line="" clean_line="" items_jsonl=""
  while IFS= read -r line || [[ -n "$line" ]]; do
    clean_line="${line%$'\r'}"
    if [[ "$clean_line" == "#### 端到端场景结果"* ]]; then
      in_table=1
      continue
    fi
    if (( in_table == 1 )); then
      if [[ "$clean_line" == "#### "* || "$clean_line" == "<!-- "* ]]; then
        break
      fi
      if [[ "$clean_line" =~ ^\|[[:space:]]*([^|]+)[[:space:]]*\|[[:space:]]*\`passed\`[[:space:]]*\|[[:space:]]*([^|]*)\| ]]; then
        local s_name="${BASH_REMATCH[1]}" s_det="${BASH_REMATCH[2]}"
        s_name="${s_name#"${s_name%%[![:space:]]*}"}"
        s_name="${s_name%"${s_name##*[![:space:]]}"}"
        s_det="${s_det#"${s_det%%[![:space:]]*}"}"
        s_det="${s_det%"${s_det##*[![:space:]]}"}"
        [[ -n "$s_name" ]] && items_jsonl+="$("$JQ_BIN" -nc --arg name "$s_name" --arg details "${s_det:0:180}" '{id:"", name:$name, details:$details}')"$'\n'
      fi
    fi
  done <<<"$e2e_comment"

  if [[ -z "$items_jsonl" ]]; then
    printf '[]'
  else
    "$JQ_BIN" -sc '.' <<<"$items_jsonl" 2>/dev/null || printf '[]'
  fi
}

# 确定性校验：E2E 返工且上轮存在已通过子场景时，若本轮改动了 qa/ 文件，必须提交 e2e_regression_guard 说明未收紧公共前置门禁破坏已通过路径
check_e2e_regression_guard() {
  local result_file="$1"
  local metrics_json="$2"
  local passed_scenarios_json="$3"

  if [[ -z "$metrics_json" || -z "$passed_scenarios_json" || "$passed_scenarios_json" == "[]" ]]; then
    return 0
  fi

  local missing_report=""
  missing_report="$("$JQ_BIN" -r \
    --argjson metrics "$metrics_json" \
    --argjson passed "$passed_scenarios_json" '
    def filled: type == "string" and test("\\S");
    if .status != "completed" then ""
    elif (($metrics.qa.added // 0) + ($metrics.qa.deleted // 0)) > 0 and (($passed | length) > 0) and ((.e2e_regression_guard // "") | filled | not) then
      "- 本轮为 E2E 返工且改动了 `qa/` 文件（+" + (($metrics.qa.added // 0)|tostring) + "/-" + (($metrics.qa.deleted // 0)|tostring) + " 行），但 `e2e_regression_guard` 为空；上轮已通过子场景："
      + ([$passed[] | (if (.id | filled) then .id + " " else "" end) + .name] | join("、"))
      + "。请核查本次改动未收紧所有子场景/故障清理模式的公共前置 gate（如登录前窗口前台锁），并在 `e2e_regression_guard` 中写明保护方式与本地验证结果。"
    else ""
    end
  ' "$result_file" 2>/dev/null || true)"

  if [[ -n "$missing_report" ]]; then
    printf '%s\n' "$missing_report"
    return 1
  fi
  return 0
}

parse_reset_wait_seconds() {
  local raw="" dur="" h=0 m=0 s=0 total=0

  # 1. 紧凑时长格式，如 "resets in 1h2m3s" / "try again in 15m30s" / "retry after 45s"
  raw="$("$GREP_BIN" -hoiE '(resets in|try again in|retry in|retry after)[[:space:]]+[0-9]+[hms]([0-9]+[ms])*' "$@" 2>/dev/null \
    | "$GREP_BIN" -m 1 -oiE '[0-9]+[hms]([0-9]+[ms])*$' || true)"
  if [[ -n "$raw" ]]; then
    dur="$raw"
    if [[ "$dur" =~ ([0-9]+)[hH] ]]; then h=$((10#${BASH_REMATCH[1]})); fi
    if [[ "$dur" =~ ([0-9]+)[mM] ]]; then m=$((10#${BASH_REMATCH[1]})); fi
    if [[ "$dur" =~ ([0-9]+)[sS] ]]; then s=$((10#${BASH_REMATCH[1]})); fi
    total=$(( h * 3600 + m * 60 + s ))
    (( total > 0 )) && { printf '%s' "$total"; return 0; }
  fi

  # 2. 英文完整单位格式，如 "try again in 2 hours 15 minutes" / "try again in 5 minutes" / "try again in 1.5 seconds"
  raw="$("$GREP_BIN" -hoiE '(resets in|try again in|retry in|retry after)[[:space:]]+([0-9]+(\.[0-9]+)?[[:space:]]*(hours?|hrs?|minutes?|mins?|seconds?|secs?)([[:space:]]*(and|,)?[[:space:]]*)?)+' "$@" 2>/dev/null \
    | "$GREP_BIN" -m 1 -oiE '[0-9]+.*$' || true)"
  if [[ -n "$raw" ]]; then
    h=0; m=0; s=0
    local num="" frac="" unit="" token=""
    while IFS= read -r token; do
      [[ -z "$token" ]] && continue
      if [[ "$token" =~ ^([0-9]+)(\.([0-9]+))?[[:space:]]*([a-zA-Z]+)$ ]]; then
        num=$((10#${BASH_REMATCH[1]}))
        frac="${BASH_REMATCH[3]}"
        unit="${BASH_REMATCH[4],,}"
        case "$unit" in
          h|hr|hrs|hour|hours) h=$((h + num)) ;;
          m|min|mins|minute|minutes) m=$((m + num)) ;;
          s|sec|secs|second|seconds)
            s=$((s + num))
            [[ -n "$frac" && "$frac" =~ [1-9] ]] && s=$((s + 1))
            ;;
        esac
      fi
    done < <("$GREP_BIN" -oiE '[0-9]+(\.[0-9]+)?[[:space:]]*(hours?|hrs?|minutes?|mins?|seconds?|secs?)' <<<"$raw" || true)
    total=$(( h * 3600 + m * 60 + s ))
    (( total > 0 )) && { printf '%s' "$total"; return 0; }
  fi

  # 3. 数值型 Retry-After / retry_after / retry_after_seconds（秒）
  raw="$("$GREP_BIN" -hoiE '("?retry[_-]after(_seconds)?"?[[:space:]]*[:=][[:space:]]*[0-9]+)' "$@" 2>/dev/null \
    | "$GREP_BIN" -m 1 -oE '[0-9]+$' || true)"
  if [[ "$raw" =~ ^[0-9]+$ ]] && (( 10#$raw > 0 )); then
    printf '%s' "$((10#$raw))"
    return 0
  fi

  # 4. ISO-8601 重置时间戳，如 "resets at 2026-11-26T18:00:00Z" / "reset_at": "2026-11-26T18:00:00+08:00"
  raw="$("$GREP_BIN" -hoiE '(resets at|reset[_-]at"?[[:space:]]*[:=][[:space:]]*"?)[[:space:]]*[0-9]{4}-[0-9]{2}-[0-9]{2}[T ][0-9]{2}:[0-9]{2}:[0-9]{2}(Z|[+-][0-9]{2}:?[0-9]{2})?' "$@" 2>/dev/null \
    | "$GREP_BIN" -m 1 -oE '[0-9]{4}-[0-9]{2}-[0-9]{2}[T ][0-9]{2}:[0-9]{2}:[0-9]{2}(Z|[+-][0-9]{2}:?[0-9]{2})?$' || true)"
  if [[ -n "$raw" ]]; then
    local target_epoch="" now_epoch=""
    target_epoch="$("$DATE_BIN" -d "$raw" '+%s' 2>/dev/null || true)"
    now_epoch="$("$DATE_BIN" '+%s')"
    if [[ "$target_epoch" =~ ^[0-9]+$ ]] && (( target_epoch > now_epoch )); then
      printf '%s' "$(( target_epoch - now_epoch ))"
      return 0
    fi
  fi

  return 1
}

format_resume_command() {
  local args=""
  printf -v args '%q ' "${dev_command[@]}" "${RESUME_ARGS[@]}"
  printf 'cd %q && %s%q' "$1" "$args" "$2"
}

write_session_meta() {
  local meta_file="$1"
  local issue_num="$2"
  local title="$3"
  local url="$4"
  local issue_state="$5"
  local labels="$6"
  local branch="$7"
  local wt_dir="$8"
  local session_id="$9"
  local pr_url="${10}"
  local run_status="${11}"
  local updated_at="${12}"

  local transcript_hint=""
  local resume_cmd=""
  if [[ -n "$session_id" ]]; then
    if [[ "$DEV_ENGINE" == "agy" ]]; then
      transcript_hint="${agy_gemini_dir}/antigravity-cli/brain/${session_id}/.system_generated/logs/transcript.jsonl"
    fi
    resume_cmd="$(format_resume_command "$wt_dir" "$session_id")"
  fi

  "$JQ_BIN" -n \
    --argjson number "$issue_num" \
    --arg title "$title" \
    --arg url "$url" \
    --arg state "$issue_state" \
    --arg labels "$labels" \
    --arg repo_root "$REPO_ROOT" \
    --arg branch "$branch" \
    --arg worktree "$wt_dir" \
    --arg model "$DEV_MODEL" \
    --arg profile_dir "$profile_dir" \
    --arg session_id_field "$SESSION_ID_FIELD" \
    --arg session_id "$session_id" \
    --arg pr_url "$pr_url" \
    --arg transcript_hint "$transcript_hint" \
    --arg resume_command "$resume_cmd" \
    --arg status "$run_status" \
    --arg updated_at "$updated_at" \
    '{
      issue_number: $number,
      title: $title,
      url: $url,
      issue_state: $state,
      labels: $labels,
      repo_root: $repo_root,
      branch: $branch,
      worktree: $worktree,
      model: $model,
      profile_dir: $profile_dir,
      ($session_id_field): $session_id,
      pr_url: $pr_url,
      transcript_hint: $transcript_hint,
      resume_command: $resume_command,
      status: $status,
      updated_at: $updated_at
    }' > "$meta_file"
}

post_status_comment() {
  local kind="$1"
  local target_num="$2"
  local status_label="$3"
  local branch="$4"
  local session_id="$5"
  local pr_url="$6"
  local detail="$7"
  local now_ts
  now_ts="$("$DATE_BIN" --iso-8601=seconds)"

  [[ "$GH_SYNC_ENABLED" == "1" ]] || return 0

  local comment_body
  comment_body="$("$CAT_BIN" <<EOF
### ${DEV_NAME} 自动开发状态

| 字段 | 值 |
| --- | --- |
| 状态 | \`${LABEL_PREFIX}${status_label}\` |
| 分支 | \`${branch}\` |
| PR | ${pr_url:-"(暂未创建)"} |
| 会话 ID | \`${session_id:-"(待生成)"}\` |
| 更新时间 | ${now_ts} |

${detail}
EOF
)"
  printf '%s\n' "$comment_body" | gh_state comment "$kind" "$target_num" - || true
}

count_downstream_inflight_prs() {
  local -a labels=(
    "${LABEL_PREFIX}in-review"
    "${LABEL_PREFIX}approved"
    "${LABEL_PREFIX}e2e-passed"
    "${LABEL_PREFIX}e2e-skipped"
  )
  local -a parts=()
  local lbl="" part=""
  for lbl in "${labels[@]}"; do
    if ! part="$(gh_state list-prs open "$lbl" 50 2>/dev/null)" \
      || ! "$JQ_BIN" -e 'type == "array"' >/dev/null 2>&1 <<<"$part"; then
      printf -- '-1'
      return 0
    fi
    parts+=("$part")
  done
  printf '%s\n' "${parts[@]}" | "$JQ_BIN" -sr 'add | unique_by(.number) | length' 2>/dev/null || printf -- '-1'
}

consecutive_poll_errors=0
idle_announced=0
quota_wait_announced=0
backpressure_announced=0
ACTIVITY_LOG="${STATE_ROOT}/activity.log"
QUOTA_COOLDOWN_FILE="${STATE_ROOT}/quota_reset_until.${DEV_ENGINE}"
(( ONCE == 0 )) && auto_reload_init "$SCRIPT_DIR"

while true; do
  release_issue_lock
  (( ONCE == 0 )) && auto_reload_check_and_exec "lib/issue-loop.sh" "${AUTO_RELOAD_ORIG_ARGS[@]}"

  # 若启动时初始化标签失败，在网络恢复后补初始化一次
  if [[ "$GH_SYNC_ENABLED" == "1" && "$INIT_LABELS" == "1" && "$LABELS_READY" == "0" ]]; then
    if gh_state init-labels; then
      LABELS_READY=1
    fi
  fi

  # 若处于持久化全局 429 配额冷却期内（本地或同账号跨项目共享），暂停认领任何 Issue，到期后自动恢复队列续接
  _had_quota_file=0
  [[ -s "$QUOTA_COOLDOWN_FILE" ]] && _had_quota_file=1
  reset_epoch="$(global_quota_get_reset_epoch "$DEV_ENGINE" "$profile_dir" "$QUOTA_COOLDOWN_FILE")"
  if [[ "$reset_epoch" =~ ^[0-9]+$ ]] && (( reset_epoch > 0 )); then
    now_epoch="$("$DATE_BIN" '+%s')"
    remain=$(( reset_epoch - now_epoch ))
    (( remain < 1 )) && remain=1
    reset_human="$("$DATE_BIN" -d "@${reset_epoch}" '+%F %T' 2>/dev/null || printf '%s' "$reset_epoch")"
    if (( quota_wait_announced == 0 )); then
      printf '[%s] 空闲等待中（全局配额冷却至 %s，剩余 %ss）：到期后将自动恢复认领与续接...\n' \
        "$("$DATE_BIN" '+%F %T')" "$reset_human" "$remain"
      quota_wait_announced=1
    fi
    idle_announced=0
    chunk=$(( remain < POLL_INTERVAL ? remain : POLL_INTERVAL ))
    (( chunk < 1 )) && chunk=1
    loop_finish_or_sleep "$chunk" "$ONCE_IDLE_EXIT_CODE"
    continue
  elif (( _had_quota_file == 1 || quota_wait_announced == 1 )); then
    global_quota_clear "$DEV_ENGINE" "$profile_dir" "$QUOTA_COOLDOWN_FILE"
    printf '[%s] 全局配额冷却已到期，恢复自动认领与续接队列...\n' "$("$DATE_BIN" '+%F %T')"
    quota_wait_announced=0
    idle_announced=0
  fi

  # 在短临界区 claim.lock 内串行拉取队列并抢占单 Issue 锁（issue-<N>.lock），保证多 worker 并发不重抢同一单
  next_issue_json=""
  picked_from_changes_requested=0
  poll_failed=0
  backpressure_paused=0
  inflight_pr_count=0

  exec {claim_lock_fd}>"$CLAIM_LOCK"
  "$FLOCK_BIN" -x "$claim_lock_fd"

  if [[ "$GH_SYNC_ENABLED" == "1" && "$HANDLE_CHANGES_REQUESTED" == "1" ]]; then
    cr_json=""
    if cr_json="$(gh_state list-issues "$ISSUE_STATE" "${LABEL_PREFIX}changes-requested" "$ISSUE_LIMIT")" \
      && "$JQ_BIN" -e 'type == "array"' >/dev/null 2>&1 <<<"$cr_json"; then
      while IFS= read -r row; do
        [[ -z "$row" ]] && continue
        num="$("$JQ_BIN" -r '.number' <<<"$row")"
        exec {issue_lock_fd}>"${ISSUE_LOCKS_DIR}/issue-${num}.lock"
        if "$FLOCK_BIN" -n "$issue_lock_fd"; then
          next_issue_json="$row"
          picked_from_changes_requested=1
          break
        fi
        release_issue_lock
      done < <("$JQ_BIN" -c 'sort_by(-(.priority // 0), .number) | .[]' <<<"$cr_json")
    else
      poll_failed=1
    fi
  fi

  if (( poll_failed == 0 )) && [[ -z "$next_issue_json" ]]; then
    if (( MAX_INFLIGHT_PRS > 0 )) && [[ "$GH_SYNC_ENABLED" == "1" ]]; then
      inflight_pr_count="$(count_downstream_inflight_prs)"
      if [[ "$inflight_pr_count" =~ ^[0-9]+$ ]] && (( inflight_pr_count >= MAX_INFLIGHT_PRS )); then
        backpressure_paused=1
      fi
    fi

    if (( backpressure_paused == 0 )); then
      issues_json="[]"
      if [[ "$FILTER_LABEL" == *","* ]]; then
        _merged_parts=()
        IFS=',' read -r -a _filter_labels <<<"$FILTER_LABEL"
        for _flbl in "${_filter_labels[@]}"; do
          _flbl="${_flbl#"${_flbl%%[![:space:]]*}"}"
          _flbl="${_flbl%"${_flbl##*[![:space:]]}"}"
          [[ -z "$_flbl" ]] && continue
          _part_json=""
          if ! _part_json="$(gh_state list-issues "$ISSUE_STATE" "$_flbl" "$ISSUE_LIMIT")" \
            || ! "$JQ_BIN" -e 'type == "array"' >/dev/null 2>&1 <<<"$_part_json"; then
            poll_failed=1
            break
          fi
          _merged_parts+=("$_part_json")
        done
        if (( poll_failed == 0 )); then
          if (( ${#_merged_parts[@]} == 0 )); then
            issues_json="[]"
          else
            issues_json="$(printf '%s\n' "${_merged_parts[@]}" | "$JQ_BIN" -s 'add | unique_by(.number) | sort_by(-(.priority // 0), .number)')"
          fi
        fi
      elif ! issues_json="$(gh_state list-issues "$ISSUE_STATE" "$FILTER_LABEL" "$ISSUE_LIMIT")" \
        || ! "$JQ_BIN" -e 'type == "array"' >/dev/null 2>&1 <<<"$issues_json"; then
        poll_failed=1
      fi

      if (( poll_failed == 0 )); then
        while IFS= read -r row; do
          [[ -z "$row" ]] && continue
          num="$("$JQ_BIN" -r '.number' <<<"$row")"
          if (( USE_LOCAL_DEDUP == 0 )) || ! "$GREP_BIN" -qx "$num" "$STATE_FILE"; then
            exec {issue_lock_fd}>"${ISSUE_LOCKS_DIR}/issue-${num}.lock"
            if "$FLOCK_BIN" -n "$issue_lock_fd"; then
              next_issue_json="$row"
              break
            fi
            release_issue_lock
          fi
        done < <("$JQ_BIN" -c 'sort_by(-(.priority // 0), .number) | .[]' <<<"$issues_json")
      fi
    fi
  fi

  exec {claim_lock_fd}>&-

  if (( poll_failed == 1 )); then
    release_issue_lock
    consecutive_poll_errors=$((consecutive_poll_errors + 1))
    wait_sec="$(calc_backoff "$consecutive_poll_errors")"
    printf '[%s] 警告：拉取 issue 列表失败（连续第 %d 次），%ss 后重试...\n' \
      "$("$DATE_BIN" '+%F %T')" "$consecutive_poll_errors" "$wait_sec" >&2
    loop_finish_or_sleep "$wait_sec" "$ONCE_IDLE_EXIT_CODE"
    continue
  fi
  consecutive_poll_errors=0

  if [[ -z "$next_issue_json" ]]; then
    release_issue_lock
    if (( backpressure_paused == 1 )); then
      if (( backpressure_announced == 0 )); then
        printf '[%s] 空闲等待中（下游背压：在途 PR %d >= 上限 %d，暂缓认领新 todo，仅优先响应 changes-requested）...\n' \
          "$("$DATE_BIN" '+%F %T')" "$inflight_pr_count" "$MAX_INFLIGHT_PRS"
        backpressure_announced=1
      fi
      idle_announced=0
    else
      backpressure_announced=0
      if (( idle_announced == 0 )); then
        printf '[%s] 空闲等待中：暂无待处理 issue（每 %ss 后台轮询一次）...\n' "$("$DATE_BIN" '+%F %T')" "$POLL_INTERVAL"
        idle_announced=1
      fi
    fi
    loop_finish_or_sleep "$POLL_INTERVAL" "$ONCE_IDLE_EXIT_CODE"
    continue
  fi
  idle_announced=0
  backpressure_announced=0
  task_start_sec=$SECONDS

  # 提取 issue 字段
  number="$("$JQ_BIN" -r '.number' <<<"$next_issue_json")"
  state="$("$JQ_BIN" -r '.state' <<<"$next_issue_json")"
  title="$("$JQ_BIN" -r '.title' <<<"$next_issue_json")"
  url="$("$JQ_BIN" -r '.url' <<<"$next_issue_json")"
  labels="$("$JQ_BIN" -r '([.labels[].name] | join(", ")) // "(none)"' <<<"$next_issue_json")"
  body="$("$JQ_BIN" -r '.body // "(empty)"' <<<"$next_issue_json")"

  wt_dir_expected="${WORKTREE_ROOT}/issue-${number}"
  session_dir="${SESSIONS_ROOT}/issue-${number}"
  "$MKDIR_BIN" -p "$session_dir"

  run_ts="$("$DATE_BIN" '+%Y%m%d-%H%M%S')"
  iso_now="$("$DATE_BIN" --iso-8601=seconds)"
  branch_name_file="${session_dir}/branch_name"
  branch="$(resolve_existing_issue_branch "$number" "$session_dir" "$wt_dir_expected")"
  if [[ -z "$branch" ]]; then
    branch="_gongcao-wip/work-${run_ts}-w${DEV_WORKER_SLOT}"
    _wip_suffix=1
    while "$GIT_BIN" -C "$REPO_ROOT" show-ref --verify --quiet "refs/heads/${branch}"; do
      _wip_suffix=$((_wip_suffix + 1))
      branch="_gongcao-wip/work-${run_ts}-w${DEV_WORKER_SLOT}-${_wip_suffix}"
    done
  fi

  prompt_file="${session_dir}/prompt.md"
  run_prompt_file="${session_dir}/prompt-${run_ts}.md"
  summary_file="${session_dir}/summary.md"
  blocked_file="${session_dir}/blocked.md"
  commit_msg_file="${session_dir}/commit-message.txt"
  pr_body_file="${session_dir}/pr-body.md"
  meta_file="${session_dir}/meta.json"
  session_id_file="${session_dir}/${SESSION_ID_FILE}"

  # 检测上一轮是否处于 blocked 状态：解除 blocked 后清空旧会话 ID，避免过期阻塞记忆导致 agent 重复自阻塞
  prev_session_was_blocked=0
  if [[ -s "$blocked_file" ]] && "$GREP_BIN" -q '[^[:space:]]' "$blocked_file"; then
    prev_session_was_blocked=1
  elif [[ -s "$meta_file" ]] && "$JQ_BIN" -e '.status == "blocked"' "$meta_file" >/dev/null 2>&1; then
    prev_session_was_blocked=1
  fi

  # 在清空本轮缓存前保存上一轮开发摘要（UTF-8 安全截断），供大日志重置开新会话时注入精简交接上下文
  prev_summary_snippet=""
  if [[ -s "$summary_file" ]]; then
    prev_summary_snippet="$("$JQ_BIN" -Rs 'if length > 2200 then .[0:2200] + "\n...（已截断）" else . end' "$summary_file" 2>/dev/null || true)"
  fi

  # 清空上一轮的缓存，避免误复用旧状态
  : > "$summary_file"
  : > "$blocked_file"
  : > "$commit_msg_file"
  if [[ "$DEV_ENGINE" == "codex" ]]; then
    log_prefix="${session_dir}/codex-"
    codex_schema_file="${session_dir}/codex-result-schema.json"
    write_codex_schema > "$codex_schema_file"
  else
    log_prefix="${session_dir}/"
    # agy 将结果写到 /tmp，使其始终位于 worktree 之外。
    summary_tmp="/tmp/agy-summary-${REPO_SLUG}-${number}-${run_ts}.md"
    blocked_tmp="/tmp/agy-blocked-${REPO_SLUG}-${number}-${run_ts}.md"
    commit_msg_tmp="/tmp/agy-commit-msg-${REPO_SLUG}-${number}-${run_ts}.txt"
    branch_name_tmp="/tmp/agy-branch-name-${REPO_SLUG}-${number}-${run_ts}.txt"
    : > "$summary_tmp"
    : > "$blocked_tmp"
    : > "$commit_msg_tmp"
    : > "$branch_name_tmp"
  fi
  events_file="${log_prefix}events.jsonl"

  base_ref="$(resolve_base_ref)"
  pr_base_branch="$(strip_origin_prefix "$base_ref")"
  if is_sqlite_task_backend && [[ -x "${SCRIPT_DIR}/task.sh" ]]; then
    _task_base_branch=""
    _task_base_sha=""
    _task_row_json="$(GONGCAO_HOME="$GONGCAO_HOME" STATE_ROOT="$STATE_ROOT" TASK_ROLE="host" \
      "${SCRIPT_DIR}/task.sh" get "$number" 2>/dev/null || true)"
    if [[ -n "$_task_row_json" ]]; then
      _task_base_branch="$("$JQ_BIN" -r '.base_branch // ""' <<<"$_task_row_json" 2>/dev/null || true)"
    fi
    _task_base_sha="$(GONGCAO_HOME="$GONGCAO_HOME" STATE_ROOT="$STATE_ROOT" TASK_ROLE="host" \
      "${SCRIPT_DIR}/task.sh" anchor get "$number" base_sha 2>/dev/null || true)"

    if [[ -n "$_task_base_branch" ]]; then
      pr_base_branch="$_task_base_branch"
    fi
    if ! task_uses_remote_git "$number" && [[ -n "$_task_base_sha" ]] \
      && "$GIT_BIN" -C "$REPO_ROOT" rev-parse --verify --quiet "${_task_base_sha}^{commit}" >/dev/null 2>&1; then
      base_ref="$_task_base_sha"
    elif [[ -n "$_task_base_branch" ]]; then
      if task_uses_remote_git "$number" \
        && "$GIT_BIN" -C "$REPO_ROOT" rev-parse --verify --quiet "refs/remotes/origin/${_task_base_branch}^{commit}" >/dev/null 2>&1; then
        base_ref="origin/${_task_base_branch}"
      elif "$GIT_BIN" -C "$REPO_ROOT" rev-parse --verify --quiet "refs/heads/${_task_base_branch}^{commit}" >/dev/null 2>&1; then
        base_ref="$_task_base_branch"
      fi
    elif [[ -n "$_task_base_sha" ]] \
      && "$GIT_BIN" -C "$REPO_ROOT" rev-parse --verify --quiet "${_task_base_sha}^{commit}" >/dev/null 2>&1; then
      base_ref="$_task_base_sha"
    fi
  fi

  printf '[%s] 准备 Issue #%s 的独立 worktree (base=%s, branch=%s)...\n' "$("$DATE_BIN" '+%F %T')" "$number" "$base_ref" "$branch"
  wt_prep_fail_file="${session_dir}/worktree-prep-failures.txt"
  wt_prep_err_file="${session_dir}/worktree-prep-err-${run_ts}.log"
  if ! wt_dir="$(ensure_worktree "$number" "$branch" "$base_ref" "$wt_prep_err_file")"; then
    wt_fail_cnt=0
    if [[ -s "$wt_prep_fail_file" ]]; then
      IFS= read -r _raw_wt_fail < "$wt_prep_fail_file" || true
      [[ "$_raw_wt_fail" =~ ^[0-9]+$ ]] && wt_fail_cnt="$_raw_wt_fail"
    fi
    wt_fail_cnt=$((wt_fail_cnt + 1))
    printf '%d\n' "$wt_fail_cnt" > "$wt_prep_fail_file"
    wt_err_diag=""
    if [[ -s "$wt_prep_err_file" ]]; then
      wt_err_diag="$("$HEAD_BIN" -c 1000 "$wt_prep_err_file" 2>/dev/null || true)"
    fi
    max_wt_retries=3
    [[ "$MAX_WORKTREE_RETRIES" =~ ^[0-9]+$ ]] && (( MAX_WORKTREE_RETRIES > 0 )) && max_wt_retries="$MAX_WORKTREE_RETRIES"
    if (( wt_fail_cnt >= max_wt_retries )); then
      wt_block_msg="宿主机连续 ${wt_fail_cnt} 次准备独立 worktree 失败（branch=\`${branch}\`），已暂停自动开发以避免无限空转："
      if [[ -n "$wt_err_diag" ]]; then
        wt_block_msg+=$'\n\n'"\`\`\`text"$'\n'"${wt_err_diag}"$'\n'"\`\`\`"
      fi
      printf '%s\n' "$wt_block_msg" > "$blocked_file"
      printf '[%s] 错误：Issue #%s 连续 %d/%d 次准备 worktree 失败，自动切为 %sblocked。\n' \
        "$("$DATE_BIN" '+%F %T')" "$number" "$wt_fail_cnt" "$max_wt_retries" "$LABEL_PREFIX" >&2
      existing_pr_url=""
      if [[ "$GH_SYNC_ENABLED" == "1" ]]; then
        existing_pr_lookup="$(gh_state find-pr "$branch" 2>/dev/null || true)"
        existing_pr_num="${existing_pr_lookup%%$'\t'*}"
        existing_pr_url="${existing_pr_lookup#*$'\t'}"
        post_status_comment issue "$number" "blocked" "$branch" "" "$existing_pr_url" "$wt_block_msg"
        gh_state set-state issue "$number" blocked || true
        if [[ -n "$existing_pr_num" ]]; then
          post_status_comment pr "$existing_pr_num" "blocked" "$branch" "" "$existing_pr_url" "$wt_block_msg"
          gh_state set-state pr "$existing_pr_num" blocked || true
        fi
      fi
      finish_iso="$("$DATE_BIN" --iso-8601=seconds)"
      write_session_meta "$meta_file" "$number" "$title" "$url" "$state" "$labels" \
        "$branch" "$wt_dir_expected" "" "${existing_pr_url:-}" "blocked" "$finish_iso"
      printf '[%s] [%s-dev] Issue #%s -> %sblocked (%ds) %s\n' \
        "$("$DATE_BIN" '+%F %T')" "$DEV_ENGINE" "$number" "$LABEL_PREFIX" "$((SECONDS - task_start_sec))" "${existing_pr_url:-$branch}" >> "$ACTIVITY_LOG"
      "$RM_BIN" -f -- "$wt_prep_fail_file" 2>/dev/null || true
      release_issue_lock
      loop_finish_or_sleep 5 0
      continue
    fi
    release_issue_lock
    printf '[%s] 警告：为 Issue #%s 准备 worktree 失败（第 %d/%d 次），%ss 后重试...\n' \
      "$("$DATE_BIN" '+%F %T')" "$number" "$wt_fail_cnt" "$max_wt_retries" "$POLL_INTERVAL" >&2
    loop_finish_or_sleep "$POLL_INTERVAL" "$ONCE_IDLE_EXIT_CODE"
    continue
  fi
  "$RM_BIN" -f -- "$wt_prep_fail_file" "$wt_prep_err_file" 2>/dev/null || true
  if ! is_placeholder_or_legacy_branch "$branch"; then
    printf '%s\n' "$branch" > "$branch_name_file"
  fi

  # 复用已有开发 worktree 时先与远端同名分支按 2x2 拓扑对账（自动快进/merge/force-push移植，冲突留给本轮 Dev）
  wt_sync_diag_file="${session_dir}/worktree-sync-diag-${run_ts}.txt"
  conflict_list_file="${session_dir}/merge-conflicts-${run_ts}.txt"
  remote_sync_note_file="${session_dir}/remote-sync-note-${run_ts}.txt"
  : > "$conflict_list_file"
  : > "$remote_sync_note_file"
  acceptance_dir="$E2E_ROOT/issue-$number"
  _ib_hash="$(printf '%s' "$body" | "$SHA256SUM_BIN")"
  issue_body_sha="${_ib_hash%% *}"
  issue_body_sha="${issue_body_sha:0:16}"
  repair_planning=0
  if [[ -s "$acceptance_dir/repair.json" && ! -s "$acceptance_dir/repair-budget.json" && ! -s "$acceptance_dir/repair-budget.txt" ]]; then
    repair_planning=1
  fi
  budget_body="$(resolve_effective_budget_body "$JQ_BIN" "$acceptance_dir" "$body")"
  issue_test_budget="$(parse_issue_test_budget "$budget_body" missing)"
  issue_prod_budget="$(parse_issue_prod_budget "$budget_body" missing)"
  issue_qa_budget="$(parse_issue_qa_budget "$budget_body" missing)"
  preflight_error="$(issue_budget_error "$budget_body" "$issue_prod_budget" "$issue_test_budget" "$issue_qa_budget")"
  zero_acceptance=0
  if [[ "$issue_prod_budget $issue_test_budget $issue_qa_budget" == "0 0 0" ]] &&
     { [[ ! -s "$acceptance_dir/repair.json" && "$body" == *"<!-- acceptance-only -->"* ]] || (( repair_planning )); }; then
    preflight_error=""
    zero_acceptance=1
  fi
  if [[ -z "$preflight_error" ]] && ! sync_worktree_with_remote "$wt_dir" "$branch" "$session_dir" "$number" "$run_ts" "$wt_sync_diag_file" "$conflict_list_file" "$remote_sync_note_file"; then
    wt_sync_reason="$("$CAT_BIN" "$wt_sync_diag_file" 2>/dev/null || printf '工作树与远端提交不一致')"
    preflight_error="宿主机工作树与候选提交对账失败，已保留本地现场并暂停自动开发："$'\n\n'"- ${wt_sync_reason}"
  fi
  if [[ -n "$preflight_error" ]]; then
    printf '%s\n' "$preflight_error" > "$blocked_file"
    printf '[%s] Issue #%s 开发前检查阻塞：%s\n' "$("$DATE_BIN" '+%F %T')" "$number" "$preflight_error" >&2
    existing_pr_url=""
    if [[ "$GH_SYNC_ENABLED" == "1" ]]; then
      existing_pr_lookup="$(gh_state find-pr "$branch" 2>/dev/null || true)"
      existing_pr_num="${existing_pr_lookup%%$'\t'*}"
      existing_pr_url="${existing_pr_lookup#*$'\t'}"
      post_status_comment issue "$number" "blocked" "$branch" "" "$existing_pr_url" \
        "$preflight_error"
      gh_state set-state issue "$number" blocked || true
      if [[ -n "$existing_pr_num" ]]; then
        post_status_comment pr "$existing_pr_num" "blocked" "$branch" "" "$existing_pr_url" \
          "$preflight_error"
        gh_state set-state pr "$existing_pr_num" blocked || true
      fi
    fi
    finish_iso="$("$DATE_BIN" --iso-8601=seconds)"
    write_session_meta "$meta_file" "$number" "$title" "$url" "$state" "$labels" \
      "$branch" "$wt_dir" "" "${existing_pr_url:-}" "blocked" "$finish_iso"
    printf '[%s] [%s-dev] Issue #%s -> %sblocked (%ds) %s\n' \
      "$("$DATE_BIN" '+%F %T')" "$DEV_ENGINE" "$number" "$LABEL_PREFIX" "$((SECONDS - task_start_sec))" "${existing_pr_url:-$branch}" >> "$ACTIVITY_LOG"
    release_issue_lock
    loop_finish_or_sleep 5 0
    continue
  fi

  # 若远端同名分支对账未留下待解冲突，再同步最新基准分支到当前 worktree，避免覆盖正在进行的同名分支冲突现场。
  remote_conflict_active=0
  if [[ -s "$conflict_list_file" ]]; then
    remote_conflict_active=1
  elif ! prepare_base_merge "$wt_dir" "$base_ref" "$conflict_list_file"; then
    release_issue_lock
    printf '[%s] 警告：为 Issue #%s 同步主干 %s 失败，%ss 后重试...\n' \
      "$("$DATE_BIN" '+%F %T')" "$number" "$base_ref" "$POLL_INTERVAL" >&2
    loop_finish_or_sleep "$POLL_INTERVAL" "$ONCE_IDLE_EXIT_CODE"
    continue
  fi
  acceptance_base_sha="$("$GIT_BIN" -C "$wt_dir" rev-parse HEAD 2>/dev/null || true)"

  merge_conflict_section=""
  if [[ -s "$conflict_list_file" ]]; then
    conflict_files_md=""
    while IFS= read -r cf; do
      [[ -z "$cf" ]] && continue
      conflict_files_md+="- \`${cf}\`"$'\n'
    done < "$conflict_list_file"
    if (( remote_conflict_active == 1 )); then
      remote_sync_note="$("$CAT_BIN" "$remote_sync_note_file" 2>/dev/null || true)"
      merge_conflict_section=$'\n\n'"### 必须先解决的 Git 远端分支同步冲突（origin/${branch}）"$'\n'"${remote_sync_note:-当前 worktree 同步远端同名分支时产生冲突。}"$'\n'"以下文件存在冲突标记（\`<<<<<<<\` / \`=======\` / \`>>>>>>>\`）："$'\n'"${conflict_files_md}请完整解决全部冲突标记（同时保留远端 \`origin/${branch}\` 的最新变更与本地有效修复，禁止粗暴覆盖），完成后再继续处理反馈并运行内部验证；不要执行 \`git commit\`，外层宿主机脚本会在你解决完毕后自动校验零冲突标记并完成提交。"
    else
      merge_conflict_section=$'\n\n'"### 必须先解决的 Git 合并冲突（合入 ${base_ref} 产生）"$'\n'"当前 worktree 正在合并最新基准分支 \`${base_ref}\`，以下文件存在冲突标记（\`<<<<<<<\` / \`=======\` / \`>>>>>>>\`）："$'\n'"${conflict_files_md}请完整解决全部冲突标记（同时保留主干 \`${base_ref}\` 的新变更与本 Issue 的有效修复），完成后再继续处理反馈并运行内部验证；不要执行 \`git commit\`，外层宿主机脚本会在你解决完毕后自动完成合并提交。"
    fi
  elif [[ -s "$remote_sync_note_file" ]]; then
    remote_sync_note="$("$CAT_BIN" "$remote_sync_note_file" 2>/dev/null || true)"
    merge_conflict_section=$'\n\n'"### 宿主机远端分支对账说明"$'\n'"- ${remote_sync_note}"
  fi

  if [[ -n "${WORKTREE_SETUP_CMD:-}" ]]; then
    if ! run_worktree_setup_hook "dev" "$wt_dir" "issue-${number}" ""; then
      printf '[%s] 警告：Issue #%s 宿主机 worktree-setup 钩子失败，继续尝试执行...\n' \
        "$("$DATE_BIN" '+%F %T')" "$number" >&2
    fi
  fi

  # 读取已有会话 ID（若存在且上一轮非 blocked 则自动续接；解除 blocked 后强制启新会话防过期记忆污染）
  existing_session_id=""
  session_handoff_section=""
  if (( prev_session_was_blocked == 1 )); then
    if [[ -s "$session_id_file" ]]; then
      printf '[%s] 检测到 Issue #%s 上一轮处于 blocked 状态，自动清空旧会话 ID 以避免过期阻塞记忆污染。\n' \
        "$("$DATE_BIN" '+%F %T')" "$number"
      "$RM_BIN" -f -- "$session_id_file" 2>/dev/null || true
    fi
  elif [[ -s "$session_id_file" ]]; then
    prev_events_bytes=0
    if [[ -s "$events_file" ]]; then
      prev_events_bytes="$("$WC_BIN" -c < "$events_file" 2>/dev/null || printf '0')"
      prev_events_bytes="${prev_events_bytes//[[:space:]]/}"
      [[ "$prev_events_bytes" =~ ^[0-9]+$ ]] || prev_events_bytes=0
    fi
    if [[ "$DEV_SESSION_MAX_BYTES" =~ ^[0-9]+$ ]] && (( DEV_SESSION_MAX_BYTES > 0 && prev_events_bytes >= DEV_SESSION_MAX_BYTES )); then
      printf '[%s] 检测到 Issue #%s 历史会话日志过大 (%d >= %d bytes)，自动归档日志并清空旧会话 ID 改用干净新会话以提速。\n' \
        "$("$DATE_BIN" '+%F %T')" "$number" "$prev_events_bytes" "$DEV_SESSION_MAX_BYTES"
      "$MV_BIN" -f -- "$events_file" "${log_prefix}events-${run_ts}-archived.jsonl" 2>/dev/null || true
      "$RM_BIN" -f -- "$session_id_file" 2>/dev/null || true
      handoff_commits="$("$GIT_BIN" -C "$wt_dir" log --oneline -n 8 "${base_ref}..HEAD" 2>/dev/null || true)"
      if [[ -n "$handoff_commits" || -n "$prev_summary_snippet" ]]; then
        session_handoff_section=$'\n\n'"### 历史会话重置后的精简交接上下文（旧会话日志已归档）"$'\n'"因前序会话日志过大，本轮已开启干净新会话以提速；以下为本分支既有进展摘录（权威事实仍以当前 worktree 代码与上方最新反馈为准）："
        if [[ -n "$handoff_commits" ]]; then
          session_handoff_section+=$'\n'"- **本分支相对 \`${base_ref}\` 的近期提交**："$'\n''```text'$'\n'"${handoff_commits}"$'\n''```'
        fi
        if [[ -n "$prev_summary_snippet" ]]; then
          session_handoff_section+=$'\n'"- **上一轮开发摘要摘录**："$'\n'"${prev_summary_snippet}"
        fi
      fi
    else
      IFS= read -r existing_session_id < "$session_id_file" || true
    fi
  fi

  # 1. 认领 Issue：将远端状态切为 in-progress 并更新置顶评论
  if [[ "$GH_SYNC_ENABLED" == "1" ]]; then
    if ! gh_state set-state issue "$number" in-progress; then
      release_issue_lock
      printf '[%s] 警告：认领 Issue #%s（切换 in-progress）失败，%ss 后重试...\n' \
        "$("$DATE_BIN" '+%F %T')" "$number" "$POLL_INTERVAL" >&2
      loop_finish_or_sleep "$POLL_INTERVAL" "$ONCE_IDLE_EXIT_CODE"
      continue
    fi
    post_status_comment issue "$number" "in-progress" "$branch" "$existing_session_id" "" \
      "Agent 已认领该 Issue，正在独立 worktree 中分析与开发。"
  fi

  # 若本轮是评审、E2E 或终审打回（changes-requested），拉取最新反馈并提取结构化阻塞清单与 E2E 已通过子场景保护清单
  owner_notes_section=""
  review_feedback_section=""
  rework_checklist_section=""
  e2e_regression_guard_section=""
  expected_review_blockers_json="[]"
  e2e_passed_scenarios_json="[]"
  rework_pr_num=""
  if [[ "$GH_SYNC_ENABLED" == "1" ]]; then
    if [[ -s "$meta_file" ]]; then
      rework_pr_num="$("$JQ_BIN" -r 'first((.pr_url // "") | capture("/pull/(?<n>[0-9]+)").n) // ""' "$meta_file" 2>/dev/null || true)"
    fi
    if [[ -z "$rework_pr_num" ]] && (( picked_from_changes_requested == 1 )); then
      _pr_lu="$(gh_state find-pr "$branch" 2>/dev/null || true)"
      [[ -n "$_pr_lu" ]] && rework_pr_num="${_pr_lu%%$'\t'*}"
    fi
    _issue_owner_comments="$(gh_state get-pr-comments "$number" 2>/dev/null || printf '[]')"
    _pr_owner_comments="[]"
    if [[ -n "$rework_pr_num" && "$rework_pr_num" != "$number" ]]; then
      _pr_owner_comments="$(gh_state get-pr-comments "$rework_pr_num" 2>/dev/null || printf '[]')"
    fi
    _owner_notes_md="$(extract_owner_notes_md "$JQ_BIN" "$_issue_owner_comments" "$_pr_owner_comments")"
    if [[ -n "$_owner_notes_md" ]]; then
      owner_notes_section=$'\n\n'"### 近期 Owner / 维护者裁决与补充指引（仅采纳授权成员评论）"$'\n'"${_owner_notes_md}"
    fi
  fi
  if (( picked_from_changes_requested == 1 )) && [[ "$GH_SYNC_ENABLED" == "1" ]]; then
    review_feedback="$(gh_state get-comment issue "$number" "$REVIEW_COMMENT_MARKER" 2>/dev/null || true)"
    e2e_feedback="$(gh_state get-comment issue "$number" "$E2E_COMMENT_MARKER" 2>/dev/null || true)"
    final_gate_feedback="$(gh_state get-comment issue "$number" "$FINAL_GATE_COMMENT_MARKER" 2>/dev/null || true)"
    if [[ -n "$e2e_feedback" || -n "$rework_pr_num" ]]; then
      e2e_passed_scenarios_json="$(extract_e2e_passed_scenarios_json "$rework_pr_num" "$e2e_feedback")"
      if [[ "$e2e_passed_scenarios_json" != "[]" ]]; then
        e2e_passed_md="$("$JQ_BIN" -r '
          [.[] | "- " + (if ((.id // "") | test("\\S")) then "`" + .id + "` " else "" end) + .name + (if ((.details // "") | test("\\S")) then "：" + .details else "" end)] | join("\n")
        ' <<<"$e2e_passed_scenarios_json" 2>/dev/null || true)"
        if [[ -n "$e2e_passed_md" ]]; then
          e2e_regression_guard_section=$'\n\n'"### 上轮 E2E 已通过子场景（只读回归保护清单）"$'\n'"以下子场景在上一轮真实 E2E 中已通过，本轮修复必须保持其不受破坏："$'\n'"${e2e_passed_md}"$'\n'"- **严禁**把针对单一失败场景的新增前置校验（如登录前窗口前台锁、环境断言）放到所有子场景或清理故障模式的公共入口之前，导致已通过路径在进入测试点前即被阻断；"$'\n'"- 若本轮改动了 \`qa/\` 文件，必须在返回结果的 \`e2e_regression_guard\` 中说明如何保证上述已通过子场景不受影响及对应的本地静态/单元测试验证。"
        fi
      fi
    fi
    if [[ -n "$review_feedback" ]]; then
      expected_review_blockers_json="$(extract_review_blockers_json "$review_feedback")"
      # 返工 context 裁剪：去掉非阻塞建议、历次评审折叠历史与隐藏元数据注释，让 Dev 专注本轮阻塞项
      review_feedback_for_dev="$(awk '
        /^#### 非阻塞建议/ { skip=1; next }
        /^<details>/ { skip=1; next }
        /^<!-- codex-review-meta:/ { next }
        /^#### / && skip { skip=0 }
        /^<\/details>/ && skip { skip=0; next }
        !skip { print }
      ' <<<"$review_feedback")"
      review_feedback_section+=$'\n\n'"### 独立代码评审反馈（请优先逐项修复以下阻塞问题）"$'\n'"${review_feedback_for_dev:-$review_feedback}"
    fi
    if [[ -n "$e2e_feedback" ]]; then
      if [[ "$expected_review_blockers_json" == "[]" ]]; then
        expected_review_blockers_json="$(extract_e2e_action_items_json "$e2e_feedback")"
      fi
      review_feedback_section+=$'\n\n'"### 独立 E2E 验收反馈（请重点修复以下端到端失败项，或在同一 PR 补齐报告指出的可复用 QA 脚本/准备步骤缺口）"$'\n'"${e2e_feedback}"
    fi
    if [[ "$expected_review_blockers_json" != "[]" ]]; then
      rework_checklist_md="$("$JQ_BIN" -r '
        [.[] | "- `" + .id + "`" + (if ((.verification // "") | test("\\S")) then "\n  - 关闭条件：" + .verification else "" end) + (if (.regression_base // "") != "" then "\n  - 缺陷提交：" + .regression_base else "" end)] | join("\n")
      ' <<<"$expected_review_blockers_json" 2>/dev/null || true)"
      if [[ -n "$rework_checklist_md" ]]; then
        rework_checklist_section=$'\n\n'"### 本轮待关闭阻塞项与关闭条件（请逐项核验并提交对应证据）"$'\n'"${rework_checklist_md}"$'\n'"- 逐条核对关闭条件的前置状态、操作和预期结果，覆盖本地可验证的边界及异常恢复。按条件编号填写对应证据。可复现行为缺陷须在等价环境用同一仓库用例运行缺陷版与候选：先断言前提成立，再验证目标断言。分别执行并保留真实退出码，摘录须来自本次命令输出。环境或其他断言失败视为未验证；其他类型填 null。仅在目标 QA 环境可验证的部分，写清所需启动参数、维护命令、预期结果和待实测项，供 Review 列入 E2E 计划。"
      fi
    fi
    if [[ -n "$final_gate_feedback" ]]; then
      review_feedback_section+=$'\n\n'"### 终审合入门禁反馈（请优先修复以下终审阻塞项）"$'\n'"${final_gate_feedback}"
    fi
  fi

  branch_prompt_line=""
  if is_placeholder_or_legacy_branch "$branch"; then
    branch_prompt_line=$'\n'"   - 生成一个简短的英文语义分支名，格式为 \`<type>/<kebab-slug>\`（如 \`fix/pg-zero-column-compare\`）。type 仅限 \`fix|feat|docs|refactor|test|chore|perf\`，slug 仅用小写字母、数字和 \`-\`，全名不包含 Issue 或 PR 编号且不超过 60 字符。"
  fi

  if [[ "$DEV_ENGINE" == "codex" ]]; then
    developer_result_section="$("$CAT_BIN" <<EOF
5. 最终按 JSON Schema 返回开发结果。
   - 开发和内部验证完成后，设置 \`status\` 为 \`completed\`，在 \`summary\` 中用中文说明改动、内部验证结果、E2E 执行情况和潜在风险。将 \`blocked_reason\` 留空。
   - 返工及开发中确认的可复现缺陷按条件填写 \`blocker_resolutions\`：id、前提、用例和结果。用同一用例核对缺陷提交和候选。regression.test_id 填两次测试输出中都能定位该用例或测试组的名称；分别摘录目标失败和候选通过的输出，记录断言与退出码。宿主机校验会在单条命令执行记录中同时核对退出码、\`test_id\` 与 \`old_output\`/\`candidate_output\` 摘录：对照测试命令须直接将用例标识与目标断言输出到标准输出并保留原退出码（若测试工具默认将详情写入报告文件，须在同一条命令内打印对应摘录后再以原退出码退出，不要重定向后用另一条退出码为 0 的命令读取）。新功能、文档、纯重构按验收条件验证，无缺陷对照时 regression 填 null；无阻塞项填空数组。
   - **严禁未授权扩写共享契约（不可判即保守降级或请示）**：禁止为了修补 Review 阻塞而擅自新增或扩写共享契约（如公开审计动作、共享 API 返回字段、全局写入副作用或持久化 Schema）。若不改现有持久化/共享契约就无法无歧义区分某多步草稿/历史中间态，**优先采用保守安全口径**（如明确拒绝/降级为 409 或 \`UNKNOWN\` 并提供重存/恢复路径），或直接返回 \`status="blocked"\` 请 Owner 在「保守降级 / 授权改契约」间裁决，严禁叠启发式补丁或偷写新审计事件。
   - **验证覆盖与复用表（\`verification_matrix\`）**：只要本轮新增或修改了任何内部测试或 \`qa/\` 文件，必须在 \`verification_matrix\` 中逐项列出 \`target\`（验证目标）、\`existing_entry\`（已有测试/QA 入口及源码断言）、\`gap\`（现有覆盖缺口）、\`action\`（\`REUSE\` / \`EXTEND\` / \`NEW\`）与 \`rationale\`（为何必要、少了会漏掉什么）；未改动测试与 \`qa/\` 时返回 \`[]\`。
   - **代码/测试/QA 规模与范围说明（\`size_justification\`）**：若生产代码新增超出 Issue 参考预算、测试增量超出 Issue 估算（或超过生产代码 1.5 倍且 > 80 行）、\`qa/\` 驱动新增超过 150 行（或超过生产代码增量）、功能 PR 中新增了 \`qa/test_*\` 等 QA 自身单测、或触及通用 QA 运行时/基础设施文件，应先核查并去重复用（优先收回一次性验收探针/造数及非必要 QA 单测、消除平行实现或收敛重复夹具）；确属必要时必须在 \`size_justification\` 中逐项说明理由，否则留空 \`""\`。若满足以下任一正当条件——① Issue/PR 已有 Owner 明确预算豁免；② 返工轮次中上轮 Review 已认可既有基线规模，本轮仅补充 Review 指定的修复或回归断言；③ 已逐文件完成去重复用、继续压缩将删除必需验收覆盖——且已写清逐文件或豁免依据，可在 \`size_justification\` 首行注明 \`SKIP_BUDGET_SHRINK: <具体依据>\` 跳过宿主机预算二次精简重试（宿主机仍会把实测超限明细与该依据一并呈交独立 Review 审查；严禁在初版未做去重自查时滥用）。
   - **E2E 已通过子场景防回归说明（\`e2e_regression_guard\`）**：当本轮为 E2E 返工、上方列出了「上轮 E2E 已通过子场景」且改动了 \`qa/\` 文件时，必须在 \`e2e_regression_guard\` 中说明为何不会阻断已通过子场景/清理模式及本地验证结果；其他情况留空 \`""\`。
   - 生产代码、内部测试或长期 QA 超出规模上限且验证完成时，返回 \`completed\`，在 \`size_justification\` 逐文件说明复用尝试、保留的行为或断言及删减后无法满足的验收条件，交由独立 Review 裁定。遇到其他无法处理的阻塞时，设置 \`status\` 为 \`blocked\`，在 \`blocked_reason\` 中说明阻塞原因和所需的人工输入（\`blocker_resolutions\` 与 \`verification_matrix\` 可为空数组 \`[]\`，\`size_justification\` 与 \`e2e_regression_guard\` 可为空 \`""\`）。
   - \`commit_message\` 可填写一行简明的提交消息。按以下要求填写 \`branch_name\`，无需命名时留空。${branch_prompt_line}
6. GitHub 的读写均由外层脚本执行，请使用上面的 Issue 和反馈信息。
EOF
)"
  else
    if [[ -n "$branch_prompt_line" ]]; then
      branch_prompt_line+=" 仅写一行到 ${branch_name_tmp}。"
    fi
    developer_result_section="$("$CAT_BIN" <<EOF
5. 正常完成开发与内部验证后：
   - 将本次改动的简明中文总结（改动文件、逐项阻塞关闭证据与已执行的内部验证结果、显式标注 E2E 未执行，以及潜在风险）写入 ${summary_tmp}；
   - 可选：将一行简明的英文/中文 commit message 写入 ${commit_msg_tmp}。${branch_prompt_line}
6. **如果工作遇到阻塞无法继续**（例如需求不明确、缺少必要凭证/依赖、内部验证无法通过且无法在当前范围内修复）：
   - 立即停止修改，不要强行凑合；
   - 将具体的阻塞原因与需要人工提供的信息写入 ${blocked_tmp}（外层脚本会据此停止推进并自动更新 Issue/PR 为 blocked 状态）。
7. 不要把 /tmp 下的总结或状态文件复制到仓库目录中。
EOF
)"
  fi

  project_rules_section="$(render_project_rules_section dev "$REPO_SLUG")"
  _task_cli_section="$(render_agent_task_cli_prompt dev "$number")"
  [[ -n "$_task_cli_section" ]] && project_rules_section+="${_task_cli_section}"
  if is_sqlite_task_backend && [[ ",${DEV_EXTRA_ADD_DIRS:-}," != *",${STATE_ROOT},"* ]]; then
    DEV_EXTRA_ADD_DIRS="${DEV_EXTRA_ADD_DIRS:+${DEV_EXTRA_ADD_DIRS},}${STATE_ROOT}"
  fi
  if (( picked_from_changes_requested == 1 )) && [[ -n "${owner_notes_section}${merge_conflict_section}${session_handoff_section}${rework_checklist_section}${e2e_regression_guard_section}${review_feedback_section}" ]]; then
    issue_and_feedback_block=$'\n\n'"### 关联 Issue 原始要求"$'\n'"${body}${owner_notes_section}${merge_conflict_section}${session_handoff_section}${rework_checklist_section}${e2e_regression_guard_section}${review_feedback_section}${project_rules_section}"
  else
    issue_and_feedback_block=$'\n\n'"### Issue 内容"$'\n'"${body}${owner_notes_section}${merge_conflict_section}${session_handoff_section}${review_feedback_section}${project_rules_section}"
  fi

  qa_handoff_rule='**目标 QA 环境的预检和实测都交给独立 E2E。** 若沙箱缺少仅在 QA 环境使用的浏览器、窗口管理器、引擎或权限，用本地测试核对入口及分支，记录目标环境的启动参数、命令和预期结果。代码修复与本地检查完成后返回 `completed`，仅缺这些实机结果无需标记 `blocked`，也不得将替身测试写成实机通过。'
  dev_lite_required=0
  if [[ "${DEV_GATE_MODE:-none}" == "airdb-lite" ]] || {
    [[ -z "${DEV_GATE_MODE:-}" || "${DEV_GATE_MODE:-}" == "none" ]] \
      && [[ -z "$REPO" ]] \
      && [[ "$("$GIT_BIN" -C "$wt_dir" remote get-url origin 2>/dev/null || true)" =~ github\.com[:/]simonjiao/airdb(\.git)?/?$ ]]
  }; then
    dev_lite_required=1
    qa_handoff_rule='Dev 负责改动相关的定向验证，在摘要记录操作、预期、实际结果和仍需全量 QA 的部分。你只需准备可重复执行的 Lite 用例，夹具应能在本 Issue 的已有数据库上重复运行。不要在 agent 沙箱启动 Lite 或请求 Docker 权限。开发代码提交后，宿主机在本工作树执行 qa/dev-lite.sh up，检查真实 MySQL、Flyway、登录和平台 API，记录候选 SHA。轻量 QA 通过后才交给 Review。真实引擎和跨系统流程由独立 QA 在固定候选上验收。'
    qa_handoff_rule+=$'\n   - 依据本次 diff 和 Issue 验收条件设计可执行 Lite 用例，将独立 ES 模块写入 $TMPDIR/dev-lite.test.mjs。使用 node:test 和 node:assert/strict，命名说明前置条件、操作及预期，针对受影响的业务行为断言实际响应，并覆盖相关的边界或失败路径。逐项对照验收条件、Review 阻塞项及 E2E 失败场景，说明单测与 Lite 的用例名、触发条件和关键断言。返工时覆盖原失败分支（含实际异常类型及包装方式），检查旧实现会在对应断言失败。只有真实环境可复现的部分注明原因并交接 E2E。\n   - 用例在候选 Lite 实例旁的 Node 24 容器运行，使用 fetch(process.env.DEV_LITE_URL + 路径)，认证读取 WORKSPACE_USER、WORKSPACE_PASSWORD 或 QA_CATALOG_VIEWER_USER、QA_CATALOG_VIEWER_PASSWORD，MySQL 只读夹具可用 SOURCE_PASSWORD。仅使用本实例，勿打印凭据。宿主机会执行并保存 TAP 结果；缺少用例或验证失败均退回 Dev。\n   - 若改动涉及的后端定向单测依赖本地回环套接字（127.0.0.1，例如 HttpServer 回环夹具）而在离线 Dev 沙箱内返回 EPERM，**保留原回环夹具与断言，不要为此删改夹具或标记 blocked**：将受影响的精确 Surefire 选择器逐行写入 $TMPDIR/dev-lite-surefire.txt（格式为 ClassName 或 ClassName#methodName，每行一项、至多 20 项，禁止附带命令参数）；宿主机将在无外网、仅回环隔离 Maven 容器内对固定候选 SHA 离线执行 mvn test 并归档 Surefire 日志，失败时退回 Dev。'
    if [[ -s "$session_dir/dev-lite-rework.md" ]]; then
      qa_handoff_rule+=$'\n   - 上轮轻量 QA 返工反馈：'"$(<"$session_dir/dev-lite-rework.md")"
    fi
  elif [[ "${DEV_GATE_MODE:-none}" == "hook" ]]; then
    qa_handoff_rule+=$'\n   - **宿主机 Dev Gate 自动核验**：开发提交候选 SHA 后，宿主机将自动执行项目配置的 `dev-gate.sh`（可运行沙箱内因 `127.0.0.1` 回环限制 `EPERM` 无法直接跑通的全量单测或环境检查），并把通过摘要交给 Review；未通过时会自动退回 Dev 返工。'
    if [[ -s "$session_dir/dev-gate-rework.md" ]]; then
      qa_handoff_rule+=$'\n   - 上轮宿主机 Dev Gate 返工反馈：'"$(<"$session_dir/dev-gate-rework.md")"
    fi
  fi
  if (( repair_planning == 1 )); then
    qa_handoff_rule='本轮仅做修复预算规划：不要修改仓库文件，也不要生成 `$TMPDIR/dev-lite.test.mjs`。估算三类新增行数上限并写入 `$TMPDIR/repair-budget.json` 后返回完成。'
  elif (( zero_acceptance == 1 && picked_from_changes_requested == 0 )); then
    qa_handoff_rule='本轮为纯验收计划移交（三类预算均为 0）：不要修改仓库文件，也不要生成 `$TMPDIR/dev-lite.test.mjs`。保持工作树干净，把验收场景数组写入 `$TMPDIR/acceptance-plan.json` 后返回完成。'
  fi
  prompt="$("$CAT_BIN" <<EOF
请处理以下 GitHub Issue：

- 编号: #${number}
- 链接: ${url}
- 状态: ${state}
- 标签: ${labels}
- 标题: ${title}
- 工作分支: ${branch}
- Worktree 目录: ${wt_dir}${issue_and_feedback_block}

### 处理要求
1. 你当前运行在专属 git worktree（分支 ${branch}）的沙箱中，先阅读相关代码并分析问题根因或需求范围。
   - **先检索复用，严禁平行重造**：新建类、模块、服务或脚手架文件前，先检索仓库中同类机制与已有组件，优先扩展已有模块或抽取轻量共用 helper；不得为单一功能另起一套平行实现来复制既有生命周期、状态同步或编排逻辑。若 Issue 给出了生产代码或测试行数参考预算，动手前应先按该预算规划最小改动路径。
2. 仅完成开发实现和相关内部验证（如类型检查、构建检查、改动相关的单元测试或模块级测试）。
   - **最小必要测试集**：先检索现有测试文件与断言，优先复用或在相邻用例上扩展（\`REUSE / EXTEND\`），不复制整套 fixture 起重复用例；新增测试行数明显超出 Issue 估算前先自查是否存在重复或低价值测试。
3. **不需要执行 E2E（端到端）验证**（例如浏览器自动化 E2E、启动完整外部依赖服务或全链路集成环境测试）；不要在 E2E 环境准备上耗费时间。
   - ${qa_handoff_rule}
   - **严格控制 \`qa/\` 改动范围（严禁把一次性验收与 QA 自身可靠性混入功能 PR）**：仅当本次 Issue 引入**新的长期复用核心用户主链路**，且目标仓库维护了可复用 QA/E2E 入口（如 \`qa/README.md\` 登记的 action 目录或维护中的 Playwright spec）且原始 Issue 未禁止改动 \`qa/\` 时，才对既有入口做**最小业务扩展**，并遵守以下硬约束：
     - **不沉淀一次性验收脚本**：一次性性能压测、大批量合成造数、单次故障复现或限时锁探针由独立 E2E 在临时目录执行并归档到 \`qa/e2e-evidence\`，**禁止写入仓库长期维护的 \`qa/\` 目录**；
     - **不做 QA 自身故障注入与复杂容错状态机**：隔离实例的异常回收由宿主机清理钩子与 \`./qa/env.sh destroy\` 兜底，\`qa/\` 业务入口仅需常规 \`try/finally\` 清理；**禁止在功能 PR 中新增 \`fail-before-guest\`、\`wait-before-fixture-write\`、\`missing-current-sample\`、\`revoke-before-exit\` 等测试 QA 自身可靠性的故障注入探针，也禁止顺手重构通用 QA 运行时底座**（确需改造时留待独立 QA 基础设施 Issue）；
     - **不派生 QA 自身单元测试**：除非本 Issue 本身明确是 QA 基础设施单，**禁止在功能 PR 中新增或大段扩写 \`qa/test_*\`、\`qa/test-*\` 等针对 QA 脚本自身的单测**；轻量 \`qa/\` 业务扩展只需通过语法/入口守卫检查即可；若已有入口覆盖、属纯后端/性能/文档/小修，或 Issue 明确要求不改动 \`qa/\`，则保持 \`qa/\` 不动。
4. **不要执行 git add / git commit / git push，也不要修改 GitHub Issue/PR 状态**：沙箱内 .git 为只读，代码提交、推送与 PR 创建全部由外层宿主机脚本自动完成。
${developer_result_section}
EOF
)"

  if (( repair_planning )); then
    prompt+=$'\n本轮仅规划已证实缺陷的范围内修复。不要编辑仓库，按失败断言估算三类新增行数上限，将 {"production":整数,"tests":整数,"qa":整数,"reason":"必要性与覆盖范围"} 写到 $TMPDIR/repair-budget.json，返回完成。超出原需求或需新增兼容方案时报告阻塞。原始证据与关闭条件如下。\n'"$(<"$acceptance_dir/repair.json")"
  elif [[ -s "$acceptance_dir/repair.json" ]]; then
    prompt+=$'\n根据已登记的修复预算实现并覆盖原失败断言，重走 Lite、Review、E2E。\n'"$budget_body"$'\n'"$(<"$acceptance_dir/repair.json")"
  elif (( picked_from_changes_requested == 0 )); then
    prompt+=$'\n先判断是否仅要求通过已有入口在当前基线采集验收证据。若是，保持工作树干净，把非空场景数组写入 $TMPDIR/acceptance-plan.json，再返回完成；每项包含唯一 id、scenario、entrypoint（已跟踪文件路径）、capability_basis、preflight_hint（如何核实前置）、action、expected。仅实测的工作由 E2E 执行。实现或修复任务走正常开发流程。'
  fi
  printf '%s\n' "$prompt" > "$prompt_file"
  printf '%s\n' "$prompt" > "$run_prompt_file"

  write_session_meta "$meta_file" "$number" "$title" "$url" "$state" "$labels" \
    "$branch" "$wt_dir" "$existing_session_id" "" "in-progress" "$iso_now"

  # 2. 执行开发任务。超时或限流时使用已取得的会话 ID 续跑。
  dev_start_sec=$SECONDS
  run_ok=0
  timed_out=0
  timeout_retries=0
  quota_hit=0
  quota_deferred=0
  quota_wait_exceeded=0
  quota_retries=0
  last_quota_wait=0
  quota_reset_epoch=0
  quota_reset_human=""
  attempt=0
  schema_retries=0
  evidence_retries=0
  shrink_retries=0
  hard_shrink_retries=0
  polish_retries=0
  last_missing_evidence=""
  max_t_retries=0
  [[ "$MAX_TIMEOUT_RETRIES" =~ ^[0-9]+$ ]] && max_t_retries="$MAX_TIMEOUT_RETRIES"
  max_s_retries=0
  [[ "$MAX_SCHEMA_RETRIES" =~ ^[0-9]+$ ]] && max_s_retries="$MAX_SCHEMA_RETRIES"
  max_e_retries=0
  [[ "$MAX_EVIDENCE_RETRIES" =~ ^[0-9]+$ ]] && max_e_retries="$MAX_EVIDENCE_RETRIES"
  max_shrink_retries=0
  [[ "$MAX_SHRINK_RETRIES" =~ ^[0-9]+$ ]] && max_shrink_retries="$MAX_SHRINK_RETRIES"
  max_hard_shrink_retries=0
  [[ "$MAX_HARD_SHRINK_RETRIES" =~ ^[0-9]+$ ]] && max_hard_shrink_retries="$MAX_HARD_SHRINK_RETRIES"
  max_polish_retries=0
  [[ "$MAX_POLISH_RETRIES" =~ ^[0-9]+$ ]] && max_polish_retries="$MAX_POLISH_RETRIES"
  max_q_retries=0
  [[ "$MAX_QUOTA_RETRIES" =~ ^[0-9]+$ ]] && max_q_retries="$MAX_QUOTA_RETRIES"
  current_session_id="$existing_session_id"
  DEV_ATTEMPT_EFFORT="$DEV_EFFORT"
  if (( picked_from_changes_requested == 1 )) && [[ -n "${DEV_REWORK_EFFORT:-}" ]]; then
    DEV_ATTEMPT_EFFORT="$DEV_REWORK_EFFORT"
  fi
  current_prompt="$prompt"
  # 分配位于 Git worktree 与 /tmp 之外的独立可写临时目录，避免沙箱 /tmp/.git 干扰单测（如 mkdtemp/browser-runtime 检查）
  dev_tmpdir="${TMP_ROOT}/dev-issue-${number}-${run_ts}"
  "$MKDIR_BIN" -p "$dev_tmpdir"

  while true; do
    attempt=$((attempt + 1))
    attempt_events_file="${log_prefix}events-${run_ts}-try${attempt}.jsonl"
    attempt_stderr_file="${log_prefix}stderr-${run_ts}-try${attempt}.log"
    attempt_result_file="${log_prefix}result-${run_ts}-try${attempt}.json"

    if [[ -n "$current_session_id" ]]; then
      printf '[%s] 续接 Issue #%s 历史会话 (%s, 第 %d 次尝试)，worktree: %s\n' \
        "$("$DATE_BIN" '+%F %T')" "$number" "$current_session_id" "$attempt" "$wt_dir"
    else
      printf '[%s] 启动 Issue #%s 新会话 (第 %d 次尝试)，worktree: %s\n' \
        "$("$DATE_BIN" '+%F %T')" "$number" "$attempt" "$wt_dir"
    fi

    if [[ "$DEV_ENGINE" == "codex" ]]; then
      : > "$attempt_result_file"
      run_attempt=run_codex_attempt
    else
      run_attempt=run_agy_attempt
    fi

    attempt_rc=0
    is_schema_error=0
    is_evidence_error=0
    is_shrink_pass=0
    is_hard_size_error=0
    missing_evidence=""
    hard_breaches=""
    budget_review=""
    if global_run_with_agent_slot "dev#${number}" "$run_attempt" {dev_lock_fd}>&- {issue_lock_fd}>&- 2>"$attempt_stderr_file" | "$TEE_BIN" "$attempt_events_file" >> "$events_file"; then
      if [[ "$DEV_ENGINE" == "codex" ]] && ! validate_codex_result "$attempt_result_file"; then
        printf 'Codex 返回的开发结果缺失或无效：%s\n' "$attempt_result_file" >> "$attempt_stderr_file"
        is_schema_error=1
        attempt_rc=1
      elif [[ "$DEV_ENGINE" == "codex" ]]; then
        missing_blocker_part=""
        missing_verify_part=""
        missing_e2e_guard_part=""
        if (( ! repair_planning )) && ! missing_blocker_part="$(check_blocker_evidence "$attempt_result_file" "$expected_review_blockers_json" "$attempt_events_file")"; then
          :
        fi
        live_metrics_json="$(compute_diff_metrics "$GIT_BIN" "$JQ_BIN" "$wt_dir" "$base_ref" WORKTREE)"
        if ! missing_verify_part="$(check_verification_and_size_evidence "$attempt_result_file" "$live_metrics_json" "$issue_test_budget" "$issue_prod_budget" "$issue_qa_budget")"; then
          :
        fi
        if [[ "$e2e_passed_scenarios_json" != "[]" ]]; then
          if ! missing_e2e_guard_part="$(check_e2e_regression_guard "$attempt_result_file" "$live_metrics_json" "$e2e_passed_scenarios_json")"; then
            :
          fi
        fi
        result_status="$("$JQ_BIN" -r '.status // ""' "$attempt_result_file" 2>/dev/null || true)"
        hard_breaches="$(evaluate_hard_size_breaches "$JQ_BIN" "$live_metrics_json" "$issue_test_budget" "$issue_prod_budget" "$issue_qa_budget" "$HARD_SIZE_MULTIPLIER_PCT")"
        skip_budget_shrink_reason=""
        if [[ "$result_status" != "blocked" ]] && skip_budget_shrink_reason="$(extract_budget_shrink_skip_reason "$attempt_result_file")"; then
          if [[ -n "$hard_breaches" ]]; then
            budget_review="$hard_breaches"
            hard_breaches=""
            printf '[%s] Issue #%s Agent 声明跳过预算二次精简（直交独立评审复核）：%s\n' \
              "$("$DATE_BIN" '+%F %T')" "$number" "$skip_budget_shrink_reason" >&2
          fi
        fi
        if [[ -n "$hard_breaches" ]] && (( hard_shrink_retries >= max_hard_shrink_retries || (max_polish_retries > 0 && polish_retries >= max_polish_retries) )); then
          if [[ "$result_status" == "blocked" ]]; then
            hard_breaches=""
          else
            budget_review="$hard_breaches"
            hard_breaches=""
            if (( evidence_retries < max_e_retries )) && (( max_polish_retries == 0 || polish_retries < max_polish_retries )) && ! "$JQ_BIN" -e '.size_justification | strings | test("\\S")' "$attempt_result_file" >/dev/null; then
              missing_verify_part+=$'\n请在 size_justification 中逐文件说明超预算改动的复用尝试和保留依据。'
            fi
          fi
        fi
        if [[ -n "$missing_blocker_part" || -n "$missing_verify_part" || -n "$missing_e2e_guard_part" ]]; then
          missing_evidence=""
          [[ -n "$missing_blocker_part" ]] && missing_evidence+="${missing_blocker_part}"$'\n'
          [[ -n "$missing_verify_part" ]] && missing_evidence+="${missing_verify_part}"$'\n'
          [[ -n "$missing_e2e_guard_part" ]] && missing_evidence+="${missing_e2e_guard_part}"$'\n'
          missing_evidence="${missing_evidence%$'\n'}"
          printf 'Codex 返回的验证/规模证据不完整：\n%s\n' "$missing_evidence" >> "$attempt_stderr_file"
          if [[ -n "$hard_breaches" ]]; then
            printf '同时超出 Issue 显式预算硬上限（将合并至本次续接一并处理）：\n%s\n' "$hard_breaches" >> "$attempt_stderr_file"
          fi
          last_missing_evidence="$missing_evidence"
          is_evidence_error=1
          attempt_rc=1
        elif [[ -n "$hard_breaches" ]]; then
          printf '宿主机实测变更超出 Issue 显式预算硬上限：\n%s\n' "$hard_breaches" >> "$attempt_stderr_file"
          is_hard_size_error=1
          attempt_rc=1
        elif [[ -z "$budget_review" && -z "$skip_budget_shrink_reason" ]] && (( shrink_retries < max_shrink_retries )) && (( max_polish_retries == 0 || polish_retries < max_polish_retries )) && should_trigger_shrink_pass "$attempt_result_file" "$live_metrics_json" "$issue_test_budget" "$issue_prod_budget" "$issue_qa_budget"; then
          printf '宿主机实测代码/测试/QA 变更触发软自查阈值，将触发一次同会话去重与复用精简自查。\n' >> "$attempt_stderr_file"
          is_shrink_pass=1
          attempt_rc=1
        fi
      fi
    else
      attempt_rc=${PIPESTATUS[0]}
      if (( attempt_rc == 0 )); then
        attempt_rc=1
      fi
    fi

    # 即使本次超时或失败，也保留已启动的会话 ID。
    new_session_id="$(extract_session_id "$attempt_events_file")"
    if [[ -n "$new_session_id" ]]; then
      current_session_id="$new_session_id"
      printf '%s\n' "$current_session_id" > "$session_id_file"
    fi

    if (( attempt_rc == 0 )); then
      run_ok=1
      break
    fi

    if [[ -s "$attempt_stderr_file" ]]; then
      "$CAT_BIN" "$attempt_stderr_file" >&2
    fi
    if [[ "$DEV_ENGINE" == "agy" && -s "$blocked_tmp" ]]; then
      break
    fi

    if (( is_schema_error == 1 && schema_retries < max_s_retries )); then
      schema_retries=$((schema_retries + 1))
      printf '[%s] 警告：Issue #%s 第 %d 次执行返回的结构化结果无效，3s 后续接原会话 (%s) 修正输出（第 %d/%d 次重试）...\n' \
        "$("$DATE_BIN" '+%F %T')" "$number" "$attempt" "${current_session_id:-new}" "$schema_retries" "$max_s_retries" >&2
      current_prompt="你上一次最终输出未能通过开发结果 JSON Schema 校验。请保留当前 worktree 中已完成的代码改动（不要执行 git commit/push），确认工作区状态后严格按 JSON Schema 返回有效结果：完成时 status=\"completed\"、summary 非空、blocked_reason=\"\"，并按要求填写 blocker_resolutions、verification_matrix、size_justification 与 e2e_regression_guard；受阻时 status=\"blocked\" 且 blocked_reason 非空。"
      if [[ -z "$current_session_id" ]]; then
        current_prompt="${prompt}"$'\n\n'"${current_prompt}"
      fi
      "$SLEEP_BIN" 3
      continue
    fi

    if (( is_evidence_error == 1 && evidence_retries < max_e_retries && (max_polish_retries == 0 || polish_retries < max_polish_retries) )); then
      evidence_retries=$((evidence_retries + 1))
      polish_retries=$((polish_retries + 1))
      merged_hard_size_note=""
      if [[ -n "$hard_breaches" ]]; then
        hard_shrink_retries=$((hard_shrink_retries + 1))
        shrink_retries="$max_shrink_retries"
        merged_hard_size_note=$'\n\n'"同时命中宿主机硬规模门禁（超过 Issue 显式预算 ${HARD_SIZE_MULTIPLIER_PCT}% 硬上限，请在本次续接中一并收拢去重，避免再次返工）："$'\n'"${hard_breaches}"$'\n'"- 优先核查「最大新增文件（Top 3）」并合并参数化/表驱动测试，禁止删减必需验收覆盖或关键边界断言；精简后若仍超限且验证通过，在 size_justification 中逐文件说明复用尝试及必需依据，交由独立 Review 裁定。"
      elif (( shrink_retries < max_shrink_retries )) && should_trigger_shrink_pass "$attempt_result_file" "$live_metrics_json" "$issue_test_budget" "$issue_prod_budget" "$issue_qa_budget"; then
        shrink_retries=$((shrink_retries + 1))
      fi
      printf '[%s] 警告：Issue #%s 第 %d 次执行缺少评审阻塞或测试规模证据，3s 后续接原会话 (%s) 补齐（第 %d/%d 次重试）...\n' \
        "$("$DATE_BIN" '+%F %T')" "$number" "$attempt" "${current_session_id:-new}" "$evidence_retries" "$max_e_retries" >&2
      live_metrics_md="$(render_diff_metrics_markdown "$JQ_BIN" "$live_metrics_json" "$issue_test_budget" "$issue_prod_budget" "$issue_qa_budget")"
      current_prompt="你上一次提交的结果缺少以下必交证据（宿主机实测工作树相对 ${base_ref} 的变更规模如下）："$'\n'"${live_metrics_md}"$'\n\n'"缺少项："$'\n'"${missing_evidence}${merged_hard_size_note}"$'\n\n'"请保留当前 worktree 中已完成的有效代码改动（不要执行 git commit/push）："$'\n'"1. 补齐评审阻塞项中前置状态、边界输入和失败恢复的本地定向测试；若需提供旧版/候选对照（regression），须在单条命令的标准输出中同时打印 test_id 与目标断言摘录并保留测试命令原退出码（切勿拆成另一条退出码为 0 的日志读取命令）。${qa_handoff_rule}"$'\n'"2. 若触发了代码/测试/QA 规模或通用 QA 运行时复核信号，请先自查并复用仓库既有模块、消除平行实现与重复测试/夹具，或收回非必要改动；确属必要则在 size_justification 中写清原因；"$'\n'"3. 若本轮为 E2E 返工且改动了 qa/ 文件，请核查未收紧公共前置 gate 破坏上轮已通过的子场景，并在 e2e_regression_guard 中写明保护方式与本地验证结果；"$'\n'"4. 在 verification_matrix 中逐项补齐每个测试/QA 改动的 target、existing_entry、gap、action（REUSE/EXTEND/NEW）与 rationale，并按 JSON Schema 返回完整结果。"
      if [[ -z "$current_session_id" ]]; then
        current_prompt="${prompt}"$'\n\n'"${current_prompt}"
      fi
      "$SLEEP_BIN" 3
      continue
    fi

    if (( is_hard_size_error == 1 && hard_shrink_retries < max_hard_shrink_retries && (max_polish_retries == 0 || polish_retries < max_polish_retries) )); then
      hard_shrink_retries=$((hard_shrink_retries + 1))
      polish_retries=$((polish_retries + 1))
      shrink_retries="$max_shrink_retries"
      printf '[%s] 警告：Issue #%s 第 %d 次执行超过 Issue 显式预算硬上限，3s 后续接原会话 (%s) 按精确缺口精简（第 %d/%d 次）...\n' \
        "$("$DATE_BIN" '+%F %T')" "$number" "$attempt" "${current_session_id:-new}" "$hard_shrink_retries" "$max_hard_shrink_retries" >&2
      live_metrics_md="$(render_diff_metrics_markdown "$JQ_BIN" "$live_metrics_json" "$issue_test_budget" "$issue_prod_budget" "$issue_qa_budget")"
      current_prompt="宿主机硬规模门禁拦截：当前 worktree 相对 ${base_ref} 的变更已超过 Issue 显式预算的 ${HARD_SIZE_MULTIPLIER_PCT}% 硬上限，仅填写 \`size_justification\` 无法通过："$'\n'"${hard_breaches}"$'\n\n'"${live_metrics_md}"$'\n\n'"请保留当前 worktree 中有效修复并执行实质性去重与复用收敛（不要执行 git commit/push）："$'\n'"1. 优先核查「最大新增文件（Top 3）」（尤其是 \`[新建]\` 文件），复用仓库既有模块、消除平行实现、抽取轻量共用 helper，并将重复的测试/夹具分支合并为表驱动或参数化用例。"$'\n'"2. **禁止通过删减 Issue 明确要求的必需验收覆盖、删除关键边界断言或压缩代码可读性来凑行数**。"$'\n'"3. 若精简到硬上限以内并重跑受影响测试全部通过，请按 JSON Schema 返回更新后的 \`completed\` 结果；若生产代码、内部测试或长期 QA 仍超限且验证通过，返回 completed 并在 size_justification 中逐文件说明复用尝试及必需的行为或覆盖，由独立 Review 裁定。若另有未解决的功能或验证阻塞，返回 \`status=\"blocked\"\` 并在 \`blocked_reason\` 中逐文件说明原因，说明解决该阻塞所需的条件。"
      if [[ -z "$current_session_id" ]]; then
        current_prompt="${prompt}"$'\n\n'"${current_prompt}"
      fi
      "$SLEEP_BIN" 3
      continue
    fi

    if (( is_shrink_pass == 1 && shrink_retries < max_shrink_retries && (max_polish_retries == 0 || polish_retries < max_polish_retries) )); then
      shrink_retries=$((shrink_retries + 1))
      polish_retries=$((polish_retries + 1))
      printf '[%s] 提示：Issue #%s 第 %d 次执行触发规模自查阈值，3s 后续接原会话 (%s) 执行一次去重与复用精简检查（第 %d/%d 次）...\n' \
        "$("$DATE_BIN" '+%F %T')" "$number" "$attempt" "${current_session_id:-new}" "$shrink_retries" "$max_shrink_retries" >&2
      live_metrics_md="$(render_diff_metrics_markdown "$JQ_BIN" "$live_metrics_json" "$issue_test_budget" "$issue_prod_budget" "$issue_qa_budget")"
      current_prompt="宿主机实测当前 worktree 相对 ${base_ref} 的变更规模触发了复核提示："$'\n'"${live_metrics_md}"$'\n\n'"请在提交评审前执行一次**去重、复用与精简检查**（保持现有 worktree 有效修复与全部必需验收行为不丢，不要执行 git commit/push）："$'\n'"1. 优先核查上方「最大新增文件（Top 3）」（尤其是 \`[新建]\` 文件）：是否存在与仓库既有模块/生命周期/客户端编排重复的平行实现？若有，请优先复用或扩展既有模块并抽取轻量共用 helper，删除重复分支。"$'\n'"2. 核查内部测试与 QA 驱动：合并仅参数不同的重复用例（改为参数化/表驱动），去掉冗余脚手架或样板代码，但不得删减 Issue 明确要求的核心/边界验收覆盖。"$'\n'"3. **本次自查不强制要求为了凑数字而强行压到默认参考阈值以下**；精简后重新运行受影响的本地测试确认全部通过，若仍有确属必要的超限部分，请在 \`size_justification\` 中逐文件说明原因，并按 JSON Schema 返回更新后的完整结果。"
      if [[ -z "$current_session_id" ]]; then
        current_prompt="${prompt}"$'\n\n'"${current_prompt}"
      fi
      "$SLEEP_BIN" 3
      continue
    fi

    # Codex JSONL 也记录工具输出，限流判断只使用 CLI 的错误事件。
    attempt_errors=("$attempt_stderr_file" "$attempt_events_file")
    is_timeout=0
    if [[ "$DEV_ENGINE" == "codex" ]]; then
      attempt_error_events="${log_prefix}errors-${run_ts}-try${attempt}.jsonl"
      "$JQ_BIN" -Rc 'fromjson? | select(.type == "error" or .type == "turn.failed")' \
        "$attempt_events_file" > "$attempt_error_events"
      attempt_errors=("$attempt_stderr_file" "$attempt_error_events")
      if (( attempt_rc == 124 || attempt_rc == 137 )); then
        is_timeout=1
      fi
    elif "$GREP_BIN" -qE '"reason":"print_timeout"|"status":"DEADLINE_EXCEEDED"|print timeout after' "${attempt_errors[@]}"; then
      is_timeout=1
    fi
    if (( is_timeout == 1 )); then
      timed_out=1
    fi

    is_quota_error=0
    if "$GREP_BIN" -qiE 'RESOURCE_EXHAUSTED|"error_code":[[:space:]]*429|(HTTP|code|status) 429|429 Too Many Requests|Individual quota reached|usage limit|rate limit' "${attempt_errors[@]}"; then
      is_quota_error=1
      quota_hit=1
    fi

    is_retryable_api_error=0
    if (( is_quota_error == 0 && is_timeout == 0 )) && "$GREP_BIN" -qE '"retryable":[[:space:]]*true' "${attempt_errors[@]}"; then
      is_retryable_api_error=1
    fi

    if (( is_timeout == 1 && timeout_retries < max_t_retries )); then
      timeout_retries=$((timeout_retries + 1))
      printf '[%s] 警告：Issue #%s 第 %d 次执行达到单次执行超时上限 (%s)，3s 后自动续接原会话 (%s) 重试（第 %d/%d 次重试）...\n' \
        "$("$DATE_BIN" '+%F %T')" "$number" "$attempt" "$DEV_TIMEOUT" "${current_session_id:-new}" "$timeout_retries" "$max_t_retries" >&2
      if [[ "$GH_SYNC_ENABLED" == "1" ]]; then
        post_status_comment issue "$number" "in-progress" "$branch" "$current_session_id" "" \
          "第 ${attempt} 次执行触发 ${DEV_TIMEOUT} 超时，已保留全部代码进度并自动续接原会话重试（第 ${timeout_retries}/${max_t_retries} 次重试）。"
      fi
      if [[ -n "$current_session_id" ]]; then
        current_prompt="$("$CAT_BIN" <<EOF
上一次执行因达到 ${DEV_TIMEOUT} 超时限制被中断，这是第 ${timeout_retries}/${max_t_retries} 次自动续接重试。

### 续接要求
1. 你仍在原 worktree（\`${wt_dir}\`）及分支（\`${branch}\`）中，前面已完成的代码修改全部保留在工作区，不要从头推倒重做。
2. 请先运行 \`git status\` 和 \`git diff --stat\` 核对已有改动，从中断处继续完成剩余修改与必要的内部验证（不要运行 E2E，也不要执行 \`git add / git commit / git push\`）。
${developer_result_section}
EOF
)"
      else
        current_prompt="$prompt"$'\n\n'"上次运行达到 ${DEV_TIMEOUT} 超时上限。这是第 ${timeout_retries}/${max_t_retries} 次超时重试。请先用 git status 和 git diff --stat 核对当前 worktree 中保留的改动，从中断处继续开发和内部验证，再按上面的要求返回结果。"
      fi
      "$SLEEP_BIN" 3
      continue
    fi

    if (( is_quota_error == 1 )); then
      wait_sec="$QUOTA_DEFAULT_WAIT_SEC"
      if parsed_wait="$(parse_reset_wait_seconds "${attempt_errors[@]}")"; then
        wait_sec=$(( parsed_wait + QUOTA_RETRY_BUFFER_SEC ))
      fi
      last_quota_wait="$wait_sec"
      if (( wait_sec > MAX_QUOTA_WAIT_SEC )); then
        quota_wait_exceeded=1
        printf '[%s] 警告：Issue #%s 触发配额限流，预计冷却 %ss 超过自动等待上限 %ss，停止自动等待并转 blocked。\n' \
          "$("$DATE_BIN" '+%F %T')" "$number" "$wait_sec" "$MAX_QUOTA_WAIT_SEC" >&2
        break
      elif (( wait_sec > QUOTA_INLINE_WAIT_MAX_SEC || quota_retries >= max_q_retries )); then
        quota_deferred=1
        now_epoch="$("$DATE_BIN" '+%s')"
        quota_reset_epoch=$(( now_epoch + wait_sec ))
        quota_reset_human="$("$DATE_BIN" -d "@${quota_reset_epoch}" '+%F %T' 2>/dev/null || printf '%s' "$quota_reset_epoch")"
        if [[ "$DRY_RUN" != "1" ]]; then
          global_quota_record "$DEV_ENGINE" "$profile_dir" "$quota_reset_epoch" "$QUOTA_COOLDOWN_FILE"
        fi
        printf '[%s] 警告：Issue #%s 触发配额限流（预计冷却 %ss -> 至 %s），已登记全局冷却并自动退回原队列等待到期续接。\n' \
          "$("$DATE_BIN" '+%F %T')" "$number" "$wait_sec" "$quota_reset_human" >&2
        break
      else
        quota_retries=$((quota_retries + 1))
        printf '[%s] 警告：Issue #%s 第 %d 次执行触发 HTTP 429 / RESOURCE_EXHAUSTED 配额限流，等待 %ss 后自动续接原会话 (%s) 重试（第 %d/%d 次配额等待）...\n' \
          "$("$DATE_BIN" '+%F %T')" "$number" "$attempt" "$wait_sec" "${current_session_id:-new}" "$quota_retries" "$max_q_retries" >&2
        if [[ "$GH_SYNC_ENABLED" == "1" ]]; then
          post_status_comment issue "$number" "in-progress" "$branch" "$current_session_id" "" \
            "第 ${attempt} 次执行触发配额限流（HTTP 429 / RESOURCE_EXHAUSTED），已保留全部进度与会话，等待 ${wait_sec}s 后自动续接重试（第 ${quota_retries}/${max_q_retries} 次配额等待）。"
        fi
        "$SLEEP_BIN" "$wait_sec"
        continue
      fi
    fi

    if (( is_retryable_api_error == 1 && quota_retries < max_q_retries )); then
      quota_retries=$((quota_retries + 1))
      wait_sec=$(( 30 * quota_retries ))
      (( wait_sec > 300 )) && wait_sec=300
      printf '[%s] 警告：Issue #%s 第 %d 次执行遇到可重试接口异常，%ss 后自动续接原会话 (%s) 重试（第 %d/%d 次）...\n' \
        "$("$DATE_BIN" '+%F %T')" "$number" "$attempt" "$wait_sec" "${current_session_id:-new}" "$quota_retries" "$max_q_retries" >&2
      "$SLEEP_BIN" "$wait_sec"
      continue
    fi

    break
  done

  dev_lite_surefire=""
  if (( dev_lite_required == 1 && run_ok == 1 )); then
    dev_lite_cases="$session_dir/dev-lite-${run_ts}.test.mjs"
    if [[ -f "$dev_tmpdir/dev-lite.test.mjs" && ! -L "$dev_tmpdir/dev-lite.test.mjs" ]]; then
      "$MV_BIN" -- "$dev_tmpdir/dev-lite.test.mjs" "$dev_lite_cases"
    fi
    if [[ -f "$dev_tmpdir/dev-lite-surefire.txt" && ! -L "$dev_tmpdir/dev-lite-surefire.txt" && -s "$dev_tmpdir/dev-lite-surefire.txt" ]]; then
      dev_lite_surefire="$session_dir/dev-lite-${run_ts}.surefire.txt"
      "$MV_BIN" -- "$dev_tmpdir/dev-lite-surefire.txt" "$dev_lite_surefire"
    fi
  fi
  proposal=""
  if (( repair_planning )); then
    if [[ -f "$dev_tmpdir/repair-budget.json" && ! -L "$dev_tmpdir/repair-budget.json" ]]; then
      proposal="$session_dir/repair-budget-$run_ts.json"
      "$MV_BIN" "$dev_tmpdir/repair-budget.json" "$proposal"
    fi
  elif (( ! picked_from_changes_requested )) && [[ ! -e "$acceptance_dir/repair.json" ]]; then
    if [[ -f "$dev_tmpdir/acceptance-plan.json" && ! -L "$dev_tmpdir/acceptance-plan.json" ]]; then
      proposal="$session_dir/acceptance-plan-$run_ts.json"
      "$MV_BIN" "$dev_tmpdir/acceptance-plan.json" "$proposal"
    fi
  fi
  "$RM_BIN" -rf -- "$dev_tmpdir" 2>/dev/null || true

  final_session_id="$current_session_id"
  dev_elapsed=$((SECONDS - dev_start_sec))
  printf '[%s] Issue #%s %s 执行结束 (ok=%d, 超时重试=%d/%d, 限流重试=%d/%d, 耗时 %ds)，开始后处理（commit / push / 更新状态）...\n' \
    "$("$DATE_BIN" '+%F %T')" "$number" "$DEV_NAME" "$run_ok" "$timeout_retries" "$max_t_retries" "$quota_retries" "$max_q_retries" "$dev_elapsed"

  proposed_branch=""
  if [[ "$DEV_ENGINE" == "codex" ]]; then
    if (( run_ok == 1 )); then
      "$JQ_BIN" -r '
        def esc: tostring | gsub("\n"; " ") | gsub("\\|"; "\\|");
        def filled: type == "string" and test("\\S");
        .summary
        + (if ((.blocker_resolutions // []) | length) > 0 then
            "\n\n#### 本轮阻塞项逐项验证\n| 阻塞编号 | 覆盖前置/边界 | 对应测试或检查 | 结果 |\n| --- | --- | --- | --- |\n"
            + ([.blocker_resolutions[]
                | "| `" + (.id | esc) + "` | " + (.precondition_covered | esc) + " | " + (.test_or_check | esc) + " | " + (.result | esc) + (if .regression then "<br>旧版 " + (.regression.base | esc) + " · " + (.regression.test_id | esc) + " · " + (.regression.assertion | esc) + " · " + (.regression.old_output | esc) + "<br>候选 · " + (.regression.candidate_output | esc) else "" end) + " |"
              ] | join("\n"))
          else "" end)
        + (if ((.verification_matrix // []) | length) > 0 then
            "\n\n#### 验证覆盖与复用说明\n| 验证目标 | 已有入口及断言 | 覆盖缺口 | 方式 | 必要性说明 |\n| --- | --- | --- | --- | --- |\n"
            + ([.verification_matrix[]
                | "| " + (.target | esc) + " | " + (.existing_entry | esc) + " | " + (.gap | esc) + " | `" + (.action | esc) + "` | " + (.rationale | esc) + " |"
              ] | join("\n"))
          else "" end)
        + (if (.size_justification | filled) then
            "\n\n#### 变更规模与范围说明\n" + .size_justification
          else "" end)
        + (if (.e2e_regression_guard | filled) then
            "\n\n#### E2E 已通过子场景防回归说明\n" + .e2e_regression_guard
          else "" end)
      ' "$attempt_result_file" > "$summary_file"
      if [[ -n "$budget_review" ]]; then
        printf '\n\n#### 超预算改动复核\n%s\n' "$budget_review" >> "$summary_file"
      fi
      "$JQ_BIN" -r '.blocked_reason | select(length > 0)' "$attempt_result_file" > "$blocked_file"
      "$JQ_BIN" -r '.commit_message' "$attempt_result_file" > "$commit_msg_file"
      proposed_branch="$("$JQ_BIN" -r '.branch_name | split("\n")[0] // ""' "$attempt_result_file")"
    elif [[ -n "$last_missing_evidence" ]]; then
      printf '提交前证据校验未通过（已重试原会话 %d/%d 次仍不完整）：\n%s\n' \
        "$evidence_retries" "$max_e_retries" "$last_missing_evidence" > "$blocked_file"
    fi
  else
    "$CAT_BIN" "$summary_tmp" > "$summary_file"
    "$CAT_BIN" "$blocked_tmp" > "$blocked_file"
    "$CAT_BIN" "$commit_msg_tmp" > "$commit_msg_file"
    while IFS= read -r line; do
      line="${line#"${line%%[![:space:]]*}"}"
      line="${line%"${line##*[![:space:]]}"}"
      if [[ -n "$line" ]]; then
        proposed_branch="$line"
        break
      fi
    done < "$branch_name_tmp"
  fi

  summary_text="$("$CAT_BIN" "$summary_file")"
  blocked_reason="$("$CAT_BIN" "$blocked_file")"
  commit_msg=""
  IFS= read -r commit_msg < "$commit_msg_file" || true
  [[ -z "${commit_msg//[[:space:]]/}" ]] && commit_msg="fix(#${number}): ${title}"

  # 3. 根据执行结果：阻塞则立即停止并更新 Issue/PR；正常则由宿主机自动 commit -> push -> Draft PR
  pr_url=""
  existing_pr_num=""
  existing_pr_url=""
  if [[ "$GH_SYNC_ENABLED" == "1" ]]; then
    pr_lookup_ok=1
    pr_lookup="$(gh_state find-pr "$branch")" || pr_lookup_ok=0
    if [[ -n "$pr_lookup" ]]; then
      existing_pr_num="${pr_lookup%%$'\t'*}"
      existing_pr_url="${pr_lookup#*$'\t'}"
      pr_url="$existing_pr_url"
    fi
  fi

  final_status="blocked"
  status_detail=""
  merge_in_progress=0
  if "$GIT_BIN" -C "$wt_dir" rev-parse -q --verify MERGE_HEAD >/dev/null 2>&1; then
    merge_in_progress=1
  fi
  cherry_pick_in_progress=0
  if "$GIT_BIN" -C "$wt_dir" rev-parse -q --verify CHERRY_PICK_HEAD >/dev/null 2>&1; then
    cherry_pick_in_progress=1
  fi

  if (( run_ok == 0 )); then
    (( merge_in_progress == 1 )) && "$GIT_BIN" -C "$wt_dir" merge --abort >/dev/null 2>&1 || true
    (( cherry_pick_in_progress == 1 )) && "$GIT_BIN" -C "$wt_dir" cherry-pick --abort >/dev/null 2>&1 || true
    final_status="blocked"
    if (( quota_deferred == 1 )); then
      if (( picked_from_changes_requested == 1 )); then
        final_status="changes-requested"
      else
        final_status="todo"
      fi
      status_detail="Agent 触发配额限流（HTTP 429 / RESOURCE_EXHAUSTED），预计冷却 ${last_quota_wait}s；已登记全局冷却至 ${quota_reset_human} 并保留 worktree 与会话记录（${final_session_id:-new}），已自动退回 \`${LABEL_PREFIX}${final_status}\` 队列，配额恢复到期后将自动续接原会话继续执行。${blocked_reason:+$'\n\n'"### 阻塞原因"$'\n'"${blocked_reason}"}${summary_text:+$'\n\n'"### 摘要"$'\n'"${summary_text}"}"
    elif (( quota_wait_exceeded == 1 )); then
      status_detail="Agent 触发配额限流（HTTP 429 / RESOURCE_EXHAUSTED），预计重置等待 ${last_quota_wait}s 超过自动等待上限（${MAX_QUOTA_WAIT_SEC}s），已暂停并保留 worktree 与会话记录；配额恢复后将标签改回 \`${LABEL_PREFIX}todo\` 可自动续接原会话。${blocked_reason:+$'\n\n'"### 阻塞原因"$'\n'"${blocked_reason}"}${summary_text:+$'\n\n'"### 摘要"$'\n'"${summary_text}"}"
    elif (( quota_hit == 1 )); then
      status_detail="Agent 多次触发配额限流（HTTP 429 / RESOURCE_EXHAUSTED）并已耗尽自动冷却重试（${quota_retries}/${max_q_retries} 次），已暂停并保留 worktree 与会话记录；配额恢复后将标签改回 \`${LABEL_PREFIX}todo\` 可自动续接原会话。${blocked_reason:+$'\n\n'"### 阻塞原因"$'\n'"${blocked_reason}"}${summary_text:+$'\n\n'"### 摘要"$'\n'"${summary_text}"}"
    elif (( timed_out == 1 )); then
      status_detail="Agent 执行多次触及 ${DEV_TIMEOUT} 超时限制并已耗尽自动重试（${timeout_retries}/${max_t_retries} 次），已停止推进并保留 worktree 与会话记录；可将标签改回 \`${LABEL_PREFIX}todo\` 从当前进度继续续接。${blocked_reason:+$'\n\n'"### 阻塞原因"$'\n'"${blocked_reason}"}${summary_text:+$'\n\n'"### 摘要"$'\n'"${summary_text}"}"
    else
      status_detail="Agent 执行异常退出，已停止推进并保留 worktree 与会话记录；排查或补充信息后将标签改回 \`${LABEL_PREFIX}todo\` 可自动续接原会话。${blocked_reason:+$'\n\n'"### 阻塞原因"$'\n'"${blocked_reason}"}${summary_text:+$'\n\n'"### 摘要"$'\n'"${summary_text}"}"
    fi
  elif [[ "$blocked_reason" =~ [^[:space:]] ]]; then
    (( merge_in_progress == 1 )) && "$GIT_BIN" -C "$wt_dir" merge --abort >/dev/null 2>&1 || true
    (( cherry_pick_in_progress == 1 )) && "$GIT_BIN" -C "$wt_dir" cherry-pick --abort >/dev/null 2>&1 || true
    final_status="blocked"
    status_detail="Agent 报告工作阻塞并已主动停止，未自动提交或推送。补充信息后将标签改回 \`${LABEL_PREFIX}todo\` 可自动续接原会话。"$'\n\n'"### 阻塞原因"$'\n'"${blocked_reason}${summary_text:+$'\n\n'"### 摘要"$'\n'"${summary_text}"}"
  elif [[ -n "$proposal" ]] || (( repair_planning || zero_acceptance )); then
    status_detail="验收或预算交接无效。请检查计划、基线、工作树和关联 PR。"
    if [[ "$GH_SYNC_ENABLED" == 1 && "$pr_lookup_ok" == 1 && -z "$existing_pr_num" ]] &&
       [[ "$(gh_state count-linked-prs "$number")" == 0 ]] &&
       dirty="$("$GIT_BIN" -C "$wt_dir" status --porcelain)" && [[ -z "$dirty" ]] &&
       sha="$("$GIT_BIN" -C "$wt_dir" rev-parse HEAD)" &&
       [[ -n "$acceptance_base_sha" && "$sha" == "$acceptance_base_sha" ]] &&
       "$GIT_BIN" -C "$wt_dir" merge-base --is-ancestor "$sha" "origin/$pr_base_branch" 2>/dev/null &&
       (( merge_in_progress == 0 && cherry_pick_in_progress == 0 )); then
      "$MKDIR_BIN" -p "$acceptance_dir"
      if (( repair_planning )) && [[ "$proposal" == "$session_dir/repair-budget-$run_ts.json" ]] &&
         "$JQ_BIN" -e -L "$SCRIPT_DIR" 'include "workflow-e2e"; valid_repair_budget' "$proposal" >/dev/null; then
        repair_budget_text="$("$JQ_BIN" -r '"生产代码：" + (.production|tostring) + " 行\n内部测试：" + (.tests|tostring) + " 行\n长期 QA 预算：" + (.qa|tostring) + " 行"' "$proposal")"
        repair_budget_sig="$(issue_budget_signature "$body")"
        "$JQ_BIN" --arg text "$repair_budget_text" --arg sig "$repair_budget_sig" \
          '. + {text:$text, budget_sig:$sig}' "$proposal" > "$acceptance_dir/repair-budget.json.tmp"
        "$MV_BIN" "$acceptance_dir/repair-budget.json.tmp" "$acceptance_dir/repair-budget.json"
        printf '%s\n' "$repair_budget_text" > "$acceptance_dir/repair-budget.tmp"
        "$MV_BIN" "$acceptance_dir/repair-budget.tmp" "$acceptance_dir/repair-budget.txt"
        status_detail="修复预算已登记。"$'\n'"${repair_budget_text}"$'\n'"$("$JQ_BIN" -r .reason "$proposal")"
        final_status=changes-requested
      elif (( ! picked_from_changes_requested )) && [[ ! -e "$acceptance_dir/repair.json" && "$proposal" == "$session_dir/acceptance-plan-$run_ts.json" ]] &&
           "$JQ_BIN" -e -L "$SCRIPT_DIR" 'include "workflow-e2e"; valid_acceptance_plan' "$proposal" >/dev/null; then
        entries_ok=1
        while IFS= read -r entry; do
          [[ "$("$GIT_BIN" -C "$wt_dir" cat-file -t "$sha:$entry" 2>/dev/null)" == blob ]] || entries_ok=0
        done < <("$JQ_BIN" -r '.[].entrypoint' "$proposal")
        if (( entries_ok )); then
          "$JQ_BIN" --arg sha "$sha" --arg branch "$pr_base_branch" --arg wt_branch "$branch" --arg body_sha "$issue_body_sha" \
            '{sha:$sha,branch:$branch,worktree_branch:$wt_branch,issue_body_sha:$body_sha,plan:.}' "$proposal" > "$acceptance_dir/acceptance.tmp"
          "$MV_BIN" "$acceptance_dir/acceptance.tmp" "$acceptance_dir/acceptance.json"
          final_status=ready-for-e2e
          status_detail="纯验收计划已移交 E2E，固定提交 $sha。"
        fi
      fi
    fi
  else
    # 校验本轮登记的所有冲突文件（涵盖主干合并、同名远端分支合并、stash pop 与 force-push cherry-pick）不再残留冲突标记
    unresolved_conflicts=""
    if [[ -s "$conflict_list_file" ]]; then
      while IFS= read -r cf; do
        [[ -z "$cf" ]] && continue
        if [[ -f "${wt_dir}/${cf}" ]] && "$GREP_BIN" -qE '^(<<<<<<< |=======$|>>>>>>> )' "${wt_dir}/${cf}"; then
          unresolved_conflicts+="- \`${cf}\`"$'\n'
        fi
      done < "$conflict_list_file"
    fi

    if [[ -n "$unresolved_conflicts" ]]; then
      (( merge_in_progress == 1 )) && "$GIT_BIN" -C "$wt_dir" merge --abort >/dev/null 2>&1 || true
      (( cherry_pick_in_progress == 1 )) && "$GIT_BIN" -C "$wt_dir" cherry-pick --abort >/dev/null 2>&1 || true
      final_status="blocked"
      status_detail="解决合并/同步冲突后仍存在未清理的冲突标记，已自动中止并停止推送："$'\n'"${unresolved_conflicts}${summary_text:+$'\n\n'"### 摘要"$'\n'"${summary_text}"}"
    else
      # 正常完成：若处于合并状态或有文件改动，由宿主机自动暂存并提交到当前分支
      dirty_files="$("$GIT_BIN" -C "$wt_dir" status --porcelain 2>/dev/null || true)"
      commit_ok=1
      if (( merge_in_progress == 1 )); then
        if ! "$GIT_BIN" -C "$wt_dir" add -A >&2 || ! "$GIT_BIN" -C "$wt_dir" commit --no-edit >&2; then
          "$GIT_BIN" -C "$wt_dir" merge --abort >/dev/null 2>&1 || true
          commit_ok=0
        fi
      elif [[ -n "$dirty_files" ]]; then
        if ! "$GIT_BIN" -C "$wt_dir" add -A >&2 || ! "$GIT_BIN" -C "$wt_dir" commit -m "$commit_msg" >&2; then
          (( cherry_pick_in_progress == 1 )) && "$GIT_BIN" -C "$wt_dir" cherry-pick --abort >/dev/null 2>&1 || true
          commit_ok=0
        fi
      fi

      if (( commit_ok == 0 )); then
        final_status="blocked"
        status_detail="Agent 已修改代码，但宿主机自动 \`git commit\` 失败（请检查 git user.name/email 或 pre-commit hook），已停止推送。${summary_text:+$'\n\n'"### 摘要"$'\n'"${summary_text}"}"
      else
        commits_ahead="$("$GIT_BIN" -C "$wt_dir" rev-list --count "${base_ref}..HEAD" 2>/dev/null || printf '0')"
        if (( commits_ahead > 0 )); then
          # 仅在首次推送前且尚未关联远端 PR/分支时，将临时占位或遗留 agy/issue-* 分支规范命名为无编号语义分支
          if is_placeholder_or_legacy_branch "$branch" && [[ -z "$existing_pr_num" ]] \
            && ! "$GIT_BIN" -C "$REPO_ROOT" show-ref --verify --quiet "refs/remotes/origin/${branch}"; then
            semantic_branch="$(derive_semantic_branch "$proposed_branch" "$commit_msg" "$title" "$labels" "$number" "$wt_dir" "$base_ref")"
            if [[ -n "$semantic_branch" && "$semantic_branch" != "$branch" ]]; then
              if [[ "$DRY_RUN" == "1" ]]; then
                printf '[DRY_RUN] %s -C %q branch -m %q %q\n' "$GIT_BIN" "$wt_dir" "$branch" "$semantic_branch" >&2
                branch="$semantic_branch"
              else
                (
                  "$FLOCK_BIN" -x 9
                  "$GIT_BIN" -C "$wt_dir" branch -m "$branch" "$semantic_branch" >&2
                ) 9>"$REPO_GIT_LOCK"
                branch="$semantic_branch"
                printf '%s\n' "$branch" > "$branch_name_file"
                printf '[%s] Issue #%s 分支已规范命名为语义分支: %s\n' "$("$DATE_BIN" '+%F %T')" "$number" "$branch"
              fi
            fi
          fi

          dev_lite_note=""
          if ! check_dev_handoff; then
            final_status="changes-requested"
            status_detail="$dev_lite_note"
          elif [[ "$GH_SYNC_ENABLED" == "1" && "$AUTO_PUSH_PR" == "1" ]]; then
            push_diag_file="${session_dir}/push-diag-${run_ts}.txt"
            push_conflicts_file="${session_dir}/push-conflicts-${run_ts}.txt"
            push_rc=0
            if task_uses_remote_git "$number"; then
              push_branch_with_conflict_handling "$wt_dir" "$branch" "$session_dir" "$number" "$run_ts" "$push_diag_file" "$push_conflicts_file" || push_rc=$?
            fi

            if (( push_rc == 0 )); then
              issue_reference="Closes #${number}"
              if is_release_issue "$body"; then
                issue_reference="$(release_pr_reference "$number")"
              fi
              final_metrics_json="$(compute_diff_metrics "$GIT_BIN" "$JQ_BIN" "$wt_dir" "$base_ref" HEAD)"
              final_metrics_md="$(render_diff_metrics_markdown "$JQ_BIN" "$final_metrics_json" "$(parse_issue_test_budget "$budget_body")" "$(parse_issue_prod_budget "$budget_body")" "$(parse_issue_qa_budget "$budget_body")")"
              "$CAT_BIN" > "$pr_body_file" <<EOF
## Summary

${summary_text:-"Automated changes for issue #${number}."}${dev_lite_note:+$'\n\n'${dev_lite_note}}

## 变更规模（宿主机实测）
${final_metrics_md}

## Metadata
- Issue: #${number}
- Branch: \`${branch}\`
- ${SESSION_ID_LABEL}: \`${final_session_id:-"(none)"}\`
- Verification Scope: 仅完成开发实现与内部验证（未执行 E2E 验证）

${issue_reference}
EOF
              pr_title="fix(#${number}): ${title}"
              if pr_url="$(gh_state ensure-pr "$number" "$branch" "$pr_base_branch" "$pr_title" "$pr_body_file")"; then
                final_status="in-review"
                status_detail="已完成开发实现与内部验证，并自动提交推送、创建/更新 Draft PR（${commits_ahead} 个提交），等待人工 Review。${summary_text:+$'\n\n'"### 摘要"$'\n'"${summary_text}"}"
              else
                final_status="blocked"
                status_detail="分支 \`${branch}\` 已推送，但创建/更新 Draft PR 失败，请人工检查。"
              fi
            elif (( push_rc == 2 )); then
              final_status="changes-requested"
              status_detail="$("$CAT_BIN" "$push_diag_file" 2>/dev/null || printf '推送分支 `%s` 遇到远端内容冲突，已自动回队列等待下轮解冲突。' "$branch")"
            else
              final_status="blocked"
              status_detail="$("$CAT_BIN" "$push_diag_file" 2>/dev/null || printf '本地已自动生成 %s 个提交，但 `git push origin %s` 失败，请人工检查权限或远端冲突。' "$commits_ahead" "$branch")"
            fi
          else
            summary_text+="${dev_lite_note:+$'\n\n'${dev_lite_note}}"
            final_status="in-review"
            status_detail="本地 worktree 已自动生成 ${commits_ahead} 个提交（未启用自动推送/建 PR）。${summary_text:+$'\n\n'"### 摘要"$'\n'"${summary_text}"}"
          fi
        else
          final_status="blocked"
          status_detail="Agent 执行结束但未产生任何代码改动或新提交，已停止建 PR；请人工确认后将标签改回 \`${LABEL_PREFIX}todo\`。${summary_text:+$'\n\n'"### 摘要"$'\n'"${summary_text}"}"
        fi
      fi
    fi
  fi

  finish_iso="$("$DATE_BIN" --iso-8601=seconds)"
  if [[ "$GH_SYNC_ENABLED" == "1" ]]; then
    post_status_comment issue "$number" "$final_status" "$branch" "$final_session_id" "$pr_url" "$status_detail"
    gh_state set-state issue "$number" "$final_status" || true
    # 若阻塞或因推送冲突自动回队列，且该分支已有对应 open PR，同步更新 PR 评论与状态
    if [[ ( "$final_status" == "blocked" || "$final_status" == "changes-requested" ) && -n "$existing_pr_num" ]]; then
      post_status_comment pr "$existing_pr_num" "$final_status" "$branch" "$final_session_id" "$existing_pr_url" "$status_detail"
      gh_state set-state pr "$existing_pr_num" "$final_status" || true
    fi
  fi

  if [[ "$final_status" == "in-review" ]]; then
    if ! "$GREP_BIN" -qx "$number" "$STATE_FILE"; then
      printf '%s\n' "$number" >> "$STATE_FILE"
    fi
  fi

  write_session_meta "$meta_file" "$number" "$title" "$url" "$state" "$labels" \
    "$branch" "$wt_dir" "$final_session_id" "$pr_url" "$final_status" "$finish_iso"

  total_elapsed=$((SECONDS - task_start_sec))
  end_ts="$("$DATE_BIN" '+%F %T')"
  printf '\n============================================================\n'
  printf '[%s] [DONE] Issue #%s 本轮处理结束 (耗时 %ds)\n' "$end_ts" "$number" "$total_elapsed"
  printf '  最终状态 : %s%s\n' "$LABEL_PREFIX" "$final_status"
  printf '  标题     : %s\n' "$title"
  printf '  Worktree : %s (分支 %s)\n' "$wt_dir" "$branch"
  [[ -n "$pr_url" ]] && printf '  Draft PR : %s\n' "$pr_url"
  printf '  会话记录 : %s\n' "$session_dir"
  if [[ -n "$final_session_id" ]]; then
    printf '  人工接管 : %s\n' "$(format_resume_command "$wt_dir" "$final_session_id")"
  fi
  printf '============================================================\n\n'
  printf '[%s] [%s-dev] Issue #%s -> %s%s (%ds) %s\n' \
    "$end_ts" "$DEV_ENGINE" "$number" "$LABEL_PREFIX" "$final_status" "$total_elapsed" "${pr_url:-$branch}" >> "$ACTIVITY_LOG"

  release_issue_lock
  loop_finish_or_sleep 5 0
done
