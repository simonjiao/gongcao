#!/usr/bin/bash
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/lib/clean-env.sh"

repo_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
fixture="$(mktemp -d)"
trap 'rm -rf "$fixture"' EXIT

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

assert_eq() {
  local want="$1" got="$2" msg="${3:-}"
  if [[ "$want" != "$got" ]]; then
    fail "${msg}: want=$(printf '%q' "$want"), got=$(printf '%q' "$got")"
  fi
}

assert_contains() {
  local hay="$1" needle="$2" msg="${3:-}"
  if [[ "$hay" != *"$needle"* ]]; then
    fail "${msg}: missing $(printf '%q' "$needle") in:\n${hay}"
  fi
}

assert_not_contains() {
  local hay="$1" needle="$2" msg="${3:-}"
  if [[ "$hay" == *"$needle"* ]]; then
    fail "${msg}: unexpected $(printf '%q' "$needle") in:\n${hay}"
  fi
}

# ==============================================================================
# 0. 语法检查 & 模板校验
# ==============================================================================
for f in \
  "$repo_dir/lib/global-guard.sh" \
  "$repo_dir/gongcao.sh" \
  "$repo_dir/lib/issue-loop.sh" \
  "$repo_dir/review-loop.sh" \
  "$repo_dir/e2e-loop.sh" \
  "$repo_dir/final-gate-loop.sh"; do
  bash -n "$f" || fail "bash -n failed for $f"
done
[[ -x "$repo_dir/gongcao.sh" ]] || fail "gongcao.sh must be executable"
jq -e 'type == "object" and (.projects | type == "array") and .max_online_projects == 3 and .global_max_agents == 3' \
  "$repo_dir/fleet.example.json" >/dev/null || fail "fleet.example.json invalid"

# ==============================================================================
# 1. 全局 Agent 并发槽位池压测（5 个并发任务受限于 GLOBAL_MAX_AGENTS=2）
# ==============================================================================
guard_home="$fixture/guard-home"
mkdir -p "$guard_home"
counter_file="$fixture/agent-active.cnt"
peak_file="$fixture/agent-peak.cnt"
printf '0\n' > "$counter_file"
printf '0\n' > "$peak_file"

run_guarded_job() {
  local idx="$1"
  GONGCAO_HOME="$guard_home" GLOBAL_MAX_AGENTS=2 GLOBAL_SLOT_POLL_SEC=0.05 REPO_SLUG="proj_${idx}" \
    bash -c '
      set -euo pipefail
      source "$1/lib/global-guard.sh"
      do_work() {
        (
          flock -x 9
          cur="$(cat "$COUNTER_FILE")"
          cur=$((cur + 1))
          printf "%s\n" "$cur" > "$COUNTER_FILE"
          peak="$(cat "$PEAK_FILE")"
          if (( cur > peak )); then printf "%s\n" "$cur" > "$PEAK_FILE"; fi
        ) 9>"$COUNTER_FILE.lock"
        sleep 0.25
        (
          flock -x 9
          cur="$(cat "$COUNTER_FILE")"
          cur=$((cur - 1))
          printf "%s\n" "$cur" > "$COUNTER_FILE"
        ) 9>"$COUNTER_FILE.lock"
      }
      global_run_with_agent_slot "dev#$2" do_work
    ' _ "$repo_dir" "$idx"
}

pids=()
for i in 1 2 3 4 5; do
  COUNTER_FILE="$counter_file" PEAK_FILE="$peak_file" run_guarded_job "$i" &
  pids+=($!)
done
sleep 0.1
busy_summary="$(GONGCAO_HOME="$guard_home" bash -c 'source "$1/lib/global-guard.sh"; global_agent_slots_summary 2' _ "$repo_dir")"
assert_contains "$busy_summary" "2/2 [" "slots summary should show 2/2 busy while running"
for p in "${pids[@]}"; do wait "$p"; done

