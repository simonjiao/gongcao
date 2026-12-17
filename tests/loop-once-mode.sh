#!/usr/bin/bash
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/lib/clean-env.sh"

repo_dir="$(cd -- "${BASH_SOURCE[0]%/*}/.." && pwd)"
fixture="$(mktemp -d)"
trap 'rm -rf -- "$fixture"' EXIT

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
assert_eq() {
  local want="$1" got="$2" msg="${3:-mismatch}"
  [[ "$want" == "$got" ]] || fail "${msg}: want=[${want}] got=[${got}]"
}
run_expect_rc() {
  local want_rc="$1" msg="$2"; shift 2
  local rc=0
  timeout 45 "$@" >"$fixture/last.log" 2>&1 || rc=$?
  assert_eq "$want_rc" "$rc" "${msg} (log: $(tail -n 20 "$fixture/last.log"))"
}

# 0. 语法检查
for f in \
  "$repo_dir/lib/workflow-config.sh" \
  "$repo_dir/issue-loop.sh" \
  "$repo_dir/lib/issue-loop.sh" \
  "$repo_dir/review-loop.sh" \
  "$repo_dir/e2e-loop.sh" \
  "$repo_dir/final-gate-loop.sh"; do
  bash -n "$f" || fail "bash -n failed for $f"
done

# 1. 准备本地 Git 仓库、Mock CLI（codex/gh）以及带新 tag 的假源码仓（验证 --once 跳过 auto_reload）
mkdir -p "$fixture/repo" "$fixture/bin" "$fixture/home/codex" "$fixture/home/codex-review" "$fixture/mock" "$fixture/fake-src"
git init -q "$fixture/repo"
git -C "$fixture/repo" config user.email "once@example.invalid"
git -C "$fixture/repo" config user.name "Once Tester"
printf 'base\n' > "$fixture/repo/app.txt"
git -C "$fixture/repo" add app.txt
git -C "$fixture/repo" commit -q -m "init"
git -C "$fixture/repo" branch -M main

git init -q "$fixture/fake-src"
git -C "$fixture/fake-src" config user.email "once@example.invalid"
git -C "$fixture/fake-src" config user.name "Once Tester"
printf 'broken syntax ((\n' > "$fixture/fake-src/review-loop.sh"
git -C "$fixture/fake-src" add review-loop.sh
git -C "$fixture/fake-src" commit -q -m "v9.9.9"
git -C "$fixture/fake-src" tag v9.9.9

cat > "$fixture/bin/gh" <<'EOF'
#!/usr/bin/bash
[[ "${1:-}" == "--version" ]] && { printf 'gh version mock\n'; exit 0; }
exit 0
EOF
cat > "$fixture/bin/codex" <<'EOF'
#!/usr/bin/bash
set -euo pipefail
case "${1:-}" in
  --version) printf 'codex mock 1.0\n'; exit 0 ;;
  login) printf 'login-called\n' >> "$MOCK_DIR/login.log"; exit 0 ;;
esac
out=""
while (( $# > 0 )); do
  case "$1" in
    -o|--output-last-message) out="$2"; shift 2 ;;
    *) shift ;;
  esac
done
prompt="$(cat)"
printf 'call\n' >> "$MOCK_DIR/codex-calls.log"
if [[ "$prompt" == *"终审合入门禁官"* ]]; then
  jq -n '{
    verdict:"merge", summary:"终审通过", pr_title:"feat: once mode task",
    pr_body:"Closes #1\n\n完成。", issue_closing_note:"已合入",
    merge_method:"merge", merge_method_reason:"默认 merge",
    checklist:[{item:"核对",status:"pass",note:"ok"}],
    blocking_issues:[], follow_up_issues:[], queue_next_issues:[], non_blocking_notes:[]
  }' > "$out"
elif [[ "$prompt" == *"端到端"* && "$prompt" == *"artifacts-"* ]]; then
  [[ -f "$GONGCAO_HOME/locks/resource-testgpu.owner" ]] || { printf 'missing resource lock\n' >&2; exit 42; }
  printf 'locked\n' > "$MOCK_DIR/e2e-lock-seen"
  art_dir="$(printf '%s\n' "$prompt" | grep -oE '/[^`[:space:]]+/artifacts-[0-9-]+' | head -n 1)"
  mkdir -p "$art_dir"
  printf 'ok\n' > "$art_dir/check.log"
  jq -n '{
    verdict:"pass", summary:"E2E 通过", environment:"local", failure_stage:"",
    reproducible_in_dev_sandbox:true,
    scenarios:[{id:"S1",name:"主流程校验",status:"passed",details:"ok",evidence_paths:["check.log"]}],
    failure_details:[], evidence_paths:["check.log"], remaining_risks:[]
  }' > "$out"
elif [[ "$prompt" == *"TASK_ROLE=agent-review"* ]]; then
  jq -n '{
    verdict:"approve", summary:"代码评审通过", e2e_decision:"run_e2e",
    e2e_decision_reason:"执行 S1", e2e_reused_sha:"", e2e_checks:["主流程校验"],
    e2e_plan:[{id:"S1",scenario:"主流程校验",capability_basis:"支持",entrypoint:"app.txt",preflight_hint:"echo ok",preserve_first_run:false}],
    requirements_coverage:[], previous_blocker_dispositions:[], blocking_issues:[], non_blocking_notes:[],
    requires_human_decision:false
  }' > "$out"
else
  printf 'dev-change\n' >> app.txt
  printf '{"status":"completed","summary":"已完成开发","blocked_reason":"","commit_message":"feat: once task","branch_name":"feat/once-task"}\n' > "$out"
fi
EOF
chmod +x "$fixture/bin/gh" "$fixture/bin/codex"

export PATH="$fixture/bin:$PATH"
export LANG="${LANG:-C.UTF-8}"
export MOCK_DIR="$fixture/mock"
export GONGCAO_HOME="$fixture/home"
export REPO_DIR="$fixture/repo"
export REPO_SLUG="once-demo"
export STATE_ROOT="$fixture/home/state/once-demo"
export TASK_BACKEND="local"
export WORKFLOW_PRESET="human-eval"
export DEV_ENGINE="codex" REVIEW_ENGINE="codex" E2E_ENGINE="codex" FINAL_GATE_ENGINE="codex"
export INIT_LABELS="0" POLL_INTERVAL="600" AUTO_RELOAD_ENABLED="1"
export AUTO_MERGE="1" REQUIRE_CI_PASS="0" CREATE_FOLLOWUP_ISSUES="0" AUTO_QUEUE_NEXT_ISSUES="0"
export GONGCAO_SOURCE_DIR="$fixture/fake-src"
export GONGCAO_RELEASES_DIR="$fixture/releases"

# 2. 入口参数、login 兼容与 --help / 非法参数校验
for loop in issue-loop.sh review-loop.sh e2e-loop.sh final-gate-loop.sh; do
  run_expect_rc 0 "$loop --help" "$repo_dir/$loop" --help
  run_expect_rc 2 "$loop --bad-flag" "$repo_dir/$loop" --bad-flag
  run_expect_rc 0 "$loop login" "$repo_dir/$loop" login
done
assert_eq "4" "$(wc -l < "$MOCK_DIR/login.log" | tr -d ' ')" "all 4 loops must preserve login action"

# 3. 4 个循环空闲队列：--once 默认退出 0；ONCE=1 + ONCE_IDLE_EXIT_CODE=10 立即退出 10 且不触发 auto_reload
for loop in issue-loop.sh review-loop.sh e2e-loop.sh final-gate-loop.sh; do
  run_expect_rc 0 "$loop --once idle default rc" "$repo_dir/$loop" --once
  run_expect_rc 10 "$loop ONCE=1 idle custom rc=10" env ONCE=1 ONCE_IDLE_EXIT_CODE=10 "$repo_dir/$loop"
done
[[ ! -d "$fixture/releases" ]] || fail "--once must skip auto_reload materialization"
flock -n "$STATE_ROOT/issue-loop.lock" true || fail "issue-loop.lock must be released after --once idle exit"

# 4. 配额冷却、背压暂缓、拉取失败：--once 不休眠并立即返回 ONCE_IDLE_EXIT_CODE=10
t1_id="$(jq -r '.id' <<<"$("$repo_dir/task.sh" create --title "任务一" --description $'生产代码：20 行\n内部测试：20 行\n长期 QA 预算：0 行' --delivery-mode local-merge)")"
t2_id="$(jq -r '.id' <<<"$("$repo_dir/task.sh" create --title "任务二" --description $'生产代码：20 行\n内部测试：20 行\n长期 QA 预算：0 行' --delivery-mode local-merge)")"
assert_eq "1" "$t1_id" "task 1 id"
assert_eq "2" "$t2_id" "task 2 id"

future_ep=$(( $(date '+%s') + 300 ))
bash -c 'source "$1/lib/global-guard.sh"; global_quota_record codex "$2" "$3" "$4"' \
  _ "$repo_dir" "$GONGCAO_HOME/codex" "$future_ep" "$STATE_ROOT/quota_reset_until.codex"
bash -c 'source "$1/lib/global-guard.sh"; global_quota_record codex "$2" "$3"' \
  _ "$repo_dir" "$GONGCAO_HOME/codex-review" "$future_ep"
run_expect_rc 10 "issue-loop --once quota cooldown" env ONCE_IDLE_EXIT_CODE=10 "$repo_dir/issue-loop.sh" --once
run_expect_rc 10 "review-loop --once quota cooldown" env ONCE_IDLE_EXIT_CODE=10 "$repo_dir/review-loop.sh" --once
assert_eq "todo" "$(jq -r '.state' <<<"$("$repo_dir/task.sh" get 1)")" "quota cooldown must not claim task 1"
bash -c 'source "$1/lib/global-guard.sh"; global_quota_clear codex "$2" "$3"; global_quota_clear codex "$4"' \
  _ "$repo_dir" "$GONGCAO_HOME/codex" "$STATE_ROOT/quota_reset_until.codex" "$GONGCAO_HOME/codex-review"

# 拉取失败：使用始终失败的假 GH_STATE_BIN
cat > "$fixture/fail-gh-state.sh" <<'EOF'
#!/usr/bin/bash
exit 1
EOF
chmod +x "$fixture/fail-gh-state.sh"
run_expect_rc 10 "issue-loop --once poll failure" env TASK_BACKEND=github GH_STATE_BIN="$fixture/fail-gh-state.sh" ONCE_IDLE_EXIT_CODE=10 "$repo_dir/issue-loop.sh" --once

# 5. 槽位锁保持生效：占用 issue-loop.lock 时 --once 立即报错退出 1
(
  flock -x 9
  run_expect_rc 1 "issue-loop --once must respect slot lock" "$repo_dir/issue-loop.sh" --once
) 9>"$STATE_ROOT/issue-loop.lock"

# 6. 4 个循环各自消费 1 单后退出 0（不进入第二轮），并释放全部锁与资源守卫
run_expect_rc 0 "issue-loop --once consume task 1" env ONCE_IDLE_EXIT_CODE=10 "$repo_dir/issue-loop.sh" --once
assert_eq "in-review" "$(jq -r '.state' <<<"$("$repo_dir/task.sh" get 1)")" "task 1 must move to in-review"
assert_eq "todo" "$(jq -r '.state' <<<"$("$repo_dir/task.sh" get 2)")" "task 2 must stay todo (single task consumed)"
flock -n "$STATE_ROOT/issue-loop.lock" true || fail "issue-loop.lock leaked after consume"
flock -n "$STATE_ROOT/issue-locks/issue-1.lock" true || fail "issue-1.lock leaked after consume"
assert_eq "0/3" "$(bash -c 'source "$1/lib/global-guard.sh"; global_agent_slots_summary 3' _ "$repo_dir")" "global agent slots released"

# 背压暂缓：此时任务 1 为在途 in-review PR，任务 2 仍在 todo；MAX_INFLIGHT_PRS=1 立即退出 10 且不认领任务 2
run_expect_rc 10 "issue-loop --once backpressure" env MAX_INFLIGHT_PRS=1 ONCE_IDLE_EXIT_CODE=10 "$repo_dir/issue-loop.sh" --once
assert_eq "todo" "$(jq -r '.state' <<<"$("$repo_dir/task.sh" get 2)")" "backpressure must not claim task 2"

run_expect_rc 0 "review-loop --once consume PR 1" env ONCE_IDLE_EXIT_CODE=10 "$repo_dir/review-loop.sh" --once
assert_eq "approved" "$(jq -r '.state' <<<"$("$repo_dir/task.sh" get 1)")" "PR 1 must move to approved"
run_expect_rc 10 "review-loop --once idle after consume" env ONCE_IDLE_EXIT_CODE=10 "$repo_dir/review-loop.sh" --once

run_expect_rc 0 "e2e-loop --once consume PR 1 with resource lock" env E2E_RESOURCE_GROUP=testgpu ONCE_IDLE_EXIT_CODE=10 "$repo_dir/e2e-loop.sh" --once
assert_eq "e2e-passed" "$(jq -r '.state' <<<"$("$repo_dir/task.sh" get 1)")" "PR 1 must move to e2e-passed"
[[ -s "$MOCK_DIR/e2e-lock-seen" ]] || fail "e2e-loop --once must acquire E2E_RESOURCE_GROUP lock during run"
[[ ! -e "$GONGCAO_HOME/locks/resource-testgpu.owner" ]] || fail "E2E_RESOURCE_GROUP owner file must be cleaned on exit"
flock -n "$GONGCAO_HOME/locks/resource-testgpu.lock" true || fail "E2E_RESOURCE_GROUP lock leaked on exit"

run_expect_rc 0 "final-gate-loop --once consume PR 1 -> ready-to-merge" env ONCE_IDLE_EXIT_CODE=10 "$repo_dir/final-gate-loop.sh" --once
assert_eq "ready-to-merge" "$(jq -r '.state' <<<"$("$repo_dir/task.sh" get 1)")" "PR 1 must pause at ready-to-merge"

# 7. Final Gate Owner 审批轮询单次动作：完成 1 笔 Owner 放行切标后退出 0（无需调 codex），再跑一次完成合入
calls_before="$(wc -l < "$MOCK_DIR/codex-calls.log" | tr -d ' ')"
head_sha="$("$repo_dir/task.sh" anchor get 1 head_sha)"
"$repo_dir/task.sh" decide 1 approve --author simonjiao --sha "$head_sha" --body "GO" >/dev/null
run_expect_rc 0 "final-gate-loop --once owner approval poll action" env ONCE_IDLE_EXIT_CODE=10 "$repo_dir/final-gate-loop.sh" --once
assert_eq "e2e-passed" "$(jq -r '.state' <<<"$("$repo_dir/task.sh" get 1)")" "owner approval poll must transition to e2e-passed"
assert_eq "$calls_before" "$(wc -l < "$MOCK_DIR/codex-calls.log" | tr -d ' ')" "owner poll --once must exit 0 before invoking codex"

run_expect_rc 0 "final-gate-loop --once merge PR 1 -> done" env ONCE_IDLE_EXIT_CODE=10 "$repo_dir/final-gate-loop.sh" --once
assert_eq "done" "$(jq -r '.state' <<<"$("$repo_dir/task.sh" get 1)")" "PR 1 must merge to done"
grep -q "dev-change" "$fixture/repo/app.txt" || fail "local-merge should land commit on main"

printf 'PASS: loop-once-mode.sh all checks succeeded!\n'
