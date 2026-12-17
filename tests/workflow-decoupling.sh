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
  assert_eq "simonjiao" "${MERGE_APPROVERS:-}" "image_roi_edit restricts MERGE_APPROVERS to owner"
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
  assert_eq "" "${MERGE_APPROVERS:-}" "airdb preserves default approver policy"
  assert_eq "0" "$E2E_INLINE_IMAGE_PREVIEWS" "airdb keeps inline images off"
  workflow_stage_enabled "release" || fail "airdb should enable release"
)

# custom 预设校验：缺失/空/非法 WORKFLOW_STAGES 必须报错，合法组合生效
(
  unset WORKFLOW_STAGES
  export WORKFLOW_PRESET="custom"
  SCRIPT_DIR="$repo_dir"
  GONGCAO_HOME="$fixture/home-custom1"
  source "$repo_dir/lib/workflow-config.sh"
  ! load_project_workflow_config "acme__custom" 2>/dev/null || fail "custom preset without WORKFLOW_STAGES must fail"
)
(
  export WORKFLOW_PRESET="custom" WORKFLOW_STAGES=" , "
  SCRIPT_DIR="$repo_dir"
  GONGCAO_HOME="$fixture/home-custom2"
  source "$repo_dir/lib/workflow-config.sh"
  ! load_project_workflow_config "acme__custom" 2>/dev/null || fail "custom preset with empty WORKFLOW_STAGES must fail"
)
(
  export WORKFLOW_PRESET="custom" WORKFLOW_STAGES="review,unknown-stage"
  SCRIPT_DIR="$repo_dir"
  GONGCAO_HOME="$fixture/home-custom3"
  source "$repo_dir/lib/workflow-config.sh"
  ! load_project_workflow_config "acme__custom" 2>/dev/null || fail "custom preset with invalid stage must fail"
)
(
  export WORKFLOW_PRESET="custom" WORKFLOW_STAGES=" review , final-gate "
  SCRIPT_DIR="$repo_dir"
  GONGCAO_HOME="$fixture/home-custom4"
  source "$repo_dir/lib/workflow-config.sh"
  load_project_workflow_config "acme__custom"
  assert_eq "review,final-gate" "$WORKFLOW_STAGES" "custom valid stages normalized"
  workflow_stage_enabled "review" || fail "review should be enabled"
  workflow_stage_enabled "final-gate" || fail "final-gate should be enabled"
  ! workflow_stage_enabled "dev" || fail "dev should be disabled"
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
(d / "notes.txt").write_text("non-image artifact\n")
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
html_content="$(cat "$html_file")"
assert_contains "$html_content" "compare-before-after.png" "visual-review.html should include compare image"
assert_not_contains "$html_content" "notes.txt" "visual-review.html should ignore non-image files"
# 验证 HTML 与 Markdown 两种展示均优先对比图/最终图（compare 在 raw 之前）
html_cmp_line="$(grep -n 'compare-before-after.png' "$html_file" | head -n 1 | cut -d: -f1)"
html_raw_line="$(grep -n '01_raw_input.png' "$html_file" | head -n 1 | cut -d: -f1)"
(( html_cmp_line < html_raw_line )) || fail "visual-review.html must order compare image before raw image"
md_cmp_line="$(printf '%s\n' "$e2e_comment" | grep -n 'compare-before-after.png' | head -n 1 | cut -d: -f1)"
md_final_line="$(printf '%s\n' "$e2e_comment" | grep -n 'final-output.png' | head -n 1 | cut -d: -f1)"
(( md_cmp_line < md_final_line )) || fail "Markdown preview must order compare image before final image"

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
    if [[ -f "$FG_MOCK_DIR/fail-issue-once" ]]; then
      rm -f "$FG_MOCK_DIR/fail-issue-once"
      printf 'FAIL:%s\n' "$*" >> "$FG_MOCK_DIR/calls"
      exit 1
    fi
    printf '%s\n' "$*" >> "$FG_MOCK_DIR/calls"
    ;;
  *)
    printf 'unexpected fg gh-state call: %s\n' "$*" >&2
    exit 99
    ;;
esac
EOF
chmod +x "$fixture/fg-wf/gh-state.sh"

# 阶段 4a: 未授权协作者（COLLABORATOR）放行当前 SHA、以及 Owner 放行旧 SHA -> 均必须忽略并停在 agy:ready-to-merge
printf 'e2e-passed' > "$fixture/fg-mock/pr-state"
jq -n --arg sha "${E2E_SHA:0:10}" '[
  {author:"random-user", author_association:"NONE", created_at:"2026-12-14T10:00:00Z", body:("/approve-merge " + $sha)},
  {author:"collab-bob", author_association:"COLLABORATOR", created_at:"2026-12-14T10:01:00Z", body:("/approve-merge " + $sha)},
  {author:"simonjiao", author_association:"OWNER", created_at:"2026-12-14T10:02:00Z", body:"/approve-merge 1111111111"}
]' > "$fixture/fg-mock/pr-comments.json"

