#!/usr/bin/bash
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/lib/clean-env.sh"

repo_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
fixture="$(mktemp -d)"
trap 'rm -rf -- "$fixture"' EXIT

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
assert_eq() { [[ "$1" == "$2" ]] || fail "${3:-mismatch}: want=[$1] got=[$2]"; }
assert_contains() { [[ "$1" == *"$2"* ]] || fail "${3:-missing}: [$2] not in:\n$1"; }
assert_not_contains() { [[ "$1" != *"$2"* ]] || fail "${3:-unexpected}: [$2] in:\n$1"; }

# 0. 语法检查
for f in "$repo_dir/pool-worker.sh" "$repo_dir/start-gongcao.sh" "$repo_dir/lib/global-guard.sh" "$repo_dir/hot-restart-pane.sh"; do
  bash -n "$f" || fail "bash -n failed: $f"
done

# 准备隔离测试目录与通用 mock loops
ws="$fixture/ws"
ghome="$fixture/home"
log_dir="$fixture/logs"
mkdir -p "$ws/lib" "$ghome/agy" "$ghome/state" "$log_dir"
cp "$repo_dir/pool-worker.sh" "$repo_dir/start-gongcao.sh" "$ws/"
cp "$repo_dir/lib/workflow-config.sh" "$repo_dir/lib/global-guard.sh" "$repo_dir/lib/auto-reload.sh" "$ws/lib/"
chmod +x "$ws/pool-worker.sh" "$ws/start-gongcao.sh"

