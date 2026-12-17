# 通用项目工作流配置与插件钩子加载助手。
# 优先级（高 -> 低）：
#   1) 调用方已显式导出的环境变量（含命令行前缀）
#   2) 本机私有覆写：${PROJECT_RULES_DIR:-${GONGCAO_HOME}/projects}/<repo_slug>/workflow.env
#   3) 仓库追踪配置：${SCRIPT_DIR}/projects/<repo_slug>/workflow.env
#   4) WORKFLOW_PRESET 预设默认值
#   5) 脚本内置默认值

declare -gA _GONGCAO_LOCKED_KEYS=()
declare -ga _GONGCAO_DERIVED_KEYS=()

_gongcao_snapshot_caller_env() {
  local _k=""
  while IFS= read -r _k; do
    [[ "$_k" =~ ^[A-Z][A-Z0-9_]*$ ]] || continue
    case "$_k" in
      BASH*|FUNCNAME|GROUPS|HIST*|HOME|HOSTNAME|HOSTTYPE|IFS|LANG|LC_*|LINENO|LOGNAME|MACHTYPE|MAIL*|OLDPWD|OPTARG|OPTIND|OSTYPE|PATH|PIPESTATUS|PPID|PS*|PWD|RANDOM|SECONDS|SHELL*|SHLVL|TERM|UID|EUID|USER|_|SCRIPT_DIR|GH_STATE_BIN|SEARCH_PATH|ENGINE_NAME|*_BIN|AUTO_RELOAD_*|GONGCAO_SOURCE_DIR|GONGCAO_RELEASES_DIR|GONGCAO_ACTIVE_TAG|GONGCAO_ACTIVE_SHA|GONGCAO_RELOAD_MANAGED)
        continue
        ;;
    esac
    _GONGCAO_LOCKED_KEYS["$_k"]=1
  done < <(compgen -v)
}

_gongcao_snapshot_caller_env

_gongcao_set_if_unlocked() {
  local key="$1"
  local val="$2"
  [[ -n "${_GONGCAO_LOCKED_KEYS[$key]:-}" ]] && return 0
  printf -v "$key" '%s' "$val"
  export "${key?}"
  _GONGCAO_LOCKED_KEYS["$key"]=1
  _GONGCAO_DERIVED_KEYS+=("$key")
}

