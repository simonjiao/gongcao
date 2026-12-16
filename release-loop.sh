#!/usr/bin/bash
set -euo pipefail

# 处理已合入的发布任务，复用仓库的容器 CI、报告模板及验收入口。
AUTO_RELOAD_ORIG_ARGS=("$@")
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/lib/workflow-config.sh"
if [[ -f "$SCRIPT_DIR/lib/auto-reload.sh" ]]; then
  source "$SCRIPT_DIR/lib/auto-reload.sh"
else
  auto_reload_init() { :; }
  auto_reload_check_and_exec() { :; }
fi
REPO="${REPO:?需要 REPO=owner/repo}"
GONGCAO_HOME="${GONGCAO_HOME:-$HOME/.gongcao}"
repo_slug="${REPO//\//__}"
repo_slug="${repo_slug//[^a-zA-Z0-9._-]/_}"
REPO_SLUG="$repo_slug"
load_project_workflow_config "$repo_slug" || exit 2
REPO_DIR="${REPO_DIR:-${REPOS_ROOT:-$GONGCAO_HOME/repos}/$repo_slug}"
STATE_ROOT="${STATE_ROOT:-${STATE_BASE:-$GONGCAO_HOME/state}/$repo_slug}"
ACTIVITY_LOG="${ACTIVITY_LOG:-$STATE_ROOT/activity.log}"
POLL_INTERVAL="${POLL_INTERVAL:-60}"
DRY_RUN="${DRY_RUN:-0}"
LABEL_PREFIX="${LABEL_PREFIX:-agy:}"
RELEASE_ACCEPTANCE_RUNNER="${RELEASE_ACCEPTANCE_RUNNER:-}"
if [[ -z "$RELEASE_ACCEPTANCE_RUNNER" ]]; then
  RELEASE_ACCEPTANCE_RUNNER="$(resolve_project_hook "$repo_slug" "release-acceptance.sh" "release-acceptance.sh" || true)"
fi

log_activity() {
  mkdir -p -- "${ACTIVITY_LOG%/*}"
  printf '[%s] [release] %s\n' "$(date '+%F %T')" "$1" >> "$ACTIVITY_LOG"
}

gh_state() {
  GONGCAO_HOME="$GONGCAO_HOME" REPO="$REPO" REPO_DIR="$REPO_DIR" LABEL_PREFIX="$LABEL_PREFIX" DRY_RUN="$DRY_RUN" \
    "$SCRIPT_DIR/gh-state.sh" "$@"
}

report_release_progress() {
  printf '%s\n' "$2" | gh_state comment issue "$1" - '<!-- gongcao-release-progress -->'
}

