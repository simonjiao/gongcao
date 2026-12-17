#!/usr/bin/bash
set -euo pipefail

# 纯本地任务状态后端（兼容 gh-state.sh 全部 19 个命令契约，零 gh / 零网络依赖）。
# 底层直接读写 SQLite WAL（task.sh / lib/task_store.py）与本地 Git 仓库，
# 使 issue-loop / review-loop / e2e-loop / final-gate-loop / cleanup-merged
# 对本地任务与 GitHub 任务完全同构。

SCRIPT_DIR="$(cd -- "$([[ "${BASH_SOURCE[0]}" == */* ]] && printf '%s' "${BASH_SOURCE[0]%/*}" || printf '.')" && pwd)"
TASK_BIN="${SCRIPT_DIR}/task.sh"
GH_REMOTE_BIN="${GH_REMOTE_BIN:-${SCRIPT_DIR}/gh-state.sh}"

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
GIT_BIN="$(resolve_bin git)"
CAT_BIN="$(resolve_bin cat)"
FLOCK_BIN="$(resolve_bin flock)"
SHA256SUM_BIN="$(resolve_bin sha256sum)"

GONGCAO_HOME="${GONGCAO_HOME:-${HOME}/.gongcao}"
REPOS_ROOT="${REPOS_ROOT:-${GONGCAO_HOME}/repos}"
REPO="${REPO:-}"
REPO_DIR="${REPO_DIR:-$(pwd)}"
LABEL_PREFIX="${LABEL_PREFIX:-agy:}"
TODO_ALIAS_LABELS="${TODO_ALIAS_LABELS:-ready-for-agent}"
COMMENT_MARKER="${COMMENT_MARKER:-<!-- agy-status-comment -->}"
TASK_BACKEND="${TASK_BACKEND:-local}"
DRY_RUN="${DRY_RUN:-0}"

if [[ -z "${STATE_ROOT:-}" ]]; then
  _slug="${REPO_SLUG:-}"
  if [[ -z "$_slug" && -n "$REPO" ]]; then
    _slug="${REPO//\//__}"
  fi
  if [[ -z "$_slug" ]]; then
    if _top="$("$GIT_BIN" -C "$REPO_DIR" rev-parse --show-toplevel 2>/dev/null)"; then
      _slug="${_top##*/}"
    else
      _slug="$(basename -- "$REPO_DIR")"
    fi
  fi
  _slug="${_slug//[^a-zA-Z0-9._-]/_}"
  STATE_ROOT="${STATE_BASE:-${GONGCAO_HOME}/state}/${_slug}"
fi
REPO_GIT_LOCK="${STATE_ROOT}/repo-git.lock"
mkdir -p "$STATE_ROOT"
touch "$REPO_GIT_LOCK"

run_task() {
  GONGCAO_HOME="$GONGCAO_HOME" \
  STATE_ROOT="$STATE_ROOT" \
  TASK_DB="${TASK_DB:-${STATE_ROOT}/tasks.db}" \
  TASK_ARTIFACTS_DIR="${TASK_ARTIFACTS_DIR:-${STATE_ROOT}/artifacts}" \
  TASK_ROLE="host" \
    "$TASK_BIN" "$@"
}

run_gh_remote() {
  GONGCAO_HOME="$GONGCAO_HOME" \
  REPOS_ROOT="$REPOS_ROOT" \
  REPO_DIR="$REPO_DIR" \
  REPO="$REPO" \
  LABEL_PREFIX="$LABEL_PREFIX" \
  TODO_ALIAS_LABELS="$TODO_ALIAS_LABELS" \
  DRY_RUN="$DRY_RUN" \
    "$GH_REMOTE_BIN" "$@"
}

is_github_sourced_task() {
  local task_json="$1"
  local dmode="" src=""
  dmode="$("$JQ_BIN" -r '.delivery_mode // ""' <<<"$task_json" 2>/dev/null || true)"
  src="$("$JQ_BIN" -r '.source // ""' <<<"$task_json" 2>/dev/null || true)"
  [[ "$dmode" == "github-pr" || "$src" == "github" ]]
}

is_hybrid_github_task() {
  local task_json="$1"
  [[ "$TASK_BACKEND" == "hybrid" ]] || return 1
  is_github_sourced_task "$task_json"
}

resolve_gh_repo() {
  local task_json="$1"
  local ext_ref=""
  ext_ref="$("$JQ_BIN" -r '.external_ref // ""' <<<"$task_json" 2>/dev/null || true)"
  if [[ "$ext_ref" =~ ^github:([^#]+)# ]]; then
    printf '%s' "${BASH_REMATCH[1]}"
    return 0
  fi
  printf '%s' "$REPO"
}

resolve_gh_issue_number() {
  local task_json="$1"
  local anchors_json="${2:-}"
  local gh_num=""
  if [[ -n "$anchors_json" ]]; then
    gh_num="$("$JQ_BIN" -r '.gh_issue_number.value // ""' <<<"$anchors_json" 2>/dev/null || true)"
    if [[ "$gh_num" =~ ^[1-9][0-9]*$ ]]; then
      printf '%s' "$gh_num"
      return 0
    fi
  fi
  local ext_ref=""
  ext_ref="$("$JQ_BIN" -r '.external_ref // ""' <<<"$task_json" 2>/dev/null || true)"
  if [[ "$ext_ref" =~ ^github:[^#]+#([1-9][0-9]*)$ ]]; then
    printf '%s' "${BASH_REMATCH[1]}"
  fi
}

resolve_gh_pr_number() {
  local task_json="$1"
  local anchors_json="${2:-}"
  local gh_pr=""
  if [[ -n "$anchors_json" ]]; then
    gh_pr="$("$JQ_BIN" -r '.pr_number.value // ""' <<<"$anchors_json" 2>/dev/null || true)"
    if [[ "$gh_pr" =~ ^[1-9][0-9]*$ ]]; then
      printf '%s' "$gh_pr"
      return 0
    fi
  fi
  local ext_ref=""
  ext_ref="$("$JQ_BIN" -r '.external_ref // ""' <<<"$task_json" 2>/dev/null || true)"
  if [[ "$ext_ref" =~ ^github:[^#]+#pr-([1-9][0-9]*)$ ]]; then
    printf '%s' "${BASH_REMATCH[1]}"
  fi
}

# 将单个 SQLite task JSON 渲染为 gh-state.sh 兼容的 issue JSON 对象
render_issue_json() {
  local task_json="$1"
  local tid="" anchors_json="{}" gh_issue="" gh_pr="" gh_repo="" issue_url=""
  tid="$("$JQ_BIN" -r '.id' <<<"$task_json")"
  if is_github_sourced_task "$task_json"; then
    anchors_json="$(run_task anchor list "$tid" 2>/dev/null || printf '{}')"
    gh_issue="$(resolve_gh_issue_number "$task_json" "$anchors_json")"
    gh_pr="$(resolve_gh_pr_number "$task_json" "$anchors_json")"
    gh_repo="$(resolve_gh_repo "$task_json")"
    issue_url="$("$JQ_BIN" -r '.gh_issue_url.value // ""' <<<"$anchors_json")"
    if [[ -z "$issue_url" && -n "$gh_repo" && -n "$gh_issue" ]]; then
      issue_url="https://github.com/${gh_repo}/issues/${gh_issue}"
    fi
  fi
  "$JQ_BIN" -c \
    --arg prefix "$LABEL_PREFIX" \
    --arg issue_url "$issue_url" \
    --arg gh_issue "$gh_issue" \
    --arg gh_pr "$gh_pr" '
    . as $t
    | ($t.state == "done" or $t.state == "cancelled") as $closed
    | {
        number: $t.id,
        title: $t.title,
        body: ($t.description // ""),
        state: (if $closed then "CLOSED" else "OPEN" end),
        priority: (($t.priority // 0) | tonumber),
        labels: (
          [{name: ($prefix + $t.state)}]
          + [($t.labels // [])[] | {name: .}]
        ),
        url: (if $issue_url != "" then $issue_url else ("local://task/" + ($t.id | tostring)) end),
        updatedAt: $t.updated_at,
        source: $t.source,
        external_ref: $t.external_ref,
        delivery_mode: $t.delivery_mode,
        external_issue_number: (if $gh_issue != "" then ($gh_issue | tonumber? // null) else null end),
        external_pr_number: (if $gh_pr != "" then ($gh_pr | tonumber? // null) else null end)
      }
  ' <<<"$task_json"
}

# 将单个 SQLite task JSON + anchors + 本地 git SHA 渲染为 gh-state.sh 兼容的 PR JSON 对象
render_pr_json() {
  local task_json="$1"
  local tid branch base_branch state anchors_json pr_title pr_body pr_ready merged_sha head_sha
  tid="$("$JQ_BIN" -r '.id' <<<"$task_json")"
  branch="$("$JQ_BIN" -r '.branch // ""' <<<"$task_json")"
  base_branch="$("$JQ_BIN" -r '.base_branch // ""' <<<"$task_json")"
  state="$("$JQ_BIN" -r '.state // ""' <<<"$task_json")"

  anchors_json="$(run_task anchor list "$tid" 2>/dev/null || printf '{}')"
  pr_title="$("$JQ_BIN" -r '.pr_title.value // ""' <<<"$anchors_json")"
  pr_body="$("$JQ_BIN" -r '.pr_body.value // ""' <<<"$anchors_json")"
  pr_ready="$("$JQ_BIN" -r '.pr_ready.value // ""' <<<"$anchors_json")"
  merged_sha="$("$JQ_BIN" -r '.merged_sha.value // ""' <<<"$anchors_json")"
  local pr_url="" gh_issue="" gh_pr="" gh_repo=""
  pr_url="$("$JQ_BIN" -r '.pr_url.value // ""' <<<"$anchors_json")"
  if is_github_sourced_task "$task_json"; then
    gh_issue="$(resolve_gh_issue_number "$task_json" "$anchors_json")"
    gh_pr="$(resolve_gh_pr_number "$task_json" "$anchors_json")"
    gh_repo="$(resolve_gh_repo "$task_json")"
    if [[ -z "$pr_url" && -n "$gh_repo" && -n "$gh_pr" ]]; then
      pr_url="https://github.com/${gh_repo}/pull/${gh_pr}"
    fi
  fi
  head_sha=""
  if [[ -n "$branch" ]]; then
    head_sha="$("$GIT_BIN" -C "$REPO_DIR" rev-parse --verify "refs/heads/${branch}" 2>/dev/null || true)"
    if [[ -z "$head_sha" ]]; then
      head_sha="$("$GIT_BIN" -C "$REPO_DIR" rev-parse --verify "refs/remotes/origin/${branch}" 2>/dev/null || true)"
    fi
  fi
  if [[ -z "$head_sha" ]]; then
    head_sha="$("$JQ_BIN" -r '.head_sha.value // ""' <<<"$anchors_json")"
  fi
  if [[ -z "$base_branch" ]]; then
    base_branch="$("$GIT_BIN" -C "$REPO_DIR" symbolic-ref --short HEAD 2>/dev/null || printf 'main')"
  fi
  if [[ -z "$pr_body" ]]; then
    pr_body="Closes #${tid}"
  fi

  "$JQ_BIN" -c \
    --arg prefix "$LABEL_PREFIX" \
    --arg pr_title "$pr_title" \
    --arg pr_body "$pr_body" \
    --arg pr_ready "$pr_ready" \
    --arg pr_url "$pr_url" \
    --arg gh_issue "$gh_issue" \
    --arg gh_pr "$gh_pr" \
    --arg head_sha "$head_sha" \
    --arg base_branch "$base_branch" \
    --arg merged_sha "$merged_sha" '
    . as $t
    | (if $t.state == "done" then "MERGED"
       elif $t.state == "cancelled" then "CLOSED"
       else "OPEN" end) as $pr_state
    | {
        number: $t.id,
        title: (if $pr_title != "" then $pr_title else $t.title end),
        body: $pr_body,
        state: $pr_state,
        priority: (($t.priority // 0) | tonumber),
        isDraft: (if $pr_ready == "true" or $t.state == "done" then false else true end),
        headRefName: $t.branch,
        baseRefName: $base_branch,
        headRefOid: $head_sha,
        mergeable: "MERGEABLE",
        mergeStateStatus: "CLEAN",
        statusCheckRollup: [],
        labels: (
          [{name: ($prefix + $t.state)}]
          + [($t.labels // [])[] | {name: .}]
        ),
        url: (if $pr_url != "" then $pr_url else ("local://task/" + ($t.id | tostring)) end),
        updatedAt: $t.updated_at,
        mergeCommit: (if $merged_sha != "" then {oid: $merged_sha} else null end),
        source: $t.source,
        external_ref: $t.external_ref,
        delivery_mode: $t.delivery_mode,
        external_issue_number: (if $gh_issue != "" then ($gh_issue | tonumber? // null) else null end),
        external_pr_number: (if $gh_pr != "" then ($gh_pr | tonumber? // null) else null end)
      }
  ' <<<"$task_json"
}

# 判断某任务是否匹配逗号分隔的 label 过滤（同时支持 agy:<state>、todo alias 与自定义标签）
task_matches_label_filter() {
  local task_json="$1"
  local label_csv="$2"
  [[ -z "$label_csv" ]] && return 0

  "$JQ_BIN" -e \
    --arg csv "$label_csv" \
    --arg prefix "$LABEL_PREFIX" \
    --arg aliases "$TODO_ALIAS_LABELS" '
    ($aliases | split(",") | map(gsub("^\\s+|\\s+$"; "") | ascii_downcase) | map(select(length > 0))) as $alias_list
    | ($csv | split(",") | map(gsub("^\\s+|\\s+$"; "")) | map(select(length > 0))) as $wants
    | (
        [($prefix + .state)]
        + (.labels // [])
        + (if .state == "todo" then $alias_list else [] end)
      ) | map(ascii_downcase) as $have
    | any($wants[]; (ascii_downcase) as $w | ($have | index($w)) != null)
  ' <<<"$task_json" >/dev/null 2>&1
}

cmd_init_labels() {
  run_task init >/dev/null
}

cmd_list_issues() {
  local state_filter="${1:-open}"
  local label_csv="${2:-}"
  local limit="${3:-20}"

  local tasks_json=""
  tasks_json="$(run_task list --limit 500)"
  local out="[]" row="" t_state=""
  local count=0
  while IFS= read -r row; do
    [[ -n "$row" ]] || continue
    t_state="$("$JQ_BIN" -r '.state' <<<"$row")"
    case "$state_filter" in
      open) [[ "$t_state" == "done" || "$t_state" == "cancelled" ]] && continue ;;
      closed) [[ "$t_state" != "done" && "$t_state" != "cancelled" ]] && continue ;;
      all) ;;
    esac
    task_matches_label_filter "$row" "$label_csv" || continue
    local item=""
    item="$(render_issue_json "$row")"
    out="$("$JQ_BIN" -c --argjson item "$item" '. + [$item]' <<<"$out")"
    count=$((count + 1))
    (( count >= limit )) && break
  done < <("$JQ_BIN" -c '.[]' <<<"$tasks_json")
  printf '%s\n' "$out"
}

cmd_get_issue() {
  local num="${1:?需要 <number>}"
  local task_json=""
  task_json="$(run_task get "$num")"
  render_issue_json "$task_json"
}

cmd_close_issue() {
  local num="${1:?需要 <number>}"
  if [[ "$DRY_RUN" == "1" ]]; then
    printf '[DRY_RUN] local-state close-issue %s\n' "$num" >&2
    return 0
  fi
  local task_json="" anchors_json="" gh_num=""
  task_json="$(run_task get "$num")"
  if is_hybrid_github_task "$task_json"; then
    anchors_json="$(run_task anchor list "$num" 2>/dev/null || printf '{}')"
    gh_num="$(resolve_gh_issue_number "$task_json" "$anchors_json")"
    if [[ -n "$gh_num" ]]; then
      run_gh_remote close-issue "$gh_num"
    fi
  fi
  run_task set-state "$num" done --reason "closed" --release-claim >/dev/null
  if is_hybrid_github_task "$task_json"; then
    run_task anchor set "$num" "sync.gh_state" "done" >/dev/null
  fi
}

cmd_count_linked_prs() {
  local num="${1:?需要 <number>}"
  local task_json="" branch=""
  task_json="$(run_task get "$num")"
  branch="$("$JQ_BIN" -r '.branch // ""' <<<"$task_json")"
  if [[ -n "$branch" ]]; then
    printf '1\n'
  else
    printf '0\n'
  fi
}

# 判断 create-issue 是否应委托远端 GitHub 建单：
#   - 显式指定 CREATE_ISSUE_TARGET=local|github 时按显式目标分流（纯 local 模式永不触发远端调用）；
#   - 传入 PARENT_TASK_ID 时按父任务在 SQLite 中的 delivery_mode 分流（仅 github-pr 走远端，local-* 落本地 backlog）；
#   - 未传父任务上下文时保持向后兼容（hybrid + 非空 REPO 走远端，其余落本地 backlog）。
should_delegate_create_issue_remote() {
  local target="${CREATE_ISSUE_TARGET:-}"
  local parent_id="${PARENT_TASK_ID:-}"

  case "$target" in
    local)
      return 1
      ;;
    github)
      [[ "$TASK_BACKEND" == "hybrid" && -n "$REPO" ]]
      return $?
      ;;
    "")
      ;;
    *)
      printf '错误：CREATE_ISSUE_TARGET=%q 无效（仅支持 local|github）。\n' "$target" >&2
      return 2
      ;;
  esac

  [[ "$TASK_BACKEND" == "hybrid" && -n "$REPO" ]] || return 1

  if [[ -n "$parent_id" ]]; then
    [[ "$parent_id" =~ ^[0-9]+$ ]] || return 1
    local parent_json=""
    parent_json="$(run_task get "$parent_id" 2>/dev/null || true)"
    [[ -n "$parent_json" ]] || return 1
    is_hybrid_github_task "$parent_json"
    return $?
  fi

  return 0
}

cmd_create_issue() {
  local title="${1:?需要 <title>}"
  local body_file="${2:?需要 <body_file>}"
  local labels_csv="${3:-}"
  local dedup_key="${4:-}"

  if [[ "$DRY_RUN" == "1" ]]; then
    printf '0\tlocal://task/0\tdry-run\n'
    return 0
  fi

  local delegate_remote=0 rc=0
  if should_delegate_create_issue_remote; then
    delegate_remote=1
  else
    rc=$?
    (( rc == 1 )) || return "$rc"
  fi

  if (( delegate_remote == 1 )); then
    run_gh_remote create-issue "$title" "$body_file" "$labels_csv" "$dedup_key"
    return $?
  fi

  # 本地落库路径（local 模式或 hybrid 模式下本地父任务）：
  # 仅当显式携带 todo / ready-for-agent 标签时才进入 todo；否则落入 backlog 防止自举循环
  local init_state="backlog"
  if [[ -n "$labels_csv" ]]; then
    local _norm_csv=",${labels_csv,,},"
    local _pref_todo=",${LABEL_PREFIX,,}todo,"
    if [[ "$_norm_csv" == *",todo,"* || "$_norm_csv" == *"$_pref_todo"* ]]; then
      init_state="todo"
    else
      local _al=""
      IFS=',' read -r -a _alias_arr <<<"${TODO_ALIAS_LABELS,,}"
      for _al in "${_alias_arr[@]}"; do
        _al="${_al#"${_al%%[![:space:]]*}"}"
        _al="${_al%"${_al##*[![:space:]]}"}"
        [[ -n "$_al" && "$_norm_csv" == *",${_al},"* ]] && init_state="todo"
      done
    fi
  fi

  local -a args=(create --title "$title" --description-file "$body_file" --source local --state "$init_state")
  [[ -n "$labels_csv" ]] && args+=(--labels "$labels_csv")
  if [[ -n "$dedup_key" ]]; then
    local dk_hash=""
    dk_hash="$(printf '%s' "$dedup_key" | "$SHA256SUM_BIN")"
    args+=(--external-ref "local-dedup:${dk_hash%% *}")
  fi
  local res="" tid="" created=""
  if ! res="$(run_task "${args[@]}" 2>/dev/null)"; then
    # 兼容旧版尚未含 backlog 约束的 tasks.db：退回 blocked+backlog 标签，绝不落入 todo
    local -a fallback_args=(create --title "$title" --description-file "$body_file" --source local --state blocked)
    fallback_args+=(--labels "${labels_csv:+${labels_csv},}backlog")
    if [[ -n "$dedup_key" ]]; then
      fallback_args+=(--external-ref "local-dedup:${dk_hash%% *}")
    fi
    res="$(run_task "${fallback_args[@]}")"
  fi
  tid="$("$JQ_BIN" -r '.id' <<<"$res")"
  created="$("$JQ_BIN" -r '.created' <<<"$res")"
  if [[ "$created" == "true" ]]; then
    printf '%s\tlocal://task/%s\tcreated\n' "$tid" "$tid"
  else
    printf '%s\tlocal://task/%s\texisting\n' "$tid" "$tid"
  fi
}

cmd_list_prs() {
  local state_filter="${1:-open}"
  local label_csv="${2:-}"
  local limit="${3:-20}"

  local tasks_json=""
  tasks_json="$(run_task list --limit 500)"
  local out="[]" row="" t_state="" t_branch=""
  local count=0
  while IFS= read -r row; do
    [[ -n "$row" ]] || continue
    t_branch="$("$JQ_BIN" -r '.branch // ""' <<<"$row")"
    [[ -n "$t_branch" ]] || continue
    t_state="$("$JQ_BIN" -r '.state' <<<"$row")"
    case "$state_filter" in
      open) [[ "$t_state" == "done" || "$t_state" == "cancelled" ]] && continue ;;
      merged) [[ "$t_state" != "done" ]] && continue ;;
      closed) [[ "$t_state" != "done" && "$t_state" != "cancelled" ]] && continue ;;
      all) ;;
    esac
    task_matches_label_filter "$row" "$label_csv" || continue
    local item=""
    item="$(render_pr_json "$row")"
    out="$("$JQ_BIN" -c --argjson item "$item" '. + [$item]' <<<"$out")"
    count=$((count + 1))
    (( count >= limit )) && break
  done < <("$JQ_BIN" -c '.[]' <<<"$tasks_json")
  printf '%s\n' "$out"
}

cmd_get_pr() {
  local num="${1:?需要 <number>}"
  local task_json=""
  task_json="$(run_task get "$num")"
  render_pr_json "$task_json"
}

cmd_find_pr() {
  local branch="${1:?需要 <head_branch>}"
  local res="" tid=""
  res="$(run_task find-branch "$branch")"
  tid="$("$JQ_BIN" -r 'if . == null then empty else .id end' <<<"$res")"
  if [[ -n "$tid" ]]; then
    printf '%s\tlocal://task/%s\n' "$tid" "$tid"
  fi
}

cmd_ensure_pr() {
  local issue_num="${1:?需要 <issue_num>}"
  local head_branch="${2:?需要 <head_branch>}"
  local base_branch="${3:?需要 <base_branch>}"
  local pr_title="${4:?需要 <title>}"
  local body_file="${5:-}"

  if [[ "$DRY_RUN" == "1" ]]; then
    printf 'local://task/%s\n' "$issue_num"
    return 0
  fi

  local task_json="" anchors_json=""
  task_json="$(run_task get "$issue_num")"
  anchors_json="$(run_task anchor list "$issue_num" 2>/dev/null || printf '{}')"

  local pr_body=""
  if [[ -n "$body_file" && -f "$body_file" ]]; then
    pr_body="$("$CAT_BIN" "$body_file")"
  fi
  if [[ -z "$pr_body" ]]; then
    pr_body="Automated task delivery for #${issue_num}."
  fi

  local head_sha=""
  head_sha="$("$GIT_BIN" -C "$REPO_DIR" rev-parse --verify "refs/heads/${head_branch}" 2>/dev/null || true)"
  if [[ -z "$head_sha" ]]; then
    head_sha="$("$GIT_BIN" -C "$REPO_DIR" rev-parse --verify "refs/remotes/origin/${head_branch}" 2>/dev/null || true)"
  fi

  local out_url="local://task/${issue_num}"
  if is_hybrid_github_task "$task_json"; then
    local gh_issue="" gh_body="" tmp_gh_body="" gh_pr_url="" gh_pr_num=""
    gh_issue="$("$JQ_BIN" -r '.gh_issue_number.value // ""' <<<"$anchors_json")"
    [[ -n "$gh_issue" ]] || gh_issue="$issue_num"
    gh_body="$pr_body"
    if [[ "$gh_issue" != "$issue_num" ]]; then
      gh_body="${gh_body//Closes #${issue_num}/Closes #${gh_issue}}"
    fi
    if [[ "$gh_body" != *"Closes #${gh_issue}"* ]]; then
      gh_body="${gh_body}"$'\n\n'"Closes #${gh_issue}"
    fi
    tmp_gh_body="$(mktemp)"
    printf '%s\n' "$gh_body" > "$tmp_gh_body"
    if gh_pr_url="$(run_gh_remote ensure-pr "$gh_issue" "$head_branch" "$base_branch" "$pr_title" "$tmp_gh_body")"; then
      rm -f -- "$tmp_gh_body"
      out_url="$gh_pr_url"
      gh_pr_num="${gh_pr_url##*/}"
      if [[ "$gh_pr_num" =~ ^[0-9]+$ ]]; then
        run_task anchor set "$issue_num" pr_number "$gh_pr_num" >/dev/null
      fi
      [[ -n "$gh_pr_url" ]] && run_task anchor set "$issue_num" pr_url "$gh_pr_url" >/dev/null
      run_gh_remote set-state issue "$gh_issue" in-review >/dev/null 2>&1 || true
      run_task anchor set "$issue_num" "sync.gh_state" "in-review" >/dev/null
    else
      rm -f -- "$tmp_gh_body"
      return 1
    fi
    if [[ "$pr_body" != *"Closes #${issue_num}"* ]]; then
      pr_body="${pr_body}"$'\n\n'"Closes #${issue_num}"
    fi
  else
    if [[ "$pr_body" != *"Closes #${issue_num}"* ]]; then
      pr_body="${pr_body}"$'\n\n'"Closes #${issue_num}"
    fi
  fi

  run_task update "$issue_num" --branch "$head_branch" --base-branch "$base_branch" >/dev/null
  run_task anchor set "$issue_num" pr_title "$pr_title" >/dev/null
  run_task anchor set "$issue_num" pr_body "$pr_body" >/dev/null
  if [[ -n "$head_sha" ]]; then
    run_task anchor set "$issue_num" head_sha "$head_sha" >/dev/null
  fi
  run_task set-state "$issue_num" in-review --reason "pr-ensured" --head-sha "$head_sha" >/dev/null
  printf '%s\n' "$out_url"
}

cmd_update_pr() {
  local pr_num="${1:?需要 <pr_num>}"
  local pr_title="${2:?需要 <title>}"
  local body_file="${3:-}"

  if [[ "$DRY_RUN" == "1" ]]; then
    return 0
  fi
  run_task anchor set "$pr_num" pr_title "$pr_title" >/dev/null
  local body_content=""
  if [[ -n "$body_file" && -f "$body_file" ]]; then
    body_content="$("$CAT_BIN" "$body_file")"
    run_task anchor set "$pr_num" pr_body "$body_content" >/dev/null
  fi

  local task_json="" anchors_json="" gh_pr_num="" gh_issue=""
  task_json="$(run_task get "$pr_num")"
  if is_hybrid_github_task "$task_json"; then
    anchors_json="$(run_task anchor list "$pr_num" 2>/dev/null || printf '{}')"
    gh_pr_num="$("$JQ_BIN" -r '.pr_number.value // ""' <<<"$anchors_json")"
    gh_issue="$("$JQ_BIN" -r '.gh_issue_number.value // ""' <<<"$anchors_json")"
    if [[ -n "$gh_pr_num" ]]; then
      if [[ -n "$body_content" ]]; then
        local tmp_gh_body="" gh_body="$body_content"
        [[ -n "$gh_issue" && "$gh_issue" != "$pr_num" ]] && gh_body="${gh_body//Closes #${pr_num}/Closes #${gh_issue}}"
        tmp_gh_body="$(mktemp)"
        printf '%s\n' "$gh_body" > "$tmp_gh_body"
        run_gh_remote update-pr "$gh_pr_num" "$pr_title" "$tmp_gh_body" || true
        rm -f -- "$tmp_gh_body"
      else
        run_gh_remote update-pr "$gh_pr_num" "$pr_title" || true
      fi
    fi
  fi
}

cmd_get_pr_diff() {
  local pr_num="${1:?需要 <pr_num>}"
  local task_json="" branch="" base_branch=""
  task_json="$(run_task get "$pr_num")"
  branch="$("$JQ_BIN" -r '.branch // ""' <<<"$task_json")"
  base_branch="$("$JQ_BIN" -r '.base_branch // "main"' <<<"$task_json")"
  [[ -n "$branch" ]] || return 0
  "$GIT_BIN" -C "$REPO_DIR" diff "${base_branch}...${branch}" 2>/dev/null \
    || "$GIT_BIN" -C "$REPO_DIR" show --format='' "$branch" 2>/dev/null \
    || true
}

cmd_set_state() {
  local kind="${1:?需要 <issue|pr>}"
  local num="${2:?需要 <number>}"
  local state="${3:?需要 <state>}"
  if [[ "$DRY_RUN" == "1" ]]; then
    printf '[DRY_RUN] local-state set-state %s %s %s\n' "$kind" "$num" "$state" >&2
    return 0
  fi
  run_task set-state "$num" "$state" --reason "set-state(${kind})" >/dev/null
  local task_json="" anchors_json="" gh_num="" gh_pr_num=""
  task_json="$(run_task get "$num")"
  if is_hybrid_github_task "$task_json"; then
    anchors_json="$(run_task anchor list "$num" 2>/dev/null || printf '{}')"
    gh_num="$(resolve_gh_issue_number "$task_json" "$anchors_json")"
    gh_pr_num="$(resolve_gh_pr_number "$task_json" "$anchors_json")"
    if [[ "$kind" == "pr" && -n "$gh_pr_num" ]]; then
      run_gh_remote set-state pr "$gh_pr_num" "$state" || true
    elif [[ "$kind" == "issue" && -n "$gh_num" ]]; then
      run_gh_remote set-state issue "$gh_num" "$state" || true
    fi
    run_task anchor set "$num" "sync.gh_state" "$state" >/dev/null
  fi
}

cmd_comment() {
  local kind="${1:?需要 <issue|pr>}"
  local num="${2:?需要 <number>}"
  local body_arg="${3:?需要 <body | ->}"
  local marker="${4:-$COMMENT_MARKER}"

  local body=""
  if [[ "$body_arg" == "-" ]]; then
    body="$("$CAT_BIN")"
  else
    body="$body_arg"
  fi
  if [[ "$body" != *"$marker"* ]]; then
    body="${marker}"$'\n'"${body}"
  fi
  if [[ "$DRY_RUN" == "1" ]]; then
    printf '[DRY_RUN] local-state comment %s %s (%s)\n' "$kind" "$num" "$marker" >&2
    return 0
  fi
  printf '%s' "$body" | run_task comment set "$kind" "$num" --marker "$marker" --body-file - >/dev/null

  local task_json="" anchors_json="" target_num=""
  task_json="$(run_task get "$num")"
  if is_hybrid_github_task "$task_json"; then
    anchors_json="$(run_task anchor list "$num" 2>/dev/null || printf '{}')"
    if [[ "$kind" == "pr" ]]; then
      target_num="$(resolve_gh_pr_number "$task_json" "$anchors_json")"
    else
      target_num="$(resolve_gh_issue_number "$task_json" "$anchors_json")"
    fi
    if [[ -n "$target_num" ]]; then
      if printf '%s' "$body" | run_gh_remote comment "$kind" "$target_num" - "$marker" >/dev/null 2>&1; then
        local mhash="" cdigest=""
        mhash="$(printf '%s' "$marker" | "$SHA256SUM_BIN")"
        cdigest="$(printf '%s' "$body" | "$SHA256SUM_BIN")"
        run_task anchor set "$num" "sync.comment_${kind}_${mhash:0:12}" "${cdigest:0:16}" >/dev/null
      fi
    fi
  fi
}

cmd_get_comment() {
  local kind="${1:?需要 <issue|pr>}"
  local num="${2:?需要 <number>}"
  local marker="${3:-$COMMENT_MARKER}"
  run_task comment get "$kind" "$num" --marker "$marker"
}

cmd_get_comments_list() {
  local kind="$1"
  local num="${2:?需要 <number>}"
  local decs_json="" local_comments="[]"
  decs_json="$(run_task decisions "$num" 2>/dev/null || printf '[]')"
  local_comments="$("$JQ_BIN" -c '
    [
      .[]
      | . as $d
      | ($d.body // "") as $raw_body
      | ($d.target_sha // "") as $sha
      | (
          if $d.action == "approve" and $sha != "" and (($raw_body | test("(?i)(/approve-merge|OWNER_GO)")) | not) then
            "/approve-merge " + $sha + (if $raw_body != "" then " " + $raw_body else "" end)
          elif $d.action == "request_changes" and $sha != "" and (($raw_body | test("(?i)(/request-changes|/reject-merge|OWNER_NOGO)")) | not) then
            "/request-changes " + $sha + (if $raw_body != "" then " " + $raw_body else "" end)
          else
            $raw_body
          end
        ) as $rendered_body
      | {
          author: ($d.author // "owner"),
          author_association: "OWNER",
          created_at: $d.created_at,
          body: $rendered_body
        }
    ]
  ' <<<"$decs_json")"

  local task_json="" anchors_json="" gh_target="" gh_comments="[]"
  task_json="$(run_task get "$num" 2>/dev/null || printf '{}')"
  if is_hybrid_github_task "$task_json"; then
    anchors_json="$(run_task anchor list "$num" 2>/dev/null || printf '{}')"
    if [[ "$kind" == "pr" ]]; then
      gh_target="$("$JQ_BIN" -r '.pr_number.value // ""' <<<"$anchors_json")"
      [[ -n "$gh_target" ]] && gh_comments="$(run_gh_remote get-pr-comments "$gh_target" 2>/dev/null || printf '[]')"
    else
      gh_target="$("$JQ_BIN" -r '.gh_issue_number.value // ""' <<<"$anchors_json")"
      [[ -n "$gh_target" ]] && gh_comments="$(run_gh_remote get-issue-comments "$gh_target" 2>/dev/null || printf '[]')"
    fi
    if "$JQ_BIN" -e 'type == "array" and length > 0' >/dev/null 2>&1 <<<"$gh_comments"; then
      "$JQ_BIN" -cn --argjson loc "$local_comments" --argjson rem "$gh_comments" \
        '($loc + $rem) | unique_by([.author, .created_at, .body]) | sort_by(.created_at // "")'
      return 0
    fi
  fi
  printf '%s\n' "$local_comments"
}

cmd_mark_pr_ready() {
  local num="${1:?需要 <number>}"
  if [[ "$DRY_RUN" == "1" ]]; then
    return 0
  fi
  run_task anchor set "$num" pr_ready "true" >/dev/null
  local task_json="" anchors_json="" gh_pr_num=""
  task_json="$(run_task get "$num")"
  if is_hybrid_github_task "$task_json"; then
    anchors_json="$(run_task anchor list "$num" 2>/dev/null || printf '{}')"
    gh_pr_num="$("$JQ_BIN" -r '.pr_number.value // ""' <<<"$anchors_json")"
    [[ -n "$gh_pr_num" ]] && run_gh_remote mark-pr-ready "$gh_pr_num"
  fi
}

cmd_merge_pr() {
  local num="${1:?需要 <number>}"
  local method="${2:-merge}"
  local expected_sha="${3:-}"

  if [[ "$DRY_RUN" == "1" ]]; then
    printf '[DRY_RUN] local-state merge-pr %s (%s)\n' "$num" "$method" >&2
    return 0
  fi

  local task_json="" branch="" base_branch="" delivery_mode="" cur_sha=""
  task_json="$(run_task get "$num")"
  branch="$("$JQ_BIN" -r '.branch // ""' <<<"$task_json")"
  base_branch="$("$JQ_BIN" -r '.base_branch // "main"' <<<"$task_json")"
  delivery_mode="$("$JQ_BIN" -r '.delivery_mode // "local-branch"' <<<"$task_json")"

  if is_hybrid_github_task "$task_json"; then
    local anchors_json="" gh_pr_num="" gh_issue=""
    anchors_json="$(run_task anchor list "$num" 2>/dev/null || printf '{}')"
    gh_pr_num="$("$JQ_BIN" -r '.pr_number.value // ""' <<<"$anchors_json")"
    gh_issue="$("$JQ_BIN" -r '.gh_issue_number.value // ""' <<<"$anchors_json")"
    [[ -n "$gh_pr_num" ]] || {
      printf '错误：hybrid github-pr 任务 #%s 缺少 pr_number 锚点，无法合并 GitHub PR。\n' "$num" >&2
      return 1
    }
    run_gh_remote merge-pr "$gh_pr_num" "$method" "$expected_sha"
    local done_sha="${expected_sha:-$("$JQ_BIN" -r '.head_sha.value // ""' <<<"$anchors_json")}"
    [[ -n "$done_sha" ]] && run_task anchor set "$num" merged_sha "$done_sha" >/dev/null
    run_task anchor set "$num" "sync.gh_state" "done" >/dev/null
    run_task set-state "$num" done --reason "merged(github-pr:${method})" --head-sha "$done_sha" --release-claim >/dev/null
    [[ -n "$gh_issue" ]] && run_gh_remote set-state issue "$gh_issue" done >/dev/null 2>&1 || true
    return 0
  fi

  [[ -n "$branch" ]] || {
    printf '错误：任务 #%s 未关联分支，无法执行本地合入。\n' "$num" >&2
    return 1
  }
  cur_sha="$("$GIT_BIN" -C "$REPO_DIR" rev-parse --verify "refs/heads/${branch}" 2>/dev/null || true)"
  if [[ -z "$cur_sha" ]]; then
    printf '错误：本地分支 %s 不存在。\n' "$branch" >&2
    return 1
  fi
  if [[ -n "$expected_sha" && "$cur_sha" != "$expected_sha" ]]; then
    printf 'head branch was modified: expected %s, got %s\n' "$expected_sha" "$cur_sha" >&2
    return 1
  fi

  local merged_sha="$cur_sha"
  if [[ "$delivery_mode" == "local-merge" ]]; then
    merged_sha="$(
      "$FLOCK_BIN" -x 9
      # 在临时 worktree 中执行本地合入，绝不干扰用户当前工作目录
      _tmp_wt="$(mktemp -d "${STATE_ROOT}/merge-wt-XXXXXX")"
      trap 'rm -rf -- "$_tmp_wt"' EXIT
      _cur_repo_branch="$("$GIT_BIN" -C "$REPO_DIR" rev-parse --abbrev-ref HEAD 2>/dev/null || true)"
      if [[ "$_cur_repo_branch" == "$base_branch" ]]; then
        if [[ -n "$("$GIT_BIN" -C "$REPO_DIR" status --porcelain 2>/dev/null)" ]]; then
          printf 'not mergeable: 主仓库当前检出 %s 且存在未提交改动\n' "$base_branch" >&2
          exit 1
        fi
        case "$method" in
          squash)
            "$GIT_BIN" -C "$REPO_DIR" merge --squash "$branch" >&2 || {
              "$GIT_BIN" -C "$REPO_DIR" merge --abort >/dev/null 2>&1 || true
              "$GIT_BIN" -C "$REPO_DIR" reset --hard HEAD >/dev/null 2>&1 || true
              printf 'merge conflict: squash merge failed\n' >&2
              exit 1
            }
            "$GIT_BIN" -C "$REPO_DIR" commit -m "feat: merge local task #${num} (${branch})" >&2
            ;;
          rebase)
            "$GIT_BIN" -C "$REPO_DIR" merge --ff-only "$branch" >&2 || {
              printf 'cannot be rebased: branch %s is not fast-forward on %s\n' "$branch" "$base_branch" >&2
              exit 1
            }
            ;;
          *)
            "$GIT_BIN" -C "$REPO_DIR" merge --no-ff -m "Merge task #${num} (${branch}) into ${base_branch}" "$branch" >&2 || {
              "$GIT_BIN" -C "$REPO_DIR" merge --abort >/dev/null 2>&1 || true
              printf 'merge conflict: merge --no-ff failed\n' >&2
              exit 1
            }
            ;;
        esac
        "$GIT_BIN" -C "$REPO_DIR" rev-parse HEAD
      else
        "$GIT_BIN" -C "$REPO_DIR" worktree add "$_tmp_wt" "$base_branch" >&2 || exit 1
        _rc=0
        case "$method" in
          squash)
            if "$GIT_BIN" -C "$_tmp_wt" merge --squash "$branch" >&2; then
              "$GIT_BIN" -C "$_tmp_wt" commit -m "feat: merge local task #${num} (${branch})" >&2 || _rc=$?
            else
              _rc=1
              printf 'merge conflict: squash merge failed\n' >&2
            fi
            ;;
          rebase)
            "$GIT_BIN" -C "$_tmp_wt" merge --ff-only "$branch" >&2 || {
              _rc=1
              printf 'cannot be rebased: branch %s is not fast-forward on %s\n' "$branch" "$base_branch" >&2
            }
            ;;
          *)
            "$GIT_BIN" -C "$_tmp_wt" merge --no-ff -m "Merge task #${num} (${branch}) into ${base_branch}" "$branch" >&2 || {
              _rc=1
              printf 'merge conflict: merge --no-ff failed\n' >&2
            }
            ;;
        esac
        _new_sha=""
        (( _rc == 0 )) && _new_sha="$("$GIT_BIN" -C "$_tmp_wt" rev-parse HEAD)"
        "$GIT_BIN" -C "$REPO_DIR" worktree remove --force "$_tmp_wt" >/dev/null 2>&1 || true
        (( _rc == 0 )) || exit 1
        printf '%s\n' "$_new_sha"
      fi
    )" 9>"$REPO_GIT_LOCK"
  else
    run_task progress add "$num" --stage final-gate --action delivered --head-sha "$cur_sha" \
      --summary "Local delivery finished in local-branch mode (branch=${branch}, sha=${cur_sha:0:10})" >/dev/null
  fi

  run_task anchor set "$num" merged_sha "$merged_sha" >/dev/null
  run_task set-state "$num" done --reason "merged(${delivery_mode}:${method})" --head-sha "$merged_sha" --release-claim >/dev/null
}

cmd_get_repo_merge_settings() {
  if [[ "$TASK_BACKEND" == "hybrid" && -n "$REPO" ]]; then
    local remote_settings=""
    if remote_settings="$(run_gh_remote get-repo-merge-settings 2>/dev/null)" \
      && "$JQ_BIN" -e 'type == "object"' >/dev/null 2>&1 <<<"$remote_settings"; then
      printf '%s\n' "$remote_settings"
      return 0
    fi
  fi
  printf '{"allow_merge_commit":true,"allow_squash_merge":true,"allow_rebase_merge":true}\n'
}

cmd="${1:-}"
shift || true

case "$cmd" in
  init-labels)
    cmd_init_labels "$@"
    if [[ "$TASK_BACKEND" == "hybrid" && -n "$REPO" ]]; then
      run_gh_remote init-labels >/dev/null 2>&1 || true
    fi
    ;;
  list-issues) cmd_list_issues "$@" ;;
  get-issue) cmd_get_issue "$@" ;;
  close-issue) cmd_close_issue "$@" ;;
  count-linked-prs) cmd_count_linked_prs "$@" ;;
  create-issue) cmd_create_issue "$@" ;;
  list-prs) cmd_list_prs "$@" ;;
  get-pr) cmd_get_pr "$@" ;;
  find-pr) cmd_find_pr "$@" ;;
  ensure-pr) cmd_ensure_pr "$@" ;;
  update-pr) cmd_update_pr "$@" ;;
  get-pr-diff) cmd_get_pr_diff "$@" ;;
  set-state) cmd_set_state "$@" ;;
  comment) cmd_comment "$@" ;;
  get-comment) cmd_get_comment "$@" ;;
  get-pr-comments) cmd_get_comments_list pr "$@" ;;
  get-issue-comments) cmd_get_comments_list issue "$@" ;;
  mark-pr-ready) cmd_mark_pr_ready "$@" ;;
  merge-pr) cmd_merge_pr "$@" ;;
  get-repo-merge-settings) cmd_get_repo_merge_settings "$@" ;;
  clone-repo)
    if [[ "$TASK_BACKEND" == "hybrid" && -n "$REPO" ]]; then
      run_gh_remote clone-repo "$@"
    else
      printf '提示：local-state.sh 不执行远端 clone-repo，请直接使用本地 REPO_DIR。\n' >&2
    fi
    ;;
  *)
    printf '错误：local-state.sh 未知子命令 %q\n' "$cmd" >&2
    exit 2
    ;;
esac
