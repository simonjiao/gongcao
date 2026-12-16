#!/usr/bin/bash
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/lib/clean-env.sh"

repo_dir="$(cd -- "${BASH_SOURCE[0]%/*}/.." && pwd)"
fixture="$(mktemp -d)"
trap 'rm -rf -- "$fixture"' EXIT

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

assert_eq() {
  local expected="$1" actual="$2" msg="${3:-mismatch}"
  if [[ "$expected" != "$actual" ]]; then
    fail "${msg}: expected=[${expected}] actual=[${actual}]"
  fi
}

assert_contains() {
  local haystack="$1" needle="$2" msg="${3:-missing substring}"
  if [[ "$haystack" != *"$needle"* ]]; then
    fail "${msg}: expected to contain [${needle}]"
  fi
}

export GONGCAO_HOME="$fixture/home"
export REPO="simonjiao/image_roi_edit"
TASK_BIN="$repo_dir/task.sh"

# ==============================================================================
# 1. Init & SQLite WAL mode verification
# ==============================================================================
init_out="$("$TASK_BIN" init)"
db_path="$(jq -r '.db' <<<"$init_out")"
art_root="$(jq -r '.artifacts_dir' <<<"$init_out")"
[[ -f "$db_path" ]] || fail "tasks.db should exist"
journal_mode="$(python3 -B -c 'import sqlite3,sys; c=sqlite3.connect(sys.argv[1]); print(c.execute("PRAGMA journal_mode").fetchone()[0])' "$db_path")"
assert_eq "wal" "${journal_mode,,}" "SQLite should run in WAL mode"

# ==============================================================================
# 2. Local & GitHub-sourced task creation + external_ref idempotency + update
# ==============================================================================
t1_json="$("$TASK_BIN" create --title "修复 ROI 边缘发灰" --description "要求输出 Before/After 对比图" --priority 10 --labels "visual,roi")"
t1_id="$(jq -r '.id' <<<"$t1_json")"
assert_eq "1" "$t1_id" "first local task id"
assert_eq "local" "$(jq -r '.source' <<<"$t1_json")" "default source"
assert_eq "local-branch" "$(jq -r '.delivery_mode' <<<"$t1_json")" "local default delivery_mode"
assert_eq "todo" "$(jq -r '.state' <<<"$t1_json")" "default state"
t1_sha1="$(jq -r '.description_sha' <<<"$t1_json")"

t1_upd="$("$TASK_BIN" update "$t1_id" --description "要求输出 Before/After 对比图与局部放大图" --add-labels "urgent" --remove-labels "roi")"
t1_sha2="$(jq -r '.description_sha' <<<"$t1_upd")"
[[ "$t1_sha1" != "$t1_sha2" ]] || fail "description_sha should update when description changes"
assert_eq '["urgent","visual"]' "$(jq -c '.labels' <<<"$t1_upd")" "labels updated"

# GitHub-sourced task idempotent upsert
t2_a="$("$TASK_BIN" create --title "Remote GH issue" --source github --external-ref "github:simonjiao/image_roi_edit#42")"
t2_b="$("$TASK_BIN" create --title "Remote GH issue dup" --source github --external-ref "github:simonjiao/image_roi_edit#42")"
assert_eq "true" "$(jq -r '.created' <<<"$t2_a")" "first github task created"
assert_eq "false" "$(jq -r '.created' <<<"$t2_b")" "duplicate external_ref is idempotent"
assert_eq "$(jq -r '.id' <<<"$t2_a")" "$(jq -r '.id' <<<"$t2_b")" "idempotent task id matches"
assert_eq "github-pr" "$(jq -r '.delivery_mode' <<<"$t2_a")" "github default delivery_mode"

# ==============================================================================
# 3. Role & Permission Boundary (agent-* vs host/human)
# ==============================================================================
# Agent allowed operations
TASK_ROLE="agent-dev" "$TASK_BIN" anchor set "$t1_id" checkpoint "reproduced-edge-halo" >/dev/null
assert_eq "reproduced-edge-halo" "$(TASK_ROLE="agent-dev" "$TASK_BIN" anchor get "$t1_id" checkpoint)" "agent can write working anchor"
TASK_ROLE="agent-dev" "$TASK_BIN" progress add "$t1_id" --stage dev --summary "定位到 mask 羽化半径偏大" --model "gemini-4-neon-high" >/dev/null

# Agent forbidden operations (must exit 3)
expect_forbidden() {
  local rc=0
  TASK_ROLE="agent-dev" "$@" >/dev/null 2>&1 || rc=$?
  assert_eq "3" "$rc" "expected EXIT_FORBIDDEN (3) for: $*"
}
expect_forbidden "$TASK_BIN" create --title "sneaky"
expect_forbidden "$TASK_BIN" set-state "$t1_id" done
expect_forbidden "$TASK_BIN" claim --worker sneaky --stage dev --states todo
expect_forbidden "$TASK_BIN" decide "$t1_id" approve --sha deadbeef123
expect_forbidden "$TASK_BIN" anchor set "$t1_id" head_sha deadbeef123
expect_forbidden "$TASK_BIN" anchor set "$t1_id" owner_approved_sha deadbeef123
expect_forbidden "$TASK_BIN" anchor set "$t1_id" gate.review_ok true
expect_forbidden "$TASK_BIN" anchor del "$t1_id" checkpoint

# Host/human CAN set protected anchors
HEAD_SHA="11223344556677889900aabbccddeeff00112233"
TASK_ROLE="host" "$TASK_BIN" anchor set "$t1_id" head_sha "$HEAD_SHA" >/dev/null
assert_eq "$HEAD_SHA" "$("$TASK_BIN" anchor get "$t1_id" head_sha)" "host can write protected anchor"

# ==============================================================================
# 4. Atomic Claim, State Priority, Lease Conflict/Expiry & Concurrency Race
# ==============================================================================
# Move task #2 to changes-requested and ensure claim prioritizes changes-requested over todo
t2_id="$(jq -r '.id' <<<"$t2_a")"
TASK_ROLE="host" "$TASK_BIN" set-state "$t2_id" changes-requested --reason "test priority" >/dev/null
first_claim="$(TASK_ROLE="host" "$TASK_BIN" claim --worker dev-1 --stage dev --states changes-requested,todo --to-state in-progress --lease-sec 60)"
assert_eq "$t2_id" "$(jq -r '.id' <<<"$first_claim")" "claim must prioritize changes-requested before todo"
assert_eq "in-progress" "$(jq -r '.state' <<<"$first_claim")" "claim atomically transitions state"

# Heartbeat succeeds for owner, fails (exit 5) for non-owner
TASK_ROLE="host" "$TASK_BIN" heartbeat "$t2_id" --worker dev-1 --lease-sec 60 >/dev/null
rc=0
TASK_ROLE="host" "$TASK_BIN" heartbeat "$t2_id" --worker dev-2 --lease-sec 60 >/dev/null 2>&1 || rc=$?
assert_eq "5" "$rc" "heartbeat by wrong worker must return conflict (5)"

# Release by wrong worker fails, release by owner succeeds
rc=0
TASK_ROLE="host" "$TASK_BIN" release "$t2_id" --worker dev-2 >/dev/null 2>&1 || rc=$?
assert_eq "5" "$rc" "release by wrong worker must return conflict (5)"
TASK_ROLE="host" "$TASK_BIN" release "$t2_id" --worker dev-1 --to-state done --reason "finished" >/dev/null

# Lease expiry reclamation
exp_task="$(jq -r '.id' <<<"$("$TASK_BIN" create --title "Short lease task")")"
TASK_ROLE="host" "$TASK_BIN" claim --worker crashed-worker --stage dev --states todo --id "$exp_task" --lease-sec 1 >/dev/null
sleep 2
reclaimed="$(TASK_ROLE="host" "$TASK_BIN" claim --worker recovery-worker --stage dev --states todo --id "$exp_task" --lease-sec 60)"
assert_eq "$exp_task" "$(jq -r '.id' <<<"$reclaimed")" "expired lease should be reclaimed"
assert_eq "recovery-worker" "$(jq -r '.claimed_by' <<<"$reclaimed")" "new worker owns reclaimed lease"
TASK_ROLE="host" "$TASK_BIN" release "$exp_task" --worker recovery-worker --to-state done >/dev/null

# Multi-process concurrency stress test: 8 workers racing for 6 todo tasks
# First mark task #1 temporarily in-review so only the 6 fresh tasks are in 'todo'
TASK_ROLE="host" "$TASK_BIN" set-state "$t1_id" in-review >/dev/null
for i in $(seq 1 6); do
  "$TASK_BIN" create --title "Race task $i" >/dev/null
done
race_dir="$fixture/race"
mkdir -p "$race_dir"
pids=()
for w in $(seq 1 8); do
  (
    TASK_ROLE="host" "$TASK_BIN" claim --worker "race-w${w}" --stage dev --states todo --to-state in-progress --lease-sec 60 \
      > "$race_dir/w${w}.json"
  ) &
  pids+=("$!")
done
for pid in "${pids[@]}"; do
  wait "$pid" || fail "concurrent claim worker failed"
done

claimed_ids="$(jq -r 'select(. != null) | .id' "$race_dir"/w*.json | sort -n)"
total_claimed="$(printf '%s\n' "$claimed_ids" | grep -c '^[0-9]' || true)"
unique_claimed="$(printf '%s\n' "$claimed_ids" | sort -u | grep -c '^[0-9]' || true)"
assert_eq "6" "$total_claimed" "exactly 6 tasks should be claimed by 8 racing workers"
assert_eq "6" "$unique_claimed" "every claimed task id must be unique (no double-claim)"

# ==============================================================================
# 5. Artifacts + Visual Review Gallery + Human Visual Decision Loop
# ==============================================================================
img_src="$fixture/imgs"
mkdir -p "$img_src"
python3 -B - "$img_src" <<'PY'
import base64, pathlib, sys
png = base64.b64decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+ip1sAAAAASUVORK5CYII=")
d = pathlib.Path(sys.argv[1])
for name in ("01_raw_input.png", "compare-before-after.png", "final-output.png"):
    (d / name).write_bytes(png)
PY

a1="$(TASK_ROLE="agent-e2e" "$TASK_BIN" artifact add "$t1_id" "$img_src/01_raw_input.png" --stage e2e --round 1 --head-sha "$HEAD_SHA")"
a2="$(TASK_ROLE="agent-e2e" "$TASK_BIN" artifact add "$t1_id" "$img_src/compare-before-after.png" --stage e2e --round 1 --head-sha "$HEAD_SHA")"
a3="$(TASK_ROLE="agent-e2e" "$TASK_BIN" artifact add "$t1_id" "$img_src/final-output.png" --stage e2e --round 1 --head-sha "$HEAD_SHA")"
assert_eq "image" "$(jq -r '.kind' <<<"$a1")" "raw png classified as image"
assert_eq "compare_image" "$(jq -r '.kind' <<<"$a2")" "compare png classified as compare_image"
assert_eq "compare_image" "$(jq -r '.kind' <<<"$a3")" "final png classified as compare_image"
[[ -f "$(jq -r '.abs_path' <<<"$a2")" ]] || fail "attached artifact file should exist in store"

gal_json="$(TASK_ROLE="agent-e2e" "$TASK_BIN" gallery "$t1_id")"
gal_html_path="$(jq -r '.abs_path' <<<"$gal_json")"
assert_eq "3" "$(jq -r '.image_count' <<<"$gal_json")" "gallery includes all 3 images"
[[ -f "$gal_html_path" ]] || fail "visual-review.html should exist"
gal_content="$(cat "$gal_html_path")"
assert_contains "$gal_content" "compare-before-after.png" "gallery contains compare image"
assert_contains "$gal_content" "./task.sh decide ${t1_id} approve" "gallery includes approve CLI hint"
# Verify compare image appears before raw input image in gallery HTML
pos_cmp="$(grep -b -o 'compare-before-after.png' "$gal_html_path" | head -n 1 | cut -d: -f1)"
pos_raw="$(grep -b -o '01_raw_input.png' "$gal_html_path" | head -n 1 | cut -d: -f1)"
(( pos_cmp < pos_raw )) || fail "compare image should appear before raw image in visual-review.html"

# Human visual review reject -> auto-transition to changes-requested + idempotent dedup
TASK_ROLE="host" "$TASK_BIN" set-state "$t1_id" ready-to-merge >/dev/null
d1="$("$TASK_BIN" decide "$t1_id" request_changes --author simonjiao --sha "$HEAD_SHA" --body "右上角边缘仍有发灰" --dedup-key "rev-1" --auto-transition)"
assert_eq "changes-requested" "$(jq -r '.transitioned_to' <<<"$d1")" "request_changes auto-transitions to changes-requested"
assert_eq "changes-requested" "$(jq -r '.state' <<<"$("$TASK_BIN" get "$t1_id")")" "task state persisted as changes-requested"

d1_dup="$("$TASK_BIN" decide "$t1_id" request_changes --author simonjiao --sha "$HEAD_SHA" --body "右上角边缘仍有发灰" --dedup-key "rev-1" --auto-transition)"
assert_eq "true" "$(jq -r '.duplicate' <<<"$d1_dup")" "duplicate dedup_key ignored"

# Human visual review approve -> sets owner_approved_sha + transitions ready-to-merge -> e2e-passed
TASK_ROLE="host" "$TASK_BIN" set-state "$t1_id" ready-to-merge >/dev/null
d2="$("$TASK_BIN" decide "$t1_id" approve --author simonjiao --sha "$HEAD_SHA" --body "看图通过" --auto-transition)"
assert_eq "e2e-passed" "$(jq -r '.transitioned_to' <<<"$d2")" "approve auto-transitions ready-to-merge to e2e-passed"
assert_eq "$HEAD_SHA" "$("$TASK_BIN" anchor get "$t1_id" owner_approved_sha)" "approve records owner_approved_sha anchor"

# Unified context snapshot (agent-facing Markdown + JSON)
ctx_md="$(TASK_ROLE="agent-dev" "$TASK_BIN" context "$t1_id" --format md)"
assert_contains "$ctx_md" "# Task #1: 修复 ROI 边缘发灰" "context md has title"
assert_contains "$ctx_md" "owner_approved_sha" "context md has anchors"
assert_contains "$ctx_md" "reproduced-edge-halo" "context md has working anchor"
assert_contains "$ctx_md" "右上角边缘仍有发灰" "context md has human visual feedback"
assert_contains "$ctx_md" "compare-before-after.png" "context md has artifacts"
assert_contains "$ctx_md" "定位到 mask 羽化半径偏大" "context md has timeline progress"

# Table listing smoke check
table_out="$("$TASK_BIN" list --format table)"
assert_contains "$table_out" "修复 ROI 边缘发灰" "table list shows task"

# ==============================================================================
# 6. Git 基线自动锚定（base_branch + base_sha 优先级与安全边界）
# ==============================================================================
anchor_repo="$fixture/anchor-repo"
git init -q "$anchor_repo"
git -C "$anchor_repo" config user.email "a@example.invalid"
git -C "$anchor_repo" config user.name "Anchor"
printf 'c1\n' > "$anchor_repo/f.txt"
git -C "$anchor_repo" add f.txt
git -C "$anchor_repo" commit -q -m "c1"
git -C "$anchor_repo" branch -M main
SHA_C1="$(git -C "$anchor_repo" rev-parse HEAD)"

printf 'c2\n' >> "$anchor_repo/f.txt"
git -C "$anchor_repo" add f.txt
git -C "$anchor_repo" commit -q -m "c2"
SHA_MAIN="$(git -C "$anchor_repo" rev-parse HEAD)"

git -C "$anchor_repo" checkout -q -b exp/v2-render
printf 'exp\n' >> "$anchor_repo/f.txt"
git -C "$anchor_repo" add f.txt
git -C "$anchor_repo" commit -q -m "exp"
SHA_EXP="$(git -C "$anchor_repo" rev-parse HEAD)"

# 6a. 默认自动锚定目标仓库当前分支 exp/v2-render 与 HEAD SHA
a_auto="$(REPO_DIR="$anchor_repo" "$TASK_BIN" create --title "自动锚定当前分支")"
a_auto_id="$(jq -r '.id' <<<"$a_auto")"
assert_eq "exp/v2-render" "$(jq -r '.base_branch' <<<"$a_auto")" "auto base_branch from current branch"
assert_eq "$SHA_EXP" "$("$TASK_BIN" anchor get "$a_auto_id" base_sha)" "auto base_sha from current HEAD"

# 6b. 显式 --base-branch main 覆盖当前分支并解析 main 的 SHA
a_main="$(REPO_DIR="$anchor_repo" "$TASK_BIN" create --title "显式指定 main" --base-branch main)"
a_main_id="$(jq -r '.id' <<<"$a_main")"
assert_eq "main" "$(jq -r '.base_branch' <<<"$a_main")" "explicit --base-branch wins"
assert_eq "$SHA_MAIN" "$("$TASK_BIN" anchor get "$a_main_id" base_sha)" "base_sha resolved from explicit base-branch"

# 6c. 显式 --base-sha 短哈希自动展开并锁定历史提交
a_hist="$(REPO_DIR="$anchor_repo" "$TASK_BIN" create --title "锁定历史提交" --base-branch main --base-sha "${SHA_C1:0:8}")"
a_hist_id="$(jq -r '.id' <<<"$a_hist")"
assert_eq "$SHA_C1" "$("$TASK_BIN" anchor get "$a_hist_id" base_sha)" "explicit short --base-sha expanded to full 40-char SHA"

# 6d. --no-git-anchor 跳过自动探测
a_no="$(REPO_DIR="$anchor_repo" "$TASK_BIN" create --title "不锚定" --no-git-anchor)"
a_no_id="$(jq -r '.id' <<<"$a_no")"
assert_eq "" "$(jq -r '.base_branch' <<<"$a_no")" "--no-git-anchor leaves base_branch empty"
rc=0
"$TASK_BIN" anchor get "$a_no_id" base_sha >/dev/null 2>&1 || rc=$?
assert_eq "4" "$rc" "--no-git-anchor should not write base_sha"

# 6e. 仅传 REPO=acme/uncloned 且未克隆时，绝不误锚当前 pwd 的仓库
a_uncloned="$(cd "$anchor_repo" && env -u REPO_DIR REPO="acme/uncloned-demo" "$TASK_BIN" create --title "未克隆仓库不误锚 pwd")"
a_uncloned_id="$(jq -r '.id' <<<"$a_uncloned")"
assert_eq "" "$(jq -r '.base_branch' <<<"$a_uncloned")" "uncloned REPO must not steal pwd branch"
rc=0
env -u REPO_DIR REPO="acme/uncloned-demo" "$TASK_BIN" anchor get "$a_uncloned_id" base_sha >/dev/null 2>&1 || rc=$?
assert_eq "4" "$rc" "uncloned REPO must not steal pwd commit SHA"

printf 'task store (SQLite WAL + concurrency + visual review) tests passed\n'
