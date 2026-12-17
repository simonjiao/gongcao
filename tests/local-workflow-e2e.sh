#!/usr/bin/bash
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/lib/clean-env.sh"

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
workdir="$PWD"
while (( $# > 0 )); do
  case "$1" in
    -o|--output-last-message) out="$2"; shift 2 ;;
    -C) workdir="$2"; shift 2 ;;
    *) shift ;;
  esac
done
prompt="$(cat)"
if [[ "$prompt" == *"终审冲突分诊与合并处理官"* ]]; then
  printf '%s' "$prompt" > "$MOCK_DIR/conflict-prompt.md"
  printf 'v1\nmain-local-ahead\nbranch-local-change\n' > "$workdir/app.py"
  jq -n '{
    action: "resolved",
    reason: "相邻新增行机械冲突，保留主干与分支双方改动",
    resolved_files: ["app.py"],
    verification_note: "syntax ok"
  }' > "$out"
elif [[ "$prompt" == *"终审合入门禁官"* ]]; then
  printf '%s' "$prompt" > "$MOCK_DIR/final-prompt.md"
  fu_json='[]'
  if [[ "${MOCK_EMIT_FOLLOWUPS:-0}" == "1" ]]; then
    pr_tag="pr"
    [[ "$prompt" =~ -\ PR:\ #([0-9]+) ]] && pr_tag="pr-${BASH_REMATCH[1]}"
    fu_json="$(jq -cn --arg tag "$pr_tag" '[{slug:("fu-" + $tag), title:("Follow-up for " + $tag), priority:"P2", reason:"hybrid routing test", body:"验证按父任务来源分流"}]')"
  fi
  qn_json='[]'
  if [[ "${MOCK_EMIT_QUEUE_NEXT:-0}" == "1" && "$prompt" == *"- #649:"* ]]; then
    qn_json='[
      {"issue_number":649,"reason":"前置依赖 #77 已合入，下游可入队"},
      {"issue_number":650,"reason":"测试已带 agy 标签被门禁拦截"},
      {"issue_number":651,"reason":"测试禁止自动入队声明被门禁拦截"},
      {"issue_number":652,"reason":"测试发版单被门禁拦截"},
      {"issue_number":77,"reason":"测试当前合并单被门禁拦截"}
    ]'
  elif [[ "${MOCK_EMIT_QUEUE_NEXT:-0}" == "1" && -n "${MOCK_LOCAL_QN_ID:-}" && "$prompt" == *"- #${MOCK_LOCAL_QN_ID}:"* ]]; then
    qn_json="$(jq -cn --argjson n "$MOCK_LOCAL_QN_ID" '[{issue_number:$n, reason:"本地单测试自动入队零远端调用"}]')"
  fi
  jq -n --argjson follow_up_issues "$fu_json" --argjson queue_next_issues "$qn_json" '{
    verdict: "merge",
    summary: "本地终审核对通过（代码+对比图完整），按 human-eval 等待人工看图放行。",
    pr_title: "fix: sharpen ROI edge blending",
    pr_body: "Closes #1\n\n本地任务终审通过。",
    issue_closing_note: "已归档对比图并等待看图放行。",
    merge_method: "merge",
    merge_method_reason: "保留完整合入记录",
    checklist: [{item:"本地视觉对比图", status:"pass", note:"compare-roi.png 完整"}],
    blocking_issues: [],
    follow_up_issues: $follow_up_issues,
    queue_next_issues: $queue_next_issues,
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
  if [[ "$prompt" == *"纯验收 Issue 附加规则"* ]]; then
    jq -n '{
      verdict: "pass",
      summary: "纯验收场景全部通过，证据已归档。",
      environment: "hybrid-acceptance",
      failure_stage: "",
      prerequisites_verified: true,
      reproducible_in_dev_sandbox: true,
      scenarios: [{id:"S1", name:"校验纯验收远端归档", status:"passed", details:"产出 compare-roi.png", evidence_paths:["compare-roi.png"]}],
      failure_details: [],
      evidence_paths: ["compare-roi.png", "01_raw.png"],
      remaining_risks: []
    }' > "$out"
  else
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
  fi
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
    timeout --kill-after=5 25 bash "$script" "$@" >>"$log_file" 2>&1 &
    pid=$!
    trap 'kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true' EXIT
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
assert_eq "0" "$(jq -r '.wait_sec' "$STATE_ROOT/e2e/pr-${tid}/attempts.jsonl" | tail -n 1)" "no-wait e2e records wait_sec=0"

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
  'list-prs open '*)
    if [[ -f "$SYNC_MOCK_DIR/open-prs.json" ]]; then
      cat "$SYNC_MOCK_DIR/open-prs.json"
    else
      printf '[]\n'
    fi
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

# 2.4 MERGE_APPROVERS 白名单解析一致性：@simonjiao 与 simonjiao 在 sync-github 中一致放行授权用户并拒绝未授权 COLLABORATOR
for allow_case in "at:@simonjiao" "plain:simonjiao"; do
  case_tag="${allow_case%%:*}"
  allow_val="${allow_case#*:}"
  case_state="$fixture/home/state/acme__demo_${case_tag}"
  printf '[{"author":"collab-bob","author_association":"COLLABORATOR","created_at":"2026-12-15T03:00:00Z","body":"/approve-merge abcdef1234"}]\n' > "$fixture/sync-mock/pr-comments.json"
  ( SYNC_STATE="$case_state" MERGE_APPROVERS="$allow_val" run_sync pull >/dev/null )
  case_tid="$(jq -r '.id' <<<"$(STATE_ROOT="$case_state" "$repo_dir/task.sh" get-by-ref github "github:acme/demo#42")")"
  STATE_ROOT="$case_state" TASK_ROLE="host" "$repo_dir/task.sh" anchor set "$case_tid" pr_number "99" >/dev/null
  STATE_ROOT="$case_state" TASK_ROLE="host" "$repo_dir/task.sh" set-state "$case_tid" ready-to-merge >/dev/null
  ( SYNC_STATE="$case_state" MERGE_APPROVERS="$allow_val" run_sync pull >/dev/null )
  assert_eq "ready-to-merge" "$(jq -r '.state' <<<"$(STATE_ROOT="$case_state" "$repo_dir/task.sh" get "$case_tid")")" "sync-github must reject unauthorized COLLABORATOR (MERGE_APPROVERS=$allow_val)"
  assert_eq "0" "$(jq '[.[] | select(.author == "collab-bob")] | length' <<<"$(STATE_ROOT="$case_state" "$repo_dir/task.sh" decisions "$case_tid")")" "unauthorized COLLABORATOR must not be recorded (MERGE_APPROVERS=$allow_val)"
  printf '[{"author":"collab-bob","author_association":"COLLABORATOR","created_at":"2026-12-15T03:00:00Z","body":"/approve-merge abcdef1234"},{"author":"simonjiao","author_association":"OWNER","created_at":"2026-12-15T03:05:00Z","body":"/approve-merge abcdef1234"}]\n' > "$fixture/sync-mock/pr-comments.json"
  ( SYNC_STATE="$case_state" MERGE_APPROVERS="$allow_val" run_sync pull >/dev/null )
  assert_eq "e2e-passed" "$(jq -r '.state' <<<"$(STATE_ROOT="$case_state" "$repo_dir/task.sh" get "$case_tid")")" "sync-github must accept authorized owner (MERGE_APPROVERS=$allow_val)"
  assert_eq "0" "$(jq '[.[] | select(.author == "collab-bob")] | length' <<<"$(STATE_ROOT="$case_state" "$repo_dir/task.sh" decisions "$case_tid")")" "COLLABORATOR still rejected alongside owner (MERGE_APPROVERS=$allow_val)"