run_fg_until() {
  local cond_cmd="$1" max_wait="${2:-25}" auto_merge="${3:-1}" poll_sec="${4:-1}"
  (
    export PATH="$fixture/fg-bin:$PATH"
    export FG_MOCK_DIR="$fixture/fg-mock" E2E_MOCK_DIR="$fixture/e2e-mock" E2E_SHA="$E2E_SHA"
    export REPO="simonjiao/image_roi_edit" REPO_DIR="$fixture/e2e-repo" GONGCAO_HOME="$fixture/fg-home"
    export TASK_BACKEND="github" FINAL_GATE_ENGINE="codex" INIT_LABELS="0" POLL_INTERVAL="$poll_sec"
    export AUTO_MERGE="$auto_merge" REQUIRE_CI_PASS="0" CREATE_FOLLOWUP_ISSUES="0" AUTO_QUEUE_NEXT_ISSUES="0"
    timeout "$max_wait" bash "$fixture/fg-wf/final-gate-loop.sh" >>"$fixture/fg-loop.log" 2>&1 &
    pid=$!
    for _ in $(seq 1 $((max_wait * 2))); do
      if [[ -n "$cond_cmd" ]] && eval "$cond_cmd"; then
        sleep 0.5
        break
      fi
      sleep 0.5
    done
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  )
}
run_fg_until_state() { run_fg_until '[[ "$(cat "'"$fixture"'/fg-mock/pr-state")" == "'"$1"'" ]]' "${2:-30}"; }

run_fg_until_state "ready-to-merge" 25
assert_eq "ready-to-merge" "$(cat "$fixture/fg-mock/pr-state")" "human-eval must pause at ready-to-merge without Owner approval (comment: $(cat "$fixture/fg-mock/final-comment.md" 2>/dev/null || true); log: $(tail -n 30 "$fixture/fg-loop.log" 2>/dev/null || true))"
! grep -q '^merge-pr ' "$fixture/fg-mock/calls" || fail "must not merge without Owner approval"
fg_comment="$(cat "$fixture/fg-mock/final-comment.md")"
assert_contains "$fg_comment" "/approve-merge ${E2E_SHA}" "final comment should instruct /approve-merge"
assert_contains "$fg_comment" "/request-changes ${E2E_SHA}" "final comment should instruct /request-changes"

# 验证未配置 MERGE_APPROVERS 的其他项目仍保留原有 COLLABORATOR 授权策略，
# 且配置 "@simonjiao" 与 "simonjiao" 在 final-gate 白名单判定中完全一致（含拒绝未授权 COLLABORATOR）
eval_fg_decision() {
  local allowlist="$1" comments_json="$2"
  JQ_BIN=jq MERGE_APPROVERS="$allowlist" bash -c '
    source "'"$repo_dir"'/lib/workflow-config.sh"
    eval "$(sed -n "/^extract_latest_owner_merge_decision()/,/^}/p" "'"$repo_dir"'/final-gate-loop.sh")"
    extract_latest_owner_merge_decision "$1" "$2" ""
  ' _ "$comments_json" "$E2E_SHA"
}
collab_comment="$(jq -cn --arg sha "${E2E_SHA:0:10}" '[{author:"collab-bob",author_association:"COLLABORATOR",created_at:"2026-12-14T10:01:00Z",body:("/approve-merge " + $sha)}]')"
owner_and_collab_comments="$(jq -cn --arg sha "${E2E_SHA:0:10}" '[
  {author:"collab-bob",author_association:"COLLABORATOR",created_at:"2026-12-14T10:01:00Z",body:("/approve-merge " + $sha)},
  {author:"simonjiao",author_association:"OWNER",created_at:"2026-12-14T10:02:00Z",body:("/approve-merge " + $sha)}
]')"
other_auth="$(eval_fg_decision "" "$collab_comment")"
assert_eq "approve" "$(jq -r '.action // ""' <<<"$other_auth")" "other projects without MERGE_APPROVERS keep COLLABORATOR policy"
for allowlist in "@simonjiao" "simonjiao" " @SimonJiao "; do
  assert_eq "" "$(jq -r '.action // ""' <<<"$(eval_fg_decision "$allowlist" "$collab_comment")")" "final-gate must reject unauthorized COLLABORATOR when MERGE_APPROVERS=$allowlist"
  fg_ok="$(eval_fg_decision "$allowlist" "$owner_and_collab_comments")"
  assert_eq "approve" "$(jq -r '.action // ""' <<<"$fg_ok")" "final-gate must accept authorized owner when MERGE_APPROVERS=$allowlist"
  assert_eq "simonjiao" "$(jq -r '.author // ""' <<<"$fg_ok")" "final-gate approver should match simonjiao when MERGE_APPROVERS=$allowlist"