_gongcao_parse_env_file() {
  local env_file="$1"
  [[ -f "$env_file" && -s "$env_file" ]] || return 0

  local line="" key="" val=""
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    # 去掉前导空白
    line="${line#"${line%%[![:space:]]*}"}"
    [[ -z "$line" || "$line" == \#* ]] && continue
    [[ "$line" == export[[:space:]]* ]] && line="${line#export}" && line="${line#"${line%%[![:space:]]*}"}"
    [[ "$line" == *=* ]] || continue
    key="${line%%=*}"
    key="${key%"${key##*[![:space:]]}"}"
    [[ "$key" =~ ^[A-Z][A-Z0-9_]*$ ]] || continue
    val="${line#*=}"
    val="${val#"${val%%[![:space:]]*}"}"
    val="${val%"${val##*[![:space:]]}"}"
    # 去掉成对单/双引号（不做命令替换，安全读取纯配置）
    if [[ "$val" == \"*\" && "${#val}" -ge 2 ]]; then
      val="${val:1:${#val}-2}"
    elif [[ "$val" == \'*\' && "${#val}" -ge 2 ]]; then
      val="${val:1:${#val}-2}"
    else
      # 未加引号的值支持行尾 # 注释
      val="${val%%[[:space:]]#*}"
      val="${val%"${val##*[![:space:]]}"}"
    fi
    _gongcao_set_if_unlocked "$key" "$val"
  done < "$env_file"
}

resolve_project_hook() {
  local slug="${1:-${REPO_SLUG:-}}"
  local hook_name="$2"
  local legacy_e2e_suffix="${3:-}"
  [[ -n "$slug" && -n "$hook_name" ]] || return 1

  local local_root="${PROJECT_RULES_DIR:-${GONGCAO_HOME:-${HOME}/.gongcao}/projects}/${slug}"
  local cand=""
  for cand in \
    "${local_root}/hooks/${hook_name}" \
    "${SCRIPT_DIR:-}/projects/${slug}/hooks/${hook_name}"; do
    if [[ -n "$cand" && -x "$cand" ]]; then
      printf '%s' "$cand"
      return 0
    fi
  done

  if [[ -n "$legacy_e2e_suffix" ]]; then
    cand="${GONGCAO_HOME:-${HOME}/.gongcao}/e2e/${slug}.${legacy_e2e_suffix}"
    if [[ -x "$cand" ]]; then
      printf '%s' "$cand"
      return 0
    fi
  fi
  return 1
}

resolve_project_file() {
  local slug="${1:-${REPO_SLUG:-}}"
  local rel_name="$2"
  local legacy_e2e_suffix="${3:-}"
  [[ -n "$slug" && -n "$rel_name" ]] || return 1

  local local_root="${PROJECT_RULES_DIR:-${GONGCAO_HOME:-${HOME}/.gongcao}/projects}/${slug}"
  local cand=""
  for cand in \
    "${local_root}/${rel_name}" \
    "${SCRIPT_DIR:-}/projects/${slug}/${rel_name}"; do
    if [[ -n "$cand" && -f "$cand" && -s "$cand" ]]; then
      printf '%s' "$cand"
      return 0
    fi
  done

  if [[ -n "$legacy_e2e_suffix" ]]; then
    cand="${GONGCAO_HOME:-${HOME}/.gongcao}/e2e/${slug}.${legacy_e2e_suffix}"
    if [[ -f "$cand" && -s "$cand" ]]; then
      printf '%s' "$cand"
      return 0
    fi
  fi
  return 1
}

workflow_stage_enabled() {
  local target="$1"
  local stages="${WORKFLOW_STAGES-dev,review,e2e,final-gate,release,monitor}"
  local item=""
  local -a list=()
  IFS=',' read -r -a list <<<"$stages"
  for item in "${list[@]}"; do
    item="${item#"${item%%[![:space:]]*}"}"
    item="${item%"${item##*[![:space:]]}"}"
    [[ "$item" == "$target" ]] && return 0
  done
  return 1
}

_gongcao_validate_workflow_stages() {
  local raw="${WORKFLOW_STAGES:-}"
  local item=""
  local -a list=() valid=()
  IFS=',' read -r -a list <<<"$raw"
  for item in "${list[@]}"; do
    item="${item#"${item%%[![:space:]]*}"}"
    item="${item%"${item##*[![:space:]]}"}"
    [[ -n "$item" ]] || continue
    case "$item" in
      dev|review|e2e|final-gate|release|monitor)
        valid+=("$item")
        ;;
      *)
        printf '错误：WORKFLOW_STAGES 包含未知阶段 %q（支持 dev|review|e2e|final-gate|release|monitor）。\n' "$item" >&2
        return 2
        ;;
    esac
  done
  if (( ${#valid[@]} == 0 )); then
    if [[ "${WORKFLOW_PRESET:-}" == "custom" ]]; then
      printf '错误：WORKFLOW_PRESET=custom 必须通过 WORKFLOW_STAGES 显式指定非空阶段列表（支持 dev|review|e2e|final-gate|release|monitor）。\n' >&2
    else
      printf '错误：WORKFLOW_STAGES=%q 未启用任何有效阶段。\n' "$raw" >&2
    fi
    return 2
  fi
  local IFS=','
  WORKFLOW_STAGES="${valid[*]}"
}

load_project_workflow_config() {
  local slug="${1:-${REPO_SLUG:-}}"
  local local_root="${PROJECT_RULES_DIR:-${GONGCAO_HOME:-${HOME}/.gongcao}/projects}/${slug}"

  # 先加载本机覆写（更高优先级），再加载仓库追踪配置（仅填充未设置项）
  if [[ -n "$slug" ]]; then
    _gongcao_parse_env_file "${local_root}/workflow.env"
    if [[ -n "${SCRIPT_DIR:-}" ]]; then
      _gongcao_parse_env_file "${SCRIPT_DIR}/projects/${slug}/workflow.env"
    fi
  fi

  WORKFLOW_PRESET="${WORKFLOW_PRESET:-full-delivery}"
  case "$WORKFLOW_PRESET" in
    full-delivery)
      _gongcao_set_if_unlocked WORKFLOW_STAGES "dev,review,e2e,final-gate,release,monitor"
      ;;
    standard)
      _gongcao_set_if_unlocked WORKFLOW_STAGES "dev,review,e2e,final-gate,monitor"
      ;;
    human-eval)
      _gongcao_set_if_unlocked WORKFLOW_STAGES "dev,review,e2e,final-gate,monitor"
      _gongcao_set_if_unlocked REQUIRE_OWNER_MERGE_APPROVAL "1"
      _gongcao_set_if_unlocked E2E_INLINE_IMAGE_PREVIEWS "1"
      ;;
    fast-track)
      _gongcao_set_if_unlocked WORKFLOW_STAGES "dev,review,final-gate,monitor"
      _gongcao_set_if_unlocked ALLOW_SKIP_E2E "1"
      ;;
    pr-gate)
      _gongcao_set_if_unlocked WORKFLOW_STAGES "review,e2e,final-gate,monitor"
      ;;
    custom)
      # custom 预设不填充默认阶段，必须由 WORKFLOW_STAGES 显式指定并通过校验
      ;;
    *)
      printf '错误：WORKFLOW_PRESET=%q 无效（支持 full-delivery|standard|human-eval|fast-track|pr-gate|custom）。\n' "$WORKFLOW_PRESET" >&2
      return 2
      ;;
  esac
  _gongcao_validate_workflow_stages || return 2

  # 自动解析通用钩子路径（调用方显式指定优先）
  if [[ -n "$slug" ]]; then
    if [[ -z "${WORKTREE_SETUP_CMD:-}" ]]; then
      WORKTREE_SETUP_CMD="$(resolve_project_hook "$slug" "worktree-setup.sh" || true)"
    fi
    if [[ -z "${DEV_GATE_CMD:-}" ]]; then
      DEV_GATE_CMD="$(resolve_project_hook "$slug" "dev-gate.sh" || true)"
    fi
    if [[ -z "${DEV_GATE_CLEANUP_CMD:-}" ]]; then
      DEV_GATE_CLEANUP_CMD="$(resolve_project_hook "$slug" "dev-gate-cleanup.sh" || true)"
    fi
    if [[ -z "${RELEASE_BUILD_CMD:-}" ]]; then
      RELEASE_BUILD_CMD="$(resolve_project_hook "$slug" "release-build.sh" || true)"
    fi
  fi

  # 确定 DEV_GATE_MODE（兼容 simonjiao__airdb 历史默认）
  if [[ -z "${DEV_GATE_MODE:-}" ]]; then
    if [[ "$slug" == "simonjiao__airdb" ]]; then
      DEV_GATE_MODE="airdb-lite"
    elif [[ -n "${DEV_GATE_CMD:-}" ]]; then
      DEV_GATE_MODE="hook"
    else
      DEV_GATE_MODE="none"
    fi
  fi

  export WORKFLOW_PRESET WORKFLOW_STAGES DEV_GATE_MODE \
    WORKTREE_SETUP_CMD DEV_GATE_CMD DEV_GATE_CLEANUP_CMD RELEASE_BUILD_CMD

  _gongcao_set_if_unlocked TASK_BACKEND "hybrid"
  case "${TASK_BACKEND}" in
    github|local|hybrid) ;;
    *)
      printf '错误：TASK_BACKEND=%q 无效（支持 hybrid|github|local）。\n' "$TASK_BACKEND" >&2
      return 2
      ;;
  esac
  if [[ "$TASK_BACKEND" == "local" ]]; then
    _gongcao_set_if_unlocked GIT_FETCH "0"
    _gongcao_set_if_unlocked AUTO_CLONE "0"
  fi
  if [[ -n "${ONCE+x}" ]]; then
    [[ "$ONCE" == "1" ]] || ONCE=0
  fi
  if [[ -n "${ONCE_IDLE_EXIT_CODE+x}" ]]; then
    [[ "$ONCE_IDLE_EXIT_CODE" =~ ^[0-9]+$ ]] || ONCE_IDLE_EXIT_CODE=0
  fi
  export TASK_BACKEND
}

is_local_task_backend() {
  [[ "${TASK_BACKEND:-hybrid}" == "local" ]]
}

is_hybrid_task_backend() {
  [[ "${TASK_BACKEND:-hybrid}" == "hybrid" ]]
}

is_sqlite_task_backend() {
  [[ "${TASK_BACKEND:-hybrid}" == "local" || "${TASK_BACKEND:-hybrid}" == "hybrid" ]]
}

# 按单任务维度动态判断是否需要走远端 Git / GitHub PR / 远端证据分支：
#   - TASK_BACKEND=github -> 一律走远端 (return 0)
#   - TASK_BACKEND=local  -> 一律走本地 (return 1)
#   - TASK_BACKEND=hybrid -> 读取该任务在 SQLite 中的 delivery_mode：github-pr 走远端 (0)，local-* 走本地 (1)
task_uses_remote_git() {
  local task_id="${1:-}"
  case "${TASK_BACKEND:-hybrid}" in
    github) return 0 ;;
    local) return 1 ;;
    hybrid)
      [[ -n "$task_id" && "$task_id" =~ ^[0-9]+$ ]] || return 1
      local task_cli="${SCRIPT_DIR}/task.sh"
      [[ -x "$task_cli" ]] || return 1
      local task_json=""
      task_json="$(GONGCAO_HOME="${GONGCAO_HOME:-${HOME}/.gongcao}" STATE_ROOT="${STATE_ROOT:-}" TASK_ROLE="host" \
        "$task_cli" get "$task_id" 2>/dev/null || true)"
      "${JQ_BIN:-jq}" -e '(.delivery_mode // "local-branch") == "github-pr" or (.source // "") == "github"' >/dev/null 2>&1 <<<"$task_json"
      return $?
      ;;
    *) return 0 ;;
  esac
}

