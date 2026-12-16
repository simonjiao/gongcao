# Tag 驱动的空闲边界自动重载助手。
#
# 工作原理：
#   1. 监控源码仓 GONGCAO_SOURCE_DIR 的本地 Git tag（不自动 git fetch/pull）。
#   2. 默认 AUTO_RELOAD_TAG="v*" 按版本排序（--sort=-v:refname）选中最新语义化 tag；
#      也可指定固定移动 tag（如 AUTO_RELOAD_TAG="live"，通过 git tag -f live <commit> 前进或回滚）。
#   3. 检测到目标 tag 对应 commit SHA 变化时，在 GONGCAO_RELEASES_DIR/<tag>-<short_sha>/
#      下通过 git archive 原子物化不可变快照，并执行全量 bash -n 与 Python AST 语法门禁。
#   4. 校验失败时保留当前稳定版本运行并记录告警；校验通过则在安全空闲边界
#      释放必要锁与派生配置后 exec 切换到新版本脚本。

auto_reload_resolve_bin() {
  local name="$1"
  local sp="${SEARCH_PATH:-${PATH}:/home/linuxbrew/.linuxbrew/bin:/usr/local/bin:/usr/bin:/bin:${HOME}/.local/bin}"
  local resolved=""
  resolved="$(PATH="$sp" type -P "$name" 2>/dev/null || true)"
  [[ -n "$resolved" && -x "$resolved" ]] || return 1
  printf '%s' "$resolved"
}