done

# 阶段 4b: Owner 退回可靠交接：模拟关联 Issue 第一次更新失败 + 进程重启 -> 反馈可恢复、两端进入 changes-requested 且不重复派发
: > "$fixture/fg-mock/calls"
: > "$fixture/fg-mock/fail-issue-once"
jq -n --arg sha "${E2E_SHA:0:10}" '[{author:"simonjiao", author_association:"OWNER", created_at:"2026-12-14T10:05:00Z", body:("/request-changes " + $sha + " 右上角 ROI 边缘发灰，字号偏小")}]' > "$fixture/fg-mock/pr-comments.json"
fg_pr_dir="$fixture/fg-home/state/simonjiao__image_roi_edit/final-gate/pr-11"
# 第一次运行仅跑一轮（PR 切 changes-requested 成功，Issue 首次失败后立刻退出模拟进程重启）
run_fg_until '[[ -f "'"$fg_pr_dir"'/owner-reject-handoff.json" ]]' 12 1 60
assert_eq "changes-requested" "$(cat "$fixture/fg-mock/pr-state")" "PR #11 transitioned to changes-requested before Issue failure"
[[ -f "$fg_pr_dir/owner-reject-handoff.json" ]] || fail "pending owner-reject-handoff.json must be preserved on Issue failure"
[[ -f "$fg_pr_dir/awaiting_owner.json" ]] || fail "awaiting_owner.json must NOT be deleted before Issue update succeeds"
[[ ! -s "$fg_pr_dir/owner_rejections.txt" ]] || fail "owner_rejections.txt must NOT record dedup key before Issue update succeeds"
grep -Fxq 'FAIL:set-state issue 5 changes-requested' "$fixture/fg-mock/calls" || fail "first Issue update should have failed as simulated"

# 模拟进程重启后自动恢复：PR 已不在 ready-to-merge，但重启后能续传完成 Issue 更新且不重复派发 PR
run_fg_until '[[ ! -f "'"$fg_pr_dir"'/owner-reject-handoff.json" ]]' 12 1 1
[[ ! -f "$fg_pr_dir/owner-reject-handoff.json" ]] || fail "owner-reject-handoff.json should be cleaned after recovery"
[[ ! -f "$fg_pr_dir/awaiting_owner.json" ]] || fail "awaiting_owner.json should be cleaned after recovery"
[[ -s "$fg_pr_dir/owner_rejections.txt" ]] || fail "owner_rejections.txt should record dedup key after full handoff"
assert_eq "1" "$(grep -Fxc 'set-state pr 11 changes-requested' "$fixture/fg-mock/calls")" "PR must not be re-dispatched on restart"
assert_eq "1" "$(grep -Fxc 'set-state issue 5 changes-requested' "$fixture/fg-mock/calls")" "Issue must reach changes-requested exactly once"
grep -q 'owner-rejected' "$fixture/fg-home/state/simonjiao__image_roi_edit/activity.log" || fail "activity.log should record owner-rejected"

# 阶段 4b-2: AUTO_MERGE=0 手动合入去重：多次轮询同一 Owner /approve-merge 不得删除 checked_shas 或重跑终审
printf 'ready-to-merge' > "$fixture/fg-mock/pr-state"
printf '%s\n' "$E2E_SHA" > "$fg_pr_dir/checked_shas.txt"
: > "$fixture/fg-mock/calls"
jq -n --arg sha "${E2E_SHA:0:10}" '[
  {author:"simonjiao", author_association:"OWNER", created_at:"2026-12-14T10:15:00Z", body:("/approve-merge " + $sha)}
]' > "$fixture/fg-mock/pr-comments.json"
run_fg_until "" 4 0 1
assert_eq "ready-to-merge" "$(cat "$fixture/fg-mock/pr-state")" "AUTO_MERGE=0 must keep PR in ready-to-merge"
grep -Fxq "$E2E_SHA" "$fg_pr_dir/checked_shas.txt" || fail "AUTO_MERGE=0 must NOT erase checked_shas.txt on approval comment"
! grep -Fxq 'set-state pr 11 e2e-passed' "$fixture/fg-mock/calls" || fail "AUTO_MERGE=0 must NOT requeue PR for repeated final-gate"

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
# 5. init-project.sh 脚手架与 gongcao.sh 动态阶段编排
# ==============================================================================
mkdir -p "$fixture/scaffold/lib" "$fixture/scaffold/projects"
cp "$repo_dir/init-project.sh" "$repo_dir/gongcao.sh" "$repo_dir/pool-worker.sh" "$fixture/scaffold/"
cp "$repo_dir/lib/workflow-config.sh" "$fixture/scaffold/lib/"
cp -a "$repo_dir/projects/simonjiao__image_roi_edit" "$fixture/scaffold/projects/"

