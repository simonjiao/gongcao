def nonblank: type == "string" and test("\\S");

def valid_plan_id:
  type == "string" and test("^[A-Za-z0-9][A-Za-z0-9._-]*$");

def valid_e2e_plan:
  type == "array"
  and length > 0
  and all(type == "object" and (.id | valid_plan_id))
  and (([.[] | .id] | length) == ([.[] | .id] | unique | length));

def valid_e2e_checks:
  type == "array"
  and all(nonblank and (test("[\\r\\n]") | not))
  and length == (unique | length);

def review_metadata:
  "<!-- codex-review-meta:" as $prefix
  | split("\n") | map(rtrimstr("\r") | select(startswith($prefix))) | last
  | if . == null then error("缺少评审元数据")
    elif endswith(" -->") | not then error("评审元数据未闭合")
    else ltrimstr($prefix) | rtrimstr(" -->") | fromjson
    end;

def approved_e2e_checks($sha; $previous_sha):
  if type != "object" then error("评审元数据格式无效")
  elif .head_sha != $sha and ($previous_sha == "" or .head_sha != $previous_sha) then
    error("评审提交与当前提交不匹配")
  elif .verdict != "approve" then error("缺少通过评审的结论")
  elif has("e2e_checks") | not then [] # 已有签核生成时尚无必验场景字段
  elif .e2e_checks | valid_e2e_checks then .e2e_checks | sort
  else error("评审必验场景格式无效")
  end;

def approved_e2e_plan($sha; $previous_sha):
  if type != "object" then []
  elif .head_sha != $sha and ($previous_sha == "" or .head_sha != $previous_sha) then []
  elif .verdict != "approve" then []
  elif (.e2e_plan | type) == "array" then .e2e_plan
  else []
  end;

def numbered_e2e_checks:
  to_entries | map({id: ("E" + ((.key + 1) | tostring)), description: .value});

def required_e2e_items($checks; $plan):
  if ($checks | type == "array" and length == 0) then
    []
  elif ($plan | valid_e2e_plan) then
    [$plan[] | {
      id: .id,
      description: (if (.scenario | nonblank) then .scenario else .id end),
      preserve_first_run: (.preserve_first_run == true)
    }]
  elif ($checks | type == "array") then
    $checks | numbered_e2e_checks | map(. + {preserve_first_run: false})
  else
    []
  end;

def resolve_artifact_path($root; $files):
  if nonblank then
    ($root | rtrimstr("/")) as $base
    | (if $base != "" and startswith($base + "/") then ltrimstr($base + "/")
       elif test("/artifacts-[0-9]{8}-[0-9]{6}/") then sub("^.*/artifacts-[0-9]{8}-[0-9]{6}/"; "")
       else . end)
    | sub("^(\\./)+"; "")
    | . as $path
    | if ($files | index($path)) != null then .
      elif startswith("artifacts/") and ($files | index($path | ltrimstr("artifacts/"))) != null then ltrimstr("artifacts/")
      else null
      end
  else
    null
  end;

def is_first_run_evidence_path:
  test("(^|/)(attempt-1|run-1|first-run)([/._-]|$)");

def missing_e2e_checks($checks; $files; $root; $plan):
  (.scenarios | if type == "array" then map(objects) else [] end) as $scenarios
  | (.evidence_paths | if type == "array" then map(resolve_artifact_path($root; $files) | select(. != null)) else [] end) as $reported
  | required_e2e_items($checks; $plan)
  | map(.id as $id | (.preserve_first_run == true) as $need_first_run
      | [$scenarios[] | select(.id == $id)] as $matches
      | select(($matches | length) != 1 or (
          $matches[0] | (
            .status == "passed"
            and (.details | nonblank)
            and (.details | test("^\\s*(NOT_RUN|未执行)\\b") | not)
            and (.evidence_paths | type == "array" and length > 0 and all(
              resolve_artifact_path($root; $files) as $norm
              | $norm != null and ($reported | index($norm)) != null
            ))
            and (
              ($need_first_run | not)
              or (.evidence_paths | any(resolve_artifact_path($root; $files) | . != null and is_first_run_evidence_path))
            )
          ) | not
        ))
      | .id);