peak="$(cat "$peak_file")"
assert_eq "2" "$peak" "peak concurrent agents must not exceed GLOBAL_MAX_AGENTS=2"
idle_summary="$(GONGCAO_HOME="$guard_home" bash -c 'source "$1/lib/global-guard.sh"; global_agent_slots_summary 2' _ "$repo_dir")"
assert_eq "0/2" "$idle_summary" "all agent slots must be released after completion"

stderr_after_slot="$(GONGCAO_HOME="$guard_home" bash -c '
  set -euo pipefail
  source "$1/lib/global-guard.sh"
  global_run_with_agent_slot "stderr-check" true
  printf "STDERR_ALIVE\n" >&2
' _ "$repo_dir" 2>&1)"
assert_eq "STDERR_ALIVE" "$stderr_after_slot" "global_run_with_agent_slot must not silence caller stderr"

# ==============================================================================
# 2. 账号级共享配额冷却验证（同 profile 跨项目联动，不同引擎/不同 profile 隔离）
# ==============================================================================
mkdir -p "$guard_home/agy-main" "$guard_home/agy-alt" "$guard_home/codex-main"
future_ep=$(( $(date '+%s') + 300 ))

GONGCAO_HOME="$guard_home" REPO_SLUG="simonjiao__airdb" bash -c '
  set -euo pipefail
  source "$1/lib/global-guard.sh"
  global_quota_record agy "$2/agy-main" "$3" "$2/local-a.reset"
' _ "$repo_dir" "$guard_home" "$future_ep"

[[ -s "$guard_home/local-a.reset" ]] || fail "local cooldown file must still be written"

# 另一个项目共享 agy-main -> 立即读到相同冷却时间
got_b="$(GONGCAO_HOME="$guard_home" bash -c 'source "$1/lib/global-guard.sh"; global_quota_get_reset_epoch agy "$2/agy-main"' _ "$repo_dir" "$guard_home")"
assert_eq "$future_ep" "$got_b" "project B sharing agy-main must see shared cooldown"

# 不同 profile (agy-alt) 或不同 engine (codex) -> 不受影响
got_alt="$(GONGCAO_HOME="$guard_home" bash -c 'source "$1/lib/global-guard.sh"; global_quota_get_reset_epoch agy "$2/agy-alt"' _ "$repo_dir" "$guard_home")"
assert_eq "0" "$got_alt" "different agy profile must not be blocked"
got_codex="$(GONGCAO_HOME="$guard_home" bash -c 'source "$1/lib/global-guard.sh"; global_quota_get_reset_epoch codex "$2/agy-main"' _ "$repo_dir" "$guard_home")"
assert_eq "0" "$got_codex" "different engine must not be blocked"

q_status="$(GONGCAO_HOME="$guard_home" bash -c 'source "$1/lib/global-guard.sh"; global_quota_status_summary' _ "$repo_dir")"
assert_contains "$q_status" "agy(" "quota status should report active agy cooldown"
assert_contains "$q_status" "simonjiao__airdb" "quota status should report source repo"

# 清理冷却后归零
GONGCAO_HOME="$guard_home" bash -c 'source "$1/lib/global-guard.sh"; global_quota_clear agy "$2/agy-main" "$2/local-a.reset"' _ "$repo_dir" "$guard_home"
got_after="$(GONGCAO_HOME="$guard_home" bash -c 'source "$1/lib/global-guard.sh"; global_quota_get_reset_epoch agy "$2/agy-main" "$2/local-a.reset"' _ "$repo_dir" "$guard_home")"
assert_eq "0" "$got_after" "cleared cooldown should return 0"

# 触发源删除本地冷却文件时同步清除共享冷却；非触发源本地路径不误清共享
GONGCAO_HOME="$guard_home" REPO_SLUG="simonjiao__airdb" bash -c '
  set -euo pipefail
  source "$1/lib/global-guard.sh"
  global_quota_record agy "$2/agy-main" "$3" "$2/local-a.reset"
