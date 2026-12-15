#!/usr/bin/bash
set -euo pipefail

repo_dir="$(cd -- "${BASH_SOURCE[0]%/*}/.." && pwd)"
fixture="$(mktemp -d)"
trap 'rm -rf -- "$fixture"' EXIT

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

assert_eq() {
  local expected="$1" actual="$2" msg="${3:-mismatch}"
  if [[ "$expected" != "$actual" ]]; then
    fail "${msg}: expected=[${expected}] actual=[${actual}]"
  fi
}

assert_contains() {
  local haystack="$1" needle="$2" msg="${3:-missing substring}"
  if [[ "$haystack" != *"$needle"* ]]; then
    fail "${msg}: expected to contain [${needle}]"
  fi
}

# ==============================================================================
# PART 1: Pure Offline Local Mode (TASK_BACKEND=local, ZERO GitHub / ZERO origin!)
#   task.sh create -> review-loop -> e2e-loop (local artifacts + visual-review.html)
#   -> final-gate pause (human-eval) -> local task.sh decide -> auto local-merge
#   -> cleanup-merged
# ==============================================================================
mkdir -p "$fixture/local-repo" "$fixture/bin" "$fixture/home/codex-review"
git init -q "$fixture/local-repo"
git -C "$fixture/local-repo" config user.email "local@example.invalid"
git -C "$fixture/local-repo" config user.name "Local Dev"
printf 'v1\n' > "$fixture/local-repo/app.py"
git -C "$fixture/local-repo" add app.py
git -C "$fixture/local-repo" commit -q -m "init"
git -C "$fixture/local-repo" branch -M main

# 在特性分支上提交改动（无任何 remote origin）
git -C "$fixture/local-repo" checkout -q -b feat/fix-roi-edge
printf 'v2-fixed-edge\n' >> "$fixture/local-repo/app.py"
git -C "$fixture/local-repo" add app.py
git -C "$fixture/local-repo" commit -q -m "fix: sharpen ROI edge blending"
FEAT_SHA="$(git -C "$fixture/local-repo" rev-parse HEAD)"
git -C "$fixture/local-repo" checkout -q main

export GONGCAO_HOME="$fixture/home"
export REPO_DIR="$fixture/local-repo"
export REPO_SLUG="local-roi-demo"
export STATE_ROOT="$fixture/home/state/local-roi-demo"
export TASK_BACKEND="local"
export WORKFLOW_PRESET="human-eval"
export INIT_LABELS="0"
export POLL_INTERVAL="1"

# 1.1 创建纯本地任务（delivery_mode=local-merge），并通过 local-state ensure-pr 进入 in-review
task_json="$("$repo_dir/task.sh" create \
  --title "修复 ROI 边缘发灰" \
  --description "输出 Before/After 对比图并等待人工看图合入" \
  --delivery-mode local-merge)"
tid="$(jq -r '.id' <<<"$task_json")"
assert_eq "1" "$tid" "local task id"

pr_body_tmp="$fixture/pr-body.md"
printf '## Summary\n修复 ROI 边缘融合。\n\nCloses #%s\n' "$tid" > "$pr_body_tmp"
"$repo_dir/local-state.sh" ensure-pr "$tid" "feat/fix-roi-edge" "main" "fix(#1): 修复 ROI 边缘发灰" "$pr_body_tmp" >/dev/null
assert_eq "in-review" "$(jq -r '.state' <<<"$("$repo_dir/task.sh" get "$tid")")" "state after ensure-pr"
assert_eq "$FEAT_SHA" "$("$repo_dir/task.sh" anchor get "$tid" head_sha)" "head_sha anchor set"

# 准备统一 mock codex（按 prompt 类型自动输出 Review / E2E / Final-Gate 结构化结果）
cat > "$fixture/bin/codex" <<'EOF'
#!/usr/bin/bash
set -euo pipefail
out=""
while (( $# > 0 )); do
  case "$1" in
    -o|--output-last-message) out="$2"; shift 2 ;;
    *) shift ;;
  esac
done
prompt="$(cat)"
if [[ "$prompt" == *"终审合入门禁官"* ]]; then
  printf '%s' "$prompt" > "$MOCK_DIR/final-prompt.md"
  jq -n '{
    verdict: "merge",
    summary: "本地终审核对通过（代码+对比图完整），按 human-eval 等待人工看图放行。",
    pr_title: "fix: sharpen ROI edge blending",
    pr_body: "Closes #1\n\n本地任务终审通过。",
    issue_closing_note: "已归档对比图并等待看图放行。",
    merge_method: "merge",
    merge_method_reason: "保留完整合入记录",
    checklist: [{item:"本地视觉对比图", status:"pass", note:"compare-roi.png 完整"}],
    blocking_issues: [],
    follow_up_issues: [],
    queue_next_issues: [],
    non_blocking_notes: []
  }' > "$out"
elif [[ "$prompt" == *"端到端"* && "$prompt" == *"artifacts-"* ]]; then
  printf '%s' "$prompt" > "$MOCK_DIR/e2e-prompt.md"
  art_dir="$(printf '%s\n' "$prompt" | grep -oE '/[^`[:space:]]+/artifacts-[0-9-]+' | head -n 1)"
  mkdir -p "$art_dir"
  python3 -B - "$art_dir" <<'PY'
import base64, pathlib, sys
png = base64.b64decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+ip1sAAAAASUVORK5CYII=")
d = pathlib.Path(sys.argv[1])
for name in ("01_raw.png", "compare-roi.png"):
    (d / name).write_bytes(png)
PY
  jq -n '{
    verdict: "pass",
    summary: "已产出本地对比图 compare-roi.png，待人工看图确认。",
    environment: "local-offline",
    failure_stage: "",
    reproducible_in_dev_sandbox: true,
    scenarios: [{id:"S1", name:"输出 Before/After 对比图", status:"passed", details:"产出 compare-roi.png", evidence_paths:["compare-roi.png"]}],
    failure_details: [],
    evidence_paths: ["compare-roi.png", "01_raw.png"],
    remaining_risks: ["最终视觉观感由人工看图裁决"]
  }' > "$out"
else
  printf '%s' "$prompt" > "$MOCK_DIR/review-prompt.md"
  jq -n '{
    verdict: "approve",
    summary: "本地任务代码评审通过，进入 E2E 出图验收。",
    e2e_decision: "run_e2e",
    e2e_decision_reason: "涉及图像渲染",
    e2e_reused_sha: "",
    e2e_checks: ["输出 Before/After 对比图"],
    e2e_plan: [{id:"S1", scenario:"输出 Before/After 对比图", capability_basis:"cli", entrypoint:"app.py", preflight_hint:"python3", preserve_first_run:false}],
    requires_human_decision: false,
    requirements_coverage: [],
    blocking_issues: [],
    non_blocking_notes: []
  }' > "$out"
fi
EOF
chmod +x "$fixture/bin/codex"
mkdir -p "$fixture/mock"

run_loop_until_state() {
  local script="$1"
  local want_state="$2"
  local log_file="$3"
  shift 3
  (
    export PATH="$fixture/bin:$PATH" MOCK_DIR="$fixture/mock"
    export REVIEW_ENGINE="codex" E2E_ENGINE="codex" FINAL_GATE_ENGINE="codex"
    export CODEX_E2E_BYPASS_APPROVALS="0" AUTO_MERGE="1" REQUIRE_CI_PASS="0"
    export CREATE_FOLLOWUP_ISSUES="0" AUTO_QUEUE_NEXT_ISSUES="0"
    timeout 25 bash "$script" "$@" >>"$log_file" 2>&1 &
    pid=$!
    for _ in $(seq 1 50); do
      cur="$(jq -r '.state' <<<"$("$repo_dir/task.sh" get "$tid")")"
      [[ "$cur" == "$want_state" ]] && break
      sleep 0.5
    done
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  )
}

# 1.2 运行 review-loop.sh -> 校验 task.sh 统一读写指令已注入 prompt，且状态流转至 approved
run_loop_until_state "$repo_dir/review-loop.sh" "approved" "$fixture/review.log"
assert_eq "approved" "$(jq -r '.state' <<<"$("$repo_dir/task.sh" get "$tid")")" "review-loop should approve local task (log: $(tail -n 20 "$fixture/review.log"))"
assert_contains "$(cat "$fixture/mock/review-prompt.md")" "统一任务读写脚本" "review prompt should inject unified task.sh instructions"
assert_contains "$(cat "$fixture/mock/review-prompt.md")" "TASK_ROLE=agent-review" "review prompt should scope role to agent-review"

# 1.3 运行 e2e-loop.sh -> 校验零 push 本地归档、SQLite 产物注册、visual-review.html 生成与状态流转至 e2e-passed
run_loop_until_state "$repo_dir/e2e-loop.sh" "e2e-passed" "$fixture/e2e.log"
assert_eq "e2e-passed" "$(jq -r '.state' <<<"$("$repo_dir/task.sh" get "$tid")")" "e2e-loop should pass local task (log: $(tail -n 30 "$fixture/e2e.log"))"
assert_contains "$(cat "$fixture/mock/e2e-prompt.md")" "TASK_ROLE=agent-e2e" "e2e prompt should scope role to agent-e2e"
assert_eq "$FEAT_SHA" "$("$repo_dir/task.sh" anchor get "$tid" e2e_passed_sha)" "e2e_passed_sha anchor recorded"
art_list="$("$repo_dir/task.sh" artifact list "$tid")"
assert_contains "$art_list" "compare-roi.png" "compare-roi.png registered in SQLite artifacts"
assert_contains "$art_list" "visual-review.html" "visual-review.html registered in SQLite artifacts"

# 1.4 运行 final-gate-loop.sh -> human-eval 必须暂停在 ready-to-merge 等待人工看图
run_loop_until_state "$repo_dir/final-gate-loop.sh" "ready-to-merge" "$fixture/fg1.log"
assert_eq "ready-to-merge" "$(jq -r '.state' <<<"$("$repo_dir/task.sh" get "$tid")")" "final-gate must pause local human-eval task at ready-to-merge (log: $(tail -n 30 "$fixture/fg1.log"))"
assert_contains "$(cat "$fixture/mock/final-prompt.md")" "TASK_ROLE=agent-final-gate" "final-gate prompt should scope role"
# 此时 main 尚未合入
! grep -q "v2-fixed-edge" "$fixture/local-repo/app.py" || fail "main must not be merged before human approval"

# 1.5 人工看图通过（仅通过 task.sh decide 记录 approve，不带 --auto-transition，验证 final-gate 轮询自动感知并本地合入 main！）
"$repo_dir/task.sh" decide "$tid" approve --author simonjiao --sha "$FEAT_SHA" --body "肉眼对比通过" >/dev/null
run_loop_until_state "$repo_dir/final-gate-loop.sh" "done" "$fixture/fg2.log"
assert_eq "done" "$(jq -r '.state' <<<"$("$repo_dir/task.sh" get "$tid")")" "final-gate should auto-requeue and local-merge to done (log: $(tail -n 30 "$fixture/fg2.log"))"
grep -q "v2-fixed-edge" "$fixture/local-repo/app.py" || fail "local-merge should have merged feature commit into local main"
merged_sha="$("$repo_dir/task.sh" anchor get "$tid" merged_sha)"
[[ -n "$merged_sha" ]] || fail "merged_sha anchor should be recorded"

# 1.6 运行 cleanup-merged.sh --once 回收本地 worktree
"$repo_dir/cleanup-merged.sh" --once >"$fixture/cleanup.log" 2>&1
[[ ! -d "$STATE_ROOT/worktrees/review-pr-1" ]] || fail "cleanup-merged should remove review worktree"
[[ ! -d "$STATE_ROOT/worktrees/e2e-pr-1" ]] || fail "cleanup-merged should remove e2e worktree"
[[ ! -d "$STATE_ROOT/worktrees/final-pr-1" ]] || fail "cleanup-merged should remove final worktree"

# ==============================================================================
# PART 2: sync-github.sh 双向按字段分权同步适配器测试
# ==============================================================================
mkdir -p "$fixture/sync-mock"
export SYNC_MOCK_DIR="$fixture/sync-mock"
cat > "$fixture/sync-mock/gh-state.sh" <<'EOF'
#!/usr/bin/bash
set -euo pipefail
case "$*" in
  'list-issues open '*)
    cat "$SYNC_MOCK_DIR/issues.json"
    ;;
  'get-issue-comments 42')
    cat "$SYNC_MOCK_DIR/issue-comments.json"
    ;;
  'get-pr-comments 99')
    cat "$SYNC_MOCK_DIR/pr-comments.json"
    ;;
  'set-state '*)
    printf '%s\n' "$*" >> "$SYNC_MOCK_DIR/push-calls"
    ;;
  'comment '*)
    printf '%s\n' "$*" >> "$SYNC_MOCK_DIR/push-calls"
    cat >/dev/null
    ;;
  *)
    printf 'unexpected sync gh-state call: %s\n' "$*" >&2
    exit 99
    ;;
esac
EOF
chmod +x "$fixture/sync-mock/gh-state.sh"

printf '[{"number":42,"title":"GitHub 需求 v1","body":"初始需求正文","url":"https://github.com/acme/demo/issues/42","labels":[{"name":"agy:todo"}]}]\n' > "$fixture/sync-mock/issues.json"
printf '[{"author":"simonjiao","author_association":"OWNER","created_at":"2026-12-15T01:00:00Z","body":"请优先保证兼容性"}]\n' > "$fixture/sync-mock/issue-comments.json"
printf '[{"author":"simonjiao","author_association":"OWNER","created_at":"2026-12-15T02:00:00Z","body":"/approve-merge abcdef1234"}]\n' > "$fixture/sync-mock/pr-comments.json"

SYNC_STATE="$fixture/home/state/acme__demo"
run_sync() {
  REPO="acme/demo" \
  REPO_DIR="$fixture/local-repo" \
  STATE_ROOT="$SYNC_STATE" \
  GH_STATE_BIN="$fixture/sync-mock/gh-state.sh" \
    "$repo_dir/sync-github.sh" "$@"
}

# 2.1 初次 pull 创建本地任务 + 同步 Owner 评论
run_sync pull >/dev/null
gh_task="$(STATE_ROOT="$SYNC_STATE" "$repo_dir/task.sh" get-by-ref github "github:acme/demo#42")"
gh_tid="$(jq -r '.id' <<<"$gh_task")"
assert_eq "GitHub 需求 v1" "$(jq -r '.title' <<<"$gh_task")" "pulled github title"
assert_eq "42" "$(STATE_ROOT="$SYNC_STATE" "$repo_dir/task.sh" anchor get "$gh_tid" gh_issue_number)" "gh_issue_number anchor"
assert_eq "1" "$(jq 'length' <<<"$(STATE_ROOT="$SYNC_STATE" "$repo_dir/task.sh" decisions "$gh_tid")")" "owner note ingested"

# 2.2 GitHub 远端编辑正文 + 绑定 PR #99 后再次 pull -> 更新描述、导入 PR /approve-merge 且无重复
printf '[{"number":42,"title":"GitHub 需求 v2","body":"更新后的需求正文","url":"https://github.com/acme/demo/issues/42","labels":[{"name":"agy:todo"}]}]\n' > "$fixture/sync-mock/issues.json"
STATE_ROOT="$SYNC_STATE" TASK_ROLE="host" "$repo_dir/task.sh" anchor set "$gh_tid" pr_number "99" >/dev/null
STATE_ROOT="$SYNC_STATE" TASK_ROLE="host" "$repo_dir/task.sh" set-state "$gh_tid" ready-to-merge >/dev/null
run_sync pull >/dev/null
run_sync pull >/dev/null  # 二次幂等性验证
gh_task2="$(STATE_ROOT="$SYNC_STATE" "$repo_dir/task.sh" get "$gh_tid")"
assert_eq "GitHub 需求 v2" "$(jq -r '.title' <<<"$gh_task2")" "title updated from GitHub"
assert_eq "e2e-passed" "$(jq -r '.state' <<<"$gh_task2")" "PR /approve-merge auto-transitioned ready-to-merge -> e2e-passed"
assert_eq "2" "$(jq 'length' <<<"$(STATE_ROOT="$SYNC_STATE" "$repo_dir/task.sh" decisions "$gh_tid")")" "idempotent pull produces exactly 2 decisions"

# 2.3 push 投影状态与置顶评论至 GitHub，再次 push 幂等零重复调用
STATE_ROOT="$SYNC_STATE" TASK_ROLE="host" "$repo_dir/task.sh" comment set pr "$gh_tid" --marker "<!-- codex-review-comment -->" --body "<!-- codex-review-comment -->\n评审通过" >/dev/null
run_sync push >/dev/null
first_push_count="$(wc -l < "$fixture/sync-mock/push-calls" | tr -d ' ')"
grep -Fxq 'set-state issue 42 e2e-passed' "$fixture/sync-mock/push-calls" || fail "push should project issue state"
grep -Fxq 'set-state pr 99 e2e-passed' "$fixture/sync-mock/push-calls" || fail "push should project pr state"
grep -q '^comment pr 99 - <!-- codex-review-comment -->' "$fixture/sync-mock/push-calls" || fail "push should project pinned comment"

run_sync push >/dev/null
second_push_count="$(wc -l < "$fixture/sync-mock/push-calls" | tr -d ' ')"
assert_eq "$first_push_count" "$second_push_count" "second push must be idempotent no-op"

printf 'local workflow E2E + sync-github adapter tests passed\n'
