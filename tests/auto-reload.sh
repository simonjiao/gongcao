#!/usr/bin/bash
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/lib/clean-env.sh"

repo_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
fixture="$(mktemp -d)"
trap 'rm -rf "$fixture"' EXIT

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

assert_eq() {
  local want="$1" got="$2" msg="${3:-}"
  if [[ "$want" != "$got" ]]; then
    fail "${msg}: want=$(printf '%q' "$want"), got=$(printf '%q' "$got")"
  fi
}

assert_contains() {
  local hay="$1" needle="$2" msg="${3:-}"
  if [[ "$hay" != *"$needle"* ]]; then
    fail "${msg}: missing $(printf '%q' "$needle") in:\n${hay}"
  fi
}

# ==============================================================================
# 0. 基础语法检查（全部改动脚本）
# ==============================================================================
for f in \
  "$repo_dir/lib/auto-reload.sh" \
  "$repo_dir/lib/workflow-config.sh" \
  "$repo_dir/start-gongcao.sh" \
  "$repo_dir/lib/issue-loop.sh" \
  "$repo_dir/review-loop.sh" \
  "$repo_dir/e2e-loop.sh" \
  "$repo_dir/final-gate-loop.sh" \
  "$repo_dir/release-loop.sh" \
  "$repo_dir/cleanup-merged.sh" \
  "$repo_dir/sync-github.sh"; do
  bash -n "$f" || fail "bash -n failed for $f"
done

# ==============================================================================
# 1. 构建测试用 gongcao 源码 git 仓库
# ==============================================================================
src_repo="$fixture/src-gongcao"
mkdir -p "$src_repo/lib" "$src_repo/projects/acme__demo"
cp "$repo_dir/lib/auto-reload.sh" "$src_repo/lib/"
cp "$repo_dir/lib/workflow-config.sh" "$src_repo/lib/"
cp "$repo_dir/start-gongcao.sh" "$repo_dir/pool-worker.sh" "$src_repo/"

cat > "$src_repo/lib/sample.py" <<'EOF'
def version():
    return "v0.1.0"
EOF

cat > "$src_repo/projects/acme__demo/workflow.env" <<'EOF'
WORKFLOW_PRESET="standard"
DEV_GATE_MODE="none"
EOF

cat > "$src_repo/demo-loop.sh" <<'EOF'
#!/usr/bin/bash
set -euo pipefail
AUTO_RELOAD_ORIG_ARGS=("$@")
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/lib/workflow-config.sh"
source "$SCRIPT_DIR/lib/auto-reload.sh"

REPO_SLUG="acme__demo"
load_project_workflow_config "$REPO_SLUG"

exec {slot_fd}>"$LOCK_FILE"
if ! flock -n "$slot_fd"; then
  printf 'LOCK_CONFLICT pid=%s\n' "$$" >> "$TRACE_LOG"
  exit 9
fi

release_slot_lock() {
  if [[ -n "${slot_fd:-}" ]]; then
    { exec {slot_fd}>&-; } 2>/dev/null || true
    slot_fd=""
  fi
}
AUTO_RELOAD_PRE_EXEC_FN="release_slot_lock"

auto_reload_init "$SCRIPT_DIR"
VERSION_TAG="v0.1.0"

while true; do
  auto_reload_check_and_exec "demo-loop.sh" "${AUTO_RELOAD_ORIG_ARGS[@]}"
  printf 'TICK pid=%s ver=%s gate=%s active=%s args=%s\n' \
    "$$" "$VERSION_TAG" "${DEV_GATE_MODE:-}" "${_AUTO_RELOAD_ACTIVE_TAG:-none}" "${AUTO_RELOAD_ORIG_ARGS[*]:-}" >> "$TRACE_LOG"
  if [[ -f "$STOP_FILE" ]]; then
    break
  fi
  sleep 0.2
done
EOF
chmod +x "$src_repo/demo-loop.sh" "$src_repo/start-gongcao.sh" "$src_repo/pool-worker.sh"