' _ "$repo_dir" "$guard_home" "$future_ep"
got_b_pre="$(GONGCAO_HOME="$guard_home" bash -c 'source "$1/lib/global-guard.sh"; global_quota_get_reset_epoch agy "$2/agy-main"' _ "$repo_dir" "$guard_home")"
assert_eq "$future_ep" "$got_b_pre" "project B must see shared cooldown before local delete"

rm -f "$guard_home/local-a.reset"
got_other="$(GONGCAO_HOME="$guard_home" bash -c 'source "$1/lib/global-guard.sh"; global_quota_get_reset_epoch agy "$2/agy-main" "$2/local-other.reset"' _ "$repo_dir" "$guard_home")"
assert_eq "$future_ep" "$got_other" "non-source local_file must not clear shared cooldown"
got_b_still="$(GONGCAO_HOME="$guard_home" bash -c 'source "$1/lib/global-guard.sh"; global_quota_get_reset_epoch agy "$2/agy-main"' _ "$repo_dir" "$guard_home")"
assert_eq "$future_ep" "$got_b_still" "shared cooldown must remain for project B after non-source check"

got_a_deleted="$(GONGCAO_HOME="$guard_home" bash -c 'source "$1/lib/global-guard.sh"; global_quota_get_reset_epoch agy "$2/agy-main" "$2/local-a.reset"' _ "$repo_dir" "$guard_home")"
assert_eq "0" "$got_a_deleted" "deleting source local file must clear cooldown for source"
got_b_deleted="$(GONGCAO_HOME="$guard_home" bash -c 'source "$1/lib/global-guard.sh"; global_quota_get_reset_epoch agy "$2/agy-main"' _ "$repo_dir" "$guard_home")"
assert_eq "0" "$got_b_deleted" "deleting source local file must synchronously clear shared cooldown for project B"

# ==============================================================================
# 3. 宿主机排他资源锁（gpu 组严格串行，peak=1）
# ==============================================================================
gpu_cnt="$fixture/gpu.cnt"
gpu_peak="$fixture/gpu.peak"
printf '0\n' > "$gpu_cnt"
printf '0\n' > "$gpu_peak"

pids=()
for i in 1 2 3; do
  GONGCAO_HOME="$guard_home" GPU_CNT="$gpu_cnt" GPU_PEAK="$gpu_peak" bash -c '
    set -euo pipefail
    source "$1/lib/global-guard.sh"
    global_resource_lock_acquire "gpu" "e2e#$2"
    (
      flock -x 9
      c="$(cat "$GPU_CNT")"; c=$((c + 1)); printf "%s\n" "$c" > "$GPU_CNT"
      p="$(cat "$GPU_PEAK")"
      if (( c > p )); then printf "%s\n" "$c" > "$GPU_PEAK"; fi
    ) 9>"$GPU_CNT.lock"
    sleep 0.15
    (
      flock -x 9
      c="$(cat "$GPU_CNT")"; c=$((c - 1)); printf "%s\n" "$c" > "$GPU_CNT"
    ) 9>"$GPU_CNT.lock"
    global_resource_lock_release
  ' _ "$repo_dir" "$i" &
  pids+=($!)
done
for p in "${pids[@]}"; do wait "$p"; done
assert_eq "1" "$(cat "$gpu_peak")" "gpu resource group must serialize strictly (peak=1)"

# ==============================================================================
# 4. Fleet 无参启动 / 硬上限 3 / status / reload 热替换 / stop 全链路测试
# ==============================================================================
fleet_home="$fixture/fleet-home"
tmux_state="$fixture/tmux-sessions"
mkdir -p "$fleet_home/agy" "$tmux_state" "$fixture/tmux-bin"