write_mock_loop() {
  local name="$1"
  cat > "$ws/$name" <<EOF
#!/usr/bin/bash
set -euo pipefail
printf '%s|repo=%s|slug=%s|once=%s|idle=%s|preacq=%s|devc=%s|secret=%s|rgrp=%s|globs=%s|dir=%s\n' \
  "$name" "\${REPO:-}" "\${REPO_SLUG:-}" "\${ONCE:-}" "\${ONCE_IDLE_EXIT_CODE:-}" \
  "\${GONGCAO_SLOT_PREACQUIRED:-}" "\${DEV_CONCURRENCY:-}" "\${CUSTOM_A_SECRET:-}" "\${E2E_RESOURCE_GROUP:-}" \
  "\${DIFF_QA_GLOBS:-}" "\$(cd -- "\${BASH_SOURCE[0]%/*}" && pwd)" >> "\$MOCK_CALLS"
[[ -n "\${MOCK_EXIT_CODE:-}" ]] && exit "\$MOCK_EXIT_CODE"
exit 0
EOF
  chmod +x "$ws/$name"
}

for s in issue-loop.sh review-loop.sh e2e-loop.sh final-gate-loop.sh sync-github.sh cleanup-merged.sh release-loop.sh; do
  write_mock_loop "$s"
done

run_pool() {
  GONGCAO_HOME="$ghome" FLEET_CONFIG="$ghome/fleet.json" AUTO_RELOAD_ENABLED=0 \
    MOCK_CALLS="$log_dir/calls.log" bash "$ws/pool-worker.sh" "$@"
}

# 辅助：创建包含指定状态任务的最小 tasks.db
seed_tasks_db() {
  local slug="$1"; shift
  local db="$ghome/state/${slug}/tasks.db"
  mkdir -p "${db%/*}"
  python3 -B - "$db" "$@" <<'PY'
import sqlite3, sys
db, states = sys.argv[1], sys.argv[2:]
conn = sqlite3.connect(db)
conn.execute("CREATE TABLE IF NOT EXISTS tasks (id INTEGER PRIMARY KEY AUTOINCREMENT, state TEXT NOT NULL)")
conn.execute("DELETE FROM tasks")
for s in states:
    conn.execute("INSERT INTO tasks (state) VALUES (?)", (s,))
conn.commit(); conn.close()
PY
}

# ==============================================================================
# 1. 多项目 round-robin 轮转防饥饿 + 干净环境隔离（A 项目 env 不泄漏到 B/C）
# ==============================================================================
cat > "$ghome/fleet.json" <<'EOF'
{
  "max_online_projects": 3,
  "global_max_agents": 3,
  "projects": [
    { "repo": "acme/a", "enabled": true, "env": { "CUSTOM_A_SECRET": "topsecret", "E2E_RESOURCE_GROUP": "gpu", "DIFF_QA_GLOBS": "qa-a/*" } },
    { "repo": "acme/b", "enabled": true },
    { "repo": "acme/c", "enabled": true }
  ]
}
EOF
: > "$log_dir/calls.log"
for _ in 1 2 3 4; do run_pool dev --once >/dev/null; done

rr_order="$(awk -F'|' '{print $2}' "$log_dir/calls.log" | tr '\n' ',')"
assert_eq "repo=acme/a,repo=acme/b,repo=acme/c,repo=acme/a," "$rr_order" "round-robin must rotate A->B->C->A without starvation"

line_a="$(sed -n '1p' "$log_dir/calls.log")"
line_b="$(sed -n '2p' "$log_dir/calls.log")"
assert_contains "$line_a" "secret=topsecret|rgrp=gpu|globs=qa-a/*" "project A receives its own env"
assert_contains "$line_b" "secret=|rgrp=|globs=|" "project B must not inherit project A env"
assert_contains "$line_b" "once=1|idle=10|preacq=1|" "core dispatch sets ONCE=1, ONCE_IDLE_EXIT_CODE=10, GONGCAO_SLOT_PREACQUIRED=1"
assert_eq "0/3" "$(GONGCAO_HOME="$ghome" bash -c 'source "$1/lib/global-guard.sh"; global_agent_slots_summary 3' _ "$ws")" "agent slot released after dispatch"

# 2. WORKFLOW_STAGES / DEV_CONCURRENCY / E2E_RESOURCE_GROUP / MAX_INFLIGHT_PRS 约束
cat > "$ghome/fleet.json" <<'EOF'
{"max_online_projects":3,"global_max_agents":3,"projects":[
  {"repo":"acme/pr-only","enabled":true,"env":{"WORKFLOW_PRESET":"pr-gate"}},
  {"repo":"acme/dev-busy","enabled":true,"env":{"DEV_CONCURRENCY":"1"}},
  {"repo":"acme/dev-free","enabled":true,"env":{"WORKFLOW_PRESET":"standard"}}
]}
EOF
mkdir -p "$ghome/state/acme__dev-busy" "$ghome/state/acme__dev-free"
: > "$log_dir/calls.log"; rm -f "$ghome/state/.pool-rr-dev.cursor"
(flock -x 9; run_pool dev --once >/dev/null) 9>"$ghome/state/acme__dev-busy/issue-loop.lock"
assert_contains "$(cat "$log_dir/calls.log")" "repo=acme/dev-free|" "dev must skip pr-gate and DEV_CONCURRENCY=1 saturated projects"
# 未显式声明 DEV_CONCURRENCY 时默认 2 槽位：锁住槽位 1 仍派发并向子进程透传 DEV_CONCURRENCY=2
cat > "$ghome/fleet.json" <<'EOF'
{"max_online_projects":3,"global_max_agents":3,"projects":[{"repo":"acme/dev-free","enabled":true,"env":{"WORKFLOW_PRESET":"standard"}}]}
EOF
: > "$log_dir/calls.log"
(flock -x 9; run_pool dev --once >/dev/null) 9>"$ghome/state/acme__dev-free/issue-loop.lock"
assert_contains "$(cat "$log_dir/calls.log")" "repo=acme/dev-free|slug=acme__dev-free|once=1|idle=10|preacq=1|devc=2|" "default DEV_CONCURRENCY=2 must be forwarded to issue-loop when slot 1 is busy"

# E2E_RESOURCE_GROUP=gpu 被占时跳过 A 优先调度 B
cat > "$ghome/fleet.json" <<'EOF'
{"max_online_projects":3,"global_max_agents":3,"projects":[{"repo":"acme/gpu-proj","enabled":true,"resource_group":"gpu"},{"repo":"acme/cpu-proj","enabled":true}]}
EOF
mkdir -p "$ghome/locks"; : > "$log_dir/calls.log"; rm -f "$ghome/state/.pool-rr-e2e.cursor"
(flock -x 9; run_pool e2e --once >/dev/null) 9>"$ghome/locks/resource-gpu.lock"
assert_contains "$(cat "$log_dir/calls.log")" "e2e-loop.sh|repo=acme/cpu-proj|" "e2e must skip busy E2E_RESOURCE_GROUP and dispatch non-conflicting project"

# MAX_INFLIGHT_PRS=1 限流 todo 但放行 changes-requested
cat > "$ghome/fleet.json" <<'EOF'
{"max_online_projects":3,"global_max_agents":3,"projects":[{"repo":"acme/bp","enabled":true,"env":{"TASK_BACKEND":"local","MAX_INFLIGHT_PRS":"1"}}]}
EOF
seed_tasks_db "acme__bp" "in-review" "todo"
: > "$log_dir/calls.log"
rc=0; run_pool dev --once >/dev/null || rc=$?
assert_eq "10" "$rc" "MAX_INFLIGHT_PRS=1 must throttle todo and return idle code 10"
[[ ! -s "$log_dir/calls.log" ]] || fail "throttled todo must not spawn issue-loop"

seed_tasks_db "acme__bp" "in-review" "todo" "changes-requested"
run_pool dev --once >/dev/null
assert_contains "$(cat "$log_dir/calls.log")" "repo=acme/bp|" "changes-requested rework must bypass MAX_INFLIGHT_PRS backpressure"

# ==============================================================================
# 3. 先控槽再认领 + 下游优先（final-gate > e2e > review > changes-requested > todo）
# ==============================================================================
cat > "$ghome/fleet.json" <<'EOF'
{
  "max_online_projects": 3,
  "global_max_agents": 1,
  "projects": [
    { "repo": "acme/todo-p", "enabled": true, "env": { "TASK_BACKEND": "local" } },
    { "repo": "acme/down-p", "enabled": true, "env": { "TASK_BACKEND": "local" } }
  ]
}
EOF
seed_tasks_db "acme__todo-p" "todo"
seed_tasks_db "acme__down-p" "e2e-passed"

# 3a. 槽位已满 -> dev 直接返回 10，绝不启动 issue-loop 提前锁任务
: > "$log_dir/calls.log"
(
  flock -x 9
  rc=0; run_pool dev --once >/dev/null || rc=$?
  assert_eq "10" "$rc" "full GLOBAL_MAX_AGENTS must prevent dev from claiming task"
) 9>"$ghome/locks/agent-slot-1.lock"
[[ ! -s "$log_dir/calls.log" ]] || fail "dev must not invoke issue-loop when global agent slots are full"

# 3b. 下游优先：唯一空闲槽位应礼让给 final-gate (e2e-passed > todo)
: > "$log_dir/calls.log"
rc=0; run_pool dev --once >/dev/null || rc=$?
assert_eq "10" "$rc" "dev must yield last slot to pending final-gate"
[[ ! -s "$log_dir/calls.log" ]] || fail "dev must not grab slot needed by final-gate"
run_pool final-gate --once >/dev/null
assert_contains "$(cat "$log_dir/calls.log")" "final-gate-loop.sh|repo=acme/down-p|" "final-gate consumes e2e-passed with priority"

# 3c. dev 内部优先级：changes-requested 优先于 todo（即使游标在 todo-p）
seed_tasks_db "acme__todo-p" "todo"
seed_tasks_db "acme__down-p" "changes-requested"
printf '0\n' > "$ghome/state/.pool-rr-dev.cursor"
: > "$log_dir/calls.log"
run_pool dev --once >/dev/null
assert_contains "$(cat "$log_dir/calls.log")" "issue-loop.sh|repo=acme/down-p|" "dev must prioritize changes-requested over todo across projects"

# ==============================================================================
# 4. maintenance 角色（hybrid sync / cleanup-merged / release）
# ==============================================================================
mkdir -p "$fixture/git-h" "$fixture/git-l"
git init -q "$fixture/git-h"; git init -q "$fixture/git-l"
cat > "$ghome/fleet.json" <<EOF
{
  "max_online_projects": 3,
  "global_max_agents": 3,
  "projects": [
    { "repo": "acme/hyb", "enabled": true, "repo_dir": "$fixture/git-h", "env": { "TASK_BACKEND": "hybrid", "WORKFLOW_PRESET": "full-delivery" } },
    { "repo": "acme/loc", "enabled": true, "repo_dir": "$fixture/git-l", "env": { "TASK_BACKEND": "local", "WORKFLOW_PRESET": "standard" } }
  ]
}
EOF
: > "$log_dir/calls.log"
run_pool maintenance --once >/dev/null
mcalls="$(cat "$log_dir/calls.log")"
assert_contains "$mcalls" "sync-github.sh|repo=acme/hyb|" "maintenance runs sync-github for hybrid project"
assert_contains "$mcalls" "cleanup-merged.sh|repo=acme/hyb|" "maintenance runs cleanup-merged for hyb"
assert_contains "$mcalls" "release-loop.sh|repo=acme/hyb|" "maintenance runs release-loop when release stage enabled"
assert_not_contains "$mcalls" "sync-github.sh|repo=acme/loc|" "maintenance skips sync-github for local backend"
assert_contains "$mcalls" "cleanup-merged.sh|repo=acme/loc|" "maintenance runs cleanup-merged for loc"
assert_not_contains "$mcalls" "release-loop.sh|repo=acme/loc|" "maintenance skips release-loop when release disabled"

# 4a. maintenance cleanup-merged 独立按 POOL_CLEANUP_INTERVAL 节流（sync-github 保持高频，--once 不跳过，项目间互不影响）
rm -f "$ghome/state"/.pool-cleanup-*.ts; : > "$log_dir/calls.log"
GONGCAO_HOME="$ghome" FLEET_CONFIG="$ghome/fleet.json" AUTO_RELOAD_ENABLED=0 \
  POOL_MAINT_INTERVAL=1 POOL_CLEANUP_INTERVAL=60 MOCK_CALLS="$log_dir/calls.log" \
  bash "$ws/pool-worker.sh" maintenance >/dev/null 2>&1 &
maint_pid=$!
for _ in $(seq 1 80); do
  _sc="$(grep -c '^sync-github\.sh|repo=acme/hyb|' "$log_dir/calls.log" 2>/dev/null || true)"
  (( ${_sc:-0} >= 3 )) && break
  sleep 0.1
done
kill -TERM "$maint_pid" 2>/dev/null || true; wait "$maint_pid" 2>/dev/null || true
(( "$(grep -c '^sync-github\.sh|repo=acme/hyb|' "$log_dir/calls.log")" >= 3 )) || fail "sync-github must keep running at POOL_MAINT_INTERVAL"
assert_eq "1" "$(grep -c '^cleanup-merged\.sh|repo=acme/hyb|' "$log_dir/calls.log")" "cleanup-merged for hyb must be throttled within POOL_CLEANUP_INTERVAL"
assert_eq "1" "$(grep -c '^cleanup-merged\.sh|repo=acme/loc|' "$log_dir/calls.log")" "cleanup-merged for loc must be throttled within POOL_CLEANUP_INTERVAL"

# --once 模式即使刚清理过也不跳过 cleanup-merged
: > "$log_dir/calls.log"
POOL_CLEANUP_INTERVAL=60 run_pool maintenance --once >/dev/null
assert_eq "1" "$(grep -c '^cleanup-merged\.sh|repo=acme/hyb|' "$log_dir/calls.log")" "maintenance --once must not skip cleanup-merged for hyb"
assert_eq "1" "$(grep -c '^cleanup-merged\.sh|repo=acme/loc|' "$log_dir/calls.log")" "maintenance --once must not skip cleanup-merged for loc"

# 仅让 acme/loc 超过清理间隔 -> 下次常驻轮询仅清理 loc，继续跳过 hyb
printf '%d\n' "$(( $(date '+%s') - 120 ))" > "$ghome/state/.pool-cleanup-acme__loc.ts"
: > "$log_dir/calls.log"
GONGCAO_HOME="$ghome" FLEET_CONFIG="$ghome/fleet.json" AUTO_RELOAD_ENABLED=0 \
  POOL_MAINT_INTERVAL=30 POOL_CLEANUP_INTERVAL=60 MOCK_CALLS="$log_dir/calls.log" \
  bash "$ws/pool-worker.sh" maintenance >/dev/null 2>&1 &
maint_pid=$!
for _ in $(seq 1 40); do
  grep -q '^sync-github\.sh|repo=acme/hyb|' "$log_dir/calls.log" 2>/dev/null && grep -q '^cleanup-merged\.sh|repo=acme/loc|' "$log_dir/calls.log" 2>/dev/null && break
  sleep 0.1
done
kill -TERM "$maint_pid" 2>/dev/null || true; wait "$maint_pid" 2>/dev/null || true
assert_eq "0" "$(grep -c '^cleanup-merged\.sh|repo=acme/hyb|' "$log_dir/calls.log" || true)" "fresh hyb must remain throttled"
assert_eq "1" "$(grep -c '^cleanup-merged\.sh|repo=acme/loc|' "$log_dir/calls.log")" "expired loc must trigger cleanup-merged"

# 4b. maintenance 真实 sync-github 必须加载 projects/<slug>/workflow.env（MERGE_APPROVERS 白名单防绕过）
cat > "$fixture/mock-gh-approver.sh" <<'EOF'
#!/usr/bin/bash
case "$1" in
  list-issues) printf '[{"number":7,"title":"T","body":"B","url":"https://gh/7","labels":[{"name":"agy:todo"}]}]\n' ;;
  list-prs) printf '[]\n' ;;
  get-issue-comments) printf '[{"author":"collab-bob","author_association":"COLLABORATOR","created_at":"2026-01-01T00:00:00Z","body":"/approve-merge 1234567"},{"author":"simonjiao","author_association":"OWNER","created_at":"2026-01-01T00:01:00Z","body":"/approve-merge 1234567"}]\n' ;;
  *) printf '[]\n' ;;
esac
EOF
chmod +x "$fixture/mock-gh-approver.sh"
cat > "$ghome/fleet.json" <<'EOF'
{"max_online_projects":3,"global_max_agents":3,"projects":[{"repo":"simonjiao/image_roi_edit","enabled":true}]}
EOF
GONGCAO_HOME="$ghome" FLEET_CONFIG="$ghome/fleet.json" AUTO_RELOAD_ENABLED=0 \
  GH_STATE_BIN="$fixture/mock-gh-approver.sh" bash "$repo_dir/pool-worker.sh" maintenance --once >/dev/null
dec_out="$(STATE_ROOT="$ghome/state/simonjiao__image_roi_edit" "$repo_dir/task.sh" context 1 --format md)"
assert_not_contains "$dec_out" "collab-bob" "maintenance sync-github must enforce workflow.env MERGE_APPROVERS and reject unauthorized COLLABORATOR"
assert_contains "$dec_out" "simonjiao" "maintenance sync-github must accept authorized MERGE_APPROVERS owner"

# ==============================================================================
# 5. e2e 角色 SIGINT & SIGTERM 信号透传与宿主机租约清理
# ==============================================================================
cat > "$ws/e2e-loop.sh" <<'EOF'
#!/usr/bin/bash
set -euo pipefail
on_sig() { printf 'CLEANED:%s\n' "$1" > "$E2E_CLEAN_MARKER"; exit 130; }
trap 'on_sig INT' INT
trap 'on_sig TERM' TERM
printf 'READY\n' > "$E2E_READY_MARKER"
sleep 30 &
wait $! || true
EOF
chmod +x "$ws/e2e-loop.sh"
cat > "$ghome/fleet.json" <<'EOF'
{
  "max_online_projects": 3,
  "global_max_agents": 2,
  "projects": [{ "repo": "acme/sig-proj", "enabled": true }]
}
EOF

for sig in INT TERM; do
  rm -f "$fixture/e2e.ready" "$fixture/e2e.cleaned"
  GONGCAO_HOME="$ghome" FLEET_CONFIG="$ghome/fleet.json" AUTO_RELOAD_ENABLED=0 \
    E2E_READY_MARKER="$fixture/e2e.ready" E2E_CLEAN_MARKER="$fixture/e2e.cleaned" \
    python3 -B -c 'import os,signal,sys; signal.signal(signal.SIGINT, signal.SIG_DFL); os.execvp(sys.argv[1], sys.argv[1:])' \
    bash "$ws/pool-worker.sh" e2e --once >/dev/null 2>&1 &
  wpid=$!
  for _ in $(seq 1 40); do [[ -f "$fixture/e2e.ready" ]] && break; sleep 0.05; done
  [[ -f "$fixture/e2e.ready" ]] || fail "e2e child did not start for SIG${sig}"
  kill "-${sig}" "$wpid"
  wait "$wpid" 2>/dev/null || true
  assert_eq "CLEANED:${sig}" "$(cat "$fixture/e2e.cleaned" 2>/dev/null || true)" "e2e pool-worker must forward SIG${sig} to child for lease cleanup"
  assert_eq "0/2" "$(GONGCAO_HOME="$ghome" bash -c 'source "$1/lib/global-guard.sh"; global_agent_slots_summary 2' _ "$ws")" "slot must be released after SIG${sig}"
done
# 5b. 空闲轮询休眠态收到 SIGINT 须在 2s 内退出码 130 退出且不残留 sleep 子进程
cat > "$ghome/fleet.json" <<'EOF'
{"max_online_projects":3,"global_max_agents":2,"projects":[{"repo":"acme/no-e2e","enabled":true,"env":{"WORKFLOW_PRESET":"fast-track"}}]}
EOF
idle_log="$fixture/e2e-idle.log"
GONGCAO_HOME="$ghome" FLEET_CONFIG="$ghome/fleet.json" AUTO_RELOAD_ENABLED=0 POOL_POLL_INTERVAL=30 \
  python3 -B -c 'import os,signal,sys; signal.signal(signal.SIGINT, signal.SIG_DFL); os.execvp(sys.argv[1], sys.argv[1:])' \
  bash "$ws/pool-worker.sh" e2e >"$idle_log" 2>&1 &
idle_pid=$!
for _ in $(seq 1 40); do grep -q "空闲等待中" "$idle_log" 2>/dev/null && break; sleep 0.05; done
grep -q "空闲等待中" "$idle_log" || fail "idle e2e worker did not enter sleep"
t0=$SECONDS; kill -INT "$idle_pid"; idle_rc=0; wait "$idle_pid" || idle_rc=$?; elapsed=$((SECONDS - t0))
assert_eq "130" "$idle_rc" "idle e2e worker must exit 130 on SIGINT"
(( elapsed <= 2 )) || fail "idle e2e worker took ${elapsed}s (>2s) to exit on SIGINT"
[[ -z "$(ps -o pid= --ppid "$idle_pid" 2>/dev/null || true)" ]] || fail "idle sleep child leaked after SIGINT"
write_mock_loop "e2e-loop.sh"

# ==============================================================================
# 6. Tag 快照派发 + 热改 fleet.json 生效 + monitor 聚合 [slug] 日志
# ==============================================================================
src_repo="$fixture/src-repo"
mkdir -p "$src_repo/lib"
cp "$ws/pool-worker.sh" "$ws/issue-loop.sh" "$src_repo/"
cp "$ws/lib/workflow-config.sh" "$ws/lib/global-guard.sh" "$ws/lib/auto-reload.sh" "$src_repo/lib/"
git init -q "$src_repo"
git -C "$src_repo" config user.email "pool@example.invalid"
git -C "$src_repo" config user.name "Pool Tester"
git -C "$src_repo" add .
git -C "$src_repo" commit -q -m "v0.2.0"
git -C "$src_repo" tag v0.2.0
tag_sha="$(git -C "$src_repo" rev-parse HEAD)"

cat > "$ghome/fleet.json" <<'EOF'
{
  "max_online_projects": 3,
  "global_max_agents": 3,
  "projects": [
    { "repo": "acme/hot-a", "enabled": true },
    { "repo": "acme/hot-b", "enabled": true }
  ]
}
EOF
: > "$log_dir/calls.log"
GONGCAO_HOME="$ghome" FLEET_CONFIG="$ghome/fleet.json" AUTO_RELOAD_ENABLED=1 \
  GONGCAO_SOURCE_DIR="$src_repo" GONGCAO_RELEASES_DIR="$ghome/runtime-releases" \
  MOCK_CALLS="$log_dir/calls.log" bash "$ws/pool-worker.sh" dev --once >/dev/null
assert_contains "$(cat "$log_dir/calls.log")" "dir=${ghome}/runtime-releases/v0.2.0-${tag_sha:0:12}" "pool-worker must dispatch from materialized tag snapshot"

# 热改 fleet.json：禁用 hot-a，启用 hot-c
cat > "$ghome/fleet.json" <<'EOF'
{
  "max_online_projects": 3,
  "global_max_agents": 3,
  "projects": [
    { "repo": "acme/hot-a", "enabled": false },
    { "repo": "acme/hot-b", "enabled": true },
    { "repo": "acme/hot-c", "enabled": true }
  ]
}
EOF
: > "$log_dir/calls.log"
run_pool dev --once >/dev/null; run_pool dev --once >/dev/null
assert_not_contains "$(cat "$log_dir/calls.log")" "repo=acme/hot-a|" "hot-disabled project must not be dispatched"
assert_contains "$(cat "$log_dir/calls.log")" "repo=acme/hot-c|" "hot-enabled project must take effect immediately"

mkdir -p "$ghome/state/acme__hot-a" "$ghome/state/acme__hot-b" "$ghome/state/acme__hot-c"
printf '[ts] disabled-event\n' > "$ghome/state/acme__hot-a/activity.log"
printf '[ts] beta-event\n' > "$ghome/state/acme__hot-b/activity.log"
printf '[ts] gamma-event\n' > "$ghome/state/acme__hot-c/activity.log"
mon_out="$(run_pool monitor --once)"
assert_contains "$mon_out" "[acme__hot-b] [ts] beta-event" "monitor prefixes enabled project B with [slug]"
assert_contains "$mon_out" "[acme__hot-c] [ts] gamma-event" "monitor prefixes enabled project C with [slug]"
assert_not_contains "$mon_out" "[acme__hot-a]" "monitor excludes disabled project A"

# ==============================================================================
# 7. 单 Session 统一编排 start / status / reload / stop（5 窗口 7 pane）
# ==============================================================================
tmux_state="$fixture/tmux-state"; mkdir -p "$tmux_state" "$fixture/tbin"
cat > "$fixture/tbin/tmux" <<'EOF'
#!/usr/bin/bash
set -euo pipefail
cmd="${1:-}"; shift || true
printf '%s %s\n' "$cmd" "$*" >> "$MOCK_TMUX_LOG"
case "$cmd" in
  has-session) [[ -f "$MOCK_TMUX_STATE/$2" ]] ;;
  list-sessions) for f in "$MOCK_TMUX_STATE"/*; do [[ -f "$f" ]] && printf '%s\n' "${f##*/}"; done ;;
  list-windows)
    s=""; while (( $# > 0 )); do [[ "$1" == "-t" ]] && { s="$2"; shift 2; } || shift; done
    [[ -f "$MOCK_TMUX_STATE/$s" ]] && cat "$MOCK_TMUX_STATE/$s" ;;
  new-session)
    s=""; w="win"; while (( $# > 0 )); do case "$1" in -s) s="$2"; shift 2;; -n) w="$2"; shift 2;; *) shift;; esac; done
    printf '%s\n' "$w" > "$MOCK_TMUX_STATE/$s" ;;
  new-window)
    s=""; w="win"; while (( $# > 0 )); do case "$1" in -t) s="${2%:}"; shift 2;; -n) w="$2"; shift 2;; *) shift;; esac; done
    printf '%s\n' "$w" >> "$MOCK_TMUX_STATE/$s" ;;
  kill-session) rm -f "$MOCK_TMUX_STATE/$2" ;;
  display-message) printf '1\n' ;;
  attach-session) [[ -f "$MOCK_TMUX_STATE/$2" ]] || exit 1; printf 'ATTACHED:%s\n' "$2" ;;
  split-window|set-option|select-layout|select-window|send-keys) ;;