init_out="$(bash "$fixture/scaffold/init-project.sh" acme/demo-vision --preset human-eval --stack python)"
assert_contains "$init_out" "./gongcao.sh reload" "init-project should guide users to ./gongcao.sh reload"
assert_not_contains "$init_out" "start-""gongcao" "init-project must not mention legacy entry name"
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

write_fleet_json() {
  local path="$1" repo="$2"
  printf '{"max_online_projects":3,"global_max_agents":3,"projects":[{"repo":"%s","enabled":true}]}\n' "$repo" > "$path"
}

# 5a. human-eval (simonjiao/image_roi_edit): 5 窗口，不含 release
write_fleet_json "$fixture/fleet-he.json" "simonjiao/image_roi_edit"
TMUX_LOG="$fixture/tmux-human-eval.log" \
  PATH="$fixture/tmux-bin:$PATH" GONGCAO_HOME="$fixture/tmux-home" \
  FLEET_CONFIG="$fixture/fleet-he.json" \
  bash "$fixture/scaffold/gongcao.sh" start >"$fixture/start-he.out"
assert_contains "$(cat "$fixture/start-he.out")" "preset=human-eval" "start summary shows human-eval"
assert_contains "$(cat "$fixture/start-he.out")" "窗口列表 : dev | review | e2e | final-gate | monitor" "human-eval skips release window"
assert_not_contains "$(cat "$fixture/tmux-human-eval.log")" "release-loop.sh" "human-eval must not launch release-loop"

# 5b. pr-gate: 无 dev 阶段时无需 dev 登录目录检查（这里只准备 agy-review 目录），统一池仍启动 5 窗口
mkdir -p "$fixture/tmux-home-prgate/agy-review"
write_fleet_json "$fixture/fleet-pg.json" "acme/pr-only"
TMUX_LOG="$fixture/tmux-prgate.log" \
  PATH="$fixture/tmux-bin:$PATH" GONGCAO_HOME="$fixture/tmux-home-prgate" \
  FLEET_CONFIG="$fixture/fleet-pg.json" \
  WORKFLOW_PRESET="pr-gate" \
  bash "$fixture/scaffold/gongcao.sh" start >"$fixture/start-pg.out"
assert_contains "$(cat "$fixture/start-pg.out")" "stages=review,e2e,final-gate,monitor" "pr-gate project stages exclude dev and release"
assert_contains "$(cat "$fixture/start-pg.out")" "窗口列表 : dev | review | e2e | final-gate | monitor" "unified pool creates 5 fixed windows"

# 5c. custom: 未指定 WORKFLOW_STAGES 启动窗口前即报错；合法组合仅启动指定阶段
: > "$fixture/tmux-custom-err.log"
write_fleet_json "$fixture/fleet-custom-err.json" "acme/custom-err"
if (
  unset WORKFLOW_STAGES
  TMUX_LOG="$fixture/tmux-custom-err.log" \
    PATH="$fixture/tmux-bin:$PATH" GONGCAO_HOME="$fixture/tmux-home" \
    FLEET_CONFIG="$fixture/fleet-custom-err.json" \
    WORKFLOW_PRESET="custom" TASK_BACKEND="github" \
    bash "$fixture/scaffold/gongcao.sh" start >/dev/null 2>&1
); then
  fail "gongcao.sh with custom preset and unset WORKFLOW_STAGES must fail"
fi
[[ ! -s "$fixture/tmux-custom-err.log" ]] || fail "custom preset error must fail before launching any tmux window"

write_fleet_json "$fixture/fleet-custom-ok.json" "acme/custom-ok"
TMUX_LOG="$fixture/tmux-custom-ok.log" \
  PATH="$fixture/tmux-bin:$PATH" GONGCAO_HOME="$fixture/tmux-home" \
  FLEET_CONFIG="$fixture/fleet-custom-ok.json" \
  WORKFLOW_PRESET="custom" WORKFLOW_STAGES="review,final-gate" TASK_BACKEND="github" \
  bash "$fixture/scaffold/gongcao.sh" start >"$fixture/start-custom-ok.out"
assert_contains "$(cat "$fixture/start-custom-ok.out")" "stages=review,final-gate" "custom records specified stages"
assert_contains "$(cat "$fixture/tmux-custom-ok.log")" "pool-worker.sh" "custom launches unified pool workers"

