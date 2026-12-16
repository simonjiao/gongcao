#!/usr/bin/bash
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/lib/clean-env.sh"

repo_dir="$(cd -- "${BASH_SOURCE[0]%/*}/.." && pwd)"
fixture="$(mktemp -d)"
trap 'rm -rf -- "$fixture"' EXIT
mkdir -p "$fixture/workflow/lib" "$fixture/repo/qa/ci" "$fixture/repo/docs/acceptance/release" "$fixture/repo/scripts"
cp "$repo_dir"/{cleanup-merged,release-loop}.sh "$fixture/workflow/"
cp "$repo_dir/lib"/{release-handoff,workflow-config}.sh "$fixture/workflow/lib/"
source "$repo_dir/lib/release-handoff.sh"

export STATE_ROOT="$fixture/state" REPO_DIR="$fixture/repo" REPO=example/fixture GONGCAO_HOME="$fixture/home" TEST_DIR="$fixture"
cat > "$fixture/workflow/gh-state.sh" <<'EOF'
#!/usr/bin/bash
set -euo pipefail
case "$*" in
  'list-prs merged '*)
    cat "$TEST_DIR/merged.json"
    ;;
  'set-state '*)
    printf '%s\n' "$*" >> "$TEST_DIR/calls"
    ;;
  'get-issue 66')
    printf '%s\n' '{"state":"OPEN"}'
    ;;
  'comment issue '*)
    cat >> "$TEST_DIR/comments"
    ;;
  *) exit 99 ;;
esac
EOF
chmod +x "$fixture/workflow/gh-state.sh"
cat > "$REPO_DIR/qa/ci/run.sh" <<'EOF'
#!/usr/bin/bash
set -euo pipefail
[[ "$1" == "--sha" && "$3" == "--output" && "$(git rev-parse HEAD)" == "$2" ]]
mkdir "$4"
jq -n --arg sha "$2" '{candidate_sha:$sha,version:"0.7.12",tag:"v0.7.12",build_source:"local-container",packages:{archive:"digest"},tests:{spi:2},guide:{sha256:"digest"}}' > "$4/candidate.json"
printf '%s\n' build >> "$TEST_DIR/calls"
EOF
cat > "$REPO_DIR/scripts/release-readiness.py" <<'EOF'
from hashlib import sha256
from pathlib import Path
import json
import sys

mode, report_path, ci_path = sys.argv[1:]
raw = (Path(ci_path) / "candidate.json").read_bytes()
report = json.loads(Path(report_path).read_text())
assert mode == "verify-ci"
assert report["candidate_sha"] == json.loads(raw)["candidate_sha"]
assert report["manifest_sha256"] == sha256(raw).hexdigest()
assert report["decision"] == "NO-GO"
EOF
printf '%s\n' '{"decision":"NO-GO","guide":{"status":"NOT_RUN"},"scenarios":{"V01":{"status":"BLOCKED"}}}' \
  > "$REPO_DIR/docs/acceptance/release/report-template.json"
git -C "$REPO_DIR" init -q -b main
git -C "$REPO_DIR" add -A
git -C "$REPO_DIR" -c user.name=Test -c user.email=test@example.invalid commit -qm first
pr_sha="$(git -C "$REPO_DIR" rev-parse HEAD)"
git -C "$REPO_DIR" -c user.name=Test -c user.email=test@example.invalid commit --allow-empty -qm merge
merge_sha="$(git -C "$REPO_DIR" rev-parse HEAD)"
jq -n --arg head "$pr_sha" --arg merge "$merge_sha" --arg body "$(release_pr_reference 66)" '
  [{number:7, body:$body, headRefName:"chore/release", baseRefName:"main",
    headRefOid:$head, mergeCommit:{oid:$merge}, labels:[{name:"agy:done"}]}]
  + [{number:8, body:"Closes #67", headRefName:"fix/test", labels:[{name:"agy:in-review"}]}]
' > "$fixture/merged.json"

# Merged issue with a retained Lite instance. A failed destroy must keep its checkout for retry.
export DEV_LITE_ROOT="$fixture/lite-state"
wt="$STATE_ROOT/worktrees/issue-67"
git -C "$REPO_DIR" worktree add -q --detach "$wt" HEAD
mkdir -p "$DEV_LITE_ROOT/instances/gongcao-dev-67"
jq -n --arg wt "$wt" '{worktree:$wt,phase:"STOPPED"}' > "$DEV_LITE_ROOT/instances/gongcao-dev-67/state.json"
cat > "$wt/qa/dev-lite.sh" <<'EOF'
#!/usr/bin/bash
set -eu
[[ "$DEV_LITE_ID" == gongcao-dev-67 && "$1" == destroy ]]
[[ ! -e "$TEST_DIR/fail-destroy" ]]
echo lite-destroy >> "$TEST_DIR/calls"
EOF
chmod +x "$wt/qa/dev-lite.sh"
touch "$fixture/fail-destroy"
bash "$fixture/workflow/cleanup-merged.sh" --once
[[ -d "$wt" ]]
rm "$fixture/fail-destroy"
bash "$fixture/workflow/cleanup-merged.sh" --once
[[ ! -d "$wt" ]]
grep -Fxq lite-destroy "$fixture/calls"
dir="$STATE_ROOT/releases/issue-66/$merge_sha"
jq -e --arg sha "$merge_sha" '.issue == 66 and .pr == 7 and .sha == $sha' "$dir/handoff.json" >/dev/null
grep -Fxq 'set-state issue 66 release-pending' "$fixture/calls"
grep -Fxq 'set-state issue 67 done' "$fixture/calls"
grep -Fq "[cleanup] PR #7 (Issue #66) release-handoff -> agy:release-pending (${merge_sha:0:12})" "$STATE_ROOT/activity.log"
if grep -Fxq 'set-state issue 66 done' "$fixture/calls"; then
  printf '%s\n' 'FAIL 发布 Issue 被封版合入收口' >&2
  exit 1
fi

bash "$fixture/workflow/release-loop.sh" --once
jq -e --arg sha "$merge_sha" '
  .candidate_sha == $sha and .decision == "NO-GO" and .guide.status == "NOT_RUN" and .scenarios.V01.status == "BLOCKED"
' "$dir/acceptance.json" >/dev/null
grep -Fq "$merge_sha" "$fixture/comments"
grep -Fq "[release] PR #7 (Issue #66) -> building (${merge_sha:0:12})" "$STATE_ROOT/activity.log"
grep -Fq "[release] PR #7 (Issue #66) -> candidate-ready (agy:release-pending," "$STATE_ROOT/activity.log"
bash "$fixture/workflow/cleanup-merged.sh" --once
bash "$fixture/workflow/release-loop.sh" --once
[[ "$(grep -Fxc build "$fixture/calls")" == "1" ]]
[[ "$(grep -Fc "[release] PR #7 (Issue #66) -> candidate-ready" "$STATE_ROOT/activity.log")" == "1" ]]

cat > "$fixture/acceptance" <<'EOF'
#!/usr/bin/bash
set -euo pipefail
[[ -f "$1" && -f "$2/candidate.json" && -f "$3/handoff.json" ]]
[[ "$ISSUE_NUM" == "66" && "$PR_NUM" == "7" ]]
printf '%s\n' acceptance >> "$TEST_DIR/calls"
printf '%s\n' '### Owner GO 审阅摘要（fixture）' > "$3/acceptance-summary.md"
EOF
chmod +x "$fixture/acceptance"
RELEASE_ACCEPTANCE_RUNNER="$fixture/acceptance" bash "$fixture/workflow/release-loop.sh" --once
RELEASE_ACCEPTANCE_RUNNER="$fixture/acceptance" bash "$fixture/workflow/release-loop.sh" --once
[[ "$(grep -Fxc acceptance "$fixture/calls")" == "1" ]]
[[ "$(grep -Fc "[release] PR #7 (Issue #66) -> acceptance-running" "$STATE_ROOT/activity.log")" == "1" ]]
[[ "$(grep -Fc "[release] PR #7 (Issue #66) -> acceptance-done" "$STATE_ROOT/activity.log")" == "1" ]]
[[ "$(grep -Fc "[release] PR #7 (Issue #66) -> candidate-ready" "$STATE_ROOT/activity.log")" == "1" ]]
grep -Fq '### Owner GO 审阅摘要（fixture）' "$fixture/comments"

# 自动发现 ~/.gongcao/e2e/<repo_slug>.release-acceptance.sh 且失败时切 blocked 并写 activity.log
mkdir -p "$GONGCAO_HOME/e2e"
cat > "$GONGCAO_HOME/e2e/example__fixture.release-acceptance.sh" <<'EOF'
#!/usr/bin/bash
set -euo pipefail
printf '%s\n' 'mock zapto RDP disconnected' > "$3/blocked.txt"
exit 1
EOF
chmod +x "$GONGCAO_HOME/e2e/example__fixture.release-acceptance.sh"
git -C "$REPO_DIR" -c user.name=Test -c user.email=test@example.invalid commit --allow-empty -qm auto-runner
auto_sha="$(git -C "$REPO_DIR" rev-parse HEAD)"
DRY_RUN=0 MKDIR_BIN=mkdir JQ_BIN=jq queue_release_handoff 69 10 "$auto_sha" main
bash "$fixture/workflow/release-loop.sh" --once
bash "$fixture/workflow/release-loop.sh" --once
grep -Fxq 'set-state issue 69 blocked' "$fixture/calls"
[[ "$(grep -Fc "[release] PR #10 (Issue #69) -> acceptance-error (agy:blocked," "$STATE_ROOT/activity.log")" == "1" ]]
rm -f "$GONGCAO_HOME/e2e/example__fixture.release-acceptance.sh"

# 容器 CI 失败时也应写入 blocked 事件到 activity.log 且幂等不重复
cat > "$REPO_DIR/qa/ci/run.sh" <<'EOF'
#!/usr/bin/bash
exit 1
EOF
git -C "$REPO_DIR" add qa/ci/run.sh
git -C "$REPO_DIR" -c user.name=Test -c user.email=test@example.invalid commit -qm break-ci
fail_sha="$(git -C "$REPO_DIR" rev-parse HEAD)"
DRY_RUN=0 MKDIR_BIN=mkdir JQ_BIN=jq queue_release_handoff 68 9 "$fail_sha" main
bash "$fixture/workflow/release-loop.sh" --once
bash "$fixture/workflow/release-loop.sh" --once
grep -Fxq 'set-state issue 68 blocked' "$fixture/calls"
[[ "$(grep -Fc "[release] PR #9 (Issue #68) -> blocked (agy:blocked," "$STATE_ROOT/activity.log")" == "1" ]]

# 自定义 RELEASE_BUILD_CMD 输出契约校验：空输出、部分输出、SHA 不匹配不得宣布成功，有效构建才宣布 candidate-ready
commit_custom_case() {
  local msg="$1"
  git -C "$REPO_DIR" -c user.name=Test -c user.email=test@example.invalid commit --allow-empty -qm "$msg"
  git -C "$REPO_DIR" rev-parse HEAD
}

# 1) 空输出（RELEASE_BUILD_CMD=true）
empty_sha="$(commit_custom_case custom-empty)"
DRY_RUN=0 MKDIR_BIN=mkdir JQ_BIN=jq queue_release_handoff 71 11 "$empty_sha" main
RELEASE_BUILD_CMD="true" bash "$fixture/workflow/release-loop.sh" --once
RELEASE_BUILD_CMD="true" bash "$fixture/workflow/release-loop.sh" --once
empty_dir="$STATE_ROOT/releases/issue-71/$empty_sha"
[[ -s "$empty_dir/blocked.txt" && ! -f "$empty_dir/announced" ]]
grep -Fxq 'set-state issue 71 blocked' "$fixture/calls"
! grep -Fq "[release] PR #11 (Issue #71) -> candidate-ready" "$STATE_ROOT/activity.log"
[[ "$(grep -Fc "[release] PR #11 (Issue #71) -> blocked (agy:blocked," "$STATE_ROOT/activity.log")" == "1" ]]

# 2) 部分输出：a) 有 candidate.json 与产物但缺 acceptance.json；b) 声明的产物文件缺失
partial_sha="$(commit_custom_case custom-partial-report)"
DRY_RUN=0 MKDIR_BIN=mkdir JQ_BIN=jq queue_release_handoff 72 12 "$partial_sha" main
RELEASE_BUILD_CMD='mkdir -p "$OUTPUT_DIR/dist"; printf "bin" > "$OUTPUT_DIR/dist/app.tgz"; jq -n --arg sha "$HEAD_SHA" '\''{candidate_sha:$sha, artifacts:["dist/app.tgz"]}'\'' > "$OUTPUT_DIR/candidate.json"' \
  bash "$fixture/workflow/release-loop.sh" --once
partial_dir="$STATE_ROOT/releases/issue-72/$partial_sha"
[[ -s "$partial_dir/blocked.txt" && ! -f "$partial_dir/announced" ]]
grep -Fxq 'set-state issue 72 blocked' "$fixture/calls"
! grep -Fq "[release] PR #12 (Issue #72) -> candidate-ready" "$STATE_ROOT/activity.log"

missing_art_sha="$(commit_custom_case custom-missing-artifact)"
DRY_RUN=0 MKDIR_BIN=mkdir JQ_BIN=jq queue_release_handoff 73 13 "$missing_art_sha" main
RELEASE_BUILD_CMD='jq -n --arg sha "$HEAD_SHA" '\''{candidate_sha:$sha, artifacts:["dist/missing.tgz"]}'\'' > "$OUTPUT_DIR/candidate.json"; jq -n --arg sha "$HEAD_SHA" '\''{candidate_sha:$sha, decision:"NO-GO"}'\'' > "$REPORT_FILE"' \
  bash "$fixture/workflow/release-loop.sh" --once
missing_art_dir="$STATE_ROOT/releases/issue-73/$missing_art_sha"
[[ -s "$missing_art_dir/blocked.txt" && ! -f "$missing_art_dir/announced" ]]
grep -Fxq 'set-state issue 73 blocked' "$fixture/calls"
! grep -Fq "[release] PR #13 (Issue #73) -> candidate-ready" "$STATE_ROOT/activity.log"

# 3) SHA 不匹配
bad_sha="$(commit_custom_case custom-sha-mismatch)"
DRY_RUN=0 MKDIR_BIN=mkdir JQ_BIN=jq queue_release_handoff 74 14 "$bad_sha" main
RELEASE_BUILD_CMD='mkdir -p "$OUTPUT_DIR/dist"; printf "bin" > "$OUTPUT_DIR/dist/app.tgz"; jq -n '\''{candidate_sha:"0000000000000000000000000000000000000000", artifacts:["dist/app.tgz"]}'\'' > "$OUTPUT_DIR/candidate.json"; jq -n --arg sha "$HEAD_SHA" '\''{candidate_sha:$sha, decision:"NO-GO"}'\'' > "$REPORT_FILE"' \
  bash "$fixture/workflow/release-loop.sh" --once
bad_dir="$STATE_ROOT/releases/issue-74/$bad_sha"
[[ -s "$bad_dir/blocked.txt" && ! -f "$bad_dir/announced" ]]
grep -Fxq 'set-state issue 74 blocked' "$fixture/calls"
! grep -Fq "[release] PR #14 (Issue #74) -> candidate-ready" "$STATE_ROOT/activity.log"

# 4) 有效构建：完整产物 + 匹配 candidate.json + 匹配 acceptance.json -> 宣布 candidate-ready 并写 announced
valid_sha="$(commit_custom_case custom-valid)"
DRY_RUN=0 MKDIR_BIN=mkdir JQ_BIN=jq queue_release_handoff 75 15 "$valid_sha" main
RELEASE_BUILD_CMD='mkdir -p "$OUTPUT_DIR/dist"; printf "release-binary" > "$OUTPUT_DIR/dist/app.tgz"; art_sha="$(sha256sum "$OUTPUT_DIR/dist/app.tgz" | awk '\''{print $1}'\'')"; jq -n --arg sha "$HEAD_SHA" --arg h "$art_sha" '\''{candidate_sha:$sha, artifacts:[{path:"dist/app.tgz", sha256:$h}]}'\'' > "$OUTPUT_DIR/candidate.json"; m_sha="$(sha256sum "$OUTPUT_DIR/candidate.json" | awk '\''{print $1}'\'')"; jq -n --arg sha "$HEAD_SHA" --arg mh "$m_sha" '\''{candidate_sha:$sha, manifest_sha256:$mh, decision:"NO-GO"}'\'' > "$REPORT_FILE"' \
  bash "$fixture/workflow/release-loop.sh" --once
valid_dir="$STATE_ROOT/releases/issue-75/$valid_sha"
[[ ! -e "$valid_dir/blocked.txt" && -f "$valid_dir/announced" ]]
! grep -Fxq 'set-state issue 75 blocked' "$fixture/calls"
grep -Fq "[release] PR #15 (Issue #75) -> candidate-ready (agy:release-pending," "$STATE_ROOT/activity.log"

# 确认新增 [release]/[cleanup] 日志行与 eval-metrics.jq 解析兼容
jq -Rs -L "$repo_dir/lib" '
  include "eval-metrics";
  split("\n") | map(rtrimstr("\r") | select(length > 0) | parse_activity_line) | length >= 5
' "$STATE_ROOT/activity.log" | grep -Fxq 'true'
printf '%s\n' 'release handoff tests passed'