done
printf '[{"author":"simonjiao","author_association":"OWNER","created_at":"2026-12-15T02:00:00Z","body":"/approve-merge abcdef1234"}]\n' > "$fixture/sync-mock/pr-comments.json"

# ==============================================================================
# PART 3: TASK_BACKEND=hybrid 同队列混跑（同一流水线同时自动分流 local-merge 与 github-pr！）
# ==============================================================================
mkdir -p "$fixture/hyb-bare.git" "$fixture/hyb-repo" "$fixture/hyb-mock" "$fixture/hyb-home/codex-review"
git init --bare -q "$fixture/hyb-bare.git"
git init -q "$fixture/hyb-repo"
git -C "$fixture/hyb-repo" config user.email "hyb@example.invalid"
git -C "$fixture/hyb-repo" config user.name "Hybrid Tester"
git -C "$fixture/hyb-repo" remote add origin "$fixture/hyb-bare.git"
printf 'base\n' > "$fixture/hyb-repo/app.py"
git -C "$fixture/hyb-repo" add app.py
git -C "$fixture/hyb-repo" commit -q -m "init"
git -C "$fixture/hyb-repo" branch -M main
git -C "$fixture/hyb-repo" push -q -u origin main

# 准备本地任务分支（不推 origin）与 GitHub 任务分支（推 origin）
git -C "$fixture/hyb-repo" checkout -q -b feat/local-only
printf 'local-change\n' >> "$fixture/hyb-repo/app.py"
git -C "$fixture/hyb-repo" add app.py
git -C "$fixture/hyb-repo" commit -q -m "feat: local only task"
HYB_LOCAL_SHA="$(git -C "$fixture/hyb-repo" rev-parse HEAD)"

git -C "$fixture/hyb-repo" checkout -q main
git -C "$fixture/hyb-repo" checkout -q -b feat/gh-remote
printf 'remote-change\n' > "$fixture/hyb-repo/remote.py"
git -C "$fixture/hyb-repo" add remote.py
git -C "$fixture/hyb-repo" commit -q -m "feat: remote github task"
git -C "$fixture/hyb-repo" push -q -u origin feat/gh-remote
HYB_GH_SHA="$(git -C "$fixture/hyb-repo" rev-parse HEAD)"
git -C "$fixture/hyb-repo" checkout -q main

cat > "$fixture/hyb-mock/gh-state.sh" <<'EOF'
#!/usr/bin/bash
set -euo pipefail
printf '%s\n' "$*" >> "$HYB_MOCK_DIR/remote-calls"
case "$*" in
  'ensure-pr 77 '*)
    body_f="${6:-}"
    [[ -n "$body_f" && -f "$body_f" ]] && cp "$body_f" "$HYB_MOCK_DIR/pr-77-body.md"
    printf 'https://github.com/acme/hybrid-demo/pull/88\n'
    ;;
  'comment pr 88 - <!-- codex-e2e-comment -->')
    cat > "$HYB_MOCK_DIR/pr-88-e2e-comment.md"
    ;;
  'comment pr 88 - <!-- codex-final-gate-comment -->')
    cat > "$HYB_MOCK_DIR/pr-88-fg-comment.md"
    ;;
  'comment issue 77 - <!-- codex-final-gate-comment -->')
    cat > "$HYB_MOCK_DIR/issue-77-fg-comment.md"
    ;;
  'comment issue 648 - <!-- codex-e2e-comment -->')
    cat > "$HYB_MOCK_DIR/issue-648-e2e-comment.md"
    ;;
  'comment issue 649 - <!-- gongcao-auto-queue-comment -->')
    cat > "$HYB_MOCK_DIR/issue-649-autoqueue-comment.md"
    ;;
  'comment '*)
    cat >/dev/null
    ;;
  'list-issues open '*)
    if [[ -f "$HYB_MOCK_DIR/remote-open-issues.json" ]]; then
      cat "$HYB_MOCK_DIR/remote-open-issues.json"
    else
      printf '[]\n'
    fi
    ;;
  'get-issue '*)
    num="${2:-}"
    if [[ -f "$HYB_MOCK_DIR/remote-open-issues.json" ]]; then
      jq -c --argjson n "$num" 'map(select(.number == $n)) | first // empty' "$HYB_MOCK_DIR/remote-open-issues.json"
    fi
    ;;
  'get-pr-comments '*|'get-issue-comments '*)
    printf '[]\n'
    ;;
  'get-repo-merge-settings')
    printf '{"allow_merge_commit":true,"allow_squash_merge":true,"allow_rebase_merge":true}\n'
    ;;
  'create-issue '*)
    printf '%s\t%s\t%s\n' "${2:-}" "${4:-}" "${5:-}" >> "$HYB_MOCK_DIR/remote-create-issue"
    printf '199\thttps://github.com/acme/hybrid-demo/issues/199\tcreated\n'
    ;;
  'init-labels'|'set-state '*|'update-pr '*|'mark-pr-ready '*|'merge-pr '*|'close-issue '*)
    ;;
  *)
    printf 'unexpected hyb gh-state call: %s\n' "$*" >&2
    exit 99
    ;;
esac
EOF
chmod +x "$fixture/hyb-mock/gh-state.sh"

HYB_STATE="$fixture/hyb-home/state/acme__hybrid-demo"
export_hyb_env() {
  export GONGCAO_HOME="$fixture/hyb-home"
  export REPO="acme/hybrid-demo"
  export REPO_SLUG="acme__hybrid-demo"
  export REPO_DIR="$fixture/hyb-repo"
  export STATE_ROOT="$HYB_STATE"
  export TASK_BACKEND="hybrid"
  export WORKFLOW_PRESET="standard"
  export REQUIRE_OWNER_MERGE_APPROVAL="0"
  export E2E_INLINE_IMAGE_PREVIEWS="1"
  export GH_REMOTE_BIN="$fixture/hyb-mock/gh-state.sh"
  export HYB_MOCK_DIR="$fixture/hyb-mock"
  export INIT_LABELS="0"
  export POLL_INTERVAL="1"
  export PATH="$fixture/bin:$PATH"
  export MOCK_DIR="$fixture/mock"
  export REVIEW_ENGINE="codex" E2E_ENGINE="codex" FINAL_GATE_ENGINE="codex"
  export CODEX_E2E_BYPASS_APPROVALS="0" AUTO_MERGE="1" REQUIRE_CI_PASS="0"
  export CREATE_FOLLOWUP_ISSUES="0" AUTO_QUEUE_NEXT_ISSUES="0"
}

hyb_env() {
  (
    export_hyb_env
    exec "$@"
  )
}

# 创建混合队列中的两个任务：Task #1 (local-merge) 和 Task #2 (github-pr, 映射 GitHub Issue #77)
t_loc_id="$(jq -r '.id' <<<"$(hyb_env "$repo_dir/task.sh" create --title "本地任务 A" --delivery-mode local-merge)")"
t_gh_id="$(jq -r '.id' <<<"$(hyb_env "$repo_dir/task.sh" create --title "远端任务 B" --source github --external-ref "github:acme/hybrid-demo#77" --delivery-mode github-pr)")"
hyb_env "$repo_dir/task.sh" anchor set "$t_gh_id" gh_issue_number "77" >/dev/null