# 有状态的 mock tmux（维护会话文件与窗口记录）
cat > "$fixture/tmux-bin/tmux" <<'EOF'
#!/usr/bin/bash
set -euo pipefail
state_dir="$MOCK_TMUX_STATE"
log_file="$MOCK_TMUX_LOG"
cmd="${1:-}"
shift || true
printf '%s %s\n' "$cmd" "$*" >> "$log_file"
case "$cmd" in
  has-session)
    # args: -t <name>
    s="$2"
    [[ -f "${state_dir}/${s}" ]]
    ;;
  list-sessions)
    for f in "${state_dir}"/*; do
      [[ -f "$f" ]] && printf '%s\n' "${f##*/}"
    done
    ;;
  list-windows)
    s=""
    while [[ $# -gt 0 ]]; do
      if [[ "$1" == "-t" ]]; then s="$2"; shift 2; else shift; fi
    done
    [[ -f "${state_dir}/${s}" ]] && cat "${state_dir}/${s}"
    ;;
  new-session)
    s="" w="win"
    while [[ $# -gt 0 ]]; do
      case "$1" in
        -s) s="$2"; shift 2 ;;
        -n) w="$2"; shift 2 ;;
        -d) shift ;;
        *) shift ;;
      esac
    done
    if [[ -n "${MOCK_TMUX_ENV_LOG:-}" ]]; then
      printf 'session=%s E2E_RESOURCE_GROUP=%s DIFF_QA_GLOBS=%s\n' \
        "$s" "${E2E_RESOURCE_GROUP-<UNSET>}" "${DIFF_QA_GLOBS-<UNSET>}" >> "$MOCK_TMUX_ENV_LOG"
    fi
    printf '%s\n' "$w" > "${state_dir}/${s}"
    ;;
  new-window)
    s="" w="win"
    while [[ $# -gt 0 ]]; do
      case "$1" in
        -t) s="${2%:}"; shift 2 ;;
        -n) w="$2"; shift 2 ;;
        *) shift ;;
      esac
    done
    printf '%s\n' "$w" >> "${state_dir}/${s}"
    ;;
  kill-session)
    s="$2"
    rm -f "${state_dir}/${s}"
    ;;
  display-message)
    printf '1\n'
    ;;
  attach-session)
    # args: -t <name>
    s="$2"
    [[ -f "${state_dir}/${s}" ]] || exit 1
    printf 'ATTACHED:%s\n' "$s"
    ;;
  split-window|set-option|select-layout|select-window|send-keys)
    ;;
esac
EOF
chmod +x "$fixture/tmux-bin/tmux"

run_start() {
  env \
    -u REPO -u REPO_SLUG -u REPO_DIR \
    -u FLEET_CONFIG -u MAX_ONLINE_PROJECTS -u GLOBAL_MAX_AGENTS -u E2E_RESOURCE_GROUP \
    -u AGENT_ENGINE -u DEV_ENGINE -u REVIEW_ENGINE -u E2E_ENGINE -u FINAL_GATE_ENGINE -u RELEASE_ENGINE \
    -u AGY_HOME -u AGY_REVIEW_HOME -u CODEX_REVIEW_HOME -u WORKFLOW_STAGES \
    MOCK_TMUX_STATE="$tmux_state" MOCK_TMUX_LOG="$fixture/tmux.log" MOCK_TMUX_ENV_LOG="$fixture/tmux-env.log" \
    PATH="$fixture/tmux-bin:$PATH" \
    GONGCAO_HOME="$fleet_home" \
    AUTO_RELOAD_ENABLED=0 \
    WORKFLOW_PRESET="standard" \
    bash "$repo_dir/gongcao.sh" "$@"
}

# 4a. 缺少 fleet.json 时无参启动必须报错提示，且不再引导单项目绕过
if run_start >"$fixture/missing.out" 2>"$fixture/missing.err"; then
  fail "zero-arg start without fleet.json must fail"
fi
assert_contains "$(cat "$fixture/missing.err")" "fleet.example.json" "missing fleet hint"
assert_not_contains "$(cat "$fixture/missing.err")" "<owner/repo>" "missing fleet hint must not suggest single-project bypass"

