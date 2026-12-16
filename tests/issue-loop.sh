#!/usr/bin/bash
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/lib/clean-env.sh"

repo_dir="$(cd -- "${BASH_SOURCE[0]%/*}/.." && pwd)"
fixture="$(mktemp -d)"
trap 'rm -rf -- "$fixture"' EXIT
mkdir -p "$fixture/bin" "$fixture/workflow/lib" "$fixture/home/codex" "$fixture/home/agy"
cp "$repo_dir"/*.sh "$fixture/workflow/"
cp "$repo_dir"/*.jq "$fixture/workflow/"
cp "$repo_dir"/lib/*.sh "$fixture/workflow/lib/"

fail() {
  printf 'FAIL %s\n' "$*" >&2
  exit 1
}

# 准备测试仓库与远端 bare origin
git init -q -b main "$fixture/repo"
git -C "$fixture/repo" config user.name Test
git -C "$fixture/repo" config user.email test@example.invalid
printf 'base\n' > "$fixture/repo/app.txt"
git -C "$fixture/repo" add app.txt
git -C "$fixture/repo" commit -qm initial
git clone -q --bare "$fixture/repo" "$fixture/origin"
git -C "$fixture/repo" remote add origin "$fixture/origin"
git -C "$fixture/repo" fetch -q origin

export MOCK_DIR="$fixture"
export REPO_DIR="$fixture/repo"
export REPO=example/issue-fixture
export GONGCAO_HOME="$fixture/home"
export TASK_BACKEND=github
export INIT_LABELS=0
export POLL_INTERVAL=1
export PATH="$fixture/bin:$PATH"

cat > "$fixture/workflow/gh-state.sh" <<'EOF'
#!/usr/bin/bash
set -euo pipefail
case "$*" in
  'list-issues '*'agy:changes-requested'*)
    if [[ -f "$MOCK_DIR/changes-issues.json" ]]; then
      cat "$MOCK_DIR/changes-issues.json"
    else
      printf '[]\n'
    fi
    ;;
  'get-comment issue '*'codex-review-comment'*)
    [[ -f "$MOCK_DIR/review-comment.md" ]] && cat "$MOCK_DIR/review-comment.md" || true
    ;;
  'get-comment issue '*'codex-e2e-comment'*)
    [[ -f "$MOCK_DIR/e2e-comment.md" ]] && cat "$MOCK_DIR/e2e-comment.md" || true
    ;;
  'get-comment issue '*)
    ;;
  'list-issues '*'ready-for-agent'*)
    if [[ -f "$MOCK_DIR/ready-issues.json" ]]; then
      cat "$MOCK_DIR/ready-issues.json"
    else
      printf '[]\n'
    fi
    ;;
  'list-issues '*)
    cat "$MOCK_DIR/issues.json"
    ;;
  'list-prs '*)
    if [[ -f "$MOCK_DIR/inflight-prs.json" ]]; then
      cat "$MOCK_DIR/inflight-prs.json"
    else
      printf '[]\n'
    fi
    ;;
  'set-state issue '*)
    printf '%s\n' "$*" >> "$MOCK_DIR/calls"
    ;;
  'comment issue '*)
    cat >/dev/null
    ;;
  'count-linked-prs '*) echo 0 ;;
  'find-pr '*)
    ;;
  'ensure-pr '*)
    printf '%s\n' "$*" >> "$MOCK_DIR/calls"
    printf 'https://example.invalid/pull/99\n'
    ;;
  *)
    printf 'Unexpected gh-state call: %s\n' "$*" >&2
    exit 98
    ;;
esac
EOF

cat > "$fixture/bin/gh" <<'EOF'
#!/usr/bin/bash
case "$1" in
  --version) printf 'gh version 2.60.0-mock\n' ;;
  auth) exit 0 ;;
  *) exit 0 ;;
esac
EOF

cat > "$fixture/bin/codex" <<'EOF'
#!/usr/bin/bash
set -euo pipefail
if [[ "${1:-}" == "--version" ]]; then
  printf 'codex-cli 0.172.0-mock\n'
  exit 0
fi
printf '%s\n' "$*" >> "$MOCK_DIR/codex-args.log"
printf '%s\n' "${TMPDIR:-}" >> "$MOCK_DIR/codex-tmpdir.log"
if [[ -z "${TMPDIR:-}" || ! -d "${TMPDIR:-}" ]]; then
  printf 'Missing writable TMPDIR=%q\n' "${TMPDIR:-}" >&2
  exit 96
fi
out_file=""
while (( $# > 0 )); do
  if [[ "$1" == "-o" ]]; then
    out_file="$2"
    shift 2
  else
    shift
  fi
done
count=0
[[ -f "$MOCK_DIR/codex-count" ]] && count="$(<"$MOCK_DIR/codex-count")"
count=$((count + 1))
printf '%s\n' "$count" > "$MOCK_DIR/codex-count"
cat > "$MOCK_DIR/prompt-${count}.txt"
printf '{"type":"thread.started","thread_id":"thread-abc-123"}\n'

mode="$(<"$MOCK_DIR/codex-mode")"
case "$mode" in
  acceptance|repair-budget)
    if [[ "${MOCK_ADVANCE_MAIN:-0}" == 1 ]]; then
      adv_wt="$MOCK_DIR/advance-main-wt"
      git clone -q "$MOCK_DIR/origin" "$adv_wt"
      git -C "$adv_wt" config user.name test
      git -C "$adv_wt" config user.email test@example.invalid
      printf 'concurrent\n' >> "$adv_wt/app.txt"
      git -C "$adv_wt" commit -qm 'concurrent main commit' app.txt
      git -C "$adv_wt" push -q origin main
      rm -rf -- "$adv_wt"
      git -C "$MOCK_DIR/repo" fetch -q origin main
    fi
    if [[ "$mode" == acceptance ]]; then
      if [[ "${MOCK_MULTILINE_SCENARIO:-0}" == 1 ]]; then
        printf '%s\n' '[{"id":"E1","scenario":"line1\nline2","entrypoint":"app.txt","capability_basis":"existing reader","preflight_hint":"record exists","action":"load record","expected":"matches fixture"}]' > "$TMPDIR/acceptance-plan.json"
      else
        printf '%s\n' '[{"id":"E1","scenario":"validate record","entrypoint":"app.txt","capability_basis":"existing reader","preflight_hint":"record exists","action":"load record","expected":"matches fixture"}]' > "$TMPDIR/acceptance-plan.json"
      fi
    else
      echo '{"production":12,"tests":8,"qa":0,"reason":"repair record lookup"}' > "$TMPDIR/repair-budget.json"
    fi
    echo '{"status":"completed","summary":"plan ready","blocked_reason":"","commit_message":"","branch_name":""}' > "$out_file"
    ;;
  complete)
    if [[ "$REPO" == simonjiao/airdb && "${MOCK_NO_CASES:-0}" != 1 ]]; then
      printf '%s\n' "import test from 'node:test'; test('changed API returns expected value', () => {});" > "$TMPDIR/dev-lite.test.mjs"
      if [[ -n "${MOCK_SUREFIRE_SELECTORS:-}" ]]; then
        printf '%b\n' "$MOCK_SUREFIRE_SELECTORS" > "$TMPDIR/dev-lite-surefire.txt"
      fi
    fi
    printf 'change-%s\n' "$count" >> app.txt
    printf '{"status":"completed","summary":"已完成开发","blocked_reason":"","commit_message":"feat: mock change","branch_name":"feat/mock-codex"}\n' > "$out_file"
    ;;
  schema-retry)
    if (( count == 1 )); then
      printf 'schema-fix\n' >> app.txt
      printf '{"status":"completed","summary":"","blocked_reason":"","commit_message":"","branch_name":""}\n' > "$out_file"
    else
      printf '{"status":"completed","summary":"修正输出后完成","blocked_reason":"","commit_message":"feat: schema retry","branch_name":"feat/schema-retry"}\n' > "$out_file"
    fi
    ;;
  blocked)
    printf '{"status":"blocked","summary":"","blocked_reason":"缺少需求澄清","commit_message":"","branch_name":""}\n' > "$out_file"
    ;;
  timeout-then-ok)
    if (( count == 1 )); then
      printf 'partial-work\n' >> app.txt
      exit 124
    else
      printf '{"status":"completed","summary":"超时续接完成","blocked_reason":"","commit_message":"feat: timeout resume","branch_name":"feat/timeout-resume"}\n' > "$out_file"
    fi
    ;;
  quota-worded)
    printf 'Rate limit reached. Please try again in 10 minutes.\n' >&2
    exit 1
    ;;
  evidence-retry)
    if (( count == 1 )); then
      printf 'rework-part1\n' >> app.txt
      printf '{"status":"completed","summary":"已修一项","blocked_reason":"","commit_message":"fix: partial","branch_name":"feat/rework-evidence","blocker_resolutions":[{"id":"blocker-a","precondition_covered":"输入 false 态","test_or_check":"pytest test_a","result":"passed"}]}\n' > "$out_file"
    else
      printf 'rework-part2\n' >> app.txt
      printf '%s\n' '{"type":"item.completed","item":{"type":"command_execution","command":"run-baseline","exit_code":1,"aggregated_output":"test_a: expected true got false"}}' \
        '{"type":"item.completed","item":{"type":"command_execution","command":"run-candidate","exit_code":0,"aggregated_output":"test_a: switch enabled passed"}}'
      printf '{"status":"completed","summary":"已补齐全部阻塞证据","blocked_reason":"","commit_message":"fix: full evidence","branch_name":"feat/rework-evidence","blocker_resolutions":[{"id":"blocker-a","precondition_covered":"输入 false 态","test_or_check":"pytest test_a","result":"passed","regression":{"base":"00000000000000000000000000000000000000ab","test_id":"test_a","assertion":"switch enabled","old_exit":1,"old_output":"expected true got false","candidate_exit":0,"candidate_output":"switch enabled passed"}},{"id":"blocker-b","precondition_covered":"异常退出恢复原值","test_or_check":"pytest test_b","result":"passed"}]}\n' > "$out_file"
    fi
    ;;
  test-size-retry)
    if (( count == 1 )); then
      mkdir -p frontend/src qa
      seq 1 80 | sed 's/^/test_line_/' > frontend/src/foo.test.ts
      seq 1 10 | sed 's/^/runtime_line_/' > qa/browser-runtime.cjs
      printf '{"status":"completed","summary":"已实现并补测","blocked_reason":"","commit_message":"feat: with tests","branch_name":"feat/test-size-gate","blocker_resolutions":[],"verification_matrix":[],"size_justification":""}\n' > "$out_file"
    else
      printf '{"status":"completed","summary":"已补齐四列表与规模说明","blocked_reason":"","commit_message":"feat: with tests and matrix","branch_name":"feat/test-size-gate","blocker_resolutions":[],"verification_matrix":[{"target":"验证断链状态清理","existing_entry":"frontend/src/foo.test.ts 仅有成功路径","gap":"缺少 401 竞态清理断言","action":"EXTEND","rationale":"少了会漏检会话过期后旧引用残留"}],"size_justification":"401 竞态与多分支清理需 80 行隔离单测；browser-runtime 仅补 10 行归属校验。"}\n' > "$out_file"
    fi
    ;;
  e2e-guard-retry)
    if (( count == 1 )); then
      mkdir -p qa
      printf 'def check_focus():\n    return True\n' > qa/catalog_driver.py
      printf '{"status":"completed","summary":"已修 QA 驱动","blocked_reason":"","commit_message":"fix(qa): narrow focus check","branch_name":"fix/qa-focus-guard","blocker_resolutions":[],"verification_matrix":[{"target":"验证仅双窗切换阶段核对前台","existing_entry":"qa/catalog_driver.py 原先在登录前校验","gap":"登录前校验阻断清理故障模式","action":"EXTEND","rationale":"少了会导致 before-create 在登录前失败"}],"size_justification":"","e2e_regression_guard":""}\n' > "$out_file"
    else
      printf '{"status":"completed","summary":"已修 QA 驱动并确认清理模式不受影响","blocked_reason":"","commit_message":"fix(qa): narrow focus check","branch_name":"fix/qa-focus-guard","blocker_resolutions":[],"verification_matrix":[{"target":"验证仅双窗切换阶段核对前台","existing_entry":"qa/catalog_driver.py 原先在登录前校验","gap":"登录前校验阻断清理故障模式","action":"EXTEND","rationale":"少了会导致 before-create 在登录前失败"}],"size_justification":"","e2e_regression_guard":"前台校验仅作用于双窗复焦步骤，before-create 与 leave-private-input 清理模式不触发登录前前台拦截，已通过 python3 -m py_compile 与单测验证。"}\n' > "$out_file"
    fi
    ;;
  e2e-return-retry)
    if (( count == 1 )); then
      printf 'e2e-fix-1\n' >> app.txt
      printf '{"status":"completed","summary":"补了脚本但忘交证据","blocked_reason":"","commit_message":"fix: qa preflight","branch_name":"feat/e2e-return-check","blocker_resolutions":[],"verification_matrix":[],"size_justification":""}\n' > "$out_file"
    else
      printf 'e2e-fix-2\n' >> app.txt
      printf '{"status":"completed","summary":"已补齐 E2E 退回项关闭证据","blocked_reason":"","commit_message":"fix: qa preflight","branch_name":"feat/e2e-return-check","blocker_resolutions":[{"id":"e1-preflight-gap","precondition_covered":"enable_audit_plugin=false 态","test_or_check":"pytest qa/test_environment.py","result":"passed"}],"verification_matrix":[],"size_justification":""}\n' > "$out_file"
    fi
    ;;
  prod-shrink-pass)
    if (( count == 1 )); then
      mkdir -p src
      seq 1 250 | sed 's/^/prod_line_/' > src/parallel_worker.py
      printf '{"status":"completed","summary":"初版新建模块完成","blocked_reason":"","commit_message":"feat: initial parallel impl","branch_name":"feat/prod-shrink-pass","blocker_resolutions":[],"verification_matrix":[],"size_justification":"初版直接新建了独立模块。","e2e_regression_guard":""}\n' > "$out_file"
    else
      seq 1 120 | sed 's/^/reused_line_/' > src/parallel_worker.py
      printf '{"status":"completed","summary":"已复用既有模块并精简重复逻辑","blocked_reason":"","commit_message":"feat: reuse existing helper","branch_name":"feat/prod-shrink-pass","blocker_resolutions":[],"verification_matrix":[],"size_justification":"","e2e_regression_guard":""}\n' > "$out_file"
    fi
    ;;
  resolve-conflict)
    for f in *.txt; do
      [[ -f "$f" ]] || continue
      if grep -qE '^(<<<<<<< |=======$|>>>>>>> )' "$f"; then
        grep -vE '^(<<<<<<< |=======$|>>>>>>> )' "$f" > "${f}.resolved"
        mv "${f}.resolved" "$f"
      fi
    done
    printf '{"status":"completed","summary":"已按双边语义完整解决全部冲突标记并验证通过","blocked_reason":"","commit_message":"fix: resolve remote branch conflict","branch_name":"feat/resolve-conflict"}\n' > "$out_file"
    ;;
  push-race-clean)
    printf 'local-race-change\n' > local-race.txt
    if [[ -f "$MOCK_DIR/race-hook.sh" ]]; then
      bash "$MOCK_DIR/race-hook.sh" "$count"
    fi
    printf '{"status":"completed","summary":"完成本地开发（期间远端有并发推送）","blocked_reason":"","commit_message":"feat: local race work","branch_name":"feat/push-race"}\n' > "$out_file"
    ;;
  push-race-conflict)
    printf 'local-version-%s\n' "$count" > race-conflict.txt
    if [[ -f "$MOCK_DIR/race-hook.sh" ]]; then
      bash "$MOCK_DIR/race-hook.sh" "$count"
    fi
    printf '{"status":"completed","summary":"完成本地修改（期间远端修改同一文件）","blocked_reason":"","commit_message":"feat: local conflict work","branch_name":"feat/push-conflict"}\n' > "$out_file"
    ;;
  concurrent-pair)
    wt_base="$(basename "$PWD")"
    printf '%s\n' "$$" > "$MOCK_DIR/started-${wt_base}"
    _wait=0
    while (( _wait < 40 )); do
      if [[ -f "$MOCK_DIR/started-issue-35" && -f "$MOCK_DIR/started-issue-36" ]]; then
        printf 'OVERLAP_CONFIRMED\n' > "$MOCK_DIR/concurrent-overlap"
        break
      fi
      /usr/bin/sleep 0.1
      _wait=$((_wait + 1))
    done
    printf 'done-%s\n' "$wt_base" > "work-${wt_base}.txt"
    b_tag="alpha"
    [[ "$wt_base" == "issue-36" ]] && b_tag="beta"
    printf '{"status":"completed","summary":"并发完成 %s","blocked_reason":"","commit_message":"feat: concurrent %s","branch_name":"feat/concurrent-%s"}\n' \
      "$wt_base" "$wt_base" "$b_tag" > "$out_file"
    ;;
  qa-soft-self-check)
    mkdir -p qa
    if (( count == 1 )); then
      seq 1 180 | sed 's/^/qa_line_/' > qa/perf_driver.py
      printf '{"status":"completed","summary":"初版 QA 基准脚本完成","blocked_reason":"","commit_message":"test(qa): initial benchmark","branch_name":"perf/qa-soft-check","blocker_resolutions":[],"verification_matrix":[{"target":"长历史基准采样","existing_entry":"qa/perf_driver.py 为新入口","gap":"缺采样脚本","action":"NEW","rationale":"真实测量所需"}],"size_justification":"初版包含完整采样与清理逻辑。","e2e_regression_guard":""}\n' > "$out_file"
    else
      seq 1 170 | sed 's/^/qa_trimmed_/' > qa/perf_driver.py
      printf '{"status":"completed","summary":"自查去重后保留必要采样逻辑（170行）","blocked_reason":"","commit_message":"test(qa): trimmed benchmark","branch_name":"perf/qa-soft-check","blocker_resolutions":[],"verification_matrix":[{"target":"长历史基准采样","existing_entry":"qa/perf_driver.py 为新入口","gap":"缺采样脚本","action":"NEW","rationale":"真实测量所需"}],"size_justification":"已去除 10 行重复样板，剩余 170 行为必需采样与清理门禁。","e2e_regression_guard":""}\n' > "$out_file"
    fi
    ;;
  test-size-review|test-size-self-blocked|mixed-size-blocked)
    mkdir -p tests
    if [[ "$mode" == "mixed-size-blocked" ]]; then
      seq 1 20 > oversized.py
    fi
    if (( count == 1 )); then
      seq 1 200 | sed 's/^/test_case_/' > tests/oversized.test.ts
      if [[ "$mode" == "test-size-self-blocked" ]]; then
        mkdir -p qa
        seq 1 20 > qa/check.py
        printf '{"status":"blocked","summary":"","blocked_reason":"内部测试超限","commit_message":"","branch_name":""}\n' > "$out_file"
        exit 0
      fi
      printf '{"status":"completed","summary":"初版测试完成","blocked_reason":"","commit_message":"test: oversized","branch_name":"","blocker_resolutions":[],"verification_matrix":[{"target":"功能覆盖","existing_entry":"tests/oversized.test.ts","gap":"缺边界测试","action":"NEW","rationale":"覆盖边界"}],"size_justification":"写了 200 行测试。","e2e_regression_guard":""}\n' > "$out_file"
    else
      seq 1 198 | sed 's/^/test_case_/' > tests/oversized.test.ts
      printf '{"status":"completed","summary":"象征性减了2行","blocked_reason":"","commit_message":"test: still oversized","branch_name":"","blocker_resolutions":[],"verification_matrix":[{"target":"功能覆盖","existing_entry":"tests/oversized.test.ts","gap":"缺边界测试","action":"NEW","rationale":"覆盖边界"}],"size_justification":"仍然保留 198 行测试。","e2e_regression_guard":""}\n' > "$out_file"
    fi
    ;;
  evidence-and-hard-size)
    mkdir -p tests
    if (( count == 1 )); then
      seq 1 200 | sed 's/^/test_case_/' > tests/oversized.test.ts
      printf '{"status":"completed","summary":"初版修完但漏交阻塞证据且超硬上限","blocked_reason":"","commit_message":"fix: missing evidence and oversized","branch_name":"feat/merged-polish","blocker_resolutions":[],"verification_matrix":[{"target":"边界覆盖","existing_entry":"tests/oversized.test.ts","gap":"缺边界","action":"NEW","rationale":"覆盖边界"}],"size_justification":"写了 200 行测试。","e2e_regression_guard":""}\n' > "$out_file"
    else
      seq 1 198 | sed 's/^/test_case_/' > tests/oversized.test.ts
      printf '{"status":"completed","summary":"一次续接同时补齐证据并说明保留测试依据","blocked_reason":"","commit_message":"fix: evidence and size note","branch_name":"feat/merged-polish","blocker_resolutions":[{"id":"fix-core-check","precondition_covered":"覆盖核心边界","test_or_check":"vitest oversized","result":"passed"}],"verification_matrix":[{"target":"边界覆盖","existing_entry":"tests/oversized.test.ts","gap":"缺边界","action":"NEW","rationale":"覆盖边界"}],"size_justification":"合并重试后保留 198 行必要回归测试。","e2e_regression_guard":""}\n' > "$out_file"
    fi
    ;;
  skip-hard-size-valid)
    mkdir -p tests
    seq 1 200 | sed 's/^/test_case_/' > tests/oversized.test.ts
    printf '{"status":"completed","summary":"按 Owner 预算豁免与评审要求补齐回归断言","blocked_reason":"","commit_message":"test: waived budget regression","branch_name":"feat/skip-hard-size","blocker_resolutions":[],"verification_matrix":[{"target":"回归覆盖","existing_entry":"tests/oversized.test.ts","gap":"缺豁免回归","action":"EXTEND","rationale":"覆盖评审关闭条件"}],"size_justification":"SKIP_BUDGET_SHRINK: Owner 已在 Issue 正文豁免预算，本轮仅新增评审指定的必需回归断言。\\ntests/oversized.test.ts 已复用既有夹具，无法继续删减。","e2e_regression_guard":""}\n' > "$out_file"
    ;;
  skip-hard-size-trivial)
    mkdir -p tests
    if (( count == 1 )); then
      seq 1 200 | sed 's/^/test_case_/' > tests/oversized.test.ts
      printf '{"status":"completed","summary":"尝试敷衍跳过预算检查","blocked_reason":"","commit_message":"test: trivial skip","branch_name":"feat/trivial-skip","blocker_resolutions":[],"verification_matrix":[{"target":"回归覆盖","existing_entry":"tests/oversized.test.ts","gap":"缺边界","action":"NEW","rationale":"覆盖边界"}],"size_justification":"SKIP_BUDGET_SHRINK: ok","e2e_regression_guard":""}\n' > "$out_file"
    else
      seq 1 198 | sed 's/^/test_case_/' > tests/oversized.test.ts
      printf '{"status":"completed","summary":"被拦下后执行二次精简","blocked_reason":"","commit_message":"test: retried after trivial skip","branch_name":"feat/trivial-skip","blocker_resolutions":[],"verification_matrix":[{"target":"回归覆盖","existing_entry":"tests/oversized.test.ts","gap":"缺边界","action":"NEW","rationale":"覆盖边界"}],"size_justification":"重审后仍保留 198 行必要测试。","e2e_regression_guard":""}\n' > "$out_file"
    fi
    ;;
  *)
    printf 'Unknown mode: %s\n' "$mode" >&2
    exit 99
    ;;
esac
EOF

cat > "$fixture/bin/agy" <<'EOF'
#!/usr/bin/bash
set -euo pipefail
if [[ "${1:-}" == "--version" ]]; then
  printf '1.5.18-mock\n'
  exit 0
fi
printf '%s\n' "agy-invoked" >> "$MOCK_DIR/calls"
printf '{"conversation_id":"conv-agy-1"}\n'
exit 1
EOF

cat > "$fixture/bin/sleep" <<'EOF'
#!/usr/bin/bash
set -euo pipefail
if [[ "${1:-}" == "--version" ]]; then
  printf 'sleep 9.4-mock\n'
  exit 0
fi
count_file="${MOCK_SLEEP_FILE:-$MOCK_DIR/sleep-count}"
count=0
[[ -f "$count_file" ]] && count="$(<"$count_file")"
count=$((count + 1))
printf '%s\n' "$count" > "$count_file"
if (( count >= MOCK_SLEEPS )); then exit 91; fi
EOF

chmod +x "$fixture/workflow/gh-state.sh" "$fixture/bin/"*

run_dev_loop() {
  local engine="$1" sleeps="${2:-1}" rc=0
  shift 2 || true
  printf '0\n' > "$fixture/sleep-count"
  MOCK_SLEEPS="$sleeps" "$@" timeout 20s bash "$fixture/workflow/${engine}-issue-loop.sh" > "$fixture/loop.log" 2>&1 || rc=$?
  [[ "$rc" == "91" ]] || { cat "$fixture/loop.log" >&2; fail "$engine exit $rc"; }
}

set_issue() {
  local num="$1" title="$2" body="$3"
  jq -n --argjson n "$num" --arg t "$title" --arg b "$body" \
    '[{number:$n, title:$t, body:$b, url:("https://example.invalid/issues/" + ($n|tostring)), state:"OPEN", labels:[{name:"agy:todo"}]}]' \
    > "$fixture/issues.json"
}

assert_calls() {
  local expected="$1" call="$2" actual
  actual="$(grep -Fxc -- "$call" "$fixture/calls" || true)"
  [[ "$actual" == "$expected" ]] || { [[ -f "$fixture/loop.log" ]] && cat "$fixture/loop.log" >&2; fail "$call 执行 $actual 次，预期 $expected 次"; }
}

state_dir="$GONGCAO_HOME/state/example__issue-fixture"

# 无改动交接与失败后同一 Issue 的预算规划、开发流转
set_issue 575 "验收现有行为" $'<!-- acceptance-only -->\n生产代码：0 行\n内部测试：0 行\n长期 QA 预算：0 行'
echo acceptance > "$fixture/codex-mode"
run_dev_loop codex 1
assert_calls 1 'set-state issue 575 ready-for-e2e'
a_dir="$state_dir/e2e/issue-575"
jq -e --arg sha "$(git -C "$fixture/repo" rev-parse main)" '
  .sha == $sha
  and .plan[0].id == "E1"
  and (.issue_body_sha | type == "string" and length == 16)
  and (.worktree_branch | startswith("_gongcao-wip/"))
' "$a_dir/acceptance.json" >/dev/null || fail 'acceptance.json 缺少基线/正文指纹或工作树分支信息'
jq '{plan:.,report:{summary:"fixture failure"}}' "$a_dir/acceptance.json" > "$a_dir/repair.json"
cp "$fixture/issues.json" "$fixture/changes-issues.json"
echo repair-budget > "$fixture/codex-mode"
run_dev_loop codex 1
assert_calls 1 'set-state issue 575 changes-requested'
grep -q '生产代码：12 行' "$a_dir/repair-budget.txt"
jq -e '.production == 12 and (.budget_sig | length > 0) and (.text | contains("生产代码：12 行"))' "$a_dir/repair-budget.json" >/dev/null || fail 'repair-budget.json 原子记录无效'
# 无关正文编辑不应回退原预算（含原正文本身有非零 QA 预算的场景）；不可解析新预算必须显式阻塞
orig_qa_body=$'复现说明 v1\n生产代码：0 行\n内部测试：0 行\n长期 QA 预算：30 行'
unrelated_edit_body=$'复现说明 v2（补充背景，未改预算）\n生产代码：0 行\n内部测试：0 行\n长期 QA 预算：30 行'
broken_budget_body=$'复现说明 v2\n生产代码：待定\n内部测试：0 行\n长期 QA 预算：30 行'
raised_budget_body=$'复现说明 v2\n生产代码：200 行\n内部测试：0 行\n长期 QA 预算：30 行'
(
  source "$fixture/workflow/lib/diff-metrics.sh"
  tmp_bdir="$fixture/budget-check"
  mkdir -p "$tmp_bdir"
  echo '{}' > "$tmp_bdir/repair.json"
  sig="$(issue_budget_signature "$orig_qa_body")"
  jq -n --arg text $'生产代码：12 行\n内部测试：8 行\n长期 QA 预算：0 行' --arg sig "$sig" '{text:$text,budget_sig:$sig}' > "$tmp_bdir/repair-budget.json"
  eff_same="$(resolve_effective_budget_body jq "$tmp_bdir" "$unrelated_edit_body")"
  grep -Fq '生产代码：12 行' <<<"$eff_same" || fail '无关正文编辑错误切回原预算'
  eff_broken="$(resolve_effective_budget_body jq "$tmp_bdir" "$broken_budget_body")"
  [[ "$eff_broken" == "$broken_budget_body" ]] || fail '不可解析新预算不应回退旧修复预算'
  [[ -n "$(issue_budget_error "$eff_broken" "$(parse_issue_prod_budget "$eff_broken" missing)" "$(parse_issue_test_budget "$eff_broken" missing)" "$(parse_issue_qa_budget "$eff_broken" missing)")" ]] || fail '不可解析新预算未触发阻塞报错'
  eff_raised="$(resolve_effective_budget_body jq "$tmp_bdir" "$raised_budget_body")"
  [[ "$eff_raised" == "$raised_budget_body" ]] || fail '预算字段更新后未切换为新正文预算'
)
# 端到端验证：修改 575 预算为不可解析值时 Dev 显式 blocked，不回退 repair-budget.json
set_issue 575 "验收现有行为" $'<!-- acceptance-only -->\n生产代码：TBD\n内部测试：0 行\n长期 QA 预算：0 行'
cp "$fixture/issues.json" "$fixture/changes-issues.json"
echo complete > "$fixture/codex-mode"
run_dev_loop codex 1
assert_calls 1 'set-state issue 575 blocked'
# 恢复为无关正文编辑（预算声明未变）-> 继续沿用 repair-budget.json 并进入 in-review
set_issue 575 "验收现有行为" $'<!-- acceptance-only -->\n补充无关说明\n生产代码：0 行\n内部测试：0 行\n长期 QA 预算：0 行'
cp "$fixture/issues.json" "$fixture/changes-issues.json"
echo complete > "$fixture/codex-mode"
run_dev_loop codex 1
assert_calls 1 'set-state issue 575 in-review'
rm "$fixture/changes-issues.json"
# 纯验收规划期间主干并发前进不应误判 blocked；多行 scenario 应被拒绝
base_before_576="$(git -C "$fixture/repo" rev-parse origin/main)"
set_issue 576 "并发主干前移下验收" $'<!-- acceptance-only -->\n生产代码：0 行\n内部测试：0 行\n长期 QA 预算：0 行'
echo acceptance > "$fixture/codex-mode"
run_dev_loop codex 1 env MOCK_ADVANCE_MAIN=1
assert_calls 1 'set-state issue 576 ready-for-e2e'
jq -e --arg sha "$base_before_576" '.sha == $sha' "$state_dir/e2e/issue-576/acceptance.json" >/dev/null || fail '并发主干前移后 acceptance.json SHA 不匹配'
git -C "$fixture/repo" merge -q --ff-only origin/main
set_issue 577 "拒绝多行场景名" $'<!-- acceptance-only -->\n生产代码：0 行\n内部测试：0 行\n长期 QA 预算：0 行'
echo acceptance > "$fixture/codex-mode"
run_dev_loop codex 1 env MOCK_MULTILINE_SCENARIO=1
assert_calls 1 'set-state issue 577 blocked'
[[ ! -e "$state_dir/e2e/issue-577/acceptance.json" ]] || fail '多行 scenario 不应生成 acceptance.json'
: > "$fixture/calls"
: > "$fixture/codex-args.log"
# 1. check-deps.sh --engine codex 在没有 agy 时应通过
mkdir -p "$fixture/bin-no-agy"
for f in "$fixture/bin/"*; do
  [[ "$(basename "$f")" == "agy" ]] && continue
  ln -sf "$f" "$fixture/bin-no-agy/$(basename "$f")"
done
PATH="$fixture/bin-no-agy:/usr/bin:/bin" bash "$fixture/workflow/check-deps.sh" --engine codex > "$fixture/deps.log" 2>&1 \
  || { cat "$fixture/deps.log" >&2; fail 'check-deps.sh --engine codex 在缺少 agy 时失败'; }

# 2. 正常 completed 流程 + CODEX_REASONING_EFFORT="" 不传非法 -c 参数 + 独立非 Git TMPDIR 注入与清理
printf 'complete' > "$fixture/codex-mode"
printf '0\n' > "$fixture/codex-count"
: > "$fixture/codex-tmpdir.log"
set_issue 10 "测试正常开发" "完整需求描述-10；生产参考 2000 行"
run_dev_loop codex 1 env CODEX_REASONING_EFFORT=""
assert_calls 1 'set-state issue 10 in-review'
if grep -Fq 'model_reasoning_effort' "$fixture/codex-args.log"; then
  fail 'CODEX_REASONING_EFFORT 为空时仍传入了 model_reasoning_effort'
fi
used_tmpdir="$(head -n 1 "$fixture/codex-tmpdir.log")"
[[ "$used_tmpdir" == "$state_dir/tmp/dev-issue-10-"* ]] || fail "codex-dev 未使用独立 TMPDIR: $used_tmpdir"
grep -Fq -- "--add-dir $used_tmpdir" "$fixture/codex-args.log" || fail 'codex-dev 未通过 --add-dir 开放独立 TMPDIR'
[[ ! -e "$used_tmpdir" ]] || fail "codex-dev 结束后未清理临时目录: $used_tmpdir"
grep -Fq '不沉淀一次性验收脚本' "$fixture/prompt-1.txt" || fail 'codex-dev 提示词缺少禁止沉淀一次性验收脚本约束'
grep -Fq '不做 QA 自身故障注入与复杂容错状态机' "$fixture/prompt-1.txt" || fail 'codex-dev 提示词缺少禁止 QA 故障注入探针约束'
grep -Fq '不派生 QA 自身单元测试' "$fixture/prompt-1.txt" || fail 'codex-dev 提示词缺少禁止派生 QA 自身单测约束'

# 3. Codex JSON Schema 偶发不合规 -> 自动续接原会话修正一次并成功
printf 'schema-retry' > "$fixture/codex-mode"
printf '0\n' > "$fixture/codex-count"
: > "$fixture/codex-args.log"
set_issue 11 "测试 Schema 自动重试" "完整需求描述-11；生产参考 2000 行"
run_dev_loop codex 2
assert_calls 1 'set-state issue 11 in-review'
[[ "$(<"$fixture/codex-count")" == "2" ]] || fail 'Schema 重试次数不符合预期'
grep -Fq 'resume thread-abc-123' "$fixture/codex-args.log" || fail 'Schema 重试未续接原会话'

# 4. Codex 返回 status=blocked -> 标为 blocked 且不创建 PR
printf 'blocked' > "$fixture/codex-mode"
printf '0\n' > "$fixture/codex-count"
set_issue 12 "测试主动阻塞" "完整需求描述-12；生产参考 2000 行"
run_dev_loop codex 1
assert_calls 1 'set-state issue 12 blocked'
if grep -Fq 'ensure-pr 12 ' "$fixture/calls"; then
  fail 'blocked 状态不应创建 PR'
fi

# 5. 超时重试 -> 续接原会话并使用精简提示词（不重复粘贴原 Issue 正文）
printf 'timeout-then-ok' > "$fixture/codex-mode"
printf '0\n' > "$fixture/codex-count"
set_issue 13 "测试超时续接" "UNIQUE_ISSUE_BODY_MARKER_13；生产参考 2000 行"
run_dev_loop codex 2
assert_calls 1 'set-state issue 13 in-review'
grep -Fq 'UNIQUE_ISSUE_BODY_MARKER_13' "$fixture/prompt-1.txt" || fail '首轮提示词缺少 Issue 正文'
if grep -Fq 'UNIQUE_ISSUE_BODY_MARKER_13' "$fixture/prompt-2.txt"; then
  fail '超时续接原会话时不应重复粘贴整段原始 prompt'
fi

# 6. Codex 英文时长限流（try again in 10 minutes）-> 写入 codex 独立冷却文件且不阻塞 agy
printf 'quota-worded' > "$fixture/codex-mode"
printf '0\n' > "$fixture/codex-count"
set_issue 14 "测试按引擎隔离冷却" "完整需求描述-14；生产参考 2000 行"
run_dev_loop codex 1
assert_calls 1 'set-state issue 14 todo'
[[ -s "$state_dir/quota_reset_until.codex" ]] || fail '未写入按引擎隔离的 quota_reset_until.codex'
[[ ! -f "$state_dir/quota_reset_until" ]] || fail '不应继续写入共享的 quota_reset_until'
# agy 应不受 quota_reset_until.codex 影响，能够立即认领并调用 agy
run_dev_loop agy 1
assert_calls 1 agy-invoked

# 7. 验证 parse_reset_wait_seconds 对多种格式解析正确
bash -euo pipefail -c '
  GREP_BIN="$(command -v grep)"
  DATE_BIN="$(command -v date)"
  eval "$(sed -n "/^parse_reset_wait_seconds()/,/^}/p" "'"$fixture"'/workflow/lib/issue-loop.sh")"
  f="'"$fixture"'/rate.log"
  printf "resets in 1h2m3s\n" > "$f"
  [[ "$(parse_reset_wait_seconds "$f")" == "3723" ]]
  printf "Please try again in 2 hours 15 minutes.\n" > "$f"
  [[ "$(parse_reset_wait_seconds "$f")" == "8100" ]]
  printf "Please try again in 1.5 seconds.\n" > "$f"
  [[ "$(parse_reset_wait_seconds "$f")" == "2" ]]
  printf "{\"retry_after\": 90}\n" > "$f"
  [[ "$(parse_reset_wait_seconds "$f")" == "90" ]]
  future_iso="$(date -u -d "+180 seconds" "+%Y-%m-%dT%H:%M:%SZ")"
  printf "Usage limit resets at %s\n" "$future_iso" > "$f"
  got="$(parse_reset_wait_seconds "$f")"
  (( got >= 170 && got <= 190 ))
'

# 8. 锁互斥：持有 issue-loop.lock 时第二个实例立即退出
(
  flock -x 9
  if MOCK_SLEEPS=1 timeout 10s bash "$fixture/workflow/codex-issue-loop.sh" > "$fixture/lock.log" 2>&1; then
    fail '持有锁时第二个开发循环不应启动成功'
  fi
  grep -Fq '已有开发循环运行' "$fixture/lock.log" || fail '锁互斥报错信息不符合预期'
) 9>"$state_dir/issue-loop.lock"

# 9. P0-1: 复用已有开发 worktree 与远端同名分支对账（干净落后快进 / 脏树保护 / 分叉保护）
rm -f "$state_dir/quota_reset_until.codex"
git clone -q "$fixture/origin" "$fixture/peer"
git -C "$fixture/peer" config user.name Peer
git -C "$fixture/peer" config user.email peer@example.invalid

# 9a. 干净落后远端 2 个提交 -> 自动 ff-only 快进后继续开发
git -C "$fixture/peer" checkout -q -b feat/sync-ff main
printf 'r0\n' > "$fixture/peer/sync.txt"
git -C "$fixture/peer" add sync.txt && git -C "$fixture/peer" commit -qm 'remote-0'
git -C "$fixture/peer" push -q origin feat/sync-ff
git -C "$fixture/repo" fetch -q origin
git -C "$fixture/repo" worktree add -q -b feat/sync-ff "$state_dir/worktrees/issue-15" origin/feat/sync-ff
mkdir -p "$state_dir/sessions/issue-15"
printf 'feat/sync-ff\n' > "$state_dir/sessions/issue-15/branch_name"
printf 'r1\n' >> "$fixture/peer/sync.txt" && git -C "$fixture/peer" commit -qam 'remote-1'
printf 'r2\n' >> "$fixture/peer/sync.txt" && git -C "$fixture/peer" commit -qam 'remote-2'
git -C "$fixture/peer" push -q origin feat/sync-ff
expected_ff_parent="$(git -C "$fixture/peer" rev-parse HEAD)"

printf 'complete' > "$fixture/codex-mode"
printf '0\n' > "$fixture/codex-count"
set_issue 15 "测试干净落后快进" "需求-15；生产参考 2000 行"
run_dev_loop codex 1
assert_calls 1 'set-state issue 15 in-review'
git -C "$state_dir/worktrees/issue-15" merge-base --is-ancestor "$expected_ff_parent" HEAD \
  || fail '干净落后的开发 worktree 未快进到远端最新提交'

# 9b. REMOTE_CONFLICT_STRATEGY=block 时，落后远端且工作区存在脏改动 -> 保留脏改动不覆盖，不调用 Codex，直接转 blocked
git -C "$fixture/peer" checkout -q -b feat/sync-dirty main
printf 'd0\n' > "$fixture/peer/dirty.txt"
git -C "$fixture/peer" add dirty.txt && git -C "$fixture/peer" commit -qm 'dirty-base'
git -C "$fixture/peer" push -q origin feat/sync-dirty
git -C "$fixture/repo" fetch -q origin
git -C "$fixture/repo" worktree add -q -b feat/sync-dirty "$state_dir/worktrees/issue-16" origin/feat/sync-dirty
mkdir -p "$state_dir/sessions/issue-16"
printf 'feat/sync-dirty\n' > "$state_dir/sessions/issue-16/branch_name"
printf 'local-unsaved\n' >> "$state_dir/worktrees/issue-16/dirty.txt"
printf 'd1\n' >> "$fixture/peer/dirty.txt" && git -C "$fixture/peer" commit -qam 'dirty-remote-1'
git -C "$fixture/peer" push -q origin feat/sync-dirty

printf '0\n' > "$fixture/codex-count"
set_issue 16 "测试脏树保护" "需求-16；生产参考 2000 行"
REMOTE_CONFLICT_STRATEGY=block run_dev_loop codex 1
assert_calls 1 'set-state issue 16 blocked'
[[ "$(<"$fixture/codex-count")" == "0" ]] || fail 'REMOTE_CONFLICT_STRATEGY=block 脏树落后场景不应启动 Codex'
grep -Fq 'local-unsaved' "$state_dir/worktrees/issue-16/dirty.txt" || fail '脏树本地改动被破坏'

# 9c. 与远端历史分叉 -> 保留现场，不调用 Codex，直接转 blocked
git -C "$fixture/peer" checkout -q -b feat/sync-diverge main
printf 'v0\n' > "$fixture/peer/diverge.txt"
git -C "$fixture/peer" add diverge.txt && git -C "$fixture/peer" commit -qm 'diverge-base'
git -C "$fixture/peer" push -q origin feat/sync-diverge
git -C "$fixture/repo" fetch -q origin
git -C "$fixture/repo" worktree add -q -b feat/sync-diverge "$state_dir/worktrees/issue-17" origin/feat/sync-diverge
mkdir -p "$state_dir/sessions/issue-17"
printf 'feat/sync-diverge\n' > "$state_dir/sessions/issue-17/branch_name"
printf 'local-commit\n' >> "$state_dir/worktrees/issue-17/diverge.txt"
git -C "$state_dir/worktrees/issue-17" commit -qam 'local-diverge'
printf 'remote-commit\n' >> "$fixture/peer/diverge.txt"
git -C "$fixture/peer" commit -qam 'remote-diverge'
git -C "$fixture/peer" push -q origin feat/sync-diverge

printf '0\n' > "$fixture/codex-count"
set_issue 17 "测试分叉保护" "需求-17；生产参考 2000 行"
run_dev_loop codex 1
assert_calls 1 'set-state issue 17 blocked'
[[ "$(<"$fixture/codex-count")" == "0" ]] || fail '历史分叉场景不应启动 Codex'

# 10. ready-for-agent 标签等同 agy:todo：仅带 ready-for-agent 的 Issue 可被认领，并与 agy:todo 合并去重按编号 FIFO 执行
printf '[]\n' > "$fixture/issues.json"
jq -n '[{number:18, title:"仅带ready-for-agent", body:"需求-18；生产参考 2000 行", url:"https://example.invalid/issues/18", state:"OPEN", labels:[{name:"ready-for-agent"}]}]' \
  > "$fixture/ready-issues.json"
printf 'complete' > "$fixture/codex-mode"
printf '0\n' > "$fixture/codex-count"
run_dev_loop codex 1
assert_calls 1 'set-state issue 18 in-progress'
assert_calls 1 'set-state issue 18 in-review'
rm -f "$fixture/ready-issues.json"

# 11. 验证真实 gh-state.sh 对 ready-for-agent 的列表合并与 set-state 替换（同时保留 agy:hold-merge 与普通标签）
mkdir -p "$fixture/ghstate-bin"
cat > "$fixture/ghstate-bin/gh" <<'EOF'
#!/usr/bin/bash
set -euo pipefail
case "$1" in
  issue)
    # gh issue list --state open --limit 20 --json ... --label <lbl>
    lbl=""
    while (( $# > 0 )); do
      if [[ "$1" == "--label" ]]; then lbl="$2"; shift 2; else shift; fi
    done
    case "$lbl" in
      agy:todo)
        printf '[{"number":30,"title":"t30"},{"number":20,"title":"t20"}]\n'
        ;;
      ready-for-agent)
        printf '[{"number":10,"title":"t10"},{"number":20,"title":"t20"}]\n'
        ;;
      *)
        printf '[]\n'
        ;;
    esac
    ;;
  api)
    if [[ "$*" == *"-X PUT"* ]]; then
      cat > "$MOCK_DIR/gh-put-payload.json"
      printf '{}\n'
    else
      printf '[{"name":"ready-for-agent"},{"name":"agy:hold-merge"},{"name":"bug"}]\n'
    fi
    ;;
  *)
    exit 0
    ;;
esac
EOF
chmod +x "$fixture/ghstate-bin/gh"

merged_issues="$(PATH="$fixture/ghstate-bin:$PATH" REPO=example/issue-fixture REPO_DIR="$fixture/repo" \
  bash "$repo_dir/gh-state.sh" list-issues open "agy:todo,ready-for-agent" 20)"
jq -e 'map(.number) == [10, 20, 30]' <<<"$merged_issues" >/dev/null \
  || { printf 'got: %s\n' "$merged_issues" >&2; fail 'gh-state list-issues 合并去重 ready-for-agent 失败'; }

PATH="$fixture/ghstate-bin:$PATH" REPO=example/issue-fixture REPO_DIR="$fixture/repo" \
  bash "$repo_dir/gh-state.sh" set-state issue 88 in-progress >/dev/null 2>&1
jq -e '
  (.labels | index("agy:in-progress")) != null
  and (.labels | index("ready-for-agent")) == null
  and (.labels | index("agy:hold-merge")) != null
  and (.labels | index("bug")) != null
' "$fixture/gh-put-payload.json" >/dev/null \
  || { cat "$fixture/gh-put-payload.json" >&2; fail 'gh-state set-state 未清除 ready-for-agent 或误删了 hold-merge/bug'; }

# 12. 评审返工：Issue 正文先于返工清单 + 缺少逐项证据时续接原会话补齐 + 兼容旧版评论与 approve 评论
printf '[]\n' > "$fixture/issues.json"
jq -n '[{number:19, title:"测试返工逐项证据", body:"UNIQUE_ISSUE_19_BODY；生产参考 2000 行", url:"https://example.invalid/issues/19", state:"OPEN", labels:[{name:"agy:changes-requested"}]}]' \
  > "$fixture/changes-issues.json"
cat > "$fixture/review-comment.md" <<'EOF'
### Codex 独立评审报告

| 字段 | 值 |
| --- | --- |
| 评审结论 | `request_changes` -> `agy:changes-requested` |

#### 阻塞问题（Blocking Issues）
- **[major]** `blocker-a` · `a.py:1`
  缺少 false 态覆盖
  - 修复建议。从 false 起测
  - 关闭条件。从 switch=false 起测并验证开启
- **[major]** `blocker-b` · `b.py:2`
  缺少异常恢复
  - 修复建议。finally 恢复
  - 关闭条件。探针失败退出时恢复原值

<!-- codex-review-meta:{"head_sha":"abc123","verdict":"request_changes","e2e_decision":"run_e2e","e2e_reused_sha":"","e2e_checks":[],"blocking_issues":[{"id":"blocker-a","severity":"major","location":"a.py:1","verification":"从 switch=false 起测并验证开启","regression_base":"00000000000000000000000000000000000000ab"},{"id":"blocker-b","severity":"major","location":"b.py:2","verification":"探针失败退出时恢复原值"}]} -->
EOF
printf 'evidence-retry' > "$fixture/codex-mode"
printf '0\n' > "$fixture/codex-count"
: > "$fixture/codex-args.log"
run_dev_loop codex 2
assert_calls 1 'set-state issue 19 in-review'
[[ "$(<"$fixture/codex-count")" == "2" ]] || fail '缺项证据应触发 1 次原会话补齐'
grep -Fq 'resume thread-abc-123' "$fixture/codex-args.log" || fail '缺项证据补齐未续接原会话'
grep -Fq '指定旧版目标断言失败' "$fixture/prompt-2.txt" || fail '缺少指定旧版对照时必须补证'
grep -Fq 'expected true got false' "$state_dir/sessions/issue-19/summary.md" || fail '返工交接未保留失败断言'
grep -Fq 'blocker-b' "$fixture/prompt-2.txt" || fail '原会话补齐提示词未指出缺失的 blocker-b'
grep -Fq '探针失败退出时恢复原值' "$fixture/prompt-2.txt" || fail '原会话补齐提示词未附带缺失项关闭条件'
grep -Fq '仅缺这些实机结果无需标记 `blocked`' "$fixture/prompt-1.txt" || fail 'Dev 应将目标 QA 环境预检交给独立验收'
grep -Fq '仅缺这些实机结果无需标记 `blocked`' "$fixture/prompt-2.txt" || fail 'Dev 证据补齐应保留目标 QA 环境预检交接规则'
line_checklist="$(grep -n '本轮待关闭阻塞项与关闭条件' "$fixture/prompt-1.txt" | head -n 1 | cut -d: -f1)"
line_issue_body="$(grep -n 'UNIQUE_ISSUE_19_BODY' "$fixture/prompt-1.txt" | head -n 1 | cut -d: -f1)"
[[ -n "$line_issue_body" && -n "$line_checklist" && "$line_issue_body" -lt "$line_checklist" ]] \
  || fail "返工提示词未将 Issue 正文放在阻塞清单之前 (body=$line_issue_body, checklist=$line_checklist)"
grep -Fq '本轮阻塞项逐项验证' "$state_dir/sessions/issue-19/summary.md" || fail '最终 summary 未渲染阻塞项逐项验证表'
grep -Fq '异常退出恢复原值' "$state_dir/sessions/issue-19/summary.md" || fail '最终 summary 缺少 blocker-b 证据'
# 文字报告和退出码正确，但成功输出来自另一条断言，宿主机必须拒绝。
(
  JQ_BIN="$(command -v jq)"
  eval "$(sed -n '/^check_blocker_evidence()/,/^}/p' "$fixture/workflow/lib/issue-loop.sh")"
  results=("$state_dir"/sessions/issue-19/codex-result-*-try2.json)
  events=("$state_dir"/sessions/issue-19/codex-events-*-try2.jsonl)
  sed 's/switch enabled passed/unrelated test passed/g' "${events[0]}" > "$fixture/wrong-events"
  if check_blocker_evidence "${results[0]}" '[{"id":"blocker-a","regression_base":"00000000000000000000000000000000000000ab"}]' \
      "$fixture/wrong-events" > "$fixture/wrong-output"; then fail '接受了无法定位的候选结果'; fi
  grep -Fq '候选的用例标识、退出码和输出摘录未在同一执行记录中匹配' "$fixture/wrong-output"
  sed 's/test_a: switch enabled passed/test_b: switch enabled passed/g' "${events[0]}" > "$fixture/unrelated-events"
  if check_blocker_evidence "${results[0]}" '[]' "$fixture/unrelated-events"; then fail '接受了其他测试的通过记录'; fi
)
rm -f "$fixture/changes-issues.json" "$fixture/review-comment.md"

# 12b. 验证 extract_review_blockers_json 兼容无 blocking_issues 的旧版评审评论，并在 verdict=approve 时返回 []
bash -euo pipefail -c '
  JQ_BIN="$(command -v jq)"
  eval "$(sed -n "/^extract_review_blockers_json()/,/^}/p" "'"$fixture"'/workflow/lib/issue-loop.sh")"
  legacy_md="$(cat <<'\''EOM'\''
### Codex 独立评审报告
| 评审结论 | `request_changes` -> `agy:changes-requested` |
#### 阻塞问题（Blocking Issues）
- **[major]** `quality-qa-doris-preflight` · `qa/metadata-evidence.py:150`
  READY 契约允许关闭
  - 修复建议。先启用再恢复
  - 关闭条件。定向覆盖 enable_audit_plugin=false 时启用并恢复原值。
<!-- codex-review-meta:{"head_sha":"abc","verdict":"request_changes","e2e_decision":"run_e2e","e2e_reused_sha":"","e2e_checks":[]} -->
EOM
)"
  got_legacy="$(extract_review_blockers_json "$legacy_md")"
  jq -e '\''length == 1 and .[0].id == "quality-qa-doris-preflight" and (.[0].verification | contains("enable_audit_plugin=false"))'\'' <<<"$got_legacy" >/dev/null

  approved_md="$(cat <<'\''EOM'\''
<!-- codex-review-meta:{"head_sha":"abc","verdict":"approve","e2e_decision":"run_e2e","e2e_reused_sha":"","e2e_checks":["E1"],"blocking_issues":[]} -->
EOM
)"
  got_approved="$(extract_review_blockers_json "$approved_md")"
  [[ "$got_approved" == "[]" ]]
'

# 13. 提交前验证覆盖四列表与测试/QA 规模门禁（超 Issue 估算 + 触及通用 QA 运行时 -> 原会话补齐并渲染进 PR 正文）
printf 'test-size-retry' > "$fixture/codex-mode"
printf '0\n' > "$fixture/codex-count"
: > "$fixture/codex-args.log"
set_issue 20 "测试规模与四列表门禁" "需求正文：生产约 110–200 行，必要测试 30–75 行，原则前端为主。"
run_dev_loop codex 2
assert_calls 1 'set-state issue 20 in-review'
[[ "$(<"$fixture/codex-count")" == "2" ]] || fail '缺少 verification_matrix 或 size_justification 时应触发原会话补齐'
grep -Fq 'resume thread-abc-123' "$fixture/codex-args.log" || fail '规模/四列表补齐未续接原会话'
grep -Fq 'verification_matrix' "$fixture/prompt-2.txt" || fail '补齐提示词未要求填写 verification_matrix'
grep -Fq '超出 Issue 估算上限 75 行' "$fixture/prompt-2.txt" || fail '补齐提示词未指出超出 Issue 测试估算上限 75 行'
grep -Fq 'qa/browser-runtime.cjs' "$fixture/prompt-2.txt" || fail '补齐提示词未指出改动了通用 QA 运行时文件'
grep -Fq '验证覆盖与复用说明' "$state_dir/sessions/issue-20/summary.md" || fail 'summary 未渲染验证覆盖与复用说明表'
grep -Fq '变更规模与范围说明' "$state_dir/sessions/issue-20/summary.md" || fail 'summary 未渲染规模说明'
grep -Fq '## 变更规模（宿主机实测）' "$state_dir/sessions/issue-20/pr-body.md" || fail 'PR 正文未注入宿主机实测变更规模'
grep -Fq '内部测试（Issue 测试估算上限：75 行）' "$state_dir/sessions/issue-20/pr-body.md" || fail 'PR 正文规模表未标注 Issue 测试估算上限'

# 13b. 单元测试 lib/diff-metrics.sh 分类、生产/测试预算解析、Top 文件与触发渲染
bash -euo pipefail -c '
  source "'"$fixture"'/workflow/lib/diff-metrics.sh"
  [[ "$(classify_diff_path "qa/README.md")" == "docs" ]]
  [[ "$(classify_diff_path "qa/test-browser-runtime.cjs")" == "qa" ]]
  [[ "$(classify_diff_path "qa/test_environment.py")" == "qa" ]]
  [[ "$(classify_diff_path "qa/metadata-evidence-browser.cjs")" == "qa" ]]
  [[ "$(REPO_SLUG=simonjiao__airdb classify_diff_path scripts/release-readiness.py)" == qa ]]
  [[ "$(REPO_SLUG=simonjiao__airdb classify_diff_path scripts/release.py)" == prod ]]
  [[ "$(REPO_SLUG=example__repo classify_diff_path scripts/release-readiness.py)" == prod ]]
  [[ "$(classify_diff_path "backend/src/test/java/FooTest.java")" == "test" ]]
  [[ "$(classify_diff_path "frontend/src/utils/foo.test.ts")" == "test" ]]
  [[ "$(classify_diff_path "frontend/src/views/GraphView.vue")" == "prod" ]]
  is_qa_infra_path "qa/browser-runtime.cjs"
  ! is_qa_infra_path "qa/metadata-evidence-browser.cjs"
  is_qa_test_path "qa/test_environment.py"
  is_qa_test_path "qa/test-browser-runtime.cjs"
  ! is_qa_test_path "qa/metadata-upgrade.spec.ts"
  ! is_qa_test_path "qa/metadata-evidence.py"
  [[ "$(parse_issue_test_budget "生产约 110–200 行，必要测试 30–75 行")" == "75" ]]
  [[ "$(parse_issue_test_budget "无估算说明")" == "0" ]]
  [[ "$(parse_issue_prod_budget "生产约 110–200 行，必要测试 30–75 行")" == "200" ]]
  [[ "$(parse_issue_prod_budget "建议规模：生产参考 220–450 行")" == "450" ]]
  [[ "$(parse_issue_prod_budget "production code budget: 100-280 lines")" == "280" ]]
  [[ "$(parse_issue_prod_budget "reproduce 10 lines only")" == "0" ]]
  [[ "$(parse_issue_prod_budget "无估算说明")" == "0" ]]
  [[ "$(parse_issue_qa_budget "QA 驱动 40–80 行")" == "80" ]]
  [[ "$(parse_issue_qa_budget "qa budget: 60-120 lines")" == "120" ]]
  [[ "$(parse_issue_qa_budget "长期 QA >50 行核对覆盖必要性，>150 行或明显超过产品增量专项审查，并非硬上限")" == "0" ]]
  [[ "$(parse_issue_qa_budget "新增长期 QA 超约 50 行说明，超约 150 行专门审查")" == "0" ]]
  [[ "$(parse_issue_qa_budget "长期 QA 增量 0–50 行")" == "50" ]]
  [[ "$(parse_issue_prod_budget "生产 BE 230–380、FE 60–100，共 290–480 行；内部测试 90–150、长期 QA 0–50、文档 20–35 行。")" == "480" ]]
  [[ "$(parse_issue_test_budget "生产 BE 230–380、FE 60–100，共 290–480 行；内部测试 90–150、长期 QA 0–50、文档 20–35 行。")" == "150" ]]
  [[ "$(parse_issue_qa_budget "生产 BE 230–380、FE 60–100，共 290–480 行；内部测试 90–150、长期 QA 0–50、文档 20–35 行。")" == "50" ]]
  [[ "$(parse_issue_prod_budget "生产代码 200–300、内部测试 80–120 行")" == "300" ]]
  [[ "$(parse_issue_prod_budget "生产环境共有 3 个节点，每次最多 50 行日志")" == "0" ]]
  [[ "$(parse_issue_test_budget "内部测试 56 项通过，只改动 10 行")" == "0" ]]
  [[ "$(parse_issue_prod_budget "剩余生产代码预计 0–30 行（仅发现缺口时），PR 已有 +95 生产代码")" == "0" ]]
  [[ "$(parse_issue_qa_budget "增量预计部署代码 10–30 行，既有预检测试 10–25 行，长期 QA 约 0–10 行")" == "0" ]]

  sample_repo="'"$fixture"'/metrics-unit-repo"
  git init -q -b main "$sample_repo"
  git -C "$sample_repo" config user.name Test
  git -C "$sample_repo" config user.email test@example.invalid
  printf "base\n" > "$sample_repo/existing.py"
  git -C "$sample_repo" add existing.py
  git -C "$sample_repo" commit -qm init
  seq 1 260 | sed "s/^/x_/" > "$sample_repo/new_large.py"
  printf "extra\n" >> "$sample_repo/existing.py"
  m_json="$(compute_diff_metrics git jq "$sample_repo" HEAD WORKTREE)"
  jq -e ".prod.added == 261 and .top_files[0].path == \"new_large.py\" and .top_files[0].is_new == true and .top_files[0].added == 260 and .top_files[1].path == \"existing.py\" and .top_files[1].is_new == false" <<<"$m_json" >/dev/null
  trig="$(evaluate_size_review_triggers jq "$m_json" 0 200)"
  grep -Fq "生产代码新增 +261 行，超出 Issue 参考上限 200 行" <<<"$trig"
  hard_ok="$(evaluate_hard_size_breaches jq "$m_json" missing 200 missing 150)"
  [[ -z "$hard_ok" ]]
  hard_hit="$(evaluate_hard_size_breaches jq "$m_json" missing 160 missing 150)"
  grep -Fq "硬上限（240 行），至少还需精简 21 行" <<<"$hard_hit"
  qa_only_json="{\"prod\":{\"added\":0,\"deleted\":0,\"files\":0},\"test\":{\"added\":0,\"deleted\":0,\"files\":0},\"qa\":{\"added\":260,\"deleted\":0,\"files\":1},\"qa_test\":{\"added\":0,\"deleted\":0,\"files\":0},\"docs\":{\"added\":0,\"deleted\":0,\"files\":0},\"qa_infra_files\":[],\"qa_test_files\":[],\"top_files\":[],\"test_or_qa_changed\":true}"
  [[ -z "$(evaluate_hard_size_breaches jq "$qa_only_json" missing missing missing 150)" ]]
  grep -Fq "硬上限（150 行），至少还需精简 110 行" <<<"$(evaluate_hard_size_breaches jq "$qa_only_json" missing missing 100 150)"
  qa_only_split_json="{\"prod\":{\"added\":0,\"deleted\":0,\"files\":0},\"test\":{\"added\":0,\"deleted\":0,\"files\":0},\"qa\":{\"added\":223,\"deleted\":0,\"files\":6},\"qa_test\":{\"added\":102,\"deleted\":0,\"files\":2},\"docs\":{\"added\":0,\"deleted\":0,\"files\":0},\"qa_infra_files\":[],\"qa_test_files\":[\"qa/test_environment.py\",\"qa/test-browser-runtime.cjs\"],\"top_files\":[],\"test_or_qa_changed\":true}"
  [[ -z "$(evaluate_hard_size_breaches jq "$qa_only_split_json" missing missing 100 150)" ]]
  grep -Fq "QA 维护入口/驱动新增 +121 行（不含 QA 自身单测 +102 行），超出 Issue QA 估算上限 100 行" <<<"$(evaluate_size_review_triggers jq "$qa_only_split_json" 0 0 100)"
  feat_with_qa_test_json="{\"prod\":{\"added\":50,\"deleted\":0,\"files\":1},\"test\":{\"added\":10,\"deleted\":0,\"files\":1},\"qa\":{\"added\":223,\"deleted\":0,\"files\":6},\"qa_test\":{\"added\":102,\"deleted\":0,\"files\":2},\"docs\":{\"added\":0,\"deleted\":0,\"files\":0},\"qa_infra_files\":[],\"qa_test_files\":[\"qa/test_environment.py\"],\"top_files\":[],\"test_or_qa_changed\":true}"
  grep -Fq "硬上限（150 行），至少还需精简 73 行" <<<"$(evaluate_hard_size_breaches jq "$feat_with_qa_test_json" missing missing 100 150)"
  [[ "$(parse_issue_prod_budget "生产代码：0 行" missing)" == 0 ]]
  [[ -z "$(issue_budget_error "生产代码：0 行，内部测试：15–35 行" 0 35 missing)" ]]
  [[ -z "$(issue_budget_error "长期 QA 预算：0–45 行" missing missing 45)" ]]
  [[ "$(parse_issue_prod_budget "生产代码：待定，内部测试：80 行" missing)" == missing ]]
  grep -Fq "硬上限（0 行）" <<<"$(evaluate_hard_size_breaches jq "$m_json" missing 0 missing 150)"
  qa_bloat_json="{\"prod\":{\"added\":80,\"deleted\":0,\"files\":1},\"test\":{\"added\":20,\"deleted\":0,\"files\":1},\"qa\":{\"added\":120,\"deleted\":0,\"files\":2},\"qa_test\":{\"added\":60,\"deleted\":0,\"files\":1},\"docs\":{\"added\":0,\"deleted\":0,\"files\":0},\"qa_infra_files\":[],\"qa_test_files\":[\"qa/test_environment.py\"],\"top_files\":[],\"test_or_qa_changed\":true}"
  qa_bloat_trig="$(evaluate_size_review_triggers jq "$qa_bloat_json" 0 0 0)"
  grep -Fq "QA 维护入口/驱动新增 +120 行已超过生产代码增量（+80 行）" <<<"$qa_bloat_trig"
  grep -Fq "功能 PR 新增了针对 QA 脚手架自身的单元测试（+60 行：\`qa/test_environment.py\`）" <<<"$qa_bloat_trig"
  qa_bloat_md="$(render_diff_metrics_markdown jq "$qa_bloat_json" 0 0 0)"
  grep -Fq "其中 QA 自身单测 | 1 | +60 | -0" <<<"$qa_bloat_md"
  md="$(render_diff_metrics_markdown jq "$m_json" 0 200)"
  grep -Fq "生产代码（Issue 参考上限：200 行）" <<<"$md"
  grep -Fq "最大新增文件（Top 3，优先核查复用/去重）" <<<"$md"
  grep -Fq "\`new_large.py\` [新建]" <<<"$md"

  # 未提交 MERGE_HEAD（合入前进后的主干并解决冲突）时，不得把主干其他 PR 的新增行误算进当前分支
  merge_repo="'"$fixture"'/metrics-merge-head-repo"
  git init -q -b main "$merge_repo"
  git -C "$merge_repo" config user.name Test
  git -C "$merge_repo" config user.email test@example.invalid
  printf "base\n" > "$merge_repo/shared.py"
  git -C "$merge_repo" add shared.py
  git -C "$merge_repo" commit -qm init
  git -C "$merge_repo" checkout -qb feat
  printf "feat\n" > "$merge_repo/shared.py"
  seq 1 5 | sed "s/^/t_/" > "$merge_repo/feature_test.py"
  git -C "$merge_repo" add shared.py feature_test.py
  git -C "$merge_repo" commit -qm feat
  git -C "$merge_repo" checkout -q main
  printf "main_change\n" > "$merge_repo/shared.py"
  seq 1 300 | sed "s/^/other_/" > "$merge_repo/other_pr_test.py"
  git -C "$merge_repo" add shared.py other_pr_test.py
  git -C "$merge_repo" commit -qm other_pr
  git -C "$merge_repo" checkout -q feat
  git -C "$merge_repo" merge --no-commit main >/dev/null 2>&1 || true
  git -C "$merge_repo" rev-parse -q --verify MERGE_HEAD >/dev/null
  printf "main_change\nfeat\n" > "$merge_repo/shared.py"
  merge_json="$(compute_diff_metrics git jq "$merge_repo" main WORKTREE)"
  jq -e ".test.added == 5 and .prod.added == 1" <<<"$merge_json" >/dev/null
'

# 14. E2E 返工回归保护门禁：注入上轮 E2E 已通过子场景保护清单，改动 qa/ 缺少 e2e_regression_guard 时自动 resume 补齐
printf '[]\n' > "$fixture/issues.json"
jq -n '[{number:21, title:"测试 E2E 回归保护门禁", body:"UNIQUE_ISSUE_21_BODY；生产参考 2000 行", url:"https://example.invalid/issues/21", state:"OPEN", labels:[{name:"agy:changes-requested"}]}]' \
  > "$fixture/changes-issues.json"
cat > "$fixture/e2e-comment.md" <<'EOF'
### Codex 独立 E2E 验收报告

| 字段 | 值 |
| --- | --- |
| E2E 结论 | `return_to_dev` -> `agy:changes-requested` |

#### 端到端场景结果
| 场景 | 结果 | 详情 |
| --- | --- | --- |
| E1 before-create 与 leave-private-input 清理门禁 | `passed` | 两种故障模式均符合预期 |
| E2 双窗复焦与点击 | `failed` | 副窗切回主窗超时 |
EOF
printf 'e2e-guard-retry' > "$fixture/codex-mode"
printf '0\n' > "$fixture/codex-count"
: > "$fixture/codex-args.log"
run_dev_loop codex 2
assert_calls 1 'set-state issue 21 in-review'
[[ "$(<"$fixture/codex-count")" == "2" ]] || fail '改动 qa/ 且缺少 e2e_regression_guard 时应触发 1 次原会话补齐'
grep -Fq 'resume thread-abc-123' "$fixture/codex-args.log" || fail 'E2E 回归保护补齐未续接原会话'
grep -Fq '上轮 E2E 已通过子场景（只读回归保护清单）' "$fixture/prompt-1.txt" || fail '返工提示词未注入上轮已通过子场景保护清单'
grep -Fq 'before-create 与 leave-private-input' "$fixture/prompt-1.txt" || fail '返工提示词未列出已通过的清理门禁场景'
line_e2e_guard="$(grep -n '上轮 E2E 已通过子场景' "$fixture/prompt-1.txt" | head -n 1 | cut -d: -f1)"
line_issue21_body="$(grep -n 'UNIQUE_ISSUE_21_BODY' "$fixture/prompt-1.txt" | head -n 1 | cut -d: -f1)"
[[ -n "$line_issue21_body" && -n "$line_e2e_guard" && "$line_issue21_body" -lt "$line_e2e_guard" ]] \
  || fail "返工提示词未将 Issue 正文放在 E2E 回归保护清单之前 (body=$line_issue21_body, guard=$line_e2e_guard)"
grep -Fq 'e2e_regression_guard' "$fixture/prompt-2.txt" || fail '补齐提示词未要求填写 e2e_regression_guard'
grep -Fq '#### E2E 已通过子场景防回归说明' "$state_dir/sessions/issue-21/summary.md" || fail 'summary 未渲染 E2E 已通过子场景防回归说明'
rm -f "$fixture/changes-issues.json" "$fixture/e2e-comment.md"

# 15. E2E return_to_dev（codex-e2e-meta）触发 Dev 注入阻塞清单、blocker_resolutions 强校验与原会话补齐
printf '[]\n' > "$fixture/issues.json"
jq -n '[{number:22, title:"测试E2E退回关闭校验", body:"UNIQUE_ISSUE_22_BODY；生产参考 2000 行", url:"https://example.invalid/issues/22", state:"OPEN", labels:[{name:"agy:changes-requested"}]}]' \
  > "$fixture/changes-issues.json"
cat > "$fixture/review-comment.md" <<'EOF'
<!-- codex-review-meta:{"head_sha":"abc123","verdict":"approve","e2e_decision":"run_e2e","e2e_reused_sha":"","e2e_checks":["E1"],"blocking_issues":[]} -->
EOF
cat > "$fixture/e2e-comment.md" <<'EOF'
### Codex 独立 E2E 验收报告
<!-- codex-e2e-meta:{"head_sha":"abc123","verdict":"return_to_dev","final_state":"changes-requested","failure_stage":"preflight","action_items":[{"id":"e1-preflight-gap","title":"缺少预检步骤","closure_criteria":"从 enable_audit_plugin=false 起测并恢复"}]} -->
EOF
printf 'e2e-return-retry' > "$fixture/codex-mode"
printf '0\n' > "$fixture/codex-count"
: > "$fixture/codex-args.log"
run_dev_loop codex 2
assert_calls 1 'set-state issue 22 in-review'
[[ "$(<"$fixture/codex-count")" == "2" ]] || fail 'E2E 退回缺少 blocker_resolutions 应触发原会话补齐'
grep -Fq 'e1-preflight-gap' "$fixture/prompt-1.txt" || fail 'E2E 退回未将 action_items 注入首轮提示词'
grep -Fq 'e1-preflight-gap' "$fixture/prompt-2.txt" || fail 'E2E 退回补齐提示词未指出缺失的 e1-preflight-gap'
rm -f "$fixture/changes-issues.json" "$fixture/review-comment.md" "$fixture/e2e-comment.md"

# 16. 生产代码超 Issue 参考预算 -> 即使已填写 size_justification 也强制触发一次同会话去重/复用精简检查
printf 'prod-shrink-pass' > "$fixture/codex-mode"
printf '0\n' > "$fixture/codex-count"
: > "$fixture/codex-args.log"
set_issue 23 "测试生产预算精简门禁" "实现通用功能，生产参考 100–200 行，必要测试 30–60 行。"
run_dev_loop codex 2
assert_calls 1 'set-state issue 23 in-review'
[[ "$(<"$fixture/codex-count")" == "2" ]] || fail '超出生产预算即使填写 size_justification 也应触发 1 次精简检查'
grep -Fq 'resume thread-abc-123' "$fixture/codex-args.log" || fail '精简检查未续接原会话'
grep -Fq '先检索复用，严禁平行重造' "$fixture/prompt-1.txt" || fail '首轮 Dev 提示词缺少通用复用与反平行重造规则'
grep -Fq '去重、复用与精简检查' "$fixture/prompt-2.txt" || fail '二次续接提示词未说明执行去重、复用与精简检查'
grep -Fq '超出 Issue 参考上限 200 行' "$fixture/prompt-2.txt" || fail '精简提示词未指出超出生产代码参考上限 200 行'
grep -Fq '`src/parallel_worker.py` [新建]' "$fixture/prompt-2.txt" || fail '精简提示词未列出最大新增文件及 [新建] 标记'
grep -Fq '生产代码（Issue 参考上限：200 行）' "$state_dir/sessions/issue-23/pr-body.md" || fail 'PR 正文规模表未标注生产代码参考上限'
if grep -Fq '超出 Issue 参考上限 200 行' "$state_dir/sessions/issue-23/pr-body.md"; then
  fail '精简回预算内后 PR 正文不应仍报生产代码超限'
fi

# 17. 本地与远端分支冲突自动处理全场景回归（2x2 决策表 + 备份 ref + force-push + 推送期 non-fast-forward 闭环）
write_sync_baseline() {
  local inum="$1" br="$2" sha="$3" retries="${4:-0}"
  mkdir -p "$state_dir/sessions/issue-${inum}"
  printf '%s\n' "$br" > "$state_dir/sessions/issue-${inum}/branch_name"
  jq -n --arg b "$br" --arg s "$sha" --argjson r "$retries" \
    '{branch:$b, last_synced_remote_sha:$s, remote_conflict_retries:$r, last_action:"init", updated_at:"2026-12-01T00:00:00+08:00"}' \
    > "$state_dir/sessions/issue-${inum}/remote-sync.json"
}

# 17a. 落后远端 + 脏工作区（不冲突文件）-> 备份 + stash -> ff-only -> pop 自动恢复并完成推送
git -C "$fixture/peer" checkout -q -b feat/rc-dirty-clean main
printf 'remote-init\n' > "$fixture/peer/remote-only.txt"
git -C "$fixture/peer" add remote-only.txt && git -C "$fixture/peer" commit -qm 'rc-dirty-base'
git -C "$fixture/peer" push -q origin feat/rc-dirty-clean
base_17a="$(git -C "$fixture/peer" rev-parse HEAD)"
git -C "$fixture/repo" fetch -q origin
git -C "$fixture/repo" worktree add -q -b feat/rc-dirty-clean "$state_dir/worktrees/issue-34" origin/feat/rc-dirty-clean
write_sync_baseline 34 feat/rc-dirty-clean "$base_17a"
printf 'unsaved-local-work\n' > "$state_dir/worktrees/issue-34/local-unsaved.txt"
printf 'remote-advance\n' >> "$fixture/peer/remote-only.txt"
git -C "$fixture/peer" commit -qam 'rc-dirty-remote-1'
git -C "$fixture/peer" push -q origin feat/rc-dirty-clean
remote_17a="$(git -C "$fixture/peer" rev-parse HEAD)"

printf 'complete' > "$fixture/codex-mode"
printf '0\n' > "$fixture/codex-count"
set_issue 34 "落后脏树无冲突恢复" "需求-34；生产参考 2000 行"
run_dev_loop codex 1
assert_calls 1 'set-state issue 34 in-review'
git -C "$state_dir/worktrees/issue-34" merge-base --is-ancestor "$remote_17a" HEAD \
  || fail '17a 未快进到最新远端提交'
grep -Fq 'unsaved-local-work' "$state_dir/worktrees/issue-34/local-unsaved.txt" \
  || fail '17a 本地未提交改动丢失'
git -C "$fixture/repo" for-each-ref 'refs/gongcao-backup/issue-34/' | grep -q . \
  || fail '17a 未创建本地备份 ref'

# 16b. 落后远端 + 脏工作区（同文件冲突）-> stash pop 冲突交 Dev 解决并通过零标记门禁提交推送
git -C "$fixture/peer" checkout -q -b feat/rc-dirty-conf main
printf 'line-0\n' > "$fixture/peer/shared.txt"
git -C "$fixture/peer" add shared.txt && git -C "$fixture/peer" commit -qm 'rc-dc-base'
git -C "$fixture/peer" push -q origin feat/rc-dirty-conf
base_16b="$(git -C "$fixture/peer" rev-parse HEAD)"
git -C "$fixture/repo" fetch -q origin
git -C "$fixture/repo" worktree add -q -b feat/rc-dirty-conf "$state_dir/worktrees/issue-24" origin/feat/rc-dirty-conf
write_sync_baseline 24 feat/rc-dirty-conf "$base_16b"
printf 'local-dirty-edit\n' > "$state_dir/worktrees/issue-24/shared.txt"
printf 'remote-new-edit\n' > "$fixture/peer/shared.txt"
git -C "$fixture/peer" commit -qam 'rc-dc-remote'
git -C "$fixture/peer" push -q origin feat/rc-dirty-conf

printf 'resolve-conflict' > "$fixture/codex-mode"
printf '0\n' > "$fixture/codex-count"
set_issue 24 "落后脏树冲突交Dev" "需求-24；生产参考 2000 行"
run_dev_loop codex 1
assert_calls 1 'set-state issue 24 in-review'
grep -Fq '必须先解决的 Git 远端分支同步冲突' "$fixture/prompt-1.txt" || fail '16b 未注入远端同步冲突提示'
grep -Fq 'shared.txt' "$fixture/prompt-1.txt" || fail '16b 提示词未列出冲突文件 shared.txt'
grep -Fq 'remote-new-edit' "$state_dir/worktrees/issue-24/shared.txt" || fail '16b 丢失远端修改'
grep -Fq 'local-dirty-edit' "$state_dir/worktrees/issue-24/shared.txt" || fail '16b 丢失本地修改'

# 16c. 正常双边分叉（无冲突）-> 有 old_remote 基线 -> 自动 merge origin/<branch> 并推进
git -C "$fixture/peer" checkout -q -b feat/rc-merge-clean main
printf 'm0\n' > "$fixture/peer/m-base.txt"
git -C "$fixture/peer" add m-base.txt && git -C "$fixture/peer" commit -qm 'm-base'
git -C "$fixture/peer" push -q origin feat/rc-merge-clean
base_16c="$(git -C "$fixture/peer" rev-parse HEAD)"
git -C "$fixture/repo" fetch -q origin
git -C "$fixture/repo" worktree add -q -b feat/rc-merge-clean "$state_dir/worktrees/issue-25" origin/feat/rc-merge-clean
write_sync_baseline 25 feat/rc-merge-clean "$base_16c"
printf 'local-side\n' > "$state_dir/worktrees/issue-25/local-only.txt"
git -C "$state_dir/worktrees/issue-25" add local-only.txt && git -C "$state_dir/worktrees/issue-25" commit -qm 'local-side'
printf 'remote-side\n' > "$fixture/peer/remote-side.txt"
git -C "$fixture/peer" add remote-side.txt && git -C "$fixture/peer" commit -qm 'remote-side'
git -C "$fixture/peer" push -q origin feat/rc-merge-clean
remote_16c="$(git -C "$fixture/peer" rev-parse HEAD)"

printf 'complete' > "$fixture/codex-mode"
printf '0\n' > "$fixture/codex-count"
set_issue 25 "正常双边分叉无冲突合并" "需求-25；生产参考 2000 行"
run_dev_loop codex 1
assert_calls 1 'set-state issue 25 in-review'
git -C "$state_dir/worktrees/issue-25" merge-base --is-ancestor "$remote_16c" HEAD \
  || fail '16c 未合并远端新提交'
[[ -f "$state_dir/worktrees/issue-25/local-only.txt" && -f "$state_dir/worktrees/issue-25/remote-side.txt" ]] \
  || fail '16c 合并后缺少双边文件'

# 16d. 正常双边分叉（内容冲突）-> 保留冲突标记交 Dev 解决并生成 merge commit 推送
git -C "$fixture/peer" checkout -q -b feat/rc-merge-conf main
printf 'init\n' > "$fixture/peer/conflict.txt"
git -C "$fixture/peer" add conflict.txt && git -C "$fixture/peer" commit -qm 'mc-base'
git -C "$fixture/peer" push -q origin feat/rc-merge-conf
base_16d="$(git -C "$fixture/peer" rev-parse HEAD)"
git -C "$fixture/repo" fetch -q origin
git -C "$fixture/repo" worktree add -q -b feat/rc-merge-conf "$state_dir/worktrees/issue-26" origin/feat/rc-merge-conf
write_sync_baseline 26 feat/rc-merge-conf "$base_16d"
printf 'local-branch-line\n' > "$state_dir/worktrees/issue-26/conflict.txt"
git -C "$state_dir/worktrees/issue-26" commit -qam 'mc-local'
printf 'remote-branch-line\n' > "$fixture/peer/conflict.txt"
git -C "$fixture/peer" commit -qam 'mc-remote'
git -C "$fixture/peer" push -q origin feat/rc-merge-conf
remote_16d="$(git -C "$fixture/peer" rev-parse HEAD)"

printf 'resolve-conflict' > "$fixture/codex-mode"
printf '0\n' > "$fixture/codex-count"
set_issue 26 "正常双边分叉冲突交Dev" "需求-26；生产参考 2000 行"
run_dev_loop codex 1
assert_calls 1 'set-state issue 26 in-review'
grep -Fq 'conflict.txt' "$fixture/prompt-1.txt" || fail '16d 提示词未列出冲突文件 conflict.txt'
git -C "$state_dir/worktrees/issue-26" merge-base --is-ancestor "$remote_16d" HEAD \
  || fail '16d 解决冲突后未包含远端提交作为父提交'
grep -Fq 'local-branch-line' "$state_dir/worktrees/issue-26/conflict.txt" || fail '16d 丢失本地修改'
grep -Fq 'remote-branch-line' "$state_dir/worktrees/issue-26/conflict.txt" || fail '16d 丢失远端修改'

# 16e. 远端 force-push（删掉/改写旧提交）且本地无新提交 -> 备份 ref + reset --hard 完全使用远端，绝不复活已删提交
git -C "$fixture/peer" checkout -q -b feat/rc-fp-align main
printf 'keep-1\n' > "$fixture/peer/fp.txt"
git -C "$fixture/peer" add fp.txt && git -C "$fixture/peer" commit -qm 'fp-keep'
printf 'dropped-by-human\n' > "$fixture/peer/dropped.txt"
git -C "$fixture/peer" add dropped.txt && git -C "$fixture/peer" commit -qm 'fp-drop-me'
git -C "$fixture/peer" push -q origin feat/rc-fp-align
old_16e="$(git -C "$fixture/peer" rev-parse HEAD)"
git -C "$fixture/repo" fetch -q origin
git -C "$fixture/repo" worktree add -q -b feat/rc-fp-align "$state_dir/worktrees/issue-27" origin/feat/rc-fp-align
write_sync_baseline 27 feat/rc-fp-align "$old_16e"
# 人工在远端删掉 fp-drop-me 并追加新提交后 force-push
git -C "$fixture/peer" reset -q --hard HEAD~1
printf 'rewritten-by-human\n' > "$fixture/peer/rewritten.txt"
git -C "$fixture/peer" add rewritten.txt && git -C "$fixture/peer" commit -qm 'fp-rewritten'
git -C "$fixture/peer" push -q --force origin feat/rc-fp-align
new_16e="$(git -C "$fixture/peer" rev-parse HEAD)"

printf 'complete' > "$fixture/codex-mode"
printf '0\n' > "$fixture/codex-count"
set_issue 27 "远端force-push无本地增量对齐" "需求-27；生产参考 2000 行"
run_dev_loop codex 1
assert_calls 1 'set-state issue 27 in-review'
[[ ! -f "$state_dir/worktrees/issue-27/dropped.txt" ]] || fail '16e 错误复活了远端 force-push 删除的 dropped.txt'
[[ -f "$state_dir/worktrees/issue-27/rewritten.txt" ]] || fail '16e 未对齐到远端新提交'
git -C "$state_dir/worktrees/issue-27" merge-base --is-ancestor "$new_16e" HEAD || fail '16e HEAD 未建立在 force-push 后的新远端之上'
git -C "$fixture/repo" for-each-ref 'refs/gongcao-backup/issue-27/' | grep -q . || fail '16e 未保留备份 ref'

# 16f-1. 远端 force-push + 本地有 1 条不冲突新提交 -> rebase --onto 精准移植，不复活旧提交
git -C "$fixture/peer" checkout -q -b feat/rc-fp-rebase main
printf 'fp-base\n' > "$fixture/peer/fp-base.txt"
git -C "$fixture/peer" add fp-base.txt && git -C "$fixture/peer" commit -qm 'fp-r-base'
printf 'to-drop\n' > "$fixture/peer/drop2.txt"
git -C "$fixture/peer" add drop2.txt && git -C "$fixture/peer" commit -qm 'fp-r-drop'
git -C "$fixture/peer" push -q origin feat/rc-fp-rebase
old_16f1="$(git -C "$fixture/peer" rev-parse HEAD)"
git -C "$fixture/repo" fetch -q origin
git -C "$fixture/repo" worktree add -q -b feat/rc-fp-rebase "$state_dir/worktrees/issue-28" origin/feat/rc-fp-rebase
write_sync_baseline 28 feat/rc-fp-rebase "$old_16f1"
printf 'local-delta-1\n' > "$state_dir/worktrees/issue-28/local-delta.txt"
git -C "$state_dir/worktrees/issue-28" add local-delta.txt && git -C "$state_dir/worktrees/issue-28" commit -qm 'local-delta'
git -C "$fixture/peer" reset -q --hard HEAD~1
printf 'human-v2\n' > "$fixture/peer/human-v2.txt"
git -C "$fixture/peer" add human-v2.txt && git -C "$fixture/peer" commit -qm 'human-v2'
git -C "$fixture/peer" push -q --force origin feat/rc-fp-rebase
new_16f1="$(git -C "$fixture/peer" rev-parse HEAD)"

printf 'complete' > "$fixture/codex-mode"
printf '0\n' > "$fixture/codex-count"
set_issue 28 "远端force-push精准移植单提交" "需求-28；生产参考 2000 行"
run_dev_loop codex 1
assert_calls 1 'set-state issue 28 in-review'
[[ ! -f "$state_dir/worktrees/issue-28/drop2.txt" ]] || fail '16f-1 错误复活了远端删除的 drop2.txt'
[[ -f "$state_dir/worktrees/issue-28/local-delta.txt" && -f "$state_dir/worktrees/issue-28/human-v2.txt" ]] \
  || fail '16f-1 未同时保留远端新提交与本地增量提交'
git -C "$state_dir/worktrees/issue-28" merge-base --is-ancestor "$new_16f1" HEAD || fail '16f-1 未移植到新远端之上'

# 16f-2. 远端 force-push + 本地有 1 条冲突新提交 -> reset + cherry-pick --no-commit 交 Dev 解冲突并正常快进推送
git -C "$fixture/peer" checkout -q -b feat/rc-fp-cp main
printf 'v1\n' > "$fixture/peer/fp-conf.txt"
git -C "$fixture/peer" add fp-conf.txt && git -C "$fixture/peer" commit -qm 'fp-cp-1'
git -C "$fixture/peer" push -q origin feat/rc-fp-cp
old_16f2="$(git -C "$fixture/peer" rev-parse HEAD)"
git -C "$fixture/repo" fetch -q origin
git -C "$fixture/repo" worktree add -q -b feat/rc-fp-cp "$state_dir/worktrees/issue-29" origin/feat/rc-fp-cp
write_sync_baseline 29 feat/rc-fp-cp "$old_16f2"
printf 'local-fp-edit\n' > "$state_dir/worktrees/issue-29/fp-conf.txt"
git -C "$state_dir/worktrees/issue-29" commit -qam 'local-fp-edit'
printf 'remote-fp-amend\n' > "$fixture/peer/fp-conf.txt"
git -C "$fixture/peer" commit -q --amend -am 'fp-cp-amended'
git -C "$fixture/peer" push -q --force origin feat/rc-fp-cp
new_16f2="$(git -C "$fixture/peer" rev-parse HEAD)"

printf 'resolve-conflict' > "$fixture/codex-mode"
printf '0\n' > "$fixture/codex-count"
set_issue 29 "远端force-push单提交冲突交Dev" "需求-29；生产参考 2000 行"
run_dev_loop codex 1
assert_calls 1 'set-state issue 29 in-review'
grep -Fq 'fp-conf.txt' "$fixture/prompt-1.txt" || fail '16f-2 未把 force-push 冲突文件注入 Dev 提示词'
git -C "$state_dir/worktrees/issue-29" merge-base --is-ancestor "$new_16f2" HEAD || fail '16f-2 未基于新远端提交推进'
grep -Fq 'local-fp-edit' "$state_dir/worktrees/issue-29/fp-conf.txt" || fail '16f-2 丢失本地增量'
grep -Fq 'remote-fp-amend' "$state_dir/worktrees/issue-29/fp-conf.txt" || fail '16f-2 丢失远端改动'

# 16g. 远端 force-push + 本地多条冲突提交 -> 不强拆，保留备份 ref 转 blocked
git -C "$fixture/peer" checkout -q -b feat/rc-fp-multi main
printf 'm1\n' > "$fixture/peer/multi.txt"
git -C "$fixture/peer" add multi.txt && git -C "$fixture/peer" commit -qm 'fp-multi-base'
git -C "$fixture/peer" push -q origin feat/rc-fp-multi
old_16g="$(git -C "$fixture/peer" rev-parse HEAD)"
git -C "$fixture/repo" fetch -q origin
git -C "$fixture/repo" worktree add -q -b feat/rc-fp-multi "$state_dir/worktrees/issue-30" origin/feat/rc-fp-multi
write_sync_baseline 30 feat/rc-fp-multi "$old_16g"
printf 'local-c1\n' > "$state_dir/worktrees/issue-30/multi.txt"
git -C "$state_dir/worktrees/issue-30" commit -qam 'local-c1'
printf 'local-c2\n' >> "$state_dir/worktrees/issue-30/multi.txt"
git -C "$state_dir/worktrees/issue-30" commit -qam 'local-c2'
printf 'remote-amend\n' > "$fixture/peer/multi.txt"
git -C "$fixture/peer" commit -q --amend -am 'fp-multi-amended'
git -C "$fixture/peer" push -q --force origin feat/rc-fp-multi

printf '0\n' > "$fixture/codex-count"
set_issue 30 "远端force-push多提交冲突阻断" "需求-30；生产参考 2000 行"
run_dev_loop codex 1
assert_calls 1 'set-state issue 30 blocked'
[[ "$(<"$fixture/codex-count")" == "0" ]] || fail '16g 多提交 force-push 冲突不应盲目启动 Codex'
git -C "$fixture/repo" for-each-ref 'refs/gongcao-backup/issue-30/' | grep -q . || fail '16g 未保留备份 ref'

# 16h-1. 推送期 non-fast-forward（远端并发正常提交无关文件）-> 自动 fetch + merge + 重推一次成功
git -C "$fixture/peer" checkout -q -b feat/rc-push-clean main
printf 'p0\n' > "$fixture/peer/p0.txt"
git -C "$fixture/peer" add p0.txt && git -C "$fixture/peer" commit -qm 'push-race-base'
git -C "$fixture/peer" push -q origin feat/rc-push-clean
old_16h1="$(git -C "$fixture/peer" rev-parse HEAD)"
git -C "$fixture/repo" fetch -q origin
git -C "$fixture/repo" worktree add -q -b feat/rc-push-clean "$state_dir/worktrees/issue-31" origin/feat/rc-push-clean
write_sync_baseline 31 feat/rc-push-clean "$old_16h1"
cat > "$fixture/race-hook.sh" <<EOF
#!/usr/bin/bash
set -euo pipefail
if [[ "\$1" == "1" ]]; then
  git -C "$fixture/peer" checkout -q feat/rc-push-clean
  printf 'remote-concurrent\n' > "$fixture/peer/remote-race.txt"
  git -C "$fixture/peer" add remote-race.txt
  git -C "$fixture/peer" commit -qm 'remote-concurrent'
  git -C "$fixture/peer" push -q origin feat/rc-push-clean
fi
EOF
chmod +x "$fixture/race-hook.sh"

printf 'push-race-clean' > "$fixture/codex-mode"
printf '0\n' > "$fixture/codex-count"
set_issue 31 "推送期无冲突自动合并重推" "需求-31；生产参考 2000 行"
run_dev_loop codex 1
assert_calls 1 'set-state issue 31 in-review'
[[ -f "$state_dir/worktrees/issue-31/remote-race.txt" && -f "$state_dir/worktrees/issue-31/local-race.txt" ]] \
  || fail '16h-1 推送期自动合并后缺少双边文件'

# 16h-2. 推送期 non-fast-forward（远端并发 force-push 无关文件）-> 自动 rebase --onto + 重推一次成功
git -C "$fixture/peer" checkout -q -b feat/rc-push-fp main
printf 'pf0\n' > "$fixture/peer/pf0.txt"
git -C "$fixture/peer" add pf0.txt && git -C "$fixture/peer" commit -qm 'push-fp-base'
printf 'pf-drop\n' > "$fixture/peer/pf-drop.txt"
git -C "$fixture/peer" add pf-drop.txt && git -C "$fixture/peer" commit -qm 'push-fp-drop'
git -C "$fixture/peer" push -q origin feat/rc-push-fp
old_16h2="$(git -C "$fixture/peer" rev-parse HEAD)"
git -C "$fixture/repo" fetch -q origin
git -C "$fixture/repo" worktree add -q -b feat/rc-push-fp "$state_dir/worktrees/issue-32" origin/feat/rc-push-fp
write_sync_baseline 32 feat/rc-push-fp "$old_16h2"
cat > "$fixture/race-hook.sh" <<EOF
#!/usr/bin/bash
set -euo pipefail
if [[ "\$1" == "1" ]]; then
  git -C "$fixture/peer" checkout -q feat/rc-push-fp
  git -C "$fixture/peer" reset -q --hard HEAD~1
  printf 'remote-fp-new\n' > "$fixture/peer/remote-fp-new.txt"
  git -C "$fixture/peer" add remote-fp-new.txt
  git -C "$fixture/peer" commit -qm 'remote-fp-new'
  git -C "$fixture/peer" push -q --force origin feat/rc-push-fp
fi
EOF
chmod +x "$fixture/race-hook.sh"

printf 'push-race-clean' > "$fixture/codex-mode"
printf '0\n' > "$fixture/codex-count"
set_issue 32 "推送期远端force-push自动移植重推" "需求-32；生产参考 2000 行"
run_dev_loop codex 1
assert_calls 1 'set-state issue 32 in-review'
[[ ! -f "$state_dir/worktrees/issue-32/pf-drop.txt" ]] || fail '16h-2 推送期 force-push 移植错误复活了 pf-drop.txt'
[[ -f "$state_dir/worktrees/issue-32/remote-fp-new.txt" && -f "$state_dir/worktrees/issue-32/local-race.txt" ]] \
  || fail '16h-2 推送期 force-push 移植后缺少预期文件'

# 16h-3. 推送期 non-fast-forward（同文件真冲突）-> 第 1 次自动回队列 changes-requested，超 MAX_REMOTE_CONFLICT_RETRIES=1 后转 blocked
git -C "$fixture/peer" checkout -q -b feat/rc-push-conf main
printf 'pc-base\n' > "$fixture/peer/race-conflict.txt"
git -C "$fixture/peer" add race-conflict.txt && git -C "$fixture/peer" commit -qm 'push-conf-base'
git -C "$fixture/peer" push -q origin feat/rc-push-conf
old_16h3="$(git -C "$fixture/peer" rev-parse HEAD)"
git -C "$fixture/repo" fetch -q origin
git -C "$fixture/repo" worktree add -q -b feat/rc-push-conf "$state_dir/worktrees/issue-33" origin/feat/rc-push-conf
write_sync_baseline 33 feat/rc-push-conf "$old_16h3"
cat > "$fixture/race-hook.sh" <<EOF
#!/usr/bin/bash
set -euo pipefail
git -C "$fixture/peer" checkout -q feat/rc-push-conf
printf 'remote-conflict-version-%s\n' "\$1" > "$fixture/peer/race-conflict.txt"
git -C "$fixture/peer" commit -qam "remote-conflict-\$1"
git -C "$fixture/peer" push -q origin feat/rc-push-conf
EOF
chmod +x "$fixture/race-hook.sh"

printf 'push-race-conflict' > "$fixture/codex-mode"
printf '0\n' > "$fixture/codex-count"
set_issue 33 "推送期内容冲突回队列与超限阻断" "需求-33；生产参考 2000 行"
MAX_REMOTE_CONFLICT_RETRIES=1 run_dev_loop codex 1
assert_calls 1 'set-state issue 33 changes-requested'
jq -e '.remote_conflict_retries == 1' "$state_dir/sessions/issue-33/remote-sync.json" >/dev/null \
  || fail '16h-3 推送冲突回队列后未递增 remote_conflict_retries'

# 第 2 轮从 changes-requested 自动接回解第 1 轮冲突，但在推送前远端再次并发修改同一文件 -> 超过上限 1 次，转 blocked
printf '[]\n' > "$fixture/issues.json"
jq -n '[{number:33, title:"推送期内容冲突回队列与超限阻断", body:"需求-33；生产参考 2000 行", url:"https://example.invalid/issues/33", state:"OPEN", labels:[{name:"agy:changes-requested"}]}]' \
  > "$fixture/changes-issues.json"
MAX_REMOTE_CONFLICT_RETRIES=1 run_dev_loop codex 1
assert_calls 1 'set-state issue 33 blocked'
rm -f "$fixture/changes-issues.json" "$fixture/race-hook.sh"

# 18. 多 worker 并发（DEV_CONCURRENCY=2 + claim.lock + issue-<N>.lock 防重抢 + 下游背压 MAX_INFLIGHT_PRS）
# 18a. 两个 worker 并发认领 #35 与 #36：验证真实并行重叠执行且每单仅认领/推进一次
jq -n '[
  {number:35, title:"并发单A", body:"需求-35；生产参考 2000 行", url:"https://example.invalid/issues/35", state:"OPEN", labels:[{name:"agy:todo"}]},
  {number:36, title:"并发单B", body:"需求-36；生产参考 2000 行", url:"https://example.invalid/issues/36", state:"OPEN", labels:[{name:"agy:todo"}]}
]' > "$fixture/issues.json"
printf 'concurrent-pair' > "$fixture/codex-mode"
rm -f "$fixture/started-issue-35" "$fixture/started-issue-36" "$fixture/concurrent-overlap"
printf '0\n' > "$fixture/sleep-w1"
printf '0\n' > "$fixture/sleep-w2"

DEV_CONCURRENCY=2 DEV_WORKER_ID=1 MOCK_SLEEPS=1 MOCK_SLEEP_FILE="$fixture/sleep-w1" \
  timeout 20s bash "$fixture/workflow/codex-issue-loop.sh" > "$fixture/w1.log" 2>&1 &
pid_w1=$!
DEV_CONCURRENCY=2 DEV_WORKER_ID=2 MOCK_SLEEPS=1 MOCK_SLEEP_FILE="$fixture/sleep-w2" \
  timeout 20s bash "$fixture/workflow/codex-issue-loop.sh" > "$fixture/w2.log" 2>&1 &
pid_w2=$!

rc_w1=0; wait "$pid_w1" || rc_w1=$?
rc_w2=0; wait "$pid_w2" || rc_w2=$?
[[ "$rc_w1" == "91" ]] || { cat "$fixture/w1.log" >&2; fail "18a worker-1 exit $rc_w1"; }
[[ "$rc_w2" == "91" ]] || { cat "$fixture/w2.log" >&2; fail "18a worker-2 exit $rc_w2"; }
[[ -f "$fixture/concurrent-overlap" ]] || { cat "$fixture/w1.log" "$fixture/w2.log" >&2; fail '18a 两个 worker 未实现真实并发执行'; }
assert_calls 1 'set-state issue 35 in-review'
assert_calls 1 'set-state issue 36 in-review'
[[ -f "$state_dir/worktrees/issue-35/work-issue-35.txt" && -f "$state_dir/worktrees/issue-36/work-issue-36.txt" ]] \
  || fail '18a 并发执行后缺少独立 worktree 产物'

# 18b. 槽位满载保护：槽位 1 与 2 均被占用时，第 3 个 DEV_CONCURRENCY=2 实例立即报错退出
(
  flock -x 9
  (
    flock -x 8
    if DEV_CONCURRENCY=2 MOCK_SLEEPS=1 timeout 10s bash "$fixture/workflow/codex-issue-loop.sh" > "$fixture/slot-full.log" 2>&1; then
      fail '18b 并发槽位已满时第 3 个实例不应启动成功'
    fi
    grep -Fq '已达并发上限 2' "$fixture/slot-full.log" || fail '18b 槽位满载报错信息不符合预期'
  ) 8>"$state_dir/issue-loop-worker-2.lock"
) 9>"$state_dir/issue-loop.lock"

# 18c. 下游背压 MAX_INFLIGHT_PRS：在途 PR 达上限时暂缓认领新 todo，但仍立即处理 changes-requested 返工
jq -n '[{number:201},{number:202}]' > "$fixture/inflight-prs.json"
printf 'complete' > "$fixture/codex-mode"
printf '0\n' > "$fixture/codex-count"
set_issue 37 "背压暂缓的新todo" "需求-37；生产参考 2000 行"
run_dev_loop codex 1 env MAX_INFLIGHT_PRS=2
[[ "$(<"$fixture/codex-count")" == "0" ]] || fail '18c 下游背压已满时不应认领新 todo'
grep -Fq '下游背压' "$fixture/loop.log" || fail '18c 未记录下游背压暂停日志'

jq -n '[{number:38, title:"背压下仍优先处理返工", body:"需求-38；生产参考 2000 行", url:"https://example.invalid/issues/38", state:"OPEN", labels:[{name:"agy:changes-requested"}]}]' \
  > "$fixture/changes-issues.json"
run_dev_loop codex 1 env MAX_INFLIGHT_PRS=2
assert_calls 1 'set-state issue 38 in-review'
rm -f "$fixture/inflight-prs.json" "$fixture/changes-issues.json"

# 19. 两档规模门禁：未写 QA 预算超 150 只触发软自查且不强求压到 150 以下；内部测试或长期 QA 超过显式硬上限，精简后仍超则交独立评审
# 19a. 纯 QA 基准单（含 “长期 QA >50 行核对，>150 行专项审查” 模板句但不构成显式 QA 预算）-> 触发 1 次软自查，自查后仍 170 行正常放行
printf 'qa-soft-self-check' > "$fixture/codex-mode"
printf '0\n' > "$fixture/codex-count"
: > "$fixture/codex-args.log"
set_issue 39 "纯QA基准单软自查放行" "长期 QA >50 行核对覆盖必要性，>150 行或明显超过产品增量专项审查，并非硬上限。；生产参考 2000 行"
run_dev_loop codex 2
assert_calls 1 'set-state issue 39 in-review'
[[ "$(<"$fixture/codex-count")" == "2" ]] || fail '19a 未写 QA 预算超 150 行应触发 1 次软自查'
grep -Fq 'resume thread-abc-123' "$fixture/codex-args.log" || fail '19a 软自查未续接原会话'
grep -Fq '不强制要求为了凑数字而强行压到默认参考阈值以下' "$fixture/prompt-2.txt" || fail '19a 软自查提示词未明确不强求硬压到默认阈值以下'

# 19b. Issue 显式给出测试估算上限 110 行（1.5x 硬上限=165 行），Dev 交 200 行且重试仅减 2 行（198 行）-> 提交精简依据进入评审
printf 'test-size-review' > "$fixture/codex-mode"
printf '0\n' > "$fixture/codex-count"
: > "$fixture/codex-args.log"
set_issue 40 "显式测试预算超硬上限拦截" "需求正文：生产参考 140–280 行，必要测试 50–110 行。"
run_dev_loop codex 2
assert_calls 1 'set-state issue 40 in-review'
[[ "$(<"$fixture/codex-count")" == "2" ]] || fail '19b 超硬上限应先续接原会话按缺口精简 1 次'
grep -Fq '硬上限（165 行），至少还需精简 35 行' "$fixture/prompt-2.txt" || fail '19b 硬上限提示词未指出精确硬上限 165 行与缺口 35 行'
grep -Fq '禁止通过删减 Issue 明确要求的必需验收覆盖' "$fixture/prompt-2.txt" || fail '19b 硬上限提示词未禁止通过删覆盖凑行数'
grep -Fq '硬上限（165 行），至少还需精简 33 行' "$state_dir/sessions/issue-40/pr-body.md" || fail '19b PR 未记录精简后的实测缺口'
grep -Fq '仍然保留 198 行测试' "$state_dir/sessions/issue-40/pr-body.md" || fail '19b PR 缺少 Dev 超限理由'

# 19c. 内部测试和长期 QA 同时超限，Dev 首次主动报告测试预算阻塞，经同会话澄清并提交完整证据后仍可送审。
printf 'test-size-self-blocked' > "$fixture/codex-mode"
printf '0\n' > "$fixture/codex-count"
set_issue 48 "内部测试与 QA 超限主动阻塞" "生产代码：280 行，内部测试：110 行，长期 QA 预算：10 行"
run_dev_loop codex 2
assert_calls 1 'set-state issue 48 in-review'
[[ "$(<"$fixture/codex-count")" == "2" ]] || fail '19c 主动报阻塞后应重试一次'
grep -Fq 'QA 维护入口/驱动新增 +20 行' "$state_dir/sessions/issue-48/pr-body.md" || fail '19c 未携带超限争议送审'

# 19d. 生产和测试同时超限时，精简后仍超则携带实测规模进入独立评审。
printf 'mixed-size-blocked' > "$fixture/codex-mode"
printf '0\n' > "$fixture/codex-count"
set_issue 47 "生产和测试同时超限" "生产代码：10 行，内部测试：110 行"
run_dev_loop codex 2
assert_calls 1 'set-state issue 47 in-review'
grep -Fq '生产代码新增 +20 行' "$state_dir/sessions/issue-47/pr-body.md" || fail '19d 混合超限未携带生产超限依据'

# 19e. 仅长期 QA 超限时，PR 同样携带实测行数进入独立评审。
printf 'qa-soft-self-check' > "$fixture/codex-mode"
printf '0\n' > "$fixture/codex-count"
set_issue 50 "长期 QA 必要覆盖" "长期 QA 预算：100 行"
run_dev_loop codex 2
assert_calls 1 'set-state issue 50 in-review'
grep -Fq 'QA 维护入口/驱动新增 +170 行' "$state_dir/sessions/issue-50/pr-body.md" || fail '19e PR 未记录长期 QA 复核依据'

# 缺失预算、全体格式错误、部分已声明预算损坏均在调用 agent 前拦截。
for budget_case in '没有规模说明' '生产代码粗估 BE 220–360、FE 100–180 行，内部测试 80–150、长期 QA 0–50、文档 25–45 行。' '生产代码：320–540 行，内部测试：待定' '生产代码：0 行' '生产代码：0 行，内部测试：0 行，长期 QA 预算：0 行'; do
  set_issue 49 "规模解析失败" "$budget_case"
  printf '0\n' > "$fixture/codex-count"
  run_dev_loop codex 1
  [[ "$(<"$fixture/codex-count")" == 0 ]] || fail '预算无效时不应启动 agent'
  grep -Fq '请在 Issue 正文逐项写整单新增行数' "$state_dir/sessions/issue-49/blocked.md" || fail '预算无效未记录阻塞原因'
done
assert_calls 5 'set-state issue 49 blocked'

# 20. 解除 blocked 后自动清空旧 codex_session_id，且返工 prompt 裁剪评审中的非阻塞建议与历次评审折叠表
meta_47="$state_dir/sessions/issue-47/meta.json"
jq '.status = "blocked"' "$meta_47" > "$meta_47.tmp" && mv "$meta_47.tmp" "$meta_47"
printf 'complete' > "$fixture/codex-mode"
printf '0\n' > "$fixture/codex-count"
: > "$fixture/codex-args.log"
cat > "$fixture/review-comment.md" <<'EOF'
### Codex 独立评审报告
#### 阻塞问题（Blocking Issues）
- **[major]** `fix-core-check` · `src/app.py:10`
  核心边界处理缺失。
#### 非阻塞建议（Non-blocking Notes）
- 历史风格建议噪音不应混入返工上下文。
<details>
<summary>历次评审记录（共 2 轮历史）</summary>
| r1 | old-sha | request_changes | old-noise |
</details>
<!-- codex-review-meta:{"head_sha":"abc123","verdict":"request_changes","blocking_issues":[{"id":"fix-core-check","severity":"major","location":"src/app.py:10","verification":"核验核心边界"}]} -->
EOF
jq -n '[{number:47, title:"解除blocked与返工裁剪测试", body:"需求正文-47；生产参考 2000 行", url:"https://example.invalid/issues/47", state:"OPEN", labels:[{name:"agy:changes-requested"}]}]' \
  > "$fixture/changes-issues.json"
run_dev_loop codex 1
if grep -Fq 'resume thread-abc-123' "$fixture/codex-args.log"; then
  fail '20 解除 blocked 后不应续接过期会话 ID'
fi
grep -Fq '核心边界处理缺失' "$fixture/prompt-1.txt" || fail '20 返工 prompt 丢失了本轮阻塞项'
if grep -Fq '历史风格建议噪音不应混入返工上下文' "$fixture/prompt-1.txt"; then
  fail '20 返工 prompt 未裁剪非阻塞建议噪音'
fi
if grep -Fq 'old-noise' "$fixture/prompt-1.txt"; then
  fail '20 返工 prompt 未裁剪历次评审历史折叠表'
fi
rm -f "$fixture/changes-issues.json" "$fixture/review-comment.md"

# 21. 连续准备 worktree 失败（例如目标分支被其他临时 worktree 占用）达到 MAX_WORKTREE_RETRIES 时带 git 诊断转 blocked，防止 60s 无限空转
mkdir -p "$state_dir/sessions/issue-41"
printf 'feat/occupied-branch\n' > "$state_dir/sessions/issue-41/branch_name"
git -C "$fixture/repo" worktree add -q -b feat/occupied-branch "$fixture/occupied-wt" main
set_issue 41 "分支被外部临时worktree占用" "需求正文-41；生产参考 2000 行"
MAX_WORKTREE_RETRIES=2 run_dev_loop codex 2
assert_calls 1 'set-state issue 41 blocked'
grep -Fq '宿主机连续 2 次准备独立 worktree 失败' "$state_dir/sessions/issue-41/blocked.md" || fail '21 blocked.md 缺少连续 worktree 失败说明'
grep -Fq 'already used by worktree' "$state_dir/sessions/issue-41/blocked.md" || fail '21 blocked.md 缺少 git 原始错误诊断'
git -C "$fixture/repo" worktree remove --force "$fixture/occupied-wt" >/dev/null 2>&1 || true

# 21b. 缺阻塞证据与超 150% 硬规模上限同时命中时合并为 1 次续接（不串行 try1->try2->try3），且 exec/resume 显式传 approval_policy="never"
printf '[]\n' > "$fixture/issues.json"
jq -n '[{number:51, title:"合并证据与硬规模单次重试", body:"需求正文-51；生产参考 200 行，必要测试 110 行。", url:"https://example.invalid/issues/51", state:"OPEN", labels:[{name:"agy:changes-requested"}]}]' \
  > "$fixture/changes-issues.json"
cat > "$fixture/review-comment.md" <<'EOF'
### Codex 独立评审报告
<!-- codex-review-meta:{"head_sha":"abc123","verdict":"request_changes","blocking_issues":[{"id":"fix-core-check","severity":"major","location":"src/app.py:10","verification":"核验核心边界"}]} -->
EOF
printf 'evidence-and-hard-size' > "$fixture/codex-mode"
printf '0\n' > "$fixture/codex-count"
: > "$fixture/codex-args.log"
run_dev_loop codex 2
assert_calls 1 'set-state issue 51 in-review'
[[ "$(<"$fixture/codex-count")" == "2" ]] || fail '21b 缺证据+超硬上限应合并为 1 次续接（共 2 次），不得串行 3 连跑'
grep -Fq 'approval_policy="never"' "$fixture/codex-args.log" || fail '21b codex exec/resume 缺少显式 -c approval_policy="never"'
grep -Fq 'model_reasoning_effort="high"' "$fixture/codex-args.log" || fail '21b changes-requested 返工未默认切换为 high 推理档位'
if grep -Fq 'model_reasoning_effort="xhigh"' "$fixture/codex-args.log"; then
  fail '21b changes-requested 返工不应继续沿用首轮 xhigh 推理档位'
fi
grep -Fq 'fix-core-check' "$fixture/prompt-2.txt" || fail '21b 合并重试提示词缺少缺失的阻塞证据'
grep -Fq '单条命令执行记录中同时核对退出码' "$fixture/prompt-1.txt" || fail '21b 首轮提示词缺少通用同命令回归证据输出约束'
grep -Fq '严禁未授权扩写共享契约（不可判即保守降级或请示）' "$fixture/prompt-1.txt" || fail '21b 首轮提示词缺少禁止未授权扩写共享契约红线'
grep -Fq '单条命令的标准输出中同时打印 test_id' "$fixture/prompt-2.txt" || fail '21b 补齐提示词缺少通用同命令回归证据输出约束'
grep -Fq '硬上限（165 行），至少还需精简 35 行' "$fixture/prompt-2.txt" || fail '21b 合并重试提示词未同步告知硬规模缺口'
grep -Fq '超预算改动复核' "$state_dir/sessions/issue-51/summary.md" || fail '21b 精简后仍超限未携带超预算复核说明送审'
rm -f "$fixture/changes-issues.json" "$fixture/review-comment.md"
printf 'complete' > "$fixture/codex-mode"

# 21c. 返工历史会话日志超过 DEV_SESSION_MAX_BYTES 时自动归档并启干净新会话（不续接臃肿 thread），同时注入上轮摘要等精简交接上下文
mkdir -p "$state_dir/sessions/issue-52"
printf 'thread-bloated-999\n' > "$state_dir/sessions/issue-52/codex_session_id"
printf '{"type":"event","payload":"%0160d"}\n' 1 > "$state_dir/sessions/issue-52/codex-events.jsonl"
printf '上轮已完成核心修复并验证 FooTest#bar 通过。\n' > "$state_dir/sessions/issue-52/summary.md"
printf '[]\n' > "$fixture/issues.json"
jq -n '[{number:52, title:"超长历史会话自动重置", body:"需求正文-52；生产参考 2000 行", url:"https://example.invalid/issues/52", state:"OPEN", labels:[{name:"agy:changes-requested"}]}]' \
  > "$fixture/changes-issues.json"
printf 'complete' > "$fixture/codex-mode"
printf '0\n' > "$fixture/codex-count"
: > "$fixture/codex-args.log"
DEV_SESSION_MAX_BYTES=100 run_dev_loop codex 1
assert_calls 1 'set-state issue 52 in-review'
archived_events=("$state_dir/sessions/issue-52"/codex-events-*-archived.jsonl)
[[ -f "${archived_events[0]}" ]] || fail '21c 超大历史会话日志未归档为 codex-events-*-archived.jsonl'
if grep -Fq 'resume thread-bloated-999' "$fixture/codex-args.log"; then
  fail '21c 超大历史会话未重置，仍尝试 resume 旧 thread'
fi
grep -Fq 'model_reasoning_effort="high"' "$fixture/codex-args.log" || fail '21c 返工重置新会话后未使用 high 推理档位'
grep -Fq '历史会话重置后的精简交接上下文' "$fixture/prompt-1.txt" || fail '21c 重置新会话未注入精简交接上下文标题'
grep -Fq '上轮已完成核心修复并验证 FooTest#bar 通过。' "$fixture/prompt-1.txt" || fail '21c 重置新会话未注入上一轮开发摘要摘录'
rm -f "$fixture/changes-issues.json"

# 21d. Agent 在 size_justification 中按规范声明 SKIP_BUDGET_SHRINK（含具体依据）可跳过硬预算二次精简重试，同时保留超预算复核说明给 Review；敷衍理由不得跳过
set_issue 53 "规范声明跳过硬预算二次精简" "需求正文-53；生产参考 200 行，必要测试 110 行。"
printf 'skip-hard-size-valid' > "$fixture/codex-mode"
printf '0\n' > "$fixture/codex-count"
run_dev_loop codex 1
assert_calls 1 'set-state issue 53 in-review'
[[ "$(<"$fixture/codex-count")" == "1" ]] || fail '21d 规范声明 SKIP_BUDGET_SHRINK 时不应强制触发第 2 次精简重试'
grep -Fq 'SKIP_BUDGET_SHRINK:' "$fixture/prompt-1.txt" || fail '21d 提示词缺少 SKIP_BUDGET_SHRINK 规范说明'
grep -Fq '超预算改动复核' "$state_dir/sessions/issue-53/summary.md" || fail '21d 跳过二次精简后仍须在 summary.md 保留超预算改动复核明细'
grep -Fq '硬上限（165 行），至少还需精简 35 行' "$state_dir/sessions/issue-53/summary.md" || fail '21d summary.md 缺少实测超限明细'
grep -Fq 'SKIP_BUDGET_SHRINK:' "$state_dir/sessions/issue-53/summary.md" || fail '21d summary.md 缺少 Agent 跳过依据供 Review 审查'

set_issue 54 "敷衍跳过声明不得绕过硬预算检查" "需求正文-54；生产参考 200 行，必要测试 110 行。"
printf 'skip-hard-size-trivial' > "$fixture/codex-mode"
printf '0\n' > "$fixture/codex-count"
run_dev_loop codex 2
assert_calls 1 'set-state issue 54 in-review'
[[ "$(<"$fixture/codex-count")" == "2" ]] || fail '21d 敷衍的 SKIP_BUDGET_SHRINK: ok 不得跳过硬预算精简重试'
printf 'complete' > "$fixture/codex-mode"

# 21e. 项目专属规则目录（projects/<repo_slug>/）在 Dev 阶段仅注入 common.md 与 dev.md（不混入 review.md）
mkdir -p "$fixture/workflow/projects/example__issue-fixture" "$fixture/home/projects/example__issue-fixture"
printf 'DEV_COMMON_PROJECT_RULE\n' > "$fixture/workflow/projects/example__issue-fixture/common.md"
printf 'DEV_STAGE_PROJECT_RULE\n' > "$fixture/workflow/projects/example__issue-fixture/dev.md"
printf 'DEV_LOCAL_OVERRIDE_RULE\n' > "$fixture/home/projects/example__issue-fixture/dev.md"
printf 'REVIEW_ONLY_SHOULD_NOT_APPEAR\n' > "$fixture/workflow/projects/example__issue-fixture/review.md"
set_issue 55 "验证 Dev 注入项目专属规则" "需求正文-55；生产参考 2000 行"
printf '0\n' > "$fixture/codex-count"
run_dev_loop codex 1
assert_calls 1 'set-state issue 55 in-review'
grep -Fq '## 项目专属规则（example__issue-fixture · dev）' "$fixture/prompt-1.txt" || fail '21e Dev 提示词未注入项目专属规则区块'
grep -Fq 'DEV_COMMON_PROJECT_RULE' "$fixture/prompt-1.txt" || fail '21e Dev 提示词缺少 common.md'
grep -Fq 'DEV_STAGE_PROJECT_RULE' "$fixture/prompt-1.txt" || fail '21e Dev 提示词缺少 dev.md'
grep -Fq 'DEV_LOCAL_OVERRIDE_RULE' "$fixture/prompt-1.txt" || fail '21e Dev 提示词缺少本机私有覆写'
if grep -Fq 'REVIEW_ONLY_SHOULD_NOT_APPEAR' "$fixture/prompt-1.txt"; then
  fail '21e Dev 提示词不应混入 review.md'
fi
rm -rf "$fixture/workflow/projects" "$fixture/home/projects"

# Exercise the AirDB Dev handoff through the normal worker entry point.
export REPO=simonjiao/airdb
state_dir="$GONGCAO_HOME/state/simonjiao__airdb"
jq -n '{WORKSPACE_USER:"dev",WORKSPACE_PASSWORD:"test",QA_CATALOG_VIEWER_USER:"view",QA_CATALOG_VIEWER_PASSWORD:"test",SOURCE_PASSWORD:"test"}' > "$fixture/lite-credentials.json"
cat > "$fixture/bin/docker" <<'EOF'
#!/usr/bin/env bash
set -eu
if [[ "$*" == *"--entrypoint mvn"* ]]; then
  [[ "$*" == *"--network none"* ]] || exit 11
  [[ "$*" == *" -o "* ]] || exit 12
  [[ "$*" == *"-Dsurefire.failIfNoSpecifiedTests=true"* ]] || exit 13
  printf '%s\n' "$*" >> "$MOCK_DIR/docker-surefire.log"
  if [[ "${MOCK_SUREFIRE_FAIL:-0}" == 1 ]]; then
    printf '[ERROR] Tests run: 2, Failures: 1, Errors: 0, Skipped: 0\n[INFO] BUILD FAILURE\n'
    exit 1
  fi
  printf '[INFO] Tests run: 2, Failures: 0, Errors: 0, Skipped: 0\n[INFO] BUILD SUCCESS\n'
  exit 0
fi
grep -Fq 'changed API returns expected value' || exit 2
if [[ "${MOCK_CASE_FAIL:-0}" == 1 ]]; then
  printf 'not ok 1 - changed API returns expected value\n# pass 0\n# fail 1\n'
  exit 1
fi
printf 'ok 1 - changed API returns expected value\n# pass 1\n# fail 0\n'
EOF
chmod +x "$fixture/bin/docker"
mkdir -p "$fixture/repo/qa"
cat > "$fixture/repo/qa/dev-lite.sh" <<'EOF'
#!/usr/bin/env bash
set -eu
echo "$DEV_LITE_ID $1" >> "$MOCK_DIR/lite-actions"
case "$1" in
  up)
    jq -n --arg sha "$(git rev-parse HEAD)" --arg dir "$PWD" --arg id "$DEV_LITE_ID" \
      '{phase:"READY",sourceHead:$sha,worktree:$dir,instance:$id,dirty:false,
        credentials:(env.MOCK_DIR + "/lite-credentials.json"),containers:{frontend:{id:("a"*64)}},
        backendChangesPending:false,frontendDependenciesPending:(env.MOCK_LITE_PENDING == "1")}'
    ;;
  stop) exit 0 ;;
  *) exit 1 ;;
esac
EOF
chmod +x "$fixture/repo/qa/dev-lite.sh"
git -C "$fixture/repo" add qa/dev-lite.sh
git -C "$fixture/repo" commit -qm 'fixture: dev lite'
git -C "$fixture/repo" push -q origin main
set_issue 42 "Dev Lite 通过" "验证开发交接；生产参考 2000 行"
run_dev_loop codex 1
assert_calls 1 'set-state issue 42 in-review'
grep -Fq 'Dev Lite 通过' "$state_dir/sessions/issue-42/pr-body.md" || fail 'PR 缺少 Dev Lite 结果'
set_issue 43 "Dev Lite 有待构建改动" "验证阻塞交接；生产参考 2000 行"
run_dev_loop codex 1 env MOCK_LITE_PENDING=1
assert_calls 1 'set-state issue 43 changes-requested'
assert_calls 0 'set-state issue 43 blocked'
assert_calls 0 'set-state issue 43 in-review'
[[ ! -e "$state_dir/sessions/issue-43/pr-body.md" ]] || fail '轻量 QA 未通过仍准备了 PR'

set_issue 44 "Lite 业务断言失败" "修复后重新验证；生产参考 2000 行"
run_dev_loop codex 1 env MOCK_CASE_FAIL=1
assert_calls 1 'set-state issue 44 changes-requested'
assert_calls 0 'set-state issue 44 in-review'
[[ ! -s "$state_dir/sessions/issue-44/blocked.md" ]] || fail '空阻塞原因应写成空文件'
printf ' \t\n' > "$state_dir/sessions/issue-44/blocked.md"
: > "$fixture/codex-args.log"
jq 'map(.labels=[{name:"agy:changes-requested"}])' "$fixture/issues.json" > "$fixture/changes-issues.json"
run_dev_loop codex 1
grep -Fq 'resume thread-abc-123' "$fixture/codex-args.log" || fail '空白 blocked.md 不应清空返工会话'
assert_calls 1 'set-state issue 44 in-review'
grep -Fq '上轮轻量 QA 返工反馈' "$state_dir/sessions/issue-44/prompt.md" || fail 'Dev did not receive Lite failure diagnostics'
[[ "$(grep '^gongcao-dev-44 ' "$fixture/lite-actions")" == $'gongcao-dev-44 up\ngongcao-dev-44 stop\ngongcao-dev-44 up\ngongcao-dev-44 stop' ]] || fail '返工两轮应复用同一 Lite 实例，每轮停止服务并保留卷'
rm "$fixture/changes-issues.json"
set_issue 45 "Dev 漏交 Lite 用例" "要求实际运行用例；生产参考 2000 行"
run_dev_loop codex 1 env MOCK_NO_CASES=1
assert_calls 1 'set-state issue 45 changes-requested'
assert_calls 0 'set-state issue 45 in-review'

# 23. 授权维护者评论提取（lib/owner-notes.sh）：合并 Issue + PR 评论、按时间排序、过滤机器人标记与非授权评论
bash -c '
  set -euo pipefail
  source "'"$repo_dir"'/lib/owner-notes.sh"
  issue_c='\''[
    {"author":"owner1","author_association":"OWNER","body":"<!-- codex-review-comment -->\nauto review","updated_at":"2026-12-07T01:00:00Z"},
    {"author":"stranger","author_association":"NONE","body":"untrusted comment","updated_at":"2026-12-07T01:30:00Z"},
    {"author":"owner1","author_association":"OWNER","body":"Owner ruling on Issue: Option A approved","updated_at":"2026-12-07T02:00:00Z"}
  ]'\''
  pr_c='\''[
    {"author":"maint1","author_association":"MEMBER","body":"PR follow-up guidance","updated_at":"2026-12-07T02:05:00Z"},
    {"author":"owner1","author_association":"OWNER","body":"<!-- agy-status-comment -->\nstatus","updated_at":"2026-12-07T02:10:00Z"}
  ]'\''
  out="$(extract_owner_notes_md jq "$issue_c" "$pr_c")"
  grep -Fq "Owner ruling on Issue: Option A approved" <<<"$out"
  grep -Fq "PR follow-up guidance" <<<"$out"
  ! grep -Fq "untrusted comment" <<<"$out"
  ! grep -Fq "auto review" <<<"$out"
  ! grep -Fq "agy-status-comment" <<<"$out"
  line_issue="$(grep -n "Owner ruling on Issue" <<<"$out" | cut -d: -f1)"
  line_pr="$(grep -n "PR follow-up guidance" <<<"$out" | cut -d: -f1)"
  (( line_issue < line_pr ))
' || fail 'owner-notes 授权评论提取校验失败'

# 24. Dev Lite 隔离回环 Surefire 门禁：选择器校验、离线仅回环容器执行、通过归档与失败退回
mkdir -p "$fixture/repo/backend" "$fixture/m2"
printf '<project/>\n' > "$fixture/repo/backend/pom.xml"
git -C "$fixture/repo" add backend/pom.xml
git -C "$fixture/repo" commit -qm 'fixture: backend pom'
git -C "$fixture/repo" push -q origin main

bash -c '
  set -euo pipefail
  source "'"$repo_dir"'/lib/dev-lite-gate.sh"
  tmp="$(mktemp)"
  trap '\''rm -f "$tmp"'\'' EXIT
  printf "  DsBatchPublisherTest#passiveScheduleChecksKeepIntentAndRequireFreshProcessVerification \n\ncn.dataworkspace.graph.DsBatchPublisherTest#a+b\nDsBatchPublisherTest#passiveScheduleChecksKeepIntentAndRequireFreshProcessVerification\n" > "$tmp"
  got="$(parse_dev_lite_surefire_selectors "$tmp")"
  [[ "$got" == "DsBatchPublisherTest#passiveScheduleChecksKeepIntentAndRequireFreshProcessVerification,cn.dataworkspace.graph.DsBatchPublisherTest#a+b" ]]
  for bad in "-Dtest=Foo" "Foo;id" "Foo bar" "../Foo" "Foo*" "Foo#bar#baz"; do
    printf "%s\n" "$bad" > "$tmp"
    if parse_dev_lite_surefire_selectors "$tmp" >/dev/null 2>&1; then
      exit 1
    fi
  done
' || fail '24a Dev Lite Surefire 选择器校验失败'

: > "$fixture/docker-surefire.log"
set_issue 56 "Dev Lite 回环 Surefire 通过" "验证宿主机回环单测；生产参考 2000 行"
run_dev_loop codex 1 env DEV_LITE_SUREFIRE_M2="$fixture/m2" MOCK_SUREFIRE_SELECTORS="DsBatchPublisherTest#passiveScheduleChecksKeepIntentAndRequireFreshProcessVerification"
assert_calls 1 'set-state issue 56 in-review'
grep -Fq -- '-Dtest=DsBatchPublisherTest#passiveScheduleChecksKeepIntentAndRequireFreshProcessVerification' "$fixture/docker-surefire.log" || fail '24b 未在离线隔离容器执行指定 Surefire 选择器'
grep -Fq '宿主机隔离回环 Surefire 通过' "$state_dir/sessions/issue-56/pr-body.md" || fail '24b PR 正文缺少宿主机 Surefire 通过摘要'
sha_56="$(git -C "$state_dir/worktrees/issue-56" rev-parse HEAD)"
bash -c '
  set -euo pipefail
  JQ_BIN=jq
  source "'"$repo_dir"'/lib/dev-lite-gate.sh"
  cases="$(dev_lite_review_cases "'"$state_dir"'/sessions/issue-56" 56 "'"$sha_56"'")"
  log="${cases%.test.mjs}-'"$sha_56"'.surefire.log"
  dev_lite_surefire_passed "$log"
' || fail '24b Review 未能核验固定 SHA 的 Surefire 归档日志'

set_issue 57 "Dev Lite 回环 Surefire 失败" "验证失败退回 Dev；生产参考 2000 行"
run_dev_loop codex 1 env DEV_LITE_SUREFIRE_M2="$fixture/m2" MOCK_SUREFIRE_SELECTORS="DsBatchPublisherTest#passiveScheduleChecksKeepIntentAndRequireFreshProcessVerification" MOCK_SUREFIRE_FAIL=1
assert_calls 1 'set-state issue 57 changes-requested'
assert_calls 0 'set-state issue 57 in-review'
grep -Fq '.surefire.log' "$state_dir/sessions/issue-57/dev-lite-rework.md" || fail '24c Surefire 失败返工反馈缺少日志路径'

: > "$fixture/docker-surefire.log"
set_issue 58 "Dev Lite 回环 Surefire 非法选择器拒绝" "验证注入拒绝；生产参考 2000 行"
run_dev_loop codex 1 env DEV_LITE_SUREFIRE_M2="$fixture/m2" MOCK_SUREFIRE_SELECTORS="DsBatchPublisherTest;rm -rf /"
assert_calls 1 'set-state issue 58 changes-requested'
assert_calls 0 'set-state issue 58 in-review'
[[ ! -s "$fixture/docker-surefire.log" ]] || fail '24d 非法选择器不应触发 docker maven 执行'

# 25. Dev Gate Hook（TAIL_BIN 解析）：失败返工与成功无摘要均能正确提取日志摘录
set_issue 59 "Dev Gate Hook 失败摘录" "验证失败返工日志；生产参考 2000 行"
run_dev_loop codex 1 env DEV_GATE_MODE=hook DEV_GATE_CMD='printf "hook-fail-line-1\nhook-fail-detail\n"; exit 1'
assert_calls 1 'set-state issue 59 changes-requested'
assert_calls 0 'set-state issue 59 in-review'
grep -Fq 'hook-fail-detail' "$state_dir/sessions/issue-59/dev-gate-rework.md" || fail '25a Dev Gate 失败返工反馈缺少日志尾摘录'

set_issue 60 "Dev Gate Hook 成功无摘要摘录" "验证成功无摘要日志；生产参考 2000 行"
run_dev_loop codex 1 env DEV_GATE_MODE=hook DEV_GATE_CMD='printf "hook-ok-line-1\nhook-ok-tail-detail\n"; exit 0'
assert_calls 1 'set-state issue 60 in-review'
grep -Fq 'hook-ok-tail-detail' "$state_dir/sessions/issue-60/pr-body.md" || fail '25b Dev Gate 成功无摘要时 PR 正文缺少日志尾摘录'

printf 'issue loop tests passed\n'