# 两个任务均调用同一个 local-state.sh ensure-pr：
#   - Task #1 不触碰远端 mock；
#   - Task #2 自动调用远端 ensure-pr 77 并把 Closes #2 改写为 Closes #77！
printf 'Summary A\n\nCloses #%s\n' "$t_loc_id" > "$fixture/hyb-body-a.md"
printf 'Summary B\n\nCloses #%s\n' "$t_gh_id" > "$fixture/hyb-body-b.md"
url_a="$(hyb_env "$repo_dir/local-state.sh" ensure-pr "$t_loc_id" "feat/local-only" "main" "feat: local A" "$fixture/hyb-body-a.md")"
url_b="$(hyb_env "$repo_dir/local-state.sh" ensure-pr "$t_gh_id" "feat/gh-remote" "main" "feat: remote B" "$fixture/hyb-body-b.md")"
assert_eq "local://task/${t_loc_id}" "$url_a" "hybrid local task stays local://"
assert_eq "https://github.com/acme/hybrid-demo/pull/88" "$url_b" "hybrid github task returns real PR url"
assert_contains "$(cat "$fixture/hyb-mock/pr-77-body.md")" "Closes #77" "hybrid rewrites local task id to real GitHub issue #77"
assert_eq "88" "$(hyb_env "$repo_dir/task.sh" anchor get "$t_gh_id" pr_number)" "pr_number anchor stored"

# 验证 local-state.sh 为 source=github 渲染真实远端 URL 与 external_*_number 字段，纯本地任务保持 local://
loc_issue_json="$(hyb_env "$repo_dir/local-state.sh" get-issue "$t_loc_id")"
gh_issue_json="$(hyb_env "$repo_dir/local-state.sh" get-issue "$t_gh_id")"
gh_pr_json="$(hyb_env "$repo_dir/local-state.sh" get-pr "$t_gh_id")"
assert_eq "local://task/${t_loc_id}" "$(jq -r '.url' <<<"$loc_issue_json")" "local issue keeps local:// url"
assert_eq "null" "$(jq -r '.external_issue_number' <<<"$loc_issue_json")" "local issue external_issue_number is null"
assert_eq "https://github.com/acme/hybrid-demo/issues/77" "$(jq -r '.url' <<<"$gh_issue_json")" "github issue renders real remote url"
assert_eq "77" "$(jq -r '.external_issue_number' <<<"$gh_issue_json")" "github issue exposes external_issue_number"
assert_eq "88" "$(jq -r '.external_pr_number' <<<"$gh_pr_json")" "github pr exposes external_pr_number"
assert_eq "77" "$(jq -r '.external_issue_number' <<<"$gh_pr_json")" "github pr exposes external_issue_number"
assert_eq "github-pr" "$(jq -r '.delivery_mode' <<<"$gh_pr_json")" "github pr exposes delivery_mode"

# 直接写入两个任务的评审签核评论并切至 approved，让同一个 e2e-loop.sh 进程连续处理本地与远端两个任务！
for pair in "${t_loc_id}:${HYB_LOCAL_SHA}" "${t_gh_id}:${HYB_GH_SHA}"; do
  _id="${pair%%:*}"
  _sha="${pair#*:}"
  printf '<!-- codex-review-comment -->\n<!-- codex-review-meta:{"head_sha":"%s","verdict":"approve","e2e_decision":"run_e2e","e2e_checks":["输出 Before/After 对比图"],"e2e_plan":[{"id":"S1","scenario":"输出 Before/After 对比图","capability_basis":"cli","entrypoint":"app.py","preflight_hint":"python3","preserve_first_run":false}]} -->\n' "$_sha" \
    | hyb_env "$repo_dir/task.sh" comment set pr "$_id" --marker "<!-- codex-review-comment -->" --body-file - >/dev/null
  hyb_env "$repo_dir/task.sh" set-state "$_id" approved >/dev/null
done

# 同一个 e2e-loop.sh 实例自动分流：Task #1 仅本地归档，Task #2 推远端 qa/e2e-evidence + 在 PR #88 内嵌 ?raw=true 预览图！
(
  export_hyb_env
  timeout --kill-after=5 60 bash "$repo_dir/e2e-loop.sh" >"$fixture/hyb-e2e.log" 2>&1 &
  pid=$!
  trap 'kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true' EXIT
  for _ in $(seq 1 120); do
    s1="$(jq -r '.state' <<<"$("$repo_dir/task.sh" get "$t_loc_id")")"
    s2="$(jq -r '.state' <<<"$("$repo_dir/task.sh" get "$t_gh_id")")"
    [[ "$s1" == "e2e-passed" && "$s2" == "e2e-passed" \
      && -s "$HYB_STATE/e2e/pr-${t_loc_id}/meta.json" \
      && -s "$HYB_STATE/e2e/pr-${t_gh_id}/meta.json" \
      && ! -f "$HYB_STATE/e2e/pr-${t_loc_id}/pending-e2e.json" \
      && ! -f "$HYB_STATE/e2e/pr-${t_gh_id}/pending-e2e.json" ]] && break
    sleep 0.5
  done
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
)
assert_eq "e2e-passed" "$(jq -r '.state' <<<"$(hyb_env "$repo_dir/task.sh" get "$t_loc_id")")" "hybrid e2e passed local task (log: $(tail -n 25 "$fixture/hyb-e2e.log"))"
assert_eq "e2e-passed" "$(jq -r '.state' <<<"$(hyb_env "$repo_dir/task.sh" get "$t_gh_id")")" "hybrid e2e passed github task (log: $(tail -n 25 "$fixture/hyb-e2e.log"))"
[[ ! -f "$HYB_STATE/e2e/pr-${t_loc_id}/pending-e2e.json" && ! -f "$HYB_STATE/e2e/pr-${t_gh_id}/pending-e2e.json" ]] \
  || fail "hybrid e2e must finish handoff cleanup before subsequent stages"
[[ -d "$HYB_STATE/evidence/pr-${t_loc_id}" ]] || fail "local task should archive evidence locally"
git -C "$fixture/hyb-bare.git" show-ref --verify --quiet refs/heads/qa/e2e-evidence || fail "github task should push remote qa/e2e-evidence branch"
assert_contains "$(cat "$fixture/hyb-mock/pr-88-e2e-comment.md")" "compare-roi.png?raw=true" "github task PR comment should embed ?raw=true image preview"
assert_contains "$(cat "$fixture/hyb-mock/pr-88-e2e-comment.md")" "| 关联 Issue | #77 |" "github PR E2E comment must display real GitHub issue #77"
! grep -Fq "| 关联 Issue | #${t_gh_id} |" "$fixture/hyb-mock/pr-88-e2e-comment.md" || fail "github PR E2E comment must NOT display local task id #${t_gh_id}"
grep -qE "PR #${t_loc_id} .*agy:e2e-passed, [0-9]+s\)" "$HYB_STATE/activity.log" || fail "no-wait e2e should keep concise Xs format in activity.log: $(cat "$HYB_STATE/activity.log")"