# 解析目标 tag 与其指向的 40 位 commit SHA，成功输出 "<tag>\t<sha>"。
auto_reload_resolve_tag() {
  local source_dir="$1"
  local tag_spec="${2:-v*}"
  [[ -n "$source_dir" && -d "$source_dir" && -n "$tag_spec" ]] || return 1

  local git_bin=""
  git_bin="$(auto_reload_resolve_bin git)" || return 1
  "$git_bin" -C "$source_dir" rev-parse --git-dir >/dev/null 2>&1 || return 1

  local resolved_tag="" resolved_sha="" cand=""
  if [[ "$tag_spec" == *[\*\?\[]* ]]; then
    while IFS= read -r cand; do
      [[ -n "$cand" ]] || continue
      if resolved_sha="$("$git_bin" -C "$source_dir" rev-parse --verify --quiet "refs/tags/${cand}^{commit}" 2>/dev/null)" \
        && [[ -n "$resolved_sha" ]]; then
        resolved_tag="$cand"
        break
      fi
    done < <("$git_bin" -C "$source_dir" tag -l "$tag_spec" --sort=-v:refname 2>/dev/null || true)
  else
    if resolved_sha="$("$git_bin" -C "$source_dir" rev-parse --verify --quiet "refs/tags/${tag_spec}^{commit}" 2>/dev/null)" \
      && [[ -n "$resolved_sha" ]]; then
      resolved_tag="$tag_spec"
    fi
  fi

  [[ -n "$resolved_tag" && -n "$resolved_sha" ]] || return 1
  printf '%s\t%s\n' "$resolved_tag" "$resolved_sha"
}

# 对物化目录执行全量 Bash + Python 语法门禁（不产生 __pycache__）。
auto_reload_validate_snapshot() {
  local snap_dir="$1"
  local required_rel="${2:-}"
  [[ -d "$snap_dir" ]] || return 1

  if [[ -n "$required_rel" && ! -f "${snap_dir}/${required_rel}" ]]; then
    printf '[auto-reload] 校验失败：快照缺少入口脚本 %s\n' "$required_rel" >&2
    return 1
  fi

  local bash_bin=""
  bash_bin="$(auto_reload_resolve_bin bash)" || bash_bin="/usr/bin/bash"

  local -a sh_files=()
  local f=""
  for f in "${snap_dir}"/*.sh "${snap_dir}"/lib/*.sh "${snap_dir}"/projects/*/hooks/*.sh; do
    [[ -f "$f" ]] && sh_files+=("$f")
  done

  if (( ${#sh_files[@]} == 0 )); then
    printf '[auto-reload] 校验失败：快照目录 %s 未找到可执行脚本\n' "$snap_dir" >&2
    return 1
  fi

  for f in "${sh_files[@]}"; do
    if ! "$bash_bin" -n "$f" 2>&1 >&2; then
      printf '[auto-reload] 校验失败：Bash 语法错误 %s\n' "${f#"${snap_dir}/"}" >&2
      return 1
    fi
  done

  local -a py_files=()
  for f in "${snap_dir}"/lib/*.py; do
    [[ -f "$f" ]] && py_files+=("$f")
  done

  if (( ${#py_files[@]} > 0 )); then
    local py_bin=""
    py_bin="$(auto_reload_resolve_bin python3 || true)"
    if [[ -n "$py_bin" ]]; then
      if ! "$py_bin" -B -c '
import ast, sys
for p in sys.argv[1:]:
    with open(p, "rb") as fh:
        ast.parse(fh.read(), filename=p)
' "${py_files[@]}"; then
        printf '[auto-reload] 校验失败：Python 语法错误\n' >&2
        return 1
      fi
    fi
  fi

  return 0
}

# 按最近修改时间保留最新 N 个快照，跳过目标快照与当前正在运行的目录。
auto_reload_prune_releases() {
  local releases_dir="$1"
  local keep_dir="$2"
  local active_dir="${3:-}"
  local keep_n="${AUTO_RELOAD_KEEP_RELEASES:-10}"
  [[ "$keep_n" =~ ^[0-9]+$ ]] || keep_n=10
  (( keep_n < 2 )) && keep_n=2
  [[ -d "$releases_dir" ]] || return 0

  local ls_bin="" rm_bin=""
  ls_bin="$(auto_reload_resolve_bin ls || true)"
  rm_bin="$(auto_reload_resolve_bin rm || true)"
  [[ -n "$ls_bin" && -n "$rm_bin" ]] || return 0

  local count=0 entry="" full=""
  while IFS= read -r entry; do
    [[ -n "$entry" ]] || continue
    [[ "$entry" == .* ]] && continue
    full="${releases_dir}/${entry}"
    [[ -d "$full" && -f "${full}/.ready" ]] || continue
    count=$((count + 1))
    if (( count <= keep_n )); then
      continue
    fi
    [[ "$full" == "$keep_dir" ]] && continue
    [[ -n "$active_dir" && "$full" == "$active_dir" ]] && continue
    "$rm_bin" -rf "$full" 2>/dev/null || true
  done < <("$ls_bin" -1t "$releases_dir" 2>/dev/null || true)
}

# 原子物化指定 tag/sha 到不可变快照目录，成功输出快照绝对路径。
auto_reload_materialize() {
  local source_dir="$1"
  local tag="$2"
  local sha="$3"
  local releases_dir="$4"
  local required_rel="${5:-}"

  local git_bin="" tar_bin="" mkdir_bin="" mktemp_bin="" mv_bin="" rm_bin="" date_bin="" flock_bin=""
  git_bin="$(auto_reload_resolve_bin git)" || return 1
  tar_bin="$(auto_reload_resolve_bin tar)" || return 1
  mkdir_bin="$(auto_reload_resolve_bin mkdir)" || return 1
  mktemp_bin="$(auto_reload_resolve_bin mktemp)" || return 1
  mv_bin="$(auto_reload_resolve_bin mv)" || return 1
  rm_bin="$(auto_reload_resolve_bin rm)" || return 1
  date_bin="$(auto_reload_resolve_bin date || true)"
  flock_bin="$(auto_reload_resolve_bin flock || true)"

  local safe_tag="${tag//[^a-zA-Z0-9._-]/_}"
  local short_sha="${sha:0:12}"
  local release_dir="${releases_dir}/${safe_tag}-${short_sha}"

  "$mkdir_bin" -p "$releases_dir" || return 1

  # 快速路径：已就绪快照直接校验入口后复用
  if [[ -f "${release_dir}/.ready" ]]; then
    if [[ -z "$required_rel" || -f "${release_dir}/${required_rel}" ]]; then
      printf '%s\n' "$release_dir"
      return 0
    fi
    printf '[auto-reload] 校验失败：已就绪快照 %s 缺少入口脚本 %s\n' "$release_dir" "$required_rel" >&2
    return 1
  fi

  _do_materialize() {
    if [[ -f "${release_dir}/.ready" ]]; then
      if [[ -z "$required_rel" || -f "${release_dir}/${required_rel}" ]]; then
        return 0
      fi
      printf '[auto-reload] 校验失败：已就绪快照 %s 缺少入口脚本 %s\n' "$release_dir" "$required_rel" >&2
      return 1
    fi

    local staging_dir=""
    staging_dir="$("$mktemp_bin" -d "${releases_dir}/.staging.${safe_tag}.${short_sha}.XXXXXX")" || return 1

    if ! "$git_bin" -C "$source_dir" archive --format=tar "$sha" | "$tar_bin" -x -C "$staging_dir"; then
      "$rm_bin" -rf "$staging_dir" 2>/dev/null || true
      printf '[auto-reload] 提取 tag=%s (%s) 归档失败\n' "$tag" "$short_sha" >&2
      return 1
    fi

    if ! auto_reload_validate_snapshot "$staging_dir" "$required_rel"; then
      "$rm_bin" -rf "$staging_dir" 2>/dev/null || true
      return 1
    fi

    local now_ts=""
    [[ -n "$date_bin" ]] && now_ts="$("$date_bin" -u '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || true)"
    cat > "${staging_dir}/.release-meta" <<EOF
tag=${tag}
sha=${sha}
source_dir=${source_dir}
created_at=${now_ts}
EOF
    : > "${staging_dir}/.ready"

    # 若之前残留了不完整的目标目录先清理
    if [[ -d "$release_dir" && ! -f "${release_dir}/.ready" ]]; then
      "$rm_bin" -rf "$release_dir" 2>/dev/null || true
    fi

    if [[ -f "${release_dir}/.ready" ]]; then
      "$rm_bin" -rf "$staging_dir" 2>/dev/null || true
    else
      "$mv_bin" "$staging_dir" "$release_dir" || {
        "$rm_bin" -rf "$staging_dir" 2>/dev/null || true
        [[ -f "${release_dir}/.ready" ]] || return 1
      }
    fi

    auto_reload_prune_releases "$releases_dir" "$release_dir" "${SCRIPT_DIR:-}" || true
    return 0
  }

  if [[ -n "$flock_bin" ]]; then
    (
      "$flock_bin" -x 9 || exit 1
      _do_materialize
    ) 9>"${releases_dir}/.materialize.lock" || return 1
  else
    _do_materialize || return 1
  fi

  printf '%s\n' "$release_dir"
}

# 初始化循环侧自动重载上下文。
auto_reload_init() {
  local script_dir="${1:-${SCRIPT_DIR:-}}"
  AUTO_RELOAD_ENABLED="${AUTO_RELOAD_ENABLED:-1}"
  AUTO_RELOAD_TAG="${AUTO_RELOAD_TAG:-v*}"
  GONGCAO_RELEASES_DIR="${GONGCAO_RELEASES_DIR:-${GONGCAO_HOME:-${HOME}/.gongcao}/runtime-releases}"
  _AUTO_RELOAD_FAILED_KEY="${AUTO_RELOAD_SKIP_FAILED:-}"

  if [[ -z "${GONGCAO_SOURCE_DIR:-}" && -n "$script_dir" ]]; then
    local git_bin="" top=""
    git_bin="$(auto_reload_resolve_bin git || true)"
    if [[ -n "$git_bin" ]] && top="$("$git_bin" -C "$script_dir" rev-parse --show-toplevel 2>/dev/null)" && [[ -n "$top" ]]; then
      GONGCAO_SOURCE_DIR="$top"
    else
      GONGCAO_SOURCE_DIR=""
    fi
  fi

  if [[ "${GONGCAO_RELOAD_MANAGED:-0}" == "1" ]]; then
    _AUTO_RELOAD_ACTIVE_TAG="${GONGCAO_ACTIVE_TAG:-}"
    _AUTO_RELOAD_ACTIVE_SHA="${GONGCAO_ACTIVE_SHA:-}"
  else
    # 直接独立启动脚本（例如本地调试或测试）：将启动当下已有的最新 tag 记作基线，
    # 避免误回退到旧 tag；运行期间若新打 tag 或移动 tag，仍会在空闲边界自动重载。
    _AUTO_RELOAD_ACTIVE_TAG=""
    _AUTO_RELOAD_ACTIVE_SHA=""
    if [[ "$AUTO_RELOAD_ENABLED" == "1" && -n "${GONGCAO_SOURCE_DIR:-}" ]]; then
      local cur_pair=""
      if cur_pair="$(auto_reload_resolve_tag "$GONGCAO_SOURCE_DIR" "$AUTO_RELOAD_TAG" 2>/dev/null)"; then
        _AUTO_RELOAD_ACTIVE_TAG="${cur_pair%%$'\t'*}"
        _AUTO_RELOAD_ACTIVE_SHA="${cur_pair#*$'\t'}"
      fi
    fi
  fi
}

# 在安全空闲边界检查是否需要按新 tag 重载；若命中则 exec 替换当前进程（不返回）。
auto_reload_check_and_exec() {
  local rel_script="$1"
  shift || true

  [[ "${AUTO_RELOAD_ENABLED:-1}" == "1" ]] || return 0
  [[ -n "${GONGCAO_SOURCE_DIR:-}" && -d "${GONGCAO_SOURCE_DIR}" ]] || return 0
  [[ -n "$rel_script" ]] || return 0

  local resolved="" target_tag="" target_sha=""
  resolved="$(auto_reload_resolve_tag "$GONGCAO_SOURCE_DIR" "${AUTO_RELOAD_TAG:-v*}" 2>/dev/null)" || return 0
  target_tag="${resolved%%$'\t'*}"
  target_sha="${resolved#*$'\t'}"
  [[ -n "$target_tag" && -n "$target_sha" ]] || return 0

  if [[ "$target_sha" == "${_AUTO_RELOAD_ACTIVE_SHA:-}" ]]; then
    _AUTO_RELOAD_ACTIVE_TAG="$target_tag"
    return 0
  fi

  local key="${target_tag}:${target_sha}"
  if [[ "$key" == "${_AUTO_RELOAD_FAILED_KEY:-}" ]]; then
    return 0
  fi

  local date_bin="" now_ts=""
  date_bin="$(auto_reload_resolve_bin date || true)"
  now_ts="$("${date_bin:-date}" '+%F %T' 2>/dev/null || printf 'now')"

  local release_dir=""
  if ! release_dir="$(auto_reload_materialize "$GONGCAO_SOURCE_DIR" "$target_tag" "$target_sha" "$GONGCAO_RELEASES_DIR" "$rel_script")"; then
    _AUTO_RELOAD_FAILED_KEY="$key"
    printf '[%s] [auto-reload] 警告：tag %s (%s) 校验/物化失败，继续保持当前版本运行 (%s)。\n' \
      "$now_ts" "$target_tag" "${target_sha:0:10}" "${_AUTO_RELOAD_ACTIVE_TAG:-working-tree}" >&2
    if [[ -n "${ACTIVITY_LOG:-}" && -w "${ACTIVITY_LOG%/*}" ]]; then
      printf '[%s] [AUTO-RELOAD] %s 跳过无效 tag %s (%s)，保留当前版本 %s\n' \
        "$now_ts" "$rel_script" "$target_tag" "${target_sha:0:10}" "${_AUTO_RELOAD_ACTIVE_TAG:-working-tree}" >> "$ACTIVITY_LOG" 2>/dev/null || true
    fi
    return 0
  fi

  local from_label="${_AUTO_RELOAD_ACTIVE_TAG:-working-tree}"
  [[ -n "${_AUTO_RELOAD_ACTIVE_SHA:-}" ]] && from_label+="(${_AUTO_RELOAD_ACTIVE_SHA:0:7})"
  printf '[%s] [auto-reload] 检测到新 tag %s (%s -> %s)，在空闲边界重载 %s...\n' \
    "$now_ts" "$target_tag" "$from_label" "${target_tag}(${target_sha:0:7})" "$rel_script"
  if [[ -n "${ACTIVITY_LOG:-}" && -w "${ACTIVITY_LOG%/*}" ]]; then
    printf '[%s] [AUTO-RELOAD] %s 重载 %s -> %s (%s)\n' \
      "$now_ts" "$rel_script" "$from_label" "$target_tag" "${target_sha:0:7}" >> "$ACTIVITY_LOG" 2>/dev/null || true
  fi

  # 执行循环注册的预释放回调（例如关闭槽位 flock fd）
  if [[ -n "${AUTO_RELOAD_PRE_EXEC_FN:-}" ]] && declare -F "$AUTO_RELOAD_PRE_EXEC_FN" >/dev/null 2>&1; then
    "$AUTO_RELOAD_PRE_EXEC_FN" || true
  fi

  # 清除由旧版 workflow.env / preset 派生的环境变量，确保新版配置能够完整重新加载
  if declare -p _GONGCAO_DERIVED_KEYS >/dev/null 2>&1 && (( ${#_GONGCAO_DERIVED_KEYS[@]} > 0 )); then
    local _dk=""
    for _dk in "${_GONGCAO_DERIVED_KEYS[@]}"; do
      [[ -n "$_dk" ]] && unset "$_dk" 2>/dev/null || true
    done
  fi

  export GONGCAO_SOURCE_DIR
  export GONGCAO_RELEASES_DIR
  export GONGCAO_RELOAD_MANAGED=1
  export GONGCAO_ACTIVE_TAG="$target_tag"
  export GONGCAO_ACTIVE_SHA="$target_sha"
  export AUTO_RELOAD_ENABLED=1
  export AUTO_RELOAD_TAG="${AUTO_RELOAD_TAG:-v*}"
  unset AUTO_RELOAD_SKIP_FAILED 2>/dev/null || true

  local bash_bin=""
  bash_bin="$(auto_reload_resolve_bin bash)" || bash_bin="/usr/bin/bash"
  exec "$bash_bin" "${release_dir}/${rel_script}" "$@"
}