git -C "$src_repo" init -q
git -C "$src_repo" config user.email "test@example.com"
git -C "$src_repo" config user.name "Test"
git -C "$src_repo" add -A
git -C "$src_repo" commit -q -m "v0.1.0"
sha_010="$(git -C "$src_repo" rev-parse HEAD)"
git -C "$src_repo" tag v0.1.0

# 打一个 v0.2.0 与 v0.10.0 验证版本排序与 annotated tag 解包
sed -i 's/VERSION_TAG="v0.1.0"/VERSION_TAG="v0.2.0"/' "$src_repo/demo-loop.sh"
git -C "$src_repo" commit -aq -m "v0.2.0"
sha_020="$(git -C "$src_repo" rev-parse HEAD)"
git -C "$src_repo" tag v0.2.0

sed -i 's/VERSION_TAG="v0.2.0"/VERSION_TAG="v0.10.0"/' "$src_repo/demo-loop.sh"
git -C "$src_repo" commit -aq -m "v0.10.0"
sha_0100="$(git -C "$src_repo" rev-parse HEAD)"
git -C "$src_repo" tag -a v0.10.0 -m "annotated v0.10.0"

source "$repo_dir/lib/auto-reload.sh"

pair="$(auto_reload_resolve_tag "$src_repo" "v*")"
assert_eq "v0.10.0	${sha_0100}" "$pair" "semver sort should pick annotated v0.10.0 over v0.2.0"

# 删掉 v0.10.0 和 v0.2.0，回到只有 v0.1.0
git -C "$src_repo" tag -d v0.10.0 v0.2.0 >/dev/null
pair="$(auto_reload_resolve_tag "$src_repo" "v*")"
assert_eq "v0.1.0	${sha_010}" "$pair" "deleting newer tags should resolve back to v0.1.0"

# 固定移动 tag 模式
git -C "$src_repo" tag -f live "$sha_020"
pair="$(auto_reload_resolve_tag "$src_repo" "live")"
assert_eq "live	${sha_020}" "$pair" "exact tag live should resolve to sha_020"
git -C "$src_repo" tag -f live "$sha_010"
pair="$(auto_reload_resolve_tag "$src_repo" "live")"
assert_eq "live	${sha_010}" "$pair" "moving live tag back should resolve to sha_010"

# ==============================================================================
# 2. 不可变物化 + Bash/Python 语法门禁 + 脏工作区隔离
# ==============================================================================
releases_dir="$fixture/runtime-releases"
# 在源码仓写未提交脏内容，验证物化快照不受影响
printf '# dirty uncommitted change\n' >> "$src_repo/demo-loop.sh"

snap_010="$(auto_reload_materialize "$src_repo" "v0.1.0" "$sha_010" "$releases_dir" "demo-loop.sh")"
[[ -f "${snap_010}/.ready" ]] || fail "snapshot .ready marker missing"
if grep -q 'dirty uncommitted change' "${snap_010}/demo-loop.sh"; then
  fail "materialized snapshot must not include uncommitted working tree changes"
fi
git -C "$src_repo" checkout -- demo-loop.sh

# 构造 Bash 语法错误 tag v0.2.0-bad -> 必须被拦截
git -C "$src_repo" checkout -q "$sha_010"
printf 'if true; then\n' >> "$src_repo/demo-loop.sh"
git -C "$src_repo" commit -aq -m "broken bash"
sha_bad_sh="$(git -C "$src_repo" rev-parse HEAD)"
git -C "$src_repo" tag v0.2.0

if auto_reload_materialize "$src_repo" "v0.2.0" "$sha_bad_sh" "$releases_dir" "demo-loop.sh" 2>"$fixture/bad-sh.err"; then
  fail "broken bash tag must fail materialization"
fi
assert_contains "$(cat "$fixture/bad-sh.err")" "Bash 语法错误" "bad bash error message"