# 校验自定义 RELEASE_BUILD_CMD 输出契约：
#   - $OUTPUT_DIR/candidate.json: JSON 对象，candidate_sha == HEAD_SHA，非空 artifacts 数组（相对路径字符串或 {path, sha256?}）
#   - artifacts 中声明的每个文件均位于 $OUTPUT_DIR 内（禁止绝对路径或 .. 穿越）、存在且非空，若有 sha256 则必须匹配
#   - $REPORT_FILE (acceptance.json): JSON 对象，candidate_sha == HEAD_SHA，decision 非空字符串，若有 manifest_sha256 则匹配 candidate.json
verify_custom_release_outputs() {
  local expected_sha="$1" ci_dir="$2" report_file="$3"
  local manifest="${ci_dir}/candidate.json"
  if [[ ! -s "$manifest" ]]; then
    printf '缺少必需的候选清单 %s' "$manifest"
    return 1
  fi
  if ! jq -e 'type == "object"' "$manifest" >/dev/null 2>&1; then
    printf '候选清单 %s 不是合法 JSON 对象' "$manifest"
    return 1
  fi
  local got_sha=""
  got_sha="$(jq -r '.candidate_sha // ""' "$manifest" 2>/dev/null || true)"
  if [[ "$got_sha" != "$expected_sha" ]]; then
    printf '候选清单 candidate_sha (%s) 与合入提交 (%s) 不匹配' "${got_sha:-空}" "$expected_sha"
    return 1
  fi

  local artifacts_tsv=""
  if ! artifacts_tsv="$(jq -er '
    if (.artifacts | type == "array" and length > 0)
       and all(.artifacts[];
         (type == "string" and length > 0)
         or (type == "object" and (.path | type == "string" and length > 0)
             and ((.sha256 // "") | type == "string"))
       ) then
      .artifacts[] | if type == "string" then "\(.)\t" else "\(.path)\t\(.sha256 // "")" end
    else
      error("invalid artifacts")
    end
  ' "$manifest" 2>/dev/null)"; then
    printf '候选清单 %s 缺少有效的非空 artifacts 产物声明' "$manifest"
    return 1
  fi

  local rel_path="" want_hash="" full_path="" got_hash="" artifact_count=0
  while IFS=$'\t' read -r rel_path want_hash; do
    [[ -n "$rel_path" ]] || continue
    if [[ "$rel_path" == /* || "$rel_path" == ".." || "$rel_path" == ../* || "$rel_path" == */../* || "$rel_path" == */.. ]]; then
      printf '候选产物路径非法（禁止绝对路径或目录穿越）：%s' "$rel_path"
      return 1
    fi
    full_path="${ci_dir}/${rel_path}"
    if [[ ! -f "$full_path" || ! -s "$full_path" ]]; then
      printf '缺少必需发布产物或文件为空：%s' "$rel_path"
      return 1
    fi
    if [[ -n "$want_hash" ]]; then
      if [[ ! "$want_hash" =~ ^[0-9a-fA-F]{64}$ ]]; then
        printf '发布产物 %s 的 sha256 声明格式无效：%s' "$rel_path" "$want_hash"
        return 1
      fi
      got_hash="$(sha256sum "$full_path" | awk '{print $1}')"
      if [[ "${got_hash,,}" != "${want_hash,,}" ]]; then
        printf '发布产物 %s 的 SHA-256 校验不匹配（预期 %s，实际 %s）' "$rel_path" "$want_hash" "$got_hash"
        return 1
      fi
    fi
    artifact_count=$((artifact_count + 1))
  done <<<"$artifacts_tsv"

  if (( artifact_count < 1 )); then
    printf '候选清单 %s 未声明任何有效发布产物' "$manifest"
    return 1
  fi

  if [[ ! -s "$report_file" ]]; then
    printf '缺少必需的发布报告 %s' "$report_file"
    return 1
  fi
  if ! jq -e 'type == "object"' "$report_file" >/dev/null 2>&1; then
    printf '发布报告 %s 不是合法 JSON 对象' "$report_file"
    return 1
  fi
  local report_sha="" report_decision="" report_manifest_hash="" actual_manifest_hash=""
  report_sha="$(jq -r '.candidate_sha // ""' "$report_file" 2>/dev/null || true)"
  if [[ "$report_sha" != "$expected_sha" ]]; then
    printf '发布报告 candidate_sha (%s) 与合入提交 (%s) 不匹配' "${report_sha:-空}" "$expected_sha"
    return 1
  fi
  report_decision="$(jq -r 'if (.decision | type == "string") then .decision else "" end' "$report_file" 2>/dev/null || true)"
  if [[ -z "$report_decision" ]]; then
    printf '发布报告 %s 缺少有效的 decision 字段' "$report_file"
    return 1
  fi
  report_manifest_hash="$(jq -r 'if (.manifest_sha256 | type == "string") then .manifest_sha256 else "" end' "$report_file" 2>/dev/null || true)"
  if [[ -n "$report_manifest_hash" ]]; then
    actual_manifest_hash="$(sha256sum "$manifest" | awk '{print $1}')"
    if [[ "${actual_manifest_hash,,}" != "${report_manifest_hash,,}" ]]; then
      printf '发布报告 manifest_sha256 与 candidate.json 实际摘要不匹配'
      return 1
    fi
  fi
  return 0
}

prepare_release() (
  local handoff="$1" dir="${1%/*}" sha short_sha base issue pr source ci report report_tmp digest message blocked_reason verify_err
  local start_sec="$SECONDS" was_announced=0
  flock -n 9 || return 0
  if [[ -f "$dir/blocked-announced" ]]; then
    return 0
  fi
  if [[ -f "$dir/announced" ]] \
    && [[ -z "$RELEASE_ACCEPTANCE_RUNNER" || -f "$dir/acceptance-run.log" || -f "$dir/blocked.txt" ]]; then
    return 0
  fi
  [[ -f "$dir/announced" ]] && was_announced=1
  sha="$(jq -er '.sha | select(test("^[0-9a-f]{40}$"))' "$handoff")" || return 1
  short_sha="${sha:0:12}"
  issue="$(jq -er '.issue | select(type == "number" and . > 0)' "$handoff")" || return 1
  pr="$(jq -er '.pr | select(type == "number" and . > 0)' "$handoff")" || return 1
  base="$(jq -er '.base | strings' "$handoff")" || return 1
  git check-ref-format --branch "$base" >/dev/null || return 1
  [[ "$dir" == "$STATE_ROOT/releases/issue-$issue/$sha" ]] || return 1
  source="$dir/source"
  ci="$dir/container-ci"
  report="$dir/acceptance.json"

  if [[ ! -e "$source/.git" ]]; then
    (
      flock -x 8 || exit 1
      if ! git -C "$REPO_DIR" cat-file -e "${sha}^{commit}" 2>/dev/null; then
        git -C "$REPO_DIR" fetch origin "refs/heads/$base" || exit 1
      fi
      git -C "$REPO_DIR" worktree add --detach "$source" "$sha"
    ) 8>"$STATE_ROOT/repo-git.lock" || return 1
  fi
  [[ "$(git -C "$source" rev-parse HEAD)" == "$sha" ]] || return 1

  if [[ -s "$dir/blocked.txt" ]]; then
    :
  elif [[ -n "${RELEASE_BUILD_CMD:-}" ]]; then
    if [[ ! -s "$ci/candidate.json" || ! -s "$report" ]]; then
      if [[ -e "$ci" ]]; then
        mv -- "$ci" "$(mktemp -d "$dir/ci-interrupted.XXXXXX")/container-ci" || return 1
      fi
      mkdir -p -- "$ci"
      printf 'Issue #%s：执行项目发布构建钩子 %s (%s)\n' "$issue" "$RELEASE_BUILD_CMD" "$short_sha"
      log_activity "PR #$pr (Issue #$issue) -> building ($short_sha)"
      if ! (
        cd "$source" && \
        WT_DIR="$source" \
        HEAD_SHA="$sha" \
        BASE_BRANCH="$base" \
        ISSUE_NUM="$issue" \
        PR_NUM="$pr" \
        OUTPUT_DIR="$ci" \
        REPORT_FILE="$report" \
        STATE_DIR="$dir" \
        REPO="$REPO" \
        REPO_SLUG="$repo_slug" \
        GONGCAO_HOME="$GONGCAO_HOME" \
        STATE_ROOT="$STATE_ROOT" \
        bash -lc "$RELEASE_BUILD_CMD"
      ) >>"$dir/build.log" 2>&1; then
        printf '%s\n' '项目发布构建钩子失败，保留原始记录待复核。' > "$dir/blocked.txt"
      fi
    fi
    if [[ ! -s "$dir/blocked.txt" ]]; then
      if ! verify_err="$(verify_custom_release_outputs "$sha" "$ci" "$report")"; then
        printf '项目发布构建钩子输出校验失败：%s。保留原始记录待复核。\n' "$verify_err" > "$dir/blocked.txt"
      fi
    fi
  elif [[ ! -f "$source/qa/ci/run.sh" || ! -f "$source/docs/acceptance/release/report-template.json" \
    || ! -f "$source/scripts/release-readiness.py" ]]; then
    printf '%s\n' '合入版本缺少容器 CI、发布报告模板或候选校验入口。' > "$dir/blocked.txt"
  elif [[ ! -s "$ci/candidate.json" ]]; then
    # 保留中断的原始记录，发布 CI 入口要求输出目录尚未创建。
    if [[ -e "$ci" ]]; then
      mv -- "$ci" "$(mktemp -d "$dir/ci-interrupted.XXXXXX")/container-ci" || return 1
    fi
    printf 'Issue #%s：开始构建合入提交 %s\n' "$issue" "$sha"
    log_activity "PR #$pr (Issue #$issue) -> building ($short_sha)"
    if ! (cd "$source" && bash qa/ci/run.sh --sha "$sha" --output "$ci") >>"$dir/build.log" 2>&1; then
      printf '%s\n' '容器 CI 失败，保留原始记录待复核。' > "$dir/blocked.txt"
    fi
  fi

  if [[ -s "$dir/blocked.txt" ]]; then
    blocked_reason="$(tr '\r\n' ' ' < "$dir/blocked.txt" | sed 's/[[:space:]]*$//')"
    report_release_progress "$issue" "封版 PR #$pr 的发布候选准备受阻。$blocked_reason" || return 1
    gh_state set-state issue "$issue" blocked || return 1
    log_activity "PR #$pr (Issue #$issue) -> blocked (${LABEL_PREFIX}blocked, $((SECONDS - start_sec))s) $blocked_reason"
    : > "$dir/blocked-announced"
    return
  fi

  if [[ -z "${RELEASE_BUILD_CMD:-}" && ! -s "$report" ]]; then
    digest="$(sha256sum "$ci/candidate.json")" || return 1
    report_tmp="$dir/acceptance.json.tmp"
    jq --arg sha "$sha" --arg digest "${digest%% *}" --slurpfile candidate "$ci/candidate.json" '
      $candidate[0] as $c
      | if $c.candidate_sha == $sha and $c.build_source == "local-container" then
          .candidate_sha = $c.candidate_sha | .version = $c.version | .tag = $c.tag
          | .packages = $c.packages | .ci_tests = $c.tests | .manifest_sha256 = $digest
          | .guide = (.guide + $c.guide) | .decision = "NO-GO"
        else error("候选清单与合入提交不匹配") end
    ' "$source/docs/acceptance/release/report-template.json" > "$report_tmp" || return 1
    python3 -B "$source/scripts/release-readiness.py" verify-ci "$report_tmp" "$ci" || return 1
    mv -- "$report_tmp" "$report" || return 1
  fi

  if [[ -n "$RELEASE_ACCEPTANCE_RUNNER" && ! -f "$dir/acceptance-run.log" ]]; then
    log_activity "PR #$pr (Issue #$issue) -> acceptance-running ($short_sha)"
    printf '[%s] Issue #%s：启动发布验收入口 %s...\n' "$(date '+%F %T')" "$issue" "$RELEASE_ACCEPTANCE_RUNNER"
    if (
      cd "$source" && \
      REPO="$REPO" \
      GONGCAO_HOME="$GONGCAO_HOME" \
      STATE_ROOT="$STATE_ROOT" \
      LABEL_PREFIX="$LABEL_PREFIX" \
      ISSUE_NUM="$issue" \
      PR_NUM="$pr" \
      CANDIDATE_SHA="$sha" \
      BASE_BRANCH="$base" \
      GONGCAO_SCRIPT_DIR="$SCRIPT_DIR" \
      "$RELEASE_ACCEPTANCE_RUNNER" "$report" "$ci" "$dir"
    ) >"$dir/acceptance-run.log" 2>&1; then
      printf 'Issue #%s：发布验收入口已结束，结果见真实验收报告。\n' "$issue"
      log_activity "PR #$pr (Issue #$issue) -> acceptance-done ($((SECONDS - start_sec))s) $short_sha"
    else
      printf 'Issue #%s：验收入口报错，已保存诊断与候选。\n' "$issue" >&2
      if [[ -s "$dir/blocked.txt" ]]; then
        blocked_reason="$(tr '\r\n' ' ' < "$dir/blocked.txt" | sed 's/[[:space:]]*$//')"
      else
        blocked_reason='发布验收入口执行失败，已保留原始诊断日志 acceptance-run.log 待复核。'
        printf '%s\n' "$blocked_reason" > "$dir/blocked.txt"
      fi
      report_release_progress "$issue" "封版 PR #$pr（候选 \`$sha\`）的发布验收受阻：$blocked_reason" || return 1
      gh_state set-state issue "$issue" blocked || return 1
      log_activity "PR #$pr (Issue #$issue) -> acceptance-error (${LABEL_PREFIX}blocked, $((SECONDS - start_sec))s) $blocked_reason"
      : > "$dir/blocked-announced"
      return
    fi
  fi
  if [[ -s "$dir/acceptance-summary.md" ]]; then
    report_release_progress "$issue" "$(<"$dir/acceptance-summary.md")" || return 1
  else
    printf -v message '封版 PR #%s 已接续本地容器 CI，候选提交为 `%s`。已保存原包和发布报告，正式发布依据最终原包的场景证据及所有者 GO。' "$pr" "$sha"
    report_release_progress "$issue" "$message" || return 1
  fi
  if (( was_announced == 0 )); then
    log_activity "PR #$pr (Issue #$issue) -> candidate-ready (${LABEL_PREFIX}release-pending, $((SECONDS - start_sec))s) $short_sha"
  fi
  : > "$dir/announced"
) 9>"${1%/*}/release.lock"

run_pass() {
  local handoff
  [[ "$DRY_RUN" != "1" ]] || return 0
  for handoff in "$STATE_ROOT"/releases/issue-*/*/handoff.json; do
    [[ -f "$handoff" ]] || continue
    prepare_release "$handoff" || printf '警告：发布交接未完成，下次轮询重试：%s\n' "$handoff" >&2
  done
}

if [[ "${1:-}" == "--once" ]]; then
  run_pass
else
  auto_reload_init "$SCRIPT_DIR"
  printf '[%s] 启动 release-loop (repo=%s, interval=%ss, runner=%s)\n' \
    "$(date '+%F %T')" "$REPO" "$POLL_INTERVAL" "${RELEASE_ACCEPTANCE_RUNNER:-(none)}"
  while true; do
    auto_reload_check_and_exec "release-loop.sh" "${AUTO_RELOAD_ORIG_ARGS[@]}"
    run_pass
    sleep "$POLL_INTERVAL"
  done
fi
