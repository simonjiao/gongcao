#!/usr/bin/bash
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/lib/clean-env.sh"

repo_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
fixture="$(mktemp -d)"
tmux_tmp="$(mktemp -d /tmp/gwc.XXXXXX)"
cleanup() { TMUX_TMPDIR="$tmux_tmp" tmux kill-server 2>/dev/null || true; rm -rf -- "$fixture" "$tmux_tmp"; }
trap cleanup EXIT
mkdir -p "$fixture/bin" "$fixture/home/state/acme__demo/e2e/pr-9"

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
assert_eq() { [[ "$1" == "$2" ]] || fail "${3:-mismatch}: want=[$1] got=[$2]"; }
assert_contains() { [[ "$1" == *"$2"* ]] || fail "${3:-missing}: [$2] not in:\n$1"; }
assert_not_contains() { [[ "$1" != *"$2"* ]] || fail "${3:-unexpected}: [$2] in:\n$1"; }

bash -n "$repo_dir/start-watch-cron.sh" || fail "bash -n failed"

if ! command -v tmux >/dev/null 2>&1; then
  cat > "$fixture/bin/tmux" <<'EOF'
#!/usr/bin/bash
d="$TMUX_TMPDIR/sessions"; mkdir -p "$d"
case "${1:-}" in
  new-session) : > "$d/$4" ;;
  kill-session) rm -f "$d/${3#=}" ;;
  kill-server) rm -rf "$d" ;;
  list-sessions) ls -1 "$d" 2>/dev/null || exit 1 ;;
  has-session) t="${3:-}"; [[ "$t" == =* ]] && [[ -f "$d/${t#=}" ]] && exit 0; compgen -G "$d/${t}*" >/dev/null ;;
esac
EOF
fi
printf '#!/usr/bin/bash\nexit 0\n' > "$fixture/bin/gh"
printf '#!/usr/bin/bash\nprintf "%%s\\n" "$*" >> "$MOCK_DIR/codex.calls"\n' > "$fixture/bin/codex"
chmod +x "$fixture/bin/"*

export MOCK_DIR="$fixture" TMUX_TMPDIR="$tmux_tmp" PATH="$fixture/bin:$PATH"
script="$repo_dir/start-watch-cron.sh" state_root="$fixture/home/state/acme__demo"
activity_log="$state_root/activity.log"
printf '[2026-12-17 07:00:00] [dev] Issue #12 -> agy:in-review\n' > "$activity_log"
printf '2\n' > "$state_root/e2e/pr-9/crash_count.txt"

# 1. 统一池 gongcao 运行：json / prompt / guide / check
tmux new-session -d -s gongcao "sleep 60"
assert_eq "gongcao" "$(tmux list-sessions -F '#{session_name}')" "precondition pool-only"
json_out="$("$script" acme/demo json --gongcao-home "$fixture/home" --cron "*/10 * * * *" --exclude-issues "405, #422")"
jq -e --arg sr "$state_root" --arg al "$activity_log" \
  '.repo=="acme/demo" and .paths.tmux_session=="gongcao" and .paths.state_root==$sr and .paths.activity_log==$al and .cron_expression=="*/10 * * * *" and .excluded_issues==[405,422]' \
  <<<"$json_out" >/dev/null || fail "json fields mismatch: $json_out"
assert_not_contains "$json_out" "gongcao-acme__demo" "json no legacy session"

prompt_out="$("$script" acme/demo prompt --gongcao-home "$fixture/home" --exclude-issues "405,422" --extra-note "收尾恢复默认配置")"
for want in "关联 tmux 会话：gongcao" "本地状态目录：${state_root}" "主事件日志：${activity_log}" "#405, #422" "收尾恢复默认配置"; do
  assert_contains "$prompt_out" "$want" "prompt field"
done
assert_not_contains "$prompt_out" "gongcao-acme__demo" "prompt no legacy session"

guide_out="$("$script" acme/demo guide --gongcao-home "$fixture/home" --cron "*/7 * * * *" --exclude-issues 405)"
assert_contains "$guide_out" "tmux 会话       : gongcao" "guide unified session"
assert_not_contains "$guide_out" "兼容提示" "guide clean without legacy"
check_out="$("$script" acme/demo check --gongcao-home "$fixture/home" --exclude-issues 405 --lines 5)"
for want in "tmux 会话    : gongcao" "状态目录     : ${state_root}" "Issue #12 -> agy:in-review" "pr-9/crash_count.txt = 2"; do
  assert_contains "$check_out" "$want" "check field"
done
assert_not_contains "$check_out" "兼容提示" "check clean without legacy"

# 2. 共存 / 仅历史会话(a) / 仅前缀冲突会话(b)（真实 tmux 隔离验证）
tmux new-session -d -s gongcao-acme__demo "sleep 60"
guide_both="$("$script" acme/demo guide --gongcao-home "$fixture/home")"
assert_contains "$guide_both" $'tmux 会话       : gongcao\n兼容提示        : 检测到历史单项目会话 gongcao-acme__demo 仍在运行（统一池会话 gongcao 已运行' "guide legacy+pool"
assert_contains "$guide_both" $'\n状态目录        : '"$state_root" "guide state_root own line"

tmux kill-session -t "=gongcao"
assert_eq "gongcao-acme__demo" "$(tmux list-sessions -F '#{session_name}')" "precondition legacy-only"
for sub in guide check; do
  out="$("$script" acme/demo "$sub" --gongcao-home "$fixture/home")"
  assert_contains "$out" "统一池会话 gongcao 当前未运行，但检测到历史单项目会话 gongcao-acme__demo 仍在运行" "$sub legacy-only"
  assert_not_contains "$out" "统一池会话 gongcao 已运行" "$sub legacy-only no false pool"
done

tmux new-session -d -s gongcao-acme__demo2 "sleep 60"
tmux kill-session -t "=gongcao-acme__demo"
assert_eq "gongcao-acme__demo2" "$(tmux list-sessions -F '#{session_name}')" "precondition prefix-collision"
for sub in guide check; do
  out="$("$script" acme/demo "$sub" --gongcao-home "$fixture/home")"
  assert_not_contains "$out" "兼容提示" "$sub prefix-collision no notice"
  assert_not_contains "$out" "gongcao-acme__demo" "$sub prefix-collision no target legacy"
done

# 3. codex-check 既有参数行为不受影响
codex_out="$(CODEX_THREAD_ID=thread-123 "$script" acme/demo codex-check --gongcao-home "$fixture/home" --exclude-issues 405)"
assert_contains "$codex_out" "WATCH_QUEUE_EMPTY" "codex-check empty queue"
assert_contains "$(cat "$fixture/codex.calls")" "--thread thread-123" "codex-check thread id"
printf 'PASS: start-watch-cron.sh tests succeeded!\n'