def missing_e2e_checks($checks; $files; $root):
  missing_e2e_checks($checks; $files; $root; []);

def missing_e2e_checks($checks; $files):
  missing_e2e_checks($checks; $files; ""; []);

def valid_acceptance_plan:
  valid_e2e_plan
  and ([.[].scenario] | valid_e2e_checks)
  and all(
    [.scenario,.entrypoint,.capability_basis,.preflight_hint,.action,.expected] | all(nonblank)
  );

def valid_repair_budget:
  type == "object" and (.reason | nonblank)
  and ([.production,.tests,.qa] | all(type == "number" and . >= 0 and floor == .) and add > 0);


def confirmed_acceptance_failure($plan; $files; $root):
  .prerequisites_verified == true
  and (.failure_details | length > 0 and all([.observed,.expected,.reproduction,.closure_criteria] | all(nonblank)))
  and any(.scenarios[]?;
    .id as $id | .status == "failed" and any($plan[]; .id == $id)
    and any(.evidence_paths[]?; resolve_artifact_path($root; $files) != null));

def norm_plan_text:
  if type == "string" then gsub("^\\s+|\\s+$"; "") else "" end;

def same_e2e_plan_item($orig; $item):
  ($orig.scenario | norm_plan_text) == ($item.scenario | norm_plan_text)
  and ($orig.entrypoint | norm_plan_text) == ($item.entrypoint | norm_plan_text)
  and ($orig.preflight_hint | norm_plan_text) == ($item.preflight_hint | norm_plan_text)
  and ($orig.capability_basis | norm_plan_text) == ($item.capability_basis | norm_plan_text)
  and (($orig.preserve_first_run == true) == ($item.preserve_first_run == true))
  and ((($item.action // null) == null) or (($orig.action | norm_plan_text) == ($item.action | norm_plan_text)))
  and ((($item.expected // null) == null) or (($orig.expected | norm_plan_text) == ($item.expected | norm_plan_text)));

def merge_repair_e2e_plan($original):
  (.e2e_plan // []) as $cur_plan
  | (.e2e_checks // []) as $orig_checks
  | ([$original[].id] + [$cur_plan[].id]) as $seed_ids
  | (reduce $cur_plan[] as $item (
      {plan: $original, used_ids: $seed_ids, id_map: {}};
      ([$original[] | select(same_e2e_plan_item(.; $item))] | first) as $equiv
      | if $equiv != null then
          if $equiv.id != $item.id then .id_map[$item.id] = $equiv.id else . end
        elif any($original[]; .id == $item.id) then
          .used_ids as $used
          | (first(range(1; 1000) | "\($item.id)-review-\(.)" | select(. as $cand | ($used | index($cand)) == null))) as $new_id
          | .plan += [$item + {id: $new_id}]
          | .used_ids += [$new_id]
          | .id_map[$item.id] = $new_id
        else
          .plan += [$item]
          | .used_ids += [$item.id]
        end
    )) as $merged
  | ($merged.id_map) as $id_map
  | .e2e_plan = $merged.plan
  | .e2e_checks = (
      (reduce $merged.plan[] as $p (
        [];
        if index($p.scenario) == null then . + [$p.scenario]
        else . + ["\($p.scenario) [\($p.id)]"]
        end
      ))
      + [$orig_checks[] | select(. as $c | any($merged.plan[]; .scenario == $c) | not)]
      | unique
    )
  | if (.requirements_coverage | type) == "array" then
      .requirements_coverage |= map(
        if (.e2e_plan_ids | type) == "array" then
          .e2e_plan_ids |= (map($id_map[.] // .) | unique)
        else . end
      )
    else . end;
