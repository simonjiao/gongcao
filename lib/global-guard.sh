# 全局资源治理助手（多项目同时在线共享）：
#   1. 全局 Agent 并发槽位池（flock 信号量，默认 GLOBAL_MAX_AGENTS=3）
#   2. 账号级共享配额冷却（按 engine + profile 目录哈希共享至 ~/.gongcao/quota/）
#   3. 宿主机排他资源锁（如 E2E_RESOURCE_GROUP=gpu / docker）

_GLOBAL_AGENT_SLOT_FD=""
_GLOBAL_AGENT_SLOT_NUM=""
_GLOBAL_AGENT_SLOT_OWNER_FILE=""
_GLOBAL_AGENT_SLOT_LAST_WAIT_SEC=0
_GLOBAL_RESOURCE_FD=""
_GLOBAL_RESOURCE_OWNER_FILE=""
_GLOBAL_RESOURCE_LAST_WAIT_SEC=0

_global_guard_resolve_bin() {
  local name="$1"
  local sp="${SEARCH_PATH:-${PATH}:/home/linuxbrew/.linuxbrew/bin:/usr/local/bin:/usr/bin:/bin:${HOME}/.local/bin}"
  local resolved=""
  resolved="$(PATH="$sp" type -P "$name" 2>/dev/null || true)"
  [[ -n "$resolved" && -x "$resolved" ]] || return 1
  printf '%s' "$resolved"
}

_global_guard_locks_dir() {
  printf '%s/locks' "${GONGCAO_HOME:-${HOME}/.gongcao}"
}

_global_guard_quota_dir() {
  printf '%s/quota' "${GONGCAO_HOME:-${HOME}/.gongcao}"
}

_global_guard_profile_hash() {
  local profile_dir="$1"
  local norm="$profile_dir"
  if [[ -d "$profile_dir" ]]; then
    norm="$(cd -- "$profile_dir" 2>/dev/null && pwd -P || printf '%s' "$profile_dir")"
  fi
  local sha_bin=""
  sha_bin="$(_global_guard_resolve_bin sha256sum || true)"
  if [[ -n "$sha_bin" ]]; then
    printf '%s' "$norm" | "$sha_bin" | awk '{print substr($1,1,12)}'
  else
    printf '%s' "$norm" | cksum | awk '{print $1}'
  fi
}

# ==============================================================================
# 1. 账号级共享配额冷却
# ==============================================================================

global_quota_file() {
  local engine="$1"
  local profile_dir="$2"
  local qdir="" h=""
  qdir="$(_global_guard_quota_dir)"
  h="$(_global_guard_profile_hash "$profile_dir")"
  printf '%s/%s-%s.reset_until' "$qdir" "$engine" "$h"
}

