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

assert_not_contains() {
  local haystack="$1" needle="$2" msg="${3:-unexpected substring}"
  if [[ "$haystack" == *"$needle"* ]]; then
    fail "${msg}: expected NOT to contain [${needle}]"
  fi
}

# ==============================================================================
# 1. workflow-config.sh: presets, precedence, stage check, hook resolution
# ==============================================================================
(
  unset WORKFLOW_PRESET WORKFLOW_STAGES REQUIRE_OWNER_MERGE_APPROVAL E2E_INLINE_IMAGE_PREVIEWS DEV_GATE_MODE DEV_CONCURRENCY
  SCRIPT_DIR="$repo_dir"
  GONGCAO_HOME="$fixture/home1"
  source "$repo_dir/lib/workflow-config.sh"
  # 模拟脚本内置默认值（晚于 source、早于 load_project_workflow_config）
  REQUIRE_OWNER_MERGE_APPROVAL="${REQUIRE_OWNER_MERGE_APPROVAL:-0}"
  E2E_INLINE_IMAGE_PREVIEWS="${E2E_INLINE_IMAGE_PREVIEWS:-0}"
  DEV_CONCURRENCY="${DEV_CONCURRENCY:-2}"

  load_project_workflow_config "simonjiao__image_roi_edit"
  assert_eq "human-eval" "$WORKFLOW_PRESET" "image_roi_edit preset"
  assert_eq "dev,review,e2e,final-gate,monitor" "$WORKFLOW_STAGES" "image_roi_edit stages"
  assert_eq "1" "$REQUIRE_OWNER_MERGE_APPROVAL" "human-eval overrides script default REQUIRE_OWNER_MERGE_APPROVAL"
  assert_eq "1" "$E2E_INLINE_IMAGE_PREVIEWS" "human-eval overrides script default E2E_INLINE_IMAGE_PREVIEWS"
  assert_eq "hook" "$DEV_GATE_MODE" "image_roi_edit DEV_GATE_MODE"
  assert_eq "1" "$DEV_CONCURRENCY" "image_roi_edit DEV_CONCURRENCY"
  workflow_stage_enabled "dev" || fail "dev should be enabled"
  workflow_stage_enabled "e2e" || fail "e2e should be enabled"
  ! workflow_stage_enabled "release" || fail "release should be disabled in human-eval"
  [[ -x "$WORKTREE_SETUP_CMD" ]] || fail "worktree-setup.sh should resolve"
  [[ -x "$DEV_GATE_CMD" ]] || fail "dev-gate.sh should resolve"
)

# CLI env 最高优先级 > 本机覆写 > 仓库配置 > 预设
(
  unset WORKFLOW_PRESET WORKFLOW_STAGES E2E_INLINE_IMAGE_PREVIEWS DEV_CONCURRENCY
  export REQUIRE_OWNER_MERGE_APPROVAL="0"
  SCRIPT_DIR="$repo_dir"
  GONGCAO_HOME="$fixture/home2"
  mkdir -p "$GONGCAO_HOME/projects/simonjiao__image_roi_edit/hooks"
  cat > "$GONGCAO_HOME/projects/simonjiao__image_roi_edit/workflow.env" <<'EOF'
DEV_CONCURRENCY="3"
E2E_MAX_INLINE_IMAGES="12"
EOF
  cat > "$GONGCAO_HOME/projects/simonjiao__image_roi_edit/hooks/dev-gate.sh" <<'EOF'
#!/usr/bin/bash
exit 0
EOF
  chmod +x "$GONGCAO_HOME/projects/simonjiao__image_roi_edit/hooks/dev-gate.sh"

  source "$repo_dir/lib/workflow-config.sh"
  load_project_workflow_config "simonjiao__image_roi_edit"
  assert_eq "0" "$REQUIRE_OWNER_MERGE_APPROVAL" "CLI env must beat human-eval preset"
  assert_eq "3" "$DEV_CONCURRENCY" "local workflow.env must beat tracked workflow.env"
  assert_eq "12" "$E2E_MAX_INLINE_IMAGES" "local E2E_MAX_INLINE_IMAGES"
  assert_eq "$GONGCAO_HOME/projects/simonjiao__image_roi_edit/hooks/dev-gate.sh" "$DEV_GATE_CMD" "local hook beats tracked hook"
)