# ==============================================================================
# 6. fast-track preset: Review 到 Final Gate 完整流转与禁 E2E 必验保留/阻塞路径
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
case "${FT_MOCK_MODE:-review-with-checks}" in
  review-with-checks)
    jq -n '{
      verdict: "approve",
      summary: "代码审查通过，但包含运行时必验项。",
      e2e_decision: "run_e2e",
      e2e_decision_reason: "涉及运行时主链路",
      e2e_reused_sha: "",
      e2e_checks: ["常规流程检查"],
      e2e_plan: [{id:"E1", scenario:"常规流程检查", capability_basis:"cli", entrypoint:"scripts/cli.py", preflight_hint:"python3", preserve_first_run:false}],
      requires_human_decision: false,
      requirements_coverage: [],
      blocking_issues: [],
      non_blocking_notes: []
    }' > "$out"
    ;;
  review-skip)
    jq -n '{
      verdict: "approve",
      summary: "轻量改动审查通过，交终审复核。",
      e2e_decision: "skip_not_needed",
      e2e_decision_reason: "单测已覆盖",
      e2e_reused_sha: "",
      e2e_checks: [],
      e2e_plan: [],
      requires_human_decision: false,
      requirements_coverage: [],
      blocking_issues: [],
      non_blocking_notes: []
    }' > "$out"
    ;;
  review-run-empty-checks)
    jq -n '{verdict:"approve", summary:"保守建议跑 E2E，但未列出具体必验场景。", e2e_decision:"run_e2e", e2e_decision_reason:"保守建议实测", e2e_reused_sha:"", e2e_checks:[], e2e_plan:[], requires_human_decision:false, requirements_coverage:[], blocking_issues:[], non_blocking_notes:[]}' > "$out"
    ;;
  final-merge)
    jq -n '{verdict:"merge", summary:"无必验项且代码与单测完备，准予合入。", pr_title:"Fast track change", pr_body:"Closes #9", issue_closing_note:"快速通道已合入。", merge_method:"merge", merge_method_reason:"保留合入记录", checklist:[{item:"单测与改动核对", status:"pass", note:"验证通过"}], blocking_issues:[], follow_up_issues:[], queue_next_issues:[], non_blocking_notes:[]}' > "$out"
    ;;
  final-require-e2e)
    jq -n '{
      verdict: "require_e2e",
      summary: "终审复核发现包含运行时行为变更，必须执行实测。",
      pr_title: "Fast track change",
      pr_body: "Closes #9",
      issue_closing_note: "",
      merge_method: "merge",
      merge_method_reason: "保留合入记录",
      checklist: [{item:"运行时改动核对", status:"fail", note:"需实测补验"}],
      blocking_issues: [{severity:"P1", description:"包含运行时改动需补验", location:"README.md"}],
      follow_up_issues: [],
      queue_next_issues: [],
      non_blocking_notes: []
    }' > "$out"
    ;;
esac
EOF
chmod +x "$fixture/ft-bin/codex"

cat > "$fixture/ft-wf/gh-state.sh" <<'EOF'
#!/usr/bin/bash
set -euo pipefail
cur_st="$(cat "$FT_MOCK_DIR/pr-state" 2>/dev/null || printf 'in-review')"
case "$*" in
  'list-prs open agy:in-review '*)
    if [[ "$cur_st" == "in-review" ]]; then
      jq -n --arg sha "$E2E_SHA" '[{
        number: 22, title: "Fast track change", body: "Closes #9",
        url: "https://github.com/acme/fast-lib/pull/22",
        headRefName: "feat/visual-fix", baseRefName: "main", headRefOid: $sha,
        labels: [{name: "agy:in-review"}]
      }]'
    else
      printf '[]\n'
    fi
    ;;
  'list-prs open agy:e2e-skipped '*)
    if [[ "$cur_st" == "e2e-skipped" ]]; then
      jq -n --arg sha "$E2E_SHA" '[{
        number: 22, title: "Fast track change", body: "Closes #9",
        url: "https://github.com/acme/fast-lib/pull/22",
        isDraft: true, headRefName: "feat/visual-fix", baseRefName: "main", headRefOid: $sha,
        mergeable: "MERGEABLE", mergeStateStatus: "CLEAN", statusCheckRollup: [],
        labels: [{name: "agy:e2e-skipped"}]
      }]'
    else
      printf '[]\n'
    fi
    ;;
  'list-prs open agy:e2e-passed '*|'list-prs open agy:ready-to-merge '*|'list-issues open '*)
    printf '[]\n'
    ;;
  'get-pr 22')
    jq -n --arg sha "$E2E_SHA" --arg lbl "agy:${cur_st}" '{number:22, state:"OPEN", headRefOid:$sha, labels:[{name:$lbl}]}'
    ;;
  'get-issue 9')
    printf '{"title":"快速通道测试","body":"验收条件：通过单测","state":"OPEN","labels":[]}\n'
    ;;
  'get-pr-comments '*|'get-issue-comments '*)
    printf '[]\n'
    ;;
  'get-comment pr 22 <!-- codex-review-comment -->')
    cat "$FT_MOCK_DIR/review-comment.md" 2>/dev/null || true
    ;;
  'get-comment pr 22 <!-- codex-final-gate-comment -->')
    cat "$FT_MOCK_DIR/final-comment.md" 2>/dev/null || true
    ;;
  'get-comment '*|'get-pr-diff '*)
    ;;
  'update-pr '*|'mark-pr-ready 22'|'merge-pr 22 '*)
    printf '%s\n' "$*" >> "$FT_MOCK_DIR/calls"
    ;;
  'comment pr 22 - <!-- codex-review-comment -->')
    cat > "$FT_MOCK_DIR/review-comment.md"
    ;;
  'comment pr 22 - <!-- codex-final-gate-comment -->')
    cat > "$FT_MOCK_DIR/final-comment.md"
    ;;
  'comment '*)
    cat >/dev/null
    ;;
  'set-state pr 22 '*)
    printf '%s' "$4" > "$FT_MOCK_DIR/pr-state"
    printf '%s\n' "$*" >> "$FT_MOCK_DIR/calls"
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

