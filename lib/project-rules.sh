# 项目专属规则加载助手（按 <repo_slug> 分目录、按阶段精准注入 prompt）。
# 查找与叠加顺序（存在且非空时依次加载，按真实路径去重）：
#   1) ${SCRIPT_DIR}/projects/<repo_slug>/common.md          （Git 追踪的项目通用规则）
#   2) ${SCRIPT_DIR}/projects/<repo_slug>/<stage>.md         （Git 追踪的阶段专属规则）
#   3) ${PROJECT_RULES_DIR:-${GONGCAO_HOME}/projects}/<repo_slug>/common.md   （可选本机私有覆写）
#   4) ${PROJECT_RULES_DIR:-${GONGCAO_HOME}/projects}/<repo_slug>/<stage>.md  （可选本机私有覆写）
# stage 取值：dev | review | e2e | final-gate

list_project_rule_files() {
  local stage="$1"
  local slug="${2:-${REPO_SLUG:-}}"
  [[ -n "$slug" && -n "$stage" ]] || return 0

  local -a roots=()
  if [[ -n "${SCRIPT_DIR:-}" && -d "${SCRIPT_DIR}/projects/${slug}" ]]; then
    roots+=("${SCRIPT_DIR}/projects/${slug}")
  fi
  local local_root="${PROJECT_RULES_DIR:-${GONGCAO_HOME:-${HOME}/.gongcao}/projects}/${slug}"
  if [[ -d "$local_root" ]]; then
    local local_real="" existing_real="" dup=0 r=""
    local_real="$(cd -- "$local_root" && pwd -P 2>/dev/null || printf '%s' "$local_root")"
    for r in "${roots[@]}"; do
      existing_real="$(cd -- "$r" && pwd -P 2>/dev/null || printf '%s' "$r")"
      if [[ "$existing_real" == "$local_real" ]]; then
        dup=1
        break
      fi
    done
    (( dup == 0 )) && roots+=("$local_root")
  fi

  local dir="" cand=""
  for dir in "${roots[@]}"; do
    for cand in "${dir}/common.md" "${dir}/${stage}.md"; do
      if [[ -f "$cand" && -s "$cand" ]]; then
        printf '%s\n' "$cand"
      fi
    done
  done
}

render_project_rules_section() {
  local stage="$1"
  local slug="${2:-${REPO_SLUG:-}}"
  local -a files=()
  local f=""
  while IFS= read -r f; do
    [[ -n "$f" ]] && files+=("$f")
  done < <(list_project_rule_files "$stage" "$slug")
  (( ${#files[@]} > 0 )) || return 0

  local out="" content="" label=""
  out=$'\n\n'"## 项目专属规则（${slug} · ${stage}）"
  for f in "${files[@]}"; do
    content="$(<"$f")"
    [[ -n "${content//[[:space:]]/}" ]] || continue
    label="${f##*/}"
    out+=$'\n\n'"### 规则来源：\`${label}\`"$'\n'"${content}"
  done
  printf '%s' "$out"
}

hash_project_rules() {
  local stage="$1"
  local slug="${2:-${REPO_SLUG:-}}"
  local sha_bin="${3:-${SHA256SUM_BIN:-sha256sum}}"
  local -a files=()
  local f=""
  while IFS= read -r f; do
    [[ -n "$f" ]] && files+=("$f")
  done < <(list_project_rule_files "$stage" "$slug")
  (( ${#files[@]} > 0 )) || return 0

  local digest=""
  digest="$({
    for f in "${files[@]}"; do
      printf '=== %s ===\n' "$f"
      cat -- "$f"
      printf '\n'
    done
  } | "$sha_bin" 2>/dev/null || true)"
  digest="${digest%% *}"
  [[ -n "$digest" ]] && printf '%s' "${digest:0:16}"
}