esac
EOF
chmod +x "$fixture/tbin/tmux"

run_start() {
  MOCK_TMUX_STATE="$tmux_state" MOCK_TMUX_LOG="$fixture/tmux.log" PATH="$fixture/tbin:$PATH" \
    GONGCAO_HOME="$ghome" FLEET_CONFIG="$ghome/fleet.json" AUTO_RELOAD_ENABLED=0 \
    bash "$ws/start-gongcao.sh" "$@"
}

: > "$fixture/tmux.log"
st_out="$(run_start start)"
assert_contains "$st_out" "已启动统一池 tmux 会话: gongcao（5 窗口 / 7 pane）" "start creates 5-window 7-pane unified gongcao session"
assert_eq $'dev\nreview\ne2e\nfinal-gate\nmonitor' "$(cat "$tmux_state/gongcao")" "exact 5 windows created"
assert_eq "2" "$(grep -c '^split-window ' "$fixture/tmux.log")" "dev + monitor splits yield 7 total panes"
for p_cmd in new-session new-window split-window; do
  assert_contains "$(grep "^${p_cmd} " "$fixture/tmux.log" | head -n 1)" "-u WORKFLOW_PRESET -u WORKFLOW_STAGES -u TASK_BACKEND" "${p_cmd} pane env must unset leaked workflow vars"