# 准备远端 GitHub 未打标/受门禁保护的 Open Issues 快照（验证 hybrid final-gate 远端自动接续闭环与硬门禁）
cat > "$fixture/hyb-mock/remote-open-issues.json" <<'EOF'
[
  {"number":77,"title":"远端任务 B","body":"当前合并单","state":"OPEN","url":"https://github.com/acme/hybrid-demo/issues/77","labels":[{"name":"agy:e2e-passed"}]},
  {"number":649,"title":"下游任务：#77 合并后自动接续","body":"前置依赖: #77\n\n验收标准齐全。","state":"OPEN","url":"https://github.com/acme/hybrid-demo/issues/649","labels":[]},
  {"number":650,"title":"已有活动标签任务","body":"前置依赖: #77","state":"OPEN","url":"https://github.com/acme/hybrid-demo/issues/650","labels":[{"name":"agy:in-progress"}]},
  {"number":651,"title":"人工确认任务","body":"前置依赖: #77\n禁止自动入队，待人工确认。","state":"OPEN","url":"https://github.com/acme/hybrid-demo/issues/651","labels":[]},
  {"number":652,"title":"发版追踪单","body":"<!-- gongcao-release -->\n前置依赖: #77","state":"OPEN","url":"https://github.com/acme/hybrid-demo/issues/652","labels":[]}
]
EOF

# 同一个 final-gate-loop.sh 实例自动分流：
#   - Task #1 (local-merge) 执行本地 git merge，follow-up 仅落本地 SQLite backlog，queue_next_issues 零远端调用
#   - Task #2 (github-pr) 调用远端 merge-pr 88，follow-up 委托远端建单，queue_next_issues 委托远端拉取/校验/评论/打标 #649 并拦截 #650/#651/#652/#77
(
  export_hyb_env
  export CREATE_FOLLOWUP_ISSUES="1" MOCK_EMIT_FOLLOWUPS="1"
  export AUTO_QUEUE_NEXT_ISSUES="1" MAX_QUEUED_NEXT_ISSUES="3" MOCK_EMIT_QUEUE_NEXT="1"
  timeout --kill-after=5 60 bash "$repo_dir/final-gate-loop.sh" >"$fixture/hyb-fg.log" 2>&1 &
  pid=$!
  trap 'kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true' EXIT
  for _ in $(seq 1 120); do
    s1="$(jq -r '.state' <<<"$("$repo_dir/task.sh" get "$t_loc_id")")"
    s2="$(jq -r '.state' <<<"$("$repo_dir/task.sh" get "$t_gh_id")")"
    [[ "$s1" == "done" && "$s2" == "done" \
      && -s "$HYB_STATE/final-gate/pr-${t_loc_id}/meta.json" \
      && -s "$HYB_STATE/final-gate/pr-${t_gh_id}/meta.json" ]] && break
    sleep 0.5
  done
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
)
assert_eq "done" "$(jq -r '.state' <<<"$(hyb_env "$repo_dir/task.sh" get "$t_loc_id")")" "hybrid final-gate completed local task (log: $(tail -n 25 "$fixture/hyb-fg.log"))"
assert_eq "done" "$(jq -r '.state' <<<"$(hyb_env "$repo_dir/task.sh" get "$t_gh_id")")" "hybrid final-gate completed github task (log: $(tail -n 25 "$fixture/hyb-fg.log"))"
grep -q "local-change" "$fixture/hyb-repo/app.py" || fail "hybrid local task should be merged into local main"
! grep -q "merge-pr ${t_loc_id} " "$fixture/hyb-mock/remote-calls" || fail "hybrid local task must NOT call remote merge-pr"
grep -q "^merge-pr 88 " "$fixture/hyb-mock/remote-calls" || fail "hybrid github task MUST call remote merge-pr 88"
grep -Fxq "set-state issue 77 done" "$fixture/hyb-mock/remote-calls" || fail "hybrid github task must mark remote issue #77 done"

# 验证 hybrid 模式下 final-gate 评论使用真实远端编号 (#77 / PR #88)，以及远端自动接续闭环与硬门禁
assert_contains "$(cat "$fixture/hyb-mock/pr-88-fg-comment.md")" "| 关联 Issue | #77 |" "github PR final-gate comment must display real GitHub issue #77"
! grep -Fq "| 关联 Issue | #${t_gh_id} |" "$fixture/hyb-mock/pr-88-fg-comment.md" || fail "github PR final-gate comment must NOT display local task id #${t_gh_id}"
assert_contains "$(cat "$fixture/hyb-mock/issue-77-fg-comment.md")" "| 关联 Issue | #77 |" "github Issue final-gate comment must display real GitHub issue #77"
grep -q "^list-issues open " "$fixture/hyb-mock/remote-calls" || fail "hybrid github-pr final-gate must list remote open issues"
grep -Fxq "get-issue 649" "$fixture/hyb-mock/remote-calls" || fail "hybrid queue_next_issues must evaluate remote issue #649"
grep -Fxq "set-state issue 649 todo" "$fixture/hyb-mock/remote-calls" || fail "hybrid queue_next_issues must label remote issue #649 todo"
assert_contains "$(cat "$fixture/hyb-mock/issue-649-autoqueue-comment.md")" "PR #88" "remote auto-queue comment must reference real PR #88"
assert_contains "$(cat "$fixture/hyb-mock/issue-649-autoqueue-comment.md")" "Issue #77" "remote auto-queue comment must reference real Issue #77"
for blocked_qn in 650 651 652 77; do
  ! grep -Fxq "set-state issue ${blocked_qn} todo" "$fixture/hyb-mock/remote-calls" || fail "host guard must block auto-queue for remote issue #${blocked_qn}"
done

# 验证 hybrid 模式下 final-gate follow_up_issues 按父任务 delivery_mode 分流：
hyb_tasks_after_fg="$(hyb_env "$repo_dir/task.sh" list --limit 50)"
loc_fg_fu_json="$(jq -c --arg t "Follow-up for pr-${t_loc_id}" '[.[] | select(.title == $t)]' <<<"$hyb_tasks_after_fg")"
assert_eq "1" "$(jq 'length' <<<"$loc_fg_fu_json")" "hybrid local parent follow-up must land in local tasks.db"
assert_eq "backlog" "$(jq -r '.[0].state' <<<"$loc_fg_fu_json")" "hybrid local parent follow-up must land in backlog (not todo)"
assert_eq "local" "$(jq -r '.[0].source' <<<"$loc_fg_fu_json")" "hybrid local parent follow-up source must be local"
! grep -q "^create-issue Follow-up for pr-${t_loc_id} " "$fixture/hyb-mock/remote-calls" || fail "hybrid local parent follow-up must NOT invoke remote gh-state"
assert_contains "$(jq -r '.follow_up_issues[0].url // ""' "$HYB_STATE/final-gate/pr-${t_loc_id}/meta.json")" "local://task/" "local parent final-gate meta should record local:// follow-up url"

assert_eq "0" "$(jq --arg t "Follow-up for pr-88" '[.[] | select(.title == $t)] | length' <<<"$hyb_tasks_after_fg")" "hybrid github parent follow-up must NOT create local SQLite task"
grep -q "^create-issue Follow-up for pr-88 " "$fixture/hyb-mock/remote-calls" || fail "hybrid github parent follow-up MUST invoke remote gh-state"
gh_fg_fu_rec="$(grep -F "Follow-up for pr-88" "$fixture/hyb-mock/remote-create-issue" | head -n 1)"
assert_eq "" "$(printf '%s\n' "$gh_fg_fu_rec" | cut -f2)" "hybrid github parent follow-up must NOT carry agy:todo label"
assert_eq "https://github.com/acme/hybrid-demo/issues/199" "$(jq -r '.follow_up_issues[0].url // ""' "$HYB_STATE/final-gate/pr-${t_gh_id}/meta.json")" "github parent final-gate meta should record remote follow-up url"

