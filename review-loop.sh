#!/usr/bin/bash
set -euo pipefail

# 独立 PR 评审循环（支持 agy / codex 双引擎，只读沙箱审查，不直接调用 gh）
# 监听带 agy:in-review 标签的 PR，结合关联 Issue 要求与 PR diff 进行独立评审，
# 并通过 gh-state.sh 写回评审报告与状态流转（approved / changes-requested / blocked）。

AUTO_RELOAD_ORIG_ARGS=("$@")
SCRIPT_DIR="$(cd -- "$([[ "${BASH_SOURCE[0]}" == */* ]] && printf '%s' "${BASH_SOURCE[0]%/*}" || printf '.')" && pwd)"
GH_STATE_BIN="${SCRIPT_DIR}/gh-state.sh"
source "$SCRIPT_DIR/lib/release-handoff.sh"
source "$SCRIPT_DIR/lib/diff-metrics.sh"
source "$SCRIPT_DIR/lib/dev-lite-gate.sh"
source "$SCRIPT_DIR/lib/project-rules.sh"
source "$SCRIPT_DIR/lib/owner-notes.sh"
source "$SCRIPT_DIR/lib/workflow-config.sh"
if [[ -f "$SCRIPT_DIR/lib/auto-reload.sh" ]]; then
  source "$SCRIPT_DIR/lib/auto-reload.sh"
else
  auto_reload_init() { :; }
  auto_reload_check_and_exec() { :; }
fi
if [[ -f "$SCRIPT_DIR/lib/global-guard.sh" ]]; then
  source "$SCRIPT_DIR/lib/global-guard.sh"
else
  global_quota_get_reset_epoch() { printf '0'; }
  global_quota_record() { :; }
  global_run_with_agent_slot() { shift; "$@"; }
  global_release_all_guards() { :; }
fi
trap 'global_release_all_guards' EXIT

# 解析所需命令的绝对路径（包含 linuxbrew 路径以定位 codex）
SEARCH_PATH="${PATH}:/home/linuxbrew/.linuxbrew/bin:/usr/local/bin:/usr/bin:/bin:${HOME}/.local/bin"
resolve_bin() {
  local resolved=""
  resolved="$(PATH="$SEARCH_PATH" type -P "$1" 2>/dev/null || true)"
  if [[ -z "$resolved" || ! -x "$resolved" ]]; then
    printf '错误：缺少必需命令 %s（已搜索：%s）\n' "$1" "$SEARCH_PATH" >&2
    exit 1
  fi
  printf '%s' "$resolved"
}

REVIEW_ENGINE="${REVIEW_ENGINE:-${AGENT_ENGINE:-agy}}"
case "$REVIEW_ENGINE" in
  agy|codex) ;;
  *)
    printf '错误：REVIEW_ENGINE=%q 无效，支持 agy 和 codex。\n' "$REVIEW_ENGINE" >&2
    exit 2
    ;;
esac

if [[ "$REVIEW_ENGINE" == "agy" ]]; then
  ENGINE_NAME="agy"
  AGY_BIN="$(resolve_bin agy)"
  CODEX_BIN=""
else
  ENGINE_NAME="Codex"
  CODEX_BIN="$(resolve_bin codex)"
  AGY_BIN=""
fi
JQ_BIN="$(resolve_bin jq)"
GIT_BIN="$(resolve_bin git)"
GREP_BIN="$(resolve_bin grep)"
MKDIR_BIN="$(resolve_bin mkdir)"
TOUCH_BIN="$(resolve_bin touch)"
DATE_BIN="$(resolve_bin date)"
SLEEP_BIN="$(resolve_bin sleep)"
CAT_BIN="$(resolve_bin cat)"
MV_BIN="$(resolve_bin mv)"
RM_BIN="$(resolve_bin rm)"
HEAD_BIN="$(resolve_bin head)"
FIND_BIN="$(resolve_bin find)"
SORT_BIN="$(resolve_bin sort)"
FLOCK_BIN="$(resolve_bin flock)"
TIMEOUT_BIN="$(resolve_bin timeout)"
SHA256SUM_BIN="$(resolve_bin sha256sum)"
ENV_BIN="$(resolve_bin env)"

# ===== 主工作目录与可调配置 =====
GONGCAO_HOME="${GONGCAO_HOME:-${HOME}/.gongcao}"
REPOS_ROOT="${REPOS_ROOT:-${GONGCAO_HOME}/repos}"
STATE_BASE="${STATE_BASE:-${GONGCAO_HOME}/state}"

# shellcheck source=lib/codex-profile.sh
source "${SCRIPT_DIR}/lib/codex-profile.sh"
# shellcheck source=lib/agy-runner.sh
source "${SCRIPT_DIR}/lib/agy-runner.sh"
# shellcheck source=lib/git-worktree.sh
source "${SCRIPT_DIR}/lib/git-worktree.sh"
parse_loop_common_args "review-loop.sh" "$@"
if [[ "$REVIEW_ENGINE" == "agy" ]]; then
  init_agy_review_profile "review-loop.sh" "$LOOP_ACTION"
else
  init_codex_review_profile "review-loop.sh" "$LOOP_ACTION"
fi

REPO="${REPO:-}"                         # 目标 GitHub 仓库 "owner/repo"
REPO_NAME="${REPO_NAME:-}"               # 可选：~/.gongcao/repos/<REPO_NAME>
REPO_DIR="${REPO_DIR:-}"                 # 可选：显式本地仓库路径
AUTO_CLONE="${AUTO_CLONE:-1}"            # 未克隆时自动只读克隆到 ~/.gongcao/repos/
LABEL_PREFIX="${LABEL_PREFIX:-agy:}"
REVIEW_LABEL="${REVIEW_LABEL:-${LABEL_PREFIX}in-review}"
REVIEW_COMMENT_MARKER="${REVIEW_COMMENT_MARKER:-<!-- codex-review-comment -->}"
E2E_COMMENT_MARKER="${E2E_COMMENT_MARKER:-<!-- codex-e2e-comment -->}"
FINAL_GATE_COMMENT_MARKER="${FINAL_GATE_COMMENT_MARKER:-<!-- codex-final-gate-comment -->}"
E2E_EVIDENCE_BRANCH="${E2E_EVIDENCE_BRANCH:-qa/e2e-evidence}"
ALLOW_SKIP_E2E="${ALLOW_SKIP_E2E:-1}"     # 1=评审确认免 E2E 或已有祖先提交 E2E 通过时直接转 agy:e2e-skipped -> final-gate；0=一律转 agy:approved
CODEX_MODEL="${CODEX_MODEL:-gpt-6.2-sol}" # 默认使用 GPT-6.2-Sol
CODEX_REASONING_EFFORT="${CODEX_REASONING_EFFORT:-xhigh}" # 默认推理强度 xhigh
CODEX_REREVIEW_REASONING_EFFORT="${CODEX_REREVIEW_REASONING_EFFORT:-high}" # 第 2 轮及以上复审推理强度（high 兼顾收敛速度与 E2E 前置缺陷拦截，减少 E2E 后被终审打回）
AGY_MODEL="${AGY_REVIEW_MODEL:-${AGY_MODEL:-claude-sonnet-5-5-high}}"
AGY_EFFORT="${AGY_REVIEW_EFFORT:-${AGY_EFFORT:-}}"
AGY_REREVIEW_EFFORT="${AGY_REREVIEW_EFFORT:-$AGY_EFFORT}"
if [[ "$REVIEW_ENGINE" == "agy" ]]; then
  ACTIVE_MODEL="$AGY_MODEL"
  ACTIVE_EFFORT="$AGY_EFFORT"
else
  ACTIVE_MODEL="$CODEX_MODEL"
  ACTIVE_EFFORT="$CODEX_REASONING_EFFORT"
fi
CODEX_SANDBOX="${CODEX_SANDBOX:-read-only}"
CODEX_TIMEOUT="${CODEX_TIMEOUT:-15m}"    # 单次 codex 评审超时上限，防止进程卡死
MAX_DIFF_BYTES="${MAX_DIFF_BYTES:-60000}" # 嵌入 prompt 的 diff 最大字节数（超长截断，Codex 可在 worktree 中查完整 diff）
MAX_STALLED_REVIEW_ROUNDS="${MAX_STALLED_REVIEW_ROUNDS:-2}" # 同一条件和原因连续实测失败的轮数上限
MAX_OPEN_BLOCKER_ROUNDS="${MAX_OPEN_BLOCKER_ROUNDS:-5}" # 同一阻塞 ID 连续多轮未关闭的硬上限（即使每轮宣称有进展；0 关闭）
MAX_TOTAL_REVIEW_ROUNDS="${MAX_TOTAL_REVIEW_ROUNDS:-8}" # 累计达到此轮数后，仅有已核验进展的返工可继续
MAX_HARD_REVIEW_ROUNDS="${MAX_HARD_REVIEW_ROUNDS:-$((MAX_TOTAL_REVIEW_ROUNDS + 4))}" # 单 PR 绝对总评审轮次硬上限（达到后无论进展如何均暂停交人工；0 关闭）
AUTO_REQUEUE_ISSUE="${AUTO_REQUEUE_ISSUE:-1}" # 评审不通过时是否同步将关联 Issue 切为 changes-requested（触发 agy 自动修复）
INIT_LABELS="${INIT_LABELS:-1}"
PR_LIMIT="${PR_LIMIT:-20}"
POLL_INTERVAL="${POLL_INTERVAL:-60}"
MAX_BACKOFF="${MAX_BACKOFF:-900}"
DRY_RUN="${DRY_RUN:-0}"

"$MKDIR_BIN" -p "$GONGCAO_HOME" "$REPOS_ROOT" "$STATE_BASE"

# 定位目标仓库目录（与 agy-issue-loop.sh 共用 ~/.gongcao/repos/）
if [[ -z "$REPO_DIR" ]]; then
  if [[ -n "$REPO" ]]; then
    _slug="${REPO//\//__}"
    _slug="${_slug//[^a-zA-Z0-9._-]/_}"
    _short="${REPO##*/}"
    _short="${_short//[^a-zA-Z0-9._-]/_}"
    if [[ -e "${REPOS_ROOT}/${_slug}/.git" ]]; then
      REPO_DIR="${REPOS_ROOT}/${_slug}"
    elif [[ -e "${REPOS_ROOT}/${_short}/.git" ]]; then
      REPO_DIR="${REPOS_ROOT}/${_short}"
    else
      REPO_DIR="${REPOS_ROOT}/${_slug}"
      if [[ "$AUTO_CLONE" == "1" ]]; then
        GONGCAO_HOME="$GONGCAO_HOME" REPOS_ROOT="$REPOS_ROOT" REPO="$REPO" DRY_RUN=0 \
          "$GH_STATE_BIN" clone-repo "$REPO" "$REPO_DIR" >/dev/null
      fi
    fi
  elif [[ -n "$REPO_NAME" ]]; then
    REPO_DIR="${REPOS_ROOT}/${REPO_NAME}"
  else
    REPO_DIR="$(pwd)"
  fi
fi

if ! REPO_ROOT="$("$GIT_BIN" -C "$REPO_DIR" rev-parse --show-toplevel 2>/dev/null)"; then
  printf '错误：REPO_DIR (%s) 不是一个有效的 Git 仓库。\n' "$REPO_DIR" >&2
  exit 1
fi

if [[ -n "$REPO" ]]; then
  REPO_SLUG="${REPO//\//__}"
else
  REPO_SLUG="${REPO_ROOT##*/}"
fi
REPO_SLUG="${REPO_SLUG//[^a-zA-Z0-9._-]/_}"

load_project_workflow_config "$REPO_SLUG" || exit 2
resolve_state_backend

STATE_ROOT="${STATE_ROOT:-${STATE_BASE}/${REPO_SLUG}}"
WORKTREE_ROOT="${WORKTREE_ROOT:-${STATE_ROOT}/worktrees}"
REVIEWS_ROOT="${REVIEWS_ROOT:-${STATE_ROOT}/reviews}"
TMP_ROOT="${TMP_ROOT:-${STATE_ROOT}/tmp}"
REPO_GIT_LOCK="${STATE_ROOT}/repo-git.lock"

"$MKDIR_BIN" -p "$STATE_ROOT" "$WORKTREE_ROOT" "$REVIEWS_ROOT" "$TMP_ROOT"
"$TOUCH_BIN" "$REPO_GIT_LOCK"

gh_state() {
  GONGCAO_HOME="$GONGCAO_HOME" \
  REPOS_ROOT="$REPOS_ROOT" \
  REPO_DIR="$REPO_ROOT" \
  REPO="$REPO" \
  REPO_SLUG="$REPO_SLUG" \
  STATE_ROOT="$STATE_ROOT" \
  TASK_BACKEND="${TASK_BACKEND:-github}" \
  LABEL_PREFIX="$LABEL_PREFIX" \
  DRY_RUN="$DRY_RUN" \
  "$GH_STATE_BIN" "$@"
}

REVIEW_FALLBACK_CHAIN_RESOLVED="$(resolve_stage_fallback_chain "$REVIEW_ENGINE" "REVIEW_FALLBACK_CHAIN")"
printf '[%s] 启动 review-loop (engine=%s)\n' "$("$DATE_BIN" '+%F %T')" "$REVIEW_ENGINE"
if [[ "$REVIEW_ENGINE" == "agy" ]]; then
  printf '  agy 命令   : %s (model=%s, effort=%s, rereview_effort=%s, sandbox=1)\n' \
    "$AGY_BIN" "${AGY_MODEL:-(agy 默认)}" "${AGY_EFFORT:-(默认)}" "${AGY_REREVIEW_EFFORT:-(同默认)}"
  printf '  agy 配置   : %s\n' "$AGY_PROFILE_DIR"
else
  printf '  Codex 命令 : %s (model=%s, effort=%s, rereview_effort=%s, sandbox=%s)\n' \
    "$CODEX_BIN" "${CODEX_MODEL:-(codex 默认)}" "${CODEX_REASONING_EFFORT:-(默认)}" "${CODEX_REREVIEW_REASONING_EFFORT:-(同默认)}" "$CODEX_SANDBOX"
  printf '  Codex 配置 : %s\n' "$CODEX_PROFILE_DIR"
fi
printf '  降级链     : %s\n' "${REVIEW_FALLBACK_CHAIN_RESOLVED:-(禁用)}"
printf '  工作主目录 : %s\n' "$GONGCAO_HOME"
printf '  主仓库目录 : %s\n' "$REPO_ROOT"
printf '  评审档案根 : %s\n' "$REVIEWS_ROOT"
printf '  监听标签   : %s (MAX_STALLED_REVIEW_ROUNDS=%s, MAX_OPEN_BLOCKER_ROUNDS=%s, MAX_TOTAL_REVIEW_ROUNDS=%s, MAX_HARD_REVIEW_ROUNDS=%s, ALLOW_SKIP_E2E=%s, AUTO_REQUEUE_ISSUE=%s, DRY_RUN=%s)\n' \
  "$REVIEW_LABEL" "$MAX_STALLED_REVIEW_ROUNDS" "$MAX_OPEN_BLOCKER_ROUNDS" "$MAX_TOTAL_REVIEW_ROUNDS" "$MAX_HARD_REVIEW_ROUNDS" "$ALLOW_SKIP_E2E" "$AUTO_REQUEUE_ISSUE" "$DRY_RUN"

LABELS_READY=0
if [[ "$INIT_LABELS" == "1" ]]; then
  if gh_state init-labels; then
    LABELS_READY=1
  else
    printf '[%s] 警告：初始化状态标签失败（将在后续轮询中自动重试）\n' "$("$DATE_BIN" '+%F %T')" >&2
  fi
fi

calc_backoff() {
  local errors="$1"
  local shift=$(( errors > 0 ? errors - 1 : 0 ))
  (( shift > 4 )) && shift=4
  local wait_sec=$(( POLL_INTERVAL * (1 << shift) ))
  (( wait_sec > MAX_BACKOFF )) && wait_sec="$MAX_BACKOFF"
  printf '%s' "$wait_sec"
}

# 生成“提交 SHA + PR 正文内容摘要”去重键：
# 既能防止 set-state 失败导致死循环，又允许“同 SHA 仅补齐 PR 验证证据/更新正文后重新进入 in-review”被正常复审
compute_review_key() {
  local sha="$1"
  local body="$2"
  local body_hash=""
  body_hash="$(printf '%s' "$body" | "$SHA256SUM_BIN")"
  body_hash="${body_hash%% *}"
  printf '%s:%s' "$sha" "${body_hash:0:16}"
  local rules_file=""
  rules_file="$(resolve_project_file "$REPO_SLUG" "review-plan.md" "review-plan.md" || true)"
  if [[ -n "$rules_file" && -s "$rules_file" ]]; then
    local rules_hash
    rules_hash="$("$SHA256SUM_BIN" < "$rules_file")" || return 1
    printf ':plan-%s' "${rules_hash:0:16}"
  fi
  local project_rules_hash=""
  project_rules_hash="$(hash_project_rules review "$REPO_SLUG" "$SHA256SUM_BIN")"
  if [[ -n "$project_rules_hash" ]]; then
    printf ':proj-%s' "$project_rules_hash"
  fi
}

# 检测是否存在 E2E 针对当前 head_sha 退回复审的显式交接标记（<!-- codex-e2e-handoff:<sha>:<token> -->）
extract_owner_notes_for_review() {
  local pr_num="$1"
  local issue_num="${2:-}"
  local pr_comments="[]" issue_comments="[]"
  [[ -n "$pr_num" ]] && pr_comments="$(gh_state get-pr-comments "$pr_num" 2>/dev/null || printf '[]')"
  if [[ -n "$issue_num" && "$issue_num" != "$pr_num" ]]; then
    issue_comments="$(gh_state get-pr-comments "$issue_num" 2>/dev/null || printf '[]')"
  fi
  extract_owner_notes_md "$JQ_BIN" "$issue_comments" "$pr_comments"
}

extract_e2e_handoff_token() {
  local pr_num="$1"
  local head_sha="$2"
  local e2e_comment="" marker="" line=""
  e2e_comment="$(gh_state get-comment pr "$pr_num" "$E2E_COMMENT_MARKER" 2>/dev/null || true)"
  [[ -n "$e2e_comment" ]] || return 0
  while IFS= read -r line; do
    [[ -n "$line" ]] && marker="$line"
  done < <("$GREP_BIN" -oE "<!-- codex-e2e-handoff:${head_sha}:[A-Za-z0-9._-]+ -->" <<<"$e2e_comment" || true)
  if [[ -n "$marker" ]]; then
    marker="${marker#<!-- codex-e2e-handoff:${head_sha}:}"
    marker="${marker% -->}"
    printf '%s' "$marker"
  fi
}

write_review_schema() {
  local schema_file="$1"
  "$CAT_BIN" > "$schema_file" <<'EOF'
{
  "type": "object",
  "additionalProperties": false,
  "required": [
    "verdict",
    "summary",
    "e2e_decision",
    "e2e_decision_reason",
    "e2e_checks",
    "e2e_plan",
    "previous_blocker_dispositions",
    "requires_human_decision",
    "requirements_coverage",
    "blocking_issues",
    "non_blocking_notes"
  ],
  "properties": {
    "verdict": {
      "type": "string",
      "enum": ["approve", "request_changes"]
    },
    "summary": {
      "type": "string"
    },
    "e2e_decision": {
      "type": "string",
      "enum": ["run_e2e", "skip_not_needed", "skip_already_passed"]
    },
    "e2e_decision_reason": {
      "type": "string"
    },
    "e2e_checks": {
      "type": "array",
      "items": { "type": "string" }
    },
    "e2e_plan": {
      "type": "array",
      "items": {
        "type": "object",
        "additionalProperties": false,
        "required": ["id", "scenario", "capability_basis", "entrypoint", "preflight_hint", "preserve_first_run"],
        "properties": {
          "id": { "type": "string" },
          "scenario": { "type": "string" },
          "capability_basis": { "type": "string" },
          "entrypoint": { "type": "string" },
          "preflight_hint": { "type": "string" },
          "preserve_first_run": { "type": "boolean" }
        }
      }
    },
    "previous_blocker_dispositions": {
      "type": "array",
      "items": {
        "type": "object",
        "additionalProperties": false,
        "required": ["id", "status", "evidence", "old_output", "candidate_output"],
        "properties": {
          "id": { "type": "string" },
          "status": { "type": "string", "enum": ["closed", "open", "progressed"] },
          "old_output": {"type":"string"}, "candidate_output": {"type":"string"},
          "evidence": { "type": "string" }
        }
      }
    },
    "requires_human_decision": { "type": "boolean" },
    "requirements_coverage": {
      "type": "array",
      "items": {
        "type": "object",
        "additionalProperties": false,
        "required": ["id", "requirement", "status", "requires_real_e2e", "disposition", "e2e_plan_ids", "waiver_ref", "evidence"],
        "properties": {
          "id": { "type": "string" },
          "requirement": { "type": "string" },
          "status": { "type": "string", "enum": ["met", "partial", "missing"] },
          "requires_real_e2e": { "type": "boolean" },
          "disposition": {
            "type": "string",
            "enum": ["verified_evidence", "scheduled_e2e", "owner_waived", "open_blocker"]
          },
          "e2e_plan_ids": { "type": "array", "items": { "type": "string" } },
          "waiver_ref": { "type": "string" },
          "evidence": { "type": "string" }
        }
      }
    },
    "blocking_issues": {
      "type": "array",
      "items": {
        "type": "object",
        "additionalProperties": false,
        "required": ["id", "severity", "location", "description", "suggestion", "verification", "stage", "failure_key", "regression_base"],
        "properties": {
          "id": { "type": "string" },
          "severity": { "type": "string", "enum": ["critical", "major"] },
          "location": { "type": "string" },
          "description": { "type": "string" },
          "suggestion": { "type": "string" },
          "verification": { "type": "string" },
          "stage": {"enum":["behavior","regression","acceptance","unverified"],"type":"string"},
          "failure_key": {"type":"string","description":"behavior、regression、acceptance 必须填写稳定的小写短横线 ID；仅 unverified 填空字符串。"},
          "regression_base": {"type":"string","description":"behavior、regression 必须填写缺陷提交的完整 40 位小写 SHA；其他阶段可留空。"}
        }
      }
    },
    "non_blocking_notes": {
      "type": "array",
      "items": { "type": "string" }
    }
  }
}
EOF
}

# 从 PR 正文（Closes/Fixes/Resolves #N）或分支名（agy/issue-N）提取关联 Issue 编号
extract_linked_issue() {
  local pr_body="$1"
  local head_branch="$2"
  local match="" num=""
  num="$(release_issue_from_pr "$pr_body")"
  if [[ -n "$num" ]]; then
    printf '%s' "$num"
    return
  fi

  match="$("$GREP_BIN" -oiE -m 1 '(close[sd]?|fix(e[sd])?|resolve[sd]?)[[:space:]]+#[0-9]+' <<<"$pr_body" || true)"
  [[ -n "$match" ]] && num="${match##*#}"
  if [[ -z "$num" ]]; then
    match="$("$GREP_BIN" -oE -m 1 'issue-[0-9]+' <<<"$head_branch" || true)"
    [[ -n "$match" ]] && num="${match#issue-}"
  fi
  printf '%s' "$num"
}

prepare_review_worktree() {
  local pr_num="$1"
  local head_branch="$2"
  local head_sha="$3"
  checkout_exact_pr_worktree "${WORKTREE_ROOT}/review-pr-${pr_num}" "$pr_num" "$head_branch" "$head_sha"
}

# 检查远端 QA 证据分支是否已有本 PR 或关联 Issue 的 E2E 通过记录，并计算与当前 head_sha 的祖先/增量关系
inspect_prior_e2e_evidence() {
  local pr_num="$1"
  local issue_num="$2"
  local head_sha="$3"
  local ev_wt="${WORKTREE_ROOT}/review-evidence"

  (
    "$FLOCK_BIN" -x 9
    "$GIT_BIN" -C "$REPO_ROOT" worktree prune >/dev/null 2>&1 || true
    "$GIT_BIN" -C "$REPO_ROOT" fetch origin "$E2E_EVIDENCE_BRANCH" >/dev/null 2>&1 || true

    if "$GIT_BIN" -C "$REPO_ROOT" show-ref --verify --quiet "refs/remotes/origin/${E2E_EVIDENCE_BRANCH}"; then
      if [[ -e "${ev_wt}/.git" ]]; then
        "$GIT_BIN" -C "$ev_wt" checkout --detach --force "origin/${E2E_EVIDENCE_BRANCH}" >/dev/null 2>&1 || true
        "$GIT_BIN" -C "$ev_wt" clean -fd >/dev/null 2>&1 || true
      else
        "$GIT_BIN" -C "$REPO_ROOT" worktree add --detach "$ev_wt" "origin/${E2E_EVIDENCE_BRANCH}" >/dev/null 2>&1 || true
      fi
    fi
  ) 9>"$REPO_GIT_LOCK"

  local has_pass=0
  local tested_sha=""
  local is_ancestor=0
  local rel_dir=""
  local branch_sha=""
  local delta_stat=""
  local delta_commits=""
  local best_dir=""

  if "$GIT_BIN" -C "$REPO_ROOT" show-ref --verify --quiet "refs/remotes/origin/${E2E_EVIDENCE_BRANCH}" && [[ -e "${ev_wt}/.git" ]]; then
    branch_sha="$("$GIT_BIN" -C "$ev_wt" rev-parse HEAD 2>/dev/null || true)"
    local mf entry_dir entry_verdict rj_verdict best_ts="" entry_ts=""

    if [[ -d "${ev_wt}/pr-${pr_num}" ]]; then
      while IFS= read -r mf; do
        [[ -f "$mf" ]] || continue
        entry_dir="${mf%/manifest.json}"
        entry_verdict="$("$JQ_BIN" -r '.verdict // ""' "$mf" 2>/dev/null || true)"
        if [[ -f "${entry_dir}/result.json" ]]; then
          rj_verdict="$("$JQ_BIN" -r '.verdict // ""' "${entry_dir}/result.json" 2>/dev/null || true)"
          [[ -n "$rj_verdict" ]] && entry_verdict="$rj_verdict"
        fi
        if [[ "$entry_verdict" == "pass" ]]; then
          has_pass=1
          best_dir="$entry_dir"
        fi
      done < <("$FIND_BIN" "${ev_wt}/pr-${pr_num}" -mindepth 2 -maxdepth 2 -name manifest.json 2>/dev/null | "$SORT_BIN")
    fi

    # 若当前 PR 目录下尚未找到，则回退按 issue_number 检索（适配相同 Issue 先前 PR 已跑过 E2E 的情况）
    if (( has_pass == 0 )) && [[ -n "$issue_num" ]]; then
      while IFS= read -r mf; do
        [[ -f "$mf" ]] || continue
        if ! "$JQ_BIN" -e --arg inum "$issue_num" '((.issue_number // "") | tostring) == $inum' "$mf" >/dev/null 2>&1; then
          continue
        fi
        entry_dir="${mf%/manifest.json}"
        entry_verdict="$("$JQ_BIN" -r '.verdict // ""' "$mf" 2>/dev/null || true)"
        if [[ -f "${entry_dir}/result.json" ]]; then
          rj_verdict="$("$JQ_BIN" -r '.verdict // ""' "${entry_dir}/result.json" 2>/dev/null || true)"
          [[ -n "$rj_verdict" ]] && entry_verdict="$rj_verdict"
        fi
        if [[ "$entry_verdict" == "pass" ]]; then
          entry_ts="${entry_dir##*/}"
          if [[ -z "$best_ts" || "$entry_ts" > "$best_ts" || "$entry_ts" == "$best_ts" ]]; then
            has_pass=1
            best_dir="$entry_dir"
            best_ts="$entry_ts"
          fi
        fi
      done < <("$FIND_BIN" "$ev_wt" -mindepth 3 -maxdepth 3 -name manifest.json 2>/dev/null | "$SORT_BIN")
    fi

    if (( has_pass == 1 )) && [[ -n "$best_dir" ]]; then
      rel_dir="${best_dir#${ev_wt}/}"
      tested_sha="$("$JQ_BIN" -r '.tested_sha // ""' "${best_dir}/manifest.json" 2>/dev/null || true)"
      if [[ -n "$tested_sha" ]] && "$GIT_BIN" -C "$REPO_ROOT" merge-base --is-ancestor "$tested_sha" "$head_sha" 2>/dev/null; then
        is_ancestor=1
        if [[ "$tested_sha" == "$head_sha" ]]; then
          delta_stat="(无新增改动，与已通过 E2E 的提交完全一致)"
          delta_commits="(无)"
        else
          delta_stat="$("$GIT_BIN" -C "$REPO_ROOT" diff --stat "${tested_sha}..${head_sha}" 2>/dev/null || true)"
          delta_commits="$("$GIT_BIN" -C "$REPO_ROOT" log --oneline -n 20 "${tested_sha}..${head_sha}" 2>/dev/null || true)"
        fi
      fi
    fi
  fi

  "$JQ_BIN" -n \
    --arg has_pass "$has_pass" \
    --arg tested_sha "$tested_sha" \
    --arg is_ancestor "$is_ancestor" \
    --arg rel_dir "$rel_dir" \
    --arg branch_sha "$branch_sha" \
    --arg delta_stat "$delta_stat" \
    --arg delta_commits "$delta_commits" \
    '{
      has_pass: ($has_pass == "1"),
      tested_sha: $tested_sha,
      is_ancestor: ($is_ancestor == "1"),
      rel_dir: $rel_dir,
      branch_sha: $branch_sha,
      delta_stat: $delta_stat,
      delta_commits: $delta_commits
    }'
}

render_review_markdown() {
  local verdict_file="$1"
  local pr_num="$2"
  local issue_num="$3"
  local head_sha="$4"
  local round="$5"
  local final_state="$6"
  local eff_e2e_decision="$7"
  local e2e_reused_sha="$8"
  local e2e_downgrade_note="$9"
  local eff_effort="${10-$ACTIVE_EFFORT}"
  local cycle_round="${11:-$round}"
  local round_history_file="${12:-}"
  local stalled_rounds="${13:-0}"
  local eff_engine="${14:-$REVIEW_ENGINE}" eff_model="${15-$ACTIVE_MODEL}" eff_engine_name="" eff_model_label=""
  eff_engine_name="$(format_engine_display_name "$eff_engine")"; eff_model_label="$(format_engine_model_label "$eff_engine" "$eff_model" "$eff_effort")"
  local now_ts
  now_ts="$("$DATE_BIN" --iso-8601=seconds)"

  local prior_rounds_json="[]"
  if [[ -n "$round_history_file" && -s "$round_history_file" ]]; then
    prior_rounds_json="$("$JQ_BIN" -s 'map(select(type == "object"))' "$round_history_file" 2>/dev/null || printf '[]')"
  fi

  local meta_json
  meta_json="$("$JQ_BIN" -c \
    --arg head_sha "$head_sha" \
    --arg engine "$eff_engine" \
    --arg model "$eff_model_label" \
    --arg e2e_decision "$eff_e2e_decision" \
    --arg e2e_reused_sha "$e2e_reused_sha" \
    '{
      head_sha: $head_sha,
      engine: $engine,
      model: $model,
      verdict,
      e2e_decision: $e2e_decision,
      e2e_reused_sha: $e2e_reused_sha,
      e2e_checks: (.e2e_checks | sort),
      e2e_plan: (.e2e_plan // []),
      blocking_issues: [(.blocking_issues // [])[] | {id, severity, location, verification, stage, failure_key, regression_base}]
    }' "$verdict_file")"

  "$JQ_BIN" -r -L "$SCRIPT_DIR" \
    --arg pr "$pr_num" \
    --arg issue "${issue_num:-(未关联)}" \
    --arg sha "${head_sha:0:10}" \
    --arg round "$round" \
    --arg cycle_round "$cycle_round" \
    --arg stalled_rounds "$stalled_rounds" \
    --arg max_stalled_rounds "$MAX_STALLED_REVIEW_ROUNDS" \
    --arg max_total_rounds "$MAX_TOTAL_REVIEW_ROUNDS" \
    --arg state "${LABEL_PREFIX}${final_state}" \
    --arg eff_e2e "$eff_e2e_decision" \
    --arg e2e_note "$e2e_downgrade_note" \
    --arg meta_json "$meta_json" \
    --argjson prior_rounds "$prior_rounds_json" \
    --arg engine_name "$eff_engine_name" \
    --arg model "$eff_model_label" \
    --arg now "$now_ts" \
    '
    include "workflow-e2e";
    def esc: tostring | gsub("\n"; " ") | gsub("\\|"; "\\|");
    "### " + $engine_name + " 独立评审报告\n\n"
    + "| 字段 | 值 |\n| --- | --- |\n"
    + "| 评审结论 | `" + .verdict + "` -> `" + $state + "` |\n"
    + (if .verdict == "approve" then
        "| E2E 路由 | `" + $eff_e2e + "`（" + (((.e2e_decision_reason // "") + $e2e_note) | esc) + "） |\n"
      else
        ""
      end)
    + "| 关联 Issue | #" + $issue + " |\n"
    + "| 评审 Commit | `" + $sha + "` |\n"
    + "| 评审轮次 | 本周期第 " + $cycle_round + " 轮（累计 " + $round + " / " + $max_total_rounds + "，同条件连续失败 " + $stalled_rounds + " / " + $max_stalled_rounds + "） |\n"
    + "| 评审模型 | `" + $model + "` |\n"
    + "| 评审时间 | " + $now + " |\n\n"
    + "#### 总结\n" + .summary + "\n\n"
    + (if any(.requirements_coverage[]?; has("lite_test_review")) then
        "#### 单测与 Dev Lite 用例复核\n"
        + ([.requirements_coverage[] | "- " + (.id | esc) + " · 单测：" + (.unit_test_review | esc)
            + " · Dev Lite：" + (.lite_test_review | esc)] | join("\n")) + "\n\n"
      else "" end)
    + "#### Issue 要求覆盖核查\n"
    + (if (.requirements_coverage | length) > 0 then
        "| 编号 | 要求 | 状态 | 需实测 | 放行去向 | 证据 / 依据 |\n| --- | --- | --- | --- | --- | --- |\n"
        + ([.requirements_coverage[] |
            "| `" + ((.id // "-") | esc) + "`"
            + " | " + (.requirement | esc)
            + " | `" + .status + "`"
            + " | `" + (if .requires_real_e2e == true then "true" else "false" end) + "`"
            + " | " + (
                if (.disposition // "") == "scheduled_e2e" then "`scheduled_e2e` (" + (((.e2e_plan_ids // []) | join(", ")) | esc) + ")"
                elif (.disposition // "") == "owner_waived" then "`owner_waived` (" + ((.waiver_ref // "") | esc) + ")"
                elif (.disposition // "") != "" then "`" + (.disposition | esc) + "`"
                else "-" end
              )
            + " | " + (.evidence | esc) + " |"
          ] | join("\n"))
      else
        "- (无逐项记录)"
      end)
    + "\n\n#### 阻塞问题（Blocking Issues）\n"
    + (if (.blocking_issues | length) > 0 then
        ([.blocking_issues[] | "- **[" + .severity + "]** `" + .id + "` · `" + .location + "`\n  " + .description
          + "\n  - 修复建议。" + .suggestion + "\n  - 关闭条件。" + .verification
          + "\n  - 核验阶段：" + .stage + (if .failure_key != "" then " · " + .failure_key else "" end)] | join("\n"))
      else
        "- 无阻塞问题"
      end)
    + (if ((.previous_blocker_dispositions // []) | length) > 0 then
        "\n\n#### 上一轮阻塞项逐项处置\n| 阻塞编号 | 状态 | 核验依据 |\n| --- | --- | --- |\n"
        + ([.previous_blocker_dispositions[] | "| `" + (.id | esc) + "` | `" + (.status | esc) + "` | " + (.evidence | esc) + (if (.old_output // "") != "" then "<br>旧版 · " + (.old_output | esc) + "<br>候选 · " + (.candidate_output | esc) else "" end) + " |"] | join("\n"))
      else
        ""
      end)
    + (if .e2e_checks | length > 0 then
        "\n\n#### E2E 必验场景\n"
        + (if ((.e2e_plan // []) | valid_e2e_plan) then
            (.e2e_checks | map("- " + .) | join("\n"))
          else
            (.e2e_checks | sort | numbered_e2e_checks | map("- " + .id + " " + .description) | join("\n"))
          end)
      else
        ""
      end)
    + (if ((.e2e_plan // []) | length) > 0 then
        "\n\n#### E2E 可执行前置计划\n| ID | 场景 | 候选能力依据 | 维护入口 | 轻量预检提示 | 保留首跑 |\n| --- | --- | --- | --- | --- | --- |\n"
        + ([.e2e_plan[] | "| `" + (.id | esc) + "` | " + (.scenario | esc) + " | " + (.capability_basis | esc) + " | `" + (.entrypoint | esc) + "` | " + (.preflight_hint | esc) + " | `" + (if .preserve_first_run then "true" else "false" end) + "` |"] | join("\n"))
      else
        ""
      end)
    + "\n\n#### 非阻塞建议（Non-blocking Notes）\n"
    + (if (.non_blocking_notes | length) > 0 then
        ([.non_blocking_notes[] | "- " + .] | join("\n"))
      else
        "- 无"
      end)
    + (if ($prior_rounds | length) > 0 then
        "\n\n<details>\n<summary>历次评审记录（共 " + ($prior_rounds | length | tostring) + " 轮历史）</summary>\n\n"
        + "| 轮次 | Commit | 结论 | 阻塞项 | 摘要 |\n| --- | --- | --- | --- | --- |\n"
        + ([$prior_rounds[] |
            "| r" + ((.round // "?") | tostring)
            + " | `" + ((.head_sha // "")[0:10]) + "`"
            + " | `" + (.verdict // "") + "` -> `" + (.final_state // "") + "`"
            + " | " + (if ((.blockers // []) | length) > 0 then ([.blockers[] | "`" + (.id // "") + "`"] | join(", ")) else "无" end)
            + " | " + ((.summary // "") | esc) + " |"
          ] | join("\n"))
        + "\n\n</details>"
      else
        ""
      end)
    + "\n\n<!-- codex-review-meta:" + ($meta_json | gsub("<"; "\\u003c") | gsub(">"; "\\u003e")) + " -->"
    ' "$verdict_file"
}

publish_review() {
  local pending_file="$1" review_dir="${1%/*}"
  local pr_num issue_num final_state review_key round cycle_round stalled_rounds verdict elapsed end_ts history_file history_json
  pr_num="$("$JQ_BIN" -r '.meta.pr_number' "$pending_file")" || return 1
  issue_num="$("$JQ_BIN" -r '.meta.issue_number' "$pending_file")" || return 1
  final_state="$("$JQ_BIN" -r '.meta.final_state' "$pending_file")" || return 1
  review_key="$("$JQ_BIN" -r '.review_key' "$pending_file")" || return 1

  if ! "$JQ_BIN" -e '.pr_comment_written' "$pending_file" >/dev/null; then
    "$JQ_BIN" -r '.comment' "$pending_file" | gh_state comment pr "$pr_num" - "$REVIEW_COMMENT_MARKER" || return 1
    "$JQ_BIN" '.pr_comment_written = true' "$pending_file" > "${pending_file}.tmp" || return 1
    "$MV_BIN" "${pending_file}.tmp" "$pending_file" || return 1
  fi

  # PR 标签切换后，下个循环就能接手。先保存本轮记录，使标签重试或进程重启不增加轮次。
  if [[ "$DRY_RUN" != "1" ]]; then
    if ! "$GREP_BIN" -Fqx -- "$review_key" "${review_dir}/reviewed_shas.txt"; then
      history_file="${review_dir}/blocker-history.json"
      history_json='{}'
      if [[ -f "$history_file" ]]; then
        history_json="$(<"$history_file")" || return 1
      fi
      "$JQ_BIN" --arg key "$review_key" --slurpfile pending "$pending_file" '
        reduce $pending[0].review.blocking_issues[] as $blocker (.;
          .[$blocker.id] |= {
            description: $blocker.description,
            location: $blocker.location,
            verification: $blocker.verification,
            review_keys: ((.review_keys // []) + [$key] | unique)
          })
      ' <<<"$history_json" > "${history_file}.tmp" || return 1
      "$MV_BIN" "${history_file}.tmp" "$history_file" || return 1
      "$JQ_BIN" '.review' "$pending_file" > "${review_dir}/last_verdict.json" || return 1
      "$JQ_BIN" -c --arg label_prefix "$LABEL_PREFIX" '{
        round: .meta.round,
        cycle_round: .meta.cycle_round,
        stalled_rounds: (.meta.stalled_rounds // 0),
        closed_prev_blockers: (.meta.closed_prev_blockers // []),
        head_sha: .meta.head_sha,
        verdict: .meta.verdict,
        final_state: ($label_prefix + (.meta.final_state // "")),
        summary: (.review.summary // ""),
        blockers: [(.review.blocking_issues // [])[] | {id: (.id // ""), severity: (.severity // ""), location: (.location // "")}],
        updated_at: (.meta.updated_at // "")
      }' "$pending_file" >> "${review_dir}/round-history.jsonl" || return 1
      "$JQ_BIN" -r '.meta.consecutive_rejections' "$pending_file" > "${review_dir}/consecutive_rejections.txt" || return 1
      "$JQ_BIN" -r '.meta.stalled_rounds // 0' "$pending_file" > "${review_dir}/stalled_rounds.txt" || return 1
      if "$JQ_BIN" -e '.update_e2e_baseline == true and (.review.e2e_checks | type == "array") and (.review.e2e_checks | length > 0)' "$pending_file" >/dev/null 2>&1; then
        "$JQ_BIN" '{issue_body_sha: (.issue_body_sha // ""), e2e_checks: (.review.e2e_checks | sort), e2e_plan: (.review.e2e_plan // []), updated_at: (.meta.updated_at // "")}' "$pending_file" > "${review_dir}/e2e-checks-baseline.json.tmp" || return 1
        "$MV_BIN" "${review_dir}/e2e-checks-baseline.json.tmp" "${review_dir}/e2e-checks-baseline.json" || return 1
      fi
      "$JQ_BIN" '.meta' "$pending_file" > "${review_dir}/meta.json" || return 1
      printf '%s\n' "$review_key" >> "${review_dir}/reviewed_shas.txt" || return 1
    fi
  else
    "$JQ_BIN" '.meta' "$pending_file" > "${review_dir}/meta.json" || return 1
  fi

  if ! "$JQ_BIN" -e '.pr_state_written // false' "$pending_file" >/dev/null; then
    gh_state set-state pr "$pr_num" "$final_state" || return 1
    "$JQ_BIN" '.pr_state_written = true' "$pending_file" > "${pending_file}.tmp" || return 1
    "$MV_BIN" "${pending_file}.tmp" "$pending_file" || return 1
  fi

  # 开发循环按 Issue 标签接手，关联 Issue 同步纳入交接重试，避免 PR 切标后 Issue 遗漏回队列。
  if [[ -n "$issue_num" ]] && [[ "$final_state" != "changes-requested" || "$AUTO_REQUEUE_ISSUE" == "1" ]]; then
    if ! "$JQ_BIN" -e '.issue_comment_written // false' "$pending_file" >/dev/null; then
      "$JQ_BIN" -r '.comment' "$pending_file" | gh_state comment issue "$issue_num" - "$REVIEW_COMMENT_MARKER" || return 1
      "$JQ_BIN" '.issue_comment_written = true' "$pending_file" > "${pending_file}.tmp" || return 1
      "$MV_BIN" "${pending_file}.tmp" "$pending_file" || return 1
    fi
    gh_state set-state issue "$issue_num" "$final_state" || return 1
  fi

  round="$("$JQ_BIN" -r '.meta.round' "$pending_file")" || return 1
  cycle_round="$("$JQ_BIN" -r '.meta.cycle_round' "$pending_file")" || return 1
  stalled_rounds="$("$JQ_BIN" -r '.meta.stalled_rounds // 0' "$pending_file")" || return 1
  verdict="$("$JQ_BIN" -r '.meta.verdict' "$pending_file")" || return 1
  elapsed="$("$JQ_BIN" -r '.elapsed' "$pending_file")" || return 1
  local done_engine="" done_model="" done_engine_name=""
  done_engine="$("$JQ_BIN" -r '.meta.engine // ""' "$pending_file")" || return 1; done_model="$("$JQ_BIN" -r '.meta.model // ""' "$pending_file")" || return 1
  done_engine_name="$(format_engine_display_name "${done_engine:-$REVIEW_ENGINE}")"
  "$RM_BIN" -- "$pending_file" || return 1
  end_ts="$("$DATE_BIN" '+%F %T')"
  printf '\n============================================================\n'
  printf '[%s] [DONE] PR #%s %s 评审完成 (本周期第 %d 轮, 同条件连续失败 %d/%d, 累计第 %d/%d 轮, 耗时 %ds)\n' \
    "$end_ts" "$pr_num" "$done_engine_name" "$cycle_round" "$stalled_rounds" "$MAX_STALLED_REVIEW_ROUNDS" "$round" "$MAX_TOTAL_REVIEW_ROUNDS" "$elapsed"
  printf '  评审模型 : %s\n' "${done_model:-$ACTIVE_MODEL}"
  printf '  评审结论 : %s -> %s%s\n' "$verdict" "$LABEL_PREFIX" "$final_state"
  printf '  评审报告 : %s\n' "${review_dir}/review-comment.md"
  printf '============================================================\n\n'
  printf '[%s] [codex-review] PR #%s (Issue #%s, r%d) -> %s (%s%s, %ds) [model=%s]\n' \
    "$end_ts" "$pr_num" "${issue_num:-?}" "$round" "$verdict" "$LABEL_PREFIX" "$final_state" "$elapsed" "${done_model:-$ACTIVE_MODEL}" >> "$ACTIVITY_LOG"
}

retry_review_handoff() {
  local pending_file="$1"
  local pending_pr=""
  pending_pr="$("$JQ_BIN" -r '.meta.pr_number // empty' "$pending_file" 2>/dev/null || true)"
  if publish_review "$pending_file"; then
    loop_finish_or_sleep 5 0
  else
    printf '[%s] 警告：PR #%s 评审交接失败，%ss 后重试已保存的报告。\n' \
      "$("$DATE_BIN" '+%F %T')" "${pending_pr:-${pr_num:-?}}" "$POLL_INTERVAL" >&2
    loop_finish_or_sleep "$POLL_INTERVAL" "$ONCE_IDLE_EXIT_CODE"
  fi
}

# 已用尽报告修正机会；交接失败时只重试标签和提示，保留上一份正式评审。
block_invalid_review() {
  local message invalid_reason_file
  invalid_reason_file="$("$JQ_BIN" -r .report "$invalid_state")" || return 1
  message="PR #${pr_num} 的评审报告经一次修正仍无法交接。原因：${invalid_reason}。详见 ${invalid_reason_file##*/}。修复后可重新进入评审。"
  printf '[%s] %s\n' "$("$DATE_BIN" '+%F %T')" "$message" >&2
  printf '%s\n' "$message" | gh_state comment pr "$pr_num" - '<!-- codex-review-invalid -->' || return 1
  if [[ -n "$issue_num" && "$AUTO_REQUEUE_ISSUE" == "1" ]]; then
    gh_state set-state issue "$issue_num" blocked || return 1
  fi
  gh_state set-state pr "$pr_num" blocked || return 1
  "$MV_BIN" -- "$invalid_state" "${invalid_state%.json}-${run_ts}.json"
  printf '[%s] [codex-review] PR #%s (Issue #%s) -> invalid-blocked (%sblocked) %s\n' \
    "$("$DATE_BIN" '+%F %T')" "$pr_num" "${issue_num:-?}" "$LABEL_PREFIX" "$invalid_reason" >> "$ACTIVITY_LOG"
}

consecutive_poll_errors=0
idle_announced=0
ACTIVITY_LOG="${STATE_ROOT}/activity.log"
(( ONCE == 0 )) && auto_reload_init "$SCRIPT_DIR"

while true; do
  (( ONCE == 0 )) && auto_reload_check_and_exec "review-loop.sh" "${AUTO_RELOAD_ORIG_ARGS[@]}"

  _q_reset_epoch="$(fallback_chain_min_cooldown_epoch "$REVIEW_ENGINE" "$REVIEW_FALLBACK_CHAIN_RESOLVED")"
  if [[ "$_q_reset_epoch" =~ ^[0-9]+$ ]] && (( _q_reset_epoch > 0 )); then
    _q_now="$("$DATE_BIN" '+%s')"
    _q_rem=$(( _q_reset_epoch - _q_now ))
    (( _q_rem < 1 )) && _q_rem=1
    _q_chunk=$(( _q_rem < POLL_INTERVAL ? _q_rem : POLL_INTERVAL ))
    if (( idle_announced == 0 )); then
      printf '[%s] 空闲等待中（共享账号配额冷却，剩余 %ss）：到期后恢复评审...\n' "$("$DATE_BIN" '+%F %T')" "$_q_rem"
      idle_announced=1
    fi
    loop_finish_or_sleep "$_q_chunk" "$ONCE_IDLE_EXIT_CODE"
    continue
  fi
  if [[ "$INIT_LABELS" == "1" && "$LABELS_READY" == "0" ]]; then
    if gh_state init-labels; then
      LABELS_READY=1
    fi
  fi

  # 若某 PR 已切离评审标签但关联 Issue 交接尚未完成，先续完残余交接。
  if [[ "$DRY_RUN" != "1" ]]; then
    pending_issue_handoff=""
    for _pf in "${REVIEWS_ROOT}"/pr-*/pending-review.json; do
      [[ -f "$_pf" ]] || continue
      if "$JQ_BIN" -e '.pr_state_written == true' "$_pf" >/dev/null 2>&1; then
        pending_issue_handoff="$_pf"
        break
      fi
    done
    if [[ -n "$pending_issue_handoff" ]]; then
      idle_announced=0
      retry_review_handoff "$pending_issue_handoff"
      continue
    fi
  fi

  prs_json=""
  if ! prs_json="$(gh_state list-prs open "$REVIEW_LABEL" "$PR_LIMIT")" \
    || ! "$JQ_BIN" -e 'type == "array"' >/dev/null 2>&1 <<<"$prs_json"; then
    consecutive_poll_errors=$((consecutive_poll_errors + 1))
    wait_sec="$(calc_backoff "$consecutive_poll_errors")"
    printf '[%s] 警告：拉取待评审 PR 列表失败（连续第 %d 次），%ss 后重试...\n' \
      "$("$DATE_BIN" '+%F %T')" "$consecutive_poll_errors" "$wait_sec" >&2
    loop_finish_or_sleep "$wait_sec" "$ONCE_IDLE_EXIT_CODE"
    continue
  fi
  consecutive_poll_errors=0

  # 按优先级降序、PR 编号升序找出第一条当前 (head_sha, body) 尚未评审过的 PR
  next_pr_json=""
  while IFS= read -r row; do
    pnum="$("$JQ_BIN" -r '.number' <<<"$row")"
    psha="$("$JQ_BIN" -r '.headRefOid // empty' <<<"$row")"
    pbody="$("$JQ_BIN" -r '.body // ""' <<<"$row")"
    pkey=""
    [[ -n "$psha" ]] && pkey="$(compute_review_key "$psha" "$pbody")"
    sha_file="${REVIEWS_ROOT}/pr-${pnum}/reviewed_shas.txt"
    pending_file="${sha_file%/*}/pending-review.json"
    if [[ -n "$pkey" && -f "$sha_file" ]] && "$GREP_BIN" -Fqx -- "$pkey" "$sha_file"; then
      _handoff_tok="$(extract_e2e_handoff_token "$pnum" "$psha")"
      if [[ -n "$_handoff_tok" ]]; then
        pkey="${pkey}:e2e-${_handoff_tok}"
      else
        _pbranch="$("$JQ_BIN" -r '.headRefName // ""' <<<"$row")"
        _pissue="$(extract_linked_issue "$pbody" "$_pbranch")"
        _powner="$(extract_owner_notes_for_review "$pnum" "$_pissue")"
        if [[ -n "$_powner" ]]; then
          _powner_hash="$(printf '%s' "$_powner" | "$SHA256SUM_BIN")"
          _powner_hash="${_powner_hash%% *}"
          pkey="${pkey}:owner-${_powner_hash:0:16}"
        fi
      fi
    fi
    if [[ "$DRY_RUN" != "1" && -f "$pending_file" ]] \
      && "$JQ_BIN" -e --arg key "$pkey" '.review_key == $key' "$pending_file" >/dev/null; then
      next_pr_json="$row"
      break
    fi
    if [[ -n "$pkey" && -f "$sha_file" ]] && "$GREP_BIN" -Fqx -- "$pkey" "$sha_file"; then
      continue
    fi
    next_pr_json="$row"
    break
  done < <("$JQ_BIN" -c 'sort_by(-(.priority // 0), .number) | .[]' <<<"$prs_json")

  if [[ -z "$next_pr_json" ]]; then
    if (( idle_announced == 0 )); then
      printf '[%s] 空闲等待中：暂无待 %s 评审的 PR（每 %ss 后台轮询一次）...\n' "$("$DATE_BIN" '+%F %T')" "$ENGINE_NAME" "$POLL_INTERVAL"
      idle_announced=1
    fi
    loop_finish_or_sleep "$POLL_INTERVAL" "$ONCE_IDLE_EXIT_CODE"
    continue
  fi
  idle_announced=0
  task_start_sec=$SECONDS

  pr_num="$("$JQ_BIN" -r '.number' <<<"$next_pr_json")"
  display_pr_num="$("$JQ_BIN" -r '.external_pr_number // .number' <<<"$next_pr_json")"
  display_issue_num="$("$JQ_BIN" -r '.external_issue_number // ""' <<<"$next_pr_json")"
  pr_title="$("$JQ_BIN" -r '.title' <<<"$next_pr_json")"
  pr_body="$("$JQ_BIN" -r '.body // ""' <<<"$next_pr_json")"
  pr_url="$("$JQ_BIN" -r '.url' <<<"$next_pr_json")"
  head_branch="$("$JQ_BIN" -r '.headRefName' <<<"$next_pr_json")"
  base_branch="$("$JQ_BIN" -r '.baseRefName' <<<"$next_pr_json")"
  head_sha="$("$JQ_BIN" -r '.headRefOid' <<<"$next_pr_json")"
  mergeable="$("$JQ_BIN" -r '.mergeable // ""' <<<"$next_pr_json")"
  merge_state="$("$JQ_BIN" -r '.mergeStateStatus // ""' <<<"$next_pr_json")"

  # 前置冲突拦截：若 PR 与目标分支存在合并冲突，直接退回开发循环解决，避免浪费评审 Token
  if [[ "$mergeable" == "CONFLICTING" || "$merge_state" == "DIRTY" ]]; then
    issue_num="$(extract_linked_issue "$pr_body" "$head_branch")"
    conflict_md="$("$CAT_BIN" <<EOF
### ${ENGINE_NAME} 独立评审前置拦截：存在合并冲突

- PR #${display_pr_num}（\`${head_branch}\` -> \`${base_branch}\`）当前合并状态为 \`${mergeable:-CONFLICTING}\` / \`${merge_state:-DIRTY}\`。
- 已将状态切为 \`${LABEL_PREFIX}changes-requested\`，请先同步最新 \`${base_branch}\` 并解决合并冲突后再进入评审（本次不消耗评审轮次）。
EOF
)"
    printf '%s\n' "$conflict_md" | gh_state comment pr "$pr_num" - "$REVIEW_COMMENT_MARKER" || true
    gh_state set-state pr "$pr_num" changes-requested || true
    if [[ -n "$issue_num" && "$AUTO_REQUEUE_ISSUE" == "1" ]]; then
      gh_state set-state issue "$issue_num" changes-requested || true
      printf '%s\n' "$conflict_md" | gh_state comment issue "$issue_num" - "$REVIEW_COMMENT_MARKER" || true
    fi
    end_ts="$("$DATE_BIN" '+%F %T')"
    printf '[%s] PR #%s 存在合并冲突 (%s/%s)，已直接退回 %schanges-requested\n' \
      "$end_ts" "$pr_num" "$mergeable" "$merge_state" "$LABEL_PREFIX"
    printf '[%s] [codex-review] PR #%s (Issue #%s) -> conflict-requeued (%schanges-requested)\n' \
      "$end_ts" "$pr_num" "${issue_num:-?}" "$LABEL_PREFIX" >> "$ACTIVITY_LOG"
    loop_finish_or_sleep 5 0
    continue
  fi

  review_dir="${REVIEWS_ROOT}/pr-${pr_num}"
  "$MKDIR_BIN" -p "$review_dir"
  sha_file="${review_dir}/reviewed_shas.txt"
  "$TOUCH_BIN" "$sha_file"
  review_key="$(compute_review_key "$head_sha" "$pr_body")"
  active_e2e_handoff_token=""
  if [[ -n "$review_key" && -f "$sha_file" ]] && "$GREP_BIN" -Fqx -- "$review_key" "$sha_file"; then
    active_e2e_handoff_token="$(extract_e2e_handoff_token "$pr_num" "$head_sha")"
    if [[ -n "$active_e2e_handoff_token" ]]; then
      review_key="${review_key}:e2e-${active_e2e_handoff_token}"
    else
      _sel_issue="$(extract_linked_issue "$pr_body" "$head_branch")"
      _sel_owner="$(extract_owner_notes_for_review "$pr_num" "$_sel_issue")"
      if [[ -n "$_sel_owner" ]]; then
        _sel_owner_hash="$(printf '%s' "$_sel_owner" | "$SHA256SUM_BIN")"
        _sel_owner_hash="${_sel_owner_hash%% *}"
        review_key="${review_key}:owner-${_sel_owner_hash:0:16}"
      fi
    fi
  fi
  pending_file="${review_dir}/pending-review.json"
  if [[ "$DRY_RUN" == "1" ]]; then
    pending_file="${review_dir}/pending-review-dry-run.json"
  elif [[ -f "$pending_file" ]] \
    && "$JQ_BIN" -e --arg key "$review_key" '.review_key == $key' "$pending_file" >/dev/null; then
    retry_review_handoff "$pending_file"
    continue
  fi

  prev_rounds=0
  prev_reviewed_sha=""
  while IFS= read -r _line; do
    if [[ -n "$_line" ]]; then
      prev_rounds=$((prev_rounds + 1))
      prev_reviewed_sha="${_line%%:*}"
    fi
  done < "$sha_file"
  current_round=$((prev_rounds + 1))

  consec_file="${review_dir}/consecutive_rejections.txt"
  prev_consecutive_rejections=0
  if (( prev_rounds > 0 )); then
    if [[ -f "$consec_file" ]]; then
      _raw_consec="$(<"$consec_file")"
      _raw_consec="${_raw_consec//$'\r'/}"
      _raw_consec="${_raw_consec//$'\n'/}"
      if [[ "$_raw_consec" =~ ^[0-9]+$ ]]; then
        prev_consecutive_rejections="$_raw_consec"
      fi
    elif [[ -s "${review_dir}/round-history.jsonl" ]]; then
      while IFS= read -r _v; do
        if [[ "$_v" == "approve" ]]; then
          prev_consecutive_rejections=0
        elif [[ "$_v" == "request_changes" ]]; then
          prev_consecutive_rejections=$((prev_consecutive_rejections + 1))
        fi
      done < <("$JQ_BIN" -r '.verdict // empty' "${review_dir}/round-history.jsonl" 2>/dev/null || true)
    fi
    if (( prev_consecutive_rejections > prev_rounds )); then
      prev_consecutive_rejections="$prev_rounds"
    fi
  fi
  cycle_round=$((prev_consecutive_rejections + 1))

  stalled_file="${review_dir}/stalled_rounds.txt"
  prev_stalled_rounds=0
  if (( prev_consecutive_rejections > 0 )) && [[ -f "$stalled_file" ]]; then
    _raw_stalled="$(<"$stalled_file")"
    _raw_stalled="${_raw_stalled//$'\r'/}"
    _raw_stalled="${_raw_stalled//$'\n'/}"
    if [[ "$_raw_stalled" =~ ^[0-9]+$ ]]; then
      prev_stalled_rounds="$_raw_stalled"
    fi
  fi

  run_ts="$("$DATE_BIN" '+%Y%m%d-%H%M%S')"
  schema_file="${review_dir}/schema.json"
  prompt_file="${review_dir}/prompt-${run_ts}.md"
  events_file="${review_dir}/events-${run_ts}.jsonl"
  verdict_file="${review_dir}/verdict-${run_ts}.json"
  comment_file="${review_dir}/review-comment.md"
  write_review_schema "$schema_file"

  # 查找关联 Issue 原文
  issue_num="$(extract_linked_issue "$pr_body" "$head_branch")"
  issue_body=""
  issue_body_sha=""
  issue_section="（未识别到关联 Issue，请根据 PR 描述与代码变更进行评审）"
  if [[ -n "$issue_num" ]]; then
    if issue_json="$(gh_state get-issue "$issue_num" 2>/dev/null)"; then
      issue_title="$("$JQ_BIN" -r '.title // ""' <<<"$issue_json")"
      issue_body="$("$JQ_BIN" -r '.body // "(empty)"' <<<"$issue_json")"
      issue_labels="$("$JQ_BIN" -r '([.labels[]?.name] | join(", ")) // "(none)"' <<<"$issue_json")"
      issue_url="$("$JQ_BIN" -r '.url // ""' <<<"$issue_json")"
      _ib_hash="$(printf '%s' "$issue_body" | "$SHA256SUM_BIN")"
      issue_body_sha="${_ib_hash%% *}"
      issue_body_sha="${issue_body_sha:0:16}"
      if [[ -z "$display_issue_num" ]]; then
        display_issue_num="$("$JQ_BIN" -r '.external_issue_number // ""' <<<"$issue_json")"
      fi
      [[ -n "$display_issue_num" ]] || display_issue_num="$issue_num"
      issue_section="$("$CAT_BIN" <<EOF
- Issue: #${display_issue_num} (${issue_url})
- 标题: ${issue_title}
- 标签: ${issue_labels}

#### Issue 原始需求与验收标准
${issue_body}
EOF
)"
    fi
  fi
  [[ -n "$display_issue_num" ]] || display_issue_num="$issue_num"

  invalid_state="${review_dir}/invalid-report.json"
  [[ "$DRY_RUN" == "1" ]] && invalid_state="${review_dir}/invalid-report-dry-run.json"
  invalid_count=0
  if [[ -s "$invalid_state" ]] && "$JQ_BIN" -e --arg key "$review_key" '.key == $key' "$invalid_state" >/dev/null; then
    invalid_count="$("$JQ_BIN" -r .count "$invalid_state")"
    invalid_reason="$("$JQ_BIN" -r .reason "$invalid_state")"
    if (( invalid_count >= 2 )); then
      if block_invalid_review; then
        loop_finish_or_sleep "$POLL_INTERVAL" 0
      else
        printf '评审阻塞交接待重试。\n' >&2
        loop_finish_or_sleep "$POLL_INTERVAL" "$ONCE_IDLE_EXIT_CODE"
      fi
      continue
    fi
  fi

  printf '[%s] 开始 %s 独立评审 PR #%s (Issue #%s, sha=%s, 本周期第 %d 轮, 同条件连续失败 %d/%d, 累计第 %d/%d 轮)...\n' \
    "$("$DATE_BIN" '+%F %T')" "$ENGINE_NAME" "$pr_num" "${issue_num:-?}" "${head_sha:0:10}" "$cycle_round" "$prev_stalled_rounds" "$MAX_STALLED_REVIEW_ROUNDS" "$current_round" "$MAX_TOTAL_REVIEW_ROUNDS"

  if ! review_wt="$(prepare_review_worktree "$pr_num" "$head_branch" "$head_sha")"; then
    printf '[%s] 警告：为 PR #%s 准备只读 worktree 失败，%ss 后重试...\n' \
      "$("$DATE_BIN" '+%F %T')" "$pr_num" "$POLL_INTERVAL" >&2
    loop_finish_or_sleep "$POLL_INTERVAL" "$ONCE_IDLE_EXIT_CODE"
    continue
  fi
  if [[ -n "${WORKTREE_SETUP_CMD:-}" ]]; then
    run_worktree_setup_hook "review" "$review_wt" "pr-${pr_num}" "$head_sha" || true
  fi

  # 检查本 PR 或关联 Issue 是否已有通过 E2E 的远端归档证据及增量改动
  prior_e2e_json="$(inspect_prior_e2e_evidence "$pr_num" "$issue_num" "$head_sha")"
  prior_e2e_has_pass="$("$JQ_BIN" -r '.has_pass' <<<"$prior_e2e_json")"
  prior_e2e_sha="$("$JQ_BIN" -r '.tested_sha // ""' <<<"$prior_e2e_json")"
  prior_e2e_is_ancestor="$("$JQ_BIN" -r '.is_ancestor' <<<"$prior_e2e_json")"
  prior_e2e_rel="$("$JQ_BIN" -r '.rel_dir // ""' <<<"$prior_e2e_json")"
  prior_e2e_branch_sha="$("$JQ_BIN" -r '.branch_sha // ""' <<<"$prior_e2e_json")"
  prior_e2e_delta_stat="$("$JQ_BIN" -r '.delta_stat // ""' <<<"$prior_e2e_json")"
  prior_e2e_delta_commits="$("$JQ_BIN" -r '.delta_commits // ""' <<<"$prior_e2e_json")"

  prev_e2e_comment="$(gh_state get-comment pr "$pr_num" "$E2E_COMMENT_MARKER" 2>/dev/null || true)"
  if [[ -z "$prev_e2e_comment" && -n "$issue_num" ]]; then
    prev_e2e_comment="$(gh_state get-comment issue "$issue_num" "$E2E_COMMENT_MARKER" 2>/dev/null || true)"
  fi
  final_gate_comment="$(gh_state get-comment pr "$pr_num" "$FINAL_GATE_COMMENT_MARKER" 2>/dev/null || true)"
  final_gate_requires_e2e=0
  final_gate_e2e_section=""
  if [[ "$final_gate_comment" == *"<!-- codex-final-gate-require-e2e:${head_sha} -->"* ]]; then
    final_gate_requires_e2e=1
    final_gate_e2e_section=$'\n\n'"## 终审复验交接"$'\n'"终审要求当前提交执行真实 E2E。请核对当前提交，若批准则交接必验场景并选择 run_e2e。"$'\n\n'"${final_gate_comment:0:4000}"
  fi
  e2e_handoff_section=""
  is_e2e_handoff=0
  if [[ -n "$active_e2e_handoff_token" ]] || [[ "$prev_e2e_comment" == *"<!-- codex-e2e-handoff:${head_sha}:"* ]]; then
    is_e2e_handoff=1
    e2e_handoff_section=$'\n\n'"## E2E 退回复审交接（请重点核对前置条件与 Issue 范围）"$'\n'"- 本轮由独立 E2E 验收退回复审（同一提交 \`${head_sha:0:10}\`）：E2E 指出上一轮某条必验项依赖候选版本尚未支持的能力。"$'\n'"- 请对照下方「最近一次 E2E 验收评论摘录」与原始 Issue 要求，做出明确裁定："$'\n'"  1. 若现有单测/组件测试已满足对应回归，且真实 E2E 只需保留候选版本支持的核心场景，请调整并收敛 \`e2e_checks\` 后直接 \`approve\`，交回 E2E 继续验收；"$'\n'"  2. 若确认必须实测该场景且仓库系统有可用准备路径，请给出明确可落地的 QA 准备方式（账号/权限/数据/预检/清理），输出 \`request_changes\` 交由 Dev 在同一 PR 补齐可复用 QA 资产；"$'\n'"  3. 若确需产品/Owner 授权或变更系统能力边界，请在 \`request_changes\` 中设 \`requires_human_decision: true\` 并写清待授权项。"$'\n'"- **收敛边界（禁止借 E2E 退回二次扩面重审）**：当前提交此前已通过代码评审放行进入 E2E，本轮仅聚焦裁定 E2E 退回的具体必验项、前置条件与夹具范围。**不得借机对同一提交重新横向扩面，或将与 E2E 退回无关的既有周边入口历史缺口新开为阻塞项打回 Dev**（此类既有发现记录至 \`non_blocking_notes\` 供终审沉淀为独立 follow-up Issue）；仅当发现**本次 PR 改动直接引入的**高危权限越权、严重安全漏洞或核心数据损坏时，才允许转 \`request_changes\` 退回 Dev。"
  fi
  prev_e2e_limit=1500
  if (( is_e2e_handoff == 1 )) || [[ "$prior_e2e_has_pass" == "true" ]]; then
    prev_e2e_limit=4000
  fi
  prev_e2e_snippet="${prev_e2e_comment:0:prev_e2e_limit}"
  if (( ${#prev_e2e_comment} > prev_e2e_limit )); then
    prev_e2e_snippet="${prev_e2e_snippet}"$'\n'"... (E2E 评论已截断以控制评审 context 体积)"
  fi

  # 读取既有 E2E 必验基线：若 Issue 正文未变更且非 E2E return_to_review 交接，宿主机将锁定既有 e2e_checks 防止把 E2E 故障现场倒灌为新前置条件
  e2e_baseline_file="${review_dir}/e2e-checks-baseline.json"
  baseline_e2e_checks="[]"
  baseline_e2e_plan="[]"
  baseline_issue_body_sha=""
  e2e_baseline_locked=0
  e2e_baseline_section=""
  if [[ -s "$e2e_baseline_file" ]] && "$JQ_BIN" -e '(.e2e_checks | type == "array") and (.e2e_checks | length > 0)' "$e2e_baseline_file" >/dev/null 2>&1; then
    baseline_e2e_checks="$("$JQ_BIN" -c '.e2e_checks | sort' "$e2e_baseline_file")"
    baseline_e2e_plan="$("$JQ_BIN" -c '.e2e_plan // []' "$e2e_baseline_file")"
    baseline_issue_body_sha="$("$JQ_BIN" -r '.issue_body_sha // ""' "$e2e_baseline_file")"
    if (( is_e2e_handoff == 0 )) && [[ "$issue_body_sha" == "$baseline_issue_body_sha" ]]; then
      e2e_baseline_locked=1
      _bl_items="$("$JQ_BIN" -r -L "$SCRIPT_DIR" --argjson checks "$baseline_e2e_checks" --argjson plan "$baseline_e2e_plan" '
        include "workflow-e2e";
        if $plan | valid_e2e_plan then $plan[] | "- " + .id + " " + .scenario
          + "\n  - 入口 " + .entrypoint + "\n  - 预检 " + .preflight_hint
          + "\n  - 首跑保留 " + (.preserve_first_run | tostring)
        else required_e2e_items($checks; $plan)[] | "- " + .id + " " + .description end
      ' <<<"null")"
      e2e_baseline_section=$'\n\n'"## 已锁定 E2E 必验基线（宿主机防漂移保护）"$'\n'"- 本 PR 既往 approve 已确立以下 \`e2e_checks\` / \`e2e_plan\` 基线，且关联 Issue 正文未发生变更、本轮亦非 E2E \`return_to_review\` 交接。"$'\n'"- **禁止将上轮 E2E 报告中的外部 OS/桌面故障现场倒灌为必验条件。** 保留既有条款和全部场景编号、顺序、描述与首跑要求。在这些内容一致时，可以更新现有场景的执行入口、启动参数、预检和候选能力依据："$'\n'"${_bl_items}"
    fi
  fi

  _review_base_ref="origin/${base_branch}"
  if ! task_uses_remote_git "$pr_num" || ! "$GIT_BIN" -C "$review_wt" rev-parse --verify --quiet "${_review_base_ref}^{commit}" >/dev/null; then
    _review_base_ref="${base_branch}"
  fi
  review_diff_metrics_json="$(compute_diff_metrics "$GIT_BIN" "$JQ_BIN" "$review_wt" "$_review_base_ref" HEAD)"
  acceptance_dir="${E2E_ROOT:-$STATE_ROOT/e2e}/issue-$issue_num"
  budget_body="$(resolve_effective_budget_body "$JQ_BIN" "$acceptance_dir" "${issue_body:-}")"
  review_test_budget_raw="$(parse_issue_test_budget "$budget_body" missing)"
  review_prod_budget_raw="$(parse_issue_prod_budget "$budget_body" missing)"
  review_qa_budget_raw="$(parse_issue_qa_budget "$budget_body" missing)"
  review_budget_error=""
  if [[ -s "$acceptance_dir/repair.json" ]]; then
    review_budget_error="$(issue_budget_error "$budget_body" "$review_prod_budget_raw" "$review_test_budget_raw" "$review_qa_budget_raw")"
  elif [[ -n "$issue_num" && -n "$budget_body" ]]; then
    _raw_budget_err="$(issue_budget_error "$budget_body" "$review_prod_budget_raw" "$review_test_budget_raw" "$review_qa_budget_raw")"
    if [[ "$_raw_budget_err" == 无法解析已声明的预算* ]]; then
      review_budget_error="$_raw_budget_err"
    fi
  fi
  if [[ -n "$review_budget_error" ]]; then
    budget_block_md="$("$CAT_BIN" <<EOF
### ${ENGINE_NAME} 独立评审前置拦截：Issue 预算格式无效

- PR #${display_pr_num}（关联 Issue #${display_issue_num:-"(未关联)"}）当前有效预算无法解析：${review_budget_error}
- 已将状态切为 \`${LABEL_PREFIX}blocked\`，请修正预算声明后再重新进入评审（本次不消耗评审轮次）。
EOF
)"
    printf '%s\n' "$budget_block_md" | gh_state comment pr "$pr_num" - "$REVIEW_COMMENT_MARKER" || true
    gh_state set-state pr "$pr_num" blocked || true
    if [[ -n "$issue_num" ]]; then
      printf '%s\n' "$budget_block_md" | gh_state comment issue "$issue_num" - "$REVIEW_COMMENT_MARKER" || true
      gh_state set-state issue "$issue_num" blocked || true
    fi
    end_ts="$("$DATE_BIN" '+%F %T')"
    printf '[%s] PR #%s 有效预算格式无效，已直接切为 %sblocked：%s\n' \
      "$end_ts" "$pr_num" "$LABEL_PREFIX" "$review_budget_error" >&2
    printf '[%s] [codex-review] PR #%s (Issue #%s) -> budget-blocked (%sblocked)\n' \
      "$end_ts" "$pr_num" "${issue_num:-?}" "$LABEL_PREFIX" >> "$ACTIVITY_LOG"
    loop_finish_or_sleep 5 0
    continue
  fi
  if [[ -s "$acceptance_dir/repair.json" ]]; then
    _repair_raw="$(<"$acceptance_dir/repair.json")"
    e2e_baseline_section+=$'\n\n'"## 原纯验收失败上下文（修复 PR 必保留原场景复验）"$'\n'"请将原验收失败场景保留为修复后必验项，核对修复范围、单测和 Lite 覆盖。"$'\n''```json'$'\n'"${_repair_raw:0:4000}"$'\n''```'
  fi
  review_test_budget="${review_test_budget_raw/missing/0}"
  review_prod_budget="${review_prod_budget_raw/missing/0}"
  review_qa_budget="${review_qa_budget_raw/missing/0}"
  review_metrics_md="$(render_diff_metrics_markdown "$JQ_BIN" "$review_diff_metrics_json" "$review_test_budget" "$review_prod_budget" "$review_qa_budget")"

  # 若为第 2 轮及以上复审，自动带入上一轮的阻塞问题清单与本轮增量 diff 以约束复审收敛
  prev_review_section=""
  prev_verdict_file=""
  blocker_history='{}'
  blocker_history_section=""
  rereview_delta_section=""
  if [[ -f "${review_dir}/blocker-history.json" ]]; then
    blocker_history="$(<"${review_dir}/blocker-history.json")"
    if [[ "$blocker_history" != '{}' ]]; then
      blocker_history_section=$'\n\n'"## 本 PR 历次评审的阻塞根因"$'\n'
      blocker_history_section+="$("$JQ_BIN" -r '
        to_entries[] | "- " + .key + "（已出现 " + (.value.review_keys | length | tostring)
          + " 轮）" + (if (.value.review_keys | length) >= 2 then " [⚠️ 请复核历次关闭证据]" else "" end)
          + " · " + .value.location + "：" + .value.description
          + "\n  - 关闭条件。" + .value.verification
      ' <<<"$blocker_history")"
    fi
  fi
  if (( current_round >= 2 )); then
    if (( cycle_round >= 2 )); then
      prev_verdict_file="${review_dir}/last_verdict.json"
      if [[ ! -s "$prev_verdict_file" ]]; then
        prev_verdict_file=""
      fi
      if [[ -n "$prev_verdict_file" && -s "$prev_verdict_file" ]]; then
        prev_blocking="$("$JQ_BIN" -r '
          if (.blocking_issues | length) > 0 then
            [.blocking_issues[] | "- " + (.id // "未编号") + " · [" + .severity + "] `" + .location + "`\n  " + .description
              + "\n  - 修复建议。" + .suggestion + (if .verification then "\n  - 关闭条件。" + .verification else "" end) + "\n  - 上轮核验：" + ([.stage, .failure_key, .regression_base] | map(select(. != null and . != "")) | join(" / "))] | join("\n")
          else
            "- (上一轮无阻塞项)"
          end
        ' "$prev_verdict_file" 2>/dev/null || true)"
        if [[ -n "$prev_blocking" ]]; then
          prev_review_section=$'\n\n'"## 上一轮阻塞问题清单（本轮重点核验收敛）"$'\n'"${prev_blocking}"
        fi
      fi
    fi

    if [[ -n "$prev_reviewed_sha" ]]; then
      if [[ "$prev_reviewed_sha" == "$head_sha" ]]; then
        rereview_delta_section=$'\n\n'"## 本轮增量变更（复审主要核对范围）"$'\n'"- 本轮未新增代码提交（仍为 \`${head_sha:0:10}\`），仅更新了 PR 描述或验证证据；请重点核验新补充的证据是否已关闭上一轮阻塞项。"
      elif "$GIT_BIN" -C "$REPO_ROOT" cat-file -e "${prev_reviewed_sha}^{commit}" 2>/dev/null \
        && "$GIT_BIN" -C "$REPO_ROOT" cat-file -e "${head_sha}^{commit}" 2>/dev/null; then
        delta_commits_text="$("$GIT_BIN" -C "$REPO_ROOT" log --oneline "${prev_reviewed_sha}..${head_sha}" 2>/dev/null || true)"
        delta_diff_raw="$("$GIT_BIN" -C "$REPO_ROOT" diff "${prev_reviewed_sha}..${head_sha}" 2>/dev/null || true)"
        delta_diff_snippet="${delta_diff_raw:0:MAX_DIFF_BYTES}"
        if (( ${#delta_diff_raw} > MAX_DIFF_BYTES )); then
          delta_diff_snippet="${delta_diff_snippet}"$'\n\n'"... (增量 diff 已截断，请在当前只读工作区使用 git diff ${prev_reviewed_sha:0:10}..HEAD 查看完整增量)"
        fi
        rereview_delta_section=$'\n\n'"## 本轮增量变更（\`${prev_reviewed_sha:0:10}..${head_sha:0:10}\`，复审主要核对范围）"$'\n'"\`\`\`text"$'\n'"${delta_commits_text:-"(无提交记录)"}"$'\n'"\`\`\`"$'\n'"\`\`\`diff"$'\n'"${delta_diff_snippet:-"(空增量 diff)"}"$'\n'"\`\`\`"
      fi
    fi
  fi

  pr_diff_section=""
  if (( current_round >= 2 )) && [[ -n "$rereview_delta_section" ]]; then
    pr_diff_stat="$("$GIT_BIN" -C "$review_wt" diff --stat "${_review_base_ref}...HEAD" 2>/dev/null || true)"
    pr_diff_section="## PR 累计变更文件摘要（复审轮次精简 context）"$'\n'"\`\`\`text"$'\n'"${pr_diff_stat:-"(无变更文件摘要)"}"$'\n'"\`\`\`"$'\n'"（复审已在上文注入本轮增量 diff，此处省略全量 diff 摘录以控制 context 体积；如需核对完整上下文，请在当前只读工作区按需执行 \`git diff ${_review_base_ref}...HEAD -- <path>\`。）"
  else
    pr_diff_raw="$(gh_state get-pr-diff "$pr_num" 2>/dev/null || true)"
    # 使用纯 Bash 切片截断，避免 set -o pipefail 下 printf | head 触发 SIGPIPE (141) 退出
    pr_diff_snippet="${pr_diff_raw:0:MAX_DIFF_BYTES}"
    if (( ${#pr_diff_raw} > MAX_DIFF_BYTES )); then
      pr_diff_snippet="${pr_diff_snippet}"$'\n\n'"... (diff 已截断，请在当前只读工作区使用 git diff origin/${base_branch}...HEAD 查看完整变更)"
    fi
    pr_diff_section="## PR Diff 摘录"$'\n'"\`\`\`diff"$'\n'"${pr_diff_snippet:-"(空 diff)"}"$'\n'"\`\`\`"
  fi

  lite_review_section=""
  lite_review_state=unused
  if [[ "${DEV_GATE_MODE:-none}" == "airdb-lite" ]] || {
    [[ -z "${DEV_GATE_MODE:-}" || "${DEV_GATE_MODE:-}" == "none" ]] \
      && [[ -z "$REPO" ]] \
      && [[ "$("$GIT_BIN" -C "$REPO_ROOT" remote get-url origin 2>/dev/null || true)" =~ github\.com[:/]simonjiao/airdb(\.git)?/?$ ]]
  }; then
    lite_review_state=missing
    lite_review_section="当前候选缺少可核对的 Dev Lite 用例或成功 TAP。给出 request_changes，请 Dev 对当前 SHA 重跑并交接证据。"
    if [[ -n "$issue_num" ]] && lite_cases="$(dev_lite_review_cases "${SESSIONS_ROOT:-$STATE_ROOT/sessions}/issue-$issue_num" "$issue_num" "$head_sha")"; then
      lite_review_state=ready
      lite_tap="${lite_cases%.test.mjs}-$head_sha.tap"
      lite_surefire="${lite_cases%.test.mjs}-$head_sha.surefire.log"
      lite_review_section="当前 SHA 的 Dev Lite 源文件为 $lite_cases，宿主机 TAP 为 $lite_tap。逐个读取用例、断言和 TAP。"
      if [[ -s "$lite_surefire" ]] && dev_lite_surefire_passed "$lite_surefire"; then
        lite_review_section+="宿主机隔离回环 Surefire 日志为 $lite_surefire（固定 SHA 已通过校验，可据此核实回环 HTTP 单测结果）。"
      fi
    fi
    lite_review_section+=$'\n逐项从 Issue、diff、历轮阻塞和 E2E 失败记录独立列出要验证的行为，含失败路径。核对候选单测源码与 Lite 用例的前置条件、实际调用和断言，说明旧实现会在哪条断言失败。将核对结果写入每项 requirements_coverage 的 unit_test_review 和 lite_test_review，以及相关 previous_blocker_dispositions 的 evidence；引用测试文件、用例名和断言。某层无法覆盖时写明原因和其他层证据。仅实机可验的部分关联具体 E2E 场景，仍须验证本地可复现部分。缺断言、mock 绕开被修分支或缺少本地可做的回归用例时，给出 request_changes 和具体补测条件。'
    "$JQ_BIN" '
      .properties.requirements_coverage.items |= (
        .required += ["unit_test_review", "lite_test_review"]
        | .properties += {unit_test_review: {type:"string"}, lite_test_review: {type:"string"}}
      )
    ' "$schema_file" > "$schema_file.tmp"
    mv -- "$schema_file.tmp" "$schema_file"
  elif [[ "${DEV_GATE_MODE:-none}" == "hook" && -n "$issue_num" ]]; then
    _dg_dir="${SESSIONS_ROOT:-$STATE_ROOT/sessions}/issue-${issue_num}"
    _dg_report="${_dg_dir}/dev-gate-${head_sha}.json"
    _dg_summary="${_dg_dir}/dev-gate-${head_sha}.summary.md"
    if [[ -s "$_dg_report" ]] && "$JQ_BIN" -e --arg sha "$head_sha" '.status == "passed" and .head_sha == $sha' "$_dg_report" >/dev/null 2>&1; then
      lite_review_section="宿主机 Dev Gate 已在固定提交 \`${head_sha:0:10}\` 通过（报告：\`${_dg_report}\`）。"
      if [[ -s "$_dg_summary" ]]; then
        lite_review_section+=$'\n'"$("$HEAD_BIN" -c 2400 "$_dg_summary" 2>/dev/null || true)"
      fi
    else
      lite_review_section="提示：当前提交 \`${head_sha:0:10}\` 未查到宿主机 Dev Gate 通过记录（预期 \`${_dg_report}\`）；请结合源码与测试证据审慎核查，如缺少必需验证请给出 \`request_changes\`。"
    fi
  fi

  review_plan_rules=""
  plan_rules_file="$(resolve_project_file "$REPO_SLUG" "review-plan.md" "review-plan.md" || true)"
  if [[ -n "$plan_rules_file" && -s "$plan_rules_file" ]]; then
    review_plan_rules="$(<"$plan_rules_file")"
  fi
  project_rules_section="$(render_project_rules_section review "$REPO_SLUG")"
  _task_cli_section="$(render_agent_task_cli_prompt review "${issue_num:-$pr_num}")"
  [[ -n "$_task_cli_section" ]] && project_rules_section+="${_task_cli_section}"
  if is_sqlite_task_backend && [[ ",${REVIEW_EXTRA_ADD_DIRS:-}," != *",${STATE_ROOT},"* ]]; then
    REVIEW_EXTRA_ADD_DIRS="${REVIEW_EXTRA_ADD_DIRS:+${REVIEW_EXTRA_ADD_DIRS},}${STATE_ROOT}"
  fi
  owner_notes_section=""
  _review_owner_notes="$(extract_owner_notes_for_review "$pr_num" "$issue_num")"
  if [[ -n "$_review_owner_notes" ]]; then
    owner_notes_section=$'\n\n'"## 近期 Owner / 维护者裁决与补充指引（仅采纳授权成员评论）"$'\n'"${_review_owner_notes}"
  fi

  "$CAT_BIN" > "$prompt_file" <<EOF
你是一名独立、严谨的代码评审者（Independent Reviewer）。请严格依据原始 Issue 要求，评审以下 Pull Request 的实际代码变更。

## PR 信息
- PR: #${display_pr_num} (${pr_url})
- 标题: ${pr_title}
- 分支: \`${head_branch}\` -> \`${base_branch}\`
- 最新 Commit: \`${head_sha}\`
- 评审轮次: 本周期第 ${cycle_round} 轮（累计第 ${current_round} / ${MAX_TOTAL_REVIEW_ROUNDS} 轮，绝对硬上限 ${MAX_HARD_REVIEW_ROUNDS} 轮；同条件连续失败 ${prev_stalled_rounds} / ${MAX_STALLED_REVIEW_ROUNDS} 轮，单阻塞连开上限 ${MAX_OPEN_BLOCKER_ROUNDS} 轮）

### PR 描述
${pr_body:-"(empty)"}

## 关联 Issue 要求
${issue_section}${owner_notes_section}${e2e_handoff_section}${final_gate_e2e_section}${e2e_baseline_section}${prev_review_section}${blocker_history_section}${rereview_delta_section}

${lite_review_section}
${review_plan_rules}${project_rules_section}

## 变更规模与测试/QA 复核信号（宿主机实测）
${review_metrics_md}

## 既有 E2E 验收状态与免测判断依据
- 是否存在通过的远端 QA 证据（\`${E2E_EVIDENCE_BRANCH}\`）: \`${prior_e2e_has_pass}\`
- 已通过 E2E 的提交 SHA: \`${prior_e2e_sha:-(无)}\`（是否当前 PR 提交 \`${head_sha:0:10}\` 的祖先: \`${prior_e2e_is_ancestor}\`）
- 证据归档目录: \`${prior_e2e_rel:-(无)}\`（分支快照 \`${prior_e2e_branch_sha:0:10}\`）
- 自已通过 E2E 提交以来的增量提交（\`${prior_e2e_sha:0:10}..${head_sha:0:10}\`）:
\`\`\`text
${prior_e2e_delta_commits:-"(无或未关联)"}
\`\`\`
- 自已通过 E2E 提交以来的增量 diff 统计:
\`\`\`text
${prior_e2e_delta_stat:-"(无或未关联)"}
\`\`\`
- 最近一次 E2E 验收评论摘录:
${prev_e2e_snippet:-"(无 E2E 验收评论)"}

${pr_diff_section}

## 评审准则（务必遵守）
1. 当前工作目录是 PR 最新提交（\`${head_sha}\`）的只读检出，请按需阅读完整源文件、调用点与相关单元测试以核实证据，不要轻信 PR 描述中的自我声明。你当前运行在离线 \`read-only\` 沙箱中，网络与 \`gh\` CLI 访问已被有意禁用；所有 GitHub PR/Issue/E2E 快照已由宿主机脚本通过 \`gh-state.sh\` 注入本提示词，**禁止在沙箱内执行 \`gh\` 命令**，也不要在 \`non_blocking_notes\` 中抱怨或记录沙箱禁止 \`gh\` 访问。
2. 逐项核对原始 Issue 需求是否完整实现，重点检查：正确性、边界条件、方言/兼容性、安全与并发隐患、回归风险、以及是否补充了合理的内部单元测试。
   - 若改动扩展了兼容行为或改变共享模块、持久化数据、状态机等现有契约，请核对 Issue 中的具体要求或已有授权。将当前 PR 引入的未授权扩展列为阻塞项，指出需要收回的改动或待确认的范围。
   - 修复建议也须遵守相同的授权范围，并**先做数据模型可行性自检**。发现读取或展示口径不一致时，优先建议在读取或展示层处理，并核查是否能保留现有写入、摘要和重放行为。证据无法确认根因时注明证据缺口。若满足 Issue 必须变更持久化或共享契约且缺少授权，或**在不改现有持久化/共享契约的前提下无法无歧义区分某多步草稿/历史中间态**（继续退回只会迫使 Dev 叠启发式补丁或大幅超预算），或某项未关闭阻塞的唯一缺口是需要 Owner/人工明确批准或豁免（例如 Issue 显式设定的硬门限/范围豁免，且当前实现与测试已去重收拢、无法靠 Dev 继续改代码满足），输出 \`request_changes\`，将 \`requires_human_decision\` 设为 \`true\`，并在修复建议中写明待授权的契约、保守降级/豁免选项和影响（严禁在仅缺人工裁决或不可判边界时填 \`false\` 退回 Dev 空转）。其余情况该字段为 \`false\`。
3. **关于 E2E 验证、测试规模与产品验收边界（严禁将产品验收扩散到 QA 自身可靠性）**：本工作流明确约定开发阶段仅做内部验证（构建/类型检查/单元测试），**不要因为“未执行 E2E 测试”而给出 request_changes**；若需提示人工验收点，可写在 \`non_blocking_notes\` 中。若目标仓库维护了可复用 QA/E2E 入口，且本 PR 为新增**长期核心用户主链路**按仓库 \`REUSE / EXTEND\` 规范对既有入口/驱动做了最小扩展（并通过静态/路由/入口守卫检查），视为合理的测试资产沉淀，**不要将其误判为范围蔓延或要求开发期实跑真实 E2E**；但必须严格守住三条红线：
   - **严禁把 QA 脚手架自身可靠性当成产品 PR 阻塞项或 E2E 场景**：功能 PR 的 Review 与 \`e2e_plan\` 只验证产品需求与业务边界；隔离实例的异常兜底销毁由宿主机清理钩子与 \`./qa/env.sh destroy\` 统一负责。**Review 不得在功能 PR 复审中追加跨单通用 QA 底座需求作为阻塞项，也禁止在功能 PR 中要求新增 QA 故障注入探针（如 \`fail-before-guest\`、\`missing-current-sample\`、\`wait-before-fixture-write\`、\`revoke-before-exit\`）、按次恢复/重试状态机、或专门验证 QA 脚本自身异常恢复分支的 \`blocking_issues\` / \`e2e_plan\` 场景**（此类通用 QA 底座需求一律记入 \`non_blocking_notes\` 供终审沉淀为独立 QA 基础设施 Issue，不得阻塞功能 PR）。
   - **严禁把一次性验收代码沉淀为长期维护 \`qa/\` 代码**：一次性性能压测、大批量合成造数、临时表锁/故障复现等仅服务于单次 Issue 验收的脚本，应由独立 E2E 在临时目录执行并归档到 \`qa/e2e-evidence\`，**禁止要求 Dev 将其合入仓库长期维护的 \`qa/\` 目录**；若发现功能 PR 在 \`qa/\` 中堆砌了大量一次性造数/探针代码或改动通用 QA 运行时底座（如 \`qa/browser-runtime*\`、\`qa/env.*\`），应要求收回/精简。
   - **严禁在功能 PR 中派生「针对 QA 的单元测试（QA-of-QA）」**：\`qa/test_*\`、\`qa/test-*\` 等针对 QA 脚本自身的单测仅随独立的 QA 基础设施 Issue 维护；功能 PR 对 \`qa/\` 入口的轻量业务扩展只需通过语法/入口守卫检查，**禁止以“缺少 QA 脚本分支/故障恢复单测”退回 Dev**；若功能 PR 新增了大量非必要的 \`qa/test_*\` 代码，应视为范围膨胀要求收回。
   - **目标 QA 环境的预检和实测都交给独立 E2E。** 可在 Dev 验证的代码缺陷与测试缺口按原流程关闭。仅在目标环境可执行的关闭条件（含真实二进制的轻量预检），在核实候选入口与本地证据后作为必验项写入 \`requirements_coverage\`（\`requires_real_e2e=true\`、\`scheduled_e2e\`）并关联 \`e2e_plan\`。实机步骤尚未执行本身不构成 Dev 阻塞，也不能被替身测试当成实机通过。复审可据此关闭已验证的代码缺陷，证据写明剩余实测对应的场景 ID。
   - **区分 Dev 离线沙箱回环端口限制（\`EPERM\`）**：Codex Dev 运行在禁网络沙箱中，无法直接绑定 \`127.0.0.1\` 回环端口（如本地 \`HttpServer\` 夹具）。在启用宿主机 Dev Lite 的仓库中，若某定向后端单测因回环 \`EPERM\` 缺少宿主机通过记录，应指示 Dev 保留原回环夹具与断言并将精确选择器写入 \`\$TMPDIR/dev-lite-surefire.txt\`，由宿主机隔离回环容器在固定候选 SHA 执行并归档 Surefire 日志（严禁要求 Dev 在离线沙箱内直接跑通回环套接字测试造成死循环）；若测试依赖真实外部引擎或完整宿主机网络且源码与等价对照已确认，则按上条纳入 \`e2e_plan\` 由独立 E2E 在固定 SHA 执行。
   - **Review 必须先核对每条 E2E 必验项的前置条件（且在首轮即一次性核对完毕）**：你列出的每一条 \`e2e_checks\` 都要能明确指出账号、权限、数据与服务如何准备，并核对候选版本实际具备该能力。把场景所需启动参数放进 \`e2e_plan[].entrypoint\` 和对应的 \`preflight_hint\`，让 QA 在目标环境按场景启用。配置中已有的路径按项目环境说明取值。当 PR 涉及目标引擎默认关闭的可选开关/插件/权限/工作负载组时，首轮说明正常启用与常规 \`try/finally\` 恢复方式即可，**不得借此在功能 PR 追加故障注入探针或 QA 自身容错状态机**。
     - 若某条必验场景依赖**长期复用的核心页面主链路**且现有维护入口缺少基本执行入口，才可要求 Dev 在同一 PR 做最小业务入口扩展；若仅需一次性造数、压测或临时故障复现步骤，直接写清步骤交由独立 E2E 临场执行并归档证据，**不要为此退回 Dev 改写 \`qa/\`**。
     - 若某条设想场景依赖候选版本尚未支持的能力（例如候选后端仅接受单组登录凭据却要求实测双账号登录），**禁止将不可执行的前置条件写入 \`e2e_checks\`**；应先核对 Issue 范围及已有单测/组件测试是否已满足对应回归，仅保留候选版本可真实执行的 E2E 必验项，或明确可用的准备路径后再裁定。
   - 若 PR 已扩展维护入口而原始 Issue 同时明确要求真实引擎/浏览器下的业务反例或边界场景（如跨对象/无权拒绝、并发或慢响应切表），可在维护入口以最小增量覆盖或在 \`e2e_checks\` 中由 E2E 独立执行，严禁借机扩展 QA 脚手架自身容错探针。
3.1 **E2E 路由裁定（\`e2e_decision\` 与 \`e2e_decision_reason\`）**（当 \`verdict == "request_changes"\` 时固定输出 \`run_e2e\`；当 \`verdict == "approve"\` 且开启 \`ALLOW_SKIP_E2E=1\` 时决定是否跳过 E2E 直达终审）：
   - \`run_e2e\`（默认保守选项）：涉及运行时代码/接口/数据库/前端交互/运行配置改动，且尚未针对当前运行时行为完成 E2E 验收（或上次 E2E 通过后的新改动影响了运行时行为）。
   - \`skip_not_needed\`：本次整个 PR 仅改动文档（\`docs/\`、\`*.md\`）、注释、纯单元测试、静态检查/格式化或构建元数据，完全不改变运行时行为，或原始 Issue 明确说明无需 E2E。
   - \`skip_already_passed\`：本 PR 或关联 Issue **已经通过过 E2E 验收**（\`has_pass=true\` 且 \`is_ancestor=true\`），且满足以下任一条件时可直接进入 \`final-gate\` 避免重复 E2E：① 自已通过 E2E 的提交（\`${prior_e2e_sha:-(无)}\`）之后无新增改动或增量改动全部为非运行时改动（文档、单测、命名整理、注释等）；或 ② Issue 正文中存在 **Owner 明确授权免重跑全量 E2E 的窄范围局部修订**，且本次增量严格落在该授权范围内并通过完整内部单测，不破坏既有 E2E 结论。
4. **严格区分阻塞项与范围外建议（务实分级，禁止范围蔓延）**：
   - 若内部测试或长期 QA 超限，对照当前 SHA 的用例与夹具 diff、Issue 验收项及 Dev 的逐文件说明，在评审总结中写明是否认可及对应断言。认可必要覆盖且其他检查通过时返回 approve，继续 QA；发现重复时返回 request_changes，指出具体文件、用例、重复验证的断言和可复用的已有用例，交回 Dev。仅行数超出估算无需人工调整预算。
   - 仅将「违反原始 Issue 明确验收标准、真实运行崩溃（如空指针 / \`TypeError\`）、本次改动引入的真实数据正确性/安全回归、缺少关键内部单测、或对照上方宿主机实测变更规模与 PR 验证覆盖表存在明显的**重复/低价值测试膨胀、无正当理由超出生产/测试/QA 规模估算、为单一功能平行重造仓库既有机制、把一次性验收探针/造数沉淀为长期 \`qa/\` 代码、在功能 PR 中夹带通用 QA 运行时底座改造或新增非必要 QA 自身单测（\`qa/test_*\`）**」列入 \`blocking_issues\` 并返回 \`request_changes\`（指明应复用收拢或精简拆出的具体文件与范围）。
   - **首轮复用核查与缺陷优先（禁止因超规模提前早退）**：**安全、数据正确性、并发与状态机缺陷的优先级永远高于规模/复用**。当生产代码或测试/QA 增量超出 Issue 参考上限，或宿主机实测「最大新增文件」中出现体量较大的 \`[新建]\` 文件时，首轮评审应核查仓库是否已有同类模块/生命周期/夹具可复用扩展，发现平行重造时在首轮即以单一根因要求收拢复用；但**严禁在发现超规模或平行重造后就提前结束评审或略过其余文件**——diff 摘录被截断时必须在只读工作区用 \`git diff\` 覆盖全部变更文件，并在同一轮把所有真实功能/安全/数据缺陷与复用收拢项一并报出。**同类根因横向一次扫全**：初审一旦确认某类系统性缺陷（如被动只读导航写库、权限绕过、跨版本/跨窗口身份归因），必须在当轮顺着调用链与文件把本次 PR 涉及的全部同类入口一次扫完、打包列出，严禁分多轮逐个挤牙膏式发现同类漏点。
   - 超过预算阈值的生产代码、内部测试或长期 QA，由 Review 按验收条件逐项裁定。必要且验证充分时，在摘要说明认可理由，其他检查通过即可 approve；有可精简的实现或用例时，指出具体位置和可复用入口后退回 Dev。若 Issue 正文或既有阻塞条件明确要求对硬门限给出 Owner 豁免批准，且剩余实现/测试已确认必要、无可再删的重复项，必须将 \`requires_human_decision\` 设为 \`true\` 暂停等待人工裁决，禁止以“未见明确超限批准”为由反复退回 Dev 逐行压缩。
   - **提关闭条件时尊重预算**：在 \`blocking_issues[].verification\` 中要求补齐测试或 QA 覆盖时，优先要求复用既有夹具并以表驱动/参数化合并同类边界，避免在单条阻塞里堆砌过多重复故障变体或脚手架把测试/QA 规模推爆 Issue 预算。
   - **以下情况若认为有参考价值，一律放入 \`non_blocking_notes\`（作为非阻塞项记录），不得阻塞通过**：
     - 超出原始 Issue 范围的延伸需求、次要/极端边缘的 UI 展示优化、仓库历史既有问题或轻微风格建议；
     - 仅在人工伪造非法内部 JSON 结构（例如后端内部契约字段被篡改为非预期类型）或极罕见理论标识符构造下才触发的额外防御；
     - 原始 Issue 未要求的次生状态机改造、非关键 UI 列表刷新优化、既有共用模块历史去重行为调整，以及仅在多重异常/并发叠加（如权限失败 + 定时扫描重叠 + 特定 SQLSTATE 细分）下才触发的极端边缘场景（可留待终审合入后沉淀为独立 Follow-up Issue）。
5. **复审硬性收敛门禁（第 2 轮及以上，务必严格执行）**：
   - **限定复审范围（不放过真实严重漏洞）**：第 2 轮及以后复审主要核验两件事：① 上一轮列出的阻塞问题是否已实质修复；② 本轮增量变更是否引入新的运行崩溃、明显逻辑错误或对原始 Issue 核心验收标准的回归。但若在核验重构/收拢或完整调用链时，发现了**本 PR 引入的真实运行崩溃、权限/安全漏洞或核心数据损坏**，即使该缺陷位于本轮未改动的本 PR 变更代码中，也必须作为阻塞项拦下（不因“只看增量”而放过真实漏洞）。
   - **区分本 PR 回归与既有周边入口历史缺口（r3+ 及 E2E 退回复核收敛）**：在第 3 轮及以上复审或 E2E \`return_to_review\` 复核中，若发现某个**非本次 PR 改动引入**、且不在原始 Issue 显式变更范围内的既有周边端点/旧操作入口存在历史性权限或行为一致性缺口（例如未改动该端点，仅因本单收紧了相邻路径而显露出的存量缺口），**不得在后期轮次借机扩大当前 PR 范围反复打回 Dev**，而应清晰记入 \`non_blocking_notes\`（供终审合入后自动沉淀为独立 follow-up Issue）；除非原始 Issue 明确要求一并修改该入口，或本 PR 改动直接新引入/恶化了该安全漏洞或数据损坏。
   - **严禁防御套娃与 \`moving the goalposts\`（含借原 \`id\` 标 \`open\` 变相加码）**：复审判定上一轮阻塞 \`id\` 为 \`closed\` 还是 \`open\`，**只对照上一轮 \`verification\` 已写明的关闭条件**；该关闭条件已满足则必须标 \`closed\`。**禁止针对开发按上一轮意见新增的降级/错误/预检/QA 防御代码继续深挖二阶、三阶极端边界，既不得追加新的 \`blocking_issues\`，也不得借「沿用原 \`id\` 标为 \`open\`」把上一轮 \`verification\` 未提及的新极端输入或次生边角塞回旧阻塞**（非真实核心业务 crash、权限/安全漏洞或核心数据损坏）。对第 3 轮及以上复审中才构造出的多步人为草稿/状态折返序列（例如确认后刻意短暂接回再移除），若在不扩写持久化契约的前提下无法干净收口，应记入 \`non_blocking_notes\` 或设 \`requires_human_decision: true\` 请 Owner 裁决，禁止继续作为普通 \`request_changes\` 逼 Dev 叠补丁。**复审非严重测试重复不单独阻塞**：进入第 2 轮及以上复审后，当所有功能、安全、数据正确性与契约缺陷均已关闭，若仅剩局部测试夹具微重复或因响应复审补测产生的合理超行（不存在成片复制粘贴、无价值水测试、平行重造模块或夹带通用 QA 底座/QA-of-QA 单测），一律写入 \`non_blocking_notes\` 并直接 \`approve\` 放行进入 E2E，不再为此单独打回返工。此类有价值的次生发现一律写入 \`non_blocking_notes\`（终审合入时可自动建 follow-up Issue）并给出 \`verdict: "approve"\`，让 PR 进入真实 E2E 验收。
6. 最终输出必须严格符合提供的 JSON Schema，使用简洁清晰的中文表述。
   - 退回 Dev（request_changes）时 e2e_checks、e2e_plan、条款的 e2e_plan_ids 均填 []。后续需要实测的条款在 evidence 说明，批准时再排期。
   - **必验条款编号与放行去向门禁（\`requirements_coverage\` 与 \`e2e_plan\` 强对应）**：为 Issue 中的每条核心功能与必验条款分配稳定编号 \`id\`（优先沿用 Issue 正文中的显式编号如 \`REQ-VIEWER-E2E\`，否则按顺序编为 \`R1\`、\`R2\`…），并如实标注 \`requires_real_e2e\`（凡明确要求真实浏览器/真实登录/多账号/真实引擎验收的条款必须为 \`true\`）。放行（\`verdict: "approve"\`）前，**每条条款都必须有明确且可核验的 \`disposition\` 去向**，宿主机将硬性拦截遗漏：
     - \`verified_evidence\`：当前检出已有充分证据证明满足；**对于 \`requires_real_e2e: true\` 的条款，仅当已有作为当前提交祖先的通过 E2E 证据（\`prior_e2e_has_pass=true\` 且 \`is_ancestor=true\`）时才可用 \`verified_evidence\`，禁止用单测/MockMvc 替代真实登录或真实浏览器验收**；
     - \`scheduled_e2e\`：已排入本轮可执行的 \`e2e_plan\` 场景，\`e2e_plan_ids\` 非空且每一项 ID 均存在于 \`e2e_plan\`，同时 \`e2e_decision\` 必须为 \`run_e2e\`；
     - \`owner_waived\`：Issue 正文或 PR 评论中存在明确的 Owner 免测/收窄批准，\`waiver_ref\` 写明具体批准依据；
     - \`open_blocker\`：尚未满足且未排入可执行计划，此时**只能输出 \`request_changes\`**（禁止对仍为 \`partial\`/\`missing\` 且未排入 \`e2e_plan\` 也无 Owner 免测批准的条款输出 \`approve\`，也禁止在 \`e2e_checks\` 中擅自将未获豁免的必验条款写为 \`NOT_RUN\`）。
   - 每个可独立验证的关闭条件使用稳定的 kebab-case id。verification 写清「前置状态/边界输入 → 操作/触发条件 → 可观测预期结果」。stage 填 behavior（行为仍错）、regression（行为已修，回归用例失效）、acceptance（其他验收失败）或 unverified（证据不足）。failure_key 用稳定短 ID 标识具体前提与原因，未验证时留空。
   - 可本地复现的行为缺陷填写 regression_base（缺陷提交完整 SHA，返工时沿用）。关闭前核对同一用例在等价环境命中前提，旧版败于目标断言、候选通过。evidence 引用版本、用例和命令，old_output 和 candidate_output 摘录两次结果。编译失败或其他断言失败视为未验证。仅实机可验的条件排入具名 E2E 场景。其他验收按原要求检查，对照字段留空。
   - **上一轮阻塞项显式处置（\`previous_blocker_dispositions\`）**：首轮（本周期第 1 轮）填 \`[]\`；第 2 轮及以上复审时，**必须为上一轮每一个阻塞 \`id\` 逐项填写 \`status\`（\`closed\`、\`progressed\` 或 \`open\`）和基于当前只读工作树实测/代码核验的 \`evidence\`**。标 \`closed\` 时不得再将该 \`id\` 列入本轮 \`blocking_issues\`（严禁通过给旧阻塞改新 ID 来制造伪关闭）；部分满足原关闭条件时标 progressed，old_output 与 candidate_output 分别记录上轮和本轮可核对的断言或代码位置，evidence 写明已解决部分与剩余条件。仅换表述、改行数或重复引用既往已认可的改动，仍标 open。标 open 或 progressed 时须在本轮 \`blocking_issues\` 中沿用原 \`id\`；给出 \`approve\` 时上一轮所有阻塞 \`id\` 均须显式标为 \`closed\`。
   - 通过评审时，用 \`e2e_checks\` 列出本次按 Issue 和现有契约必须实测的场景。每项用一行写清前置条件（含账号、权限、数据与服务如何准备，且确认候选版本支持）、操作和预期结果；同时在 \`e2e_plan\` 中为每条必验场景逐项填写结构化前置计划（**\`e2e_checks\` 与 \`e2e_plan\` 必须严格一一对应且数组长度完全一致，禁止把同一场景拆成多条 \`e2e_checks\`**；\`id\` 如 \`E1\`、\`scenario\` 与对应场景一致、\`capability_basis\` 候选版本实际能力依据、\`entrypoint\` 维护 QA 入口或命令、\`preflight_hint\` 轻量预检方法、\`preserve_first_run\` 是否要求保留首跑原始产物不被复跑覆盖）。例如，涉及延续已有数据或运行进度的改动，应说明如何基于真实的已有状态验收。**同一提交多轮对照时避免不必要的环境反复重建**：可恢复的正向变体默认允许复用同一已就绪的隔离环境（每轮仍保持独立 \`attempt\`、测试对象与报告，轮间确认前置运行已达终态且临时进程/资源已回收，并按本轮对象标识与前后增量核对而非硬编码全局总数）；**零写入的预检拒绝或启动前失败反例（如错 SHA 拒绝、\`fail-before-guest\`）应明确允许在同配置空实例执行正向写入场景之前复用同一套已就绪空实例顺序执行（每项后核对零残留与原值恢复），禁止为此类零写入反例要求单独 \`fresh\` 重建整套引擎集群**；仅对破坏性故障场景或相互污染的写入变体要求独立全新环境。**控制 \`e2e_plan\` 总耗时在 40 分钟 E2E 门禁内可行**：当计划已包含重型正式容器 CI（\`qa/ci/run.sh\`）或 DinD 升级验证（约占 11–13 分钟，且受宿主机内存互斥约束必须与 \`./qa/env.sh\` 集群串行执行）时，禁止在次要反例上堆叠冗余的 \`fresh\` 集群重建——例如主场景已验证双向初始值（如 \`NO\`/\`YES\`）恢复时，次要缺样反例只需覆盖代表性单侧，共享同一暂停点与初始状态的探针检查（如 \`wait-before-fixture-write\` 下的超时锁探针与 TERM 中断恢复）应合并在同一套 \`fresh\` 空实例上顺序取证，在不削弱任何验收条款的前提下把全量 \`e2e_plan\` 控制在 40 分钟以内。**严禁将上轮 E2E 报告中偶发或外部桌面/OS 环境故障现场（原始 Issue 未要求的条件）倒灌改写为新的 \`e2e_checks\` 前置条件**；复审沿用既有基线，仅在收到 E2E \`return_to_review\` 交接或关联 Issue 正文已更新时才允许变更 \`e2e_checks\`。存在必验场景时使用 \`run_e2e\`。无额外必验场景或要求修改时 \`e2e_checks\` 与 \`e2e_plan\` 均填 \`[]\`。
EOF

  if (( invalid_count == 1 )); then
    previous_output="$("$JQ_BIN" -r .report "$invalid_state")"
    {
      printf '\n## 修正上次评审报告（仅一次）\n宿主机拒收原因：%s。复用下方已有核验和证据，修正报告中不一致的字段后输出完整 JSON。\n' "$invalid_reason"
      "$HEAD_BIN" -c 64000 -- "$previous_output" || true
    } >> "$prompt_file"
  fi

  if [[ "$REVIEW_ENGINE" == "agy" ]]; then
    round_effort="$AGY_EFFORT"
    if (( current_round >= 2 )) && [[ -n "$AGY_REREVIEW_EFFORT" ]]; then
      round_effort="$AGY_REREVIEW_EFFORT"
    fi
  else
    round_effort="$CODEX_REASONING_EFFORT"
    if (( current_round >= 2 )) && [[ -n "$CODEX_REREVIEW_REASONING_EFFORT" ]]; then
      round_effort="$CODEX_REREVIEW_REASONING_EFFORT"
    fi
  fi

  review_tmpdir="${TMP_ROOT}/review-pr-${pr_num}-${run_ts}"
  "$MKDIR_BIN" -p "$review_tmpdir"

  local_review_add_dirs=()
  if [[ -n "${REVIEW_EXTRA_ADD_DIRS:-}" ]]; then
    _red=""
    _red_list=()
    IFS=':' read -r -a _red_list <<<"$REVIEW_EXTRA_ADD_DIRS"
    for _red in "${_red_list[@]}"; do
      if [[ -n "$_red" && -d "$_red" ]]; then
        local_review_add_dirs+=("$_red")
      fi
    done
  fi

  prev_blocker_ids_json='[]'
  prior_defects='{}'
  if (( cycle_round >= 2 )) && [[ -n "$prev_verdict_file" && -s "$prev_verdict_file" ]]; then
    prior_defects="$("$JQ_BIN" -c '[.blocking_issues[] | select((.regression_base // "") != "") | {key:.id,value:.regression_base}] | from_entries' "$prev_verdict_file")"
    prev_blocker_ids_json="$("$JQ_BIN" -c '[(.blocking_issues // [])[].id] | unique' "$prev_verdict_file" 2>/dev/null || printf '[]')"
  fi

  codex_ok=0
  codex_rc=0
  validation_error=""
  review_exec_ok=0
  if global_run_with_agent_slot "review#pr-${pr_num}" run_structured_exec_with_fallback \
    "$REVIEW_ENGINE" "$ACTIVE_MODEL" "$round_effort" "$REVIEW_FALLBACK_CHAIN_RESOLVED" \
    "$review_wt" "$prompt_file" "$schema_file" "$verdict_file" "$events_file" \
    "${review_dir}/agy-cli-${run_ts}.log" "$CODEX_TIMEOUT" \
    "auto" "1" "1" "$CODEX_SANDBOX" "$review_tmpdir" "${local_review_add_dirs[@]}"; then
    review_exec_ok=1
  else
    codex_rc=$?
  fi
  actual_engine="${LAST_EXEC_ENGINE:-$REVIEW_ENGINE}"; actual_model="${LAST_EXEC_MODEL-$ACTIVE_MODEL}"; actual_effort="${LAST_EXEC_EFFORT-$round_effort}"
  actual_engine_name="$(format_engine_display_name "$actual_engine")"; actual_model_label="$(format_engine_model_label "$actual_engine" "$actual_model" "$actual_effort")"
  if (( review_exec_ok == 1 )); then
    if [[ -s "$verdict_file" ]] && validation_error="$("$JQ_BIN" -e -L "$SCRIPT_DIR" \
      --arg lite_review "$lite_review_state" \
      --argjson prior_defects "$prior_defects" \
      --argjson prev_ids "$prev_blocker_ids_json" \
      --arg prior_pass "$prior_e2e_has_pass" \
      --arg prior_anc "$prior_e2e_is_ancestor" '
      include "workflow-e2e";
      def valid_plan:
        if . == null then true
        elif type == "array" then
          all(type == "object"
            and (.id | valid_plan_id) and (.scenario | nonblank)
            and (.capability_basis | nonblank) and (.entrypoint | nonblank)
            and (.preflight_hint | nonblank) and (.preserve_first_run | type == "boolean"))
          and (([.[] | .id] | length) == ([.[] | .id] | unique | length))
        else false end;
      def valid_dispositions($curr_ids; $v):
        if . == null then true
        elif type != "array" then false
        elif ($prev_ids | length) == 0 then true
        else
          . as $disp
          | ($disp | all(type == "object" and (.id | nonblank) and (.status == "closed" or .status == "open" or .status == "progressed") and (.evidence | type == "string")))
          and (($disp | map(.id) | length) == ($disp | map(.id) | unique | length))
          and ($prev_ids | all(. as $pid |
            ([$disp[] | select(.id == $pid)] | first) as $d
            | $d != null
            and (
              ($d.status == "closed" and ($d.evidence | nonblank) and ($curr_ids | index($pid) == null))
              or ($v != "approve" and ($curr_ids | index($pid) != null) and
                ($d.status == "open" or $d.status == "progressed"))
            )
          ))
        end;
      def valid_requirements($v; $e2e_dec; $plan_ids):
        if type != "array" then false
        elif length == 0 then true
        else
          ($prior_pass == "true" and $prior_anc == "true") as $has_prior_e2e
          | all(type == "object" and (.requirement | nonblank) and (.status == "met" or .status == "partial" or .status == "missing") and (.evidence | type == "string"))
          and (
            if $v != "approve" then true
            else
              all(. as $r |
                $r.status != "missing"
                and (
                  if ($r | has("disposition")) then
                    ($r.id | nonblank)
                    and ($r.requires_real_e2e | type == "boolean")
                    and ($r.disposition == "verified_evidence" or $r.disposition == "scheduled_e2e" or $r.disposition == "owner_waived")
                    and (
                      if $r.disposition == "scheduled_e2e" then
                        ($e2e_dec == "run_e2e")
                        and (($r.e2e_plan_ids | type == "array") and ($r.e2e_plan_ids | length > 0))
                        and ($r.e2e_plan_ids | all(. as $pid | ($plan_ids | index($pid) != null)))
                      elif $r.disposition == "owner_waived" then
                        ($r.waiver_ref | nonblank)
                      else
                        # verified_evidence: partial 不可凭空放行；要求真实 E2E 的条款无既往通过 E2E 不可仅凭单测放行
                        ($r.status == "met")
                        and (($r.requires_real_e2e | not) or $has_prior_e2e)
                      end
                    )
                  else
                    # 兼容无 disposition 旧格式：partial 在无 e2e_plan 时禁止 approve
                    ($r.status == "met") or (($e2e_dec == "run_e2e") and (($plan_ids | length) > 0))
                  end
                )
              )
            end
          )
        end;
      ([.blocking_issues[].id] | unique) as $curr_ids
      | ([(.e2e_plan // [])[] | .id // empty] | unique) as $plan_ids
      | .verdict as $verdict
      | .e2e_decision as $e2e_dec
      | (.blocking_issues | type == "array")
      and (.e2e_checks | valid_e2e_checks)
      and (.e2e_plan | valid_plan)
      and ((.e2e_plan == null or ((.e2e_plan | length) == (.e2e_checks | length)))
        or error("字段校验：e2e_plan 数量（\((.e2e_plan // []) | length)）必须与 e2e_checks 数量（\(.e2e_checks | length)）严格一致，禁止将同一场景拆为多条 e2e_checks"))
      and (.previous_blocker_dispositions | valid_dispositions($curr_ids; $verdict))
      and (.requirements_coverage | valid_requirements($verdict; $e2e_dec; $plan_ids))
      and (if $lite_review != "unused" and $verdict == "approve" then
             $lite_review == "ready" and (.requirements_coverage | length > 0 and
               all((.unit_test_review | nonblank) and (.lite_test_review | nonblank)))
           else true end)
      and (.requires_human_decision | type == "boolean")
      and ([.blocking_issues[].id] | all(type == "string" and test("^[a-z0-9][a-z0-9-]*$")) and length == (unique | length))
      and (. as $report | $prior_defects | to_entries | all(. as $p |
        any($report.blocking_issues[]; .id == $p.key and .regression_base == $p.value)
        or any($report.previous_blocker_dispositions[]?; .id == $p.key and .status == "closed"
          and (.old_output | nonblank) and (.candidate_output | nonblank))))
      and (.blocking_issues | all((.verification | nonblank)
        and (.stage as $s | ["behavior","regression","acceptance","unverified"] | index($s) != null)
        and ((if .stage == "unverified" then .failure_key == "" else (.failure_key | type == "string" and test("^[a-z0-9][a-z0-9-]*$")) end)
          or error("字段校验：blocking_issues[\(.id)].failure_key：\(.stage) " + (if .stage == "unverified" then "应留空" else "必须填写稳定的小写短横线 ID" end)))
        and ((if (.stage == "behavior" or .stage == "regression") then (.regression_base | type == "string" and test("^[0-9a-f]{40}$"))
             else .regression_base == "" or (.regression_base | type == "string" and test("^[0-9a-f]{40}$")) end)
          or error("字段校验：blocking_issues[\(.id)].regression_base：\(.stage) " + (if .stage == "behavior" or .stage == "regression" then "必须填写缺陷提交的完整 40 位小写 SHA" else "应留空或填写完整 40 位小写 SHA" end)))))
      and ((.verdict == "approve" and (.requires_human_decision | not) and (.blocking_issues | length == 0))
        or (.verdict == "request_changes" and (.blocking_issues | length > 0) and (.e2e_checks | length == 0) and ((.e2e_plan // []) | length == 0)))
    ' "$verdict_file" 2>&1 >/dev/null)"; then
      codex_ok=1
    fi
  else
    codex_rc=$?
  fi
  "$RM_BIN" -rf -- "$review_tmpdir" 2>/dev/null || true

  if (( codex_ok == 0 )); then
    if (( ${LAST_EXEC_QUOTA_EXHAUSTED:-0} == 1 )); then
      _invalid_blocked_ok=0
      printf '[%s] 警告：PR #%s 评审降级链全部层级触发配额/限流或冷却中（已登记冷却 %ss，日志：%s），稍后重试...\n' \
        "$("$DATE_BIN" '+%F %T')" "$pr_num" "${LAST_EXEC_QUOTA_WAIT_SEC:-$POLL_INTERVAL}" "$events_file" >&2
    elif (( codex_rc == 0 || invalid_count == 1 )); then
      invalid_reason="报告未通过宿主机字段校验，见 ${verdict_file##*/}"
      if (( codex_rc != 0 )); then
        invalid_reason="修正报告失败（exit=$codex_rc）"
      elif [[ "$validation_error" == *字段校验：* ]]; then
        invalid_reason="${validation_error#*字段校验：}"
      elif [[ ! -s "$verdict_file" ]]; then
        invalid_reason="缺少非空评审报告"
      elif "$JQ_BIN" -e '.verdict == "request_changes" and ((.e2e_checks | length) > 0 or (.e2e_plan | length) > 0)' "$verdict_file" >/dev/null 2>&1; then
        invalid_reason="request_changes 要求 e2e_checks 和 e2e_plan 为空数组；需要后续实测的条款留待批准时排期"
      fi
      invalid_count=$((invalid_count + 1))
      "$JQ_BIN" -n --arg key "$review_key" --arg reason "$invalid_reason" --arg report "$verdict_file" \
        --argjson count "$invalid_count" '{key:$key, count:$count, reason:$reason, report:$report}' > "$invalid_state.tmp"
      "$MV_BIN" -- "$invalid_state.tmp" "$invalid_state"
      _invalid_blocked_ok=0
      if (( invalid_count == 2 )); then
        if block_invalid_review; then
          _invalid_blocked_ok=1
        else
          printf '评审阻塞交接待重试。\n' >&2
        fi
      else
        printf '[%s] PR #%s 报告被拒收，下一次仅修正报告：%s。\n' "$("$DATE_BIN" '+%F %T')" "$pr_num" "$invalid_reason" >&2
      fi
    elif (( codex_rc == 124 )); then
      _invalid_blocked_ok=0
      printf '[%s] 警告：%s 评审 PR #%s 超时（上限 %s，日志：%s），%ss 后重试...\n' \
        "$("$DATE_BIN" '+%F %T')" "$actual_engine_name" "$pr_num" "$CODEX_TIMEOUT" "$events_file" "$POLL_INTERVAL" >&2
    else
      _invalid_blocked_ok=0
      printf '[%s] 警告：%s 评审 PR #%s 失败或输出不符合 Schema（exit=%d，未记录该 SHA，日志：%s），%ss 后重试...\n' \
        "$("$DATE_BIN" '+%F %T')" "$actual_engine_name" "$pr_num" "$codex_rc" "$events_file" "$POLL_INTERVAL" >&2
    fi
    loop_finish_or_sleep "$POLL_INTERVAL" "$(( _invalid_blocked_ok ? 0 : ONCE_IDLE_EXIT_CODE ))"
    continue
  fi

  if (( invalid_count == 1 )); then
    "$RM_BIN" -f -- "$invalid_state"
  fi
  verdict="$("$JQ_BIN" -r '.verdict' "$verdict_file")"
  raw_e2e_decision="$("$JQ_BIN" -r '.e2e_decision // "run_e2e"' "$verdict_file")"
  e2e_decision_reason="$("$JQ_BIN" -r '.e2e_decision_reason // ""' "$verdict_file")"
  final_pr_state=""
  extra_notice=""
  effective_e2e_decision="run_e2e"
  e2e_reused_sha=""
  e2e_downgrade_note=""
  failed_conditions='{}'
  open_blocker_rounds='{}'

  new_consecutive_rejections=0
  new_stalled_rounds=0
  closed_prev_blockers_json='[]'
  update_e2e_baseline=0
  if [[ "$verdict" == "approve" ]]; then
    new_consecutive_rejections=0
    new_stalled_rounds=0
    effective_e2e_decision="$raw_e2e_decision"
    # 宿主机 e2e_checks 基线防漂移门禁：
    # 若已有批准基线、关联 Issue 正文未更新且非 E2E return_to_review 交接，
    # 除非满足有效的免测路由（skip_not_needed 或通过祖先校验的 skip_already_passed），否则宿主机强制沿用既有基线，阻止复审将上轮 E2E 环境故障倒灌进必验项。
    valid_skip_bypass=0
    if (( final_gate_requires_e2e == 0 )) && [[ ! -s "$acceptance_dir/repair.json" && "$ALLOW_SKIP_E2E" == "1" ]] && "$JQ_BIN" -e '(.e2e_checks | length) == 0' "$verdict_file" >/dev/null 2>&1; then
      if [[ "$effective_e2e_decision" == "skip_not_needed" ]]; then
        valid_skip_bypass=1
      elif [[ "$effective_e2e_decision" == "skip_already_passed" && "$prior_e2e_has_pass" == "true" && "$prior_e2e_is_ancestor" == "true" && -n "$prior_e2e_sha" ]]; then
        valid_skip_bypass=1
      fi
    fi

    if [[ -s "$acceptance_dir/repair.json" ]]; then
      "$JQ_BIN" -L "$SCRIPT_DIR" --slurpfile repair "$acceptance_dir/repair.json" '
        include "workflow-e2e";
        merge_repair_e2e_plan($repair[0].plan.plan)
      ' "$verdict_file" > "$verdict_file.tmp"
      "$MV_BIN" "$verdict_file.tmp" "$verdict_file"
    fi

    if (( e2e_baseline_locked == 1 && valid_skip_bypass == 0 )); then
      cur_sorted_checks="$("$JQ_BIN" -c '.e2e_checks | sort' "$verdict_file")"
      cur_plan_json="$("$JQ_BIN" -c '.e2e_plan // []' "$verdict_file")"
      if [[ "$cur_sorted_checks" == "$baseline_e2e_checks" && "$cur_plan_json" != "$baseline_e2e_plan" ]] && \
         "$JQ_BIN" -e --argjson base "$baseline_e2e_plan" '
           def scope: map(del(.entrypoint, .preflight_hint, .capability_basis));
           ($base | length > 0) and (scope == ($base | scope))
         ' <<<"$cur_plan_json" >/dev/null; then
        update_e2e_baseline=1
      elif [[ "$cur_sorted_checks" != "$baseline_e2e_checks" ]] || [[ "$baseline_e2e_plan" != "[]" && "$cur_plan_json" != "$baseline_e2e_plan" ]]; then
        "$JQ_BIN" --argjson base "$baseline_e2e_checks" --argjson base_plan "$baseline_e2e_plan" '
          .e2e_checks = $base
          | if ($base_plan | length) > 0 then .e2e_plan = $base_plan else . end
        ' "$verdict_file" > "${verdict_file}.tmp"
        "$MV_BIN" "${verdict_file}.tmp" "$verdict_file"
        if ! "$JQ_BIN" -e '
             [(.e2e_plan // [])[].id] as $plan_ids
             | all(.requirements_coverage[] | select(.disposition == "scheduled_e2e") | .e2e_plan_ids[];
                   . as $id | ($plan_ids | index($id)) != null)
           ' "$verdict_file" >/dev/null; then
          printf '[%s] 警告：PR #%s 的实测条款引用了锁定基线之外的场景，保留复审并重试。\n' \
            "$("$DATE_BIN" '+%F %T')" "$pr_num" >&2
          loop_finish_or_sleep "$POLL_INTERVAL" "$ONCE_IDLE_EXIT_CODE"
          continue
        fi
        extra_notice+=$'\n\n'"> 🔒 宿主机 \`e2e_checks\` 防漂移保护（含 \`e2e_plan\`）：关联 Issue 正文未更新且非 E2E \`return_to_review\` 交接，已忽略本轮复审对必验项或计划编号的改写/扩写并继续沿用既往批准基线。"
      fi
    elif "$JQ_BIN" -e '(.e2e_checks | length) > 0' "$verdict_file" >/dev/null 2>&1; then
      update_e2e_baseline=1
    fi

    has_required_e2e_checks=0
    if "$JQ_BIN" -e '(.e2e_checks | length) > 0' "$verdict_file" >/dev/null; then
      has_required_e2e_checks=1
    fi

    if (( final_gate_requires_e2e == 1 )); then
      effective_e2e_decision="run_e2e"
      e2e_downgrade_note="（终审要求当前提交实测）"
    elif (( has_required_e2e_checks == 1 )); then
      effective_e2e_decision="run_e2e"
      e2e_downgrade_note="（本轮评审列出必验场景）"
    elif [[ "$ALLOW_SKIP_E2E" != "1" ]]; then
      effective_e2e_decision="run_e2e"
    elif [[ "$effective_e2e_decision" == "skip_already_passed" ]]; then
      if [[ "$prior_e2e_has_pass" == "true" && "$prior_e2e_is_ancestor" == "true" && -n "$prior_e2e_sha" ]]; then
        e2e_reused_sha="$prior_e2e_sha"
      else
        effective_e2e_decision="run_e2e"
        e2e_downgrade_note="（安全回退：未查到作为当前提交祖先的已通过 E2E 证据，仍需执行 E2E）"
      fi
    fi

    if [[ -s "$acceptance_dir/repair.json" ]]; then
      if [[ "$effective_e2e_decision" != "run_e2e" || -z "$e2e_downgrade_note" ]]; then
        e2e_downgrade_note="（修复原验收失败场景，须在候选提交上复验）"
      fi
      effective_e2e_decision="run_e2e"
    fi
    if [[ "$effective_e2e_decision" == "skip_not_needed" || "$effective_e2e_decision" == "skip_already_passed" ]]; then
      final_pr_state="e2e-skipped"
    elif ! workflow_stage_enabled "e2e"; then
      if (( has_required_e2e_checks == 1 || final_gate_requires_e2e == 1 )) || [[ -s "$acceptance_dir/repair.json" ]]; then
        final_pr_state="blocked"
        e2e_downgrade_note="${e2e_downgrade_note}（当前工作流未启用独立 E2E 阶段，已保留必验清单并转为阻塞待人工验证或启用 E2E）"
        extra_notice+=$'\n\n'"> ⚠️ 当前项目工作流未启用独立 \`e2e\` 阶段（\`WORKFLOW_STAGES=${WORKFLOW_STAGES}\`），但本轮评审要求执行必验实测。宿主机已完整保留 \`e2e_checks\` / \`e2e_plan\` 且未将 PR 滞留在无人消费的 \`${LABEL_PREFIX}approved\`，已转为 \`${LABEL_PREFIX}blocked\` 等待人工完成验证后处理，或启用 \`e2e\` 阶段后重新流转。"
      else
        effective_e2e_decision="skip_not_needed"
        e2e_downgrade_note="${e2e_downgrade_note}（当前项目工作流未启用独立 E2E 阶段且无必验场景，直通终审复核）"
        final_pr_state="e2e-skipped"
      fi
    else
      final_pr_state="approved"
    fi
  else
    new_consecutive_rejections="$cycle_round"
    if (( cycle_round >= 2 )) && [[ -n "$prev_verdict_file" && -s "$prev_verdict_file" ]]; then
      closed_prev_blockers_json="$("$JQ_BIN" -nc --slurpfile prev "$prev_verdict_file" --slurpfile curr "$verdict_file" '[$prev[0].blocking_issues[].id] - [$curr[0].blocking_issues[].id]')"
    fi
    progress_ids='[]'
    prior_conditions='{}'
    prior_open_blockers='{}'
    if (( cycle_round >= 2 )) && [[ -s "$review_dir/meta.json" ]]; then
      prior_conditions="$("$JQ_BIN" -c '.failed_conditions // {}' "$review_dir/meta.json")"
      prior_open_blockers="$("$JQ_BIN" -c '.open_blocker_rounds // {}' "$review_dir/meta.json")"
      if "$JQ_BIN" -e --arg sha "$head_sha" '.head_sha != null and .head_sha != $sha' "$review_dir/meta.json" >/dev/null; then
        progress_ids="$("$JQ_BIN" -c --argjson prev "$prev_blocker_ids_json" '
          [.previous_blocker_dispositions[]? | select(.status == "closed" or
             (.status == "progressed" and ([.evidence,.old_output,.candidate_output] | all(type=="string" and test("\\S")))
              and .old_output != .candidate_output))
           | .id | select(IN($prev[]))]' "$verdict_file")"
      fi
    fi
    failed_conditions="$("$JQ_BIN" -c --argjson prior "$prior_conditions" --argjson progress "$progress_ids" '
      reduce (.blocking_issues[] | select(.stage != "unverified")) as $b ({};
        ([$b.id,$b.stage,$b.failure_key] | join("/")) as $key
        | .[$key] = (if ($progress | index($b.id)) != null then 0 else ($prior[$key] // 0) + 1 end))
    ' "$verdict_file")"
    new_stalled_rounds="$("$JQ_BIN" '([.[]] | max) // 0' <<<"$failed_conditions")"
    open_blocker_rounds="$("$JQ_BIN" -c --argjson prior "$prior_open_blockers" '
      reduce ([.blocking_issues[].id] | unique[]) as $id ({};
        .[$id] = (($prior[$id] // 0) + 1))
    ' "$verdict_file")"
    max_open_blocker_rounds="$("$JQ_BIN" '([.[]] | max) // 0' <<<"$open_blocker_rounds")"

    if "$JQ_BIN" -e '.requires_human_decision' "$verdict_file" >/dev/null; then
      final_pr_state="blocked"
      extra_notice=$'\n\n'"> 本轮有变更现有契约的事项待人工授权（或存在需人工裁决/批准的门限豁免）。暂停自动返工。"
    elif (( new_stalled_rounds >= 2 && new_stalled_rounds >= MAX_STALLED_REVIEW_ROUNDS )); then
      final_pr_state="blocked"
      stalled_keys="$("$JQ_BIN" -r --argjson limit "$MAX_STALLED_REVIEW_ROUNDS" 'to_entries | map(select(.value >= 2 and .value >= $limit) | .key) | join(", ")' <<<"$failed_conditions")"
      extra_notice=$'\n\n'"> 同一关闭条件连续实测失败（${stalled_keys}），已暂停自动返工。"
    elif (( MAX_OPEN_BLOCKER_ROUNDS > 0 && max_open_blocker_rounds >= MAX_OPEN_BLOCKER_ROUNDS )); then
      final_pr_state="blocked"
      persistent_ids="$("$JQ_BIN" -r --argjson limit "$MAX_OPEN_BLOCKER_ROUNDS" 'to_entries | map(select(.value >= $limit) | "\(.key)（连续 \(.value) 轮）") | join(", ")' <<<"$open_blocker_rounds")"
      extra_notice=$'\n\n'"> ⚠️ 同一阻塞项连续多轮未关闭（${persistent_ids}，上限 ${MAX_OPEN_BLOCKER_ROUNDS} 轮），状态已切为 \`${LABEL_PREFIX}blocked\`，请人工介入裁决。"
    elif (( MAX_HARD_REVIEW_ROUNDS > 0 && current_round >= MAX_HARD_REVIEW_ROUNDS )); then
      final_pr_state="blocked"
      extra_notice=$'\n\n'"> ⚠️ 已达到单 PR 绝对最大总评审轮次硬上限（累计 ${current_round} / ${MAX_HARD_REVIEW_ROUNDS} 轮），状态已切为 \`${LABEL_PREFIX}blocked\`，请人工介入裁决。"
    elif [[ "$progress_ids" != '[]' ]]; then
      final_pr_state="changes-requested"
      extra_notice=$'\n\n'"> 已核验原关闭条件取得进展（$("$JQ_BIN" -r 'join(", ")' <<<"$progress_ids")），剩余问题交回 Dev。"
    elif (( current_round >= MAX_TOTAL_REVIEW_ROUNDS )); then
      final_pr_state="blocked"
      extra_notice=$'\n\n'"> ⚠️ 已达到单 PR 最大总评审轮次上限（累计 ${current_round} / ${MAX_TOTAL_REVIEW_ROUNDS} 轮），状态已切为 \`${LABEL_PREFIX}blocked\`，请人工介入裁决。"
    else
      final_pr_state="changes-requested"
    fi
  fi

  review_md="$(render_review_markdown "$verdict_file" "$display_pr_num" "$display_issue_num" "$head_sha" "$current_round" "$final_pr_state" "$effective_e2e_decision" "$e2e_reused_sha" "$e2e_downgrade_note" "$actual_effort" "$cycle_round" "${review_dir}/round-history.jsonl" "$new_stalled_rounds" "$actual_engine" "$actual_model")${extra_notice}"
  printf '%s\n' "$review_md" > "$comment_file"

  iso_now="$("$DATE_BIN" --iso-8601=seconds)"
  "$JQ_BIN" -n \
    --arg review_key "$review_key" \
    --arg issue_body_sha "$issue_body_sha" \
    --argjson update_e2e_baseline "$update_e2e_baseline" \
    --rawfile comment "$comment_file" \
    --slurpfile review "$verdict_file" \
    --argjson elapsed "$((SECONDS - task_start_sec))" \
    --argjson pr_number "$pr_num" \
    --arg issue_number "$issue_num" \
    --arg pr_url "$pr_url" \
    --arg head_branch "$head_branch" \
    --arg base_branch "$base_branch" \
    --arg head_sha "$head_sha" \
    --arg engine "$actual_engine" \
    --arg model "$actual_model_label" \
    --arg reasoning_effort "$actual_effort" \
    --argjson round "$current_round" \
    --argjson cycle_round "$cycle_round" \
    --argjson consecutive_rejections "$new_consecutive_rejections" \
    --argjson stalled_rounds "$new_stalled_rounds" \
    --argjson failed_conditions "$failed_conditions" \
    --argjson open_blocker_rounds "$open_blocker_rounds" \
    --argjson closed_prev_blockers "$closed_prev_blockers_json" \
    --argjson max_total_rounds "$MAX_TOTAL_REVIEW_ROUNDS" \
    --argjson max_hard_rounds "$MAX_HARD_REVIEW_ROUNDS" \
    --argjson max_open_blocker_rounds "$MAX_OPEN_BLOCKER_ROUNDS" \
    --arg verdict "$verdict" \
    --arg e2e_decision "$effective_e2e_decision" \
    --arg e2e_decision_reason "${e2e_decision_reason}${e2e_downgrade_note}" \
    --arg e2e_reused_sha "$e2e_reused_sha" \
    --arg final_state "$final_pr_state" \
    --arg updated_at "$iso_now" \
    '{
      review_key: $review_key,
      issue_body_sha: $issue_body_sha,
      update_e2e_baseline: ($update_e2e_baseline == 1),
      comment: $comment,
      review: $review[0],
      elapsed: $elapsed,
      pr_comment_written: false,
      pr_state_written: false,
      issue_comment_written: false,
      meta: {
        pr_number: $pr_number,
        issue_number: $issue_number,
        pr_url: $pr_url,
        head_branch: $head_branch,
        base_branch: $base_branch,
        head_sha: $head_sha,
        engine: $engine,
        model: $model,
        reasoning_effort: $reasoning_effort,
        round: $round,
        cycle_round: $cycle_round,
        consecutive_rejections: $consecutive_rejections,
        stalled_rounds: $stalled_rounds,
        closed_prev_blockers: $closed_prev_blockers,
        failed_conditions: $failed_conditions,
        open_blocker_rounds: $open_blocker_rounds,
        max_total_rounds: $max_total_rounds,
        max_hard_rounds: $max_hard_rounds,
        max_open_blocker_rounds: $max_open_blocker_rounds,
        verdict: $verdict,
        e2e_decision: $e2e_decision,
        e2e_decision_reason: $e2e_decision_reason,
        e2e_reused_sha: $e2e_reused_sha,
        final_state: $final_state,
        updated_at: $updated_at
      }
    }' > "${pending_file}.tmp"
  "$MV_BIN" "${pending_file}.tmp" "$pending_file"
  retry_review_handoff "$pending_file"
done
