#!/usr/bin/env bash
# tests/fm-backend-isx.test.sh - portable coverage for the isx runtime backend
# (bin/backends/isx.sh, bin/fm-isx-mcp.sh, bin/fm-isx-broker.mjs,
# docs/isx-backend.md).
#
# No isx is involved: each case runs tests/isx-fake-bridge.mjs, a fake of the
# isx proxy's MCP bridge that serves the isx tools the adapter calls with
# isx's own structured shapes, refusal codes, session rules, and
# isx/task_changed notifications, over plain http on loopback. The real
# broker and CLI talk to it exactly as they would to mcp.isx.internal. `exec`
# runs locally with every absolute path mapped under the instance's own root,
# so an instance holds a real git clone and real mirrored Firstmate paths.
# Worker behavior is played by the test writing into that root and flipping
# the fake task state.
# shellcheck disable=SC2016  # $1.. inside single quotes belong to the bash -c snippet lib forwards.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

SPAWN="$ROOT/bin/fm-spawn.sh"
TEARDOWN="$ROOT/bin/fm-teardown.sh"
SEND="$ROOT/bin/fm-send.sh"
CLI="$ROOT/bin/fm-isx-mcp.sh"
FAKE="$ROOT/tests/isx-fake-bridge.mjs"
TMP_ROOT=$(fm_test_tmproot fm-backend-isx)

# --- fixtures -----------------------------------------------------------------

# new_case <name>: a firstmate home, an origin repository, the coordinator's
# project clone of it (with one local-only commit origin lacks), and a running
# fake bridge. The previous case's broker and bridge are stopped first.
new_case() {
  local dir="$TMP_ROOT/$1" waited=0
  end_case
  CASE=$dir
  HOME_DIR="$dir/home"
  MOCK="$dir/mock"
  BROKER_DIR="$dir/b"
  PROJECT="$HOME_DIR/projects/proj"
  mkdir -p "$HOME_DIR/data" "$HOME_DIR/projects" "$HOME_DIR/state" "$HOME_DIR/config" "$MOCK" "$dir/user-home"
  touch "$HOME_DIR/state/.last-watcher-beat"
  printf 'manual\n' > "$HOME_DIR/config/backlog-backend"
  printf '# isx crew templates\n* crew-tpl\n' > "$HOME_DIR/config/isx-templates"
  cat > "$MOCK/templates.json" <<'EOF'
{"templates":[{"template":"crew-tpl","description":"crew","built":true,"stale":false,"tools":["claude","codex","pi","opencode","agy"],"supports_delegate":true,
"delegate_agents":[{"agent":"claude","efforts":["low","high"],"supports_model_preflight":true},{"agent":"codex","efforts":[],"supports_model_preflight":false},
{"agent":"pi","efforts":[],"supports_model_preflight":false},{"agent":"opencode","efforts":[],"supports_model_preflight":false},
{"agent":"antigravity","efforts":[],"supports_model_preflight":false}]}],"max_instances":5,"max_concurrent_tasks":5,"orphan_grace_hours":24}
EOF
  fm_git_init_commit "$dir/seed"
  git clone -q --bare "$dir/seed" "$dir/origin.git"
  git clone -q "$dir/origin.git" "$PROJECT"
  git -C "$PROJECT" config user.email fm@example.invalid
  git -C "$PROJECT" config user.name fm
  git -C "$PROJECT" commit -q --allow-empty -m "local-only base commit"
  printf 'secret-%s\n' "$RANDOM$RANDOM" > "$dir/instance-secret"
  FAKE_SECRET_FILE="$dir/instance-secret" FM_ISX_MOCK_REPO="$dir/origin.git" FM_ISX_MOCK_REPO_NAME=proj \
    node "$FAKE" "$MOCK" >"$dir/bridge.log" 2>&1 &
  BRIDGE_PID=$!
  while [ ! -s "$MOCK/port" ]; do
    [ "$waited" -lt 100 ] || fail "the fake isx bridge did not start: $(cat "$dir/bridge.log")"
    sleep 0.1
    waited=$((waited + 1))
  done
  BRIDGE_URL="http://127.0.0.1:$(cat "$MOCK/port")"
}

