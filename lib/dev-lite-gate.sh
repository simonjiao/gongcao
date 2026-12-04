# AirDB Dev worker handoff check. The caller supplies the committed worktree and
# a private session directory, so raw instance reports stay out of the PR.
run_dev_lite_gate() (
  local wt_dir="$1" number="$2" report="$3" sha="$4" cases="$5"
  export DEV_LITE_ID="gongcao-dev-${number}"
  cd -- "$wt_dir" || return 1
  umask 077
  if [[ ! -s "$cases" ]]; then
    printf 'Missing change-specific Dev Lite test cases: %s\n' "$cases" >&2
    return 1
  fi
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
  if (( check_rc == 0 )); then
    run_dev_lite_cases "$report" "$cases" || check_rc=1
  fi
  ./qa/dev-lite.sh destroy >/dev/null || return 1
  return "$check_rc"
)

run_dev_lite_cases() (
  local report="$1" cases="$2" frontend credentials name
  local tap="${report%.json}.tap"
  frontend="$("$JQ_BIN" -er '.containers.frontend.id | select(test("^[a-f0-9]{64}$"))' "$report")" || return 1
  credentials="$("$JQ_BIN" -er '.credentials' "$report")" || return 1
  local -a docker_env=()
  for name in WORKSPACE_USER WORKSPACE_PASSWORD QA_CATALOG_VIEWER_USER QA_CATALOG_VIEWER_PASSWORD SOURCE_PASSWORD; do
    local value
    value="$("$JQ_BIN" -er --arg key "$name" '.[$key] | strings | select(length > 0)' "$credentials")" || return 1
    export "$name=$value"
    docker_env+=(-e "$name")
  done
  docker run --rm -i --network "container:$frontend" --user node --read-only \
    --tmpfs /tmp:rw,nosuid,nodev --cap-drop ALL --security-opt=no-new-privileges \
    -e DEV_LITE_URL=http://127.0.0.1:15173 "${docker_env[@]}" node:24-bookworm-slim \
    sh -ec 'cat > /tmp/cases.mjs; exec node --test --test-timeout=120000 --test-reporter=tap /tmp/cases.mjs' \
    < "$cases" > "$tap" || return 1
  grep -Eq '^# pass [1-9][0-9]*$' "$tap" && grep -qx '# fail 0' "$tap" &&
    ! grep -Eq '^# (skipped|todo|cancelled) [1-9][0-9]*$' "$tap"
)