# PART 3.1: hybrid 纯验收 GitHub Issue (#648) 端到端闭环（真实远端 URL -> 永久证据直链 -> 真实编号评论 -> 远端 close-issue 648）
#           + hybrid 纯本地任务 close-issue 与 final-gate queue_next_issues 零远端调用守卫
HYB_MAIN_SHA="$(git -C "$fixture/hyb-repo" rev-parse origin/main)"
t_acc_id="$(jq -r '.id' <<<"$(hyb_env "$repo_dir/task.sh" create --title "纯验收远端单 #648" --description "验收基线提交" --source github --external-ref "github:acme/hybrid-demo#648" --delivery-mode github-pr --state ready-for-e2e)")"
hyb_env "$repo_dir/task.sh" anchor set "$t_acc_id" gh_issue_number "648" >/dev/null
acc_body_sha="$(printf '%s' "验收基线提交" | sha256sum | awk '{print substr($1,1,16)}')"
mkdir -p "$HYB_STATE/e2e/issue-${t_acc_id}"
jq -n --arg sha "$HYB_MAIN_SHA" --arg bsha "$acc_body_sha" '{
  sha: $sha,
  branch: "main",
  issue_body_sha: $bsha,
  plan: [{
    id: "S1",
    scenario: "校验纯验收远端归档",
    entrypoint: "app.py",
    capability_basis: "cli",
    preflight_hint: "python3",
    action: "run",
    expected: "pass"
  }]
}' > "$HYB_STATE/e2e/issue-${t_acc_id}/acceptance.json"
(
  export_hyb_env
  timeout --kill-after=5 45 bash "$repo_dir/e2e-loop.sh" --once >"$fixture/hyb-acc-e2e.log" 2>&1 || true
)
assert_eq "done" "$(jq -r '.state' <<<"$(hyb_env "$repo_dir/task.sh" get "$t_acc_id")")" "hybrid acceptance github issue should complete to done (log: $(tail -n 25 "$fixture/hyb-acc-e2e.log"))"
grep -Fxq "close-issue 648" "$fixture/hyb-mock/remote-calls" || fail "hybrid acceptance github issue MUST delegate close-issue 648 to remote gh-state"
assert_contains "$(cat "$fixture/hyb-mock/issue-648-e2e-comment.md")" "https://github.com/acme/hybrid-demo/tree/" "acceptance github issue comment must include permanent evidence tree url"
assert_contains "$(cat "$fixture/hyb-mock/issue-648-e2e-comment.md")" "https://github.com/acme/hybrid-demo/blob/" "acceptance github issue comment must include permanent evidence blob file links"
assert_contains "$(cat "$fixture/hyb-mock/issue-648-e2e-comment.md")" "| 关联 Issue | #648 |" "acceptance github issue comment must display real GitHub issue #648"
! grep -Fq "(仅本地)" "$fixture/hyb-mock/issue-648-e2e-comment.md" || fail "acceptance github issue comment must NOT claim evidence is local-only"
! grep -Fq "| 关联 Issue | #${t_acc_id} |" "$fixture/hyb-mock/issue-648-e2e-comment.md" || fail "acceptance github issue comment must NOT display local SQLite id #${t_acc_id}"

# 纯本地任务 close-issue 与 final-gate queue_next_issues 在 hybrid 模式下均零远端调用
t_loc_close_id="$(jq -r '.id' <<<"$(hyb_env "$repo_dir/task.sh" create --title "纯本地关单任务" --delivery-mode local-branch)")"
remote_calls_before_loc_ops="$(wc -l < "$fixture/hyb-mock/remote-calls" | tr -d ' ')"
hyb_env "$repo_dir/local-state.sh" close-issue "$t_loc_close_id"
assert_eq "done" "$(jq -r '.state' <<<"$(hyb_env "$repo_dir/task.sh" get "$t_loc_close_id")")" "local close-issue must mark local task done"
git -C "$fixture/hyb-repo" checkout -q main
git -C "$fixture/hyb-repo" checkout -q -b feat/local-qn-zero-remote
printf 'local-qn\n' >> "$fixture/hyb-repo/app.py"
git -C "$fixture/hyb-repo" add app.py
git -C "$fixture/hyb-repo" commit -q -m "feat: local zero remote qn"
HYB_LOC_QN_SHA="$(git -C "$fixture/hyb-repo" rev-parse HEAD)"
git -C "$fixture/hyb-repo" checkout -q main
t_loc_fg_id="$(jq -r '.id' <<<"$(hyb_env "$repo_dir/task.sh" create --title "纯本地终审零远端" --delivery-mode local-branch)")"
printf 'Closes #%s\n' "$t_loc_fg_id" > "$fixture/hyb-loc-fg-body.md"
hyb_env "$repo_dir/local-state.sh" ensure-pr "$t_loc_fg_id" "feat/local-qn-zero-remote" "main" "feat: local qn" "$fixture/hyb-loc-fg-body.md" >/dev/null
printf '<!-- codex-review-comment -->\n<!-- codex-review-meta:{"head_sha":"%s","verdict":"approve","e2e_decision":"skip_not_needed","e2e_checks":[],"e2e_plan":[]} -->\n' "$HYB_LOC_QN_SHA" \
  | hyb_env "$repo_dir/task.sh" comment set pr "$t_loc_fg_id" --marker "<!-- codex-review-comment -->" --body-file - >/dev/null
hyb_env "$repo_dir/task.sh" set-state "$t_loc_fg_id" e2e-skipped >/dev/null
(
  export_hyb_env
  export AUTO_QUEUE_NEXT_ISSUES="1" MAX_QUEUED_NEXT_ISSUES="2" MOCK_EMIT_QUEUE_NEXT="1" MOCK_LOCAL_QN_ID="$t_loc_fg_id"
  timeout --kill-after=5 30 bash "$repo_dir/final-gate-loop.sh" --once >"$fixture/hyb-loc-fg.log" 2>&1 || true
)
assert_eq "done" "$(jq -r '.state' <<<"$(hyb_env "$repo_dir/task.sh" get "$t_loc_fg_id")")" "local-branch task should finish final-gate"
remote_calls_after_loc_ops="$(wc -l < "$fixture/hyb-mock/remote-calls" | tr -d ' ')"
# 仅允许 get-repo-merge-settings（全局读），禁止任何 list-issues / get-issue / comment / set-state / close-issue 远端调用
loc_remote_delta="$(sed -n "$((remote_calls_before_loc_ops + 1)),\$p" "$fixture/hyb-mock/remote-calls" | grep -v '^get-repo-merge-settings$' || true)"
assert_eq "" "$loc_remote_delta" "hybrid pure-local close-issue and final-gate list-issues/queue_next must make ZERO remote issue/pr calls"

# 3b. hybrid local-branch：
#   - E2E 等资源锁时拆分记录 wait_sec 与 exec_sec（终端摘要、activity.log、attempts.jsonl）
#   - final-gate 冲突分诊在 origin/main 滞后时仍以本地 main 为基线，就地消解并仅更新本地 ref（零 push）
hyb_base_old="$(git -C "$fixture/hyb-repo" rev-parse origin/main)"
git -C "$fixture/hyb-repo" checkout -q main
printf 'main-local-ahead\n' >> "$fixture/hyb-repo/app.py"
git -C "$fixture/hyb-repo" add app.py
git -C "$fixture/hyb-repo" commit -q -m "local main ahead of stale origin/main"
git -C "$fixture/hyb-repo" checkout -q -b feat/local-conflict "$hyb_base_old"
printf 'branch-local-change\n' >> "$fixture/hyb-repo/app.py"
git -C "$fixture/hyb-repo" add app.py
git -C "$fixture/hyb-repo" commit -q -m "feat: local branch conflicting with local main only"
HYB_CONF_SHA="$(git -C "$fixture/hyb-repo" rev-parse HEAD)"
git -C "$fixture/hyb-repo" checkout -q main