# 构造 Python 语法错误 tag -> 必须被拦截且不生成 __pycache__
git -C "$src_repo" checkout -q "$sha_010"
printf 'def broken(:\n' > "$src_repo/lib/sample.py"
git -C "$src_repo" commit -aq -m "broken py"
sha_bad_py="$(git -C "$src_repo" rev-parse HEAD)"
git -C "$src_repo" tag v0.2.1

if auto_reload_materialize "$src_repo" "v0.2.1" "$sha_bad_py" "$releases_dir" "demo-loop.sh" 2>"$fixture/bad-py.err"; then
  fail "broken python tag must fail materialization"
fi
assert_contains "$(cat "$fixture/bad-py.err")" "Python 语法错误" "bad python error message"
[[ ! -d "$src_repo/lib/__pycache__" ]] || fail "must not create __pycache__"
git -C "$src_repo" tag -d v0.2.0 v0.2.1 >/dev/null

# ==============================================================================
# 3. 真实运行中循环空闲边界热重载：
#    v0.1.0 -> 跳过坏 tag v0.2.0 -> 升级有效 tag v0.3.0（同 PID + 锁释放续占 + 新 workflow.env 生效）-> 删 tag 自动回滚 v0.1.0
# ==============================================================================
trace_log="$fixture/trace.log"
activity_log="$fixture/activity.log"
lock_file="$fixture/demo.lock"
stop_file="$fixture/stop"
: > "$trace_log"
: > "$activity_log"

GONGCAO_SOURCE_DIR="$src_repo" \
GONGCAO_RELEASES_DIR="$releases_dir" \
GONGCAO_RELOAD_MANAGED=1 \
GONGCAO_ACTIVE_TAG="v0.1.0" \
GONGCAO_ACTIVE_SHA="$sha_010" \
AUTO_RELOAD_ENABLED=1 \
AUTO_RELOAD_TAG="v*" \
ACTIVITY_LOG="$activity_log" \
TRACE_LOG="$trace_log" \
LOCK_FILE="$lock_file" \
STOP_FILE="$stop_file" \
  bash "${snap_010}/demo-loop.sh" arg-one arg-two >"$fixture/loop.out" 2>&1 &
loop_pid=$!

wait_for_pattern() {
  local file="$1" pat="$2" tries=50
  while (( tries > 0 )); do
    if grep -Fq "$pat" "$file" 2>/dev/null; then
      return 0
    fi
    sleep 0.1
    tries=$((tries - 1))
  done
  printf -- '--- trace.log ---\n%s\n--- loop.out ---\n%s\n' "$(cat "$trace_log")" "$(cat "$fixture/loop.out")" >&2
  fail "timeout waiting for pattern: $pat in $file"
}

wait_for_pattern "$trace_log" "pid=${loop_pid} ver=v0.1.0 gate=none active=v0.1.0 args=arg-one arg-two"

# 3a. 打一个坏 tag v0.2.0：循环必须告警跳过并维持 v0.1.0 运行
git -C "$src_repo" tag v0.2.0 "$sha_bad_sh"
wait_for_pattern "$activity_log" "跳过无效 tag v0.2.0"
kill -0 "$loop_pid" 2>/dev/null || fail "loop died after invalid tag"

# 3b. 提交并打一个有效 tag v0.3.0（同时修改 workflow.env 中的 DEV_GATE_MODE=hook）
git -C "$src_repo" checkout -q "$sha_010"
sed -i 's/VERSION_TAG="v0.1.0"/VERSION_TAG="v0.3.0"/' "$src_repo/demo-loop.sh"
sed -i 's/DEV_GATE_MODE="none"/DEV_GATE_MODE="hook"/' "$src_repo/projects/acme__demo/workflow.env"
git -C "$src_repo" commit -aq -m "v0.3.0"
sha_030="$(git -C "$src_repo" rev-parse HEAD)"
git -C "$src_repo" tag v0.3.0

