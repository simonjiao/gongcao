#!/usr/bin/bash
set -euo pipefail

# 一键启动 / 管理 gongcao 全链路 tmux 流水线（纯 ~/.gongcao/fleet.json 配置驱动，最多 3 个项目同时在线）。
# 用法:
#   ./start-gongcao.sh [start|reload|reconcile|status|stop]   # 按 ~/.gongcao/fleet.json 管理全部项目
#   ./start-gongcao.sh status <owner/repo>                    # 查看单个项目的会话与窗口明细
#   ./start-gongcao.sh attach <owner/repo>                    # 接入指定项目的 tmux 看板

SCRIPT_DIR="$(cd -- "$([[ "${BASH_SOURCE[0]}" == */* ]] && printf '%s' "${BASH_SOURCE[0]%/*}" || printf '.')" && pwd)"
source "${SCRIPT_DIR}/lib/workflow-config.sh"
if [[ -f "${SCRIPT_DIR}/lib/auto-reload.sh" ]]; then
  source "${SCRIPT_DIR}/lib/auto-reload.sh"
fi
if [[ -f "${SCRIPT_DIR}/lib/global-guard.sh" ]]; then
  source "${SCRIPT_DIR}/lib/global-guard.sh"
fi

SEARCH_PATH="${PATH}:/home/linuxbrew/.linuxbrew/bin:/usr/local/bin:/usr/bin:/bin:${HOME}/.local/bin"
resolve_bin() {
  local resolved=""
  resolved="$(PATH="$SEARCH_PATH" type -P "$1" 2>/dev/null || true)"
  if [[ -z "$resolved" || ! -x "$resolved" ]]; then
    printf '错误：缺少必需命令 %s\n' "$1" >&2
    exit 1
  fi
  printf '%s' "$resolved"
}

TMUX_BIN="$(resolve_bin tmux)"
JQ_BIN="$(resolve_bin jq)"
ENV_BIN="$(resolve_bin env)"
MKDIR_BIN="$(resolve_bin mkdir)"
TOUCH_BIN="$(resolve_bin touch)"
TAIL_BIN="$(resolve_bin tail)"

GONGCAO_HOME="${GONGCAO_HOME:-${HOME}/.gongcao}"
FLEET_CONFIG="${FLEET_CONFIG:-${GONGCAO_HOME}/fleet.json}"
HARD_MAX_ONLINE_PROJECTS=3

usage() {
  cat <<'EOF'
用法:
  start-gongcao.sh [start|reload|reconcile|status|stop]   # 配置驱动模式（读取 ~/.gongcao/fleet.json，最多 3 个项目同时在线）
  start-gongcao.sh status <owner/repo>                    # 查看单个项目的 tmux 会话与窗口明细
  start-gongcao.sh attach <owner/repo>                    # 接入指定项目的 tmux 看板（只读/接入，不启停）

说明:
  本机 ~/.gongcao/fleet.json 是项目启停的唯一真相源（模板见 fleet.example.json）。
  已移除外部单项目 start/stop；增删项目或切换 enabled 请编辑 ~/.gongcao/fleet.json 后执行 reload。

示例:
  ./start-gongcao.sh                              # 按 ~/.gongcao/fleet.json 启动所有已启用项目（等价 start）
  ./start-gongcao.sh start                        # 启动 ~/.gongcao/fleet.json 中全部已启用项目
  ./start-gongcao.sh reload                       # 修改 fleet.json 后对齐在线项目（先停禁用项，再启新增项）
  ./start-gongcao.sh status                       # 查看全部在线项目、Agent 槽位占用与共享配额冷却状态
  ./start-gongcao.sh status simonjiao/airdb       # 查看单个项目的会话与窗口状态
  ./start-gongcao.sh attach simonjiao/airdb       # 进入指定项目的 tmux 面板查看
  ./start-gongcao.sh stop                         # 优雅停止全部在线项目

可选透传环境变量:
  GONGCAO_HOME       默认 ~/.gongcao
  FLEET_CONFIG       Fleet 项目清单路径，默认 ~/.gongcao/fleet.json（模板见 fleet.example.json）
  MAX_ONLINE_PROJECTS 同时在线项目上限，默认 3（硬上限 3）
  GLOBAL_MAX_AGENTS  跨项目全局 Agent 并发槽位上限，默认 3（设为 0 禁用全局并发限制）
  E2E_RESOURCE_GROUP 宿主机排他资源锁分组名（如 gpu / docker），同类重资源 E2E 自动串行
  AGENT_ENGINE       全链路默认执行器 agy 或 codex，默认 agy（可由下方分阶段变量单独覆盖）
  DEV_ENGINE         开发执行器 agy 或 codex，默认继承 AGENT_ENGINE
  REVIEW_ENGINE      评审执行器 agy 或 codex，默认继承 AGENT_ENGINE
  E2E_ENGINE         E2E 执行器 agy 或 codex，默认继承 AGENT_ENGINE
  FINAL_GATE_ENGINE  终审执行器 agy 或 codex，默认继承 AGENT_ENGINE
  RELEASE_ENGINE     发布验收执行器 agy 或 codex，默认继承 AGENT_ENGINE
  AGY_HOME           agy 默认配置目录，默认 ~/.gongcao/agy
  AGY_REVIEW_HOME    可选：评审/E2E/终审/发布专用 agy 目录（留空优先 ~/.gongcao/agy-review，否则复用 ~/.gongcao/agy）
  AGY_MODEL          可选：全局覆盖所有阶段的 agy 模型（留空按异构默认：Dev/E2E=gemini-4-neon-high, Review=claude-sonnet-5-5-high, FinalGate=claude-opus-5-5-high, Release=gemini-4-neon-xhigh, Eval=gemini-4-neon-medium）
  AGY_FALLBACK_MODEL 可选：agy 配额触限自动降级模型，默认 gemini-4-neon-high（设为 none 禁用）
  CODEX_REVIEW_HOME  评审/E2E/终审专用 Codex 目录，默认 ~/.gongcao/codex-review（仅任一阶段用 codex 时需要）
  DRY_RUN            默认 0（设为 1 可全链路演练）
  POLL_INTERVAL      默认 60
  BASE_BRANCH        可选基准分支
  WORKFLOW_PRESET    工作流预设: full-delivery | standard | human-eval | fast-track | pr-gate | custom（可由 projects/<slug>/workflow.env 声明）
  WORKFLOW_STAGES    可选显式启用的阶段列表，逗号分隔（如 dev,review,e2e,final-gate,monitor）
  TASK_BACKEND       任务状态后端: hybrid (默认，本地 + GitHub 同队列混跑并按任务 delivery_mode 自动分流) | github（纯 GitHub） | local（纯本地 SQLite WAL）
  SYNC_INTERVAL      hybrid 模式下 sync-github 后台同步间隔秒数，默认 45
  TASK_PROMPT_CLI    1=即使在 github 后端也向 Agent prompt 注入 task.sh 统一读写说明
  AUTO_RELOAD_ENABLED 1=启用基于本地 Git tag 的空闲边界自动重载（默认 1；设为 0 则直接运行工作区代码且禁用自动重载）
  AUTO_RELOAD_TAG    自动重载监听的 tag 规则，默认 v*（按版本排序取最新 tag；也可指定固定移动 tag 如 live）
  DEV_GATE_MODE      Dev 宿主机交接门禁模式: airdb-lite | hook | none（默认按项目自动检测）
  DEV_CONCURRENCY    Dev 并发 worker 数量，默认 2（设为 1 可退回单 worker；设为 2+ 在 dev 窗口自动分屏启动多个并行 worker）
  MAX_INFLIGHT_PRS   可选：下游在途 PR 背压上限（默认 0 不限；仅限流新 todo，changes-requested 返工不受限）
  E2E_ENV_FILE       可选：项目私有 E2E 环境说明文件路径
  E2E_PREFLIGHT_CMD  可选：宿主机 E2E 轻量预检命令（exit 0=通过，10=退Dev，11=退Review，其他=blocked）
  E2E_CLEANUP_CMD    可选：宿主机幂等资源清理命令（每次验收结束、超时崩溃、启动补偿与 stop 时触发）
  E2E_INLINE_IMAGE_PREVIEWS  1=在 PR E2E 评论中内嵌图片预览并生成 visual-review.html（human-eval 预设自动开启）
  REQUIRE_OWNER_MERGE_APPROVAL 1=合入前强制等待 Owner 人工复核放行（/approve-merge <sha> 或 /request-changes <sha> <原因>；human-eval 预设自动开启）
  RELEASE_ACCEPTANCE_RUNNER  可选的发布验收入口，接收报告、CI 目录和发布状态目录

在发版 Issue 正文单独放一行 <!-- gongcao-release -->，合入后的候选构建会进入 release 窗口。

首次启动前，请分别初始化对应执行器的专用目录（不共用个人默认 ~/.codex）:
  ./issue-loop.sh login                       # 默认 agy 目录（~/.gongcao/agy）
  DEV_ENGINE=codex ./issue-loop.sh login      # 使用 Codex 开发时（~/.gongcao/codex）
  REVIEW_ENGINE=codex ./review-loop.sh login  # 评审/E2E/终审使用 Codex 时（~/.gongcao/codex-review）

切换全链路执行器:
  AGENT_ENGINE=codex ./start-gongcao.sh start     # 或在 fleet.json 对应项目的 env 中设置 AGENT_ENGINE
EOF
}

normalize_repo_slug() {
  local s="${1//\//__}"
  s="${s//[^a-zA-Z0-9._-]/_}"
  printf '%s' "$s"
}

list_running_gongcao_sessions() {
  local s=""
  while IFS= read -r s; do
    [[ "$s" == gongcao-* ]] && printf '%s\n' "$s"
  done < <("$TMUX_BIN" list-sessions -F '#{session_name}' 2>/dev/null || true)
}

stop_session_by_name() {
  local sname="$1"
  if "$TMUX_BIN" has-session -t "$sname" 2>/dev/null; then
    # 停止前先向 e2e 面板发送 SIGINT，给宿主机资源租约清理留出宽限窗口
    if "$TMUX_BIN" list-windows -t "$sname" -F '#{window_name}' 2>/dev/null | grep -qx 'e2e'; then
      "$TMUX_BIN" send-keys -t "${sname}:e2e" C-c 2>/dev/null || true
      local _stop_wait=0 _pane_dead=""
      while (( _stop_wait < 15 )); do
        _pane_dead="$("$TMUX_BIN" display-message -p -t "${sname}:e2e" '#{pane_dead}' 2>/dev/null || printf '1')"
        [[ "$_pane_dead" == "1" ]] && break
        sleep 1
        _stop_wait=$((_stop_wait + 1))
      done
    fi
    "$TMUX_BIN" kill-session -t "$sname"
    printf '已停止 tmux 会话: %s\n' "$sname"
  else
    printf 'tmux 会话本来未运行: %s\n' "$sname"
  fi
}

resolve_effective_max_online_projects() {
  local val="${MAX_ONLINE_PROJECTS:-}"
  if [[ -z "$val" && -f "$FLEET_CONFIG" ]]; then
    val="$("$JQ_BIN" -r '.max_online_projects // empty' "$FLEET_CONFIG" 2>/dev/null || true)"
  fi
  [[ -z "$val" ]] && val="$HARD_MAX_ONLINE_PROJECTS"
  if ! [[ "$val" =~ ^[0-9]+$ ]] || (( val < 1 || val > HARD_MAX_ONLINE_PROJECTS )); then
    printf '错误：max_online_projects=%q 无效（须为 1..%d，最多支持 %d 个项目同时在线）。\n' \
      "$val" "$HARD_MAX_ONLINE_PROJECTS" "$HARD_MAX_ONLINE_PROJECTS" >&2
    return 2
  fi
  printf '%s' "$val"
}

validate_fleet_config() {
  local require_nonempty="${1:-1}"
  if [[ ! -f "$FLEET_CONFIG" ]]; then
    printf '错误：未找到 Fleet 配置文件 %s。\n' "$FLEET_CONFIG" >&2
    printf '请参考 %s/fleet.example.json 创建配置后再执行 %s start。\n' \
      "$SCRIPT_DIR" "$0" >&2
    return 2
  fi
  if ! "$JQ_BIN" -e 'type == "object" and (.projects | type == "array")' "$FLEET_CONFIG" >/dev/null 2>&1; then
    printf '错误：Fleet 配置文件 %s 格式无效（需要 JSON 对象且包含 projects 数组）。\n' "$FLEET_CONFIG" >&2
    return 2
  fi

  FLEET_MAX_PROJECTS="$(resolve_effective_max_online_projects)" || return 2
  FLEET_GLOBAL_MAX_AGENTS="${GLOBAL_MAX_AGENTS:-}"
  if [[ -z "$FLEET_GLOBAL_MAX_AGENTS" ]]; then
    FLEET_GLOBAL_MAX_AGENTS="$("$JQ_BIN" -r 'if has("global_max_agents") then (.global_max_agents | tostring) else "3" end' "$FLEET_CONFIG" 2>/dev/null || printf '3')"
  fi
  if ! [[ "$FLEET_GLOBAL_MAX_AGENTS" =~ ^[0-9]+$ ]]; then
    printf '错误：global_max_agents=%q 无效（须为非负整数）。\n' "$FLEET_GLOBAL_MAX_AGENTS" >&2
    return 2
  fi

  local -A seen_slugs=()
  local enabled_count=0 item="" repo="" enabled="" slug=""
  while IFS= read -r item; do
    [[ -n "$item" ]] || continue
    repo="$("$JQ_BIN" -r '.repo // ""' <<<"$item")"
    enabled="$("$JQ_BIN" -r 'if has("enabled") then (.enabled | tostring) else "true" end' <<<"$item")"
    if [[ -z "$repo" ]]; then
      printf '错误：%s 中存在缺少 repo 字段的项目条目。\n' "$FLEET_CONFIG" >&2
      return 2
    fi
    if [[ "$enabled" != "true" && "$enabled" != "false" ]]; then
      printf '错误：%s 中项目 %s 的 enabled=%q 无效（须为 true 或 false）。\n' "$FLEET_CONFIG" "$repo" "$enabled" >&2
      return 2
    fi
    slug="$(normalize_repo_slug "$repo")"
    if [[ "$enabled" == "true" ]]; then
      if [[ -n "${seen_slugs[$slug]:-}" ]]; then
        printf '错误：%s 中重复启用了项目 %s（slug=%s）。\n' "$FLEET_CONFIG" "$repo" "$slug" >&2
        return 2
      fi
      seen_slugs["$slug"]="$repo"
      enabled_count=$((enabled_count + 1))
    fi
  done < <("$JQ_BIN" -c '.projects[]' "$FLEET_CONFIG")

  if (( enabled_count > FLEET_MAX_PROJECTS )); then
    printf '错误：%s 中启用了 %d 个项目，超过同时在线上限 %d。\n' \
      "$FLEET_CONFIG" "$enabled_count" "$FLEET_MAX_PROJECTS" >&2
    return 2
  fi
  if (( require_nonempty == 1 && enabled_count == 0 )); then
    printf '错误：%s 中未启用任何项目（至少需要 1 个 enabled=true 项目）。\n' "$FLEET_CONFIG" >&2
    return 2
  fi
  return 0
}

launch_fleet_project() {
  local item_json="$1"
  local repo=""
  repo="$("$JQ_BIN" -r '.repo' <<<"$item_json")"
  (
    local -a _FLEET_PROJECT_ENV_KEYS=()
    export GLOBAL_MAX_AGENTS="$FLEET_GLOBAL_MAX_AGENTS"
    export MAX_ONLINE_PROJECTS="$FLEET_MAX_PROJECTS"
    export FLEET_CONFIG
    _GONGCAO_LOCKED_KEYS["GLOBAL_MAX_AGENTS"]=1
    _GONGCAO_LOCKED_KEYS["MAX_ONLINE_PROJECTS"]=1
    _GONGCAO_LOCKED_KEYS["FLEET_CONFIG"]=1

    local conv_pair="" conv_field="" conv_var="" conv_val=""
    for conv_pair in "repo_dir:REPO_DIR" "base_branch:BASE_BRANCH" "resource_group:E2E_RESOURCE_GROUP"; do
      conv_field="${conv_pair%%:*}"
      conv_var="${conv_pair#*:}"
      conv_val="$("$JQ_BIN" -r --arg f "$conv_field" '.[$f] // empty' <<<"$item_json")"
      if [[ -n "$conv_val" ]]; then
        export "${conv_var}=${conv_val}"
        _GONGCAO_LOCKED_KEYS["$conv_var"]=1
        _FLEET_PROJECT_ENV_KEYS+=("$conv_var")
      fi
    done

    local k="" v=""
    while IFS=$'\t' read -r k v; do
      [[ -n "$k" ]] || continue
      if [[ ! "$k" =~ ^[A-Z][A-Z0-9_]*$ ]]; then
        printf '错误：项目 %s 的 env 键名 %q 无效。\n' "$repo" "$k" >&2
        exit 2
      fi
      export "${k}=${v}"
      _GONGCAO_LOCKED_KEYS["$k"]=1
      _FLEET_PROJECT_ENV_KEYS+=("$k")
    done < <("$JQ_BIN" -r '(.env // {}) | to_entries[] | [.key, (.value | tostring)] | @tsv' <<<"$item_json")

    start_project_session "$repo"
  )
}

fleet_task_queue_brief() {
  local slug="$1"
  local db_path="${GONGCAO_HOME}/state/${slug}/tasks.db"
  [[ -f "$db_path" ]] || { printf '-'; return 0; }
  local py_bin=""
  py_bin="$(PATH="$SEARCH_PATH" type -P python3 2>/dev/null || true)"
  [[ -n "$py_bin" ]] || { printf '-'; return 0; }
  "$py_bin" -B - "$db_path" 2>/dev/null <<'PY' || printf '-'
import sqlite3, sys
try:
    conn = sqlite3.connect(f"file:{sys.argv[1]}?mode=ro", uri=True, timeout=1.0)
    rows = conn.execute(
        "SELECT state, COUNT(*) FROM tasks WHERE state NOT IN ('done','cancelled','backlog') GROUP BY state"
    ).fetchall()
    conn.close()
    if not rows:
        print("idle")
    else:
        print(" ".join(f"{s}={c}" for s, c in rows))
except Exception:
    print("-")
PY
}

run_fleet_action() {
  local faction="$1"
  case "$faction" in
    start)
      validate_fleet_config 1 || exit 2
      printf '=== Fleet 启动（配置：%s | 上限：%d 项目 | 全局 Agent 槽位：%d）===\n' \
        "$FLEET_CONFIG" "$FLEET_MAX_PROJECTS" "$FLEET_GLOBAL_MAX_AGENTS"
      local item="" enabled=""
      while IFS= read -r item; do
        [[ -n "$item" ]] || continue
        enabled="$("$JQ_BIN" -r 'if has("enabled") then (.enabled | tostring) else "true" end' <<<"$item")"
        [[ "$enabled" == "true" ]] || continue
        launch_fleet_project "$item"
      done < <("$JQ_BIN" -c '.projects[]' "$FLEET_CONFIG")
      ;;

    reload|reconcile)
      validate_fleet_config 0 || exit 2
      local -A desired_sessions=()
      local item="" repo="" enabled="" slug="" sname=""
      while IFS= read -r item; do
        [[ -n "$item" ]] || continue
        enabled="$("$JQ_BIN" -r 'if has("enabled") then (.enabled | tostring) else "true" end' <<<"$item")"
        [[ "$enabled" == "true" ]] || continue
        repo="$("$JQ_BIN" -r '.repo' <<<"$item")"
        slug="$(normalize_repo_slug "$repo")"
        desired_sessions["gongcao-${slug}"]="$repo"
      done < <("$JQ_BIN" -c '.projects[]' "$FLEET_CONFIG")

      printf '=== Fleet 对齐（配置：%s | 上限：%d 项目 | 全局 Agent 槽位：%d）===\n' \
        "$FLEET_CONFIG" "$FLEET_MAX_PROJECTS" "$FLEET_GLOBAL_MAX_AGENTS"

      # 1. 先停掉已禁用或从配置移除的在线项目（先释放在线配额，支持 3/3 直接替换）
      while IFS= read -r sname; do
        [[ -n "$sname" ]] || continue
        if [[ -z "${desired_sessions[$sname]:-}" ]]; then
          stop_session_by_name "$sname"
        fi
      done < <(list_running_gongcao_sessions)

      # 2. 启动新增启用的项目；已在运行且仍启用的项目保持不动
      while IFS= read -r item; do
        [[ -n "$item" ]] || continue
        enabled="$("$JQ_BIN" -r 'if has("enabled") then (.enabled | tostring) else "true" end' <<<"$item")"
        [[ "$enabled" == "true" ]] || continue
        repo="$("$JQ_BIN" -r '.repo' <<<"$item")"
        slug="$(normalize_repo_slug "$repo")"
        sname="gongcao-${slug}"
        if "$TMUX_BIN" has-session -t "$sname" 2>/dev/null; then
          printf '保持运行: %s (%s)\n' "$repo" "$sname"
        else
          launch_fleet_project "$item"
        fi
      done < <("$JQ_BIN" -c '.projects[]' "$FLEET_CONFIG")
      ;;

    stop)
      local sname="" stopped=0
      while IFS= read -r sname; do
        [[ -n "$sname" ]] || continue
        stop_session_by_name "$sname"
        stopped=$((stopped + 1))
      done < <(list_running_gongcao_sessions)
      if (( stopped == 0 )); then
        printf '当前没有运行中的 gongcao tmux 会话。\n'
      fi
      ;;

    status)
      local max_p="" max_a=""
      max_p="$(resolve_effective_max_online_projects 2>/dev/null || printf '%s' "$HARD_MAX_ONLINE_PROJECTS")"
      max_a="${GLOBAL_MAX_AGENTS:-}"
      if [[ -z "$max_a" && -f "$FLEET_CONFIG" ]]; then
        max_a="$("$JQ_BIN" -r 'if has("global_max_agents") then (.global_max_agents | tostring) else "3" end' "$FLEET_CONFIG" 2>/dev/null || printf '3')"
      fi
      [[ -z "$max_a" ]] && max_a=3

      local -a running_list=()
      local s=""
      while IFS= read -r s; do
        [[ -n "$s" ]] && running_list+=("$s")
      done < <(list_running_gongcao_sessions)

      printf '=== Gongcao Fleet 状态 ===\n'
      printf '  配置文件 : %s%s\n' "$FLEET_CONFIG" "$([[ -f "$FLEET_CONFIG" ]] && printf '' || printf ' (未创建)')"
      printf '  在线项目 : %d/%d\n' "${#running_list[@]}" "$max_p"
      if declare -F global_agent_slots_summary >/dev/null 2>&1; then
        printf '  Agent槽位: %s\n' "$(global_agent_slots_summary "$max_a")"
      fi
      if declare -F global_quota_status_summary >/dev/null 2>&1; then
        local q_lines=""
        q_lines="$(global_quota_status_summary | tr '\n' '; ' || true)"
        q_lines="${q_lines%; }"
        printf '  配额冷却 : %s\n' "${q_lines:-正常}"
      fi
      if declare -F auto_reload_resolve_tag >/dev/null 2>&1; then
        local tag_pair=""
        tag_pair="$(auto_reload_resolve_tag "${GONGCAO_SOURCE_DIR:-$SCRIPT_DIR}" "${AUTO_RELOAD_TAG:-v*}" 2>/dev/null || true)"
        if [[ -n "$tag_pair" ]]; then
          printf '  最新 tag : %s (%s) [pattern=%s]\n' "${tag_pair%%$'\t'*}" "${tag_pair#*$'\t'}" "${AUTO_RELOAD_TAG:-v*}"
        fi
      fi

      local -A printed_sessions=()
      if [[ -f "$FLEET_CONFIG" ]] && "$JQ_BIN" -e 'type == "object" and (.projects | type == "array")' "$FLEET_CONFIG" >/dev/null 2>&1; then
        local item="" repo="" enabled="" slug="" sname="" st="" wcnt="" qbrief=""
        while IFS= read -r item; do
          [[ -n "$item" ]] || continue
          repo="$("$JQ_BIN" -r '.repo // ""' <<<"$item")"
          [[ -n "$repo" ]] || continue
          enabled="$("$JQ_BIN" -r 'if has("enabled") then (.enabled | tostring) else "true" end' <<<"$item")"
          slug="$(normalize_repo_slug "$repo")"
          sname="gongcao-${slug}"
          printed_sessions["$sname"]=1
          if "$TMUX_BIN" has-session -t "$sname" 2>/dev/null; then
            wcnt="$("$TMUX_BIN" list-windows -t "$sname" 2>/dev/null | wc -l | tr -d '[:space:]')"
            st="RUNNING (${wcnt} win)"
          else
            st="STOPPED"
          fi
          qbrief="$(fleet_task_queue_brief "$slug")"
          printf '  - %-28s %-15s enabled=%-5s queue=[%s]\n' "$repo" "$st" "$enabled" "$qbrief"
        done < <("$JQ_BIN" -c '.projects[]' "$FLEET_CONFIG")
      fi

      if (( ${#running_list[@]} > 0 )); then
        for s in "${running_list[@]}"; do
          [[ -n "${printed_sessions[$s]:-}" ]] && continue
          local ad_slug="${s#gongcao-}" ad_wcnt="" ad_q=""
          ad_wcnt="$("$TMUX_BIN" list-windows -t "$s" 2>/dev/null | wc -l | tr -d '[:space:]')"
          ad_q="$(fleet_task_queue_brief "$ad_slug")"
          printf '  - %-28s %-15s (unmanaged)   queue=[%s]\n' "$s" "RUNNING (${ad_wcnt} win)" "$ad_q"
        done
      fi

      if (( ${#running_list[@]} == 0 )) && [[ ! -f "$FLEET_CONFIG" ]]; then
        printf '  (暂无配置与运行中的项目)\n'
      fi
      ;;
  esac
}

show_project_status() {
  local repo_arg="$1"
  local repo_slug="" sname=""
  repo_slug="$(normalize_repo_slug "$repo_arg")"
  sname="gongcao-${repo_slug}"
  if "$TMUX_BIN" has-session -t "$sname" 2>/dev/null; then
    printf 'tmux 会话运行中: %s\n' "$sname"
    if declare -F auto_reload_resolve_tag >/dev/null 2>&1; then
      local _st_tag_pair=""
      _st_tag_pair="$(auto_reload_resolve_tag "${GONGCAO_SOURCE_DIR:-$SCRIPT_DIR}" "${AUTO_RELOAD_TAG:-v*}" 2>/dev/null || true)"
      if [[ -n "$_st_tag_pair" ]]; then
        printf '  最新 tag : %s (%s) [pattern=%s]\n' "${_st_tag_pair%%$'\t'*}" "${_st_tag_pair#*$'\t'}" "${AUTO_RELOAD_TAG:-v*}"
      fi
    fi
    "$TMUX_BIN" list-windows -t "$sname" -F '  [#{window_index}] #{window_name} (#{window_panes} pane) - #{pane_current_command}'
  else
    printf 'tmux 会话未运行: %s\n' "$sname"
    return 1
  fi
}

attach_project_session() {
  local repo_arg="$1"
  local repo_slug="" sname=""
  repo_slug="$(normalize_repo_slug "$repo_arg")"
  sname="gongcao-${repo_slug}"
  if ! "$TMUX_BIN" has-session -t "$sname" 2>/dev/null; then
    printf '错误：tmux 会话 %s 未运行，请确认 %s 已在 %s 中启用并执行 %s start（或 reload）。\n' \
      "$sname" "$repo_arg" "$FLEET_CONFIG" "$0" >&2
    exit 1
  fi
  exec "$TMUX_BIN" attach-session -t "$sname"
}

reject_external_single_project_lifecycle() {
  local attempted="$1"
  printf '错误：已禁止绕过配置的外部单项目启停（%s）。\n' "$attempted" >&2
  printf '请统一编辑 ~/.gongcao/fleet.json（当前配置：%s），再执行：\n' "$FLEET_CONFIG" >&2
  printf '  %s reload   # 对齐在线项目（先停禁用项，再启新增项）\n' "$0" >&2
  printf '  %s start    # 启动全部已启用项目\n' "$0" >&2
  printf '  %s stop     # 优雅停止全部在线项目\n' "$0" >&2
  exit 2
}

# 内部函数：仅由 launch_fleet_project 在隔离 subshell 中调用，不对外暴露单项目启停 CLI
start_project_session() {
    REPO_ARG="$1"
    REPO_SLUG="$(normalize_repo_slug "$REPO_ARG")"
    SESSION_NAME="gongcao-${REPO_SLUG}"
    STATE_ROOT="${GONGCAO_HOME}/state/${REPO_SLUG}"
    ACTIVITY_LOG="${STATE_ROOT}/activity.log"

    AUTO_RELOAD_ENABLED="${AUTO_RELOAD_ENABLED:-1}"
    AUTO_RELOAD_TAG="${AUTO_RELOAD_TAG:-v*}"
    GONGCAO_SOURCE_DIR="${GONGCAO_SOURCE_DIR:-$SCRIPT_DIR}"
    GONGCAO_RELEASES_DIR="${GONGCAO_RELEASES_DIR:-${GONGCAO_HOME}/runtime-releases}"
    RUNTIME_DIR="$SCRIPT_DIR"
    GONGCAO_ACTIVE_TAG=""
    GONGCAO_ACTIVE_SHA=""
    AUTO_RELOAD_SKIP_FAILED=""
    if [[ "$AUTO_RELOAD_ENABLED" == "1" ]] && declare -F auto_reload_resolve_tag >/dev/null 2>&1; then
      if _boot_pair="$(auto_reload_resolve_tag "$GONGCAO_SOURCE_DIR" "$AUTO_RELOAD_TAG" 2>/dev/null)"; then
        _boot_tag="${_boot_pair%%$'\t'*}"
        _boot_sha="${_boot_pair#*$'\t'}"
        if _boot_dir="$(auto_reload_materialize "$GONGCAO_SOURCE_DIR" "$_boot_tag" "$_boot_sha" "$GONGCAO_RELEASES_DIR")"; then
          RUNTIME_DIR="$_boot_dir"
          GONGCAO_ACTIVE_TAG="$_boot_tag"
          GONGCAO_ACTIVE_SHA="$_boot_sha"
        else
          AUTO_RELOAD_SKIP_FAILED="${_boot_tag}:${_boot_sha}"
          printf '[start-gongcao] 警告：最新 tag %s (%s) 校验失败，暂时回退到当前工作区 %s 启动。\n' \
            "$_boot_tag" "${_boot_sha:0:10}" "$SCRIPT_DIR" >&2
        fi
      fi
    fi

    # 若以 tag 快照启动，优先使用该快照中的项目配置
    _orig_script_dir="$SCRIPT_DIR"
    SCRIPT_DIR="$RUNTIME_DIR"
    load_project_workflow_config "$REPO_SLUG" || return 2
    SCRIPT_DIR="$_orig_script_dir"

    DRY_RUN="${DRY_RUN:-0}"
    POLL_INTERVAL="${POLL_INTERVAL:-60}"
    BASE_BRANCH="${BASE_BRANCH:-}"

    agent_engine="${AGENT_ENGINE:-agy}"
    dev_engine="${DEV_ENGINE:-$agent_engine}"
    review_engine="${REVIEW_ENGINE:-$agent_engine}"
    e2e_engine="${E2E_ENGINE:-$agent_engine}"
    final_gate_engine="${FINAL_GATE_ENGINE:-$agent_engine}"
    release_engine="${RELEASE_ENGINE:-$agent_engine}"

    for _eng_spec in \
      "AGENT_ENGINE:${agent_engine}" \
      "DEV_ENGINE:${dev_engine}" \
      "REVIEW_ENGINE:${review_engine}" \
      "E2E_ENGINE:${e2e_engine}" \
      "FINAL_GATE_ENGINE:${final_gate_engine}" \
      "RELEASE_ENGINE:${release_engine}"; do
      _eng_name="${_eng_spec%%:*}"
      _eng_val="${_eng_spec#*:}"
      case "$_eng_val" in
        agy|codex) ;;
        *)
          printf '错误：%s=%q 无效，支持 agy 和 codex。\n' "$_eng_name" "$_eng_val" >&2
          return 2
          ;;
      esac
    done

    if "$TMUX_BIN" has-session -t "$SESSION_NAME" 2>/dev/null; then
      printf 'tmux 会话 %s 已在运行！使用下面命令进入查看：\n' "$SESSION_NAME"
      printf '  %s attach %s\n' "$0" "$REPO_ARG"
      return 0
    fi

    _max_online="$(resolve_effective_max_online_projects)" || return 2
    _running_others=()
    _rs=""
    while IFS= read -r _rs; do
      [[ -n "$_rs" && "$_rs" != "$SESSION_NAME" ]] && _running_others+=("$_rs")
    done < <(list_running_gongcao_sessions)
    if (( ${#_running_others[@]} >= _max_online )); then
      printf '错误：当前已有 %d 个在线项目会话，已达上限 %d（运行中：%s）。请修改 %s 后执行 %s reload（或 stop）再启动 %s。\n' \
        "${#_running_others[@]}" "$_max_online" "${_running_others[*]}" "$FLEET_CONFIG" "$0" "$REPO_ARG" >&2
      return 2
    fi

    if workflow_stage_enabled "dev" && [[ ! -d "${GONGCAO_HOME}/${dev_engine}" ]]; then
      printf '错误：请先运行 DEV_ENGINE=%s %q login 初始化 %s/%s。\n' \
        "$dev_engine" "${SCRIPT_DIR}/issue-loop.sh" "$GONGCAO_HOME" "$dev_engine" >&2
      return 1
    fi

    _needs_codex_review=0
    _needs_agy_review=0
    for _st_eng in \
      "review:${review_engine}" \
      "e2e:${e2e_engine}" \
      "final-gate:${final_gate_engine}" \
      "release:${release_engine}"; do
      _st="${_st_eng%%:*}"
      _se="${_st_eng#*:}"
      if workflow_stage_enabled "$_st"; then
        [[ "$_se" == "codex" ]] && _needs_codex_review=1
        [[ "$_se" == "agy" ]] && _needs_agy_review=1
      fi
    done

    if (( _needs_codex_review == 1 )); then
      codex_review_home="${CODEX_REVIEW_HOME:-${GONGCAO_HOME}/codex-review}"
      if [[ ! -d "$codex_review_home" ]]; then
        printf '错误：请先运行 REVIEW_ENGINE=codex %q login 初始化评审/E2E/终审专用 Codex 目录 %s（避免使用个人默认 ~/.codex）。\n' \
          "${SCRIPT_DIR}/review-loop.sh" "$codex_review_home" >&2
        return 1
      fi
    fi

    if (( _needs_agy_review == 1 )); then
      agy_review_home="${AGY_REVIEW_HOME:-}"
      if [[ -z "$agy_review_home" ]]; then
        if [[ -d "${GONGCAO_HOME}/agy-review" ]]; then
          agy_review_home="${GONGCAO_HOME}/agy-review"
        else
          agy_review_home="${AGY_HOME:-${GONGCAO_HOME}/agy}"
        fi
      fi
      if [[ ! -d "$agy_review_home" ]]; then
        printf '错误：请先运行 %q login 初始化 agy 目录 %s。\n' \
          "${SCRIPT_DIR}/issue-loop.sh" "$agy_review_home" >&2
        return 1
      fi
    fi

    "$MKDIR_BIN" -p "$STATE_ROOT"
    "$TOUCH_BIN" "$ACTIVITY_LOG"

    # 拼装共享环境前缀（显式 -u 清理项目级变量，防止从已有 tmux server 全局环境误继承其他项目的配置）
    local -a _pane_unset_keys=(
      E2E_RESOURCE_GROUP E2E_ENV_FILE E2E_PREFLIGHT_CMD E2E_PREPARE_CMD E2E_CLEANUP_CMD E2E_ON_CRASH_CLEANUP_CMD E2E_TIMEOUT
      E2E_INLINE_IMAGE_PREVIEWS E2E_MAX_INLINE_IMAGES
      DEV_GATE_MODE DEV_GATE_CMD DEV_GATE_CLEANUP_CMD WORKTREE_SETUP_CMD RELEASE_BUILD_CMD RELEASE_ACCEPTANCE_RUNNER
      DIFF_QA_GLOBS DIFF_TEST_GLOBS DIFF_DOCS_GLOBS ALLOW_SKIP_E2E
      REQUIRE_OWNER_MERGE_APPROVAL AUTO_MERGE HOLD_MERGE_LABEL MERGE_APPROVERS
      REPO_DIR BASE_BRANCH DEV_CONCURRENCY MAX_INFLIGHT_PRS
      DEV_EXTRA_ADD_DIRS REVIEW_EXTRA_ADD_DIRS
    )
    local _uk=""
    env_prefix="$(printf '%q' "$ENV_BIN")"
    for _uk in "${_pane_unset_keys[@]}"; do
      env_prefix+=" -u ${_uk}"
    done
    env_prefix+=" REPO=$(printf '%q' "$REPO_ARG") GONGCAO_HOME=$(printf '%q' "$GONGCAO_HOME") DRY_RUN=$(printf '%q' "$DRY_RUN") POLL_INTERVAL=$(printf '%q' "$POLL_INTERVAL") AGENT_ENGINE=$(printf '%q' "$agent_engine") WORKFLOW_PRESET=$(printf '%q' "$WORKFLOW_PRESET") WORKFLOW_STAGES=$(printf '%q' "$WORKFLOW_STAGES") AUTO_RELOAD_ENABLED=$(printf '%q' "$AUTO_RELOAD_ENABLED") AUTO_RELOAD_TAG=$(printf '%q' "$AUTO_RELOAD_TAG") GONGCAO_SOURCE_DIR=$(printf '%q' "$GONGCAO_SOURCE_DIR") GONGCAO_RELEASES_DIR=$(printf '%q' "$GONGCAO_RELEASES_DIR") GONGCAO_RELOAD_MANAGED=1 GONGCAO_ACTIVE_TAG=$(printf '%q' "$GONGCAO_ACTIVE_TAG") GONGCAO_ACTIVE_SHA=$(printf '%q' "$GONGCAO_ACTIVE_SHA")"
    [[ -n "$AUTO_RELOAD_SKIP_FAILED" ]] && env_prefix+=" AUTO_RELOAD_SKIP_FAILED=$(printf '%q' "$AUTO_RELOAD_SKIP_FAILED")"
    [[ -n "${AUTO_RELOAD_KEEP_RELEASES:-}" ]] && env_prefix+=" AUTO_RELOAD_KEEP_RELEASES=$(printf '%q' "$AUTO_RELOAD_KEEP_RELEASES")"
    [[ -n "$BASE_BRANCH" ]] && env_prefix+=" BASE_BRANCH=$(printf '%q' "$BASE_BRANCH")"
    for name in REPO_DIR REPO_SLUG GLOBAL_MAX_AGENTS GLOBAL_SLOT_POLL_SEC CODEX_REVIEW_HOME AGY_HOME AGY_REVIEW_HOME AGY_MODEL AGY_EFFORT AGY_DEV_MODEL AGY_REVIEW_MODEL AGY_E2E_MODEL AGY_FINAL_GATE_MODEL AGY_RELEASE_MODEL AGY_EVAL_MODEL AGY_FALLBACK_MODEL AUTO_EVALUATE_ON_MERGE AUTO_EVALUATE_MODE TODO_ALIAS_LABELS DEV_GATE_MODE DEV_GATE_CMD DEV_GATE_CLEANUP_CMD WORKTREE_SETUP_CMD DEV_EXTRA_ADD_DIRS REVIEW_EXTRA_ADD_DIRS DIFF_QA_GLOBS DIFF_TEST_GLOBS DIFF_DOCS_GLOBS ALLOW_SKIP_E2E MERGE_APPROVERS PROJECT_RULES_DIR TASK_BACKEND SYNC_INTERVAL TASK_PROMPT_CLI TASK_DB TASK_ARTIFACTS_DIR; do
      if [[ -n "${!name:-}" ]]; then
        env_prefix+=" ${name}=$(printf '%q' "${!name}")"
      fi
    done
    final_env_prefix="$env_prefix FINAL_GATE_ENGINE=$(printf '%q' "$final_gate_engine")"
    for name in AUTO_MERGE REQUIRE_OWNER_MERGE_APPROVAL HOLD_MERGE_LABEL AUTO_QUEUE_NEXT_ISSUES MAX_QUEUED_NEXT_ISSUES; do
      if [[ -n "${!name:-}" ]]; then
        final_env_prefix+=" ${name}=$(printf '%q' "${!name}")"
      fi
    done

    # 首次 new-session 若触发冷启动 tmux server，须剥离本项目专属环境变量，防止污染后续项目的全局环境
    local -A _tmux_unset_seen=()
    local -a _tmux_clean_env_args=()
    for _uk in \
      "${_pane_unset_keys[@]}" \
      ${_FLEET_PROJECT_ENV_KEYS[@]+"${_FLEET_PROJECT_ENV_KEYS[@]}"} \
      ${_GONGCAO_DERIVED_KEYS[@]+"${_GONGCAO_DERIVED_KEYS[@]}"} \
      REPO REPO_SLUG WORKFLOW_PRESET WORKFLOW_STAGES TASK_BACKEND; do
      [[ -n "$_uk" && -z "${_tmux_unset_seen[$_uk]:-}" ]] || continue
      _tmux_unset_seen["$_uk"]=1
      _tmux_clean_env_args+=(-u "$_uk")
    done

    _session_started=0
    _started_windows=()
    _open_tmux_window() {
      local wname="$1"
      local wcmd="$2"
      if (( _session_started == 0 )); then
        "$ENV_BIN" "${_tmux_clean_env_args[@]}" "$TMUX_BIN" new-session -d -s "$SESSION_NAME" -n "$wname" "$wcmd"
        "$TMUX_BIN" set-option -t "$SESSION_NAME" remain-on-exit on
        _session_started=1
      else
        "$TMUX_BIN" new-window -t "$SESSION_NAME:" -n "$wname" "$wcmd"
      fi
      "$TMUX_BIN" set-option -w -t "${SESSION_NAME}:${wname}" remain-on-exit on
      _started_windows+=("$wname")
    }

    if workflow_stage_enabled "dev"; then
      dev_concurrency="${DEV_CONCURRENCY:-2}"
      if ! [[ "$dev_concurrency" =~ ^[0-9]+$ ]] || (( dev_concurrency < 1 )); then
        printf '错误：DEV_CONCURRENCY=%q 无效，须为正整数。\n' "$dev_concurrency" >&2
        return 2
      fi
      dev_env_prefix="$env_prefix DEV_CONCURRENCY=$(printf '%q' "$dev_concurrency")"
      [[ -n "${MAX_INFLIGHT_PRS:-}" ]] && dev_env_prefix+=" MAX_INFLIGHT_PRS=$(printf '%q' "$MAX_INFLIGHT_PRS")"
      if [[ "$dev_engine" == "codex" ]]; then
        for name in CODEX_MODEL CODEX_REASONING_EFFORT CODEX_REWORK_REASONING_EFFORT CODEX_DEV_TIMEOUT DEV_SESSION_MAX_BYTES; do
          if [[ -n "${!name:-}" ]]; then
            dev_env_prefix+=" ${name}=$(printf '%q' "${!name}")"
          fi
        done
      else
        for name in AGY_MODE AGY_SKIP_PERMISSIONS DEV_TIMEOUT DEV_SESSION_MAX_BYTES; do
          if [[ -n "${!name:-}" ]]; then
            dev_env_prefix+=" ${name}=$(printf '%q' "${!name}")"
          fi
        done
      fi
      _open_tmux_window "dev" "${dev_env_prefix} DEV_ENGINE=$(printf '%q' "$dev_engine") DEV_WORKER_ID=1 $(printf '%q' "${RUNTIME_DIR}/issue-loop.sh")"
      if (( dev_concurrency > 1 )); then
        _dw=2
        while (( _dw <= dev_concurrency )); do
          "$TMUX_BIN" split-window -v -t "${SESSION_NAME}:dev" \
            "${dev_env_prefix} DEV_ENGINE=$(printf '%q' "$dev_engine") DEV_WORKER_ID=${_dw} $(printf '%q' "${RUNTIME_DIR}/issue-loop.sh")"
          _dw=$((_dw + 1))
        done
        "$TMUX_BIN" select-layout -t "${SESSION_NAME}:dev" even-vertical
      fi
    fi

    if workflow_stage_enabled "review"; then
      _open_tmux_window "review" "${env_prefix} REVIEW_ENGINE=$(printf '%q' "$review_engine") $(printf '%q' "${RUNTIME_DIR}/review-loop.sh")"
    fi

    if workflow_stage_enabled "e2e"; then
      e2e_env_prefix="$env_prefix E2E_ENGINE=$(printf '%q' "$e2e_engine")"
      for name in E2E_ENV_FILE E2E_PREFLIGHT_CMD E2E_PREPARE_CMD E2E_CLEANUP_CMD E2E_ON_CRASH_CLEANUP_CMD E2E_TIMEOUT E2E_INLINE_IMAGE_PREVIEWS E2E_MAX_INLINE_IMAGES E2E_RESOURCE_GROUP; do
        if [[ -n "${!name:-}" ]]; then
          e2e_env_prefix+=" ${name}=$(printf '%q' "${!name}")"
        fi
      done
      _open_tmux_window "e2e" "${e2e_env_prefix} $(printf '%q' "${RUNTIME_DIR}/e2e-loop.sh")"
    fi

    if workflow_stage_enabled "final-gate"; then
      _open_tmux_window "final-gate" "${final_env_prefix} $(printf '%q' "${RUNTIME_DIR}/final-gate-loop.sh")"
    fi

    if workflow_stage_enabled "release"; then
      release_env_prefix="$env_prefix RELEASE_ENGINE=$(printf '%q' "$release_engine")"
      for name in RELEASE_ACCEPTANCE_RUNNER RELEASE_BUILD_CMD; do
        if [[ -n "${!name:-}" ]]; then
          release_env_prefix+=" ${name}=$(printf '%q' "${!name}")"
        fi
      done
      _open_tmux_window "release" "${release_env_prefix} $(printf '%q' "${RUNTIME_DIR}/release-loop.sh")"
    fi

    if workflow_stage_enabled "monitor"; then
      _open_tmux_window "monitor" "$(printf '%q' "$TAIL_BIN") -n 40 -F $(printf '%q' "$ACTIVITY_LOG")"
      "$TMUX_BIN" split-window -v -t "${SESSION_NAME}:monitor" \
        "${env_prefix} $(printf '%q' "${RUNTIME_DIR}/cleanup-merged.sh")"
      if [[ "${TASK_BACKEND:-github}" == "hybrid" ]]; then
        "$TMUX_BIN" split-window -v -t "${SESSION_NAME}:monitor" \
          "${env_prefix} $(printf '%q' "${RUNTIME_DIR}/sync-github.sh") loop"
        "$TMUX_BIN" select-layout -t "${SESSION_NAME}:monitor" even-vertical
      fi
    elif [[ "${TASK_BACKEND:-github}" == "hybrid" ]]; then
      _open_tmux_window "sync" "${env_prefix} $(printf '%q' "${RUNTIME_DIR}/sync-github.sh") loop"
    fi

    if (( _session_started == 0 )); then
      printf '错误：WORKFLOW_STAGES=%q 未启用任何有效阶段。\n' "$WORKFLOW_STAGES" >&2
      return 2
    fi

    if workflow_stage_enabled "monitor"; then
      "$TMUX_BIN" select-window -t "${SESSION_NAME}:monitor"
    else
      "$TMUX_BIN" select-window -t "${SESSION_NAME}:${_started_windows[0]}"
    fi

    _win_list="$(printf '%s | ' "${_started_windows[@]}")"
    _win_list="${_win_list% | }"
    _runtime_ver="working-tree"
    if [[ -n "$GONGCAO_ACTIVE_TAG" ]]; then
      _runtime_ver="${GONGCAO_ACTIVE_TAG} (${GONGCAO_ACTIVE_SHA:0:7})"
    fi
    printf '已启动全链路 tmux 会话: %s\n' "$SESSION_NAME"
    printf '  运行版本 : %s | auto_reload=%s (tag=%s)\n' \
      "$_runtime_ver" "$AUTO_RELOAD_ENABLED" "$AUTO_RELOAD_TAG"
    printf '  工作流   : preset=%s | backend=%s | stages=%s | dev_gate=%s | owner_merge_approval=%s | inline_images=%s\n' \
      "$WORKFLOW_PRESET" "${TASK_BACKEND:-hybrid}" "$WORKFLOW_STAGES" "${DEV_GATE_MODE:-none}" "${REQUIRE_OWNER_MERGE_APPROVAL:-0}" "${E2E_INLINE_IMAGE_PREVIEWS:-0}"
    printf '  引擎配置 : dev=%s | review=%s | e2e=%s | final-gate=%s | release=%s\n' \
      "$dev_engine" "$review_engine" "$e2e_engine" "$final_gate_engine" "$release_engine"
    printf '  窗口列表 : %s\n' "$_win_list"
    printf '  进入看板 : %s attach %s\n' "$0" "$REPO_ARG"
    printf '  切换窗口 : Ctrl+b 然后按 w 列表选择\n'
    printf '  调整启停 : 编辑 %s 后执行 %s reload（停止全部：%s stop）\n' "$FLEET_CONFIG" "$0" "$0"
}

ARG1="${1:-}"
ARG2="${2:-}"

case "$ARG1" in
  -h|--help)
    usage
    exit 0
    ;;
  "")
    run_fleet_action "start"
    exit 0
    ;;
  start|stop)
    if (( $# > 1 )); then
      reject_external_single_project_lifecycle "$*"
    fi
    run_fleet_action "$ARG1"
    exit 0
    ;;
  reload|reconcile)
    if (( $# > 1 )); then
      printf '错误：%s 不接受额外参数（收到：%s）。请修改 %s 后直接执行 %s %s。\n' \
        "$ARG1" "$*" "$FLEET_CONFIG" "$0" "$ARG1" >&2
      exit 2
    fi
    run_fleet_action "$ARG1"
    exit 0
    ;;
  status)
    if (( $# == 1 )); then
      run_fleet_action "status"
      exit 0
    elif (( $# == 2 )); then
      if [[ "$ARG2" != */* || "$ARG2" == /* || "$ARG2" == */ ]]; then
        printf '错误：status 单项目参数须为 <owner/repo>（收到：%q）。\n' "$ARG2" >&2
        exit 2
      fi
      show_project_status "$ARG2"
      exit $?
    else
      printf '错误：status 最多接受一个 <owner/repo> 参数（收到：%s）。\n' "$*" >&2
      exit 2
    fi
    ;;
  attach)
    if (( $# != 2 )) || [[ "$ARG2" != */* || "$ARG2" == /* || "$ARG2" == */ ]]; then
      printf '错误：attach 需要指定单个 <owner/repo>，例如：%s attach simonjiao/airdb\n' "$0" >&2
      exit 2
    fi
    attach_project_session "$ARG2"
    ;;
  */*)
    case "$ARG2" in
      attach)
        printf '错误：单项目位置参数入口已移除，请改用：%s attach %s\n' "$0" "$ARG1" >&2
        exit 2
        ;;
      status)
        printf '错误：单项目位置参数入口已移除，请改用：%s status %s\n' "$0" "$ARG1" >&2
        exit 2
        ;;
      *)
        reject_external_single_project_lifecycle "$*"
        ;;
    esac
    ;;
  *)
    printf '错误：未知子命令 %q（仅支持 start|reload|reconcile|status|stop|attach）。\n' "$ARG1" >&2
    usage >&2
    exit 2
    ;;
esac