# 4b. 超过 3 个 enabled 项目必须拒绝
cat > "$fleet_home/fleet.json" <<'EOF'
{
  "max_online_projects": 3,
  "global_max_agents": 3,
  "projects": [
    { "repo": "acme/p1", "enabled": true },
    { "repo": "acme/p2", "enabled": true },
    { "repo": "acme/p3", "enabled": true },
    { "repo": "acme/p4", "enabled": true }
  ]
}
EOF
if run_start >"$fixture/over.out" 2>"$fixture/over.err"; then
  fail "4 enabled projects must be rejected"
fi
assert_contains "$(cat "$fixture/over.err")" "超过同时在线上限 3" "4 projects error"

# 4c. max_online_projects=4 超过硬上限 3 必须拒绝
cat > "$fleet_home/fleet.json" <<'EOF'
{
  "max_online_projects": 4,
  "projects": [{ "repo": "acme/p1", "enabled": true }]
}
EOF
if run_start >"$fixture/hardcap.out" 2>"$fixture/hardcap.err"; then
  fail "max_online_projects=4 must be rejected by hard cap 3"
fi
assert_contains "$(cat "$fixture/hardcap.err")" "最多支持 3 个项目同时在线" "hard cap error"

# 4d. 正常 3 个启用项目无参启动（单 gongcao 统一池会话 + 5 窗口 + 隔离环境）
cat > "$fleet_home/fleet.json" <<'EOF'
{
  "max_online_projects": 3,
  "global_max_agents": 3,
  "projects": [
    { "repo": "acme/p1", "enabled": true },
    { "repo": "acme/p2", "enabled": true, "env": { "E2E_RESOURCE_GROUP": "gpu", "DEV_CONCURRENCY": "1", "DIFF_QA_GLOBS": "qa/*" } },
    { "repo": "acme/p3", "enabled": true },
    { "repo": "acme/p4", "enabled": false }
  ]
}
EOF
: > "$fixture/tmux.log"
: > "$fixture/tmux-env.log"
run_start >"$fixture/fleet-start.out"
[[ -f "$tmux_state/gongcao" ]] || fail "unified gongcao session not started"
[[ ! -f "$tmux_state/gongcao-acme__p1" && ! -f "$tmux_state/gongcao-acme__p4" ]] || fail "must not create legacy per-project sessions"
assert_contains "$(cat "$tmux_state/gongcao")" $'dev\nreview\ne2e\nfinal-gate\nmonitor' "unified session must have 5 fixed windows"
assert_contains "$(cat "$fixture/tmux.log")" "pool-worker.sh dev" "dev window launches pool-worker"
assert_contains "$(cat "$fixture/tmux.log")" "pool-worker.sh monitor" "monitor window launches pool-worker monitor"
assert_contains "$(cat "$fixture/tmux.log")" "pool-worker.sh maintenance" "monitor window launches pool-worker maintenance"
assert_contains "$(cat "$fixture/tmux.log")" "-u E2E_RESOURCE_GROUP" "pane cmd clears leaked E2E_RESOURCE_GROUP"
assert_contains "$(cat "$fixture/tmux-env.log")" "session=gongcao E2E_RESOURCE_GROUP=<UNSET> DIFF_QA_GLOBS=<UNSET>" "tmux new-session must not leak project env into tmux server"
assert_contains "$(cat "$fixture/tmux.log")" "set-option -w -t gongcao:dev remain-on-exit on" "window remain-on-exit on preserved"

# REPO 环境变量不得绕过 fleet.json 触发单项目启动
REPO="acme/p4" run_start >"$fixture/repo-env.out"
[[ ! -f "$tmux_state/gongcao-acme__p4" ]] || fail "REPO env must not bypass fleet.json"