end_case() {
  [ -n "${CASE:-}" ] || return 0
  isx_env "$CLI" stop >/dev/null 2>&1 || true
  kill "$BRIDGE_PID" 2>/dev/null || true
  CASE=
}

isx_env() {
  env FM_ROOT_OVERRIDE='' FM_HOME="$HOME_DIR" HOME="$CASE/user-home" CLAUDE_CONFIG_DIR='' \
    FM_STATE_OVERRIDE="$HOME_DIR/state" FM_DATA_OVERRIDE="$HOME_DIR/data" \
    FM_PROJECTS_OVERRIDE="$HOME_DIR/projects" FM_CONFIG_OVERRIDE="$HOME_DIR/config" \
    FM_SPAWN_NO_GUARD=1 FM_ISX_MCP_URL="$BRIDGE_URL/mcp" FM_ISX_MCP_SECRET_FILE="$CASE/instance-secret" \
    FM_ISX_BROKER_DIR="$BROKER_DIR" FM_ISX_BROKER_IDLE=60 FM_ISX_MCP_NOT_FOUND_RETRIES=0 "$@"
}

write_brief() {  # <id>
  mkdir -p "$HOME_DIR/data/$1"
  cat > "$HOME_DIR/data/$1/brief.md" <<EOF
# Task
## Captain's intent
Exercise an isx crew for $1.

## Firstmate spec
Work in the crew instance.
EOF
}

spawn_isx() {  # <id> [spawn args...]
  local id=$1
  shift
  write_brief "$id"
  isx_env "$SPAWN" "$id" "$PROJECT" --backend isx "$@" 2>&1
}

# lib <snippet> [args...]: run a snippet against the public backend libraries.
lib() {
  local snippet=$1
  shift
  isx_env bash -c '. "$1/bin/fm-backend.sh"; . "$1/bin/fm-busy-lib.sh"; . "$1/bin/fm-task-inbox-lib.sh"
    fm_backend_source isx || exit 9; shift; eval "$0"' \
    "$snippet" "$ROOT" "$@"
}

meta() { fm_meta_value "$HOME_DIR/state/$1.meta" "$2"; }
fm_meta_value() { grep "^$2=" "$1" 2>/dev/null | tail -1 | cut -d= -f2-; }
iroot() { printf '%s/instances/%s/root' "$MOCK" "$(meta "$1" isx_instance)"; }
irepo() { printf '%s/home/agentuser/proj' "$(iroot "$1")"; }
task_state() { printf '%s\n' "$2" > "$MOCK/tasks/$(meta "$1" isx_task_id)/state"; }
calls() { grep -c "^$1 " "$MOCK/calls.log" 2>/dev/null || true; }
initializes() { grep -c '^initialize ' "$MOCK/sessions.log" 2>/dev/null || true; }
broker_pid() { cat "$BROKER_DIR/pid" 2>/dev/null || true; }

# wait_for <tenths> <command...>: poll until the command succeeds.
wait_for() {
  local limit=$1 waited=0
  shift
  until "$@"; do
    [ "$waited" -lt "$limit" ] || return 1
    sleep 0.1
    waited=$((waited + 1))
  done
}

# --- tests --------------------------------------------------------------------