resolve_state_backend() {
  if is_sqlite_task_backend && [[ -x "${SCRIPT_DIR}/local-state.sh" && -x "${SCRIPT_DIR}/task.sh" ]]; then
    GH_STATE_BIN="${SCRIPT_DIR}/local-state.sh"
  else
    GH_STATE_BIN="${SCRIPT_DIR}/gh-state.sh"
  fi
  export GH_STATE_BIN
}

# 解析核心 Agent 循环公共参数（login / run / --once / -h|--help）与 ONCE / ONCE_IDLE_EXIT_CODE 环境变量。
parse_loop_common_args() {
  local usage_cmd="$1"
  shift || true
  LOOP_ACTION="run"
  ONCE="${ONCE:-0}"
  ONCE_IDLE_EXIT_CODE="${ONCE_IDLE_EXIT_CODE:-0}"
  local _arg=""
  for _arg in "$@"; do
    case "$_arg" in
      login) LOOP_ACTION="login" ;;
      run) LOOP_ACTION="run" ;;
      --once)
        ONCE=1
        _GONGCAO_LOCKED_KEYS["ONCE"]=1
        ;;
      -h|--help)
        printf '用法：%s [login|--once]\n' "$usage_cmd"
        exit 0
        ;;
      *)
        printf '用法：%s [login|--once]\n' "$usage_cmd" >&2
        exit 2
        ;;
    esac
  done
  [[ "$ONCE" == "1" ]] || ONCE=0
  [[ "$ONCE_IDLE_EXIT_CODE" =~ ^[0-9]+$ ]] || ONCE_IDLE_EXIT_CODE=0
}