# 4e. 禁止外部绕过配置进行单项目 start/stop；保留 attach [owner/repo] 与 status [owner/repo]
for bad_case in \
  "acme/p4" \
  "acme/p4 start" \
  "acme/p1 stop" \
  "start acme/p4" \
  "stop acme/p1"; do
  read -r -a bad_args <<<"$bad_case"
  if run_start "${bad_args[@]}" >"$fixture/bad.out" 2>"$fixture/bad.err"; then
    fail "external single-project command must be rejected: $bad_case"
  fi
  assert_contains "$(cat "$fixture/bad.err")" "fleet.json" "rejected command ($bad_case) must mention fleet.json"
  assert_contains "$(cat "$fixture/bad.err")" "reload" "rejected command ($bad_case) must hint reload"
done
[[ -f "$tmux_state/gongcao" ]] || fail "rejected stop must leave unified gongcao session running"

if run_start acme/p1 attach >"$fixture/old-att.out" 2>"$fixture/old-att.err"; then
  fail "legacy '<owner/repo> attach' order must be rejected"
fi
assert_contains "$(cat "$fixture/old-att.err")" "attach acme/p1" "legacy attach hints new syntax"

if run_start acme/p1 status >"$fixture/old-st.out" 2>"$fixture/old-st.err"; then
  fail "legacy '<owner/repo> status' order must be rejected"
fi
assert_contains "$(cat "$fixture/old-st.err")" "status acme/p1" "legacy status hints new syntax"

# attach 支持无参及 <owner/repo> 接入统一会话，拒绝离线项目
assert_eq "ATTACHED:gongcao" "$(run_start attach)" "zero-arg attach should exec tmux attach-session -t gongcao"
attach_out="$(run_start attach acme/p1)"
assert_eq "ATTACHED:gongcao" "$attach_out" "attach enabled project should exec tmux attach-session -t gongcao"
assert_contains "$(cat "$fixture/tmux.log")" "attach-session -t gongcao" "tmux attach-session logged"
if run_start attach acme/p4 >"$fixture/att-off.out" 2>"$fixture/att-off.err"; then
  fail "attach disabled project must fail"
fi
assert_contains "$(cat "$fixture/att-off.err")" "未在" "attach disabled error message"

# status <owner/repo> 可选查看单项目状态；--help 反映纯配置驱动统一池 CLI
p1_status="$(run_start status acme/p1)"
assert_contains "$p1_status" "tmux 会话运行中: gongcao" "single project status running"
assert_contains "$p1_status" "dev" "single project status lists windows"
if run_start status acme/p4 >"$fixture/st-off.out" 2>"$fixture/st-off.err"; then
  fail "status of disabled project must return non-zero"
fi
assert_contains "$(cat "$fixture/st-off.out")" "enabled=false" "single project status disabled"

help_out="$(run_start --help)"
assert_contains "$help_out" "gongcao.sh [start|reload|reconcile|status|stop]" "help documents gongcao.sh"
assert_contains "$help_out" "./gongcao.sh start" "help examples use ./gongcao.sh"
assert_contains "$help_out" "attach [owner/repo]" "help documents attach [owner/repo]"
assert_contains "$help_out" "status [owner/repo]" "help documents status [owner/repo]"
assert_contains "$help_out" "fleet.json" "help documents fleet.json"
assert_not_contains "$help_out" "start-""gongcao" "help must not mention legacy entry name"
assert_not_contains "$help_out" "<owner/repo> [start|attach|status|stop]" "help removes legacy single-project syntax"

# 4f. 无参 status 汇总展示
status_out="$(run_start status)"
assert_contains "$status_out" "统一会话 : gongcao (RUNNING" "status shows unified session running"
assert_contains "$status_out" "在线项目 : 3/3" "status online count"
assert_contains "$status_out" "Agent槽位: 0/3" "status agent slots"
assert_contains "$status_out" "acme/p1" "status lists p1"
assert_contains "$status_out" "acme/p4" "status lists disabled p4"

