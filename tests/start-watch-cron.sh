#!/usr/bin/bash
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/lib/clean-env.sh"

repo_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
fixture="$(mktemp -d)"
trap 'rm -rf -- "$fixture"' EXIT
mkdir -p "$fixture/bin" "$fixture/home/state/acme__demo/e2e/pr-9" "$fixture/tmux"

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
assert_eq() { [[ "$1" == "$2" ]] || fail "${3:-mismatch}: want=[$1] got=[$2]"; }
assert_contains() { [[ "$1" == *"$2"* ]] || fail "${3:-missing}: [$2] not in:\n$1"; }
assert_not_contains() { [[ "$1" != *"$2"* ]] || fail "${3:-unexpected}: [$2] in:\n$1"; }

bash -n "$repo_dir/start-watch-cron.sh" || fail "bash -n failed"

printf '#!/usr/bin/bash\n[[ "${1:-}" == "has-session" && "${2:-}" == "-t" && -f "$MOCK_TMUX_DIR/${3:-}" ]]\n' > "$fixture/bin/tmux"
printf '#!/usr/bin/bash\nexit 0\n' > "$fixture/bin/gh"
printf '#!/usr/bin/bash\nprintf "%%s\\n" "$*" >> "$MOCK_DIR/codex.calls"\n' > "$fixture/bin/codex"
chmod +x "$fixture/bin/"*

export MOCK_DIR="$fixture" MOCK_TMUX_DIR="$fixture/tmux" PATH="$fixture/bin:$PATH"
script="$repo_dir/start-watch-cron.sh"
state_root="$fixture/home/state/acme__demo"
activity_log="$state_root/activity.log"
printf '[2026-12-17 07:00:00] [dev] Issue #12 -> agy:in-review\n' > "$activity_log"
printf '2\n' > "$state_root/e2e/pr-9/crash_count.txt"
: > "$fixture/tmux/gongcao"

# 1. json 模式：统一池 tmux_session=gongcao，保留项目状态路径与既有参数
json_out="$("$script" acme/demo json --gongcao-home "$fixture/home" --cron "*/10 * * * *" --exclude-issues "405, #422")"
assert_eq "gongcao" "$(jq -r '.paths.tmux_session' <<<"$json_out")" "json paths.tmux_session"
assert_eq "acme/demo" "$(jq -r '.repo' <<<"$json_out")" "json repo"
assert_eq "$state_root" "$(jq -r '.paths.state_root' <<<"$json_out")" "json state_root"
assert_eq "$activity_log" "$(jq -r '.paths.activity_log' <<<"$json_out")" "json activity_log"
assert_eq "*/10 * * * *" "$(jq -r '.cron_expression' <<<"$json_out")" "json cron"
assert_eq "[405,422]" "$(jq -c '.excluded_issues' <<<"$json_out")" "json excluded_issues"
assert_not_contains "$json_out" "gongcao-acme__demo" "json must not reference legacy session"

# 2. prompt 模式：输出统一池会话并保留项目维度定位与附加参数
prompt_out="$("$script" acme/demo prompt --gongcao-home "$fixture/home" --exclude-issues "405,422" --extra-note "收尾恢复默认配置")"
assert_contains "$prompt_out" "关联 tmux 会话：gongcao" "prompt unified session"
assert_contains "$prompt_out" "本地状态目录：${state_root}" "prompt state_root"
assert_contains "$prompt_out" "主事件日志：${activity_log}" "prompt activity_log"
assert_contains "$prompt_out" "#405, #422" "prompt excluded issues"
assert_contains "$prompt_out" "收尾恢复默认配置" "prompt extra note"
assert_not_contains "$prompt_out" "gongcao-acme__demo" "prompt must not reference legacy session"

# 3. guide 与 check 模式：统一池干净输出，及历史会话存在时的兼容提示
guide_out="$("$script" acme/demo guide --gongcao-home "$fixture/home" --cron "*/7 * * * *" --exclude-issues 405)"
assert_contains "$guide_out" "tmux 会话       : gongcao" "guide unified session"
assert_not_contains "$guide_out" "gongcao-acme__demo" "guide clean without legacy session"

check_out="$("$script" acme/demo check --gongcao-home "$fixture/home" --exclude-issues 405 --lines 5)"
assert_contains "$check_out" "tmux 会话    : gongcao" "check unified session"
assert_contains "$check_out" "状态目录     : ${state_root}" "check state_root"
assert_contains "$check_out" "Issue #12 -> agy:in-review" "check activity tail"
assert_contains "$check_out" "pr-9/crash_count.txt = 2" "check crash_count"
assert_not_contains "$check_out" "gongcao-acme__demo" "check clean without legacy session"

: > "$fixture/tmux/gongcao-acme__demo"
guide_both="$("$script" acme/demo guide --gongcao-home "$fixture/home")"
assert_contains "$guide_both" $'tmux 会话       : gongcao\n兼容提示        : 检测到历史单项目会话 gongcao-acme__demo 仍在运行（统一池会话 gongcao 已运行' "guide legacy+pool hint"
assert_contains "$guide_both" $'\n状态目录        : '"$state_root" "guide keeps state_root on its own line"

rm -f "$fixture/tmux/gongcao"
check_legacy="$("$script" acme/demo check --gongcao-home "$fixture/home")"
assert_contains "$check_legacy" "tmux 会话    : gongcao" "check legacy keeps unified session"
assert_contains "$check_legacy" "兼容提示     : 统一池会话 gongcao 当前未运行，但检测到历史单项目会话 gongcao-acme__demo" "check legacy-only hint"

# 4. codex-check 既有参数行为不被破坏
codex_out="$(CODEX_THREAD_ID=thread-123 "$script" acme/demo codex-check --gongcao-home "$fixture/home" --exclude-issues 405)"
assert_contains "$codex_out" "WATCH_QUEUE_EMPTY" "codex-check empty queue signal"
assert_contains "$(cat "$fixture/codex.calls")" "--thread thread-123" "codex-check forwards thread id"

printf 'PASS: start-watch-cron.sh tests succeeded!\n'