test_spawn_creates_instance_and_delegates_the_brief() {
  local id=isx-spawn-a1 out rc args root
  new_case spawn
  rc=0
  out=$(spawn_isx "$id" --mode local-only --yolo off --harness claude --model opus --effort high) || rc=$?
  expect_code 0 "$rc" "an isx spawn should succeed"$'\n'"$out"
  assert_contains "$out" "spawned $id harness=claude kind=ship mode=local-only" "spawn did not report success"$'\n'"$out"
  [ "$(meta "$id" backend)" = isx ] || fail "meta lacks backend=isx"
  [ -n "$(meta "$id" isx_instance)" ] || fail "meta lacks isx_instance"
  [ -n "$(meta "$id" isx_task_id)" ] || fail "meta lacks isx_task_id"
  [ "$(meta "$id" window)" = "$(meta "$id" isx_instance):$(meta "$id" isx_task_id)" ] || fail "window is not instance:task"
  [ "$(meta "$id" worktree)" = "isx:$(meta "$id" isx_instance):$(printf '%s/proj' '~')" ] || fail "worktree is not the instance identity: $(meta "$id" worktree)"
  args="$MOCK/tasks/$(meta "$id" isx_task_id)/args.json"
  [ "$(jq -r .agent "$args")" = claude ] || fail "delegate did not name the claude agent"
  [ "$(jq -r .cwd "$args")" = "$(printf '%s/proj' '~')" ] || fail "delegate did not run in the repository directory"
  [ "$(jq -r .model "$args")" = opus ] || fail "delegate did not pass the model through"
  [ "$(jq -r .effort "$args")" = high ] || fail "delegate did not pass the effort through"
  assert_contains "$(jq -r .instruction "$args")" "FIRSTMATE_OP: v1 launch-brief" "delegate instruction is not the encoded launch brief"
  assert_contains "$(jq -r .instruction "$args")" "Exercise an isx crew for $id" "delegate instruction lacks the brief"
  assert_contains "$(jq -r .instruction "$args")" "# isx crew instance" "delegate instruction lacks the isx overlay"
  root=$(iroot "$id")
  [ -d "$root$HOME_DIR/state/$id.inbox/handled" ] || fail "the instance has no mirrored steering inbox"
  [ -d "$root$HOME_DIR/data/$id" ] || fail "the instance has no task data directory"
  [ "$(git -C "$(irepo "$id")" rev-parse HEAD)" = "$(git -C "$PROJECT" rev-parse HEAD)" ] \
    || fail "a local-only crew did not start from the coordinator's landing branch, local commit included"
  pass "isx spawn: one instance, prepared paths and base, the launch brief delegated with model and effort"
}

test_spawn_replays_after_restart() {
  local id=isx-replay-b1 out rc instance task
  new_case replay
  printf 'unavailable\n' > "$MOCK/fail-delegate"
  rc=0
  out=$(spawn_isx "$id" --mode direct-PR --yolo off --harness codex) || rc=$?
  [ "$rc" -ne 0 ] || fail "a spawn whose delegate fails should refuse"
  [ ! -e "$HOME_DIR/state/$id.meta" ] || fail "a failed spawn left a task record"
  rm -f "$MOCK/fail-delegate"
  rc=0
  out=$(spawn_isx "$id" --mode direct-PR --yolo off --harness codex) || rc=$?
  expect_code 0 "$rc" "a re-run spawn should succeed"$'\n'"$out"
  [ "$(find "$MOCK/instances" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' ')" = 1 ] \
    || fail "the re-run made a second instance instead of reusing the first"
  instance=$(meta "$id" isx_instance)
  task=$(meta "$id" isx_task_id)
  # A record lost after delegate (a restart before publication) replays both.
  rm -f "$HOME_DIR/state/$id.meta"
  rc=0
  out=$(spawn_isx "$id" --mode direct-PR --yolo off --harness codex) || rc=$?
  expect_code 0 "$rc" "a spawn replayed after a lost record should succeed"$'\n'"$out"
  [ "$(meta "$id" isx_instance)" = "$instance" ] || fail "the replay made a new instance"
  [ "$(meta "$id" isx_task_id)" = "$task" ] || fail "the replay delegated a second task"
  [ "$(find "$MOCK/tasks" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' ')" = 1 ] || fail "more than one task exists"
  pass "isx spawn: idempotency keys reuse the instance and task after a failed or lost spawn"
}