# AirDB 向后兼容验证
(
  unset WORKFLOW_PRESET WORKFLOW_STAGES REQUIRE_OWNER_MERGE_APPROVAL E2E_INLINE_IMAGE_PREVIEWS DEV_GATE_MODE
  SCRIPT_DIR="$repo_dir"
  GONGCAO_HOME="$fixture/home3"
  source "$repo_dir/lib/workflow-config.sh"
  REQUIRE_OWNER_MERGE_APPROVAL="${REQUIRE_OWNER_MERGE_APPROVAL:-0}"
  E2E_INLINE_IMAGE_PREVIEWS="${E2E_INLINE_IMAGE_PREVIEWS:-0}"
  load_project_workflow_config "simonjiao__airdb"
  assert_eq "full-delivery" "$WORKFLOW_PRESET" "airdb preset"
  assert_eq "airdb-lite" "$DEV_GATE_MODE" "airdb dev gate mode"
  assert_eq "0" "$REQUIRE_OWNER_MERGE_APPROVAL" "airdb keeps auto-merge default"
  assert_eq "0" "$E2E_INLINE_IMAGE_PREVIEWS" "airdb keeps inline images off"
  workflow_stage_enabled "release" || fail "airdb should enable release"
)

# ==============================================================================
# 2. diff-metrics.sh: generic glob classification
# ==============================================================================
(
  source "$repo_dir/lib/diff-metrics.sh"
  DIFF_QA_GLOBS="scripts/e2e_*,scripts/benchmark_*"
  DIFF_TEST_GLOBS="tests/**"
  DIFF_DOCS_GLOBS="docs/**"
  REPO_SLUG="simonjiao__image_roi_edit"
  assert_eq "qa" "$(classify_diff_path "scripts/e2e_visual.py")" "DIFF_QA_GLOBS match"
  assert_eq "qa" "$(classify_diff_path "scripts/benchmark_roi.py")" "DIFF_QA_GLOBS second glob"
  assert_eq "test" "$(classify_diff_path "tests/test_pipeline.py")" "DIFF_TEST_GLOBS match"
  assert_eq "docs" "$(classify_diff_path "docs/workflow_checklist.md")" "DIFF_DOCS_GLOBS match"
  assert_eq "prod" "$(classify_diff_path "src/roi_image_edit/pipeline.py")" "prod fallback"
)

# ==============================================================================
# 3. E2E 人工看图：visual-review.html + PR 评论内嵌图片预览 (?raw=true)
# ==============================================================================
mkdir -p "$fixture/e2e-bare.git" "$fixture/e2e-repo" "$fixture/e2e-wf/lib" "$fixture/e2e-bin"
git init --bare -q "$fixture/e2e-bare.git"
git init -q "$fixture/e2e-repo"
git -C "$fixture/e2e-repo" config user.email "test@example.invalid"
git -C "$fixture/e2e-repo" config user.name "Tester"
git -C "$fixture/e2e-repo" remote add origin "$fixture/e2e-bare.git"
printf 'hello\n' > "$fixture/e2e-repo/README.md"
git -C "$fixture/e2e-repo" add README.md
git -C "$fixture/e2e-repo" commit -q -m "init"
git -C "$fixture/e2e-repo" branch -M main
git -C "$fixture/e2e-repo" push -q -u origin main
git -C "$fixture/e2e-repo" checkout -q -b feat/visual-fix
printf 'fix\n' >> "$fixture/e2e-repo/README.md"
git -C "$fixture/e2e-repo" add README.md
git -C "$fixture/e2e-repo" commit -q -m "feat: improve roi edge"
git -C "$fixture/e2e-repo" push -q -u origin feat/visual-fix
E2E_SHA="$(git -C "$fixture/e2e-repo" rev-parse HEAD)"

