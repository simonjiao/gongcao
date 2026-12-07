# AirDB Dev worker handoff check. The caller supplies the committed worktree and
# a private session directory, so raw instance reports stay out of the PR.
DEV_LITE_MAVEN_IMAGE="${DEV_LITE_MAVEN_IMAGE:-maven:3.9.9-eclipse-temurin-17@sha256:f58d59b6273e785ac0a4477f6e9b5ba1d7731c75b906c0f7b34076f1851318cc}"
DEV_LITE_SUREFIRE_MAX_SELECTORS="${DEV_LITE_SUREFIRE_MAX_SELECTORS:-20}"

run_dev_lite_gate() (
  local wt_dir="$1" number="$2" report="$3" sha="$4" cases="$5" surefire_list="${6:-}"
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
  dev_lite_report_ready "$report" "$sha" "$DEV_LITE_ID" "$PWD" || {
    printf 'Dev Lite report did not confirm READY for clean candidate %s. See %s\n' "$sha" "$report" >&2
    check_rc=1
  }
  if (( check_rc == 0 )); then
    run_dev_lite_cases "$report" "$cases" || check_rc=1
  fi
  if (( check_rc == 0 )) && [[ -n "$surefire_list" && -s "$surefire_list" ]]; then
    run_dev_lite_surefire "$wt_dir" "$report" "$surefire_list" || check_rc=1
  fi
  # Keep this Issue’s migrated database for its next candidate. Merged PR cleanup owns destroy.
  ./qa/dev-lite.sh stop >/dev/null || return 1
  return "$check_rc"
)

parse_dev_lite_surefire_selectors() {
  local list_file="$1"
  local line="" trimmed="" joined="" count=0
  local selector_re='^[A-Za-z0-9_$]+(\.[A-Za-z0-9_$]+)*(#[A-Za-z0-9_+$]+)?$'
  local -A seen=()
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    trimmed="${line#"${line%%[![:space:]]*}"}"
    trimmed="${trimmed%"${trimmed##*[![:space:]]}"}"
    [[ -z "$trimmed" ]] && continue
    if [[ ! "$trimmed" =~ $selector_re ]]; then
      printf 'Invalid Dev Lite Surefire selector: %s\n' "$trimmed" >&2
      return 1
    fi
    if [[ -n "${seen[$trimmed]+x}" ]]; then
      continue
    fi
    seen[$trimmed]=1
    count=$((count + 1))
    if (( count > DEV_LITE_SUREFIRE_MAX_SELECTORS )); then
      printf 'Too many Dev Lite Surefire selectors (%d > %d)\n' "$count" "$DEV_LITE_SUREFIRE_MAX_SELECTORS" >&2
      return 1
    fi
    joined+="${joined:+,}${trimmed}"
  done < "$list_file"
  if (( count == 0 )); then
    printf 'Empty Dev Lite Surefire selector list: %s\n' "$list_file" >&2
    return 1
  fi
  printf '%s' "$joined"
}

run_dev_lite_surefire() (
  local wt_dir="$1" report="$2" surefire_list="$3"
  local selectors="" surefire_log="${report%.json}.surefire.log" m2_dir="" build_dir="" rc=0
  selectors="$(parse_dev_lite_surefire_selectors "$surefire_list")" || return 1
  if [[ ! -f "$wt_dir/backend/pom.xml" ]]; then
    printf 'Missing backend/pom.xml for Dev Lite Surefire: %s\n' "$wt_dir" >&2
    return 1
  fi
  m2_dir="${DEV_LITE_SUREFIRE_M2:-}"
  if [[ -z "$m2_dir" ]]; then
    if [[ -d "${HOME}/.m2/repository" ]]; then
      m2_dir="${HOME}/.m2/repository"
    else
      m2_dir="${DEV_LITE_ROOT:-${HOME}/.local/state/workspace-dev-lite}/maven"
    fi
  fi
  if [[ ! -d "$m2_dir" || -L "$m2_dir" ]]; then
    printf 'Invalid Maven repository directory for Dev Lite Surefire: %s\n' "$m2_dir" >&2
    return 1
  fi
  build_dir="$(mktemp -d "${TMPDIR:-/tmp}/gongcao-surefire-XXXXXX")" || return 1
  trap 'rm -rf -- "$build_dir"' EXIT
  chmod 700 "$build_dir"
  if ! docker run --rm --network none \
    --user "$(id -u):$(id -g)" \
    --cap-drop=ALL --security-opt=no-new-privileges \
    --workdir /backend \
    -v "$wt_dir/backend:/backend:ro" \
    -v "$build_dir:/build" \
    -v "$m2_dir:/cache/maven" \
    -e MAVEN_OPTS=-Duser.home=/tmp \
    --entrypoint mvn "$DEV_LITE_MAVEN_IMAGE" \
    -B -ntp -o \
    -Dworkspace.build.directory=/build \
    -Dmaven.repo.local=/cache/maven \
    -Daether.syncContext.named.factory=file-lock \
    -Daether.syncContext.named.nameMapper=file-gav \
    -DfailIfNoTests=true \
    -Dsurefire.failIfNoSpecifiedTests=true \
    "-Dtest=${selectors}" \
    test > "$surefire_log" 2>&1; then
    rc=1
  fi
  if (( rc == 0 )) && ! dev_lite_surefire_passed "$surefire_log"; then
    printf 'Dev Lite Surefire log did not confirm passing test run. See %s\n' "$surefire_log" >&2
    rc=1
  fi
  return "$rc"
)

dev_lite_surefire_passed() {
  local log_file="$1"
  [[ -s "$log_file" ]] &&
    grep -Fq 'BUILD SUCCESS' "$log_file" &&
    grep -Eq 'Tests run: [1-9][0-9]*, Failures: 0, Errors: 0, Skipped: 0' "$log_file" &&
    ! grep -Eq 'Tests run: [0-9]+, Failures: [1-9]|Tests run: [0-9]+, Failures: [0-9]+, Errors: [1-9]|Tests run: [0-9]+, Failures: [0-9]+, Errors: [0-9]+, Skipped: [1-9]' "$log_file"
}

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
  dev_lite_tap_passed "$tap"
)

