#!/usr/bin/bash
set -euo pipefail

# 跨项目通用 Worker 池调度器：pool-worker.sh <dev|review|e2e|final-gate|maintenance|monitor> [--once]
AUTO_RELOAD_ORIG_ARGS=("$@")
SCRIPT_DIR="$(cd -- "$([[ "${BASH_SOURCE[0]}" == */* ]] && printf '%s' "${BASH_SOURCE[0]%/*}" || printf '.')" && pwd)"
source "${SCRIPT_DIR}/lib/workflow-config.sh"
[[ -f "${SCRIPT_DIR}/lib/global-guard.sh" ]] && source "${SCRIPT_DIR}/lib/global-guard.sh"
if [[ -f "${SCRIPT_DIR}/lib/auto-reload.sh" ]]; then source "${SCRIPT_DIR}/lib/auto-reload.sh"
else auto_reload_init() { :; }; auto_reload_check_and_exec() { :; }; fi

SEARCH_PATH="${PATH}:/home/linuxbrew/.linuxbrew/bin:/usr/local/bin:/usr/bin:/bin:${HOME}/.local/bin"
resolve_bin() {
  local r=""
  r="$(PATH="$SEARCH_PATH" type -P "$1" 2>/dev/null || true)"
  [[ -n "$r" && -x "$r" ]] || { printf '错误：缺少必需命令 %s\n' "$1" >&2; exit 1; }
  printf '%s' "$r"
}
BASH_BIN="$(resolve_bin bash)"; JQ_BIN="$(resolve_bin jq)"; ENV_BIN="$(resolve_bin env)"
DATE_BIN="$(resolve_bin date)"; SLEEP_BIN="$(resolve_bin sleep)"; MKDIR_BIN="$(resolve_bin mkdir)"
FLOCK_BIN="$(resolve_bin flock)"
GIT_BIN="$(PATH="$SEARCH_PATH" type -P git 2>/dev/null || true)"
PYTHON3_BIN="$(PATH="$SEARCH_PATH" type -P python3 2>/dev/null || true)"

ROLE=""; ONCE="${ONCE:-0}"
for _arg in "$@"; do
  case "$_arg" in
    dev|review|e2e|final-gate|maintenance|monitor) [[ -z "$ROLE" ]] || { printf '错误：重复指定角色 %q。\n' "$_arg" >&2; exit 2; }; ROLE="$_arg" ;;
    --once) ONCE=1 ;;
    -h|--help) printf '用法: pool-worker.sh <dev|review|e2e|final-gate|maintenance|monitor> [--once]\n'; exit 0 ;;
    *) printf '错误：未知参数 %q。\n' "$_arg" >&2; exit 2 ;;
  esac
done
[[ -n "$ROLE" ]] || { printf '用法: pool-worker.sh <dev|review|e2e|final-gate|maintenance|monitor> [--once]\n' >&2; exit 2; }
[[ "$ONCE" == "1" ]] || ONCE=0

GONGCAO_HOME="${GONGCAO_HOME:-${HOME}/.gongcao}"; FLEET_CONFIG="${FLEET_CONFIG:-${GONGCAO_HOME}/fleet.json}"
HARD_MAX_ONLINE_PROJECTS=3; POOL_WORKER_ID="${POOL_WORKER_ID:-1}"
POOL_POLL_INTERVAL="${POOL_POLL_INTERVAL:-15}"; POOL_MAINT_INTERVAL="${POOL_MAINT_INTERVAL:-45}"
POOL_CLEANUP_INTERVAL="${POOL_CLEANUP_INTERVAL:-300}"; [[ "$POOL_CLEANUP_INTERVAL" =~ ^[0-9]+$ ]] || POOL_CLEANUP_INTERVAL=300
POOL_BUSY_PAUSE_SEC="${POOL_BUSY_PAUSE_SEC:-1}"; POOL_DOWNSTREAM_PRIORITY="${POOL_DOWNSTREAM_PRIORITY:-1}"
ONCE_IDLE_EXIT_CODE="${ONCE_IDLE_EXIT_CODE:-10}"; [[ "$ONCE_IDLE_EXIT_CODE" =~ ^[0-9]+$ ]] || ONCE_IDLE_EXIT_CODE=10
POOL_RR_STATE_FILE="${POOL_RR_STATE_FILE:-${GONGCAO_HOME}/state/.pool-rr-${ROLE}.cursor}"

_CALLER_GLOBAL_MAX_AGENTS="${GLOBAL_MAX_AGENTS:-}"; _CALLER_MAX_ONLINE_PROJECTS="${MAX_ONLINE_PROJECTS:-}"
_CALLER_WORKFLOW_PRESET="${WORKFLOW_PRESET:-}"; _CALLER_WORKFLOW_STAGES="${WORKFLOW_STAGES:-}"
_CALLER_TASK_BACKEND="${TASK_BACKEND:-}"; _CALLER_BASE_BRANCH="${BASE_BRANCH:-}"; _CALLER_MERGE_APPROVERS="${MERGE_APPROVERS:-}"
_CALLER_AGY_FALLBACK_CHAIN="${AGY_FALLBACK_CHAIN:-}"; _CALLER_REVIEW_FALLBACK_CHAIN="${REVIEW_FALLBACK_CHAIN:-}"; _CALLER_FINAL_GATE_FALLBACK_CHAIN="${FINAL_GATE_FALLBACK_CHAIN:-}"
_ACTIVE_CHILD_PID=""; _ACTIVE_SLEEP_PID=""; _SHUTDOWN_REQUESTED=0
on_pool_signal() {
  local sig="$1"
  _SHUTDOWN_REQUESTED=1
  if [[ -n "${_ACTIVE_SLEEP_PID:-}" ]] && kill -0 "$_ACTIVE_SLEEP_PID" 2>/dev/null; then
    kill -TERM "$_ACTIVE_SLEEP_PID" 2>/dev/null || true; wait "$_ACTIVE_SLEEP_PID" 2>/dev/null || true
  fi
  if [[ -n "${_ACTIVE_CHILD_PID:-}" ]] && kill -0 "$_ACTIVE_CHILD_PID" 2>/dev/null; then
    [[ "$sig" == "INT" && -z "$PYTHON3_BIN" ]] && kill -TERM "$_ACTIVE_CHILD_PID" 2>/dev/null || kill "-${sig}" "$_ACTIVE_CHILD_PID" 2>/dev/null || true
    wait "$_ACTIVE_CHILD_PID" 2>/dev/null || true
  fi
  global_release_all_guards; [[ "$sig" == "INT" ]] && exit 130 || exit 143
}
trap 'on_pool_signal INT' INT; trap 'on_pool_signal TERM' TERM; trap 'global_release_all_guards' EXIT
normalize_repo_slug() { local s="${1//\//__}"; printf '%s' "${s//[^a-zA-Z0-9._-]/_}"; }
stages_include() { [[ ",${1}," == *",${2},"* ]]; }
is_git_repo_dir() { [[ -n "${1:-}" && -d "$1" ]] && { [[ -e "${1}/.git" ]] || { [[ -n "$GIT_BIN" ]] && "$GIT_BIN" -C "$1" rev-parse --git-dir >/dev/null 2>&1; }; }; }
sleep_interruptible() { "$SLEEP_BIN" "$1" & _ACTIVE_SLEEP_PID=$!; wait "$_ACTIVE_SLEEP_PID" 2>/dev/null || true; _ACTIVE_SLEEP_PID=""; }

# 支持 SIGINT/SIGTERM 透传：通过 python3 恢复后台作业 SIGINT 为 SIG_DFL
run_child_wait() {
  local close_slot_fd="${1:-0}" rc=0; shift
  local -a exec_cmd=("$@")
  [[ -n "$PYTHON3_BIN" ]] && exec_cmd=("$PYTHON3_BIN" -B -c 'import os,signal,sys; signal.signal(signal.SIGINT, signal.SIG_DFL); os.execvp(sys.argv[1], sys.argv[1:])' "${exec_cmd[@]}")
  if [[ "$close_slot_fd" == "1" && -n "${_GLOBAL_AGENT_SLOT_FD:-}" ]]; then "${exec_cmd[@]}" {_GLOBAL_AGENT_SLOT_FD}>&- &
  else "${exec_cmd[@]}" & fi
  _ACTIVE_CHILD_PID=$!; wait "$_ACTIVE_CHILD_PID" || rc=$?; _ACTIVE_CHILD_PID=""
  return "$rc"
}

resolve_dispatch_runtime_dir() {
  local req="${1:-}" pair="" tag="" sha="" rdir=""
  if [[ "${AUTO_RELOAD_ENABLED:-1}" == "1" && -n "${GONGCAO_SOURCE_DIR:-}" && -d "${GONGCAO_SOURCE_DIR}" ]] && declare -F auto_reload_resolve_tag >/dev/null 2>&1; then
    if pair="$(auto_reload_resolve_tag "$GONGCAO_SOURCE_DIR" "${AUTO_RELOAD_TAG:-v*}" 2>/dev/null)"; then
      tag="${pair%%$'\t'*}"; sha="${pair#*$'\t'}"
      if [[ -n "$tag" && -n "$sha" ]] && rdir="$(auto_reload_materialize "$GONGCAO_SOURCE_DIR" "$tag" "$sha" "${GONGCAO_RELEASES_DIR:-${GONGCAO_HOME}/runtime-releases}" "$req" 2>/dev/null)" && [[ -d "$rdir" ]]; then
        printf '%s' "$rdir"; return 0
      fi
    fi
  fi
  printf '%s' "$SCRIPT_DIR"
}

POOL_PROJECT_UNSET_KEYS=(REPO REPO_SLUG REPO_DIR REPO_NAME STATE_ROOT WORKTREE_ROOT SESSIONS_ROOT TMP_ROOT ACTIVITY_LOG TASK_DB TASK_ARTIFACTS_DIR DEV_WORKER_ID DEV_CONCURRENCY MAX_INFLIGHT_PRS E2E_RESOURCE_GROUP E2E_ENV_FILE E2E_PREFLIGHT_CMD E2E_PREPARE_CMD E2E_CLEANUP_CMD E2E_ON_CRASH_CLEANUP_CMD E2E_TIMEOUT E2E_INLINE_IMAGE_PREVIEWS E2E_MAX_INLINE_IMAGES DEV_GATE_MODE DEV_GATE_CMD DEV_GATE_CLEANUP_CMD WORKTREE_SETUP_CMD RELEASE_BUILD_CMD RELEASE_ACCEPTANCE_RUNNER DIFF_QA_GLOBS DIFF_TEST_GLOBS DIFF_DOCS_GLOBS ALLOW_SKIP_E2E REQUIRE_OWNER_MERGE_APPROVAL AUTO_MERGE HOLD_MERGE_LABEL MERGE_APPROVERS BASE_BRANCH DEV_EXTRA_ADD_DIRS REVIEW_EXTRA_ADD_DIRS WORKFLOW_PRESET WORKFLOW_STAGES TASK_BACKEND AGY_FALLBACK_CHAIN REVIEW_FALLBACK_CHAIN FINAL_GATE_FALLBACK_CHAIN)

build_project_env_args() {
  local item_json="$1" eff_max_agents="$2" preacq="${3:-0}"
  local -n _out_ref="$4"
  local repo="" slug="" uk="" cp="" cv="" k="" v=""
  repo="$("$JQ_BIN" -r '.repo' <<<"$item_json")"; slug="$(normalize_repo_slug "$repo")"
  _out_ref=()
  for uk in "${POOL_PROJECT_UNSET_KEYS[@]}"; do _out_ref+=(-u "$uk"); done
  [[ "$preacq" == "1" ]] || _out_ref+=(-u "GONGCAO_SLOT_PREACQUIRED")
  [[ -n "$_CALLER_WORKFLOW_PRESET" ]] && _out_ref+=("WORKFLOW_PRESET=${_CALLER_WORKFLOW_PRESET}")
  [[ -n "$_CALLER_WORKFLOW_STAGES" ]] && _out_ref+=("WORKFLOW_STAGES=${_CALLER_WORKFLOW_STAGES}")
  [[ -n "$_CALLER_TASK_BACKEND" ]] && _out_ref+=("TASK_BACKEND=${_CALLER_TASK_BACKEND}")
  [[ -n "$_CALLER_BASE_BRANCH" ]] && _out_ref+=("BASE_BRANCH=${_CALLER_BASE_BRANCH}")
  [[ -n "$_CALLER_MERGE_APPROVERS" ]] && _out_ref+=("MERGE_APPROVERS=${_CALLER_MERGE_APPROVERS}")
  [[ -n "$_CALLER_AGY_FALLBACK_CHAIN" ]] && _out_ref+=("AGY_FALLBACK_CHAIN=${_CALLER_AGY_FALLBACK_CHAIN}")
  [[ -n "$_CALLER_REVIEW_FALLBACK_CHAIN" ]] && _out_ref+=("REVIEW_FALLBACK_CHAIN=${_CALLER_REVIEW_FALLBACK_CHAIN}")
  [[ -n "$_CALLER_FINAL_GATE_FALLBACK_CHAIN" ]] && _out_ref+=("FINAL_GATE_FALLBACK_CHAIN=${_CALLER_FINAL_GATE_FALLBACK_CHAIN}")
  _out_ref+=("GONGCAO_HOME=${GONGCAO_HOME}" "FLEET_CONFIG=${FLEET_CONFIG}" "REPO=${repo}" "REPO_SLUG=${slug}" \
    "GLOBAL_MAX_AGENTS=${eff_max_agents}" "ONCE=1" "ONCE_IDLE_EXIT_CODE=${ONCE_IDLE_EXIT_CODE}")
  [[ "$preacq" == "1" ]] && _out_ref+=("GONGCAO_SLOT_PREACQUIRED=1")
  for cp in "repo_dir:REPO_DIR" "base_branch:BASE_BRANCH" "resource_group:E2E_RESOURCE_GROUP"; do
    cv="$("$JQ_BIN" -r --arg f "${cp%%:*}" '.[$f] // empty' <<<"$item_json")"
    [[ -n "$cv" ]] && _out_ref+=("${cp#*:}=${cv}")
  done
  while IFS=$'\t' read -r k v; do
    [[ -n "$k" && "$k" =~ ^[A-Z][A-Z0-9_]*$ ]] && _out_ref+=("${k}=${v}")
  done < <("$JQ_BIN" -r '(.env // {}) | to_entries[] | [.key, (.value | tostring)] | @tsv' <<<"$item_json")
}

inspect_project_meta() {
  local item_json="$1" runtime_dir="$2" eff_max_agents="$3"
  local -a env_args=()
  build_project_env_args "$item_json" "$eff_max_agents" "0" env_args
  "$ENV_BIN" "${env_args[@]}" "$BASH_BIN" -c '
    set -euo pipefail; SCRIPT_DIR="$1"; PY_BIN="$2"
    source "${SCRIPT_DIR}/lib/workflow-config.sh"
    load_project_workflow_config "$REPO_SLUG" >/dev/null 2>&1 || exit 2
    state_root="${STATE_ROOT:-${GONGCAO_HOME}/state/${REPO_SLUG}}"
    repos_root="${REPOS_ROOT:-${GONGCAO_HOME}/repos}"; repo_dir="${REPO_DIR:-}"
    if [[ -z "$repo_dir" ]]; then
      short="${REPO##*/}"; short="${short//[^a-zA-Z0-9._-]/_}"
      if [[ -e "${repos_root}/${REPO_SLUG}/.git" ]]; then repo_dir="${repos_root}/${REPO_SLUG}"
      elif [[ -e "${repos_root}/${short}/.git" ]]; then repo_dir="${repos_root}/${short}"
      else repo_dir="${repos_root}/${REPO_SLUG}"; fi
    fi
    dev_conc="${DEV_CONCURRENCY:-2}"; [[ "$dev_conc" =~ ^[0-9]+$ ]] && (( dev_conc >= 1 )) || dev_conc=1
    max_inf="${MAX_INFLIGHT_PRS:-0}"; [[ "$max_inf" =~ ^[0-9]+$ ]] || max_inf=0
    db_path="${TASK_DB:-${state_root}/tasks.db}"; counts="0|0|0|0|0|0|0|0"
    if [[ -f "$db_path" && -n "$PY_BIN" ]]; then
      counts="$("$PY_BIN" -B -c "
import sqlite3, sys
try:
    c = sqlite3.connect(f\"file:{sys.argv[1]}?mode=ro\", uri=True, timeout=1.0)
    r = dict(c.execute(\"SELECT state, COUNT(*) FROM tasks GROUP BY state\").fetchall()); c.close()
    print(\"|\".join(str(x) for x in [1]+[int(r.get(k,0)) for k in (\"todo\",\"changes-requested\",\"in-review\",\"approved\",\"e2e-passed\",\"e2e-skipped\",\"ready-to-merge\")]))
except Exception: print(\"0|0|0|0|0|0|0|0\")
" "$db_path" 2>/dev/null || printf "0|0|0|0|0|0|0|0")"
    fi
    printf "%s|%s|%s|%s|%s|%s|%s|%s\n" "${WORKFLOW_STAGES:-}" "${TASK_BACKEND:-hybrid}" "$dev_conc" "$max_inf" "${E2E_RESOURCE_GROUP:-}" "$state_root" "$repo_dir" "$counts"
  ' _ "$runtime_dir" "$PYTHON3_BIN"
}

project_has_free_dev_slot() {
  local state_root="$1" dev_conc="$2" slot=1 lock_file="" fd=""
  [[ "$dev_conc" =~ ^[0-9]+$ ]] && (( dev_conc >= 1 )) || dev_conc=1
  [[ -d "$state_root" ]] || return 0
  while (( slot <= dev_conc )); do
    lock_file="${state_root}/issue-loop.lock"; (( slot > 1 )) && lock_file="${state_root}/issue-loop-worker-${slot}.lock"
    [[ -f "$lock_file" ]] || return 0
    exec {fd}>>"$lock_file"
    if "$FLOCK_BIN" -n "$fd"; then { exec {fd}>&-; } 2>/dev/null || true; return 0; fi
    { exec {fd}>&-; } 2>/dev/null || true; slot=$((slot + 1))
  done
  return 1
}

read_rr_cursor() { local cur=0; [[ -f "$POOL_RR_STATE_FILE" ]] && IFS= read -r cur < "$POOL_RR_STATE_FILE" || true; [[ "$cur" =~ ^[0-9]+$ ]] || cur=0; printf '%d' "$cur"; }
write_rr_cursor() { "$MKDIR_BIN" -p "${POOL_RR_STATE_FILE%/*}" 2>/dev/null || true; printf '%d\n' "$1" > "${POOL_RR_STATE_FILE}.tmp.$$" 2>/dev/null && mv -f "${POOL_RR_STATE_FILE}.tmp.$$" "$POOL_RR_STATE_FILE" 2>/dev/null || true; }
cleanup_ts_file() { printf '%s/state/.pool-cleanup-%s.ts' "$GONGCAO_HOME" "$1"; }
maintenance_cleanup_due() {
  local slug="$1" now_epoch="$2" ts_file="" last_ts=""
  (( ONCE == 1 || POOL_CLEANUP_INTERVAL <= 0 )) && return 0
  ts_file="$(cleanup_ts_file "$slug")"
  [[ -f "$ts_file" ]] && IFS= read -r last_ts < "$ts_file" || true
  [[ "$last_ts" =~ ^[0-9]+$ ]] || return 0
  (( now_epoch < last_ts || now_epoch - last_ts >= POOL_CLEANUP_INTERVAL ))
}
write_maintenance_cleanup_ts() {
  local ts_file=""
  ts_file="$(cleanup_ts_file "$1")"
  "$MKDIR_BIN" -p "${ts_file%/*}" 2>/dev/null || true
  printf '%d\n' "$2" > "${ts_file}.tmp.$$" 2>/dev/null && mv -f "${ts_file}.tmp.$$" "$ts_file" 2>/dev/null || true
}

load_fleet_projects() {
  FLEET_ITEMS=(); FLEET_EFF_MAX_PROJECTS="$HARD_MAX_ONLINE_PROJECTS"; FLEET_EFF_MAX_AGENTS=3
  [[ -f "$FLEET_CONFIG" ]] && "$JQ_BIN" -e 'type == "object" and (.projects | type == "array")' "$FLEET_CONFIG" >/dev/null 2>&1 || return 1
  local mp="${_CALLER_MAX_ONLINE_PROJECTS:-$("$JQ_BIN" -r '.max_online_projects // 3' "$FLEET_CONFIG" 2>/dev/null || printf '3')}"
  [[ "$mp" =~ ^[0-9]+$ ]] || mp="$HARD_MAX_ONLINE_PROJECTS"; (( mp < 1 )) && mp=1; (( mp > HARD_MAX_ONLINE_PROJECTS )) && mp="$HARD_MAX_ONLINE_PROJECTS"
  FLEET_EFF_MAX_PROJECTS="$mp"
  local ma="${_CALLER_GLOBAL_MAX_AGENTS:-$("$JQ_BIN" -r 'if has("global_max_agents") then (.global_max_agents | tostring) else "3" end' "$FLEET_CONFIG" 2>/dev/null || printf '3')}"
  [[ "$ma" =~ ^[0-9]+$ ]] || ma=3; FLEET_EFF_MAX_AGENTS="$ma"
  local -A seen=(); local item="" repo="" enabled="" slug=""
  while IFS= read -r item; do
    [[ -n "$item" ]] || continue
    repo="$("$JQ_BIN" -r '.repo // ""' <<<"$item")"; [[ -n "$repo" ]] || continue
    enabled="$("$JQ_BIN" -r 'if has("enabled") then (.enabled | tostring) else "true" end' <<<"$item")"
    [[ "$enabled" == "true" ]] || continue
    slug="$(normalize_repo_slug "$repo")"; [[ -z "${seen[$slug]:-}" ]] || continue
    seen["$slug"]=1; FLEET_ITEMS+=("$item")
    (( ${#FLEET_ITEMS[@]} >= FLEET_EFF_MAX_PROJECTS )) && break
  done < <("$JQ_BIN" -c '.projects[]' "$FLEET_CONFIG")
  return 0
}

role_to_loop_script() {
  case "$1" in dev) printf 'issue-loop.sh';; review) printf 'review-loop.sh';; e2e) printf 'e2e-loop.sh';; final-gate) printf 'final-gate-loop.sh';; *) return 1;; esac
}

run_monitor_role() {
  [[ -n "$PYTHON3_BIN" ]] || { printf '错误：monitor 角色需要 python3。\n' >&2; exit 1; }
  exec "$PYTHON3_BIN" -B - "$FLEET_CONFIG" "$GONGCAO_HOME" "$ONCE" "${MONITOR_TAIL_LINES:-20}" <<'PY'
import json, os, re, signal, sys, time
fleet_path, gh, once_flag, tail_n = sys.argv[1], sys.argv[2], sys.argv[3] == "1", int(sys.argv[4])
running, tracked = True, {}
def _stop(_s, _f):
    global running; running = False
signal.signal(signal.SIGINT, _stop); signal.signal(signal.SIGTERM, _stop)
slugify = lambda r: re.sub(r"[^a-zA-Z0-9._-]", "_", r.replace("/", "__"))
def read_enabled():
    try:
        d = json.load(open(fleet_path, "r", encoding="utf-8"))
        mp, out, seen = min(3, max(1, int(d.get("max_online_projects", 3)))), [], set()
        for it in d.get("projects", []):
            repo = str(it.get("repo", "")).strip() if isinstance(it, dict) else ""
            if not repo or it.get("enabled", True) is False: continue
            s = slugify(repo)
            if s in seen: continue
            seen.add(s); em = it.get("env") if isinstance(it.get("env"), dict) else {}
            out.append((s, os.path.join(str(em.get("STATE_ROOT") or os.path.join(gh, "state", s)), "activity.log")))
            if len(out) >= mp: break
        return out
    except Exception: return None
if not once_flag: print(f"[{time.strftime('%F %T')}] 启动 pool-worker monitor (fleet={fleet_path})", flush=True)
while running:
    projs = read_enabled()
    if projs is not None:
        active = {s for s, _ in projs}
        for s in list(tracked):
            if s not in active:
                tracked.pop(s, None)
                if not once_flag: print(f"[{time.strftime('%F %T')}] [monitor] 停止跟踪 {s}", flush=True)
        for s, p in projs:
            if s not in tracked:
                tracked[s] = {"pos": 0, "ino": None, "init": False}
                if not once_flag: print(f"[{time.strftime('%F %T')}] [monitor] 开始跟踪 {s} ({p})", flush=True)
            st = tracked[s]
            if not os.path.isfile(p): continue
            try:
                stat = os.stat(p)
                if not st["init"]:
                    with open(p, "r", encoding="utf-8", errors="replace") as fh:
                        for ln in fh.readlines()[-tail_n:]: print(f"[{s}] {ln.rstrip()}", flush=True)
                        st["pos"], st["ino"], st["init"] = fh.tell(), stat.st_ino, True
                else:
                    if st["ino"] != stat.st_ino or stat.st_size < st["pos"]: st["pos"], st["ino"] = 0, stat.st_ino
                    if stat.st_size > st["pos"]:
                        with open(p, "r", encoding="utf-8", errors="replace") as fh:
                            fh.seek(st["pos"])
                            for ln in fh: print(f"[{s}] {ln.rstrip()}", flush=True)
                            st["pos"] = fh.tell()
            except OSError: pass
    if once_flag: break
    time.sleep(1.0)
PY
}

run_maintenance_pass() {
  local runtime_dir="" count=0 rr_start=0 k=0 idx=0 item="" repo="" meta=""
  runtime_dir="$(resolve_dispatch_runtime_dir "cleanup-merged.sh")"
  load_fleet_projects && (( ${#FLEET_ITEMS[@]} > 0 )) || return "$ONCE_IDLE_EXIT_CODE"
  count="${#FLEET_ITEMS[@]}"; rr_start=$(( $(read_rr_cursor) % count ))
  for (( k = 0; k < count; k++ )); do
    (( _SHUTDOWN_REQUESTED == 1 )) && return 130
    idx=$(( (rr_start + k) % count )); item="${FLEET_ITEMS[$idx]}"
    repo="$("$JQ_BIN" -r '.repo' <<<"$item")"
    meta="$(inspect_project_meta "$item" "$runtime_dir" "$FLEET_EFF_MAX_AGENTS" 2>/dev/null)" || continue
    local p_stages="" p_backend="" p_devc="" p_maxinf="" p_rgrp="" p_state="" p_rdir="" _rest=""
    IFS='|' read -r p_stages p_backend p_devc p_maxinf p_rgrp p_state p_rdir _rest <<<"$meta"
    local -a env_args=()
    build_project_env_args "$item" "$FLEET_EFF_MAX_AGENTS" "0" env_args
    [[ "$p_backend" == "hybrid" && -f "${runtime_dir}/sync-github.sh" ]] && {
      run_child_wait 0 "$ENV_BIN" "${env_args[@]}" ${p_rdir:+"REPO_DIR=${p_rdir}"} "$BASH_BIN" "${runtime_dir}/sync-github.sh" sync || printf '[%s] [pool:maintenance] 警告：%s sync-github 失败。\n' "$("$DATE_BIN" '+%F %T')" "$repo" >&2
    }
    [[ -f "${runtime_dir}/cleanup-merged.sh" ]] && is_git_repo_dir "$p_rdir" && {
      local slug="" cleanup_now="" cleanup_rc=0
      slug="$(normalize_repo_slug "$repo")"
      cleanup_now="$("$DATE_BIN" '+%s')"
      if maintenance_cleanup_due "$slug" "$cleanup_now"; then
        run_child_wait 0 "$ENV_BIN" "${env_args[@]}" "$BASH_BIN" "${runtime_dir}/cleanup-merged.sh" --once || cleanup_rc=$?
        if (( cleanup_rc == 0 )); then
          write_maintenance_cleanup_ts "$slug" "$("$DATE_BIN" '+%s')"
        elif (( cleanup_rc != 130 && cleanup_rc != 143 )); then
          printf '[%s] [pool:maintenance] 警告：%s cleanup-merged 失败。\n' "$("$DATE_BIN" '+%F %T')" "$repo" >&2
          write_maintenance_cleanup_ts "$slug" "$("$DATE_BIN" '+%s')"
        fi
      fi
    }
    stages_include "$p_stages" "release" && [[ -f "${runtime_dir}/release-loop.sh" ]] && {
      run_child_wait 0 "$ENV_BIN" "${env_args[@]}" "$BASH_BIN" "${runtime_dir}/release-loop.sh" --once || printf '[%s] [pool:maintenance] 警告：%s release-loop 失败。\n' "$("$DATE_BIN" '+%F %T')" "$repo" >&2
    }
  done
  write_rr_cursor $(( (rr_start + 1) % count ))
  return 0
}

run_core_role_pass() {
  local loop_script="" runtime_dir="" count=0 i=0 meta=""
  loop_script="$(role_to_loop_script "$ROLE")"
  runtime_dir="$(resolve_dispatch_runtime_dir "$loop_script")"
  load_fleet_projects && (( ${#FLEET_ITEMS[@]} > 0 )) || return "$ONCE_IDLE_EXIT_CODE"
  count="${#FLEET_ITEMS[@]}"

  local -a p_repos=() p_slugs=() p_stages=() p_backends=() p_devcs=() p_maxinfs=() p_rgrps=() p_states=()
  local -a p_has_db=() p_todo=() p_cr=() p_inrev=() p_appr=() p_e2ep=() p_e2es=() p_rtm=()
  for (( i = 0; i < count; i++ )); do
    p_repos[i]="$("$JQ_BIN" -r '.repo' <<<"${FLEET_ITEMS[$i]}")"; p_slugs[i]="$(normalize_repo_slug "${p_repos[$i]}")"
    if meta="$(inspect_project_meta "${FLEET_ITEMS[$i]}" "$runtime_dir" "$FLEET_EFF_MAX_AGENTS" 2>/dev/null)"; then
      local _rdir=""
      IFS='|' read -r p_stages[i] p_backends[i] p_devcs[i] p_maxinfs[i] p_rgrps[i] p_states[i] _rdir \
        p_has_db[i] p_todo[i] p_cr[i] p_inrev[i] p_appr[i] p_e2ep[i] p_e2es[i] p_rtm[i] <<<"$meta"
    else
      p_stages[i]="" p_backends[i]="" p_devcs[i]=1 p_maxinfs[i]=0 p_rgrps[i]="" p_states[i]=""
      p_has_db[i]=0 p_todo[i]=0 p_cr[i]=0 p_inrev[i]=0 p_appr[i]=0 p_e2ep[i]=0 p_e2es[i]=0 p_rtm[i]=0
    fi
  done

  if (( FLEET_EFF_MAX_AGENTS > 0 )); then
    local free_slots=""
    free_slots="$(global_agent_slots_free_count "$FLEET_EFF_MAX_AGENTS")"
    (( free_slots > 0 )) || return "$ONCE_IDLE_EXIT_CODE"
    if [[ "$POOL_DOWNSTREAM_PRIORITY" == "1" && "$ROLE" != "final-gate" ]]; then
      local -a higher_roles=()
      case "$ROLE" in e2e) higher_roles=("final-gate");; review) higher_roles=("final-gate" "e2e");; dev) higher_roles=("final-gate" "e2e" "review");; esac
      local waiting_higher=0 hr="" has_hr=0
      for hr in "${higher_roles[@]}"; do
        has_hr=0
        for (( i = 0; i < count; i++ )); do
          stages_include "${p_stages[$i]}" "$hr" && (( p_has_db[i] == 1 )) || continue
          case "$hr" in
            final-gate) (( p_e2ep[i] + p_e2es[i] > 0 )) && has_hr=1 ;;
            e2e) (( p_appr[i] > 0 )) && has_hr=1 ;;
            review) (( p_inrev[i] > 0 )) && has_hr=1 ;;
          esac
          (( has_hr == 1 )) && break
        done
        (( has_hr == 1 )) && ! global_agent_slot_has_stage "$hr" "$FLEET_EFF_MAX_AGENTS" && waiting_higher=$((waiting_higher + 1))
      done
      (( free_slots > waiting_higher )) || return "$ONCE_IDLE_EXIT_CODE"
    fi
  fi

  local rr_start=$(( $(read_rr_cursor) % count )) k=0 idx=0
  local -a prio_cands=() norm_cands=()
  for (( k = 0; k < count; k++ )); do
    idx=$(( (rr_start + k) % count ))
    stages_include "${p_stages[$idx]}" "$ROLE" || continue
    [[ "$ROLE" == "dev" ]] && { project_has_free_dev_slot "${p_states[$idx]}" "${p_devcs[$idx]}" || continue; }
    [[ "$ROLE" == "e2e" && -n "${p_rgrps[$idx]}" ]] && global_resource_lock_is_busy "${p_rgrps[$idx]}" && continue
    if (( p_has_db[idx] == 1 )) && [[ "${p_backends[$idx]}" != "github" ]]; then
      case "$ROLE" in
        final-gate) (( p_e2ep[idx] + p_e2es[idx] + p_rtm[idx] > 0 )) && norm_cands+=("$idx") ;;
        e2e)        (( p_appr[idx] > 0 )) && norm_cands+=("$idx") ;;
        review)     (( p_inrev[idx] > 0 )) && norm_cands+=("$idx") ;;
        dev)
          if (( p_cr[idx] > 0 )); then prio_cands+=("$idx")
          elif (( p_todo[idx] > 0 )); then
            local inflight=$(( p_inrev[idx] + p_appr[idx] + p_e2ep[idx] + p_e2es[idx] + p_rtm[idx] ))
            (( p_maxinfs[idx] == 0 || inflight < p_maxinfs[idx] )) && norm_cands+=("$idx")
          fi ;;
      esac
    else norm_cands+=("$idx"); fi
  done

  local -a candidates=("${prio_cands[@]}" "${norm_cands[@]}")
  (( ${#candidates[@]} > 0 )) || return "$ONCE_IDLE_EXIT_CODE"

  for idx in "${candidates[@]}"; do
    (( _SHUTDOWN_REQUESTED == 1 )) && return 130
    local slug="${p_slugs[$idx]}" repo="${p_repos[$idx]}" preacq="0" rc=0
    if (( FLEET_EFF_MAX_AGENTS > 0 )); then
      global_agent_slot_try_acquire "${ROLE}#${slug}" "$FLEET_EFF_MAX_AGENTS" "$slug" || return "$ONCE_IDLE_EXIT_CODE"
      preacq="1"
    fi
    local -a env_args=()
    build_project_env_args "${FLEET_ITEMS[$idx]}" "$FLEET_EFF_MAX_AGENTS" "$preacq" env_args
    [[ "$ROLE" == "dev" ]] && env_args+=("DEV_CONCURRENCY=${p_devcs[$idx]}")
    run_child_wait 1 "$ENV_BIN" "${env_args[@]}" "$BASH_BIN" "${runtime_dir}/${loop_script}" --once || rc=$?
    global_agent_slot_release
    if (( rc == 0 )); then write_rr_cursor $(( (idx + 1) % count )); return 0
    elif (( rc == 130 || rc == 143 )); then return "$rc"
    elif (( rc != ONCE_IDLE_EXIT_CODE )); then printf '[%s] [pool:%s#%s] 警告：%s 执行 %s --once 退出码 %d，尝试下一项目。\n' "$("$DATE_BIN" '+%F %T')" "$ROLE" "$POOL_WORKER_ID" "$repo" "$loop_script" "$rc" >&2; fi
  done
  return "$ONCE_IDLE_EXIT_CODE"
}

[[ "$ROLE" == "monitor" ]] && { run_monitor_role; exit $?; }
printf '[%s] 启动 pool-worker (role=%s, worker=%s, fleet=%s, once=%s)\n' "$("$DATE_BIN" '+%F %T')" "$ROLE" "$POOL_WORKER_ID" "$FLEET_CONFIG" "$ONCE"
(( ONCE == 0 )) && auto_reload_init "$SCRIPT_DIR"

idle_announced=0
while true; do
  (( _SHUTDOWN_REQUESTED == 1 )) && exit 130
  (( ONCE == 0 )) && auto_reload_check_and_exec "pool-worker.sh" "${AUTO_RELOAD_ORIG_ARGS[@]}"
  pass_rc=0
  if [[ "$ROLE" == "maintenance" ]]; then
    run_maintenance_pass || pass_rc=$?
    (( ONCE == 1 )) && exit "$pass_rc"
    sleep_interruptible "$POOL_MAINT_INTERVAL"; continue
  fi
  run_core_role_pass || pass_rc=$?
  (( ONCE == 1 )) && exit "$pass_rc"
  if (( pass_rc == 0 )); then idle_announced=0; sleep_interruptible "$POOL_BUSY_PAUSE_SEC"
  else
    (( idle_announced == 0 )) && { printf '[%s] [pool:%s#%s] 空闲等待中（每 %ss 轮询 fleet）...\n' "$("$DATE_BIN" '+%F %T')" "$ROLE" "$POOL_WORKER_ID" "$POOL_POLL_INTERVAL"; idle_announced=1; }
    sleep_interruptible "$POOL_POLL_INTERVAL"
  fi
done
