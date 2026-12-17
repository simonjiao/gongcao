#!/usr/bin/bash
set -euo pipefail

# ==============================================================================
# gongcao 巡检 Cron Job 启动脚本与 Agent 可读规范 (start-watch-cron.sh)
# ==============================================================================
#
# [AGENT RUNBOOK — 供任意 AI Agent 阅读并执行]
# 如果用户要求你“阅读并执行本脚本以启动 gongcao 巡检 cron job”，请按以下步骤操作：
#
# 1. 确定目标仓库与可选参数：
#    - 必需：<owner/repo>（例如 simonjiao/airdb）
#    - 可选：--cron "*/5 * * * *"、--exclude-issues "405"、--extra-note "..."
#
# 2. 生成标准化调度参数（推荐 json 模式，或直接 prompt 模式）：
#      ./start-watch-cron.sh <owner/repo> json [--cron "*/5 * * * *"] [--exclude-issues "405"]
#
# 3. 调用当前 Agent 运行时的定时任务 / Cron 工具注册周期巡检：
#    使用 json.cron_expression 和 json.prompt，并按配置处理自动取消、运行次数等选项。
#    每次触发先在本地运行 lib/watch-events.py --repo OWNER/REPO LOG CURSOR COMMAND [ARG ...]。
#    LOG 为 activity.log，CURSOR 为本巡检专用的游标文件。无新事件只写一行日志；
#    有新事件时才调用 COMMAND，其标准输入为新增记录，成功退出后推进游标。
#    COMMAND 负责把巡检 prompt 和新增记录交给选定的 Agent；Codex 使用下述 codex-check 将新增告警发送到当前对话。
#    antigravity_schedule_args 是 Antigravity 专用参数映射；按时直接触发模型会产生空闲轮次开销。
#    当前环境缺少调度能力时说明限制；切换 Agent 前先与用户确认。
#
# 4. 启动后立即做一次低开销基线确认：
#    - 优先直接读取 json.activity_log（如使用 read_file 工具）查看最新状态；
#    - 仅在用户明确要求核对全量队列或发现异常时，再执行 `./start-watch-cron.sh <owner/repo> check --with-gh`。
#
# 5. 巡检红线（务必在每次触发时严格遵守）：
#    - 无新增 agy:blocked 时不做多余命令操作，仅输出一行简短状态汇报；
#    - 发现 agy:blocked 时严禁代跑 Dev/Test/git push/E2E，严禁削弱测试断言或安全门禁；
#    - 仅通过 workflow 控制面手段解阻（修 gongcao 脚本/prompt/hook、清状态计数、恢复 session、
#      发 Owner 裁决/指引评论、切换 agy:* label）；外部环境阻塞（如 RDP 断开）直接提醒用户。
# ==============================================================================

