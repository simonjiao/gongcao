# AirDB Dev worker handoff check. The caller supplies the committed worktree and
# a private session directory, so raw instance reports stay out of the PR.
run_dev_lite_gate() (
  local wt_dir="$1" number="$2" report="$3" sha="$4"
  export DEV_LITE_ID="gongcao-dev-${number}"
  cd -- "$wt_dir" || return 1
  umask 077
  if ! ./qa/dev-lite.sh up > "$report"; then
    # Keep the failed instance and its private logs available for diagnosis.
    ./qa/dev-lite.sh stop >/dev/null || true
    return 1
  fi
  local check_rc=0
  "$JQ_BIN" -es --arg head "$sha" --arg worktree "$PWD" --arg instance "$DEV_LITE_ID" '
    length == 1 and (.[0] | .phase == "READY" and .sourceHead == $head and .worktree == $worktree
    and .instance == $instance and .dirty == false
    and .backendChangesPending == false and .frontendDependenciesPending == false)
  ' "$report" >/dev/null || {
    printf 'Dev Lite report did not confirm READY for clean candidate %s. See %s\n' "$sha" "$report" >&2
    check_rc=1
  }
  ./qa/dev-lite.sh destroy >/dev/null || return 1
  return "$check_rc"
)