# 6a. fast-track 评审列出必验场景：必须保留 e2e_checks/e2e_plan 且转 blocked（不清空、不滞留 approved）
printf 'in-review' > "$fixture/ft-mock/pr-state"
: > "$fixture/ft-mock/calls"
(
  export PATH="$fixture/ft-bin:$PATH"
  export FT_MOCK_DIR="$fixture/ft-mock" FT_MOCK_MODE="review-with-checks" E2E_SHA="$E2E_SHA"
  export REPO="acme/fast-lib" REPO_DIR="$fixture/e2e-repo" GONGCAO_HOME="$fixture/ft-home"
  export TASK_BACKEND="github"
  export REVIEW_ENGINE="codex" INIT_LABELS="0" POLL_INTERVAL="1" WORKFLOW_PRESET="fast-track"
  timeout 25 bash "$fixture/ft-wf/review-loop.sh" >"$fixture/ft-loop-a.log" 2>&1 &
  pid=$!
  for _ in $(seq 1 40); do
    [[ "$(cat "$fixture/ft-mock/pr-state")" != "in-review" ]] && break
    sleep 0.5
  done
  sleep 0.5
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
)
assert_eq "blocked" "$(cat "$fixture/ft-mock/pr-state")" "fast-track review with required e2e_checks must route to blocked (not approved)"
! grep -Fxq 'set-state pr 22 approved' "$fixture/ft-mock/calls" || fail "fast-track must NEVER leave PR in unconsumed approved"
assert_contains "$(cat "$fixture/ft-mock/review-comment.md")" "常规流程检查" "fast-track review must preserve required e2e_checks/e2e_plan"

# 6b. fast-track 完整 Review -> Final Gate 流转：评审 skip_not_needed -> e2e-skipped -> 终审判定 require_e2e -> 明确阻塞（不滞留 approved）
rm -rf "$fixture/ft-home/state"
printf 'in-review' > "$fixture/ft-mock/pr-state"
: > "$fixture/ft-mock/calls"
(
  export PATH="$fixture/ft-bin:$PATH"
  export FT_MOCK_DIR="$fixture/ft-mock" FT_MOCK_MODE="review-skip" E2E_SHA="$E2E_SHA"
  export REPO="acme/fast-lib" REPO_DIR="$fixture/e2e-repo" GONGCAO_HOME="$fixture/ft-home"
  export TASK_BACKEND="github"
  export REVIEW_ENGINE="codex" INIT_LABELS="0" POLL_INTERVAL="1" WORKFLOW_PRESET="fast-track"
  timeout 25 bash "$fixture/ft-wf/review-loop.sh" >"$fixture/ft-loop-b1.log" 2>&1 &
  pid=$!
  for _ in $(seq 1 40); do
    [[ "$(cat "$fixture/ft-mock/pr-state")" == "e2e-skipped" ]] && break
    sleep 0.5
  done
  sleep 0.5
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
)
assert_eq "e2e-skipped" "$(cat "$fixture/ft-mock/pr-state")" "fast-track review skip_not_needed must route to e2e-skipped"

(
  export PATH="$fixture/ft-bin:$PATH"
  export FT_MOCK_DIR="$fixture/ft-mock" FT_MOCK_MODE="final-require-e2e" E2E_SHA="$E2E_SHA"
  export REPO="acme/fast-lib" REPO_DIR="$fixture/e2e-repo" GONGCAO_HOME="$fixture/ft-home"
  export TASK_BACKEND="github"
  export FINAL_GATE_ENGINE="codex" INIT_LABELS="0" POLL_INTERVAL="1" WORKFLOW_PRESET="fast-track"
  export AUTO_MERGE="1" REQUIRE_CI_PASS="0" CREATE_FOLLOWUP_ISSUES="0" AUTO_QUEUE_NEXT_ISSUES="0"
  timeout 25 bash "$fixture/ft-wf/final-gate-loop.sh" >"$fixture/ft-loop-b2.log" 2>&1 &
  pid=$!
  for _ in $(seq 1 40); do
    [[ "$(cat "$fixture/ft-mock/pr-state")" == "blocked" ]] && break
    sleep 0.5
  done
  sleep 0.5
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
)
assert_eq "blocked" "$(cat "$fixture/ft-mock/pr-state")" "fast-track final-gate require_e2e must route to blocked, not approved"
! grep -Fxq 'set-state pr 22 approved' "$fixture/ft-mock/calls" || fail "final-gate must NEVER strand PR in approved when e2e stage is disabled"
grep -Fxq 'set-state issue 9 blocked' "$fixture/ft-mock/calls" || fail "final-gate e2e-disabled block must also update linked issue"
assert_contains "$(cat "$fixture/ft-mock/final-comment.md")" "未启用独立" "final-gate block comment should explain disabled e2e stage"

