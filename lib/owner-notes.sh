# 授权维护者（Owner / Maintainer）评论提取与格式化公共库
# 供 lib/issue-loop.sh、codex-review-loop.sh、codex-e2e-loop.sh 共用。

extract_owner_notes_md() {
  local jq_bin="$1"
  local issue_comments_json="${2:-[]}"
  local pr_comments_json="${3:-[]}"
  local max_count="${4:-5}"
  local max_chars="${5:-1600}"

  [[ -n "$issue_comments_json" ]] || issue_comments_json="[]"
  [[ -n "$pr_comments_json" ]] || pr_comments_json="[]"

  "$jq_bin" -e 'type == "array"' >/dev/null 2>&1 <<<"$issue_comments_json" || issue_comments_json="[]"
  "$jq_bin" -e 'type == "array"' >/dev/null 2>&1 <<<"$pr_comments_json" || pr_comments_json="[]"

  "$jq_bin" -r -n \
    --argjson issue_c "$issue_comments_json" \
    --argjson pr_c "$pr_comments_json" \
    --argjson max_count "$max_count" \
    --argjson max_chars "$max_chars" '
    def is_owner_note:
      (((.author_association // "") | ascii_upcase) as $a
        | (["OWNER", "ADMIN", "MAINTAIN", "MEMBER", "COLLABORATOR"] | index($a)) != null)
      and ((.body // "") as $b
        | ($b | test("\\S"))
          and (($b | contains("<!-- agy-status-comment -->")) | not)
          and (($b | contains("<!-- codex-review-comment -->")) | not)
          and (($b | contains("<!-- codex-e2e-comment -->")) | not)
          and (($b | contains("<!-- codex-final-gate-comment -->")) | not)
          and (($b | contains("<!-- gongcao-release-comment -->")) | not));
    def clip:
      if length > $max_chars then .[0:$max_chars] + "\n...（已截断）" else . end;
    (
      ($issue_c | map(select(is_owner_note) | . + {_source: "Issue"}))
      + ($pr_c | map(select(is_owner_note) | . + {_source: "PR"}))
    )
    | sort_by(.updated_at // "")
    | .[-$max_count:]
    | map(
        "- @" + (.author // "owner")
        + " (" + (.updated_at // "")
        + (if ((._source // "") != "") then ", " + ._source else "" end)
        + "):\n" + ((.body // "") | clip)
      )
    | join("\n\n")
  ' 2>/dev/null || true
}
