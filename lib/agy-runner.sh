# 共享 agy profile 初始化与结构化 JSON 执行助手。
# 供 review-loop.sh、e2e-loop.sh、final-gate-loop.sh、
# evaluate-workflow.sh 与发布验收脚本复用，提供与 codex exec --output-schema -o 等价的接口契约。

resolve_agy_review_profile_dir() {
  if [[ -n "${AGY_REVIEW_HOME:-}" ]]; then
    printf '%s' "$AGY_REVIEW_HOME"
  elif [[ -d "${GONGCAO_HOME}/agy-review" ]]; then
    printf '%s' "${GONGCAO_HOME}/agy-review"
  elif [[ -n "${AGY_HOME:-}" ]]; then
    printf '%s' "$AGY_HOME"
  else
    printf '%s' "${GONGCAO_HOME}/agy"
  fi
}

init_agy_review_profile() {
  local script_name="$1"
  local mode="${2:-run}"
  local profile_dir="${3:-$(resolve_agy_review_profile_dir)}"
  local gemini_dir="${profile_dir}/.gemini"

  case "$mode" in
    login)
      mkdir -p "$gemini_dir"
      printf '将登录 agy 独立配置目录: %s\n' "$profile_dir"
      exec "$AGY_BIN" acp --gemini-dir "$gemini_dir" --app-data-dir antigravity-cli --login
      ;;
    run)
      if [[ ! -d "$profile_dir" ]]; then
        printf '错误：请先运行 %s/%s login（或 ./issue-loop.sh login）初始化 agy 目录 %s。\n' \
          "$SCRIPT_DIR" "$script_name" "$profile_dir" >&2
        exit 1
      fi
      ;;
    *)
      printf '用法: %s [login]\n' "$script_name" >&2
      exit 2
      ;;
  esac

  AGY_PROFILE_DIR="$profile_dir"
  AGY_GEMINI_DIR="$gemini_dir"
  AGY_CMD=("$AGY_BIN" "--gemini_dir=${AGY_GEMINI_DIR}" --app_data_dir=antigravity-cli)
}