# 6c. fast-track 下 run_e2e（含 ALLOW_SKIP_E2E=0）但无必验场景 -> 路由到 e2e-skipped 交 Final Gate，不转 blocked、不滞留 approved
run_ft_review() {
  local mode="$1" allow_skip="${2:-1}" log_file="$3"
  rm -rf "$fixture/ft-home/state" "$fixture/ft-mock/review-comment.md"
  printf 'in-review' > "$fixture/ft-mock/pr-state"; : > "$fixture/ft-mock/calls"
  (
    export PATH="$fixture/ft-bin:$PATH" FT_MOCK_DIR="$fixture/ft-mock" FT_MOCK_MODE="$mode" E2E_SHA="$E2E_SHA"
    export REPO="acme/fast-lib" REPO_DIR="$fixture/e2e-repo" GONGCAO_HOME="$fixture/ft-home" TASK_BACKEND="github"
    export REVIEW_ENGINE="codex" ALLOW_SKIP_E2E="$allow_skip" INIT_LABELS="0" POLL_INTERVAL="1" WORKFLOW_PRESET="fast-track"
    timeout 25 bash "$fixture/ft-wf/review-loop.sh" >"$log_file" 2>&1 &
    pid=$!
    for _ in $(seq 1 40); do [[ "$(cat "$fixture/ft-mock/pr-state")" != "in-review" ]] && break; sleep 0.5; done
    sleep 0.5; kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true
  )
}
rm -f "$fixture/ft-mock/final-comment.md"
run_ft_review "review-run-empty-checks" "1" "$fixture/ft-loop-c1.log"
assert_eq "e2e-skipped" "$(cat "$fixture/ft-mock/pr-state")" "fast-track conservative run_e2e with empty e2e_checks must route to e2e-skipped"
! grep -Fxq 'set-state pr 22 approved' "$fixture/ft-mock/calls" || fail "fast-track run_e2e with empty e2e_checks must not strand in approved"
assert_contains "$(cat "$fixture/ft-mock/review-comment.md")" '"e2e_decision":"skip_not_needed"' "fast-track e2e-skipped handoff must record skip_not_needed"
(
  export PATH="$fixture/ft-bin:$PATH" FT_MOCK_DIR="$fixture/ft-mock" FT_MOCK_MODE="final-merge" E2E_SHA="$E2E_SHA"
  export REPO="acme/fast-lib" REPO_DIR="$fixture/e2e-repo" GONGCAO_HOME="$fixture/ft-home" TASK_BACKEND="github"
  export FINAL_GATE_ENGINE="codex" INIT_LABELS="0" POLL_INTERVAL="1" WORKFLOW_PRESET="fast-track" AUTO_MERGE="1" REQUIRE_CI_PASS="0" CREATE_FOLLOWUP_ISSUES="0" AUTO_QUEUE_NEXT_ISSUES="0"
  timeout 25 bash "$fixture/ft-wf/final-gate-loop.sh" >"$fixture/ft-loop-c2.log" 2>&1 &
  pid=$!
  for _ in $(seq 1 40); do [[ "$(cat "$fixture/ft-mock/pr-state")" == "done" ]] && break; sleep 0.5; done
  sleep 0.5; kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true
)
assert_eq "done" "$(cat "$fixture/ft-mock/pr-state")" "Final Gate must accept fast-track e2e-skipped handoff and merge"
grep -q '^merge-pr 22 ' "$fixture/ft-mock/calls" || fail "Final Gate should merge PR #22 after e2e-skipped handoff"

rm -f "$fixture/ft-mock/final-comment.md"
run_ft_review "review-skip" "0" "$fixture/ft-loop-c3.log"
assert_eq "e2e-skipped" "$(cat "$fixture/ft-mock/pr-state")" "fast-track ALLOW_SKIP_E2E=0 with empty e2e_checks must route to e2e-skipped"