# 4g. 修改 fleet.json（关闭 p3、启用 p4）：reload 保持统一会话并热生效
cat > "$fleet_home/fleet.json" <<'EOF'
{
  "max_online_projects": 3,
  "global_max_agents": 3,
  "projects": [
    { "repo": "acme/p1", "enabled": true },
    { "repo": "acme/p2", "enabled": true },
    { "repo": "acme/p3", "enabled": false },
    { "repo": "acme/p4", "enabled": true }
  ]
}
EOF
reload_out="$(run_start reload)"
assert_contains "$reload_out" "保持运行: 统一池会话 gongcao" "reload keeps unified session running"
assert_contains "$reload_out" "acme/p4" "reload validates newly enabled p4"
[[ -f "$tmux_state/gongcao" ]] || fail "unified session should remain running after reload"

# 4h. 无参 stop 停止统一 gongcao 会话
stop_out="$(run_start stop)"
assert_contains "$stop_out" "已停止 tmux 会话: gongcao" "fleet stop stops unified gongcao session"
[[ -z "$(ls -A "$tmux_state")" ]] || fail "all sessions must be stopped"

# ==============================================================================
# 5. Agent 子进程 TMUX 隔离验证（禁止继承宿主机 TMUX/TMUX_PANE，且设置独立 TMUX_TMPDIR）
# ==============================================================================
tmux_iso_dir="$fixture/tmux-iso"
mkdir -p "$tmux_iso_dir/host-bin" "$tmux_iso_dir/custom-tmux"
cat > "$tmux_iso_dir/host-bin/tmux" <<'EOF'
#!/usr/bin/bash
set -euo pipefail
printf 'CALL=%s TMUX=%s TMUX_TMPDIR=%s\n' "$*" "${TMUX:-}" "${TMUX_TMPDIR:-}" >> "$ISO_TMUX_LOG"
EOF
chmod +x "$tmux_iso_dir/host-bin/tmux"
cat > "$tmux_iso_dir/fake-agy" <<'EOF'
#!/usr/bin/bash
set -euo pipefail
printf 'TMUX=%s\nTMUX_PANE=%s\nTMUX_TMPDIR=%s\nTMUX_WHICH=%s\n' \
  "${TMUX:-}" "${TMUX_PANE:-}" "${TMUX_TMPDIR:-}" "$(command -v tmux)" > "$ISO_ENV_OUT"
# 1) 不存在的 TMUX_TMPDIR：必须被重定向到私有隔离目录（防止 tmux 3.4 回退宿主机 /tmp/tmux-<uid>/default）
TMUX_TMPDIR="/tmp/nonexistent-gongcao-test-$$" tmux kill-server
# 2) 清空 TMUX_TMPDIR：同样必须被重定向到私有隔离目录
(unset TMUX_TMPDIR; tmux kill-server)
# 3) 已存在的自定义隔离目录：原样透传
TMUX_TMPDIR="$ISO_CUSTOM_TMUX" tmux list-sessions
printf '{"event":"result","result":{"status":"SUCCESS","response":"{\\"ok\\":true}"}}\n'
EOF
chmod +x "$tmux_iso_dir/fake-agy"
printf 'prompt\n' > "$tmux_iso_dir/prompt.md"
printf '{"type":"object","properties":{"ok":{"type":"boolean"}}}\n' > "$tmux_iso_dir/schema.json"

TMUX="/tmp/tmux-1000/default,99999,0" TMUX_PANE="%1" \
  ISO_ENV_OUT="$tmux_iso_dir/env.out" \
  ISO_TMUX_LOG="$tmux_iso_dir/tmux-calls.log" \
  ISO_CUSTOM_TMUX="$tmux_iso_dir/custom-tmux" \
  PATH="$tmux_iso_dir/host-bin:$PATH" \
  bash -c '
    set -euo pipefail
    source "$1/lib/agy-runner.sh"
    AGY_CMD=("$2/fake-agy")
    run_agy_structured_exec "$2" "$2/prompt.md" "$2/schema.json" "$2/out.json" "$2/ev.jsonl" "" "10s" "test-model" "" "auto" "1" "1" "$2"
  ' _ "$repo_dir" "$tmux_iso_dir"

