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
POOL_SESSION_NAME="gongcao"
HARD_MAX_ONLINE_PROJECTS=3

usage() {
  cat <<'EOF'
用法:
  start-gongcao.sh [start|reload|reconcile|status|stop]   # 配置驱动模式（单 gongcao 统一池，最多 3 个项目同时在线）
  start-gongcao.sh status [owner/repo]                    # 查看统一池状态或单个项目的在线与队列明细
  start-gongcao.sh attach [owner/repo]                    # 接入统一 gongcao tmux 看板（只读/接入，不启停）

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
  AGY_FALLBACK_CHAIN 可选：review/final-gate 通用跨引擎有序降级链（engine:model[:effort]，默认 codex:gpt-6.3-astra:high,agy:gemini-4-neon-high；设为 none 禁用）
  REVIEW_FALLBACK_CHAIN     可选：覆盖评审阶段降级链
  FINAL_GATE_FALLBACK_CHAIN 可选：覆盖终审阶段降级链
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
  FLEET_ENABLED_ITEMS=()
  FLEET_ENABLED_COUNT=0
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
      FLEET_ENABLED_ITEMS+=("$item")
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
  FLEET_ENABLED_COUNT="$enabled_count"
  return 0
}

fleet_lookup_project_enabled() {
  local target_slug="$1" item="" repo=""
  [[ -f "$FLEET_CONFIG" ]] || { printf 'missing'; return 0; }
  while IFS= read -r item; do
    repo="$("$JQ_BIN" -r '.repo // ""' <<<"$item")"
    if [[ -n "$repo" && "$(normalize_repo_slug "$repo")" == "$target_slug" ]]; then
      "$JQ_BIN" -r 'if has("enabled") then (.enabled | tostring) else "true" end' <<<"$item"
      return 0
    fi
  done < <("$JQ_BIN" -c '.projects[]' "$FLEET_CONFIG" 2>/dev/null || true)
  printf 'unlisted'
}

resolve_pool_runtime_dir() {
  AUTO_RELOAD_ENABLED="${AUTO_RELOAD_ENABLED:-1}"; AUTO_RELOAD_TAG="${AUTO_RELOAD_TAG:-v*}"
  GONGCAO_SOURCE_DIR="${GONGCAO_SOURCE_DIR:-$SCRIPT_DIR}"
  GONGCAO_RELEASES_DIR="${GONGCAO_RELEASES_DIR:-${GONGCAO_HOME}/runtime-releases}"
  RUNTIME_DIR="$SCRIPT_DIR"; GONGCAO_ACTIVE_TAG=""; GONGCAO_ACTIVE_SHA=""; AUTO_RELOAD_SKIP_FAILED=""
  if [[ "$AUTO_RELOAD_ENABLED" == "1" ]] && declare -F auto_reload_resolve_tag >/dev/null 2>&1; then
    local _bp="" _bt="" _bs="" _bd=""
    if _bp="$(auto_reload_resolve_tag "$GONGCAO_SOURCE_DIR" "$AUTO_RELOAD_TAG" 2>/dev/null)"; then
      _bt="${_bp%%$'\t'*}"; _bs="${_bp#*$'\t'}"
      if _bd="$(auto_reload_materialize "$GONGCAO_SOURCE_DIR" "$_bt" "$_bs" "$GONGCAO_RELEASES_DIR" "pool-worker.sh")"; then
        RUNTIME_DIR="$_bd"; GONGCAO_ACTIVE_TAG="$_bt"; GONGCAO_ACTIVE_SHA="$_bs"
      else
        AUTO_RELOAD_SKIP_FAILED="${_bt}:${_bs}"
        printf '[start-gongcao] 警告：最新 tag %s (%s) 校验失败或缺少 pool-worker.sh，回退工作区 %s。\n' "$_bt" "${_bs:0:10}" "$SCRIPT_DIR" >&2
      fi
    fi
  fi
}