cp "$repo_dir"/*.sh "$fixture/e2e-wf/"
cp "$repo_dir/workflow-e2e.jq" "$fixture/e2e-wf/"
cp "$repo_dir"/lib/*.sh "$fixture/e2e-wf/lib/"
mkdir -p "$fixture/e2e-wf/projects/simonjiao__image_roi_edit"
cp "$repo_dir/projects/simonjiao__image_roi_edit/workflow.env" "$fixture/e2e-wf/projects/simonjiao__image_roi_edit/"

# 构造最小 1x1 PNG 写入脚本供假 codex 使用
cat > "$fixture/e2e-bin/codex" <<'EOF'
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
art_dir="$(printf '%s\n' "$prompt" | grep -oE '/[^`[:space:]]+/artifacts-[0-9-]+' | head -n 1)"
mkdir -p "$art_dir"
# 写入三张图片：普通图、compare 图、final 图（验证优先级与内嵌顺序）
python3 - "$art_dir" <<'PY'
import base64, pathlib, sys
png = base64.b64decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+ip1sAAAAASUVORK5CYII=")
d = pathlib.Path(sys.argv[1])
for name in ("01_raw_input.png", "compare-before-after.png", "final-output.png"):
    (d / name).write_bytes(png)
PY
jq -n '{
  verdict: "pass",
  summary: "已生成 Before/After 对比图，待人工看图确认。",
  environment: "fixture-e2e",
  failure_stage: "",
  reproducible_in_dev_sandbox: true,
  scenarios: [{id:"S1", name:"ROI 对比渲染", status:"passed", details:"已产出 compare-before-after.png", evidence_paths:["compare-before-after.png"]}],
  failure_details: [],
  evidence_paths: ["compare-before-after.png", "final-output.png", "01_raw_input.png"],
  remaining_risks: ["最终视觉观感需 Owner 人工看图拍板"]
}' > "$out"
EOF
chmod +x "$fixture/e2e-bin/codex"

mkdir -p "$fixture/e2e-home/codex-review"
cat > "$fixture/e2e-wf/gh-state.sh" <<'EOF'
#!/usr/bin/bash
set -euo pipefail
case "$*" in
  'list-prs open agy:approved '*)
    if [[ -f "$E2E_MOCK_DIR/done" ]]; then
      printf '[]\n'
    else
      jq -n --arg sha "$E2E_SHA" '[{
        number: 11, title: "Improve ROI blending", body: "Closes #5",
        url: "https://github.com/simonjiao/image_roi_edit/pull/11",
        headRefName: "feat/visual-fix", baseRefName: "main", headRefOid: $sha,
        labels: [{name: "agy:approved"}]
      }]'
    fi
    ;;
  'list-issues open agy:ready-for-e2e '*)
    printf '[]\n'
    ;;
  'get-pr 11')
    jq -n --arg sha "$E2E_SHA" '{number:11, state:"OPEN", headRefOid:$sha, labels:[{name:"agy:approved"}]}'
    ;;
  'get-issue 5')
    printf '{"title":"优化 ROI 边缘融合","body":"需输出 Before/After 对比图","state":"OPEN","labels":[]}\n'
    ;;
  'get-comment pr 11 <!-- codex-review-comment -->')
    printf '<!-- codex-review-meta:{"head_sha":"%s","verdict":"approve","e2e_decision":"run_e2e","e2e_checks":["S1: 校验 Before/After 对比图"],"e2e_plan":[{"id":"S1","scenario":"ROI 对比渲染","how":"运行 CLI 并输出 compare-before-after.png"}]} -->\n' "$E2E_SHA"
    ;;
  'get-comment '*|'get-pr-comments '*|'get-issue-comments '*)
    [[ "$*" == get-*-comments* ]] && printf '[]\n' || true
    ;;
  'comment pr 11 - <!-- codex-e2e-comment -->')
    cat > "$E2E_MOCK_DIR/e2e-pr-comment.md"
    ;;
  'comment '*)
    cat >/dev/null
    ;;
  'set-state pr 11 e2e-passed')
    printf '%s\n' "$*" >> "$E2E_MOCK_DIR/calls"
    : > "$E2E_MOCK_DIR/done"
    ;;
  'set-state '*)
    printf '%s\n' "$*" >> "$E2E_MOCK_DIR/calls"
    ;;
  *)
    printf 'unexpected gh-state call: %s\n' "$*" >&2
    exit 99
    ;;
esac
EOF
chmod +x "$fixture/e2e-wf/gh-state.sh"

mkdir -p "$fixture/e2e-mock"
(
  export PATH="$fixture/e2e-bin:$PATH"
  export E2E_MOCK_DIR="$fixture/e2e-mock" E2E_SHA="$E2E_SHA"
  export REPO="simonjiao/image_roi_edit" REPO_DIR="$fixture/e2e-repo" GONGCAO_HOME="$fixture/e2e-home"
  export TASK_BACKEND="github"
  export E2E_ENGINE="codex" CODEX_E2E_BYPASS_APPROVALS="0" INIT_LABELS="0" POLL_INTERVAL="1"
  export PUBLISH_EVIDENCE="1" E2E_MAX_INLINE_IMAGES="2"
  timeout 25 bash "$fixture/e2e-wf/e2e-loop.sh" >"$fixture/e2e-loop.log" 2>&1 &
  pid=$!
  for _ in $(seq 1 40); do
    [[ -f "$fixture/e2e-mock/done" ]] && break
    sleep 0.5
  done
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
)

[[ -s "$fixture/e2e-mock/e2e-pr-comment.md" ]] || fail "E2E PR comment was not posted (log: $(cat "$fixture/e2e-loop.log"))"
grep -Fxq 'set-state pr 11 e2e-passed' "$fixture/e2e-mock/calls" || fail "E2E should transition PR #11 to e2e-passed (comment: $(cat "$fixture/e2e-mock/e2e-pr-comment.md"))"
e2e_comment="$(cat "$fixture/e2e-mock/e2e-pr-comment.md")"
assert_contains "$e2e_comment" "#### 视觉对比预览（人工看图）" "PR comment should render visual preview header"
assert_contains "$e2e_comment" "compare-before-after.png?raw=true" "PR comment should embed ?raw=true compare image"
assert_contains "$e2e_comment" "final-output.png?raw=true" "PR comment should embed final image within max=2"
assert_not_contains "$e2e_comment" "01_raw_input.png?raw=true" "E2E_MAX_INLINE_IMAGES=2 should cap raw image"
assert_contains "$e2e_comment" "visual-review.html" "PR comment should reference visual-review.html"
html_count="$(find "$fixture/e2e-home/state/simonjiao__image_roi_edit/e2e" -name 'visual-review.html' | wc -l | tr -d ' ')"
[[ "$html_count" -ge 1 ]] || fail "visual-review.html should be generated in artifacts_dir"
html_file="$(find "$fixture/e2e-home/state/simonjiao__image_roi_edit/e2e" -name 'visual-review.html' | head -n 1)"
assert_contains "$(cat "$html_file")" "compare-before-after.png" "visual-review.html should include compare image"

# ==============================================================================
# 4. Final Gate human-eval 人工看图闭环：
#    暂停 ready-to-merge -> Owner /request-changes 退回 -> Owner /approve-merge 自动合入
# ==============================================================================
mkdir -p "$fixture/fg-mock" "$fixture/fg-bin" "$fixture/fg-home/codex-review"
cp -a "$fixture/e2e-wf" "$fixture/fg-wf"

cat > "$fixture/fg-bin/codex" <<'EOF'
#!/usr/bin/bash
set -euo pipefail
out=""
while (( $# > 0 )); do
  case "$1" in
    -o|--output-last-message) out="$2"; shift 2 ;;
    *) shift ;;
  esac
done
cat >/dev/null
jq -n '{
  verdict: "merge",
  summary: "代码与对比图证据齐备，等待 Owner 看图裁决。",
  pr_title: "feat: improve ROI edge blending",
  pr_body: "Closes #5\n\n## 变更说明\n- 优化 ROI 边缘融合。",
  issue_closing_note: "已生成 Before/After 对比图。",
  merge_method: "merge",
  merge_method_reason: "保留完整合入记录",
  checklist: [{item:"视觉对比图证据", status:"pass", note:"compare-before-after.png 已归档"}],
  blocking_issues: [],
  follow_up_issues: [],
  queue_next_issues: [],
  non_blocking_notes: []
}' > "$out"
EOF
chmod +x "$fixture/fg-bin/codex"

cat > "$fixture/fg-wf/gh-state.sh" <<'EOF'
#!/usr/bin/bash
set -euo pipefail
state_file="$FG_MOCK_DIR/pr-state"
cur_state="$(cat "$state_file" 2>/dev/null || printf 'e2e-passed')"
case "$*" in
  'list-prs open agy:ready-to-merge '*)
    if [[ "$cur_state" == "ready-to-merge" ]]; then
      jq -n --arg sha "$E2E_SHA" '[{
        number: 11, title: "Improve ROI blending", body: "Closes #5",
        url: "https://github.com/simonjiao/image_roi_edit/pull/11",
        isDraft: true, headRefName: "feat/visual-fix", baseRefName: "main", headRefOid: $sha,
        mergeable: "MERGEABLE", mergeStateStatus: "CLEAN", statusCheckRollup: [],
        labels: [{name: "agy:ready-to-merge"}]
      }]'
    else
      printf '[]\n'
    fi
    ;;
  'list-prs open agy:e2e-passed '*)
    if [[ "$cur_state" == "e2e-passed" ]]; then
      jq -n --arg sha "$E2E_SHA" '[{
        number: 11, title: "Improve ROI blending", body: "Closes #5",
        url: "https://github.com/simonjiao/image_roi_edit/pull/11",
        isDraft: true, headRefName: "feat/visual-fix", baseRefName: "main", headRefOid: $sha,
        mergeable: "MERGEABLE", mergeStateStatus: "CLEAN", statusCheckRollup: [],
        labels: [{name: "agy:e2e-passed"}]
      }]'
    else
      printf '[]\n'
    fi
    ;;
  'list-prs open agy:e2e-skipped '*)
    printf '[]\n'
    ;;
  'list-issues open '*)
    printf '[]\n'
    ;;
  'get-pr 11')
    jq -n --arg sha "$E2E_SHA" --arg lbl "agy:${cur_state}" '{
      number: 11, state: "OPEN", headRefOid: $sha, labels: [{name: $lbl}]
    }'
    ;;
  'get-issue 5')
    printf '{"title":"优化 ROI 边缘融合","body":"需输出 Before/After 对比图","state":"OPEN","labels":[]}\n'
    ;;
  'get-pr-comments 11')
    cat "$FG_MOCK_DIR/pr-comments.json"
    ;;
  'get-comment pr 11 <!-- codex-review-comment -->')
    printf '<!-- codex-review-meta:{"head_sha":"%s","verdict":"approve","e2e_decision":"run_e2e","e2e_checks":["S1: 校验 Before/After 对比图"],"e2e_plan":[{"id":"S1","scenario":"ROI 对比渲染","how":"运行 CLI 并输出 compare-before-after.png"}]} -->\n' "$E2E_SHA"
    ;;
  'get-comment pr 11 <!-- codex-e2e-comment -->')
    cat "$E2E_MOCK_DIR/e2e-pr-comment.md"
    ;;
  'get-comment '*|'get-pr-diff '*)
    ;;
  'update-pr '*)
    printf '%s\n' "$*" >> "$FG_MOCK_DIR/calls"
    ;;
  'mark-pr-ready 11')
    printf '%s\n' "$*" >> "$FG_MOCK_DIR/calls"
    ;;
  'merge-pr 11 '*)
    printf '%s\n' "$*" >> "$FG_MOCK_DIR/calls"
    ;;
  'comment pr 11 - <!-- codex-final-gate-comment -->')
    cat > "$FG_MOCK_DIR/final-comment.md"
    ;;
  'comment '*)
    cat >/dev/null
    ;;
  'set-state pr 11 '*)
    new_st="${4}"
    printf '%s' "$new_st" > "$state_file"
    printf '%s\n' "$*" >> "$FG_MOCK_DIR/calls"
    ;;
  'set-state issue 5 '*)
    printf '%s\n' "$*" >> "$FG_MOCK_DIR/calls"
    ;;
  *)
    printf 'unexpected fg gh-state call: %s\n' "$*" >&2
    exit 99
    ;;
esac
EOF
chmod +x "$fixture/fg-wf/gh-state.sh"

# 阶段 4a: 仅有未授权评论者评论 /approve-merge -> 必须忽略并停在 agy:ready-to-merge
printf 'e2e-passed' > "$fixture/fg-mock/pr-state"
jq -n --arg sha "${E2E_SHA:0:10}" '[{author:"random-user", author_association:"NONE", created_at:"2026-12-14T10:00:00Z", body:("/approve-merge " + $sha)}]' > "$fixture/fg-mock/pr-comments.json"

run_fg_until_state() {
  local want_state="$1"
  local max_wait="${2:-30}"
  (
    export PATH="$fixture/fg-bin:$PATH"
    export FG_MOCK_DIR="$fixture/fg-mock" E2E_MOCK_DIR="$fixture/e2e-mock" E2E_SHA="$E2E_SHA"
    export REPO="simonjiao/image_roi_edit" REPO_DIR="$fixture/e2e-repo" GONGCAO_HOME="$fixture/fg-home"
    export TASK_BACKEND="github"
    export FINAL_GATE_ENGINE="codex" INIT_LABELS="0" POLL_INTERVAL="1"
    export AUTO_MERGE="1" REQUIRE_CI_PASS="0" CREATE_FOLLOWUP_ISSUES="0" AUTO_QUEUE_NEXT_ISSUES="0"
    timeout "$max_wait" bash "$fixture/fg-wf/final-gate-loop.sh" >>"$fixture/fg-loop.log" 2>&1 &
    pid=$!
    for _ in $(seq 1 $((max_wait * 2))); do
      if [[ "$(cat "$fixture/fg-mock/pr-state")" == "$want_state" ]]; then
        sleep 0.5
        break
      fi
      sleep 0.5
    done
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  )
}

run_fg_until_state "ready-to-merge" 25
assert_eq "ready-to-merge" "$(cat "$fixture/fg-mock/pr-state")" "human-eval must pause at ready-to-merge without Owner approval (comment: $(cat "$fixture/fg-mock/final-comment.md" 2>/dev/null || true); log: $(tail -n 30 "$fixture/fg-loop.log" 2>/dev/null || true))"
! grep -q '^merge-pr ' "$fixture/fg-mock/calls" || fail "must not merge without Owner approval"
fg_comment="$(cat "$fixture/fg-mock/final-comment.md")"
assert_contains "$fg_comment" "/approve-merge ${E2E_SHA}" "final comment should instruct /approve-merge"
assert_contains "$fg_comment" "/request-changes ${E2E_SHA}" "final comment should instruct /request-changes"

# 阶段 4b: Owner 看图后评论 /request-changes <sha> 边缘有发灰伪影 -> 零 Token 自动退回 PR 与 Issue 至 changes-requested
jq -n --arg sha "${E2E_SHA:0:10}" '[{author:"simonjiao", author_association:"OWNER", created_at:"2026-12-14T10:05:00Z", body:("/request-changes " + $sha + " 右上角 ROI 边缘发灰，字号偏小")}]' > "$fixture/fg-mock/pr-comments.json"
run_fg_until_state "changes-requested" 15
assert_eq "changes-requested" "$(cat "$fixture/fg-mock/pr-state")" "Owner /request-changes must auto-requeue PR to changes-requested"
grep -Fxq 'set-state issue 5 changes-requested' "$fixture/fg-mock/calls" || fail "Owner /request-changes must also requeue linked Issue #5"
grep -q 'owner-rejected' "$fixture/fg-home/state/simonjiao__image_roi_edit/activity.log" || fail "activity.log should record owner-rejected"

# 阶段 4c: 回到 ready-to-merge，Owner 看图满意后评论 /approve-merge <sha> -> 自动切回 e2e-passed 并立刻合入至 done
printf 'ready-to-merge' > "$fixture/fg-mock/pr-state"
jq -n --arg sha "${E2E_SHA:0:10}" '[
  {author:"simonjiao", author_association:"OWNER", created_at:"2026-12-14T10:05:00Z", body:("/request-changes " + $sha + " 旧反馈")},
  {author:"simonjiao", author_association:"OWNER", created_at:"2026-12-14T10:15:00Z", body:("/approve-merge " + $sha)}
]' > "$fixture/fg-mock/pr-comments.json"
run_fg_until_state "done" 25
assert_eq "done" "$(cat "$fixture/fg-mock/pr-state")" "Owner /approve-merge must auto-requeue and merge PR to done"
grep -Fxq 'set-state pr 11 e2e-passed' "$fixture/fg-mock/calls" || fail "poll should requeue PR to e2e-passed"
grep -Fxq 'mark-pr-ready 11' "$fixture/fg-mock/calls" || fail "Final Gate should mark PR ready after Owner approval"
grep -q '^merge-pr 11 ' "$fixture/fg-mock/calls" || fail "Final Gate should merge PR after Owner approval"
grep -q 'owner-approved-requeued' "$fixture/fg-home/state/simonjiao__image_roi_edit/activity.log" || fail "activity.log should record owner-approved-requeued"

# ==============================================================================
# 5. init-project.sh 脚手架与 start-gongcao.sh 动态阶段编排
# ==============================================================================
mkdir -p "$fixture/scaffold/lib" "$fixture/scaffold/projects"
cp "$repo_dir/init-project.sh" "$repo_dir/start-gongcao.sh" "$fixture/scaffold/"
cp "$repo_dir/lib/workflow-config.sh" "$fixture/scaffold/lib/"
cp -a "$repo_dir/projects/simonjiao__image_roi_edit" "$fixture/scaffold/projects/"

bash "$fixture/scaffold/init-project.sh" acme/demo-vision --preset human-eval --stack python >/dev/null
[[ -f "$fixture/scaffold/projects/acme__demo-vision/workflow.env" ]] || fail "init-project should create workflow.env"
[[ -x "$fixture/scaffold/projects/acme__demo-vision/hooks/dev-gate.sh" ]] || fail "init-project should create executable dev-gate.sh"
[[ -x "$fixture/scaffold/projects/acme__demo-vision/hooks/worktree-setup.sh" ]] || fail "init-project should create executable worktree-setup.sh"
assert_contains "$(cat "$fixture/scaffold/projects/acme__demo-vision/workflow.env")" 'WORKFLOW_PRESET="human-eval"' "scaffold preset"

# 用 mock tmux 验证不同 WORKFLOW_PRESET 启动的窗口集合
mkdir -p "$fixture/tmux-bin" "$fixture/tmux-home/agy"
cat > "$fixture/tmux-bin/tmux" <<'EOF'
#!/usr/bin/bash
set -euo pipefail
case "${1:-}" in
  has-session) exit 1 ;;
  new-session|new-window|split-window|set-option|select-layout|select-window)
    printf '%s\n' "$*" >> "$TMUX_LOG"
    ;;
esac
EOF
chmod +x "$fixture/tmux-bin/tmux"

# 5a. human-eval (simonjiao/image_roi_edit): 5 窗口，不含 release
TMUX_LOG="$fixture/tmux-human-eval.log" \
  PATH="$fixture/tmux-bin:$PATH" GONGCAO_HOME="$fixture/tmux-home" \
  bash "$fixture/scaffold/start-gongcao.sh" simonjiao/image_roi_edit start >"$fixture/start-he.out"
assert_contains "$(cat "$fixture/start-he.out")" "preset=human-eval" "start summary shows human-eval"
assert_contains "$(cat "$fixture/start-he.out")" "窗口列表 : dev | review | e2e | final-gate | monitor" "human-eval skips release window"
assert_not_contains "$(cat "$fixture/tmux-human-eval.log")" "release-loop.sh" "human-eval must not launch release-loop"

# 5b. pr-gate: 无 dev 窗口，且无需 dev 登录目录检查（这里只准备 agy-review 目录）
mkdir -p "$fixture/tmux-home-prgate/agy-review"
TMUX_LOG="$fixture/tmux-prgate.log" \
  PATH="$fixture/tmux-bin:$PATH" GONGCAO_HOME="$fixture/tmux-home-prgate" \
  WORKFLOW_PRESET="pr-gate" \
  bash "$fixture/scaffold/start-gongcao.sh" acme/pr-only start >"$fixture/start-pg.out"
assert_contains "$(cat "$fixture/start-pg.out")" "窗口列表 : review | e2e | final-gate | monitor" "pr-gate skips dev and release"
assert_not_contains "$(cat "$fixture/tmux-prgate.log")" "issue-loop.sh" "pr-gate must not launch issue-loop"

# ==============================================================================
# 6. fast-track preset: review-loop.sh 批准后直接路由至 e2e-skipped
# ==============================================================================
mkdir -p "$fixture/ft-mock" "$fixture/ft-bin" "$fixture/ft-home/codex-review"
cp -a "$fixture/e2e-wf" "$fixture/ft-wf"
cat > "$fixture/ft-bin/codex" <<'EOF'
#!/usr/bin/bash
set -euo pipefail
out=""
while (( $# > 0 )); do
  case "$1" in
    -o|--output-last-message) out="$2"; shift 2 ;;
    *) shift ;;
  esac
done
cat >/dev/null
jq -n '{
  verdict: "approve",
  summary: "代码审查通过。",
  e2e_decision: "run_e2e",
  e2e_decision_reason: "正常代码改动",
  e2e_reused_sha: "",
  e2e_checks: ["常规流程检查"],
  e2e_plan: [{id:"E1", scenario:"常规流程检查", capability_basis:"cli", entrypoint:"scripts/cli.py", preflight_hint:"python3", preserve_first_run:false}],
  requires_human_decision: false,
  requirements_coverage: [],
  blocking_issues: [],
  non_blocking_notes: []
}' > "$out"
EOF
chmod +x "$fixture/ft-bin/codex"

cat > "$fixture/ft-wf/gh-state.sh" <<'EOF'
#!/usr/bin/bash
set -euo pipefail
case "$*" in
  'list-prs open agy:in-review '*)
    if [[ -f "$FT_MOCK_DIR/done" ]]; then
      printf '[]\n'
    else
      jq -n --arg sha "$E2E_SHA" '[{
        number: 22, title: "Fast track change", body: "Closes #9",
        url: "https://github.com/acme/fast-lib/pull/22",
        headRefName: "feat/visual-fix", baseRefName: "main", headRefOid: $sha,
        labels: [{name: "agy:in-review"}]
      }]'
    fi
    ;;
  'get-pr 22')
    jq -n --arg sha "$E2E_SHA" '{number:22, state:"OPEN", headRefOid:$sha, labels:[{name:"agy:in-review"}]}'
    ;;
  'get-issue 9')
    printf '{"title":"快速通道测试","body":"验收条件：通过单测","state":"OPEN","labels":[]}\n'
    ;;
  'get-pr-comments '*|'get-issue-comments '*)
    printf '[]\n'
    ;;
  'get-comment '*|'get-pr-diff '*)
    ;;
  'comment '*)
    cat >/dev/null
    ;;
  'set-state pr 22 '*)
    printf '%s\n' "$*" >> "$FT_MOCK_DIR/calls"
    : > "$FT_MOCK_DIR/done"
    ;;
  'set-state '*)
    printf '%s\n' "$*" >> "$FT_MOCK_DIR/calls"
    ;;
  *)
    printf 'unexpected ft gh-state call: %s\n' "$*" >&2
    exit 99
    ;;
esac
EOF
chmod +x "$fixture/ft-wf/gh-state.sh"

(
  export PATH="$fixture/ft-bin:$PATH"
  export FT_MOCK_DIR="$fixture/ft-mock" E2E_SHA="$E2E_SHA"
  export REPO="acme/fast-lib" REPO_DIR="$fixture/e2e-repo" GONGCAO_HOME="$fixture/ft-home"
  export TASK_BACKEND="github"
  export REVIEW_ENGINE="codex" INIT_LABELS="0" POLL_INTERVAL="1" WORKFLOW_PRESET="fast-track"
  timeout 25 bash "$fixture/ft-wf/review-loop.sh" >"$fixture/ft-loop.log" 2>&1 &
  pid=$!
  for _ in $(seq 1 40); do
    [[ -f "$fixture/ft-mock/done" ]] && break
    sleep 0.5
  done
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
)
grep -Fxq 'set-state pr 22 e2e-skipped' "$fixture/ft-mock/calls" || fail "fast-track review approve must route directly to e2e-skipped (calls: $(cat "$fixture/ft-mock/calls" 2>/dev/null || true); log: $(cat "$fixture/ft-loop.log"))"

printf 'workflow decoupling & human-eval visual review tests passed\n'