t_conf_id="$(jq -r '.id' <<<"$(hyb_env "$repo_dir/task.sh" create --title "本地冲突分诊与等锁计时验证" --delivery-mode local-branch)")"
printf 'Summary conflict\n\nCloses #%s\n' "$t_conf_id" > "$fixture/hyb-body-conf.md"
hyb_env "$repo_dir/local-state.sh" ensure-pr "$t_conf_id" "feat/local-conflict" "main" "feat: local conflict" "$fixture/hyb-body-conf.md" >/dev/null
printf '<!-- codex-review-comment -->\n<!-- codex-review-meta:{"head_sha":"%s","verdict":"approve","e2e_decision":"run_e2e","e2e_checks":["输出 Before/After 对比图"],"e2e_plan":[{"id":"S1","scenario":"输出 Before/After 对比图","capability_basis":"cli","entrypoint":"app.py","preflight_hint":"python3","preserve_first_run":false}]} -->\n' "$HYB_CONF_SHA" \
  | hyb_env "$repo_dir/task.sh" comment set pr "$t_conf_id" --marker "<!-- codex-review-comment -->" --body-file - >/dev/null
hyb_env "$repo_dir/task.sh" set-state "$t_conf_id" approved >/dev/null

mkdir -p "$fixture/hyb-home/locks"
: > "$fixture/hyb-e2e-wait.log"
(
  flock -x 9
  for _ in $(seq 1 100); do
    grep -q '等待释放' "$fixture/hyb-e2e-wait.log" 2>/dev/null && break
    sleep 0.1
  done
  sleep 2
) 9>"$fixture/hyb-home/locks/resource-gpu-wait-test.lock" &
lock_holder_pid=$!
sleep 0.2
hyb_env env E2E_RESOURCE_GROUP="gpu-wait-test" "$repo_dir/e2e-loop.sh" --once >"$fixture/hyb-e2e-wait.log" 2>&1
wait "$lock_holder_pid" 2>/dev/null || true
assert_eq "e2e-passed" "$(jq -r '.state' <<<"$(hyb_env "$repo_dir/task.sh" get "$t_conf_id")")" "hybrid wait-split e2e passed (log: $(cat "$fixture/hyb-e2e-wait.log"))"
grep -qE '耗时 exec=[0-9]+s, wait=[1-9][0-9]*s\)' "$fixture/hyb-e2e-wait.log" || fail "e2e terminal summary missing split exec/wait timing: $(cat "$fixture/hyb-e2e-wait.log")"
grep -qE "PR #${t_conf_id} .*exec=[0-9]+s, wait=[1-9][0-9]*s\)" "$HYB_STATE/activity.log" || fail "activity.log missing split exec/wait timing: $(cat "$HYB_STATE/activity.log")"
jq -e '(.wait_sec >= 1) and (.duration_sec >= 0)' "$HYB_STATE/e2e/pr-${t_conf_id}/attempts.jsonl" >/dev/null || fail "attempts.jsonl missing wait_sec/duration_sec"

rm -f "$fixture/mock/conflict-prompt.md" "$fixture/mock/final-prompt.md"
hyb_env "$repo_dir/final-gate-loop.sh" --once >"$fixture/hyb-fg-conf.log" 2>&1
assert_eq "done" "$(jq -r '.state' <<<"$(hyb_env "$repo_dir/task.sh" get "$t_conf_id")")" "hybrid local-branch conflict resolved & done (log: $(tail -n 30 "$fixture/hyb-fg-conf.log"))"
[[ -s "$fixture/mock/conflict-prompt.md" ]] || fail "hybrid local-branch must detect conflict against local main (not stale origin/main)"
assert_contains "$(cat "$fixture/mock/conflict-prompt.md")" '与最新 `main` 演练合并' "conflict triage prompt must use local main baseline"
assert_contains "$(cat "$fixture/mock/final-prompt.md")" '领先 `main`' "final-gate prompt must use local main baseline for local-branch task"
new_conf_sha="$(git -C "$fixture/hyb-repo" rev-parse refs/heads/feat/local-conflict)"
[[ "$new_conf_sha" != "$HYB_CONF_SHA" ]] || fail "local branch ref must advance to resolved merge commit"
assert_eq "$HYB_CONF_SHA" "$(git -C "$fixture/hyb-repo" rev-parse "${new_conf_sha}^1")" "resolved merge commit parent1 preserves E2E SHA"
! git -C "$fixture/hyb-bare.git" show-ref --verify --quiet refs/heads/feat/local-conflict || fail "hybrid local-branch conflict resolution must NOT push to origin"
assert_eq "origin/main" "$(hyb_env bash -c '
  SCRIPT_DIR="$1"; REPO_ROOT="$REPO_DIR"; GIT_BIN="$(command -v git)"; JQ_BIN="$(command -v jq)"
  source "$SCRIPT_DIR/lib/workflow-config.sh"
  base_ref="origin/main"
  if ! task_uses_remote_git "$2" || ! "$GIT_BIN" -C "$REPO_ROOT" rev-parse --verify --quiet "${base_ref}^{commit}" >/dev/null; then base_ref="main"; fi
  printf "%s" "$base_ref"
' _ "$repo_dir" "$t_gh_id")" "hybrid github-pr task must continue using origin/main baseline"

# 验证 start-gongcao.sh 在默认 TASK_BACKEND=hybrid 下于 gongcao:monitor 挂载 pool-worker.sh maintenance
mkdir -p "$fixture/hyb-tmux-bin" "$fixture/hyb-home/agy"
cat > "$fixture/hyb-tmux-bin/tmux" <<'EOF'
#!/usr/bin/bash
set -euo pipefail
case "${1:-}" in
  has-session) exit 1 ;;
  *) printf '%s\n' "$*" >> "$TMUX_LOG" ;;
esac
EOF
chmod +x "$fixture/hyb-tmux-bin/tmux"
cat > "$fixture/hyb-fleet.json" <<'EOF'
{
  "max_online_projects": 3,
  "global_max_agents": 3,
  "projects": [
    { "repo": "acme/hybrid-demo", "enabled": true }
  ]
}
EOF
env -u TASK_BACKEND \
  TMUX_LOG="$fixture/hyb-tmux.log" \
  PATH="$fixture/hyb-tmux-bin:$PATH" GONGCAO_HOME="$fixture/hyb-home" \
  FLEET_CONFIG="$fixture/hyb-fleet.json" AUTO_RELOAD_ENABLED=0 \
  WORKFLOW_PRESET="standard" \
  bash "$repo_dir/start-gongcao.sh" start >"$fixture/hyb-start.out"
assert_contains "$(cat "$fixture/hyb-start.out")" "backend=hybrid" "default TASK_BACKEND must be hybrid without explicit env"
assert_contains "$(cat "$fixture/hyb-tmux.log")" "split-window -v -t gongcao:monitor" "default hybrid mode splits gongcao:monitor for maintenance worker"
assert_contains "$(cat "$fixture/hyb-tmux.log")" "pool-worker.sh maintenance" "default hybrid mode mounts pool-worker.sh maintenance on gongcao:monitor"