test_refusals() {
  local out rc
  new_case refuse
  rc=0
  out=$(spawn_isx isx-harness-c1 --mode local-only --yolo off --harness gemini) || rc=$?
  [ "$rc" -ne 0 ] || fail "an unmapped harness should be refused"
  assert_contains "$out" "backend=isx delegates only to claude, codex, pi, opencode, or agy" "unmapped harness refusal text"$'\n'"$out"
  rc=0
  out=$(spawn_isx isx-mode-c2 --mode no-mistakes --yolo off --harness claude) || rc=$?
  [ "$rc" -ne 0 ] || fail "no-mistakes on isx should be refused"
  assert_contains "$out" "deliver only through direct-PR or local-only" "no-mistakes refusal text"$'\n'"$out"
  rc=0
  out=$(isx_env "$SPAWN" isx-mate-c3 "$CASE/mate-home" --secondmate --backend isx --harness claude 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "a secondmate on isx should be refused"
  assert_contains "$out" "backend=isx does not support --secondmate" "secondmate refusal text"$'\n'"$out"
  [ "$(calls create_instance)" = 0 ] || fail "a refused spawn created an instance"
  pass "isx spawn: unmapped harnesses, no-mistakes delivery, and secondmates are refused before any instance exists"
}

test_liveness_status_mirror_and_cancel() {
  local id=isx-live-d1 out rc t root status verdict
  new_case live
  out=$(spawn_isx "$id" --mode local-only --yolo off --harness pi) || fail "spawn failed: $out"
  t=$(meta "$id" window)
  verdict=$(lib 'fm_backend_agent_state isx "$1"; printf " "; fm_backend_busy_state isx "$1"; printf " "; fm_busy_classify isx "$1" pi "$2" "$3"' "$t" "$id" "$HOME_DIR/state")
  [ "$verdict" = "alive busy busy isx-native" ] || fail "running task read '$verdict'"
  root=$(iroot "$id")
  status="$root$HOME_DIR/state/$id.status"
  printf 'working [at=1]: setup done\nworking [at=2]: half' >> "$status"
  lib 'fm_backend_isx_sync "$1" "$2" "$3"' "$HOME_DIR/state" "$HOME_DIR/data" "$id" || fail "sync failed"
  [ "$(cat "$HOME_DIR/state/$id.status")" = "working [at=1]: setup done" ] \
    || fail "the mirror copied an incomplete line or missed a complete one: $(cat "$HOME_DIR/state/$id.status")"
  printf ' written\n' >> "$status"
  printf 'report body\n' > "$root$HOME_DIR/data/$id/report.md"
  lib 'fm_backend_isx_sync "$1" "$2" "$3"; fm_backend_isx_sync "$1" "$2" "$3"' "$HOME_DIR/state" "$HOME_DIR/data" "$id" || fail "sync failed"
  [ "$(cat "$HOME_DIR/state/$id.status")" = "working [at=1]: setup done
working [at=2]: half written" ] || fail "the mirror did not append exactly once: $(cat "$HOME_DIR/state/$id.status")"
  [ "$(cat "$HOME_DIR/data/$id/report.md")" = "report body" ] || fail "the report was not mirrored"
  out=$(isx_env "$ROOT/bin/fm-crew-state.sh" "$id" 2>&1)
  case "$out" in
    *"worktree gone"*) fail "crew state read the isx task as torn down: $out" ;;
  esac
  assert_contains "$out" "state: working" "crew state did not read the running isx task"$'\n'"$out"
  assert_contains "$out" "isx-native" "crew state did not take isx's own task state"$'\n'"$out"
  rc=0
  out=$(isx_env "$ROOT/bin/fm-control.sh" "$id" interrupt 2>&1) || rc=$?
  expect_code 0 "$rc" "an isx interrupt should succeed"$'\n'"$out"
  [ "$(calls cancel_task)" = 1 ] || fail "the interrupt did not call cancel_task"
  lib 'fm_backend_send_key isx "$1" Escape' "$t" || fail "Escape on an idle task should be a quiet success"
  [ "$(calls cancel_task)" = 2 ] || fail "Escape did not call cancel_task"
  verdict=$(lib 'fm_backend_agent_state isx "$1"; printf " "; fm_backend_busy_state isx "$1"' "$t")
  [ "$verdict" = "alive idle" ] || fail "a cancelled task read '$verdict'"
  task_state "$id" lost
  [ "$(lib 'fm_backend_agent_state isx "$1"' "$t")" = dead ] || fail "a lost task is not dead"
  pass "isx state: native busy/idle/dead, a line-exact status and report mirror, and interrupt as cancel_task"
}

test_steer_rides_the_instance_inbox() {
  local id=isx-steer-e1 out rc t root task rec
  new_case steer
  out=$(spawn_isx "$id" --mode direct-PR --yolo off --harness opencode) || fail "spawn failed: $out"
  t=$(meta "$id" window)
  root=$(iroot "$id")
  task=$(meta "$id" isx_task_id)
  rc=0
  isx_env FM_SEND_SETTLE=0 "$SEND" "$id" "please rebase" >/dev/null 2>"$CASE/send.err" || rc=$?
  expect_code 0 "$rc" "a steer to a running isx task should enqueue"$'\n'"$(cat "$CASE/send.err")"
  rec="$HOME_DIR/state/$id.inbox/001.msg"
  [ -f "$rec" ] || fail "the steer was not recorded"
  cmp -s "$rec" "$root$rec" || fail "the steering record was not copied into the instance"
  [ "$(calls send_message)" = 0 ] || fail "a running task was sent a message isx would refuse"
  task_state "$id" finished
  lib 'fm_task_inbox_ring isx "$1" "$2"' "$t" "$rec" || fail "the doorbell ring failed"
  [ "$(calls send_message)" = 1 ] || fail "a finished task was not continued with send_message"
  [ "$(cat "$MOCK/tasks/$task/state")" = running ] || fail "send_message did not start a turn"
  mkdir -p "$root$HOME_DIR/state/$id.inbox/handled"
  mv "$root$rec" "$root$HOME_DIR/state/$id.inbox/handled/"
  lib 'fm_backend_isx_sync "$1" "$2" "$3"' "$HOME_DIR/state" "$HOME_DIR/data" "$id" || fail "sync failed"
  [ -f "$HOME_DIR/state/$id.inbox/handled/001.msg" ] && [ ! -e "$rec" ] \
    || fail "the worker's acknowledgement was not mirrored"
  pass "isx steer: the record rides into the instance inbox, a finished turn is continued, and the acknowledgement mirrors back"
}

test_teardown_refuses_unlanded_work_then_lands_local_only() {
  local id=isx-land-f1 out rc t repo
  new_case land
  out=$(spawn_isx "$id" --mode local-only --yolo off --harness claude) || fail "spawn failed: $out"
  t=$(meta "$id" window)
  repo=$(irepo "$id")
  git -C "$repo" checkout -q -b "fm/$id"
  printf 'change\n' > "$repo/feature.txt"
  rc=0
  out=$(isx_env "$TEARDOWN" "$id" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "teardown should refuse a crew with uncommitted changes"
  assert_contains "$out" "uncommitted changes" "dirty refusal text"$'\n'"$out"
  git -C "$repo" add feature.txt
  git -C "$repo" commit -q -m "feature"
  rc=0
  out=$(isx_env "$TEARDOWN" "$id" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "teardown should refuse unlanded commits"
  assert_contains "$out" "REFUSED: isx ship task $id" "unlanded refusal text"$'\n'"$out"
  # A branch the worker left behind still counts, even with HEAD on a remote.
  git -C "$repo" checkout -q main
  rc=0
  out=$(isx_env "$TEARDOWN" "$id" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "teardown should refuse an unpushed branch the crew's HEAD left"
  assert_contains "$out" "REFUSED: isx ship task $id" "left-branch refusal text"$'\n'"$out"
  git -C "$repo" checkout -q "fm/$id"
  [ "$(calls destroy_instance)" = 0 ] || fail "a refused teardown destroyed the instance"
  [ -d "$(iroot "$id")" ] || fail "the instance is gone after a refusal"
  # The ready report imports the branch into the project and pins its head.
  rc=0
  out=$(lib '. "$4/bin/fm-classify-lib.sh"; . "$4/bin/fm-dod-lib.sh"; fm_dod_accept_ship_done ship local-only "$(fm_meta_get "$1/$2.meta" worktree)" "$3" "done [at=9]: ready in branch fm/$2" "$1" "$2" "$1/$2.meta"' \
    "$HOME_DIR/state" "$id" "$PROJECT" "$ROOT") || rc=$?
  expect_code 0 "$rc" "the done gate should accept the crew's branch"$'\n'"$out"
  [ "$(git -C "$PROJECT" rev-parse "refs/heads/fm/$id")" = "$(git -C "$repo" rev-parse HEAD)" ] \
    || fail "the ship branch was not imported into the project with its commits"
  [ "$(meta "$id" local_done_head)" = "$(git -C "$repo" rev-parse HEAD)" ] || fail "the done head was not pinned"
  git -C "$PROJECT" merge -q --ff-only "fm/$id"
  rc=0
  out=$(isx_env "$TEARDOWN" "$id" 2>&1) || rc=$?
  expect_code 0 "$rc" "teardown should succeed once the work landed"$'\n'"$out"
  [ "$(calls destroy_instance)" = 1 ] || fail "teardown did not destroy the instance"
  [ ! -e "$HOME_DIR/state/$id.meta" ] || fail "teardown left the task record"
  pass "isx teardown: refuses dirty, unlanded, or left-behind crew work, destroys the instance only after the imported branch landed"
}

# Status written inside a task's instance (the worker's side of the mirror).
crew_status() {  # <id> <line>
  printf '%s\n' "$2" >> "$(iroot "$1")$HOME_DIR/state/$1.status"
}

# The exec calls of one sync_all round, from the fake's event log.
sync_round() {
  : > "$MOCK/events.log"
  lib 'fm_backend_isx_sync_all "$1" "$2"' "$HOME_DIR/state" "$HOME_DIR/data" || fail "sync_all failed"
}
exec_starts() { grep -c '^start [0-9]* exec ' "$MOCK/events.log" 2>/dev/null || true; }

test_concurrent_tasks_share_one_session() {
  local id out sessions starts_before_end ids="isx-par-a1 isx-par-b1 isx-par-c1"
  new_case parallel
  for id in $ids; do
    out=$(spawn_isx "$id" --mode direct-PR --yolo off --harness claude) || fail "spawn $id failed: $out"
  done
  sync_round
  for id in $ids; do crew_status "$id" "working [at=1]: $id busy"; done
  printf '1\n' > "$MOCK/delay-exec"
  printf '0\n' > "$HOME_DIR/state/.isx-sweep-stamp"
  sessions=$(initializes)
  sync_round
  rm -f "$MOCK/delay-exec"
  [ "$(exec_starts)" = 3 ] || fail "the sweep did not sync each task once: $(cat "$MOCK/events.log")"
  starts_before_end=$(awk '$1 == "end" { exit } $1 == "start" && $3 == "exec" { n++ } END { print n + 0 }' "$MOCK/events.log")
  [ "$starts_before_end" = 3 ] || fail "the three syncs did not overlap: $(cat "$MOCK/events.log")"
  [ "$(initializes)" = "$sessions" ] || fail "concurrent calls opened another session"
  for id in $ids; do
    assert_contains "$(cat "$HOME_DIR/state/$id.status")" "$id busy" "task $id was not mirrored"
  done
  pass "isx broker: syncs of several tasks overlap on one shared session"
}

test_notifications_drive_the_mirror() {
  local a=isx-note-a1 b=isx-note-b1 out tries=0 dir
  new_case notify
  out=$(spawn_isx "$a" --mode direct-PR --yolo off --harness claude) || fail "spawn failed: $out"
  out=$(spawn_isx "$b" --mode direct-PR --yolo off --harness codex) || fail "spawn failed: $out"
  dir=$BROKER_DIR
  # Settle: the first rounds sync new tasks and the launch notifications.
  sync_round
  while [ "$(exec_starts)" != 0 ]; do
    [ "$tries" -lt 20 ] || fail "the mirror never went quiet: $(cat "$MOCK/events.log")"
    sleep 0.3
    sync_round
    tries=$((tries + 1))
  done
  crew_status "$a" "working [at=2]: a progress"
  crew_status "$b" "working [at=2]: b progress"
  sync_round
  [ "$(exec_starts)" = 0 ] || fail "an unchanged task was synced: $(cat "$MOCK/events.log")"
  crew_status "$a" "done [at=3]: a finished"
  task_state "$a" finished
  wait_for 50 test -e "$dir/changed/$(meta "$a" isx_task_id)" || fail "the turn end was not notified"
  lib 'fm_backend_isx_wait_change "$1" 5' "$HOME_DIR/state" || fail "the watcher wait did not wake on the change"
  sync_round
  [ "$(exec_starts)" = 1 ] || fail "the change did not sync exactly one task: $(cat "$MOCK/events.log")"
  grep -q "^start [0-9]* exec $(meta "$a" isx_instance)\$" "$MOCK/events.log" || fail "the synced task is not the changed one"
  assert_contains "$(cat "$HOME_DIR/state/$a.status")" "a finished" "the changed task's status was not mirrored"
  case "$(cat "$HOME_DIR/state/$b.status" 2>/dev/null)" in
    *"b progress"*) fail "the unchanged task was mirrored without a change" ;;
  esac
  mkdir -p "$HOME_DIR/state/$b.inbox"
  printf 'schema=fm-task-inbox.v1\nat=2026-01-01T00:00:00Z\n--\nplease rebase\n' > "$HOME_DIR/state/$b.inbox/001.msg"
  sync_round
  [ -f "$(iroot "$b")$HOME_DIR/state/$b.inbox/001.msg" ] || fail "a pending steer did not reach its instance"
  assert_contains "$(cat "$HOME_DIR/state/$b.status")" "b progress" "the steered task's status was not mirrored"
  crew_status "$a" "working [at=4]: a again"
  crew_status "$b" "working [at=4]: b again"
  rm -f "$HOME_DIR/state/$b.inbox/001.msg"
  export FM_ISX_SWEEP_SECONDS=0
  sync_round
  unset FM_ISX_SWEEP_SECONDS
  [ "$(exec_starts)" = 2 ] || fail "the backstop sweep did not sync every task: $(cat "$MOCK/events.log")"
  pass "isx mirror: notifications, pending steers, and the backstop sweep decide which tasks sync"
}

test_broker_restart_replays_idempotently() {
  local id=isx-restart-e1 out rc first second spawn_pid
  new_case restart
  out=$(isx_env "$CLI" call list_templates '{}') || fail "a first call failed: $out"
  first=$(broker_pid)
  [ -n "$first" ] || fail "no broker was started on demand"
  kill -9 "$first"
  out=$(isx_env "$CLI" call list_templates '{}') || fail "a call after the broker died failed: $out"
  second=$(broker_pid)
  [ -n "$second" ] && [ "$second" != "$first" ] || fail "no new broker was started after a crash"
  [ "$(initializes)" = 2 ] || fail "the new broker did not take the session back exactly once"
  # A broker that dies while delegate runs fails the spawn; the re-run replays.
  printf '2\n' > "$MOCK/delay-delegate"
  write_brief "$id"
  isx_env "$SPAWN" "$id" "$PROJECT" --backend isx --mode direct-PR --yolo off --harness pi >"$CASE/spawn1.out" 2>&1 &
  spawn_pid=$!
  wait_for 200 grep -q ' delegate ' "$MOCK/events.log" || fail "the spawn never reached delegate: $(cat "$CASE/spawn1.out")"
  kill -9 "$(broker_pid)"
  rc=0
  wait "$spawn_pid" || rc=$?
  [ "$rc" -ne 0 ] || fail "a spawn whose broker died mid-delegate reported success"
  rm -f "$MOCK/delay-delegate"
  rc=0
  out=$(isx_env "$SPAWN" "$id" "$PROJECT" --backend isx --mode direct-PR --yolo off --harness pi 2>&1) || rc=$?
  expect_code 0 "$rc" "the re-run spawn should succeed"$'\n'"$out"
  [ "$(find "$MOCK/instances" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' ')" = 1 ] || fail "the replay made a second instance"
  [ "$(find "$MOCK/tasks" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' ')" = 1 ] || fail "the replay delegated a second task"
  pass "isx broker: a crashed broker is restarted on demand and a retried spawn replays its instance and task"
}

test_session_loss_mid_call() {
  local out rc sessions
  new_case loss
  out=$(isx_env "$CLI" call list_templates '{}') || fail "a first call failed: $out"
  sessions=$(initializes)
  printf '1\n' > "$MOCK/delay-list_templates"
  isx_env "$CLI" call list_templates '{}' >"$CASE/safe.out" 2>"$CASE/safe.err" &
  wait_for 50 grep -q ' list_templates ' "$MOCK/events.log" || fail "the call never reached the server"
  curl -fsS -X POST "$BRIDGE_URL/control/end-session" >/dev/null || fail "could not end the fake session"
  rc=0
  wait "$!" || rc=$?
  expect_code 0 "$rc" "a read-only call should survive a session lost under it"$'\n'"$(cat "$CASE/safe.err")"
  assert_contains "$(cat "$CASE/safe.out")" '"crew-tpl"' "the retried call did not answer"
  [ "$(initializes)" = $((sessions + 1)) ] || fail "the lost session was not taken back exactly once"
  rm -f "$MOCK/delay-list_templates"
  printf '1\n' > "$MOCK/delay-exec"
  isx_env "$CLI" call exec '{"instance":"none","command":"true"}' >"$CASE/exec.out" 2>"$CASE/exec.err" &
  wait_for 50 grep -q ' exec ' "$MOCK/events.log" || fail "the exec never reached the server"
  curl -fsS -X POST "$BRIDGE_URL/control/end-session" >/dev/null || fail "could not end the fake session"
  rc=0
  wait "$!" || rc=$?
  expect_code 4 "$rc" "an exec lost with its session must not be sent twice"
  assert_contains "$(cat "$CASE/exec.err")" "may have run" "the lost exec did not say it may have run"
  [ "$(grep -c '^start [0-9]* exec ' "$MOCK/events.log")" = 1 ] || fail "the lost exec was sent again"
  rm -f "$MOCK/delay-exec"
  out=$(isx_env "$CLI" call list_templates '{}') || fail "the next call after a lost session failed: $out"
  pass "isx broker: a lost session is taken back, a read-only call is retried, and an exec is never sent twice"
}

fm_test_run \
  test_spawn_creates_instance_and_delegates_the_brief \
  test_spawn_replays_after_restart \
  test_refusals \
  test_liveness_status_mirror_and_cancel \
  test_steer_rides_the_instance_inbox \
  test_teardown_refuses_unlanded_work_then_lands_local_only \
  test_concurrent_tasks_share_one_session \
  test_notifications_drive_the_mirror \
  test_broker_restart_replays_idempotently \
  test_session_loss_mid_call
end_case