iso_env="$(cat "$tmux_iso_dir/env.out")"
assert_contains "$iso_env" $'TMUX=\n' "agent subprocess must strip TMUX"
assert_contains "$iso_env" $'TMUX_PANE=\n' "agent subprocess must strip TMUX_PANE"
assert_contains "$iso_env" "TMUX_TMPDIR=${tmux_iso_dir}/gongcao-agent-tmux." "agent subprocess must get isolated TMUX_TMPDIR"
assert_contains "$iso_env" "TMUX_WHICH=${tmux_iso_dir}/gongcao-agent-tmux." "agent subprocess tmux must resolve to guard wrapper"
iso_tmux_log="$(cat "$tmux_iso_dir/tmux-calls.log")"
assert_not_contains "$iso_tmux_log" "nonexistent-gongcao-test" "tmux wrapper must never pass non-existent TMUX_TMPDIR to real tmux"
assert_not_contains "$iso_tmux_log" "TMUX_TMPDIR="$'\n' "tmux wrapper must never pass empty TMUX_TMPDIR to real tmux"
assert_contains "$iso_tmux_log" "CALL=kill-server TMUX= TMUX_TMPDIR=${tmux_iso_dir}/gongcao-agent-tmux." "missing/empty TMUX_TMPDIR must redirect to isolated dir"
assert_contains "$iso_tmux_log" "CALL=list-sessions TMUX= TMUX_TMPDIR=${tmux_iso_dir}/custom-tmux" "existing custom TMUX_TMPDIR must pass through"

# 5b. 清理隔离目录时若存在隔离 socket，必须先 unset TMUX/TMUX_PANE 再执行 kill-server，绝不得误连宿主机 $TMUX
cleanup_iso_dir="$tmux_iso_dir/cleanup-probe"
mkdir -p "$cleanup_iso_dir/tmux-1000"
: > "$cleanup_iso_dir/tmux-1000/default"
: > "$tmux_iso_dir/cleanup-tmux.log"
TMUX="/tmp/tmux-1000/default,99999,0" TMUX_PANE="%1" \
  ISO_TMUX_LOG="$tmux_iso_dir/cleanup-tmux.log" \
  PATH="$tmux_iso_dir/host-bin:$PATH" \
  bash -c '
    set -euo pipefail
    source "$1/lib/agy-runner.sh"
    gongcao_cleanup_agent_tmux_guard "$2"
  ' _ "$repo_dir" "$cleanup_iso_dir"
[[ ! -d "$cleanup_iso_dir" ]] || fail "cleanup must remove isolated tmux dir"
cleanup_tmux_log="$(cat "$tmux_iso_dir/cleanup-tmux.log")"
assert_contains "$cleanup_tmux_log" "CALL=kill-server TMUX= TMUX_TMPDIR=${cleanup_iso_dir}" "cleanup kill-server must strip host TMUX and target isolated dir"

# 5c. 若隔离目录未创建任何 socket，清理不得调用 tmux kill-server
empty_iso_dir="$tmux_iso_dir/empty-probe"
mkdir -p "$empty_iso_dir"
: > "$tmux_iso_dir/empty-tmux.log"
TMUX="/tmp/tmux-1000/default,99999,0" TMUX_PANE="%1" \
  ISO_TMUX_LOG="$tmux_iso_dir/empty-tmux.log" \
  PATH="$tmux_iso_dir/host-bin:$PATH" \
  bash -c '
    set -euo pipefail
    source "$1/lib/agy-runner.sh"
    gongcao_cleanup_agent_tmux_guard "$2"
  ' _ "$repo_dir" "$empty_iso_dir"
[[ ! -d "$empty_iso_dir" ]] || fail "cleanup must remove empty isolated dir"
[[ ! -s "$tmux_iso_dir/empty-tmux.log" ]] || fail "cleanup must not invoke tmux when no isolated socket exists"

printf 'PASS: fleet-and-guards.sh all checks succeeded!\n'