validate_and_prepare_project() {
  local item_json="$1" runtime_dir="$2"
  (
    local repo="" slug="" cp="" cv="" k="" v=""
    repo="$("$JQ_BIN" -r '.repo' <<<"$item_json")"; slug="$(normalize_repo_slug "$repo")"
    for cp in "repo_dir:REPO_DIR" "base_branch:BASE_BRANCH" "resource_group:E2E_RESOURCE_GROUP"; do
      cv="$("$JQ_BIN" -r --arg f "${cp%%:*}" '.[$f] // empty' <<<"$item_json")"
      [[ -n "$cv" ]] && { export "${cp#*:}=${cv}"; _GONGCAO_LOCKED_KEYS["${cp#*:}"]=1; }
    done
    while IFS=$'\t' read -r k v; do
      [[ -n "$k" ]] || continue
      [[ "$k" =~ ^[A-Z][A-Z0-9_]*$ ]] || { printf '错误：项目 %s 的 env 键名 %q 无效。\n' "$repo" "$k" >&2; exit 2; }
      export "${k}=${v}"; _GONGCAO_LOCKED_KEYS["$k"]=1
    done < <("$JQ_BIN" -r '(.env // {}) | to_entries[] | [.key, (.value | tostring)] | @tsv' <<<"$item_json")

    SCRIPT_DIR="$runtime_dir"
    load_project_workflow_config "$slug" || exit 2
    local dev_c="${DEV_CONCURRENCY:-2}"
    [[ "$dev_c" =~ ^[0-9]+$ ]] && (( dev_c >= 1 )) || { printf '错误：项目 %s 的 DEV_CONCURRENCY=%q 无效。\n' "$repo" "$dev_c" >&2; exit 2; }
    local ae="${AGENT_ENGINE:-agy}" de="${DEV_ENGINE:-${AGENT_ENGINE:-agy}}" re="${REVIEW_ENGINE:-${AGENT_ENGINE:-agy}}"
    local ee="${E2E_ENGINE:-${AGENT_ENGINE:-agy}}" fe="${FINAL_GATE_ENGINE:-${AGENT_ENGINE:-agy}}" le="${RELEASE_ENGINE:-${AGENT_ENGINE:-agy}}" _sp="" _nc=0 _na=0
    for _sp in "AGENT_ENGINE:$ae" "DEV_ENGINE:$de" "REVIEW_ENGINE:$re" "E2E_ENGINE:$ee" "FINAL_GATE_ENGINE:$fe" "RELEASE_ENGINE:$le"; do
      [[ "${_sp#*:}" == "agy" || "${_sp#*:}" == "codex" ]] || { printf '错误：项目 %s 的 %s=%q 无效。\n' "$repo" "${_sp%%:*}" "${_sp#*:}" >&2; exit 2; }
    done
    if workflow_stage_enabled "dev" && [[ ! -d "${GONGCAO_HOME}/${de}" ]]; then
      printf '错误：项目 %s 请先初始化 %s/%s。\n' "$repo" "$GONGCAO_HOME" "$de" >&2; exit 1
    fi
    for _sp in "review:$re" "e2e:$ee" "final-gate:$fe" "release:$le"; do
      workflow_stage_enabled "${_sp%%:*}" && { [[ "${_sp#*:}" == "codex" ]] && _nc=1 || _na=1; }
    done
    if (( _nc == 1 )) && [[ ! -d "${CODEX_REVIEW_HOME:-${GONGCAO_HOME}/codex-review}" ]]; then
      printf '错误：项目 %s 请先初始化 %s。\n' "$repo" "${CODEX_REVIEW_HOME:-${GONGCAO_HOME}/codex-review}" >&2; exit 1
    fi
    if (( _na == 1 )); then
      local ah="${AGY_REVIEW_HOME:-}"
      [[ -z "$ah" ]] && { [[ -d "${GONGCAO_HOME}/agy-review" ]] && ah="${GONGCAO_HOME}/agy-review" || ah="${AGY_HOME:-${GONGCAO_HOME}/agy}"; }
      [[ -d "$ah" ]] || { printf '错误：项目 %s 请先初始化 %s。\n' "$repo" "$ah" >&2; exit 1; }
    fi
    local st_root="${STATE_ROOT:-${GONGCAO_HOME}/state/${slug}}"
    "$MKDIR_BIN" -p "$st_root"; "$TOUCH_BIN" "${st_root}/activity.log"
    printf '  - %-28s preset=%-13s backend=%-6s stages=%s\n' "$repo" "$WORKFLOW_PRESET" "${TASK_BACKEND:-hybrid}" "$WORKFLOW_STAGES"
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
      printf '=== Fleet 启动（统一池 | 配置：%s | 上限：%d 项目 | 全局 Agent 槽位：%d）===\n' \
        "$FLEET_CONFIG" "$FLEET_MAX_PROJECTS" "$FLEET_GLOBAL_MAX_AGENTS"
      start_unified_pool_session
      ;;

    reload|reconcile)
      validate_fleet_config 0 || exit 2
      printf '=== Fleet 对齐（统一池 | 配置：%s | 上限：%d 项目 | 全局 Agent 槽位：%d）===\n' \
        "$FLEET_CONFIG" "$FLEET_MAX_PROJECTS" "$FLEET_GLOBAL_MAX_AGENTS"
      local sname="" item="" line=""
      while IFS= read -r sname; do [[ -n "$sname" ]] && stop_session_by_name "$sname"; done < <(list_running_gongcao_sessions)
      if (( FLEET_ENABLED_COUNT == 0 )); then
        "$TMUX_BIN" has-session -t "$POOL_SESSION_NAME" 2>/dev/null && stop_session_by_name "$POOL_SESSION_NAME" \
          || printf '全部项目已禁用，统一池会话 %s 当前未运行。\n' "$POOL_SESSION_NAME"
      elif "$TMUX_BIN" has-session -t "$POOL_SESSION_NAME" 2>/dev/null; then
        resolve_pool_runtime_dir
        for item in "${FLEET_ENABLED_ITEMS[@]}"; do line="$(validate_and_prepare_project "$item" "$RUNTIME_DIR")" || exit $?; printf '%s\n' "$line"; done
        printf '保持运行: 统一池会话 %s（全部 worker 与 monitor 已热感知最新 fleet.json，启用 %d/%d 项目）\n' "$POOL_SESSION_NAME" "$FLEET_ENABLED_COUNT" "$FLEET_MAX_PROJECTS"
      else
        start_unified_pool_session
      fi
      ;;

    stop)
      local sname="" stopped=0
      if "$TMUX_BIN" has-session -t "$POOL_SESSION_NAME" 2>/dev/null; then
        stop_session_by_name "$POOL_SESSION_NAME"; stopped=$((stopped + 1))
      fi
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
      local s="" pool_running=0 pool_wcnt=0 enabled_cnt=0 online_cnt=0
      while IFS= read -r s; do
        [[ -n "$s" ]] && running_list+=("$s")
      done < <(list_running_gongcao_sessions)
      if "$TMUX_BIN" has-session -t "$POOL_SESSION_NAME" 2>/dev/null; then
        pool_running=1
        pool_wcnt="$("$TMUX_BIN" list-windows -t "$POOL_SESSION_NAME" 2>/dev/null | wc -l | tr -d '[:space:]')"
      fi
      if [[ -f "$FLEET_CONFIG" ]] && "$JQ_BIN" -e 'type == "object" and (.projects | type == "array")' "$FLEET_CONFIG" >/dev/null 2>&1; then
        enabled_cnt="$("$JQ_BIN" -r '[.projects[] | select((if has("enabled") then .enabled else true end) == true)] | length' "$FLEET_CONFIG" 2>/dev/null || printf '0')"
      fi
      (( pool_running == 1 )) && online_cnt="$enabled_cnt"

      printf '=== Gongcao Fleet 状态（统一池）===\n'
      printf '  统一会话 : %s (%s)\n' "$POOL_SESSION_NAME" "$( (( pool_running == 1 )) && printf 'RUNNING, %s win' "$pool_wcnt" || printf 'STOPPED' )"
      printf '  配置文件 : %s%s\n' "$FLEET_CONFIG" "$([[ -f "$FLEET_CONFIG" ]] && printf '' || printf ' (未创建)')"
      printf '  在线项目 : %d/%d\n' "$online_cnt" "$max_p"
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

      if (( pool_running == 1 )); then
        "$TMUX_BIN" list-windows -t "$POOL_SESSION_NAME" -F '  [#{window_index}] #{window_name} (#{window_panes} pane) - #{pane_current_command}'
      fi
      local -A printed_sessions=()
      if [[ -f "$FLEET_CONFIG" ]] && "$JQ_BIN" -e 'type == "object" and (.projects | type == "array")' "$FLEET_CONFIG" >/dev/null 2>&1; then
        local item="" repo="" enabled="" slug="" sname="" st="" qbrief=""
        while IFS= read -r item; do
          [[ -n "$item" ]] || continue
          repo="$("$JQ_BIN" -r '.repo // ""' <<<"$item")"
          [[ -n "$repo" ]] || continue
          enabled="$("$JQ_BIN" -r 'if has("enabled") then (.enabled | tostring) else "true" end' <<<"$item")"
          slug="$(normalize_repo_slug "$repo")"
          if (( pool_running == 1 )) && [[ "$enabled" == "true" ]]; then
            st="ACTIVE (pool)"
          elif [[ "$enabled" == "false" ]]; then
            st="DISABLED"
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
  local repo_arg="$1" repo_slug="" enabled="" qbrief=""
  repo_slug="$(normalize_repo_slug "$repo_arg")"
  enabled="$(fleet_lookup_project_enabled "$repo_slug")"
  qbrief="$(fleet_task_queue_brief "$repo_slug")"
  if "$TMUX_BIN" has-session -t "$POOL_SESSION_NAME" 2>/dev/null && [[ "$enabled" == "true" ]]; then
    printf 'tmux 会话运行中: %s (项目 %s 已启用, queue=[%s])\n' "$POOL_SESSION_NAME" "$repo_arg" "$qbrief"
    "$TMUX_BIN" list-windows -t "$POOL_SESSION_NAME" -F '  [#{window_index}] #{window_name} (#{window_panes} pane) - #{pane_current_command}'
  else
    printf 'tmux 会话未运行或项目未启用: %s (统一会话 %s, enabled=%s, queue=[%s])\n' "$repo_arg" "$POOL_SESSION_NAME" "$enabled" "$qbrief"
    return 1
  fi
}

