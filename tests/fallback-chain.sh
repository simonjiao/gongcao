#!/usr/bin/bash
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/lib/clean-env.sh"
unset ONCE ONCE_IDLE_EXIT_CODE POOL_WORKER_ID 2>/dev/null || true

repo_dir="$(cd -- "${BASH_SOURCE[0]%/*}/.." && pwd)"
fixture="$(mktemp -d)"
trap 'rm -rf -- "$fixture"' EXIT

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
assert_eq() { [[ "$1" == "$2" ]] || fail "${3:-mismatch}: want=[$1] got=[$2]"; }
assert_contains() { [[ "$1" == *"$2"* ]] || fail "${3:-missing}: [$2] not in: $1"; }

mkdir -p "$fixture/bin" "$fixture/wf/lib" "$fixture/home/agy/.gemini" "$fixture/home/codex-review"
cp "$repo_dir"/*.sh "$fixture/wf/"
cp "$repo_dir"/lib/*.sh "$fixture/wf/lib/"
for m in "$repo_dir"/*.jq "$repo_dir"/lib/*.jq; do
  [[ -f "$m" ]] && cp "$m" "$fixture/wf/$( [[ "$m" == */lib/* ]] && printf 'lib/' )$(basename "$m")"
done

git init -q -b main "$fixture/repo"
git -C "$fixture/repo" config user.name Test
git -C "$fixture/repo" config user.email test@example.invalid
git -C "$fixture/repo" commit -qm initial --allow-empty
git clone -q --bare "$fixture/repo" "$fixture/origin"
git -C "$fixture/repo" remote add origin "$fixture/origin"
SHA="$(git -C "$fixture/repo" rev-parse HEAD)"

export MOCK_DIR="$fixture" REPO_DIR="$fixture/repo" REPO="acme/fb-demo" TASK_BACKEND=github
export GONGCAO_HOME="$fixture/home" PATH="$fixture/bin:$PATH"
export INIT_LABELS=0 POLL_INTERVAL=1 DRY_RUN=0 AUTO_MERGE=0 QUOTA_DEFAULT_WAIT_SEC=180
export AUTO_RELOAD_ENABLED=0 ONCE=1 ONCE_IDLE_EXIT_CODE=10 GLOBAL_MAX_AGENTS=0

jq -n --arg sha "$SHA" '[{number:7,title:"FB PR",body:"Closes #42",url:"https://example.invalid/pull/7",
  headRefName:"main",baseRefName:"main",headRefOid:$sha,mergeable:"MERGEABLE",updatedAt:"t1",
  isDraft:false,labels:[{name:"agy:e2e-skipped"}]}]' > "$fixture/pr.json"
jq -n '{number:42,title:"Issue 42",body:"Demo",state:"OPEN",labels:[]}' > "$fixture/issue.json"
jq -n '{verdict:"approve",summary:"ok",e2e_decision:"skip_not_needed",e2e_decision_reason:"docs only",
  e2e_checks:[],e2e_plan:[],requires_human_decision:false,requirements_coverage:[],
  previous_blocker_dispositions:[],non_blocking_notes:[],blocking_issues:[]}' > "$fixture/verdict.json"
jq -n '{verdict:"merge",summary:"fg ok",merge_method:"merge",merge_method_reason:"default",
  pr_title:"feat: fb",pr_body:"Closes #42",issue_closing_note:"done",
  audit_checks:[],blocking_issues:[],non_blocking_notes:[],follow_up_issues:[],queue_next_issues:[]}' > "$fixture/final.json"
printf '<!-- codex-review-meta:{"head_sha":"%s","verdict":"approve","e2e_decision":"skip_not_needed","e2e_reused_sha":"","e2e_checks":[]} -->\n' "$SHA" > "$fixture/review-meta-comment"

cat > "$fixture/wf/gh-state.sh" <<'EOF'
#!/usr/bin/bash
set -euo pipefail
case "$*" in
  'list-prs '*) cat "$MOCK_DIR/pr.json" ;;
  'get-pr 7') jq '.[0]' "$MOCK_DIR/pr.json" ;;
  'get-issue '*) cat "$MOCK_DIR/issue.json" ;;
  'get-comment pr 7 <!-- codex-review-comment -->') [[ -f "$MOCK_DIR/review-meta-comment" ]] && cat "$MOCK_DIR/review-meta-comment" ;;
  'get-comment '*|'get-pr-diff '*) ;;
  'get-pr-checks '*|'list-open-issues '*) printf '[]\n' ;;
  'get-repo-merge-settings') printf '{"allow_merge_commit":true,"allow_squash_merge":true,"allow_rebase_merge":false}\n' ;;
  'comment '*) cat >/dev/null ;;
  'update-pr '*|'set-state '*) ;;
  *) printf 'Unexpected gh-state call: %s\n' "$*" >&2; exit 98 ;;
esac
EOF
chmod +x "$fixture/wf/gh-state.sh"

cat > "$fixture/bin/agy" <<'EOF'
#!/usr/bin/bash
set -euo pipefail
model=""; effort=""; schema=""
while (( $# > 0 )); do
  case "$1" in
    --model) model="$2"; shift 2 ;;
    --effort) effort="$2"; shift 2 ;;
    --json-schema) schema="$2"; shift 2 ;;
    *) shift ;;
  esac
done
printf 'agy:%s\n' "$model" >> "$MOCK_DIR/calls"
printf '%s:%s\n' "$model" "$effort" >> "$MOCK_DIR/agy-efforts"
if [[ ",${MOCK_AGY_QUOTA_MODELS:-}," == *",${model},"* ]]; then
  printf 'Error: HTTP 429 resource_exhausted rate limit reached\n' >&2
  printf '{"event":"result","result":{"status":"ERROR","response":"quota exceeded"}}\n'
  exit 1
fi
if [[ "${MOCK_AGY_FAIL_MODEL:-}" == "$model" ]]; then
  printf 'Error: unexpected syntax error\n' >&2
  exit 7
fi
payload="$(cat "$MOCK_DIR/verdict.json")"
[[ "$schema" == *final* ]] && payload="$(cat "$MOCK_DIR/final.json")"
printf '{"event":"init","conversation_id":"c1"}\n'
jq -nc --argjson obj "$payload" '{"event":"result","result":{"status":"SUCCESS","structured_output":$obj}}'
EOF
chmod +x "$fixture/bin/agy"

cat > "$fixture/bin/codex" <<'EOF'
#!/usr/bin/bash
set -euo pipefail
expected_home="$(cd -- "${CODEX_REVIEW_HOME:-$GONGCAO_HOME/codex-review}" && pwd -P)"
[[ "${CODEX_HOME:-}" == "$expected_home" ]] || { printf 'bad CODEX_HOME=%s\n' "${CODEX_HOME:-}" >&2; exit 97; }
[[ -n "${TMUX_TMPDIR:-}" && -d "${TMUX_TMPDIR}" && "${PATH}" == *"${TMUX_TMPDIR}/bin"* ]] || { printf 'missing tmux guard\n' >&2; exit 96; }
model=""; effort=""; out=""; sandbox=""; schema=""
while (( $# > 0 )); do
  case "$1" in
    -m) model="$2"; shift 2 ;;
    -s) sandbox="$2"; shift 2 ;;
    --output-schema) schema="$2"; shift 2 ;;
    -o) out="$2"; shift 2 ;;
    -c) [[ "$2" == model_reasoning_effort=* ]] && effort="${2#model_reasoning_effort=}" && effort="${effort//\"/}"; shift 2 ;;
    *) shift ;;
  esac
done
cat >/dev/null
printf 'codex:%s:%s\n' "$model" "$effort" >> "$MOCK_DIR/calls"
printf 'sandbox=%s schema=%s\n' "$sandbox" "$schema" > "$MOCK_DIR/last-codex-args"
if [[ "${MOCK_CODEX_QUOTA:-0}" == "1" ]]; then
  printf 'Error: HTTP 429 usage limit exceeded\n' >&2
  exit 1
fi
src="$MOCK_DIR/verdict.json"
[[ "$schema" == *final* ]] && src="$MOCK_DIR/final.json"
cp "$src" "$out"
printf '{"type":"turn.completed"}\n'
EOF
chmod +x "$fixture/bin/codex"

clear_quotas() { rm -rf "$fixture/home/quota"; : > "$fixture/calls"; : > "$fixture/agy-efforts"; }
quota_ep() {
  GONGCAO_HOME="$fixture/home" bash -c 'source "$1/lib/global-guard.sh"; global_quota_get_reset_epoch "$2" "$3"' _ "$fixture/wf" "$1" "$2"
}
calls_csv() { paste -sd, "$fixture/calls" 2>/dev/null || true; }

# 0. 降级链解析与兼容性验证
assert_eq "codex:gpt-6.3-astra:high,agy:gemini-4-neon-high" \
  "$(bash -c 'source "$1/lib/agy-runner.sh"; resolve_stage_fallback_chain agy REVIEW_FALLBACK_CHAIN' _ "$fixture/wf")" \
  "default agy review chain"
assert_eq "" \
  "$(REVIEW_FALLBACK_CHAIN=none bash -c 'source "$1/lib/agy-runner.sh"; resolve_stage_fallback_chain agy REVIEW_FALLBACK_CHAIN' _ "$fixture/wf")" \
  "REVIEW_FALLBACK_CHAIN=none"
assert_eq "" \
  "$(AGY_FALLBACK_CHAIN=none bash -c 'source "$1/lib/agy-runner.sh"; resolve_stage_fallback_chain agy FINAL_GATE_FALLBACK_CHAIN' _ "$fixture/wf")" \
  "AGY_FALLBACK_CHAIN=none"
assert_eq "" \
  "$(AGY_FALLBACK_MODEL=none bash -c 'source "$1/lib/agy-runner.sh"; resolve_stage_fallback_chain agy REVIEW_FALLBACK_CHAIN' _ "$fixture/wf")" \
  "legacy AGY_FALLBACK_MODEL=none"
assert_eq "agy:custom-gem" \
  "$(AGY_FALLBACK_MODEL=custom-gem bash -c 'source "$1/lib/agy-runner.sh"; resolve_stage_fallback_chain agy REVIEW_FALLBACK_CHAIN' _ "$fixture/wf")" \
  "legacy custom AGY_FALLBACK_MODEL"

# 1. Review: agy 主模型 429 -> 降级 codex:gpt-6.3-astra (high) 成功，不进入冷却
clear_quotas
st="$fixture/st-rev1"
MOCK_AGY_QUOTA_MODELS="claude-sonnet-5-5-high" STATE_ROOT="$st" REVIEW_ENGINE=agy bash "$fixture/wf/review-loop.sh" --once >/dev/null
assert_eq "agy:claude-sonnet-5-5-high,codex:gpt-6.3-astra:high" "$(calls_csv)" "rev1 call order"
assert_contains "$(cat "$fixture/last-codex-args")" "sandbox=read-only" "rev1 codex read-only"
assert_contains "$(cat "$st/reviews/pr-7/review-comment.md")" "### Codex 独立评审报告" "rev1 heading"
assert_contains "$(cat "$st/reviews/pr-7/review-comment.md")" '| 评审模型 | `codex:gpt-6.3-astra (high)` |' "rev1 comment model"
grep -Fq '"engine":"codex","model":"codex:gpt-6.3-astra (high)"' "$st/reviews/pr-7/review-comment.md" || fail "rev1 review_meta missing actual model"
jq -e '.engine == "codex" and .model == "codex:gpt-6.3-astra (high)" and .reasoning_effort == "high"' "$st/reviews/pr-7/meta.json" >/dev/null || fail "rev1 meta.json mismatch"
assert_contains "$(cat "$st/activity.log")" "[model=codex:gpt-6.3-astra (high)]" "rev1 activity.log model"
jq -eRs -L "$fixture/wf/lib" 'include "eval-metrics"; split("\n") | map(select(length>0) | parse_activity_line) | .[0] | .stage == "codex-review" and .pr == 7 and .issue == 42 and .round == 1 and .outcome == "approve" and .target_state == "agy:e2e-skipped" and (.duration_sec != null)' "$st/activity.log" >/dev/null || fail "rev1 activity.log broke eval-metrics.jq"
compgen -G "$st/reviews/pr-7/events-*.primary-quota.jsonl" >/dev/null || fail "rev1 missing primary-quota diagnostic"
assert_eq "0" "$(quota_ep agy "$fixture/home/agy")" "rev1 agy must not enter cooldown"
assert_eq "0" "$(quota_ep codex "$fixture/home/codex-review")" "rev1 codex must not enter cooldown"

# 2. Review: 带非空 AGY_EFFORT=medium 时主模型 429 + codex 429 -> 二级降级 agy:gemini-4-neon-high（无 effort）不泄漏主 effort
clear_quotas
st="$fixture/st-rev2"
AGY_EFFORT=medium MOCK_AGY_QUOTA_MODELS="claude-sonnet-5-5-high" MOCK_CODEX_QUOTA=1 STATE_ROOT="$st" REVIEW_ENGINE=agy bash "$fixture/wf/review-loop.sh" --once >/dev/null
assert_eq "agy:claude-sonnet-5-5-high,codex:gpt-6.3-astra:high,agy:gemini-4-neon-high" "$(calls_csv)" "rev2 call order"
assert_eq "claude-sonnet-5-5-high:medium,gemini-4-neon-high:" "$(paste -sd, "$fixture/agy-efforts")" "rev2 fallback must not pass primary effort"
assert_contains "$(cat "$st/reviews/pr-7/review-comment.md")" '| 评审模型 | `agy:gemini-4-neon-high` |' "rev2 comment model"
grep -Fq '"engine":"agy","model":"agy:gemini-4-neon-high"' "$st/reviews/pr-7/review-comment.md" || fail "rev2 review_meta leaked effort"
jq -e '.engine == "agy" and .model == "agy:gemini-4-neon-high" and .reasoning_effort == ""' "$st/reviews/pr-7/meta.json" >/dev/null || fail "rev2 meta.json mismatch"
assert_contains "$(cat "$st/activity.log")" "[model=agy:gemini-4-neon-high]" "rev2 activity.log model"
compgen -G "$st/reviews/pr-7/events-*.primary-quota.jsonl" >/dev/null || fail "rev2 missing primary-quota"
compgen -G "$st/reviews/pr-7/events-*.fallback-1-quota.jsonl" >/dev/null || fail "rev2 missing fallback-1-quota"
assert_eq "0" "$(quota_ep agy "$fixture/home/agy")" "rev2 no agy cooldown"
assert_eq "0" "$(quota_ep codex "$fixture/home/codex-review")" "rev2 no codex cooldown"

# 2b. Review: 省略模型名的降级项 codex::high 应回显 codex:(默认) (high)，不得混入主模型名
clear_quotas
st="$fixture/st-rev2b"
REVIEW_FALLBACK_CHAIN="codex::high" MOCK_AGY_QUOTA_MODELS="claude-sonnet-5-5-high" STATE_ROOT="$st" REVIEW_ENGINE=agy bash "$fixture/wf/review-loop.sh" --once >/dev/null
assert_eq "agy:claude-sonnet-5-5-high,codex::high" "$(calls_csv)" "rev2b call order"
assert_contains "$(cat "$st/reviews/pr-7/review-comment.md")" '| 评审模型 | `codex:(默认) (high)` |' "rev2b omitted model label"
grep -Fq '"engine":"codex","model":"codex:(默认) (high)"' "$st/reviews/pr-7/review-comment.md" || fail "rev2b review_meta leaked primary model"
jq -e '.engine == "codex" and .model == "codex:(默认) (high)" and .reasoning_effort == "high"' "$st/reviews/pr-7/meta.json" >/dev/null || fail "rev2b meta.json mismatch"
assert_contains "$(cat "$st/activity.log")" "[model=codex:(默认) (high)]" "rev2b activity.log model"

# 3a. Review: CODEX_REVIEW_HOME 未初始化 -> 自动跳过 codex 直达 agy:gemini-4-neon-high
clear_quotas
st="$fixture/st-rev3a"
MOCK_AGY_QUOTA_MODELS="claude-sonnet-5-5-high" CODEX_REVIEW_HOME="$fixture/missing-codex-home" STATE_ROOT="$st" REVIEW_ENGINE=agy bash "$fixture/wf/review-loop.sh" --once >/dev/null
assert_eq "agy:claude-sonnet-5-5-high,agy:gemini-4-neon-high" "$(calls_csv)" "rev3a skip uninitialized codex"

# 3b. Review: codex 冷却中 -> 自动跳过 codex 直达 agy:gemini-4-neon-high
clear_quotas
future_ep=$(( $(date '+%s') + 300 ))
GONGCAO_HOME="$fixture/home" bash -c 'source "$1/lib/global-guard.sh"; global_quota_record codex "$2" "$3"' _ "$fixture/wf" "$fixture/home/codex-review" "$future_ep"
st="$fixture/st-rev3b"
MOCK_AGY_QUOTA_MODELS="claude-sonnet-5-5-high" STATE_ROOT="$st" REVIEW_ENGINE=agy bash "$fixture/wf/review-loop.sh" --once >/dev/null
assert_eq "agy:claude-sonnet-5-5-high,agy:gemini-4-neon-high" "$(calls_csv)" "rev3b skip cooled codex"

# 3c. Review: agy 已全局冷却但 codex 可用 -> 直接跳过 agy 执行 codex
clear_quotas
GONGCAO_HOME="$fixture/home" bash -c 'source "$1/lib/global-guard.sh"; global_quota_record agy "$2" "$3"' _ "$fixture/wf" "$fixture/home/agy" "$future_ep"
st="$fixture/st-rev3c"
STATE_ROOT="$st" REVIEW_ENGINE=agy bash "$fixture/wf/review-loop.sh" --once >/dev/null
assert_eq "codex:gpt-6.3-astra:high" "$(calls_csv)" "rev3c skip cooled agy directly to codex"
assert_contains "$(cat "$st/reviews/pr-7/review-comment.md")" '| 评审模型 | `codex:gpt-6.3-astra (high)` |' "rev3c comment model"

# 4. Review: 三级全部 429 -> 记录冷却并退出，下次直接冷却跳过不再调用任何引擎
clear_quotas
st="$fixture/st-rev4"
rc=0
MOCK_AGY_QUOTA_MODELS="claude-sonnet-5-5-high,gemini-4-neon-high" MOCK_CODEX_QUOTA=1 STATE_ROOT="$st" REVIEW_ENGINE=agy bash "$fixture/wf/review-loop.sh" --once >/dev/null 2>&1 || rc=$?
assert_eq "10" "$rc" "rev4 all-429 exit code"
assert_eq "agy:claude-sonnet-5-5-high,codex:gpt-6.3-astra:high,agy:gemini-4-neon-high" "$(calls_csv)" "rev4 tried all 3 levels"
(( $(quota_ep agy "$fixture/home/agy") > 0 )) || fail "rev4 agy cooldown must be recorded"
(( $(quota_ep codex "$fixture/home/codex-review") > 0 )) || fail "rev4 codex cooldown must be recorded"
: > "$fixture/calls"; rc=0
STATE_ROOT="$st" REVIEW_ENGINE=agy bash "$fixture/wf/review-loop.sh" --once >/dev/null 2>&1 || rc=$?
assert_eq "10" "$rc" "rev4 second run cooled exit"
assert_eq "" "$(calls_csv)" "rev4 second run must not invoke any engine while all cooled"

# 5. Review: REVIEW_FALLBACK_CHAIN=none 禁用降级；非限流错误不降级
clear_quotas
st="$fixture/st-rev5a"; rc=0
REVIEW_FALLBACK_CHAIN=none MOCK_AGY_QUOTA_MODELS="claude-sonnet-5-5-high" STATE_ROOT="$st" REVIEW_ENGINE=agy bash "$fixture/wf/review-loop.sh" --once >/dev/null 2>&1 || rc=$?
assert_eq "10" "$rc" "rev5a disabled fallback exit"
assert_eq "agy:claude-sonnet-5-5-high" "$(calls_csv)" "rev5a disabled fallback must not call next level"
clear_quotas
st="$fixture/st-rev5b"; rc=0
MOCK_AGY_FAIL_MODEL="claude-sonnet-5-5-high" STATE_ROOT="$st" REVIEW_ENGINE=agy bash "$fixture/wf/review-loop.sh" --once >/dev/null 2>&1 || rc=$?
assert_eq "10" "$rc" "rev5b non-quota exit"
assert_eq "agy:claude-sonnet-5-5-high" "$(calls_csv)" "rev5b non-quota must not fallback"
assert_eq "0" "$(quota_ep agy "$fixture/home/agy")" "rev5b non-quota must not record cooldown"

# 6. Final Gate: 一级 codex 降级 + 二级 agy 降级 + 全触限冷却 + none 禁用
clear_quotas
st="$fixture/st-fg1"
MOCK_AGY_QUOTA_MODELS="claude-opus-5-5-high" STATE_ROOT="$st" FINAL_GATE_ENGINE=agy bash "$fixture/wf/final-gate-loop.sh" --once >/dev/null
assert_eq "agy:claude-opus-5-5-high,codex:gpt-6.3-astra:high" "$(calls_csv)" "fg1 call order"
assert_contains "$(cat "$st/final-gate/pr-7/final-gate-comment.md")" "### Codex 终审合入门禁报告（Final Gate）" "fg1 heading"
assert_contains "$(cat "$st/final-gate/pr-7/final-gate-comment.md")" '| 终审模型 | `codex:gpt-6.3-astra (high)` |' "fg1 comment model"
jq -e '.engine == "codex" and .model == "codex:gpt-6.3-astra (high)" and .reasoning_effort == "high"' "$st/final-gate/pr-7/meta.json" >/dev/null || fail "fg1 meta.json mismatch"
assert_contains "$(cat "$st/activity.log")" "[model=codex:gpt-6.3-astra (high)]" "fg1 activity.log"
jq -eRs -L "$fixture/wf/lib" 'include "eval-metrics"; split("\n") | map(select(length>0) | parse_activity_line) | .[0] | .stage == "codex-final-gate" and .pr == 7 and .issue == 42 and .round == 1 and .outcome == "merge" and .target_state == "agy:ready-to-merge" and (.duration_sec != null)' "$st/activity.log" >/dev/null || fail "fg1 activity.log broke eval-metrics.jq"
assert_eq "0" "$(quota_ep agy "$fixture/home/agy")" "fg1 no cooldown"

clear_quotas
st="$fixture/st-fg2"
AGY_EFFORT=medium MOCK_AGY_QUOTA_MODELS="claude-opus-5-5-high" MOCK_CODEX_QUOTA=1 STATE_ROOT="$st" FINAL_GATE_ENGINE=agy bash "$fixture/wf/final-gate-loop.sh" --once >/dev/null
assert_eq "agy:claude-opus-5-5-high,codex:gpt-6.3-astra:high,agy:gemini-4-neon-high" "$(calls_csv)" "fg2 call order"
assert_eq "claude-opus-5-5-high:medium,gemini-4-neon-high:" "$(paste -sd, "$fixture/agy-efforts")" "fg2 fallback must not pass primary effort"
assert_contains "$(cat "$st/final-gate/pr-7/final-gate-comment.md")" '| 终审模型 | `agy:gemini-4-neon-high` |' "fg2 comment model"
jq -e '.engine == "agy" and .model == "agy:gemini-4-neon-high" and .reasoning_effort == ""' "$st/final-gate/pr-7/meta.json" >/dev/null || fail "fg2 meta.json mismatch"
assert_contains "$(cat "$st/activity.log")" "[model=agy:gemini-4-neon-high]" "fg2 activity.log"
jq -eRs -L "$fixture/wf/lib" 'include "eval-metrics"; split("\n") | map(select(length>0) | parse_activity_line) | .[0] | .stage == "codex-final-gate" and .pr == 7 and .issue == 42 and .round == 1 and .outcome == "merge" and .target_state == "agy:ready-to-merge" and (.duration_sec != null)' "$st/activity.log" >/dev/null || fail "fg2 activity.log broke eval-metrics.jq"
assert_eq "0" "$(quota_ep codex "$fixture/home/codex-review")" "fg2 no cooldown"

clear_quotas
st="$fixture/st-fg2b"
FINAL_GATE_FALLBACK_CHAIN="codex::high" MOCK_AGY_QUOTA_MODELS="claude-opus-5-5-high" STATE_ROOT="$st" FINAL_GATE_ENGINE=agy bash "$fixture/wf/final-gate-loop.sh" --once >/dev/null
assert_contains "$(cat "$st/final-gate/pr-7/final-gate-comment.md")" '| 终审模型 | `codex:(默认) (high)` |' "fg2b omitted model label"
jq -e '.engine == "codex" and .model == "codex:(默认) (high)" and .reasoning_effort == "high"' "$st/final-gate/pr-7/meta.json" >/dev/null || fail "fg2b meta.json mismatch"

clear_quotas
st="$fixture/st-fg3"; rc=0
FINAL_GATE_FALLBACK_CHAIN=none MOCK_AGY_QUOTA_MODELS="claude-opus-5-5-high" STATE_ROOT="$st" FINAL_GATE_ENGINE=agy bash "$fixture/wf/final-gate-loop.sh" --once >/dev/null 2>&1 || rc=$?
assert_eq "10" "$rc" "fg3 none exit"
assert_eq "agy:claude-opus-5-5-high" "$(calls_csv)" "fg3 none must not fallback"

clear_quotas
st="$fixture/st-fg4"; rc=0
MOCK_AGY_QUOTA_MODELS="claude-opus-5-5-high,gemini-4-neon-high" MOCK_CODEX_QUOTA=1 STATE_ROOT="$st" FINAL_GATE_ENGINE=agy bash "$fixture/wf/final-gate-loop.sh" --once >/dev/null 2>&1 || rc=$?
assert_eq "10" "$rc" "fg4 all-429 exit"
(( $(quota_ep agy "$fixture/home/agy") > 0 )) && (( $(quota_ep codex "$fixture/home/codex-review") > 0 )) || fail "fg4 cooldown must be recorded"

# 7. start-gongcao.sh 与 pool-worker.sh 环境变量透传
for v in AGY_FALLBACK_CHAIN REVIEW_FALLBACK_CHAIN FINAL_GATE_FALLBACK_CHAIN; do
  grep -Fq "$v" "$repo_dir/start-gongcao.sh" || fail "start-gongcao.sh missing $v forwarding"
done
pw_dir="$fixture/pw"
mkdir -p "$pw_dir/lib"
cp "$repo_dir/pool-worker.sh" "$pw_dir/"
cp "$repo_dir/lib/workflow-config.sh" "$repo_dir/lib/global-guard.sh" "$repo_dir/lib/auto-reload.sh" "$pw_dir/lib/"
cat > "$pw_dir/review-loop.sh" <<'EOF'
#!/usr/bin/bash
printf 'agy=%s|rev=%s|fg=%s\n' "${AGY_FALLBACK_CHAIN:-}" "${REVIEW_FALLBACK_CHAIN:-}" "${FINAL_GATE_FALLBACK_CHAIN:-}" > "$MOCK_DIR/pw-env"
exit 0
EOF
chmod +x "$pw_dir/review-loop.sh"
printf '{"max_online_projects":1,"global_max_agents":1,"projects":[{"repo":"acme/fb-demo","enabled":true}]}\n' > "$fixture/home/fleet.json"
AGY_FALLBACK_CHAIN="codex:m1:high" REVIEW_FALLBACK_CHAIN="agy:m2" FINAL_GATE_FALLBACK_CHAIN="none" \
  GONGCAO_HOME="$fixture/home" FLEET_CONFIG="$fixture/home/fleet.json" AUTO_RELOAD_ENABLED=0 \
  bash "$pw_dir/pool-worker.sh" review --once >/dev/null
assert_eq "agy=codex:m1:high|rev=agy:m2|fg=none" "$(cat "$fixture/pw-env")" "pool-worker must forward fallback chain env vars"

printf 'PASS: fallback-chain tests succeeded!\n'