extract_agy_structured_output() {
  local events_file="$1"
  local output_file="$2"
  local jq_bin="${JQ_BIN:-jq}"
  local tmp_out="${output_file}.tmp.$$"

  rm -f -- "$output_file" "$tmp_out"
  [[ -s "$events_file" ]] || return 1

  if "$jq_bin" -Rs -e '
    split("\n")
    | map(try fromjson catch empty)
    | map(select(type == "object" and .event == "result" and (.result | type == "object")))
    | last // error("missing agy result event")
    | .result
    | if .status != "SUCCESS" then error("agy status: " + (.status // "unknown")) else . end
    | if (.structured_output | type) == "object" or (.structured_output | type) == "array" then
        .structured_output
      elif (.response | type) == "string" and (.response | length > 0) then
        (.response | fromjson)
      else
        error("missing structured_output")
      end
  ' "$events_file" > "$tmp_out" 2>/dev/null; then
    mv -- "$tmp_out" "$output_file"
    return 0
  fi

  rm -f -- "$tmp_out"
  return 1
}

agy_output_indicates_quota_limit() {
  local grep_bin="${GREP_BIN:-grep}"
  local f=""
  for f in "$@"; do
    [[ -n "$f" && -s "$f" ]] || continue
    if "$grep_bin" -Eiq '(quota|usage[[:space:]]+limit|rate[[:space:]_-]*limit|too[[:space:]]+many[[:space:]]+requests|http[[:space:]]*429|\b429\b|resource_exhausted|overloaded|capacity[[:space:]]+(limit|exhausted)|try[[:space:]]+again[[:space:]]+at|hit[[:space:]]+your[[:space:]].*limit|exceeded[[:space:]].*limit|limit[[:space:]]+reached)' "$f" 2>/dev/null; then
      return 0
    fi
  done
  return 1
}

# 为 Agent 子进程构造 tmux 防护 wrapper 目录：
# 当测试脚本把 TMUX_TMPDIR 设为尚未创建的目录或清空时，tmux 3.4 会静默回退到宿主机 /tmp/tmux-<uid>/default；
# 此 wrapper 自动将其重定向回 Agent 私有隔离目录，杜绝误杀宿主机 gongcao tmux 会话。
gongcao_prepare_agent_tmux_guard() {
  local iso_tmux_dir="$1"
  local real_tmux="" cand=""
  local -a path_parts=()
  IFS=':' read -r -a path_parts <<<"${PATH:-}"
  for cand in "${path_parts[@]}"; do
    [[ -n "$cand" && "$cand" != *gongcao-agent-tmux* && "$cand" != *gongcao-e2e-tmux* && "$cand" != *gongcao-fg-tmux* && "$cand" != "${iso_tmux_dir}/bin" ]] || continue
    if [[ -x "${cand}/tmux" && ! -d "${cand}/tmux" ]]; then
      real_tmux="${cand}/tmux"
      break
    fi
  done
  if [[ -z "$real_tmux" ]]; then
    printf '%s' "${PATH:-}"
    return 0
  fi
  mkdir -p -m 700 "${iso_tmux_dir}" "${iso_tmux_dir}/bin" 2>/dev/null || true
  local wrapper="${iso_tmux_dir}/bin/tmux"
  cat > "$wrapper" <<EOF
#!/usr/bin/bash
unset TMUX TMUX_PANE
if [[ -z "\${TMUX_TMPDIR:-}" || ! -d "\${TMUX_TMPDIR}" ]]; then
  export TMUX_TMPDIR=$(printf '%q' "$iso_tmux_dir")
  mkdir -p -m 700 $(printf '%q' "$iso_tmux_dir") 2>/dev/null || true
fi
exec $(printf '%q' "$real_tmux") "\$@"
EOF
  chmod 700 "$wrapper" 2>/dev/null || true
  printf '%s:%s' "${iso_tmux_dir}/bin" "${PATH:-}"
}

gongcao_cleanup_agent_tmux_guard() {
  local iso_tmux_dir="$1"
  [[ -n "$iso_tmux_dir" && -d "$iso_tmux_dir" ]] || return 0
  # 仅当隔离目录内实际创建过 tmux socket 时才清退该隔离 server，且必须剥离宿主 TMUX/TMUX_PANE 防止误杀宿主机 tmux
  if compgen -G "${iso_tmux_dir}/tmux-*/*" >/dev/null 2>&1; then
    local real_tmux="" cand=""
    local -a path_parts=()
    IFS=':' read -r -a path_parts <<<"${PATH:-}:/usr/bin:/usr/local/bin"
    for cand in "${path_parts[@]}"; do
      [[ -n "$cand" && "$cand" != *gongcao-agent-tmux* && "$cand" != *gongcao-e2e-tmux* && "$cand" != *gongcao-fg-tmux* && "$cand" != "${iso_tmux_dir}/bin" ]] || continue
      if [[ -x "${cand}/tmux" && ! -d "${cand}/tmux" ]]; then
        real_tmux="${cand}/tmux"
        break
      fi
    done
    if [[ -n "$real_tmux" && -x "$real_tmux" ]]; then
      env -u TMUX -u TMUX_PANE "TMUX_TMPDIR=${iso_tmux_dir}" "$real_tmux" kill-server 2>/dev/null || true
    fi
  fi
  rm -rf -- "$iso_tmux_dir" 2>/dev/null || true
}

_run_agy_structured_once() {
  local work_dir="$1"
  local prompt_arg="$2"
  local schema_file="$3"
  local output_file="$4"
  local events_file="$5"
  local log_file="$6"
  local stderr_file="$7"
  local timeout_dur="$8"
  local model="$9"
  local effort="${10}"
  local mode="${11}"
  local sandbox="${12}"
  local skip_permissions="${13}"
  local tmpdir="${14:-}"
  shift 14 || true

  local timeout_bin="${TIMEOUT_BIN:-timeout}"
  local env_bin="${ENV_BIN:-env}"
  local -a agy_args=(
    -p "$prompt_arg"
    --mode "$mode"
    --output-format stream-json
    --json-schema "$schema_file"
    --print-timeout "$timeout_dur"
    --disable-slash-commands
  )
  [[ -n "$log_file" ]] && agy_args+=(--log-file "$log_file")
  [[ -n "$model" ]] && agy_args+=(--model "$model")
  [[ -n "$effort" ]] && agy_args+=(--effort "$effort")
  [[ "$sandbox" == "1" ]] && agy_args+=(--sandbox)
  [[ "$skip_permissions" == "1" ]] && agy_args+=(--dangerously-skip-permissions)
  local d=""
  for d in "$@"; do
    [[ -n "$d" ]] && agy_args+=(--add-dir "$d")
  done

  rm -f -- "$output_file" "$stderr_file"
  local iso_tmux_dir="" guarded_path=""
  iso_tmux_dir="$(mktemp -d "${tmpdir:-${TMPDIR:-/tmp}}/gongcao-agent-tmux.XXXXXX")"
  chmod 700 "$iso_tmux_dir" 2>/dev/null || true
  guarded_path="$(gongcao_prepare_agent_tmux_guard "$iso_tmux_dir")"
  local rc=0
  if [[ -n "$tmpdir" ]]; then
    (
      cd -- "$work_dir" &&
        "$timeout_bin" --signal=TERM --kill-after=30s "$timeout_dur" \
          "$env_bin" -u TMUX -u TMUX_PANE "PATH=${guarded_path}" "TMUX_TMPDIR=${iso_tmux_dir}" "TMPDIR=${tmpdir}" "${AGY_CMD[@]}" "${agy_args[@]}"
    ) > "$events_file" 2> "$stderr_file" || rc=$?
  else
    (
      cd -- "$work_dir" &&
        "$timeout_bin" --signal=TERM --kill-after=30s "$timeout_dur" \
          "$env_bin" -u TMUX -u TMUX_PANE "PATH=${guarded_path}" "TMUX_TMPDIR=${iso_tmux_dir}" "${AGY_CMD[@]}" "${agy_args[@]}"
    ) > "$events_file" 2> "$stderr_file" || rc=$?
  fi
  gongcao_cleanup_agent_tmux_guard "$iso_tmux_dir"
  if [[ -s "$stderr_file" ]]; then
    cat -- "$stderr_file" >&2
  fi

  if (( rc != 0 )); then
    return "$rc"
  fi
  extract_agy_structured_output "$events_file" "$output_file"
}

# 以结构化 JSON Schema 模式执行一次 agy 非交互运行，并将最终结构化 JSON 写入 output_file。
# 当主模型触发配额/限流错误且 AGY_FALLBACK_MODEL（默认 gemini-4-neon-high，设为 none 禁用）与主模型不同时，
# 自动保留主模型诊断并降级至备用模型重试一次。
# 参数（通过位置传入）:
#   $1 work_dir
#   $2 prompt_file
#   $3 schema_file
#   $4 output_file
#   $5 events_file
#   $6 log_file
#   $7 timeout_dur
#   $8 model
#   $9 effort (可空)
#   $10 mode (auto|accept-edits|plan)
#   $11 sandbox (1|0)
#   $12 skip_permissions (1|0)
#   $13 tmpdir (可空)
#   $14.. extra_add_dirs (可选，零个或多个)
run_agy_structured_exec() {
  local work_dir="$1"
  local prompt_file="$2"
  local schema_file="$3"
  local output_file="$4"
  local events_file="$5"
  local log_file="$6"
  local timeout_dur="$7"
  local model="$8"
  local effort="$9"
  local mode="${10}"
  local sandbox="${11}"
  local skip_permissions="${12}"
  local tmpdir="${13:-}"
  shift 13 || true

  local prompt_bytes=0
  local prompt_arg=""
  local -a add_dirs=()
  local d=""
  for d in "$@"; do
    [[ -n "$d" ]] && add_dirs+=("$d")
  done

  if [[ -f "$prompt_file" ]]; then
    prompt_bytes="$(wc -c < "$prompt_file" | tr -d '[:space:]')"
  fi

  # Linux 单个 argv 元素受 MAX_ARG_STRLEN (128 KiB) 限制；超过 110 KiB 时改为指向完整 prompt 文件路径。
  if [[ "$prompt_bytes" =~ ^[0-9]+$ ]] && (( prompt_bytes > 110000 )); then
    add_dirs+=("$(dirname -- "$prompt_file")")
    prompt_arg="请先完整读取文件 ${prompt_file} 中的全部任务指令与上下文（不要遗漏任何章节），然后严格按照其中要求完成工作并输出符合 JSON Schema 的最终结构化结果。"
  else
    prompt_arg="$(<"$prompt_file")"
  fi

  local jq_bin="${JQ_BIN:-jq}"
  local effective_schema="$schema_file"
  local sanitized_schema=""
  if [[ -f "$schema_file" ]] && "$jq_bin" -e '[.. | objects | select(.enum? | type == "array") | .enum[] | select(. == "")] | length > 0' "$schema_file" >/dev/null 2>&1; then
    sanitized_schema="${events_file}.schema.$$.json"
    if "$jq_bin" 'walk(if type == "object" and (.enum | type == "array") then .enum |= map(select(. != "")) else . end)' "$schema_file" > "$sanitized_schema" 2>/dev/null; then
      effective_schema="$sanitized_schema"
    else
      rm -f -- "$sanitized_schema"
      sanitized_schema=""
    fi
  fi

  local stderr_tmp="${events_file}.stderr.$$"
  local rc=0
  _run_agy_structured_once "$work_dir" "$prompt_arg" "$effective_schema" "$output_file" \
    "$events_file" "$log_file" "$stderr_tmp" "$timeout_dur" "$model" "$effort" \
    "$mode" "$sandbox" "$skip_permissions" "$tmpdir" "${add_dirs[@]}" || rc=$?

  if (( rc == 0 )); then
    rm -f -- "$stderr_tmp" ${sanitized_schema:+"$sanitized_schema"}
    return 0
  fi

  local fallback_model="${AGY_FALLBACK_MODEL-gemini-4-neon-high}"
  if [[ -n "$fallback_model" && "$fallback_model" != "none" && "$fallback_model" != "$model" ]] \
    && agy_output_indicates_quota_limit "$events_file" "$log_file" "$stderr_tmp"; then
    [[ -s "$events_file" ]] && cp -f -- "$events_file" "${events_file%.jsonl}.primary-quota.jsonl" 2>/dev/null || true
    [[ -n "$log_file" && -s "$log_file" ]] && cp -f -- "$log_file" "${log_file}.primary-quota" 2>/dev/null || true
    printf '[agy-runner] 模型 %s 触及配额/限流，自动降级至 %s 重试本轮...\n' "$model" "$fallback_model" >&2
    rm -f -- "$stderr_tmp"
    rc=0
    _run_agy_structured_once "$work_dir" "$prompt_arg" "$effective_schema" "$output_file" \
      "$events_file" "$log_file" "$stderr_tmp" "$timeout_dur" "$fallback_model" "" \
      "$mode" "$sandbox" "$skip_permissions" "$tmpdir" "${add_dirs[@]}" || rc=$?
  fi

  rm -f -- "$stderr_tmp" ${sanitized_schema:+"$sanitized_schema"}
  return "$rc"
}

format_engine_display_name() { [[ "${1:-}" == "codex" ]] && printf 'Codex' || printf '%s' "${1:-agy}"; }
format_engine_model_label() { printf '%s:%s%s' "${1:-agy}" "${2:-(默认)}" "${3:+ (${3})}"; }
_fallback_trim_ws() { local s="$1"; s="${s#"${s%%[![:space:]]*}"}"; printf '%s' "${s%"${s##*[![:space:]]}"}"; }

# 解析阶段有序降级链：阶段变量 (*_FALLBACK_CHAIN) > AGY_FALLBACK_CHAIN > 显式 AGY_FALLBACK_MODEL > 默认跨引擎链
resolve_stage_fallback_chain() {
  local primary_engine="${1:-agy}" stage_var="${2:-}" raw=""
  if [[ -n "$stage_var" && -n "${!stage_var+x}" ]]; then
    raw="$(_fallback_trim_ws "${!stage_var}")"; [[ -z "$raw" || "${raw,,}" == "none" ]] || printf '%s' "$raw"; return 0
  fi
  [[ "$primary_engine" == "agy" ]] || return 0
  if [[ -n "${AGY_FALLBACK_CHAIN+x}" ]]; then
    raw="$(_fallback_trim_ws "${AGY_FALLBACK_CHAIN}")"; [[ -z "$raw" || "${raw,,}" == "none" ]] || printf '%s' "$raw"
  elif [[ -n "${AGY_FALLBACK_MODEL+x}" ]]; then
    raw="$(_fallback_trim_ws "${AGY_FALLBACK_MODEL}")"; [[ -z "$raw" || "${raw,,}" == "none" ]] || printf 'agy:%s' "$raw"
  else
    printf '%s' 'codex:gpt-6.3-astra:high,agy:gemini-4-neon-high'
  fi
}

_fallback_resolve_engine_runtime() {
  local eng="$1" sp="${SEARCH_PATH:-${PATH}:/home/linuxbrew/.linuxbrew/bin:/usr/local/bin:/usr/bin:/bin:${HOME}/.local/bin}"
  _FB_ENG_BIN=""; _FB_ENG_PROFILE=""; _FB_ENG_UNAVAIL_REASON=""
  case "$eng" in
    codex)
      _FB_ENG_BIN="${CODEX_BIN:-$(PATH="$sp" type -P codex 2>/dev/null || true)}"
      [[ -n "$_FB_ENG_BIN" && -x "$_FB_ENG_BIN" ]] || { _FB_ENG_UNAVAIL_REASON="codex 命令不可执行"; return 1; }
      _FB_ENG_PROFILE="${CODEX_PROFILE_DIR:-${CODEX_REVIEW_HOME:-${GONGCAO_HOME:-${HOME}/.gongcao}/codex-review}}"
      [[ -d "$_FB_ENG_PROFILE" ]] || { _FB_ENG_UNAVAIL_REASON="CODEX_REVIEW_HOME 未初始化 (${_FB_ENG_PROFILE})"; return 1; } ;;
    agy)
      _FB_ENG_BIN="${AGY_BIN:-$(PATH="$sp" type -P agy 2>/dev/null || true)}"
      [[ -n "$_FB_ENG_BIN" && -x "$_FB_ENG_BIN" ]] || { _FB_ENG_UNAVAIL_REASON="agy 命令不可执行"; return 1; }
      _FB_ENG_PROFILE="${AGY_PROFILE_DIR:-$(resolve_agy_review_profile_dir)}"
      [[ -d "$_FB_ENG_PROFILE" ]] || { _FB_ENG_UNAVAIL_REASON="agy 配置目录未初始化 (${_FB_ENG_PROFILE})"; return 1; } ;;
    *) _FB_ENG_UNAVAIL_REASON="未知引擎 ${eng}"; return 1 ;;
  esac
  _FB_ENG_PROFILE="$(cd -- "$_FB_ENG_PROFILE" 2>/dev/null && pwd -P || printf '%s' "$_FB_ENG_PROFILE")"
}

_fallback_parse_steps() {
  local primary_spec="$1" fallback_chain="${2:-}" item="" s_eng="" s_mod="" s_eff="" s_key=""
  local -a raw_items=()
  local -A seen_steps=(["$primary_spec"]=1)
  _FB_PARSED_STEPS=("$primary_spec")
  [[ -n "$fallback_chain" ]] || return 0
  IFS=',' read -r -a raw_items <<<"$fallback_chain"
  for item in "${raw_items[@]}"; do
    item="$(_fallback_trim_ws "$item")"; [[ -n "$item" && "${item,,}" != "none" ]] || continue
    [[ "$item" == *:* ]] || { printf '[fallback-chain] 忽略无效降级条目: %s\n' "$item" >&2; continue; }
    IFS=':' read -r s_eng s_mod s_eff <<<"$item"
    s_eng="$(_fallback_trim_ws "$s_eng")"; s_mod="$(_fallback_trim_ws "$s_mod")"; s_eff="$(_fallback_trim_ws "$s_eff")"
    [[ "$s_eng" == "agy" || "$s_eng" == "codex" ]] || { printf '[fallback-chain] 忽略不支持的引擎条目: %s\n' "$item" >&2; continue; }
    s_key="${s_eng}:${s_mod}:${s_eff}"
    [[ -n "${seen_steps[$s_key]:-}" ]] || { seen_steps["$s_key"]=1; _FB_PARSED_STEPS+=("$s_key"); }
  done
}

# 任一可用引擎未冷却返回 0；全部可用引擎均冷却时返回最早解封 epoch
fallback_chain_min_cooldown_epoch() {
  local primary_engine="$1" fallback_chain="${2:-}" step="" eng="" min_ep=0 ep=0
  local -A checked=()
  _fallback_parse_steps "${primary_engine}::" "$fallback_chain"
  for step in "${_FB_PARSED_STEPS[@]}"; do
    eng="${step%%:*}"; [[ -z "${checked[$eng]:-}" ]] || continue; checked["$eng"]=1
    _fallback_resolve_engine_runtime "$eng" || continue
    ep=0; declare -F global_quota_get_reset_epoch >/dev/null 2>&1 && ep="$(global_quota_get_reset_epoch "$eng" "$_FB_ENG_PROFILE")"
    [[ "$ep" =~ ^[0-9]+$ ]] || ep=0
    (( ep == 0 )) && { printf '0'; return 0; }
    (( min_ep == 0 || ep < min_ep )) && min_ep="$ep"
  done
  printf '%s' "$min_ep"
}

_run_codex_structured_once() {
  local codex_bin="$1" codex_profile="$2" work_dir="$3" prompt_file="$4" schema_file="$5" output_file="$6" \
    events_file="$7" stderr_file="$8" timeout_dur="$9" model="${10}" effort="${11}" codex_sandbox="${12}" tmpdir="${13:-}"
  shift 13 || true
  local timeout_bin="${TIMEOUT_BIN:-timeout}" env_bin="${ENV_BIN:-env}" d="" iso_tmux_dir="" guarded_path="" rc=0
  local -a codex_args=(exec -c 'approval_policy="never"' -s "$codex_sandbox" -C "$work_dir" --output-schema "$schema_file" -o "$output_file" --json --color never)
  [[ -n "$tmpdir" && "$codex_sandbox" != "read-only" ]] && codex_args+=(--add-dir "$tmpdir")
  for d in "$@"; do [[ -n "$d" ]] && codex_args+=(--add-dir "$d"); done
  [[ -n "$model" ]] && codex_args+=(-m "$model")
  [[ -n "$effort" ]] && codex_args+=(-c "model_reasoning_effort=\"${effort}\"")
  codex_args+=(-)
  rm -f -- "$output_file" "$stderr_file"
  iso_tmux_dir="$(mktemp -d "${tmpdir:-${TMPDIR:-/tmp}}/gongcao-agent-tmux.XXXXXX")"; chmod 700 "$iso_tmux_dir" 2>/dev/null || true
  guarded_path="$(gongcao_prepare_agent_tmux_guard "$iso_tmux_dir")"
  "$timeout_bin" --signal=TERM --kill-after=30s "$timeout_dur" "$env_bin" -u TMUX -u TMUX_PANE \
    "PATH=${guarded_path}" "TMUX_TMPDIR=${iso_tmux_dir}" ${tmpdir:+"TMPDIR=${tmpdir}"} "CODEX_HOME=${codex_profile}" \
    "$codex_bin" "${codex_args[@]}" < "$prompt_file" > "$events_file" 2> "$stderr_file" || rc=$?
  gongcao_cleanup_agent_tmux_guard "$iso_tmux_dir"
  [[ -s "$stderr_file" ]] && cat -- "$stderr_file" >&2
  (( rc != 0 )) && return "$rc"
  [[ ! -s "$output_file" ]] && agy_output_indicates_quota_limit "$events_file" "$stderr_file" && return 1
  return 0
}

# 跨引擎有序降级结构化执行器（review-loop.sh / final-gate-loop.sh 共用）。
run_structured_exec_with_fallback() {
  local primary_engine="$1" primary_model="$2" primary_effort="$3" fallback_chain="$4" work_dir="$5" prompt_file="$6" \
    schema_file="$7" output_file="$8" events_file="$9" log_file="${10}" timeout_dur="${11}" agy_mode="${12}" \
    agy_sandbox="${13}" agy_skip_permissions="${14}" codex_sandbox="${15}" tmpdir="${16:-}"
  shift 16 || true
  local -a extra_add_dirs=() steps=() agy_add_dirs=()
  local -A quota_hit_profiles=()
  local d="" agy_prepared=0 agy_prompt_arg="" agy_effective_schema="$schema_file" sanitized_schema=""
  local jq_bin="${JQ_BIN:-jq}" date_bin="${DATE_BIN:-date}" stderr_tmp="${events_file}.stderr.$$" quota_hits=0 skipped_cooldown=0 last_rc=1 idx=0
  for d in "$@"; do [[ -n "$d" ]] && extra_add_dirs+=("$d"); done
  agy_add_dirs=("${extra_add_dirs[@]}")
  LAST_EXEC_ENGINE="$primary_engine"; LAST_EXEC_MODEL="$primary_model"; LAST_EXEC_EFFORT="$primary_effort"
  LAST_EXEC_USED_FALLBACK=0; LAST_EXEC_QUOTA_EXHAUSTED=0; LAST_EXEC_QUOTA_WAIT_SEC=0
  _fallback_parse_steps "${primary_engine}:${primary_model}:${primary_effort}" "$fallback_chain"
  steps=("${_FB_PARSED_STEPS[@]}")

  for (( idx = 0; idx < ${#steps[@]}; idx++ )); do
    local step_eng="" step_mod="" step_eff="" step_label="" step_bin="" step_profile="" ep=0 rc=0 step_log="" diag_tag=""
    IFS=':' read -r step_eng step_mod step_eff <<<"${steps[$idx]}"
    step_label="$(format_engine_model_label "$step_eng" "$step_mod" "$step_eff")"
    _fallback_resolve_engine_runtime "$step_eng" || { printf '[fallback-chain] 跳过 %s（%s）\n' "$step_label" "$_FB_ENG_UNAVAIL_REASON" >&2; continue; }
    step_bin="$_FB_ENG_BIN"; step_profile="$_FB_ENG_PROFILE"
    declare -F global_quota_get_reset_epoch >/dev/null 2>&1 && ep="$(global_quota_get_reset_epoch "$step_eng" "$step_profile")"
    [[ "$ep" =~ ^[0-9]+$ ]] || ep=0
    if (( ep > 0 )); then
      skipped_cooldown=$((skipped_cooldown + 1))
      printf '[fallback-chain] 跳过 %s（%s 处于全局配额冷却中）\n' "$step_label" "$step_eng" >&2; continue
    fi
    (( idx > 0 )) && printf '[fallback-chain] 自动降级至第 %d 级 %s 重试本轮...\n' "$idx" "$step_label" >&2

    rm -f -- "$output_file" "$events_file" "$stderr_tmp"
    if [[ "$step_eng" == "agy" ]]; then
      [[ -n "$log_file" ]] && rm -f -- "$log_file"
      if (( agy_prepared == 0 )); then
        agy_prepared=1; local prompt_bytes=0
        [[ -f "$prompt_file" ]] && prompt_bytes="$(wc -c < "$prompt_file" | tr -d '[:space:]')"
        if [[ "$prompt_bytes" =~ ^[0-9]+$ ]] && (( prompt_bytes > 110000 )); then
          agy_add_dirs+=("$(dirname -- "$prompt_file")")
          agy_prompt_arg="请先完整读取文件 ${prompt_file} 中的全部任务指令与上下文（不要遗漏任何章节），然后严格按照其中要求完成工作并输出符合 JSON Schema 的最终结构化结果。"
        else agy_prompt_arg="$(<"$prompt_file")"; fi
        if [[ -f "$schema_file" ]] && "$jq_bin" -e '[.. | objects | select(.enum? | type == "array") | .enum[] | select(. == "")] | length > 0' "$schema_file" >/dev/null 2>&1; then
          sanitized_schema="${events_file}.schema.$$.json"
          "$jq_bin" 'walk(if type == "object" and (.enum | type == "array") then .enum |= map(select(. != "")) else . end)' "$schema_file" > "$sanitized_schema" 2>/dev/null \
            && agy_effective_schema="$sanitized_schema" || { rm -f -- "$sanitized_schema"; sanitized_schema=""; }
        fi
      fi
      if ! declare -p AGY_CMD >/dev/null 2>&1 || (( ${#AGY_CMD[@]} == 0 )); then
        AGY_PROFILE_DIR="$step_profile"; AGY_GEMINI_DIR="${step_profile}/.gemini"
        AGY_CMD=("$step_bin" "--gemini_dir=${AGY_GEMINI_DIR}" --app_data_dir=antigravity-cli)
      fi
      _run_agy_structured_once "$work_dir" "$agy_prompt_arg" "$agy_effective_schema" "$output_file" "$events_file" \
        "$log_file" "$stderr_tmp" "$timeout_dur" "$step_mod" "$step_eff" "$agy_mode" "$agy_sandbox" "$agy_skip_permissions" "$tmpdir" "${agy_add_dirs[@]}" || rc=$?
      step_log="$log_file"
    else
      _run_codex_structured_once "$step_bin" "$step_profile" "$work_dir" "$prompt_file" "$schema_file" "$output_file" \
        "$events_file" "$stderr_tmp" "$timeout_dur" "$step_mod" "$step_eff" "$codex_sandbox" "$tmpdir" "${extra_add_dirs[@]}" || rc=$?
    fi

    if (( rc == 0 )); then
      LAST_EXEC_ENGINE="$step_eng"; LAST_EXEC_MODEL="$step_mod"; LAST_EXEC_EFFORT="$step_eff"; LAST_EXEC_USED_FALLBACK=$(( idx > 0 ? 1 : 0 ))
      rm -f -- "$stderr_tmp" ${sanitized_schema:+"$sanitized_schema"}; return 0
    fi
    last_rc="$rc"
    if agy_output_indicates_quota_limit "$events_file" "$step_log" "$stderr_tmp"; then
      quota_hits=$((quota_hits + 1)); quota_hit_profiles["$step_eng"]="$step_profile"
      diag_tag="primary"; (( idx > 0 )) && diag_tag="fallback-${idx}"
      if [[ -s "$events_file" ]]; then cp -f -- "$events_file" "${events_file%.jsonl}.${diag_tag}-quota.jsonl" 2>/dev/null || true
      elif [[ -s "$stderr_tmp" ]]; then cp -f -- "$stderr_tmp" "${events_file%.jsonl}.${diag_tag}-quota.jsonl" 2>/dev/null || true; fi
      [[ -n "$step_log" && -s "$step_log" ]] && cp -f -- "$step_log" "${step_log}.${diag_tag}-quota" 2>/dev/null || true
      printf '[fallback-chain] %s 触及配额/限流（已保留 %s 诊断），继续检查后续降级层级...\n' "$step_label" "${diag_tag}-quota" >&2
      continue
    fi
    LAST_EXEC_ENGINE="$step_eng"; LAST_EXEC_MODEL="$step_mod"; LAST_EXEC_EFFORT="$step_eff"
    rm -f -- "$stderr_tmp" ${sanitized_schema:+"$sanitized_schema"}; return "$rc"
  done

  if (( quota_hits > 0 || skipped_cooldown > 0 )); then
    LAST_EXEC_QUOTA_EXHAUSTED=1; local wait_sec="${QUOTA_DEFAULT_WAIT_SEC:-120}"
    [[ "$wait_sec" =~ ^[0-9]+$ ]] && (( wait_sec > 0 )) || wait_sec=120
    LAST_EXEC_QUOTA_WAIT_SEC="$wait_sec"
    if (( quota_hits > 0 )) && [[ "${DRY_RUN:-0}" != "1" ]] && declare -F global_quota_record >/dev/null 2>&1; then
      local reset_ep=$(( $("$date_bin" '+%s') + wait_sec )) q_eng=""
      for q_eng in "${!quota_hit_profiles[@]}"; do global_quota_record "$q_eng" "${quota_hit_profiles[$q_eng]}" "$reset_ep"; done
    fi
    printf '[fallback-chain] 降级链全部可用层级均触限或冷却中（quota_hits=%d, skipped_cooldown=%d），进入冷却/退避（%ss）。\n' \
      "$quota_hits" "$skipped_cooldown" "$wait_sec" >&2
  fi
  rm -f -- "$stderr_tmp" ${sanitized_schema:+"$sanitized_schema"}; return "${last_rc:-1}"
}