dev_lite_tap_passed() {
  local tap="$1"
  grep -Eq '^# pass [1-9][0-9]*$' "$tap" && grep -qx '# fail 0' "$tap" &&
    ! grep -Eq '^# (skipped|todo|cancelled) [1-9][0-9]*$' "$tap"
}

# Select the latest attempt for this exact candidate, including incomplete attempts.
dev_lite_review_cases() (
  local dir="$1" issue="$2" sha="$3" report cases tap surefire_list surefire_log
  local LC_ALL=C
  shopt -s nullglob
  local -a reports=("$dir"/dev-lite-*-"$sha".json)
  (( ${#reports[@]} )) || return 1
  report="${reports[-1]}"
  cases="${report%-"$sha".json}.test.mjs"
  tap="${report%.json}.tap"
  surefire_list="${report%-"$sha".json}.surefire.txt"
  surefire_log="${report%.json}.surefire.log"
  [[ -s "$cases" && -s "$tap" ]] && dev_lite_tap_passed "$tap" || return 1
  if [[ -s "$surefire_list" ]]; then
    dev_lite_surefire_passed "$surefire_log" || return 1
  fi
  dev_lite_report_ready "$report" "$sha" "gongcao-dev-$issue" || return 1
  printf '%s\n' "$cases"
)

dev_lite_report_ready() {
  "$JQ_BIN" -es --arg head "$2" --arg instance "$3" --arg worktree "${4:-}" '
    length == 1 and (.[0] | .phase == "READY" and .sourceHead == $head
    and ($worktree == "" or .worktree == $worktree)
    and .instance == $instance and .dirty == false
    and .backendChangesPending == false and .frontendDependenciesPending == false)
  ' "$1" >/dev/null
}