SCRIPT_DIR="$(cd -- "$([[ "${BASH_SOURCE[0]}" == */* ]] && printf '%s' "${BASH_SOURCE[0]%/*}" || printf '.')" && pwd)"
SEARCH_PATH="${PATH}:/home/linuxbrew/.linuxbrew/bin:/usr/local/bin:/usr/bin:/bin:${HOME}/.local/bin"

usage() {
  cat >&2 <<'EOF'
用法:
  start-watch-cron.sh <owner/repo> [guide|prompt|json|check|codex-check] [选项]

子命令:
  guide    (默认) 输出供其他 Agent 阅读并启动 cron job 的完整调用规范与渲染后的 Prompt
  prompt   仅输出渲染后的巡检 Prompt 纯文本（便于直接传入 schedule / cron 工具）
  json     输出机器可读的 JSON（包含 cron_expression、exact_timing、paths、prompt 等）
  codex-check  通过 CODEX_THREAD_ID 将新增阻塞或无人持锁告警送入指定对话
  check    执行一次只读快照检查（读取 activity.log 尾部与本地 crash_count；加 --with-gh 核对 GitHub）

选项:
  --cron <expr>              5 字段 cron 表达式（默认: "*/5 * * * *"）
  --exclude-issues <list>    逗号分隔的忽略 Issue 编号，如 "405" 或 "405,422"（默认: 空）
  --gongcao-home <dir>       gongcao 数据根目录（默认: ${GONGCAO_HOME:-~/.gongcao}）
  --no-auto-cancel           队列清零后不自动取消 cron job（默认自动取消）
  --daemon                   将 is_daemon 设为 true（默认: false）
  --exact-timing             将 exact_timing 设为 true（默认: false，推荐保留 jitter）
  --max-iterations <n>       最大触发次数（正整数；默认 0 表示不限）
  --extra-note <text>        追加一条巡检附加规则/临时收尾动作（可重复指定）
  --lines <n>                仅用于 check：显示 activity.log 尾部行数（默认: 20）
  --with-gh                  仅用于 check：额外查询 GitHub open PR 与 agy:* 受管 Issue
  -h, --help                 显示帮助

示例:
  # 1. 输出完整 Agent 执行指南 + Prompt（供其他 Agent 直接阅读执行）
  ./start-watch-cron.sh simonjiao/airdb --exclude-issues 405

  # 2. 输出结构化 JSON 供 Agent 解析后直接调用 schedule 工具
  ./start-watch-cron.sh simonjiao/airdb json --cron "*/5 * * * *" --exclude-issues 405

  # 3. 附带临时收尾规则（例如 PR 过 E2E 后把临时超时恢复默认值）
  ./start-watch-cron.sh simonjiao/airdb prompt \
    --exclude-issues 405 \
    --extra-note "当 PR #559 通过 E2E 且 e2e.1 空闲时，将临时 CODEX_TIMEOUT=90m 恢复为默认 40m"

  # 4. 执行一次只读本地 + GitHub 快照检查
  ./start-watch-cron.sh simonjiao/airdb check --exclude-issues 405 --with-gh
EOF
}

REPO_ARG="${REPO:-}"
ACTION=""
CRON_EXPR="${WATCH_CRON_EXPR:-*/5 * * * *}"
GONGCAO_HOME="${GONGCAO_HOME:-${HOME}/.gongcao}"
EXCLUDED_ISSUES="${WATCH_EXCLUDE_ISSUES:-}"
AUTO_CANCEL=1
IS_DAEMON=0
EXACT_TIMING=0
MAX_ITERATIONS=0
CHECK_LINES=20
WITH_GH=0
declare -a EXTRA_NOTES=()

while (( $# > 0 )); do
  case "$1" in
    -h|--help)
      usage
      exit 0
      ;;
    guide|prompt|json|check|codex-check)
      if [[ -n "$ACTION" ]]; then
        printf '错误：重复指定子命令 %s（已指定 %s）\n' "$1" "$ACTION" >&2
        exit 2
      fi
      ACTION="$1"
      shift
      ;;
    --cron)
      [[ $# -ge 2 ]] || { printf '错误：--cron 需要参数\n' >&2; exit 2; }
      CRON_EXPR="$2"
      shift 2
      ;;
    --exclude-issues)
      [[ $# -ge 2 ]] || { printf '错误：--exclude-issues 需要参数\n' >&2; exit 2; }
      EXCLUDED_ISSUES="$2"
      shift 2
      ;;
    --gongcao-home)
      [[ $# -ge 2 ]] || { printf '错误：--gongcao-home 需要参数\n' >&2; exit 2; }
      GONGCAO_HOME="$2"
      shift 2
      ;;
    --no-auto-cancel)
      AUTO_CANCEL=0
      shift
      ;;
    --daemon)
      IS_DAEMON=1
      shift
      ;;
    --exact-timing)
      EXACT_TIMING=1
      shift
      ;;
    --max-iterations)
      [[ $# -ge 2 ]] || { printf '错误：--max-iterations 需要参数\n' >&2; exit 2; }
      [[ "$2" =~ ^[0-9]+$ ]] || { printf '错误：--max-iterations 必须为非负整数\n' >&2; exit 2; }
      MAX_ITERATIONS="$2"
      shift 2
      ;;
    --extra-note)
      [[ $# -ge 2 ]] || { printf '错误：--extra-note 需要参数\n' >&2; exit 2; }
      EXTRA_NOTES+=("$2")
      shift 2
      ;;
    --lines)
      [[ $# -ge 2 ]] || { printf '错误：--lines 需要参数\n' >&2; exit 2; }
      [[ "$2" =~ ^[0-9]+$ ]] && (( "$2" > 0 )) || { printf '错误：--lines 必须为正整数\n' >&2; exit 2; }
      CHECK_LINES="$2"
      shift 2
      ;;
    --with-gh)
      WITH_GH=1
      shift
      ;;
    --*)
      printf '错误：未知选项 %s\n' "$1" >&2
      usage
      exit 2
      ;;
    *)
      if [[ -z "$REPO_ARG" ]]; then
        REPO_ARG="$1"
      else
        printf '错误：多余的位置参数 %s\n' "$1" >&2
        usage
        exit 2
      fi
      shift
      ;;
  esac
done

ACTION="${ACTION:-guide}"

if [[ -z "$REPO_ARG" || "$REPO_ARG" != */* ]]; then
  printf '错误：请提供有效的 <owner/repo>（例如 simonjiao/airdb）\n\n' >&2
  usage
  exit 2
fi

# 校验 5 字段 cron 表达式基本形态
read -r -a _cron_fields <<<"$CRON_EXPR"
if (( ${#_cron_fields[@]} != 5 )); then
  printf '错误：--cron 必须为标准 5 字段 cron 表达式，当前为: %s\n' "$CRON_EXPR" >&2
  exit 2
fi

# 归一化排除 Issue 列表（去掉 # 和空白，仅保留正整数）
declare -a EXCLUDED_LIST=()
EXCLUDED_DISPLAY=""
if [[ -n "$EXCLUDED_ISSUES" ]]; then
  IFS=',' read -r -a _raw_ex <<<"$EXCLUDED_ISSUES"
  for _item in "${_raw_ex[@]}"; do
    _clean="${_item//[[:space:]#]/}"
    [[ -z "$_clean" ]] && continue
    if [[ ! "$_clean" =~ ^[0-9]+$ ]]; then
      printf '错误：--exclude-issues 包含无效 Issue 编号: %s\n' "$_item" >&2
      exit 2
    fi
    EXCLUDED_LIST+=("$_clean")
  done
  if (( ${#EXCLUDED_LIST[@]} > 0 )); then
    EXCLUDED_DISPLAY="$(printf '#%s, ' "${EXCLUDED_LIST[@]}")"
    EXCLUDED_DISPLAY="${EXCLUDED_DISPLAY%, }"
  fi
fi

# 与 start-gongcao.sh 保持一致：项目状态按 REPO_SLUG 隔离，tmux 运行时统一为 gongcao 会话
REPO_SLUG="${REPO_ARG//\//__}"
REPO_SLUG="${REPO_SLUG//[^a-zA-Z0-9._-]/_}"
POOL_SESSION_NAME="gongcao"
LEGACY_SESSION_NAME="gongcao-${REPO_SLUG}"
SESSION_NAME="$POOL_SESSION_NAME"
STATE_ROOT="${GONGCAO_HOME}/state/${REPO_SLUG}"
ACTIVITY_LOG="${STATE_ROOT}/activity.log"
E2E_HOOK_DIR="${GONGCAO_HOME}/e2e"
HOT_RESTART_SCRIPT="${SCRIPT_DIR}/hot-restart-pane.sh"

legacy_tmux_session_notice() {
  local tmux_bin="" s="" has_pool=0 has_legacy=0
  tmux_bin="$(PATH="$SEARCH_PATH" type -P tmux 2>/dev/null || true)"
  [[ -n "$tmux_bin" ]] || return 0
  while IFS= read -r s; do
    [[ "$s" == "$POOL_SESSION_NAME" ]] && has_pool=1
    [[ "$s" == "$LEGACY_SESSION_NAME" ]] && has_legacy=1
  done < <("$tmux_bin" list-sessions -F '#{session_name}' 2>/dev/null || true)
  if (( has_legacy == 1 )); then
    if (( has_pool == 1 )); then
      printf '检测到历史单项目会话 %s 仍在运行（统一池会话 %s 已运行，建议执行 %s/start-gongcao.sh reload 清理）' \
        "$LEGACY_SESSION_NAME" "$POOL_SESSION_NAME" "$SCRIPT_DIR"
    else
      printf '统一池会话 %s 当前未运行，但检测到历史单项目会话 %s 仍在运行（建议执行 %s/start-gongcao.sh reload 切换）' \
        "$POOL_SESSION_NAME" "$LEGACY_SESSION_NAME" "$SCRIPT_DIR"
    fi
  fi
}

render_prompt() {
  local exclude_clause=""
  if [[ -n "$EXCLUDED_DISPLAY" ]]; then
    exclude_clause="（忽略历史排除清单：${EXCLUDED_DISPLAY}）"
  fi

  local auto_cancel_clause=""
  if (( AUTO_CANCEL == 1 )); then
    auto_cancel_clause="当所有 open 受管 PR 均已合并/关闭，且经 GitHub 核对确认无其他在途 agy:* 受管 Issue${exclude_clause}时，自动取消本 cron schedule 并向用户输出简洁的最终汇总。"
  else
    auto_cancel_clause="当所有 open 受管 PR 均已合并/关闭时保持常驻巡检，不做额外操作，仅汇报当前队列空闲。"
  fi

  cat <<EOF
定期巡检 ${REPO_ARG} 所有 open 状态的 PR 与在途受管 Issue（agy:*）${exclude_clause}。
本地状态目录：${STATE_ROOT}
主事件日志：${ACTIVITY_LOG}
关联 tmux 会话：${SESSION_NAME}
宿主机 E2E hook 目录：${E2E_HOOK_DIR}（${REPO_SLUG}.*.sh）
gongcao 仓库目录：${SCRIPT_DIR}

执行步骤与纪律：
1. 【低开销本地优先】每次触发先直接读取本地 ${ACTIVITY_LOG} 尾部增量（优先使用文件读取工具，避免不必要的终端命令或权限弹窗）；仅在发现新增 agy:blocked、疑似卡死、或所有在途 PR 已合入需要收尾核对时，再查询 GitHub（gh pr list / gh issue list）。
   - 收到无人处理的 agy:in-progress 事件时，复核 Issue 仍开放且标签未变，检查对应 Issue 锁及关联 PR。已有 worker 或 PR 正在推进则记录现状；确认开发中断且应继续时，将 agy:in-progress 改回 agy:todo，由 Dev worker 重新领取，并报告处理结果。
2. 【正常推进零打扰】若无无人处理事件、无新增 agy:blocked 且无需收尾核对，不做额外排查或命令操作，仅输出一行简短状态汇报（包含时间、当前在途 PR/Issue 阶段或最新 activity.log 进展）。
3. 【agy:blocked 根因定位与控制面解阻】若任意 open PR 或在途受管 Issue 出现 agy:blocked：
   - 先读本地日志定位根因：${STATE_ROOT}/e2e/pr-*/、${STATE_ROOT}/reviews/pr-*/、${STATE_ROOT}/final-gate/pr-*/、${STATE_ROOT}/sessions/issue-*/、${STATE_ROOT}/releases/，必要时再查 GitHub PR/Issue 评论。
   - 严禁直接替代 gongcao workflow 执行业务代码修改、手工跑测试、git push 或代跑 E2E；严禁削弱合法测试断言、安全门禁或验收标准。
   - 仅通过 workflow 控制面手段推动流水线自行恢复流转：修正 gongcao 规则/prompt/脚本或宿主机 hook（${E2E_HOOK_DIR}/${REPO_SLUG}.*.sh）、恢复中断的 session 状态或清理误触的 crash_count.txt、补充 Owner 裁决/指引评论、或切换 GitHub agy:* label 重新入队。
   - 重载或重启统一池 ${SESSION_NAME} 的 tmux 面板时必须确认目标面板处于安全空闲边界（优先使用 ${HOT_RESTART_SCRIPT}），切勿粗暴打断正在执行任意项目任务的 worker。
   - 若属外部环境阻塞（例如远端测试机 RDP 断开、外部镜像持续不可用、账号配额/鉴权失效需人工介入），停止盲目重试并明确提醒用户处理。
4. 【环境安全红线】不得触碰远端/宿主机生产或共享容器，不得执行 docker prune，不得对 QA 临时目录执行 rm -rf；如必须执行多步外部命令，尽量合并减少重复授权。
5. 【收尾与退出】若巡检期间曾对面板做过临时参数覆盖（如临时调大 CODEX_TIMEOUT），在目标任务通过且对应面板空闲后恢复默认值。${auto_cancel_clause}
EOF

  if (( ${#EXTRA_NOTES[@]} > 0 )); then
    printf '\n附加约定：\n'
    local idx=1
    for _note in "${EXTRA_NOTES[@]}"; do
      printf '%d. %s\n' "$idx" "$_note"
      idx=$((idx + 1))
    done
  fi
}

render_json() {
  local prompt_text=""
  prompt_text="$(render_prompt)"

  local py_bin="" jq_bin=""
  py_bin="$(PATH="$SEARCH_PATH" type -P python3 2>/dev/null || true)"
  jq_bin="$(PATH="$SEARCH_PATH" type -P jq 2>/dev/null || true)"

  if [[ -n "$py_bin" ]]; then
    WATCH_REPO="$REPO_ARG" \
    WATCH_REPO_SLUG="$REPO_SLUG" \
    WATCH_CRON_EXPR="$CRON_EXPR" \
    WATCH_EXACT_TIMING="$EXACT_TIMING" \
    WATCH_IS_DAEMON="$IS_DAEMON" \
    WATCH_MAX_ITERATIONS="$MAX_ITERATIONS" \
    WATCH_AUTO_CANCEL="$AUTO_CANCEL" \
    WATCH_GONGCAO_HOME="$GONGCAO_HOME" \
    WATCH_GONGCAO_DIR="$SCRIPT_DIR" \
    WATCH_STATE_ROOT="$STATE_ROOT" \
    WATCH_ACTIVITY_LOG="$ACTIVITY_LOG" \
    WATCH_E2E_HOOK_DIR="$E2E_HOOK_DIR" \
    WATCH_TMUX_SESSION="$SESSION_NAME" \
    WATCH_EXCLUDED_CSV="$(IFS=,; printf '%s' "${EXCLUDED_LIST[*]:-}")" \
    WATCH_PROMPT="$prompt_text" \
    "$py_bin" - <<'PY'
import json
import os

excluded = [int(x) for x in os.environ.get("WATCH_EXCLUDED_CSV", "").split(",") if x.strip()]
max_iter = int(os.environ["WATCH_MAX_ITERATIONS"])
payload = {
    "repo": os.environ["WATCH_REPO"],
    "repo_slug": os.environ["WATCH_REPO_SLUG"],
    "cron_expression": os.environ["WATCH_CRON_EXPR"],
    "exact_timing": os.environ["WATCH_EXACT_TIMING"] == "1",
    "is_daemon": os.environ["WATCH_IS_DAEMON"] == "1",
    "max_iterations": max_iter if max_iter > 0 else None,
    "auto_cancel": os.environ["WATCH_AUTO_CANCEL"] == "1",
    "excluded_issues": excluded,
    "paths": {
        "gongcao_dir": os.environ["WATCH_GONGCAO_DIR"],
        "gongcao_home": os.environ["WATCH_GONGCAO_HOME"],
        "state_root": os.environ["WATCH_STATE_ROOT"],
        "activity_log": os.environ["WATCH_ACTIVITY_LOG"],
        "e2e_hook_dir": os.environ["WATCH_E2E_HOOK_DIR"],
        "tmux_session": os.environ["WATCH_TMUX_SESSION"],
    },
    "antigravity_schedule_args": {
        "CronExpression": os.environ["WATCH_CRON_EXPR"],
        "ExactTiming": os.environ["WATCH_EXACT_TIMING"] == "1",
        "IsDaemon": os.environ["WATCH_IS_DAEMON"] == "1",
        **({"MaxIterations": max_iter} if max_iter > 0 else {}),
        "Prompt": os.environ["WATCH_PROMPT"],
    },
    "prompt": os.environ["WATCH_PROMPT"],
}
print(json.dumps(payload, ensure_ascii=False, indent=2))
PY
    return 0
  fi

  if [[ -n "$jq_bin" ]]; then
    local excluded_json="[]"
    if (( ${#EXCLUDED_LIST[@]} > 0 )); then
      excluded_json="$(printf '%s\n' "${EXCLUDED_LIST[@]}" | "$jq_bin" -s 'map(tonumber)')"
    fi
    "$jq_bin" -n \
      --arg repo "$REPO_ARG" \
      --arg repo_slug "$REPO_SLUG" \
      --arg cron "$CRON_EXPR" \
      --argjson exact "$( (( EXACT_TIMING == 1 )) && printf 'true' || printf 'false' )" \
      --argjson daemon "$( (( IS_DAEMON == 1 )) && printf 'true' || printf 'false' )" \
      --argjson max_iter "$( (( MAX_ITERATIONS > 0 )) && printf '%d' "$MAX_ITERATIONS" || printf 'null' )" \
      --argjson auto_cancel "$( (( AUTO_CANCEL == 1 )) && printf 'true' || printf 'false' )" \
      --argjson excluded "$excluded_json" \
      --arg gongcao_dir "$SCRIPT_DIR" \
      --arg gongcao_home "$GONGCAO_HOME" \
      --arg state_root "$STATE_ROOT" \
      --arg activity_log "$ACTIVITY_LOG" \
      --arg e2e_hook_dir "$E2E_HOOK_DIR" \
      --arg tmux_session "$SESSION_NAME" \
      --arg prompt "$prompt_text" \
      '{
        repo: $repo,
        repo_slug: $repo_slug,
        cron_expression: $cron,
        exact_timing: $exact,
        is_daemon: $daemon,
        max_iterations: $max_iter,
        auto_cancel: $auto_cancel,
        excluded_issues: $excluded,
        paths: {
          gongcao_dir: $gongcao_dir,
          gongcao_home: $gongcao_home,
          state_root: $state_root,
          activity_log: $activity_log,
          e2e_hook_dir: $e2e_hook_dir,
          tmux_session: $tmux_session
        },
        antigravity_schedule_args: (
          {
            CronExpression: $cron,
            ExactTiming: $exact,
            IsDaemon: $daemon,
            Prompt: $prompt
          } + (if $max_iter == null then {} else {MaxIterations: $max_iter} end)
        ),
        prompt: $prompt
      }'
    return 0
  fi

  printf '错误：json 模式需要 python3 或 jq\n' >&2
  exit 1
}

render_guide() {
  local exact_str daemon_str auto_str max_str legacy_note=""
  exact_str="$( (( EXACT_TIMING == 1 )) && printf 'true' || printf 'false' )"
  daemon_str="$( (( IS_DAEMON == 1 )) && printf 'true' || printf 'false' )"
  auto_str="$( (( AUTO_CANCEL == 1 )) && printf 'true' || printf 'false' )"
  max_str="$( (( MAX_ITERATIONS > 0 )) && printf '%d' "$MAX_ITERATIONS" || printf '不限' )"
  legacy_note="$(legacy_tmux_session_notice)"

  cat <<EOF
=== gongcao 巡检 Cron Job 启动配置 ===
目标仓库        : ${REPO_ARG}
CronExpression  : ${CRON_EXPR}
ExactTiming     : ${exact_str}
IsDaemon        : ${daemon_str}
MaxIterations   : ${max_str}
AutoCancel      : ${auto_str}
忽略 Issue      : ${EXCLUDED_DISPLAY:-无}
tmux 会话       : ${SESSION_NAME}
EOF
  if [[ -n "$legacy_note" ]]; then
    printf '兼容提示        : %s\n' "$legacy_note"
  fi
  cat <<EOF
状态目录        : ${STATE_ROOT}
activity.log    : ${ACTIVITY_LOG}
E2E hook 目录   : ${E2E_HOOK_DIR}

=== Codex 当前对话 ===
在启动巡检的对话中保存 CODEX_THREAD_ID，并在定时任务的环境中显式传入该值。
按 ${CRON_EXPR} 执行 "$SCRIPT_DIR/start-watch-cron.sh" "$REPO_ARG" codex-check --exclude-issues "${EXCLUDED_ISSUES}" $([[ "$AUTO_CANCEL" == 0 ]] && printf '%s' '--no-auto-cancel')
正常进展只记日志；新增阻塞或无人持锁时用 codex queue --resume 入队。同一持续告警只提醒一次。
自动取消开启时，调度器收到最后一行 WATCH_QUEUE_EMPTY 后停止。

=== 其他 Agent 启动方式 ===
1. 调度器按 ${CRON_EXPR} 执行本地事件检查：
   python3 -B "${SCRIPT_DIR}/lib/watch-events.py" --repo "${REPO_ARG}" --exclude-issues "${EXCLUDED_ISSUES}" "${ACTIVITY_LOG}" "${STATE_ROOT}/watch-cron.cursor" <巡检命令及参数>
2. 每轮查询开放的 agy:in-progress Issue，并检查本机对应的 Dev worker 锁。发现无人处理的 Issue 时触发巡检 Agent。无新增事件时只记录一行日志。有事件时，巡检命令将下方完整 Prompt 和标准输入中的新增记录交给当前 Agent。
3. 巡检命令成功后更新游标。调度器按上方配置处理运行次数和取消条件。

[PROMPT START]
EOF
  render_prompt
  cat <<'EOF'
[PROMPT END]
EOF
}

run_check() {
  local legacy_note=""
  legacy_note="$(legacy_tmux_session_notice)"
  printf '=== gongcao 巡检只读快照 (%s) ===\n' "$REPO_ARG"
  printf '状态目录     : %s\n' "$STATE_ROOT"
  printf 'activity.log : %s\n' "$ACTIVITY_LOG"
  printf 'tmux 会话    : %s\n' "$SESSION_NAME"
  if [[ -n "$legacy_note" ]]; then
    printf '兼容提示     : %s\n' "$legacy_note"
  fi
  if [[ -n "$EXCLUDED_DISPLAY" ]]; then
    printf '忽略 Issue   : %s\n' "$EXCLUDED_DISPLAY"
  fi

  printf '\n--- 1. activity.log (最后 %d 行) ---\n' "$CHECK_LINES"
  if [[ -r "$ACTIVITY_LOG" ]]; then
    local total_lines
    total_lines="$(wc -l <"$ACTIVITY_LOG" | tr -d '[:space:]')"
    printf '(总行数: %s)\n' "$total_lines"
    tail -n "$CHECK_LINES" "$ACTIVITY_LOG"
  else
    printf '(不可读或不存在：%s；如在受限 sandbox 中，请直接使用文件读取工具读取)\n' "$ACTIVITY_LOG"
  fi

  printf '\n--- 2. 本地 crash_count 状态 ---\n'
  if [[ -d "${STATE_ROOT}/e2e" && -r "${STATE_ROOT}/e2e" ]]; then
    local found_crash=0 f="" val=""
    for f in "${STATE_ROOT}"/e2e/{pr,issue}-*/crash_count.txt; do
      [[ -e "$f" ]] || continue
      val="$(tr -d '[:space:]' <"$f" 2>/dev/null || true)"
      if [[ -n "$val" && "$val" != "0" ]]; then
        printf '  %s = %s\n' "$f" "$val"
        found_crash=1
      fi
    done
    (( found_crash == 0 )) && printf '  (无非零 crash_count.txt)\n'
  else
    printf '  (未找到或无权访问 %s/e2e)\n' "$STATE_ROOT"
  fi

  if (( WITH_GH == 1 )); then
    local gh_bin=""
    gh_bin="$(PATH="$SEARCH_PATH" type -P gh 2>/dev/null || true)"
    if [[ -z "$gh_bin" ]]; then
      printf '\n--- 3. GitHub 状态 ---\n错误：未找到 gh 命令\n' >&2
      exit 1
    fi
    printf '\n--- 3. GitHub Open PRs ---\n'
    "$gh_bin" pr list --repo "$REPO_ARG" --state open --json number,title,labels,isDraft,updatedAt

    printf '\n--- 4. GitHub Open agy:* 受管 Issues ---\n'
    local issues_json=""
    issues_json="$("$gh_bin" issue list --repo "$REPO_ARG" --state open --limit 100 --json number,title,labels,updatedAt)"
    local jq_bin=""
    jq_bin="$(PATH="$SEARCH_PATH" type -P jq 2>/dev/null || true)"
    if [[ -n "$jq_bin" ]]; then
      local excluded_json="[]"
      if (( ${#EXCLUDED_LIST[@]} > 0 )); then
        excluded_json="$(printf '%s\n' "${EXCLUDED_LIST[@]}" | "$jq_bin" -s 'map(tonumber)')"
      fi
      printf '%s\n' "$issues_json" | "$jq_bin" --argjson ex "$excluded_json" '
        [ .[]
          | select(([.labels[].name | select(startswith("agy:"))] | length) > 0)
          | select((.number as $n | $ex | index($n)) == null)
          | {number, title, agy_labels: [.labels[].name | select(startswith("agy:"))], updatedAt}
        ]'
    else
      printf '%s\n' "$issues_json"
    fi
  fi
}

case "$ACTION" in
  guide)
    render_guide
    ;;
  prompt)
    render_prompt
    ;;
  json)
    render_json
    ;;
  codex-check)
    : "${CODEX_THREAD_ID:?请在调度器中传入启动巡检对话的 CODEX_THREAD_ID}"
    watch_dir="$STATE_ROOT/watch-cron"
    mkdir -p -- "$watch_dir"
    args=(--repo "$REPO_ARG" --codex-thread "$CODEX_THREAD_ID" --exclude-issues "$(IFS=,; echo "${EXCLUDED_LIST[*]}")")
    if (( AUTO_CANCEL )); then args+=(--notify-empty); fi
    exec python3 -B "$SCRIPT_DIR/lib/watch-events.py" "${args[@]}" "$ACTIVITY_LOG" "$watch_dir/thread-alerts.json"
    ;;
  check)
    run_check
    ;;
esac
