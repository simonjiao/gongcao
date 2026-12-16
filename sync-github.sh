#!/usr/bin/bash
set -euo pipefail

# GitHub <-> 本地 SQLite Task Store 双向按字段分权同步适配器。
# 冲突归属原则（避免双向同步脑裂）：
#   - GitHub -> Local (pull): 需求标题/正文变更、新增入队 Issue、Owner 人工评论/放行指令（写入 decisions 表，幂等去重）
#   - Local  -> GitHub (push): 本地任务状态投影为 GitHub Label、阶段置顶评论投影至 Issue/PR
#
# 用法:
#   REPO=owner/repo ./sync-github.sh [pull|push|sync] [--once]

AUTO_RELOAD_ORIG_ARGS=("$@")
SCRIPT_DIR="$(cd -- "$([[ "${BASH_SOURCE[0]}" == */* ]] && printf '%s' "${BASH_SOURCE[0]%/*}" || printf '.')" && pwd)"
GH_STATE_BIN="${GH_STATE_BIN:-${SCRIPT_DIR}/gh-state.sh}"
TASK_BIN="${TASK_BIN:-${SCRIPT_DIR}/task.sh}"
if [[ -f "$SCRIPT_DIR/lib/auto-reload.sh" ]]; then
  source "$SCRIPT_DIR/lib/auto-reload.sh"
else
  auto_reload_init() { :; }
  auto_reload_check_and_exec() { :; }
fi

SEARCH_PATH="${PATH}:/usr/local/bin:/usr/bin:/bin:${HOME}/.local/bin"
resolve_bin() {
  local resolved=""
  resolved="$(PATH="$SEARCH_PATH" type -P "$1" 2>/dev/null || true)"
  if [[ -z "$resolved" || ! -x "$resolved" ]]; then
    printf '错误：缺少必需命令 %s\n' "$1" >&2
    exit 1
  fi
  printf '%s' "$resolved"
}

JQ_BIN="$(resolve_bin jq)"
SHA256SUM_BIN="$(resolve_bin sha256sum)"

REPO="${REPO:?需要指定 REPO=owner/repo}"
GONGCAO_HOME="${GONGCAO_HOME:-${HOME}/.gongcao}"
REPOS_ROOT="${REPOS_ROOT:-${GONGCAO_HOME}/repos}"
REPO_SLUG="${REPO_SLUG:-${REPO//\//__}}"
REPO_SLUG="${REPO_SLUG//[^a-zA-Z0-9._-]/_}"
REPO_DIR="${REPO_DIR:-${REPOS_ROOT}/${REPO_SLUG}}"
STATE_ROOT="${STATE_ROOT:-${STATE_BASE:-${GONGCAO_HOME}/state}/${REPO_SLUG}}"
LABEL_PREFIX="${LABEL_PREFIX:-agy:}"
TODO_ALIAS_LABELS="${TODO_ALIAS_LABELS:-ready-for-agent}"
SYNC_PULL_LABELS="${SYNC_PULL_LABELS:-${LABEL_PREFIX}todo,${TODO_ALIAS_LABELS},${LABEL_PREFIX}changes-requested}"
MERGE_APPROVERS="${MERGE_APPROVERS:-}"
ISSUE_LIMIT="${ISSUE_LIMIT:-30}"
DRY_RUN="${DRY_RUN:-0}"

gh_state() {
  GONGCAO_HOME="$GONGCAO_HOME" \
  REPOS_ROOT="$REPOS_ROOT" \
  REPO_DIR="$REPO_DIR" \
  REPO="$REPO" \
  LABEL_PREFIX="$LABEL_PREFIX" \
  TODO_ALIAS_LABELS="$TODO_ALIAS_LABELS" \
  DRY_RUN="$DRY_RUN" \
    "$GH_STATE_BIN" "$@"
}

run_task() {
  GONGCAO_HOME="$GONGCAO_HOME" \
  STATE_ROOT="$STATE_ROOT" \
  TASK_DB="${TASK_DB:-${STATE_ROOT}/tasks.db}" \
  TASK_ARTIFACTS_DIR="${TASK_ARTIFACTS_DIR:-${STATE_ROOT}/artifacts}" \
  TASK_ROLE="sync-github" \
    "$TASK_BIN" "$@"
}

# 从 GitHub 评论 JSON 列表中提取授权 Owner/维护者评论并幂等写入本地 SQLite decisions
ingest_github_comments() {
  local task_id="$1"
  local gh_kind="$2"
  local gh_num="$3"
  local comments_json=""
  if [[ "$gh_kind" == "pr" ]]; then
    comments_json="$(gh_state get-pr-comments "$gh_num" 2>/dev/null || printf '[]')"
  else
    comments_json="$(gh_state get-issue-comments "$gh_num" 2>/dev/null || printf '[]')"
  fi
  "$JQ_BIN" -e 'type == "array"' >/dev/null 2>&1 <<<"$comments_json" || return 0

  local row="" author="" created_at="" body="" action="" target_sha="" dkey=""
  while IFS= read -r row; do
    [[ -n "$row" ]] || continue
    author="$("$JQ_BIN" -r '.author // ""' <<<"$row")"
    created_at="$("$JQ_BIN" -r '.created_at // ""' <<<"$row")"
    body="$("$JQ_BIN" -r '.body // ""' <<<"$row")"
    action="$("$JQ_BIN" -r '.action // "note"' <<<"$row")"
    target_sha="$("$JQ_BIN" -r '.target_sha // ""' <<<"$row")"
    [[ -n "$author" && -n "$body" ]] || continue

    dkey="$(printf '%s\n%s\n%s\n%s\n%s' "$gh_kind" "$gh_num" "$author" "$created_at" "$body" | "$SHA256SUM_BIN")"
    dkey="gh:${gh_kind}:${gh_num}:${dkey%% *}"

    local -a dec_args=(
      decide "$task_id" "$action"
      --author "$author"
      --source github
      --dedup-key "$dkey"
      --body "$body"
    )
    [[ -n "$target_sha" ]] && dec_args+=(--sha "$target_sha")
    if [[ "$action" == "approve" || "$action" == "request_changes" ]]; then
      dec_args+=(--auto-transition)
    fi
    run_task "${dec_args[@]}" >/dev/null || true
  done < <("$JQ_BIN" -c --arg allowlist "$MERGE_APPROVERS" '
    def is_authorized($allowed_users):
      if ($allowed_users | length) > 0 then
        ((.author // "" | ascii_downcase) as $a | ($allowed_users | index($a)) != null)
      else
        ((.author_association // "" | ascii_upcase) as $assoc | (["OWNER", "ADMIN", "MAINTAIN", "MEMBER", "COLLABORATOR"] | index($assoc)) != null)
      end;
    ($allowlist | split(",") | map(gsub("^\\s+|\\s+$"; "") | ascii_downcase) | map(select(length > 0))) as $allowed_users
    | .[]
    | select(is_authorized($allowed_users))
    | (.body // "") as $b
    | select(($b | test("<!--\\s*(agy-|codex-|gongcao-)")) | not)
    | ([($b | scan("(?i)(?:^|\\s)(?:/approve-merge|OWNER_GO)[\\s:]+([0-9a-f]{7,40})(?:\\b|$)") | {action:"approve", sha:.[0]}),
        ($b | scan("(?i)(?:^|\\s)(?:/request-changes|/reject-merge|OWNER_NOGO)[\\s:]+([0-9a-f]{7,40})(?:\\b|$)") | {action:"request_changes", sha:.[0]})] | last) as $cmd
    | {
        author: (.author // ""),
        created_at: (.created_at // .createdAt // ""),
        body: $b,
        action: (if $cmd != null then $cmd.action else "note" end),
        target_sha: (if $cmd != null then $cmd.sha else "" end)
      }
  ' <<<"$comments_json")
}

cmd_pull() {
  run_task init >/dev/null
  local issues_json=""
  issues_json="$(gh_state list-issues open "$SYNC_PULL_LABELS" "$ISSUE_LIMIT")"
  "$JQ_BIN" -e 'type == "array"' >/dev/null 2>&1 <<<"$issues_json" || {
    printf '错误：拉取 GitHub Issue 列表失败。\n' >&2
    return 1
  }

  local row="" inum="" ititle="" ibody="" iurl="" ext_ref="" existing="" tid="" mapped_state=""
  while IFS= read -r row; do
    [[ -n "$row" ]] || continue
    inum="$("$JQ_BIN" -r '.number' <<<"$row")"
    ititle="$("$JQ_BIN" -r '.title // ""' <<<"$row")"
    ibody="$("$JQ_BIN" -r '.body // ""' <<<"$row")"
    iurl="$("$JQ_BIN" -r '.url // ""' <<<"$row")"
    ext_ref="github:${REPO}#${inum}"

    mapped_state="$("$JQ_BIN" -r --arg prefix "$LABEL_PREFIX" '
      ([.labels[]?.name // empty | select(startswith($prefix)) | ltrimstr($prefix)] | first) // "todo"
    ' <<<"$row")"

    existing="$(run_task get-by-ref github "$ext_ref")"
    if [[ "$existing" == "null" || -z "$existing" ]]; then
      local created_json=""
      created_json="$(printf '%s' "$ibody" | run_task create \
        --title "$ititle" \
        --description-file - \
        --source github \
        --external-ref "$ext_ref" \
        --delivery-mode github-pr \
        --state "$mapped_state")"
      tid="$("$JQ_BIN" -r '.id' <<<"$created_json")"
      run_task anchor set "$tid" gh_issue_number "$inum" >/dev/null
      [[ -n "$iurl" ]] && run_task anchor set "$tid" gh_issue_url "$iurl" >/dev/null
      printf '[sync-github] pulled new Issue #%s -> local Task #%s (state=%s)\n' "$inum" "$tid" "$mapped_state"
    else
      tid="$("$JQ_BIN" -r '.id' <<<"$existing")"
      local old_title="" old_body=""
      old_title="$("$JQ_BIN" -r '.title // ""' <<<"$existing")"
      old_body="$("$JQ_BIN" -r '.description // ""' <<<"$existing")"
      if [[ "$ititle" != "$old_title" || "$ibody" != "$old_body" ]]; then
        printf '%s' "$ibody" | run_task update "$tid" --title "$ititle" --description-file - >/dev/null
        printf '[sync-github] updated local Task #%s from GitHub Issue #%s\n' "$tid" "$inum"
      fi
    fi
    ingest_github_comments "$tid" issue "$inum"
  done < <("$JQ_BIN" -c '.[]' <<<"$issues_json")

  # 补拉带工作流标签的在途 Open PR（兼容存量 PR 与 pr-gate 无 Issue PR）
  local open_prs_json=""
  if open_prs_json="$(gh_state list-prs open "" "$ISSUE_LIMIT" 2>/dev/null)" \
    && "$JQ_BIN" -e 'type == "array"' >/dev/null 2>&1 <<<"$open_prs_json"; then
    local prow="" pnum="" ptitle="" pbody="" purl="" pbranch="" pbase="" psha="" pstate="" linked_issue="" pref="" pexisting="" ptid=""
    while IFS= read -r prow; do
      [[ -n "$prow" ]] || continue
      pstate="$("$JQ_BIN" -r --arg prefix "$LABEL_PREFIX" '
        ([.labels[]?.name // empty | select(startswith($prefix)) | ltrimstr($prefix)] | first) // ""
      ' <<<"$prow")"
      [[ -n "$pstate" && "$pstate" != "done" ]] || continue
      pnum="$("$JQ_BIN" -r '.number' <<<"$prow")"
      ptitle="$("$JQ_BIN" -r '.title // ""' <<<"$prow")"
      pbody="$("$JQ_BIN" -r '.body // ""' <<<"$prow")"
      purl="$("$JQ_BIN" -r '.url // ""' <<<"$prow")"
      pbranch="$("$JQ_BIN" -r '.headRefName // ""' <<<"$prow")"
      pbase="$("$JQ_BIN" -r '.baseRefName // ""' <<<"$prow")"
      psha="$("$JQ_BIN" -r '.headRefOid // ""' <<<"$prow")"

      linked_issue="$(printf '%s' "$pbody" | grep -oiE -m 1 '(close[sd]?|fix(e[sd])?|resolve[sd]?)[[:space:]]+#[0-9]+' | grep -oE '[0-9]+' || true)"
      if [[ -n "$linked_issue" ]]; then
        pref="github:${REPO}#${linked_issue}"
      else
        pref="github:${REPO}#pr-${pnum}"
      fi
      pexisting="$(run_task get-by-ref github "$pref")"
      if [[ "$pexisting" == "null" || -z "$pexisting" ]]; then
        local created_pr_task=""
        created_pr_task="$(printf '%s' "$pbody" | run_task create \
          --title "$ptitle" \
          --description-file - \
          --source github \
          --external-ref "$pref" \
          --delivery-mode github-pr \
          --state "$pstate" \
          --branch "$pbranch" \
          --base-branch "$pbase")"
        ptid="$("$JQ_BIN" -r '.id' <<<"$created_pr_task")"
        if [[ -n "$linked_issue" ]]; then
          run_task anchor set "$ptid" gh_issue_number "$linked_issue" >/dev/null
        fi
        run_task anchor set "$ptid" pr_number "$pnum" >/dev/null
        if [[ -n "$purl" ]]; then
          run_task anchor set "$ptid" pr_url "$purl" >/dev/null
        fi
        if [[ -n "$psha" ]]; then
          run_task anchor set "$ptid" head_sha "$psha" >/dev/null
        fi
        run_task anchor set "$ptid" "sync.gh_state" "$pstate" >/dev/null
        printf '[sync-github] pulled in-flight PR #%s -> local Task #%s (state=%s)\n' "$pnum" "$ptid" "$pstate"
      else
        ptid="$("$JQ_BIN" -r '.id' <<<"$pexisting")"
        local cur_pr_num=""
        cur_pr_num="$(run_task anchor get "$ptid" pr_number 2>/dev/null || true)"
        if [[ -z "$cur_pr_num" ]]; then
          run_task update "$ptid" --branch "$pbranch" --base-branch "$pbase" >/dev/null
          run_task anchor set "$ptid" pr_number "$pnum" >/dev/null
          if [[ -n "$purl" ]]; then
            run_task anchor set "$ptid" pr_url "$purl" >/dev/null
          fi
          if [[ -n "$psha" ]]; then
            run_task anchor set "$ptid" head_sha "$psha" >/dev/null
          fi
        fi
      fi
    done < <("$JQ_BIN" -c '.[]' <<<"$open_prs_json")
  fi

  # 同步所有尚未关闭的 github 来源任务的 PR 评论（Owner 放行/退回指令）
  local local_gh_tasks="" trow="" ltid="" anchors="" pr_num="" gh_num=""
  local_gh_tasks="$(run_task list --source github --limit 200)"
  while IFS= read -r trow; do
    [[ -n "$trow" ]] || continue
    local tstate=""
    tstate="$("$JQ_BIN" -r '.state' <<<"$trow")"
    [[ "$tstate" == "done" || "$tstate" == "cancelled" ]] && continue
    ltid="$("$JQ_BIN" -r '.id' <<<"$trow")"
    anchors="$(run_task anchor list "$ltid" 2>/dev/null || printf '{}')"
    pr_num="$("$JQ_BIN" -r '.pr_number.value // ""' <<<"$anchors")"
    gh_num="$("$JQ_BIN" -r '.gh_issue_number.value // ""' <<<"$anchors")"
    if [[ -n "$pr_num" ]]; then
      ingest_github_comments "$ltid" pr "$pr_num"
    fi
    if [[ -n "$gh_num" ]]; then
      ingest_github_comments "$ltid" issue "$gh_num"
    fi
  done < <("$JQ_BIN" -c '.[]' <<<"$local_gh_tasks")
}

push_one_task() {
  local tid="$1"
  local task_json="" anchors="" gh_num="" pr_num="" state="" last_state=""
  task_json="$(run_task get "$tid")"
  [[ "$("$JQ_BIN" -r '.source' <<<"$task_json")" == "github" ]] || return 0
  state="$("$JQ_BIN" -r '.state' <<<"$task_json")"
  anchors="$(run_task anchor list "$tid" 2>/dev/null || printf '{}')"
  gh_num="$("$JQ_BIN" -r '.gh_issue_number.value // ""' <<<"$anchors")"
  pr_num="$("$JQ_BIN" -r '.pr_number.value // ""' <<<"$anchors")"
  last_state="$("$JQ_BIN" -r '.["sync.gh_state"].value // ""' <<<"$anchors")"

  if [[ "$state" != "$last_state" ]]; then
    [[ -n "$gh_num" ]] && gh_state set-state issue "$gh_num" "$state"
    [[ -n "$pr_num" ]] && gh_state set-state pr "$pr_num" "$state"
    run_task anchor set "$tid" "sync.gh_state" "$state" >/dev/null
    printf '[sync-github] pushed Task #%s state=%s (issue=#%s, pr=#%s)\n' "$tid" "$state" "${gh_num:-?}" "${pr_num:-?}"
  fi

  # 投影变更过的阶段置顶评论至 GitHub
  local comments_json="" crow="" ckind="" cmarker="" cbody="" cdigest="" akey="" prev_digest="" target_num=""
  comments_json="$(run_task comment list "$tid" 2>/dev/null || printf '[]')"
  while IFS= read -r crow; do
    [[ -n "$crow" ]] || continue
    ckind="$("$JQ_BIN" -r '.kind' <<<"$crow")"
    cmarker="$("$JQ_BIN" -r '.marker' <<<"$crow")"
    cbody="$("$JQ_BIN" -r '.body' <<<"$crow")"
    target_num=""
    if [[ "$ckind" == "pr" ]]; then
      target_num="$pr_num"
    else
      target_num="$gh_num"
    fi
    [[ -n "$target_num" ]] || continue

    local mhash=""
    mhash="$(printf '%s' "$cmarker" | "$SHA256SUM_BIN")"
    mhash="${mhash:0:12}"
    cdigest="$(printf '%s' "$cbody" | "$SHA256SUM_BIN")"
    cdigest="${cdigest:0:16}"
    akey="sync.comment_${ckind}_${mhash}"
    prev_digest="$("$JQ_BIN" -r --arg k "$akey" '.[$k].value // ""' <<<"$anchors")"
    if [[ "$cdigest" != "$prev_digest" ]]; then
      printf '%s' "$cbody" | gh_state comment "$ckind" "$target_num" - "$cmarker"
      run_task anchor set "$tid" "$akey" "$cdigest" >/dev/null
    fi
  done < <("$JQ_BIN" -c '.[]' <<<"$comments_json")
}

cmd_push() {
  local only_tid="${1:-}"
  if [[ -n "$only_tid" ]]; then
    push_one_task "$only_tid"
    return 0
  fi
  local local_gh_tasks="" trow="" tid=""
  local_gh_tasks="$(run_task list --source github --limit 200)"
  while IFS= read -r trow; do
    [[ -n "$trow" ]] || continue
    tid="$("$JQ_BIN" -r '.id' <<<"$trow")"
    push_one_task "$tid"
  done < <("$JQ_BIN" -c '.[]' <<<"$local_gh_tasks")
}

SYNC_INTERVAL="${SYNC_INTERVAL:-45}"

cmd_loop() {
  ACTIVITY_LOG="${ACTIVITY_LOG:-${STATE_ROOT}/activity.log}"
  auto_reload_init "$SCRIPT_DIR"
  printf '[%s] 启动 sync-github 后台同步循环 (repo=%s, interval=%ss, DRY_RUN=%s)\n' \
    "$(date '+%F %T')" "$REPO" "$SYNC_INTERVAL" "$DRY_RUN"
  while true; do
    auto_reload_check_and_exec "sync-github.sh" "${AUTO_RELOAD_ORIG_ARGS[@]}"
    if ! cmd_pull; then
      printf '[%s] 警告：sync-github pull 失败，将在 %ss 后重试。\n' "$(date '+%F %T')" "$SYNC_INTERVAL" >&2
    fi
    if ! cmd_push; then
      printf '[%s] 警告：sync-github push 失败，将在 %ss 后重试。\n' "$(date '+%F %T')" "$SYNC_INTERVAL" >&2
    fi
    sleep "$SYNC_INTERVAL"
  done
}

action="${1:-sync}"
shift || true

case "$action" in
  pull) cmd_pull "$@" ;;
  push) cmd_push "$@" ;;
  sync)
    cmd_pull
    cmd_push
    ;;
  loop|--loop)
    cmd_loop
    ;;
  -h|--help)
    printf '用法: REPO=owner/repo %s [pull|push [task_id]|sync|loop]\n' "$0" >&2
    ;;
  *)
    printf '错误：未知操作 %q（支持 pull|push|sync|loop）\n' "$action" >&2
    exit 2
    ;;
esac