# 验证 sync-github.sh pull 也能补拉在途 Open PR（如 pr-gate 无 Issue PR）
printf '[{"number":105,"title":"In-flight PR","body":"Direct PR","url":"https://github.com/acme/demo/pull/105","headRefName":"feat/direct","baseRefName":"main","headRefOid":"1234567890abcdef1234567890abcdef12345678","labels":[{"name":"agy:in-review"}]}]\n' > "$fixture/sync-mock/open-prs.json"
run_sync pull >/dev/null
pr_only_task="$(STATE_ROOT="$SYNC_STATE" "$repo_dir/task.sh" get-by-ref github "github:acme/demo#pr-105")"
assert_eq "in-review" "$(jq -r '.state' <<<"$pr_only_task")" "sync-github pull should ingest in-flight Open PR"
assert_eq "105" "$(STATE_ROOT="$SYNC_STATE" "$repo_dir/task.sh" anchor get "$(jq -r '.id' <<<"$pr_only_task")" pr_number)" "in-flight PR pr_number anchor set"

# 验证 create-issue 防自举与按父任务分流：
#   - local 模式下不带 todo 标签落入 backlog（绝不进 todo）
#   - hybrid 模式无父任务上下文时保持向后兼容，委托远端 GitHub 建单
#   - hybrid 模式按 PARENT_TASK_ID（local-branch / github-pr）与 CREATE_ISSUE_TARGET=local|github 精确分流
fu_body="$fixture/fu-body.md"
printf 'follow-up body\n' > "$fu_body"
loc_fu_out="$("$repo_dir/local-state.sh" create-issue "Local follow-up" "$fu_body" "" "fu-k1")"
loc_fu_id="${loc_fu_out%%$'\t'*}"
assert_eq "backlog" "$(jq -r '.state' <<<"$("$repo_dir/task.sh" get "$loc_fu_id")")" "local follow-up without todo label must land in backlog"

hyb_fu_out="$(hyb_env "$repo_dir/local-state.sh" create-issue "Hybrid follow-up" "$fu_body" "" "fu-k2")"
assert_contains "$hyb_fu_out" "https://github.com/acme/hybrid-demo/issues/199" "hybrid create-issue without parent must keep delegating to remote GitHub"
grep -q '^create-issue Hybrid follow-up ' "$fixture/hyb-mock/remote-calls" || fail "hybrid create-issue without parent should invoke remote gh-state"

t_loc_branch_id="$(jq -r '.id' <<<"$(hyb_env "$repo_dir/task.sh" create --title "本地分支任务 C" --delivery-mode local-branch)")"
remote_calls_before="$(wc -l < "$fixture/hyb-mock/remote-calls" | tr -d ' ')"
hyb_lb_fu_out="$(hyb_env env PARENT_TASK_ID="$t_loc_branch_id" "$repo_dir/local-state.sh" create-issue "Hybrid local-branch follow-up" "$fu_body" "" "fu-k-lb")"
hyb_lb_fu_id="${hyb_lb_fu_out%%$'\t'*}"
assert_contains "$hyb_lb_fu_out" "local://task/${hyb_lb_fu_id}" "hybrid create-issue with local-branch parent must land locally"
assert_eq "backlog" "$(jq -r '.state' <<<"$(hyb_env "$repo_dir/task.sh" get "$hyb_lb_fu_id")")" "hybrid local-branch follow-up must land in backlog"
hyb_lb_fu_dup="$(hyb_env env PARENT_TASK_ID="$t_loc_branch_id" "$repo_dir/local-state.sh" create-issue "Hybrid local-branch follow-up" "$fu_body" "" "fu-k-lb")"
assert_eq "${hyb_lb_fu_id}"$'\t'"local://task/${hyb_lb_fu_id}"$'\t'"existing" "$hyb_lb_fu_dup" "hybrid local-branch follow-up dedup should return existing"

hyb_tgt_loc_out="$(hyb_env env CREATE_ISSUE_TARGET="local" "$repo_dir/local-state.sh" create-issue "Hybrid explicit local target" "$fu_body" "" "fu-k-tgt-loc")"
hyb_tgt_loc_id="${hyb_tgt_loc_out%%$'\t'*}"
assert_eq "backlog" "$(jq -r '.state' <<<"$(hyb_env "$repo_dir/task.sh" get "$hyb_tgt_loc_id")")" "CREATE_ISSUE_TARGET=local must land in local backlog"
remote_calls_after_local="$(wc -l < "$fixture/hyb-mock/remote-calls" | tr -d ' ')"
assert_eq "$remote_calls_before" "$remote_calls_after_local" "local parent and CREATE_ISSUE_TARGET=local must make zero remote gh calls"

hyb_gh_parent_out="$(hyb_env env PARENT_TASK_ID="$t_gh_id" "$repo_dir/local-state.sh" create-issue "Hybrid github parent follow-up" "$fu_body" "" "fu-k-ghp")"
assert_contains "$hyb_gh_parent_out" "https://github.com/acme/hybrid-demo/issues/199" "hybrid create-issue with github-pr parent must delegate to remote GitHub"
grep -q '^create-issue Hybrid github parent follow-up ' "$fixture/hyb-mock/remote-calls" || fail "github-pr parent should invoke remote gh-state"

hyb_tgt_gh_out="$(hyb_env env PARENT_TASK_ID="$t_loc_branch_id" CREATE_ISSUE_TARGET="github" "$repo_dir/local-state.sh" create-issue "Hybrid explicit github target" "$fu_body" "" "fu-k-tgt-gh")"
assert_contains "$hyb_tgt_gh_out" "https://github.com/acme/hybrid-demo/issues/199" "CREATE_ISSUE_TARGET=github must delegate to remote GitHub"
grep -q '^create-issue Hybrid explicit github target ' "$fixture/hyb-mock/remote-calls" || fail "CREATE_ISSUE_TARGET=github should invoke remote gh-state"

# 验证 gh-state.sh 的 run_gh / run_gh_stdin 仅在 REPO_DIR 存在时 cd，并保留缺省保护
mkdir -p "$fixture/gh-optcd-bin"
cat > "$fixture/gh-optcd-bin/gh" <<'EOF'
#!/usr/bin/bash
set -euo pipefail
printf '%s\n' "$PWD" >> "$GH_OPTCD_PWD_LOG"
case "${1:-}" in
  issue) printf '[{"number":7,"title":"cold-start"}]\n' ;;
  api) [[ "$*" == *"-X PUT"* ]] && { cat > "$GH_OPTCD_PUT_FILE"; printf '{}\n'; } || printf '[{"name":"agy:todo"}]\n' ;;
  *) printf '{}\n' ;;
esac
EOF
chmod +x "$fixture/gh-optcd-bin/gh"

missing_repo_dir="$fixture/not-yet-cloned-repo"
optcd_pwd_log="$fixture/gh-optcd-pwd.log"
optcd_put_file="$fixture/gh-optcd-put.json"
optcd_err="$fixture/gh-optcd.err"
run_gh_optcd() { PATH="$fixture/gh-optcd-bin:$PATH" GH_OPTCD_PWD_LOG="$optcd_pwd_log" GH_OPTCD_PUT_FILE="$optcd_put_file" "$@"; }

# 1) REPO=owner/repo 且 REPO_DIR 不存在：run_gh 与 run_gh_stdin 直接成功且无 cd 报错或重试告警
cold_list="$(run_gh_optcd env REPO="acme/cold-demo" REPO_DIR="$missing_repo_dir" bash "$repo_dir/gh-state.sh" list-issues open "" 5 2>"$optcd_err")"
assert_eq "7" "$(jq -r '.[0].number' <<<"$cold_list")" "gh-state list-issues succeeds without REPO_DIR when REPO is set"
! grep -Eqi 'No such file or directory|重试|警告：gh' "$optcd_err" || fail "gh-state run_gh cold-start stderr unexpected: $(cat "$optcd_err")"