wait_for_pattern "$trace_log" "pid=${loop_pid} ver=v0.3.0 gate=hook active=v0.3.0 args=arg-one arg-two"
if grep -Fq "LOCK_CONFLICT" "$trace_log"; then
  fail "pre-exec lock release failed: LOCK_CONFLICT observed"
fi
assert_contains "$(cat "$activity_log")" "重载 v0.1.0" "activity log should record reload"

# 3c. 删除 v0.3.0 和 v0.2.0 -> 自动回滚到 v0.1.0（且 workflow.env 也恢复为 gate=none）
git -C "$src_repo" tag -d v0.3.0 v0.2.0 >/dev/null
# 先截断 trace，确保回滚后的新 tick 确实来自回滚后
: > "$trace_log"
wait_for_pattern "$trace_log" "pid=${loop_pid} ver=v0.1.0 gate=none active=v0.1.0 args=arg-one arg-two"

: > "$stop_file"
wait "$loop_pid" || fail "demo loop exited non-zero"

# ==============================================================================
# 4. start-gongcao.sh 以 tag 快照启动 & AUTO_RELOAD_ENABLED=0 禁用回退
# ==============================================================================
mkdir -p "$fixture/tmux-bin" "$fixture/gc-home/agy"
cat > "$fixture/tmux-bin/tmux" <<'EOF'
#!/usr/bin/bash
set -euo pipefail
case "${1:-}" in
  has-session) exit 1 ;;
  *) printf '%s\n' "$*" >> "$TMUX_LOG" ;;
esac
EOF
chmod +x "$fixture/tmux-bin/tmux"

cat > "$fixture/fleet-demo.json" <<'EOF'
{
  "max_online_projects": 3,
  "global_max_agents": 3,
  "projects": [
    { "repo": "acme/demo", "enabled": true }
  ]
}
EOF

TMUX_LOG="$fixture/tmux-tag.log" \
  PATH="$fixture/tmux-bin:$PATH" \
  GONGCAO_HOME="$fixture/gc-home" \
  FLEET_CONFIG="$fixture/fleet-demo.json" \
  WORKFLOW_PRESET="standard" \
  bash "$src_repo/start-gongcao.sh" start >"$fixture/start-tag.out"

assert_contains "$(cat "$fixture/start-tag.out")" "运行版本 : v0.1.0 (${sha_010:0:7}) | auto_reload=1 (tag=v*)" "start summary should show active tag"
assert_contains "$(cat "$fixture/tmux-tag.log")" "${fixture}/gc-home/runtime-releases/v0.1.0-${sha_010:0:12}/pool-worker.sh" "panes should launch from materialized tag snapshot"
assert_contains "$(cat "$fixture/tmux-tag.log")" "GONGCAO_RELOAD_MANAGED=1" "panes should carry GONGCAO_RELOAD_MANAGED=1"
assert_contains "$(cat "$fixture/tmux-tag.log")" "GONGCAO_ACTIVE_TAG=v0.1.0" "panes should carry GONGCAO_ACTIVE_TAG"

mkdir -p "$fixture/gc-home-off/agy"
TMUX_LOG="$fixture/tmux-off.log" \
  PATH="$fixture/tmux-bin:$PATH" \
  GONGCAO_HOME="$fixture/gc-home-off" \
  FLEET_CONFIG="$fixture/fleet-demo.json" \
  AUTO_RELOAD_ENABLED=0 \
  WORKFLOW_PRESET="standard" \
  bash "$src_repo/start-gongcao.sh" start >"$fixture/start-off.out"

assert_contains "$(cat "$fixture/start-off.out")" "运行版本 : working-tree | auto_reload=0" "disabled mode should run working-tree"
assert_contains "$(cat "$fixture/tmux-off.log")" "${src_repo}/pool-worker.sh" "disabled mode should launch directly from source repo"

printf 'PASS: auto-reload.sh all checks succeeded!\n'
