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