run_gh_optcd env REPO="acme/cold-demo" REPO_DIR="$missing_repo_dir" bash "$repo_dir/gh-state.sh" set-state issue 7 in-progress >/dev/null 2>"$optcd_err"
jq -e '.labels | index("agy:in-progress") != null' "$optcd_put_file" >/dev/null || fail "gh-state run_gh_stdin failed without REPO_DIR"
! grep -Eqi 'No such file or directory|重试|警告：gh' "$optcd_err" || fail "gh-state run_gh_stdin cold-start stderr unexpected: $(cat "$optcd_err")"

# 2) REPO_DIR 存在时应正常 cd 到 REPO_DIR 执行 gh
: > "$optcd_pwd_log"
run_gh_optcd env REPO="acme/cold-demo" REPO_DIR="$fixture/local-repo" bash "$repo_dir/gh-state.sh" list-issues open "" 5 >/dev/null 2>"$optcd_err"
assert_eq "$(cd -- "$fixture/local-repo" && pwd)" "$(tail -n 1 "$optcd_pwd_log")" "gh-state should cd into existing REPO_DIR"

# 3) 缺省保护：REPO_DIR 不存在且未指定 REPO 时仍必须报错，且不得在当前目录误调 gh
: > "$optcd_pwd_log"
missing_rc=0
run_gh_optcd env REPO="" REPO_DIR="$missing_repo_dir" GH_MAX_RETRIES=1 bash "$repo_dir/gh-state.sh" list-issues open "" 5 >/dev/null 2>"$optcd_err" || missing_rc=$?
(( missing_rc != 0 )) || fail "gh-state must fail when REPO_DIR is missing and REPO is unset"
[[ ! -s "$optcd_pwd_log" ]] || fail "gh-state must not invoke gh in cwd when REPO_DIR is missing and REPO is unset"

# ==============================================================================
# PART 4: SQLite priority 透出（render_issue_json / render_pr_json）与认领排序回归验证
# ==============================================================================
PRIO_STATE="$fixture/home/state/priority-demo"
prio_env() {
  GONGCAO_HOME="$fixture/home" \
  REPO_DIR="$fixture/local-repo" \
  REPO_SLUG="priority-demo" \
  STATE_ROOT="$PRIO_STATE" \
  TASK_BACKEND="local" \
    "$@"
}

prio_low_id="$(jq -r '.id' <<<"$(prio_env "$repo_dir/task.sh" create --title "低优先级小编号任务" --priority 0)")"
prio_high_id="$(jq -r '.id' <<<"$(prio_env "$repo_dir/task.sh" create --title "高优先级插队任务" --priority 100)")"
prio_tie_id="$(jq -r '.id' <<<"$(prio_env "$repo_dir/task.sh" create --title "同优先级大编号任务")")"
(( prio_low_id < prio_high_id && prio_high_id < prio_tie_id )) || fail "expected ascending task ids for priority test"

# 4.1 local-state.sh list-issues / get-issue 透出整型 priority 并按 priority DESC, id ASC 排序
prio_issues_json="$(prio_env "$repo_dir/local-state.sh" list-issues open "agy:todo" 20)"
assert_eq "${prio_high_id},${prio_low_id},${prio_tie_id}" \
  "$(jq -r 'map(.number) | join(",")' <<<"$prio_issues_json")" \
  "list-issues must place higher priority larger id before lower priority smaller id"
assert_eq "100,0,0" \
  "$(jq -r 'map(.priority) | join(",")' <<<"$prio_issues_json")" \
  "list-issues must expose integer priority values"
jq -e 'all(.[]; (.priority | type) == "number")' >/dev/null <<<"$prio_issues_json" \
  || fail "list-issues priority field must be JSON number"
assert_eq "100" "$(jq -r '.priority' <<<"$(prio_env "$repo_dir/local-state.sh" get-issue "$prio_high_id")")" "get-issue exposes priority=100"
assert_eq "0" "$(jq -r '.priority' <<<"$(prio_env "$repo_dir/local-state.sh" get-issue "$prio_low_id")")" "get-issue exposes default priority=0"

# 4.2 sort_by(-(.priority // 0), .number) 在乱序输入下优先选中高优先级大编号，并对纯 GitHub JSON 回退为按编号升序
assert_eq "$prio_high_id" \
  "$(jq -r 'reverse | sort_by(-(.priority // 0), .number) | .[0].number' <<<"$prio_issues_json")" \
  "sort_by(-(.priority // 0), .number) must pick high priority larger id first"
assert_eq "7,9" \
  "$(jq -r 'sort_by(-(.priority // 0), .number) | map(.number) | join(",")' <<<'[{"number":9,"title":"gh-9"},{"number":7,"title":"gh-7"}]')" \
  "pure GitHub JSON without priority must fall back to ascending number order"

# 4.3 local-state.sh list-prs / get-pr 同样透出整型 priority 并被 sort_by(-(.priority // 0), .number) 优先选中
prio_env "$repo_dir/local-state.sh" ensure-pr "$prio_low_id" "feat/fix-roi-edge" "main" "PR low" "$pr_body_tmp" >/dev/null
prio_env "$repo_dir/local-state.sh" ensure-pr "$prio_high_id" "feat/fix-roi-edge" "main" "PR high" "$pr_body_tmp" >/dev/null
prio_prs_json="$(prio_env "$repo_dir/local-state.sh" list-prs open "agy:in-review" 20)"
assert_eq "${prio_high_id},${prio_low_id}" \
  "$(jq -r 'map(.number) | join(",")' <<<"$prio_prs_json")" \
  "list-prs must place higher priority PR before lower priority smaller id"
assert_eq "100,0" \
  "$(jq -r 'map(.priority) | join(",")' <<<"$prio_prs_json")" \
  "list-prs must expose integer priority values"
jq -e 'all(.[]; (.priority | type) == "number")' >/dev/null <<<"$prio_prs_json" \
  || fail "list-prs priority field must be JSON number"
assert_eq "$prio_high_id" \
  "$(jq -r 'reverse | sort_by(-(.priority // 0), .number) | .[0].number' <<<"$prio_prs_json")" \
  "PR claim sort_by must pick high priority larger id first"
assert_eq "100" "$(jq -r '.priority' <<<"$(prio_env "$repo_dir/local-state.sh" get-pr "$prio_high_id")")" "get-pr exposes priority=100"
assert_eq "0" "$(jq -r '.priority' <<<"$(prio_env "$repo_dir/local-state.sh" get-pr "$prio_low_id")")" "get-pr exposes default priority=0"

# 4.4 守卫：Dev 与下游循环认领排序均采用 sort_by(-(.priority // 0), .number)，不再硬编码 sort_by(.number)
for loop_script in "$repo_dir/lib/issue-loop.sh" "$repo_dir/review-loop.sh" "$repo_dir/e2e-loop.sh" "$repo_dir/final-gate-loop.sh"; do
  grep -Fq 'sort_by(-(.priority // 0), .number)' "$loop_script" \
    || fail "${loop_script##*/} must sort claim queue by -(.priority // 0), .number"
  ! grep -Fq 'sort_by(.number)' "$loop_script" \
    || fail "${loop_script##*/} must not hardcode sort_by(.number)"
done

printf 'local workflow E2E + sync-github + hybrid mixed-queue + priority scheduling tests passed\n'