# 单次模式（ONCE=1）下跳过休眠直接干净退出（触发 EXIT trap 释放全部锁与守卫）；常驻模式按原样休眠。
loop_finish_or_sleep() {
  local sleep_sec="$1"
  local once_rc="${2:-0}"
  if [[ "${ONCE:-0}" == "1" ]]; then
    [[ "$once_rc" =~ ^[0-9]+$ ]] || once_rc=0
    exit "$once_rc"
  fi
  "${SLEEP_BIN:-sleep}" "$sleep_sec"
}

render_agent_task_cli_prompt() {
  local stage="$1"
  local task_id="$2"
  [[ -n "$task_id" ]] || return 0
  if ! is_sqlite_task_backend && [[ "${TASK_PROMPT_CLI:-0}" != "1" ]]; then
    return 0
  fi
  local task_cli="${SCRIPT_DIR}/task.sh"
  [[ -x "$task_cli" ]] || return 0
  local env_str="TASK_ROLE=agent-${stage} STATE_ROOT=${STATE_ROOT:-} TASK_DB=${TASK_DB:-${STATE_ROOT:-}/tasks.db} TASK_ARTIFACTS_DIR=${TASK_ARTIFACTS_DIR:-${STATE_ROOT:-}/artifacts}"
  cat <<EOF

## 统一任务读写脚本（不区分本地/远程来源）
当前任务 ID：\`#${task_id}\`（你无需关心任务来自本地还是 GitHub，统一通过以下脚本读写进展、锚定点与产物；状态跃迁与签核锚点由宿主机受控管理）：
- 读取完整上下文与人工反馈：\`${env_str} ${task_cli} context ${task_id} --format md\`
- 查看/写入工作锚定点：\`${env_str} ${task_cli} anchor list ${task_id}\` / \`${env_str} ${task_cli} anchor set ${task_id} <key> <value>\`
- 追加阶段进展：\`${env_str} ${task_cli} progress add ${task_id} --stage ${stage} --summary "<进展摘要>"\`
- 挂载产物（图片/日志/报告）：\`${env_str} ${task_cli} artifact add ${task_id} <file_path> --stage ${stage}\`
EOF
}

run_worktree_setup_hook() {
  local stage="$1"
  local wt_dir="$2"
  local subject_id="${3:-}"
  local head_sha="${4:-}"
  [[ -n "${WORKTREE_SETUP_CMD:-}" ]] || return 0
  if [[ ! -d "$wt_dir" ]]; then
    return 0
  fi
  WT_DIR="$wt_dir" \
  REPO_ROOT="${REPO_ROOT:-}" \
  REPO_SLUG="${REPO_SLUG:-}" \
  GONGCAO_HOME="${GONGCAO_HOME:-${HOME}/.gongcao}" \
  STATE_ROOT="${STATE_ROOT:-}" \
  STAGE="$stage" \
  SUBJECT_ID="$subject_id" \
  HEAD_SHA="$head_sha" \
    bash -lc "$WORKTREE_SETUP_CMD"
}

# 输出供 jq 复用的 MERGE_APPROVERS 白名单规范化与评论作者授权判定定义，
# 供 sync-github.sh 与 final-gate-loop.sh 共用，确保 @user / user 判定一致。
merge_approvers_jq_defs() {
  cat <<'JQ'
def normalize_merge_approver:
  tostring | gsub("^\\s+|\\s+$"; "") | sub("^@+"; "") | ascii_downcase;
def parse_merge_approvers($allowlist):
  ($allowlist // "" | tostring | split(",") | map(normalize_merge_approver) | map(select(length > 0)));
def is_authorized_merge_approver($allowed_users):
  if ($allowed_users | length) > 0 then
    ((.author // "" | normalize_merge_approver) as $a | ($allowed_users | index($a)) != null)
  else
    ((.author_association // "" | ascii_upcase) as $assoc | (["OWNER", "ADMIN", "MAINTAIN", "MEMBER", "COLLABORATOR"] | index($assoc)) != null)
  end;
JQ
}