done
rm -f "$tmux_state/gongcao"; : > "$fixture/tmux.log"
WORKFLOW_PRESET=pr-gate POOL_CLEANUP_INTERVAL=600 run_start start >/dev/null
assert_contains "$(grep '^new-session ' "$fixture/tmux.log")" "-u WORKFLOW_PRESET -u WORKFLOW_STAGES -u TASK_BACKEND" "explicit WORKFLOW_PRESET still unsets first"
assert_contains "$(grep '^new-session ' "$fixture/tmux.log")" "WORKFLOW_PRESET=pr-gate" "explicit WORKFLOW_PRESET forwarded after -u"
assert_contains "$(grep 'pool-worker\.sh maintenance' "$fixture/tmux.log")" "POOL_CLEANUP_INTERVAL=600" "POOL_CLEANUP_INTERVAL forwarded to maintenance pane"

assert_contains "$(run_start status)" "在线项目 : 2/3" "status reports 2/3 enabled online projects"
assert_eq "ATTACHED:gongcao" "$(run_start attach)" "attach targets unified gongcao session"

# 全禁用后 reload 自动优雅停止统一会话
cat > "$ghome/fleet.json" <<'EOF'
{ "max_online_projects": 3, "global_max_agents": 3, "projects": [{ "repo": "acme/hot-b", "enabled": false }] }
EOF
rel_out="$(run_start reload)"
assert_contains "$rel_out" "已停止 tmux 会话: gongcao" "reload stops unified session when all projects disabled"
assert_contains "$(cat "$fixture/tmux.log")" "send-keys -t gongcao:e2e C-c" "stop sends C-c to e2e pane before kill-session"
[[ ! -f "$tmux_state/gongcao" ]] || fail "gongcao session must be stopped after all-disabled reload"

printf 'PASS: pool-worker.sh all checks succeeded!\n'
