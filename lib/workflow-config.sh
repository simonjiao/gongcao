# 通用项目工作流配置与插件钩子加载助手。
# 优先级（高 -> 低）：
#   1) 调用方已显式导出的环境变量（含命令行前缀）
#   2) 本机私有覆写：${PROJECT_RULES_DIR:-${GONGCAO_HOME}/projects}/<repo_slug>/workflow.env
#   3) 仓库追踪配置：${SCRIPT_DIR}/projects/<repo_slug>/workflow.env
#   4) WORKFLOW_PRESET 预设默认值
#   5) 脚本内置默认值

declare -gA _GONGCAO_LOCKED_KEYS=()

_gongcao_snapshot_caller_env() {
  local _k=""
  while IFS= read -r _k; do
    [[ "$_k" =~ ^[A-Z][A-Z0-9_]*$ ]] || continue
    case "$_k" in
      BASH*|FUNCNAME|GROUPS|HIST*|HOME|HOSTNAME|HOSTTYPE|IFS|LANG|LC_*|LINENO|LOGNAME|MACHTYPE|MAIL*|OLDPWD|OPTARG|OPTIND|OSTYPE|PATH|PIPESTATUS|PPID|PS*|PWD|RANDOM|SECONDS|SHELL*|SHLVL|TERM|UID|EUID|USER|_|SCRIPT_DIR|GH_STATE_BIN|SEARCH_PATH|ENGINE_NAME|*_BIN)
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
  local stages="${WORKFLOW_STAGES:-dev,review,e2e,final-gate,release,monitor}"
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
      _gongcao_set_if_unlocked WORKFLOW_STAGES "dev,review,e2e,final-gate,monitor"
      ;;
    *)
      printf '错误：WORKFLOW_PRESET=%q 无效（支持 full-delivery|standard|human-eval|fast-track|pr-gate|custom）。\n' "$WORKFLOW_PRESET" >&2
      return 2
      ;;
  esac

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