attach_project_session() {
  local repo_arg="${1:-}" enabled=""
  if ! "$TMUX_BIN" has-session -t "$POOL_SESSION_NAME" 2>/dev/null; then
    printf '错误：统一池 tmux 会话 %s 未运行，请先执行 %s start（或 reload）。\n' "$POOL_SESSION_NAME" "$0" >&2
    exit 1
  fi
  if [[ -n "$repo_arg" ]]; then
    enabled="$(fleet_lookup_project_enabled "$(normalize_repo_slug "$repo_arg")")"
    [[ "$enabled" == "true" ]] || { printf '错误：项目 %s 未在 %s 中启用（enabled=%s），无法接入。\n' "$repo_arg" "$FLEET_CONFIG" "$enabled" >&2; exit 1; }
  fi
  exec "$TMUX_BIN" attach-session -t "$POOL_SESSION_NAME"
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

start_unified_pool_session() {
  resolve_pool_runtime_dir
  local -a project_summaries=()
  local item="" summary_line=""
  for item in "${FLEET_ENABLED_ITEMS[@]}"; do
    summary_line="$(validate_and_prepare_project "$item" "$RUNTIME_DIR")" || return $?
    project_summaries+=("$summary_line")
  done
  if "$TMUX_BIN" has-session -t "$POOL_SESSION_NAME" 2>/dev/null; then
    printf 'tmux 会话 %s 已在运行！使用 %s attach 进入查看。\n' "$POOL_SESSION_NAME" "$0"; return 0
  fi

  local pool_dev_workers="${POOL_DEV_WORKERS:-}" DRY_RUN="${DRY_RUN:-0}" POLL_INTERVAL="${POLL_INTERVAL:-60}" _uk="" pool_env_prefix="" name="" _dw=2 _win=""
  [[ -z "$pool_dev_workers" ]] && { (( FLEET_GLOBAL_MAX_AGENTS == 1 )) && pool_dev_workers=1 || pool_dev_workers=2; }
  [[ "$pool_dev_workers" =~ ^[0-9]+$ ]] && (( pool_dev_workers >= 1 )) || { printf '错误：POOL_DEV_WORKERS=%q 无效。\n' "$pool_dev_workers" >&2; return 2; }

  local -a _tmux_clean_env_args=()
  pool_env_prefix="$(printf '%q' "$ENV_BIN")"
  for _uk in WORKFLOW_PRESET WORKFLOW_STAGES TASK_BACKEND REPO REPO_SLUG REPO_DIR REPO_NAME STATE_ROOT WORKTREE_ROOT SESSIONS_ROOT TMP_ROOT ACTIVITY_LOG TASK_DB TASK_ARTIFACTS_DIR DEV_WORKER_ID DEV_CONCURRENCY MAX_INFLIGHT_PRS E2E_RESOURCE_GROUP E2E_ENV_FILE E2E_PREFLIGHT_CMD E2E_PREPARE_CMD E2E_CLEANUP_CMD E2E_ON_CRASH_CLEANUP_CMD E2E_TIMEOUT E2E_INLINE_IMAGE_PREVIEWS E2E_MAX_INLINE_IMAGES DEV_GATE_MODE DEV_GATE_CMD DEV_GATE_CLEANUP_CMD WORKTREE_SETUP_CMD RELEASE_BUILD_CMD RELEASE_ACCEPTANCE_RUNNER DIFF_QA_GLOBS DIFF_TEST_GLOBS DIFF_DOCS_GLOBS ALLOW_SKIP_E2E REQUIRE_OWNER_MERGE_APPROVAL AUTO_MERGE HOLD_MERGE_LABEL MERGE_APPROVERS BASE_BRANCH DEV_EXTRA_ADD_DIRS REVIEW_EXTRA_ADD_DIRS; do
    pool_env_prefix+=" -u ${_uk}"; _tmux_clean_env_args+=(-u "$_uk")
  done
  pool_env_prefix+=" GONGCAO_HOME=$(printf '%q' "$GONGCAO_HOME") FLEET_CONFIG=$(printf '%q' "$FLEET_CONFIG") DRY_RUN=$(printf '%q' "$DRY_RUN") POLL_INTERVAL=$(printf '%q' "$POLL_INTERVAL") AUTO_RELOAD_ENABLED=$(printf '%q' "$AUTO_RELOAD_ENABLED") AUTO_RELOAD_TAG=$(printf '%q' "$AUTO_RELOAD_TAG") GONGCAO_SOURCE_DIR=$(printf '%q' "$GONGCAO_SOURCE_DIR") GONGCAO_RELEASES_DIR=$(printf '%q' "$GONGCAO_RELEASES_DIR") GONGCAO_RELOAD_MANAGED=1 GONGCAO_ACTIVE_TAG=$(printf '%q' "$GONGCAO_ACTIVE_TAG") GONGCAO_ACTIVE_SHA=$(printf '%q' "$GONGCAO_ACTIVE_SHA")"
  [[ -n "$AUTO_RELOAD_SKIP_FAILED" ]] && pool_env_prefix+=" AUTO_RELOAD_SKIP_FAILED=$(printf '%q' "$AUTO_RELOAD_SKIP_FAILED")"
  [[ -n "${AUTO_RELOAD_KEEP_RELEASES:-}" ]] && pool_env_prefix+=" AUTO_RELOAD_KEEP_RELEASES=$(printf '%q' "$AUTO_RELOAD_KEEP_RELEASES")"
  for name in GLOBAL_MAX_AGENTS MAX_ONLINE_PROJECTS GLOBAL_SLOT_POLL_SEC POOL_POLL_INTERVAL POOL_MAINT_INTERVAL POOL_CLEANUP_INTERVAL POOL_BUSY_PAUSE_SEC POOL_DOWNSTREAM_PRIORITY MONITOR_TAIL_LINES AGENT_ENGINE DEV_ENGINE REVIEW_ENGINE E2E_ENGINE FINAL_GATE_ENGINE RELEASE_ENGINE CODEX_REVIEW_HOME AGY_HOME AGY_REVIEW_HOME AGY_MODEL AGY_EFFORT AGY_MODE AGY_SKIP_PERMISSIONS AGY_DEV_MODEL AGY_REVIEW_MODEL AGY_E2E_MODEL AGY_FINAL_GATE_MODEL AGY_RELEASE_MODEL AGY_EVAL_MODEL AGY_FALLBACK_MODEL AGY_FALLBACK_CHAIN REVIEW_FALLBACK_CHAIN FINAL_GATE_FALLBACK_CHAIN CODEX_MODEL CODEX_REASONING_EFFORT CODEX_REWORK_REASONING_EFFORT CODEX_DEV_TIMEOUT DEV_TIMEOUT DEV_SESSION_MAX_BYTES AUTO_EVALUATE_ON_MERGE AUTO_EVALUATE_MODE TODO_ALIAS_LABELS PROJECT_RULES_DIR WORKFLOW_PRESET WORKFLOW_STAGES TASK_BACKEND SYNC_INTERVAL TASK_PROMPT_CLI BASE_BRANCH MERGE_APPROVERS; do
    [[ -n "${!name:-}" ]] && pool_env_prefix+=" ${name}=$(printf '%q' "${!name}")"
  done

  local worker_bin_q=""
  worker_bin_q="$(printf '%q' "${RUNTIME_DIR}/pool-worker.sh")"
  "$ENV_BIN" "${_tmux_clean_env_args[@]}" "$TMUX_BIN" new-session -d -s "$POOL_SESSION_NAME" -n "dev" "${pool_env_prefix} POOL_WORKER_ID=1 ${worker_bin_q} dev"
  "$TMUX_BIN" set-option -t "$POOL_SESSION_NAME" remain-on-exit on
  "$TMUX_BIN" set-option -w -t "${POOL_SESSION_NAME}:dev" remain-on-exit on
  if (( pool_dev_workers > 1 )); then
    while (( _dw <= pool_dev_workers )); do
      "$TMUX_BIN" split-window -v -t "${POOL_SESSION_NAME}:dev" "${pool_env_prefix} POOL_WORKER_ID=${_dw} ${worker_bin_q} dev"
      _dw=$((_dw + 1))
    done
    "$TMUX_BIN" select-layout -t "${POOL_SESSION_NAME}:dev" even-vertical
  fi
  for _win in review e2e final-gate; do
    "$TMUX_BIN" new-window -t "${POOL_SESSION_NAME}:" -n "$_win" "${pool_env_prefix} ${worker_bin_q} ${_win}"
    "$TMUX_BIN" set-option -w -t "${POOL_SESSION_NAME}:${_win}" remain-on-exit on
  done
  "$TMUX_BIN" new-window -t "${POOL_SESSION_NAME}:" -n "monitor" "${pool_env_prefix} ${worker_bin_q} monitor"
  "$TMUX_BIN" set-option -w -t "${POOL_SESSION_NAME}:monitor" remain-on-exit on
  "$TMUX_BIN" split-window -v -t "${POOL_SESSION_NAME}:monitor" "${pool_env_prefix} ${worker_bin_q} maintenance"
  "$TMUX_BIN" select-layout -t "${POOL_SESSION_NAME}:monitor" even-vertical
  "$TMUX_BIN" select-window -t "${POOL_SESSION_NAME}:monitor"

  local _runtime_ver="working-tree"
  [[ -n "$GONGCAO_ACTIVE_TAG" ]] && _runtime_ver="${GONGCAO_ACTIVE_TAG} (${GONGCAO_ACTIVE_SHA:0:7})"
  printf '已启动统一池 tmux 会话: %s（5 窗口 / %d pane）\n  运行版本 : %s | auto_reload=%s (tag=%s)\n  窗口列表 : dev | review | e2e | final-gate | monitor\n  启用项目 :\n' \
    "$POOL_SESSION_NAME" $((pool_dev_workers + 5)) "$_runtime_ver" "$AUTO_RELOAD_ENABLED" "$AUTO_RELOAD_TAG"
  for summary_line in "${project_summaries[@]}"; do printf '%s\n' "$summary_line"; done
  printf '  进入看板 : %s attach\n  调整启停 : 编辑 %s 后执行 %s reload（停止全部：%s stop）\n' "$0" "$FLEET_CONFIG" "$0" "$0"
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
    if (( $# == 1 )); then
      attach_project_session ""
    elif (( $# == 2 )); then
      [[ "$ARG2" == */* && "$ARG2" != /* && "$ARG2" != */ ]] || { printf '错误：attach 项目参数须为 <owner/repo>（或直接 %s attach）\n' "$0" >&2; exit 2; }
      attach_project_session "$ARG2"
    else
      printf '错误：attach 最多接受一个 <owner/repo> 参数（收到：%s）。\n' "$*" >&2; exit 2
    fi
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