# 6d. fast-track 下终审标记 final_gate_requires_e2e=1 时，即便 e2e_checks 为空仍必须转 blocked
printf '<!-- codex-final-gate-require-e2e:%s -->\n' "$E2E_SHA" > "$fixture/ft-mock/final-comment.md"
run_ft_review "review-run-empty-checks" "1" "$fixture/ft-loop-d.log"
assert_eq "blocked" "$(cat "$fixture/ft-mock/pr-state")" "fast-track review with final_gate_requires_e2e=1 must still route to blocked"
! grep -Fxq 'set-state pr 22 approved' "$fixture/ft-mock/calls" || fail "fast-track final_gate_requires_e2e=1 must never strand in approved"

# ==============================================================================
# 7. projects/simonjiao__image_roi_edit/hooks/dev-gate.sh: CLI 自检如实拦截与报告
# ==============================================================================
dg_wt="$fixture/dev-gate-wt"
mkdir -p "$dg_wt/tests" "$dg_wt/scripts"
cat > "$dg_wt/tests/test_smoke.py" <<'EOF'
import unittest
class SmokeTest(unittest.TestCase):
    def test_ok(self):
        self.assertEqual(1 + 1, 2)
EOF
dg_summary="$fixture/dg-summary.md"
dg_report="$fixture/dg-report.json"

# 7a. CLI 入口缺失 -> 必须拦截失败，且不得输出 PASS 摘要
if WT_DIR="$dg_wt" GATE_SUMMARY_FILE="$dg_summary" GATE_REPORT_FILE="$dg_report" \
   bash "$repo_dir/projects/simonjiao__image_roi_edit/hooks/dev-gate.sh" >/dev/null 2>&1; then
  fail "dev-gate.sh must fail when scripts/roi_image_edit_cli.py is missing"
fi
[[ ! -f "$dg_summary" ]] || fail "dev-gate.sh must NOT write PASS summary when CLI entry is missing"

# 7b. CLI --help 失败 -> 必须拦截失败
printf 'import sys; sys.exit(2)\n' > "$dg_wt/scripts/roi_image_edit_cli.py"
if WT_DIR="$dg_wt" GATE_SUMMARY_FILE="$dg_summary" GATE_REPORT_FILE="$dg_report" \
   bash "$repo_dir/projects/simonjiao__image_roi_edit/hooks/dev-gate.sh" >/dev/null 2>&1; then
  fail "dev-gate.sh must fail when CLI --help exits non-zero"
fi
[[ ! -f "$dg_summary" ]] || fail "dev-gate.sh must NOT write PASS summary when CLI --help fails"

# 7c. CLI --help 与单测均成功 -> 通过并如实记录 PASS
printf 'import sys; print("usage: roi_image_edit_cli"); sys.exit(0)\n' > "$dg_wt/scripts/roi_image_edit_cli.py"
WT_DIR="$dg_wt" HEAD_SHA="$E2E_SHA" ISSUE_NUM="1" GATE_SUMMARY_FILE="$dg_summary" GATE_REPORT_FILE="$dg_report" \
  bash "$repo_dir/projects/simonjiao__image_roi_edit/hooks/dev-gate.sh" >/dev/null
assert_contains "$(cat "$dg_summary")" 'CLI 入口自检: `scripts/roi_image_edit_cli.py --help` -> **PASS**' "dev-gate summary should record PASS after real check"
assert_eq "passed" "$(jq -r '.cli_check' "$dg_report")" "dev-gate report should record cli_check=passed"

# ==============================================================================
# 11. tests/lib/clean-env.sh 宿主机环境与 bashrc 污染隔离回归
# ==============================================================================
(
  export WORKFLOW_PRESET=full-delivery WORKFLOW_STAGES=dev REPO=x/y REPO_SLUG=simonjiao__gongcao \
    GONGCAO_HOME=/nonexistent TASK_BACKEND=local DEV_GATE_MODE=hook DEV_WORKER_ID=1 \
    RELEASE_BUILD_CMD=false BASH_ENV=/etc/bash.bashrc TMUX=/tmp/fake,1,0 TMUX_PANE=%9 TMUX_TMPDIR=/tmp/fake-tmux \
    LC_ALL=C LANG=C
  source "$repo_dir/tests/lib/clean-env.sh"
  for _v in WORKFLOW_PRESET WORKFLOW_STAGES REPO REPO_SLUG GONGCAO_HOME TASK_BACKEND \
    DEV_GATE_MODE DEV_WORKER_ID RELEASE_BUILD_CMD BASH_ENV TMUX TMUX_PANE TMUX_TMPDIR LC_ALL; do
    [[ -z "${!_v+x}" ]] || fail "clean-env.sh must unset ${_v}"
  done
  assert_eq "C.UTF-8" "${LANG:-}" "clean-env.sh must pin LANG=C.UTF-8"
  bash -euo pipefail -c 'true' || fail "child bash -euo pipefail must not fail on BASH_ENV/PS1"
)

printf 'workflow decoupling & human-eval visual review tests passed\n'