# 读取本地与共享配额冷却文件，返回较大且尚未过期的 Unix epoch（无冷却返回 0）。
global_quota_get_reset_epoch() {
  local engine="$1"
  local profile_dir="$2"
  local local_file="${3:-}"
  local now_epoch="" date_bin=""
  date_bin="$(_global_guard_resolve_bin date || true)"
  now_epoch="$("${date_bin:-date}" '+%s')"

  local shared_file=""
  shared_file="$(global_quota_file "$engine" "$profile_dir")"

  # 若触发源项目自身的本地冷却文件已被人工删除，同步清除其对应的共享冷却文件
  if [[ -n "$local_file" && ! -e "$local_file" && -s "$shared_file" && -f "${shared_file}.meta" ]]; then
    local _m_line="" _m_local=""
    while IFS= read -r _m_line; do
      [[ "$_m_line" == local_file=* ]] && _m_local="${_m_line#local_file=}"
    done < "${shared_file}.meta"
    if [[ -n "$_m_local" && "$_m_local" == "$local_file" ]]; then
      : > "$shared_file" 2>/dev/null || true
      rm -f "${shared_file}.meta" 2>/dev/null || true
    fi
  fi

  local max_ep=0 raw="" f=""
  for f in "$local_file" "$shared_file"; do
    [[ -n "$f" && -s "$f" ]] || continue
    raw=""
    IFS= read -r raw < "$f" || true
    raw="${raw#"${raw%%[![:space:]]*}"}"
    raw="${raw%"${raw##*[![:space:]]}"}"
    if [[ "$raw" =~ ^[0-9]+$ ]]; then
      if (( raw > now_epoch )); then
        (( raw > max_ep )) && max_ep="$raw"
      else
        : > "$f" 2>/dev/null || true
      fi
    fi
  done

  printf '%s' "$max_ep"
}

# 记录配额冷却截止时间：同时写入单项目文件（向后兼容）与账号级共享文件。
global_quota_record() {
  local engine="$1"
  local profile_dir="$2"
  local reset_epoch="$3"
  local local_file="${4:-}"
  [[ "$reset_epoch" =~ ^[0-9]+$ ]] || return 1

  local mkdir_bin="" mv_bin="" date_bin=""
  mkdir_bin="$(_global_guard_resolve_bin mkdir)" || return 1
  mv_bin="$(_global_guard_resolve_bin mv)" || return 1
  date_bin="$(_global_guard_resolve_bin date || true)"

  local qdir="" shared_file=""
  qdir="$(_global_guard_quota_dir)"
  "$mkdir_bin" -p "$qdir"
  shared_file="$(global_quota_file "$engine" "$profile_dir")"

  local f="" prev_raw="" eff="$reset_epoch" tmp=""
  for f in "$local_file" "$shared_file"; do
    [[ -n "$f" ]] || continue
    eff="$reset_epoch"
    if [[ -s "$f" ]]; then
      prev_raw=""
      IFS= read -r prev_raw < "$f" || true
      prev_raw="${prev_raw#"${prev_raw%%[![:space:]]*}"}"
      prev_raw="${prev_raw%"${prev_raw##*[![:space:]]}"}"
      if [[ "$prev_raw" =~ ^[0-9]+$ ]] && (( prev_raw > eff )); then
        eff="$prev_raw"
      fi
    fi
    "$mkdir_bin" -p "${f%/*}" 2>/dev/null || true
    tmp="${f}.tmp.$$"
    printf '%s\n' "$eff" > "$tmp"
    "$mv_bin" -f "$tmp" "$f"
  done

  local now_ts=""
  now_ts="$("${date_bin:-date}" '+%F %T' 2>/dev/null || printf 'now')"
  cat > "${shared_file}.meta" 2>/dev/null <<EOF || true
engine=${engine}
profile=${profile_dir}
source_repo=${REPO_SLUG:-${REPO:-unknown}}
local_file=${local_file}
reset_until=${eff}
updated_at=${now_ts}
EOF
}

global_quota_clear() {
  local engine="$1"
  local profile_dir="$2"
  local local_file="${3:-}"
  local shared_file=""
  shared_file="$(global_quota_file "$engine" "$profile_dir")"
  [[ -n "$local_file" && -f "$local_file" ]] && : > "$local_file" 2>/dev/null || true
  [[ -f "$shared_file" ]] && : > "$shared_file" 2>/dev/null || true
  rm -f "${shared_file}.meta" 2>/dev/null || true
}

global_quota_status_summary() {
  local qdir="" date_bin="" now_epoch=""
  qdir="$(_global_guard_quota_dir)"
  [[ -d "$qdir" ]] || return 0
  date_bin="$(_global_guard_resolve_bin date || true)"
  now_epoch="$("${date_bin:-date}" '+%s')"

  local f="" raw="" remain=0 eng="" src="" line=""
  for f in "$qdir"/*.reset_until; do
    [[ -s "$f" ]] || continue
    raw=""
    IFS= read -r raw < "$f" || true
    raw="${raw#"${raw%%[![:space:]]*}"}"
    raw="${raw%"${raw##*[![:space:]]}"}"
    [[ "$raw" =~ ^[0-9]+$ ]] || continue
    if (( raw > now_epoch )); then
      remain=$((raw - now_epoch))
      eng="${f##*/}"
      eng="${eng%%-*}"
      src=""
      if [[ -f "${f}.meta" ]]; then
        while IFS= read -r line; do
          [[ "$line" == source_repo=* ]] && src="${line#source_repo=}"
        done < "${f}.meta"
      fi
      printf '%s(剩余%ss, 触发源=%s)\n' "$eng" "$remain" "${src:-unknown}"
    fi
  done
}

# ==============================================================================
# 2. 全局 Agent 并发槽位池（flock 信号量）
# ==============================================================================

global_agent_slot_try_acquire() {
  local stage_label="${1:-agent}" max_slots="${2:-${GLOBAL_MAX_AGENTS:-3}}" repo_label="${3:-${REPO_SLUG:-${REPO:-unknown}}}"
  [[ "$max_slots" =~ ^[0-9]+$ ]] || max_slots=3
  if (( max_slots <= 0 )); then
    _GLOBAL_AGENT_SLOT_FD=""; _GLOBAL_AGENT_SLOT_NUM=""; _GLOBAL_AGENT_SLOT_OWNER_FILE=""; return 0
  fi
  [[ "${GONGCAO_SLOT_PREACQUIRED:-0}" == "1" || -n "${_GLOBAL_AGENT_SLOT_FD:-}" ]] && return 0

  local flock_bin="" mkdir_bin="" date_bin="" locks_dir="" slot=1 lock_path="" fd="" now_ts=""
  flock_bin="$(_global_guard_resolve_bin flock || true)"
  mkdir_bin="$(_global_guard_resolve_bin mkdir || true)"
  date_bin="$(_global_guard_resolve_bin date || true)"
  [[ -n "$flock_bin" && -n "$mkdir_bin" ]] || return 0
  locks_dir="$(_global_guard_locks_dir)"
  "$mkdir_bin" -p "$locks_dir"
  while (( slot <= max_slots )); do
    lock_path="${locks_dir}/agent-slot-${slot}.lock"
    exec {fd}>>"$lock_path"
    if "$flock_bin" -n "$fd"; then
      _GLOBAL_AGENT_SLOT_FD="$fd"
      _GLOBAL_AGENT_SLOT_NUM="$slot"
      _GLOBAL_AGENT_SLOT_OWNER_FILE="${locks_dir}/agent-slot-${slot}.owner"
      now_ts="$("${date_bin:-date}" '+%F %T' 2>/dev/null || printf 'now')"
      printf 'pid=%s repo=%s stage=%s since=%s\n' "$$" "$repo_label" "$stage_label" "$now_ts" > "$_GLOBAL_AGENT_SLOT_OWNER_FILE" 2>/dev/null || true
      return 0
    fi
    { exec {fd}>&-; } 2>/dev/null || true
    slot=$((slot + 1))
  done
  return 1
}

global_agent_slot_acquire() {
  local stage_label="${1:-agent}" max_slots="${GLOBAL_MAX_AGENTS:-3}"
  [[ "$max_slots" =~ ^[0-9]+$ ]] || max_slots=3
  _GLOBAL_AGENT_SLOT_LAST_WAIT_SEC=0
  local sleep_bin="" date_bin="" poll_sec="${GLOBAL_SLOT_POLL_SEC:-3}" announced=0 wait_ticks=0 now_ts="" wait_t0=$SECONDS
  sleep_bin="$(_global_guard_resolve_bin sleep || true)"
  date_bin="$(_global_guard_resolve_bin date || true)"
  while true; do
    if global_agent_slot_try_acquire "$stage_label" "$max_slots"; then
      if (( wait_ticks > 0 )); then
        _GLOBAL_AGENT_SLOT_LAST_WAIT_SEC=$((SECONDS - wait_t0))
      fi
      if (( announced == 1 )); then
        now_ts="$("${date_bin:-date}" '+%F %T' 2>/dev/null || printf 'now')"
        printf '[%s] [global-guard] 已获取全局 Agent 槽位 %d/%d (%s)，继续执行。\n' \
          "$now_ts" "${_GLOBAL_AGENT_SLOT_NUM:-1}" "$max_slots" "$stage_label" >&2
      fi
      return 0
    fi
    if (( announced == 0 || wait_ticks % 20 == 0 )); then
      now_ts="$("${date_bin:-date}" '+%F %T' 2>/dev/null || printf 'now')"
      printf '[%s] [global-guard] 全局 Agent 槽位已满 (%d/%d)，等待空闲槽位 (%s)...\n' \
        "$now_ts" "$max_slots" "$max_slots" "$stage_label" >&2
      announced=1
    fi
    wait_ticks=$((wait_ticks + 1))
    "${sleep_bin:-sleep}" "$poll_sec"
  done
}

global_agent_slot_release() {
  if [[ -n "${_GLOBAL_AGENT_SLOT_OWNER_FILE:-}" ]]; then
    rm -f "$_GLOBAL_AGENT_SLOT_OWNER_FILE" 2>/dev/null || true
    _GLOBAL_AGENT_SLOT_OWNER_FILE=""
  fi
  if [[ -n "${_GLOBAL_AGENT_SLOT_FD:-}" ]]; then
    { exec {_GLOBAL_AGENT_SLOT_FD}>&-; } 2>/dev/null || true
    _GLOBAL_AGENT_SLOT_FD=""
    _GLOBAL_AGENT_SLOT_NUM=""
  fi
}

global_agent_slots_free_count() {
  local max_slots="${1:-${GLOBAL_MAX_AGENTS:-3}}" summary="" ratio="" used=0 free=0
  [[ "$max_slots" =~ ^[0-9]+$ ]] || max_slots=3
  (( max_slots <= 0 )) && { printf '999\n'; return 0; }
  summary="$(global_agent_slots_summary "$max_slots")"
  ratio="${summary%% *}"; used="${ratio%%/*}"
  [[ "$used" =~ ^[0-9]+$ ]] || used=0
  free=$((max_slots - used)); (( free < 0 )) && free=0
  printf '%d\n' "$free"
}

global_agent_slot_has_stage() {
  [[ -n "${1:-}" && "$(global_agent_slots_summary "${2:-${GLOBAL_MAX_AGENTS:-3}}")" == *" stage=${1}"* ]]
}

# 非阻塞探测当前槽位占用情况，输出 "<used>/<max> [details...]"
global_agent_slots_summary() {
  local max_slots="${1:-${GLOBAL_MAX_AGENTS:-3}}"
  [[ "$max_slots" =~ ^[0-9]+$ ]] || max_slots=3
  if (( max_slots <= 0 )); then
    printf '0/unlimited\n'
    return 0
  fi

  local flock_bin="" locks_dir=""
  flock_bin="$(_global_guard_resolve_bin flock || true)"
  locks_dir="$(_global_guard_locks_dir)"
  if [[ -z "$flock_bin" || ! -d "$locks_dir" ]]; then
    printf '0/%d\n' "$max_slots"
    return 0
  fi

  local used=0 slot=1 lock_path="" owner_file="" owner_info="" details="" fd=""
  while (( slot <= max_slots )); do
    lock_path="${locks_dir}/agent-slot-${slot}.lock"
    if [[ -f "$lock_path" ]]; then
      exec {fd}>>"$lock_path"
      if "$flock_bin" -n "$fd"; then
        { exec {fd}>&-; } 2>/dev/null || true
      else
        { exec {fd}>&-; } 2>/dev/null || true
        used=$((used + 1))
        owner_file="${locks_dir}/agent-slot-${slot}.owner"
        owner_info=""
        [[ -f "$owner_file" ]] && owner_info="$(cat "$owner_file" 2>/dev/null || true)"
        if [[ -n "$owner_info" ]]; then
          details+="slot-${slot}(${owner_info}) "
        else
          details+="slot-${slot}(busy) "
        fi
      fi
    fi
    slot=$((slot + 1))
  done

  details="${details% }"
  if [[ -n "$details" ]]; then
    printf '%d/%d [%s]\n' "$used" "$max_slots" "$details"
  else
    printf '%d/%d\n' "$used" "$max_slots"
  fi
}

# ==============================================================================
# 3. 宿主机排他资源锁（如 gpu / docker）
# ==============================================================================

global_resource_lock_acquire() {
  local group="${1:-${E2E_RESOURCE_GROUP:-}}"
  local stage_label="${2:-e2e}"
  _GLOBAL_RESOURCE_LAST_WAIT_SEC=0
  [[ -n "$group" && "$group" != "none" ]] || return 0

  if [[ -n "${_GLOBAL_RESOURCE_FD:-}" ]]; then
    return 0
  fi

  local flock_bin="" mkdir_bin="" date_bin=""
  flock_bin="$(_global_guard_resolve_bin flock || true)"
  mkdir_bin="$(_global_guard_resolve_bin mkdir || true)"
  date_bin="$(_global_guard_resolve_bin date || true)"
  [[ -n "$flock_bin" && -n "$mkdir_bin" ]] || return 0

  local locks_dir="" safe_group="" lock_path="" fd="" now_ts=""
  locks_dir="$(_global_guard_locks_dir)"
  "$mkdir_bin" -p "$locks_dir"
  safe_group="${group//[^a-zA-Z0-9._-]/_}"
  lock_path="${locks_dir}/resource-${safe_group}.lock"

  exec {fd}>>"$lock_path"
  if ! "$flock_bin" -n "$fd"; then
    local wait_t0=$SECONDS
    now_ts="$("${date_bin:-date}" '+%F %T' 2>/dev/null || printf 'now')"
    printf '[%s] [global-guard] 宿主机资源组 %s 已被占用，等待释放 (%s)...\n' \
      "$now_ts" "$group" "$stage_label" >&2
    "$flock_bin" -x "$fd"
    _GLOBAL_RESOURCE_LAST_WAIT_SEC=$((SECONDS - wait_t0))
  fi

  _GLOBAL_RESOURCE_FD="$fd"
  _GLOBAL_RESOURCE_OWNER_FILE="${locks_dir}/resource-${safe_group}.owner"
  now_ts="$("${date_bin:-date}" '+%F %T' 2>/dev/null || printf 'now')"
  printf 'pid=%s repo=%s stage=%s group=%s since=%s\n' \
    "$$" "${REPO_SLUG:-${REPO:-unknown}}" "$stage_label" "$group" "$now_ts" > "$_GLOBAL_RESOURCE_OWNER_FILE" 2>/dev/null || true
}

# 非阻塞探测宿主机排他资源组是否正被占用（0=busy，1=free）。
global_resource_lock_is_busy() {
  local group="${1:-${E2E_RESOURCE_GROUP:-}}" flock_bin="" lock_path="" fd=""
  [[ -n "$group" && "$group" != "none" ]] || return 1
  flock_bin="$(_global_guard_resolve_bin flock || true)"
  lock_path="$(_global_guard_locks_dir)/resource-${group//[^a-zA-Z0-9._-]/_}.lock"
  [[ -n "$flock_bin" && -f "$lock_path" ]] || return 1
  exec {fd}>>"$lock_path"
  if "$flock_bin" -n "$fd"; then { exec {fd}>&-; } 2>/dev/null || true; return 1; fi
  { exec {fd}>&-; } 2>/dev/null || true
  return 0
}

global_resource_lock_release() {
  if [[ -n "${_GLOBAL_RESOURCE_OWNER_FILE:-}" ]]; then
    rm -f "$_GLOBAL_RESOURCE_OWNER_FILE" 2>/dev/null || true
    _GLOBAL_RESOURCE_OWNER_FILE=""
  fi
  if [[ -n "${_GLOBAL_RESOURCE_FD:-}" ]]; then
    { exec {_GLOBAL_RESOURCE_FD}>&-; } 2>/dev/null || true
    _GLOBAL_RESOURCE_FD=""
  fi
}

global_release_all_guards() {
  global_agent_slot_release
  global_resource_lock_release
}

# 获取全局 Agent 并发槽位执行命令（屏蔽子进程继承锁 fd），返回命令退出码并立即释放槽位。
global_run_with_agent_slot() {
  local stage_label="$1"
  shift
  local rc=0
  global_agent_slot_acquire "$stage_label"
  if [[ -n "${_GLOBAL_AGENT_SLOT_FD:-}" && -n "${_GLOBAL_RESOURCE_FD:-}" ]]; then
    "$@" {_GLOBAL_AGENT_SLOT_FD}>&- {_GLOBAL_RESOURCE_FD}>&- || rc=$?
  elif [[ -n "${_GLOBAL_AGENT_SLOT_FD:-}" ]]; then
    "$@" {_GLOBAL_AGENT_SLOT_FD}>&- || rc=$?
  elif [[ -n "${_GLOBAL_RESOURCE_FD:-}" ]]; then
    "$@" {_GLOBAL_RESOURCE_FD}>&- || rc=$?
  else
    "$@" || rc=$?
  fi
  global_agent_slot_release
  return "$rc"
}
