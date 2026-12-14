# 宿主机确定性 Diff 分类统计、Issue 测试估算解析与规模复核信号助手。
# 供 lib/issue-loop.sh（提交前拦截与 PR 呈现）与 review-loop.sh（评审客观算账）共用。

_diff_path_matches_globs() {
  local path="$1"
  local globs="${2:-}"
  [[ -n "$globs" ]] || return 1
  local pat=""
  local -a items=()
  IFS=',' read -r -a items <<<"$globs"
  for pat in "${items[@]}"; do
    pat="${pat#"${pat%%[![:space:]]*}"}"
    pat="${pat%"${pat##*[![:space:]]}"}"
    [[ -z "$pat" ]] && continue
    # 支持把 ** 简化为 bash extglob 友好的 * 匹配
    pat="${pat//\*\*/*}"
    # shellcheck disable=SC2053
    if [[ "$path" == $pat ]]; then
      return 0
    fi
  done
  return 1
}

classify_diff_path() {
  local p="$1"
  local low="${p,,}"
  local base="${low##*/}"

  if _diff_path_matches_globs "$p" "${DIFF_DOCS_GLOBS:-}"; then
    printf 'docs'
    return
  fi
  if _diff_path_matches_globs "$p" "${DIFF_QA_GLOBS:-}"; then
    printf 'qa'
    return
  fi
  if _diff_path_matches_globs "$p" "${DIFF_TEST_GLOBS:-}"; then
    printf 'test'
    return
  fi

  if [[ "${REPO_SLUG:-}" == simonjiao__airdb && "$p" == scripts/release-readiness.py ]]; then
    printf 'qa'
    return
  fi

  # 文档优先判定（避免 qa/README.md 误计入 QA 驱动代码）
  case "$low" in
    docs/*|*/docs/*|*.md|readme|readme.*|changelog|changelog.*|license|license.*)
      printf 'docs'
      return
      ;;
  esac

  # QA / E2E 维护入口、驱动脚本及其配套测试（如 qa/test-browser-runtime.cjs、qa/test_environment.py）
  # 优先归入 qa 桶，避免 QA 脚本自身单测挤占 Issue 估算的产品内部测试（test）预算
  case "$low" in
    qa/*|*/qa/*|e2e/*|*/e2e/*|playwright/*|*/playwright/*)
      printf 'qa'
      return
      ;;
  esac

  # 产品内部自动化单元测试 / 模块测试
  if [[ "$low" == */src/test/* || "$low" == src/test/* \
     || "$low" == tests/* || "$low" == */tests/* \
     || "$low" == test/* || "$low" == */test/* \
     || "$low" == __tests__/* || "$low" == */__tests__/* \
     || "$base" == *.test.* || "$base" == *.spec.* \
     || "$base" == *_test.* || "$base" == test_*.* || "$base" == test-*.* \
     || "$p" == *Test.java || "$p" == *Tests.java || "$p" == *IT.java ]]; then
    printf 'test'
    return
  fi

  printf 'prod'
}

is_qa_infra_path() {
  local p="$1"
  local low="${p,,}"
  local base="${low##*/}"
  case "$low" in
    qa/browser-runtime*|qa/env.*|qa/dind/*|qa/ci/*|qa/lib/*|qa/helpers/*|qa/common/*|e2e/helpers/*|e2e/runtime/*)
      return 0
      ;;
  esac
  if [[ "$low" == qa/* && "$base" == *runtime* && "$base" != test* ]]; then
    return 0
  fi
  return 1
}

# 识别针对 QA 脚手架自身的单元测试文件（如 qa/test_environment.py、qa/test-browser-runtime.cjs）；
# 不将 Playwright E2E 入口（*.spec.*）误判为 QA 自身单测。
is_qa_test_path() {
  local p="$1"
  local low="${p,,}"
  local base="${low##*/}"
  case "$low" in
    qa/*|*/qa/*|e2e/*|*/e2e/*|playwright/*|*/playwright/*) ;;
    *) return 1 ;;
  esac
  if [[ "$base" == test_*.* || "$base" == test-*.* || "$base" == *_test.* || "$base" == *.test.* ]]; then
    return 0
  fi
  return 1
}

# 过滤掉中途复核/返工追加的「剩余/增量预计」行，避免把已有 PR 之上的剩余增量估算误判为整单累计硬上限
filter_total_budget_text() {
  printf '%s' "${1:-}" | grep -viE '(剩余[[:space:]]*(生产|产品|部署|内部测试|测试|长期[[:space:]]*QA|QA|代码|增量)|增量预计|本轮增量|返工增量)' || true
}

# 从 Issue 正文中提取「生产代码 / 生产约 / 生产参考 / 生产 BE...共 X–Y 行」行数估算上限（提取不到返回 0）
parse_issue_prod_budget() {
  local text="${1:-}"
  local match="" nums="" upper="0" n=""
  if [[ -z "$text" ]]; then
    printf '%s' "${2:-0}"
    return
  fi

  text="$(filter_total_budget_text "$text")"
  match="$(printf '%s' "$text" | grep -oiE '((^|[^a-zA-Z0-9_])prod(uction)?([[:space:]]+code)?([[:space:]]+budget)?|生产代码|生产参考|生产规模|生产新增|生产约|产品代码)[^0-9，,；;。、\n]{0,12}[0-9]+([[:space:]]*[-–—~至到][[:space:]]*[0-9]+)?[[:space:]]*(行|lines?)' | head -n 1 || true)"
  if [[ -z "$match" ]]; then
    # 兼容中文拆分汇总写法，如「生产 BE 230–380、FE 60–100，共 290–480 行」
    match="$(printf '%s' "$text" | grep -oiE '生产([[:space:]]*(BE|FE|后端|前端|服务端|客户端)|(代码|参考|规模|新增|约))[^；;。\n]{0,60}(共|合计|总计)[[:space:]]*约?[[:space:]]*[0-9]+([[:space:]]*[-–—~至到][[:space:]]*[0-9]+)?([[:space:]]*(行|lines?)|[[:space:]]*[、，,][^。\n]{0,60}行)' | head -n 1 || true)"
    if [[ -n "$match" ]]; then
      match="$(printf '%s' "$match" | sed -E 's/^.*(共|合计|总计)//')"
      match="${match%%[、，,]*}"
    fi
  fi
  if [[ -z "$match" ]]; then
    # 兼容同句末共用单位写法，如「生产代码 200–300、内部测试 80–120 行」（仅限直接整单数字，禁止误把 BE/FE 分项当整单）
    match="$(printf '%s' "$text" | grep -oiE '(生产代码|生产参考|生产规模|生产新增|生产约|产品代码)[[:space:]:：约粗估算预算参考]{0,8}[0-9]+([[:space:]]*[-–—~至到][[:space:]]*[0-9]+)?[[:space:]]*[、，,][^。\n]{0,60}行' | head -n 1 || true)"
    [[ -n "$match" ]] && match="${match%%[、，,]*}"
  fi
  if [[ -z "$match" ]]; then
    printf '%s' "${2:-0}"
    return
  fi

  nums="$(printf '%s' "$match" | grep -oE '[0-9]+' || true)"
  while IFS= read -r n; do
    [[ "$n" =~ ^[0-9]+$ ]] || continue
    if (( n > upper )); then
      upper="$n"
    fi
  done <<<"$nums"
  printf '%s' "$upper"
}

# 从 Issue 正文中提取「必要测试 / 测试约」行数估算上限（提取不到返回 0）
parse_issue_test_budget() {
  local text="${1:-}"
  local match="" nums="" upper="0" n=""
  if [[ -z "$text" ]]; then
    printf '%s' "${2:-0}"
    return
  fi

  text="$(filter_total_budget_text "$text")"
  match="$(printf '%s' "$text" | grep -oiE '(必要测试|内部测试|单元测试|测试代码|测试规模|test budget|tests?)[^0-9，,；;。、\n]{0,12}[0-9]+([[:space:]]*[-–—~至到][[:space:]]*[0-9]+)?[[:space:]]*(行|lines?)' | head -n 1 || true)"
  if [[ -z "$match" ]]; then
    # 兼容同句末共用单位写法，如「内部测试 90–150、长期 QA 0–50、文档 20–35 行」
    match="$(printf '%s' "$text" | grep -oiE '(必要测试|内部测试|单元测试|测试代码|测试规模)[^0-9，,；;。、\n]{0,12}[0-9]+([[:space:]]*[-–—~至到][[:space:]]*[0-9]+)?[[:space:]]*[、，,][^。\n]{0,60}行' | head -n 1 || true)"
    [[ -n "$match" ]] && match="${match%%[、，,]*}"
  fi
  if [[ -z "$match" ]]; then
    printf '%s' "${2:-0}"
    return
  fi

  nums="$(printf '%s' "$match" | grep -oE '[0-9]+' || true)"
  while IFS= read -r n; do
    [[ "$n" =~ ^[0-9]+$ ]] || continue
    if (( n > upper )); then
      upper="$n"
    fi
  done <<<"$nums"
  printf '%s' "$upper"
}

# Dev 启动前校验。缺少整单预算或某项显式估算无法解析时，由宿主机报告 blocked。
issue_budget_error() {
  local body="$1" prod="$2" tests="$3" qa="$4"
  local missing="" text
  text="$(filter_total_budget_text "$body")"
  if [[ "$prod" == missing && "$tests" == missing && "$qa" == missing ]]; then
    missing="未识别到生产代码、内部测试或长期 QA 的有效整单预算"
  else
    local declaration='[[:space:]]*([:：]|(粗估|估算|预算|参考|约)|[0-9])'
    if [[ "$prod" == missing && "$text" =~ (生产代码|生产规模|生产参考|生产新增|生产约|产品代码|production[[:space:]]+code[[:space:]]+budget)${declaration} ]]; then missing+=" 生产代码"; fi
    if [[ "$tests" == missing && "$text" =~ (内部测试|必要测试|测试规模|单元测试|测试代码|test[[:space:]]+budget)${declaration} ]]; then missing+=" 内部测试"; fi
    if [[ "$qa" == missing && "$text" =~ (长期[[:space:]]*QA|QA[[:space:]]*(驱动|入口|预算)|qa[[:space:]]+budget)${declaration} ]]; then missing+=" 长期QA"; fi
    if [[ -n "$missing" ]]; then
      missing="无法解析已声明的预算：${missing# }"
    elif [[ "$prod $tests $qa" != *[1-9]* ]]; then
      missing="生产代码、内部测试、长期 QA 至少一类的新增行数预算上限须大于 0"
    fi
  fi
  if [[ -n "$missing" ]]; then
    printf '%s。请在 Issue 正文逐项写整单新增行数，例如「生产代码：320–540 行」「内部测试：80–150 行」「长期 QA 预算：0–50 行」，再交回 Dev。' "$missing"
  fi
}

# 仅对 Issue 正文中的预算声明（解析结果与解析错误）生成指纹，忽略无关正文编辑。
issue_budget_signature() {
  local body="${1:-}"
  local prod tests qa err
  prod="$(parse_issue_prod_budget "$body" missing)"
  tests="$(parse_issue_test_budget "$body" missing)"
  qa="$(parse_issue_qa_budget "$body" missing)"
  err="$(issue_budget_error "$body" "$prod" "$tests" "$qa")"
  printf '%s|%s|%s|%s' "$prod" "$tests" "$qa" "$err"
}

# Dev 与 Review 共用：仅当 Issue 正文中的预算声明相对登记修复预算时实际发生变化，才切回 Issue 正文预算；
# 若新正文预算不可解析，不静默回退旧修复预算，交由上游 issue_budget_error 明确阻塞。
resolve_effective_budget_body() {
  local jq_bin="$1"
  local acceptance_dir="$2"
  local body="${3:-}"
  if [[ -s "$acceptance_dir/repair.json" ]]; then
    if [[ -s "$acceptance_dir/repair-budget.json" ]]; then
      local saved_sig="" cur_sig=""
      saved_sig="$("$jq_bin" -r '.budget_sig // ""' "$acceptance_dir/repair-budget.json" 2>/dev/null || true)"
      cur_sig="$(issue_budget_signature "$body")"
      if [[ -n "$saved_sig" && "$saved_sig" == "$cur_sig" ]]; then
        "$jq_bin" -r '.text // ""' "$acceptance_dir/repair-budget.json"
        return 0
      fi
    elif [[ -s "$acceptance_dir/repair-budget.txt" ]]; then
      cat -- "$acceptance_dir/repair-budget.txt"
      return 0
    fi
  fi
  printf '%s' "$body"
}

# 计算相对 base_ref 的分类增删行数统计（输出紧凑 JSON）
# 参数：git_bin jq_bin repo_or_wt base_ref [head_ref_or_WORKTREE]
compute_diff_metrics() {
  local git_bin="$1"
  local jq_bin="$2"
  local wt="$3"
  local base_ref="$4"
  local target="${5:-WORKTREE}"

  local compare_base="$base_ref"
  local mb=""
  if [[ "$target" == "WORKTREE" ]]; then
    mb="$("$git_bin" -C "$wt" merge-base "$base_ref" HEAD 2>/dev/null || true)"
    # 若工作树正处于未提交的合并态（如 prepare_base_merge 合入最新主干后留下 MERGE_HEAD），
    # 合并提交落地后的 merge-base 将推进到 merge-base(base_ref, MERGE_HEAD)，
    # 避免把主干期间其他已合入 PR 的增量误计入当前分支。
    local merge_head="" mb_merge=""
    merge_head="$("$git_bin" -C "$wt" rev-parse -q --verify MERGE_HEAD 2>/dev/null || true)"
    if [[ -n "$merge_head" ]]; then
      mb_merge="$("$git_bin" -C "$wt" merge-base "$base_ref" "$merge_head" 2>/dev/null || true)"
      if [[ -n "$mb_merge" ]] && { [[ -z "$mb" ]] || "$git_bin" -C "$wt" merge-base --is-ancestor "$mb" "$mb_merge" 2>/dev/null; }; then
        mb="$mb_merge"
      fi
    fi
  else
    mb="$("$git_bin" -C "$wt" merge-base "$base_ref" "$target" 2>/dev/null || true)"
  fi
  [[ -n "$mb" ]] && compare_base="$mb"

  local prod_add=0 prod_del=0 prod_files=0
  local test_add=0 test_del=0 test_files=0
  local qa_add=0 qa_del=0 qa_files=0
  local qa_test_add=0 qa_test_del=0 qa_test_files=0
  local docs_add=0 docs_del=0 docs_files=0
  local -a qa_infra_list=()
  local -a qa_test_list=()
  local -a file_rows=()
  local -A added_files_map=()

  local numstat_out="" added_out="" af=""
  if [[ "$target" == "WORKTREE" ]]; then
    numstat_out="$("$git_bin" -C "$wt" -c core.quotePath=false diff --numstat "$compare_base" 2>/dev/null || true)"
    added_out="$("$git_bin" -C "$wt" -c core.quotePath=false diff --diff-filter=A --name-only "$compare_base" 2>/dev/null || true)"
  else
    numstat_out="$("$git_bin" -C "$wt" -c core.quotePath=false diff --numstat "${compare_base}..${target}" 2>/dev/null || true)"
    added_out="$("$git_bin" -C "$wt" -c core.quotePath=false diff --diff-filter=A --name-only "${compare_base}..${target}" 2>/dev/null || true)"
  fi
  while IFS= read -r af; do
    [[ -z "$af" ]] && continue
    added_files_map["$af"]=1
  done <<<"$added_out"

  local add="" del="" fpath="" cat_name="" is_new="0"
  while IFS=$'\t' read -r add del fpath; do
    [[ -z "$fpath" ]] && continue
    # 处理 rename 形式 "a/{old => new}/b" 或 "old => new"，取目标路径
    if [[ "$fpath" == *" => "* ]]; then
      if [[ "$fpath" =~ ^(.*)\{[^}]*[[:space:]]=\>[[:space:]]([^}]*)\}(.*)$ ]]; then
        fpath="${BASH_REMATCH[1]}${BASH_REMATCH[2]}${BASH_REMATCH[3]}"
      else
        fpath="${fpath##* => }"
      fi
    fi
    [[ "$add" =~ ^[0-9]+$ ]] || add=0
    [[ "$del" =~ ^[0-9]+$ ]] || del=0
    cat_name="$(classify_diff_path "$fpath")"
    is_new="0"
    [[ -n "${added_files_map[$fpath]:-}" ]] && is_new="1"
    case "$cat_name" in
      prod)
        prod_add=$((prod_add + add)); prod_del=$((prod_del + del)); prod_files=$((prod_files + 1))
        file_rows+=("${fpath}"$'\t'"${cat_name}"$'\t'"${add}"$'\t'"${del}"$'\t'"${is_new}")
        ;;
      test)
        test_add=$((test_add + add)); test_del=$((test_del + del)); test_files=$((test_files + 1))
        file_rows+=("${fpath}"$'\t'"${cat_name}"$'\t'"${add}"$'\t'"${del}"$'\t'"${is_new}")
        ;;
      qa)
        qa_add=$((qa_add + add)); qa_del=$((qa_del + del)); qa_files=$((qa_files + 1))
        file_rows+=("${fpath}"$'\t'"${cat_name}"$'\t'"${add}"$'\t'"${del}"$'\t'"${is_new}")
        if is_qa_infra_path "$fpath"; then
          qa_infra_list+=("$fpath")
        fi
        if is_qa_test_path "$fpath"; then
          qa_test_add=$((qa_test_add + add)); qa_test_del=$((qa_test_del + del)); qa_test_files=$((qa_test_files + 1))
          qa_test_list+=("$fpath")
        fi
        ;;
      docs) docs_add=$((docs_add + add)); docs_del=$((docs_del + del)); docs_files=$((docs_files + 1)) ;;
    esac
  done <<<"$numstat_out"

  # 工作树模式下把未跟踪的新建文件也纳入统计（Dev 沙箱内不执行 git add）
  if [[ "$target" == "WORKTREE" ]]; then
    local untracked_out="" ufile="" ulines=0
    untracked_out="$("$git_bin" -C "$wt" ls-files --others --exclude-standard 2>/dev/null || true)"
    while IFS= read -r ufile; do
      [[ -z "$ufile" ]] && continue
      ulines=0
      if [[ -f "${wt}/${ufile}" ]]; then
        ulines="$(wc -l < "${wt}/${ufile}" 2>/dev/null | tr -d '[:space:]' || printf '0')"
        [[ "$ulines" =~ ^[0-9]+$ ]] || ulines=0
      fi
      cat_name="$(classify_diff_path "$ufile")"
      case "$cat_name" in
        prod)
          prod_add=$((prod_add + ulines)); prod_files=$((prod_files + 1))
          file_rows+=("${ufile}"$'\t'"${cat_name}"$'\t'"${ulines}"$'\t'"0"$'\t'"1")
          ;;
        test)
          test_add=$((test_add + ulines)); test_files=$((test_files + 1))
          file_rows+=("${ufile}"$'\t'"${cat_name}"$'\t'"${ulines}"$'\t'"0"$'\t'"1")
          ;;
        qa)
          qa_add=$((qa_add + ulines)); qa_files=$((qa_files + 1))
          file_rows+=("${ufile}"$'\t'"${cat_name}"$'\t'"${ulines}"$'\t'"0"$'\t'"1")
          if is_qa_infra_path "$ufile"; then
            qa_infra_list+=("$ufile")
          fi
          if is_qa_test_path "$ufile"; then
            qa_test_add=$((qa_test_add + ulines)); qa_test_files=$((qa_test_files + 1))
            qa_test_list+=("$ufile")
          fi
          ;;
        docs) docs_add=$((docs_add + ulines)); docs_files=$((docs_files + 1)) ;;
      esac
    done <<<"$untracked_out"
  fi

  local qa_infra_json='[]'
  if (( ${#qa_infra_list[@]} > 0 )); then
    qa_infra_json="$(printf '%s\n' "${qa_infra_list[@]}" | "$jq_bin" -Rsc 'split("\n") | map(select(length > 0)) | unique')"
  fi

  local qa_test_json='[]'
  if (( ${#qa_test_list[@]} > 0 )); then
    qa_test_json="$(printf '%s\n' "${qa_test_list[@]}" | "$jq_bin" -Rsc 'split("\n") | map(select(length > 0)) | unique')"
  fi

  local top_files_json='[]'
  if (( ${#file_rows[@]} > 0 )); then
    top_files_json="$(printf '%s\n' "${file_rows[@]}" | "$jq_bin" -Rsc '
      split("\n")
      | map(select(length > 0) | split("\t") | select(length >= 5) | {
          path: .[0],
          category: .[1],
          added: ((.[2] | tonumber?) // 0),
          deleted: ((.[3] | tonumber?) // 0),
          is_new: (.[4] == "1")
        })
      | map(select(.added > 0))
      | sort_by(-.added, .path)
      | .[:5]
    ')"
  fi

  local test_or_qa_changed=false
  if (( test_files > 0 || qa_files > 0 )); then
    test_or_qa_changed=true
  fi

  "$jq_bin" -nc \
    --argjson prod_add "$prod_add" --argjson prod_del "$prod_del" --argjson prod_files "$prod_files" \
    --argjson test_add "$test_add" --argjson test_del "$test_del" --argjson test_files "$test_files" \
    --argjson qa_add "$qa_add" --argjson qa_del "$qa_del" --argjson qa_files "$qa_files" \
    --argjson qa_test_add "$qa_test_add" --argjson qa_test_del "$qa_test_del" --argjson qa_test_files "$qa_test_files" \
    --argjson docs_add "$docs_add" --argjson docs_del "$docs_del" --argjson docs_files "$docs_files" \
    --argjson qa_infra_files "$qa_infra_json" \
    --argjson qa_test_files_list "$qa_test_json" \
    --argjson top_files "$top_files_json" \
    --argjson test_or_qa_changed "$test_or_qa_changed" \
    '{
      prod: {added: $prod_add, deleted: $prod_del, files: $prod_files},
      test: {added: $test_add, deleted: $test_del, files: $test_files},
      qa:   {added: $qa_add,   deleted: $qa_del,   files: $qa_files},
      qa_test: {added: $qa_test_add, deleted: $qa_test_del, files: $qa_test_files},
      docs: {added: $docs_add, deleted: $docs_del, files: $docs_files},
      qa_infra_files: $qa_infra_files,
      qa_test_files: $qa_test_files_list,
      top_files: $top_files,
      test_or_qa_changed: $test_or_qa_changed
    }'
}

# 从 Issue 正文中提取显式「QA 驱动 / QA 预算 / qa budget」行数估算上限（提取不到返回 0；
# 刻意忽略 "长期 QA >50 行核对" / ">150 行专项审查" 这类比较阈值说明，避免误把告警线当硬预算）
parse_issue_qa_budget() {
  local text="${1:-}"
  local match="" nums="" upper="0" n=""
  if [[ -z "$text" ]]; then
    printf '%s' "${2:-0}"
    return
  fi

  text="$(filter_total_budget_text "$text")"
  match="$(printf '%s' "$text" | grep -oiE '((^|[^a-zA-Z0-9_])(qa|e2e)[[:space:]]+(driver|script|budget)|QA[[:space:]]*(驱动|入口|脚本|估算|预算|参考|约|增量)|长期[[:space:]]*QA([[:space:]]*(约|估算|预算|参考|增量))?)[:：约 ]{0,6}[0-9]+([[:space:]]*[-–—~至到][[:space:]]*[0-9]+)?[[:space:]]*(行|lines?)' | head -n 1 || true)"
  if [[ -z "$match" ]]; then
    # 兼容同句末共用单位写法，如「内部测试 90–150、长期 QA 0–50、文档 20–35 行」
    match="$(printf '%s' "$text" | grep -oiE '(QA[[:space:]]*(驱动|入口|脚本|估算|预算|参考|约|增量)|长期[[:space:]]*QA([[:space:]]*(约|估算|预算|参考|增量))?)[:：约 ]{0,6}[0-9]+([[:space:]]*[-–—~至到][[:space:]]*[0-9]+)?[[:space:]]*[、，,][^。\n]{0,60}行' | head -n 1 || true)"
    [[ -n "$match" ]] && match="${match%%[、，,]*}"
  fi
  if [[ -z "$match" ]]; then
    printf '%s' "${2:-0}"
    return
  fi

  nums="$(printf '%s' "$match" | grep -oE '[0-9]+' || true)"
  while IFS= read -r n; do
    [[ "$n" =~ ^[0-9]+$ ]] || continue
    if (( n > upper )); then
      upper="$n"
    fi
  done <<<"$nums"
  printf '%s' "$upper"
}

# 根据宿主机实测规模与 Issue 估算，输出需要说明理由/人工或评审复核的信号列表（无触发时输出空）
evaluate_size_review_triggers() {
  local jq_bin="$1"
  local metrics_json="$2"
  local test_budget="${3:-0}"
  local prod_budget="${4:-0}"
  local qa_budget="${5:-0}"
  local qa_limit="${QA_SIZE_REVIEW_THRESHOLD:-150}"
  local default_test_min="${TEST_SIZE_REVIEW_MIN:-80}"

  [[ "$test_budget" =~ ^[0-9]+$ ]] || test_budget=0
  [[ "$prod_budget" =~ ^[0-9]+$ ]] || prod_budget=0
  [[ "$qa_budget" =~ ^[0-9]+$ ]] || qa_budget=0
  [[ "$qa_limit" =~ ^[0-9]+$ ]] || qa_limit=150
  [[ "$default_test_min" =~ ^[0-9]+$ ]] || default_test_min=80

  "$jq_bin" -r \
    --argjson budget "$test_budget" \
    --argjson prod_budget "$prod_budget" \
    --argjson qa_budget "$qa_budget" \
    --argjson qa_limit "$qa_limit" \
    --argjson test_min "$default_test_min" \
    '
    def qa_effective: (if .prod.added == 0 then (.qa.added - (.qa_test.added // 0)) else .qa.added end);
    def qa_test_note: (if .prod.added == 0 and ((.qa_test.added // 0) > 0) then "（不含 QA 自身单测 +" + ((.qa_test.added // 0) | tostring) + " 行）" else "" end);
    [
      (if $prod_budget > 0 and (.prod.added > $prod_budget) then
        "生产代码新增 +" + (.prod.added | tostring) + " 行，超出 Issue 参考上限 " + ($prod_budget | tostring) + " 行"
      else empty end),
      (if $budget > 0 and (.test.added > $budget) then
        "内部测试新增 +" + (.test.added | tostring) + " 行，超出 Issue 估算上限 " + ($budget | tostring) + " 行"
      elif $budget == 0 and (.test.added > $test_min) and ((.test.added * 2) > (.prod.added * 3)) then
        "内部测试新增 +" + (.test.added | tostring) + " 行（产品代码 +" + (.prod.added | tostring) + " 行），超出默认复核比例阈值"
      else empty end),
      (if $qa_budget > 0 and (qa_effective > $qa_budget) then
        "QA 维护入口/驱动新增 +" + (qa_effective | tostring) + " 行" + qa_test_note + "，超出 Issue QA 估算上限 " + ($qa_budget | tostring) + " 行"
      elif $qa_budget == 0 and (qa_effective > $qa_limit) then
        "QA 维护入口/驱动新增 +" + (qa_effective | tostring) + " 行" + qa_test_note + "，超出默认 " + ($qa_limit | tostring) + " 行复核阈值"
      elif $qa_budget == 0 and (.prod.added > 0) and (.qa.added > 80) and (.qa.added > .prod.added) then
        "QA 维护入口/驱动新增 +" + (.qa.added | tostring) + " 行已超过生产代码增量（+" + (.prod.added | tostring) + " 行），须核查是否将一次性验收探针/造数沉淀为长期维护代码"
      else empty end),
      (if (.prod.added > 0) and ((.qa_test.added // 0) > 0) then
        "功能 PR 新增了针对 QA 脚手架自身的单元测试（+" + ((.qa_test.added // 0) | tostring) + " 行：" + (((.qa_test_files // []) | map("`" + . + "`")) | join("、")) + "），须核查是否将产品验收扩散到 QA 自身可靠性并收回非必要 QA 单测"
      else empty end),
      (if ((.qa_infra_files // []) | length) > 0 then
        "改动涉及通用 QA 运行时/基础设施文件（" + ((.qa_infra_files | map("`" + . + "`")) | join("、")) + "），须说明为何必须在本功能 PR 内修改而非独立拆分"
      else empty end)
    ] | join("\n")
    ' <<<"$metrics_json" 2>/dev/null || true
}

# 硬规模门禁：仅对 Issue 显式给出参考/估算预算的维度（包含显式 0 行；missing 表示该项未指定）检查是否超出硬倍率上限（默认 150% = 1.5x）；
# 未写显式预算的维度（如纯 QA 单未写 QA 行数预算）绝不做一刀切硬拦，仅走软自查与说明。
# 注：纯 QA 单（prod.added == 0）的 QA 驱动预算仅统计长期 QA 驱动本身（扣除 qa_test 自身单测），避免 QA 驱动与 QA 单测重复挤压同一上限；
# 功能 PR（prod.added > 0）仍按 .qa.added 合并统计，防止在功能 PR 中借 qa/test_* 绕过 QA 预算。
evaluate_hard_size_breaches() {
  local jq_bin="$1"
  local metrics_json="$2"
  local test_budget="${3:-missing}"
  local prod_budget="${4:-missing}"
  local qa_budget="${5:-missing}"
  local mult_pct="${6:-${HARD_SIZE_MULTIPLIER_PCT:-150}}"

  [[ "$test_budget" =~ ^[0-9]+$ ]] || test_budget=-1
  [[ "$prod_budget" =~ ^[0-9]+$ ]] || prod_budget=-1
  [[ "$qa_budget" =~ ^[0-9]+$ ]] || qa_budget=-1
  [[ "$mult_pct" =~ ^[0-9]+$ ]] || mult_pct=150

  if (( mult_pct <= 0 )); then
    return 0
  fi

  "$jq_bin" -r \
    --argjson test_budget "$test_budget" \
    --argjson prod_budget "$prod_budget" \
    --argjson qa_budget "$qa_budget" \
    --argjson mult_pct "$mult_pct" \
    '
    def cap($b): ((($b * $mult_pct) + 99) / 100 | floor);
    def qa_effective: (if .prod.added == 0 then (.qa.added - (.qa_test.added // 0)) else .qa.added end);
    def qa_test_note: (if .prod.added == 0 and ((.qa_test.added // 0) > 0) then "（不含 QA 自身单测 +" + ((.qa_test.added // 0) | tostring) + " 行）" else "" end);
    [
      (if $prod_budget >= 0 and (.prod.added > cap($prod_budget)) then
        (cap($prod_budget)) as $c
        | "- 生产代码新增 +" + (.prod.added | tostring) + " 行，超过 Issue 参考上限（" + ($prod_budget | tostring) + " 行）的 " + ($mult_pct | tostring) + "% 硬上限（" + ($c | tostring) + " 行），至少还需精简 " + ((.prod.added - $c) | tostring) + " 行"
      else empty end),
      (if $test_budget >= 0 and (.test.added > cap($test_budget)) then
        (cap($test_budget)) as $c
        | "- 内部测试新增 +" + (.test.added | tostring) + " 行，超过 Issue 估算上限（" + ($test_budget | tostring) + " 行）的 " + ($mult_pct | tostring) + "% 硬上限（" + ($c | tostring) + " 行），至少还需精简 " + ((.test.added - $c) | tostring) + " 行"
      else empty end),
      (if $qa_budget >= 0 and (qa_effective > cap($qa_budget)) then
        (cap($qa_budget)) as $c
        | "- QA 维护入口/驱动新增 +" + (qa_effective | tostring) + " 行" + qa_test_note + "，超过 Issue QA 估算上限（" + ($qa_budget | tostring) + " 行）的 " + ($mult_pct | tostring) + "% 硬上限（" + ($c | tostring) + " 行），至少还需精简 " + ((qa_effective - $c) | tostring) + " 行"
      else empty end)
    ] | join("\n")
    ' <<<"$metrics_json" 2>/dev/null || true
}

# 将分类统计渲染为 Markdown 表格与复核提示
render_diff_metrics_markdown() {
  local jq_bin="$1"
  local metrics_json="$2"
  local test_budget="${3:-0}"
  local prod_budget="${4:-0}"
  local qa_budget="${5:-0}"
  local triggers=""
  triggers="$(evaluate_size_review_triggers "$jq_bin" "$metrics_json" "$test_budget" "$prod_budget" "$qa_budget")"

  local prod_budget_note=""
  if [[ "$prod_budget" =~ ^[0-9]+$ ]] && (( prod_budget > 0 )); then
    prod_budget_note="（Issue 参考上限：${prod_budget} 行）"
  fi

  local budget_note=""
  if [[ "$test_budget" =~ ^[0-9]+$ ]] && (( test_budget > 0 )); then
    budget_note="（Issue 测试估算上限：${test_budget} 行）"
  fi

  local qa_budget_note=""
  if [[ "$qa_budget" =~ ^[0-9]+$ ]] && (( qa_budget > 0 )); then
    qa_budget_note="（Issue QA 估算上限：${qa_budget} 行）"
  fi

  local table=""
  table="$("$jq_bin" -r --arg pnote "$prod_budget_note" --arg bnote "$budget_note" --arg qnote "$qa_budget_note" '
    "| 类别 | 文件数 | 新增行 | 删除行 |\n"
    + "| --- | ---: | ---: | ---: |\n"
    + "| 生产代码" + $pnote + " | " + (.prod.files|tostring) + " | +" + (.prod.added|tostring) + " | -" + (.prod.deleted|tostring) + " |\n"
    + "| 内部测试" + $bnote + " | " + (.test.files|tostring) + " | +" + (.test.added|tostring) + " | -" + (.test.deleted|tostring) + " |\n"
    + "| QA 驱动与入口" + $qnote + " | " + (.qa.files|tostring) + " | +" + (.qa.added|tostring) + " | -" + (.qa.deleted|tostring) + " |\n"
    + (if ((.qa_test.files // 0) > 0) then
        "| └ 其中 QA 自身单测 | " + (.qa_test.files|tostring) + " | +" + (.qa_test.added|tostring) + " | -" + (.qa_test.deleted|tostring) + " |\n"
      else "" end)
    + "| 文档 | " + (.docs.files|tostring) + " | +" + (.docs.added|tostring) + " | -" + (.docs.deleted|tostring) + " |"
  ' <<<"$metrics_json")"

  printf '%s\n' "$table"
  if [[ -n "$triggers" ]]; then
    printf '\n**规模/范围复核信号**：\n'
    while IFS= read -r _t; do
      [[ -z "$_t" ]] && continue
      printf -- '- %s\n' "$_t"
    done <<<"$triggers"

    local top_lines=""
    top_lines="$("$jq_bin" -r '
      (.top_files // [])[:3]
      | map("- `" + .path + "`" + (if .is_new then " [新建]" else "" end) + "（" + .category + "，+" + (.added | tostring) + " / -" + (.deleted | tostring) + "）")
      | join("\n")
    ' <<<"$metrics_json" 2>/dev/null || true)"
    if [[ -n "$top_lines" ]]; then
      printf '\n**最大新增文件（Top 3，优先核查复用/去重）**：\n%s\n' "$top_lines"
    fi
  fi
}
