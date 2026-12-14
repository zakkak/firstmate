#!/usr/bin/env bash
# tests/fm-backend-isx.test.sh - portable coverage for the isx runtime backend
# (bin/backends/isx.sh, bin/fm-isx-mcp.sh, docs/isx-backend.md).
#
# No isx is involved: bin/fm-isx-mcp.sh runs a mock stdio MCP server through
# FM_ISX_MCP_COMMAND. The mock keeps its instances and tasks in a directory,
# answers the isx tools the adapter calls with isx's own structured shapes and
# refusal codes, and runs `exec` commands locally with every absolute path in
# their environment mapped under the instance's own root, so an instance holds
# a real git clone and real mirrored Firstmate paths. Worker behavior is played
# by the test writing into that root and flipping the mock task state.
# shellcheck disable=SC2016  # $1.. inside single quotes belong to the bash -c snippet lib forwards.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

SPAWN="$ROOT/bin/fm-spawn.sh"
TEARDOWN="$ROOT/bin/fm-teardown.sh"
SEND="$ROOT/bin/fm-send.sh"
TMP_ROOT=$(fm_test_tmproot fm-backend-isx)
MOCK_SERVER="$TMP_ROOT/isx-mock-mcp.sh"

cat > "$MOCK_SERVER" <<'MOCK'
#!/usr/bin/env bash
# A mock isx MCP server on stdio (one JSON-RPC message per line).
set -u
M=${FM_ISX_MOCK_DIR:?}
HOME_IN=/home/agentuser
mkdir -p "$M/instances" "$M/keys" "$M/tasks"

reply() { jq -cn --argjson id "$1" --argjson r "$2" '{jsonrpc:"2.0", id:$id, result:$r}'; }
ok() { reply "$1" "$(jq -cn --argjson s "$2" '{content:[{type:"text", text:($s|tostring)}], isError:false, structuredContent:$s}')"; }
err() { reply "$1" "$(jq -cn --arg c "$2" --arg m "$3" '{content:[{type:"text", text:$m}], isError:true, _meta:{"dev.incusspawn/error":{code:$c, message:$m}}}')"; }
counter() { local n; n=$(cat "$M/counter" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > "$M/counter"; echo "$n"; }
root_of() { printf '%s/instances/%s/root' "$M" "$1"; }
map_path() {
  case "$2" in
    '~') printf '%s%s' "$1" "$HOME_IN" ;;
    '~/'*) printf '%s%s/%s' "$1" "$HOME_IN" "${2#??}" ;;
    /*) printf '%s%s' "$1" "$2" ;;
    *) printf '%s%s/%s' "$1" "$HOME_IN" "$2" ;;
  esac
}
task_json() {
  local t=$1
  jq -cn --arg t "$t" --arg s "$(cat "$M/tasks/$t/state")" --arg i "$(cat "$M/tasks/$t/instance")" \
    --argjson r "$(cat "$M/tasks/$t/run")" '{task_id:$t, state:$s, instance:$i, run:$r, last_activity:"2026-01-01T00:00:00Z"}'
}

tool_call() {
  local id=$1 name=$2 a=$3 key inst root t tmpl hint n cwd cmd rc k v
  local -a envargs=()
  printf '%s %s\n' "$name" "$a" >> "$M/calls.log"
  if [ -e "$M/fail-$name" ]; then
    err "$id" "$(cat "$M/fail-$name")" "injected $name failure"
    return
  fi
  case "$name" in
    list_templates)
      ok "$id" "$(cat "$M/templates.json")"
      ;;
    create_instance)
      key=$(jq -r '.idempotency_key // empty' <<<"$a")
      if [ -n "$key" ] && [ -f "$M/keys/$key" ] && [ -d "$(root_of "$(cat "$M/keys/$key")")" ]; then
        ok "$id" "$(jq -cn --arg i "$(cat "$M/keys/$key")" '{instance:$i, replayed:true, supports_delegate:true}')"
        return
      fi
      tmpl=$(jq -r .template <<<"$a")
      hint=$(jq -r '.name_hint // "task"' <<<"$a")
      inst="mcp-$tmpl-$hint-$(counter)"
      root=$(root_of "$inst")
      mkdir -p "$root$HOME_IN" "$root/tmp"
      git clone -q "$FM_ISX_MOCK_REPO" "$root$HOME_IN/$FM_ISX_MOCK_REPO_NAME" 2>/dev/null
      git -C "$root$HOME_IN/$FM_ISX_MOCK_REPO_NAME" config user.email crew@example.invalid
      git -C "$root$HOME_IN/$FM_ISX_MOCK_REPO_NAME" config user.name crew
      [ -z "$key" ] || echo "$inst" > "$M/keys/$key"
      ok "$id" "$(jq -cn --arg i "$inst" --arg t "$tmpl" --arg w "~/$FM_ISX_MOCK_REPO_NAME" \
        '{instance:$i, template:$t, workdir:$w, supports_delegate:true, replayed:false}')"
      ;;
    exec)
      inst=$(jq -r .instance <<<"$a")
      root=$(root_of "$inst")
      [ -d "$root" ] || { err "$id" not_found "no instance $inst"; return; }
      cwd=$(map_path "$root" "$(jq -r '.cwd // "~"' <<<"$a")")
      if [ ! -d "$cwd" ]; then
        ok "$id" '{"exit_code":1,"stdout":"","stderr":"no such directory","truncated":false,"timed_out":false}'
        return
      fi
      while IFS=$'\t' read -r k v; do
        [ -n "$k" ] || continue
        case "$v" in "$root"*) ;; /*) v="$root$v" ;; esac
        envargs+=("$k=$v")
      done < <(jq -r '.env // {} | to_entries[] | "\(.key)\t\(.value)"' <<<"$a")
      cmd=$(jq -r .command <<<"$a")
      jq -r '.stdin // ""' <<<"$a" > "$M/exec.in"
      rc=0
      (cd "$cwd" && env HOME="$root$HOME_IN" TMPDIR="$root/tmp" ${envargs[@]+"${envargs[@]}"} bash -c "$cmd") \
        < "$M/exec.in" > "$M/exec.out" 2> "$M/exec.err" || rc=$?
      ok "$id" "$(jq -cn --rawfile o "$M/exec.out" --rawfile e "$M/exec.err" --argjson c "$rc" \
        '{exit_code:$c, stdout:$o, stderr:$e, truncated:false, timed_out:false}')"
      ;;
    delegate)
      key=$(jq -r '.idempotency_key // empty' <<<"$a")
      if [ -n "$key" ] && [ -f "$M/keys/$key" ] && [ -d "$M/tasks/$(cat "$M/keys/$key")" ]; then
        t=$(cat "$M/keys/$key")
        ok "$id" "$(jq -cn --arg t "$t" --arg i "$(cat "$M/tasks/$t/instance")" '{task_id:$t, instance:$i, kind:"agent", run:1, replayed:true}')"
        return
      fi
      inst=$(jq -r .instance <<<"$a")
      [ -d "$(root_of "$inst")" ] || { err "$id" not_found "no instance $inst"; return; }
      t="t$(counter)-mock"
      mkdir -p "$M/tasks/$t"
      echo running > "$M/tasks/$t/state"
      echo "$inst" > "$M/tasks/$t/instance"
      echo 1 > "$M/tasks/$t/run"
      printf '%s\n' "$a" > "$M/tasks/$t/args.json"
      [ -z "$key" ] || echo "$t" > "$M/keys/$key"
      ok "$id" "$(jq -cn --arg t "$t" --arg i "$inst" --arg ag "$(jq -r .agent <<<"$a")" \
        '{task_id:$t, instance:$i, kind:"agent", agent:$ag, run:1, replayed:false}')"
      ;;
    task_status|task_result)
      t=$(jq -r .task_id <<<"$a")
      [ -d "$M/tasks/$t" ] || { err "$id" not_found "no task $t"; return; }
      if [ "$name" = task_result ]; then
        ok "$id" "$(task_json "$t" | jq -c --arg r "$(cat "$M/tasks/$t/report" 2>/dev/null)" '. + {report:$r, exit_code:0, is_error:false}')"
      else
        ok "$id" "$(task_json "$t")"
      fi
      ;;
    send_message)
      t=$(jq -r .task_id <<<"$a")
      [ -d "$M/tasks/$t" ] || { err "$id" not_found "no task $t"; return; }
      case "$(cat "$M/tasks/$t/state")" in
        running|attached) err "$id" wrong_state "task $t is running"; return ;;
      esac
      jq -r .message <<<"$a" >> "$M/tasks/$t/messages"
      echo running > "$M/tasks/$t/state"
      echo $(( $(cat "$M/tasks/$t/run") + 1 )) > "$M/tasks/$t/run"
      ok "$id" "$(task_json "$t")"
      ;;
    cancel_task)
      t=$(jq -r .task_id <<<"$a")
      [ -d "$M/tasks/$t" ] || { err "$id" not_found "no task $t"; return; }
      [ "$(cat "$M/tasks/$t/state")" = running ] || { err "$id" wrong_state "task $t is not running"; return; }
      echo finished > "$M/tasks/$t/state"
      ok "$id" "$(jq -cn --arg t "$t" '{task_id:$t, cancelled:true}')"
      ;;
    destroy_instance)
      inst=$(jq -r .instance <<<"$a")
      root=$(root_of "$inst")
      [ -d "$root" ] || { err "$id" not_found "no instance $inst"; return; }
      rm -rf "$M/instances/$inst"
      for t in "$M/tasks"/*; do
        [ "$(cat "$t/instance" 2>/dev/null)" != "$inst" ] || rm -rf "$t"
      done
      ok "$id" "$(jq -cn --arg i "$inst" '{instance:$i, already:false}')"
      ;;
    *)
      err "$id" invalid_argument "unknown tool $name"
      ;;
  esac
}

while IFS= read -r line; do
  method=$(jq -r '.method // empty' <<<"$line" 2>/dev/null) || continue
  id=$(jq -c '.id // null' <<<"$line")
  case "$method" in
    initialize)
      reply "$id" '{"protocolVersion":"2025-03-26","capabilities":{"tools":{}},"serverInfo":{"name":"isx-mock","version":"0"}}'
      ;;
    tools/call)
      tool_call "$id" "$(jq -r .params.name <<<"$line")" "$(jq -c '.params.arguments // {}' <<<"$line")"
      ;;
  esac
done
MOCK
chmod +x "$MOCK_SERVER"

# --- fixtures -----------------------------------------------------------------

# new_case <name>: a firstmate home, an origin repository, the coordinator's
# project clone of it (with one local-only commit origin lacks), and the mock.
new_case() {
  local dir="$TMP_ROOT/$1"
  CASE=$dir
  HOME_DIR="$dir/home"
  MOCK="$dir/mock"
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
}

isx_env() {
  env FM_ROOT_OVERRIDE='' FM_HOME="$HOME_DIR" HOME="$CASE/user-home" CLAUDE_CONFIG_DIR='' \
    FM_STATE_OVERRIDE="$HOME_DIR/state" FM_DATA_OVERRIDE="$HOME_DIR/data" \
    FM_PROJECTS_OVERRIDE="$HOME_DIR/projects" FM_CONFIG_OVERRIDE="$HOME_DIR/config" \
    FM_SPAWN_NO_GUARD=1 FM_ISX_MCP_COMMAND="$MOCK_SERVER" FM_ISX_MOCK_DIR="$MOCK" \
    FM_ISX_MOCK_REPO="$CASE/origin.git" FM_ISX_MOCK_REPO_NAME=proj \
    FM_ISX_MCP_LOCK="$CASE/isx-mcp.lock" FM_ISX_MCP_NOT_FOUND_RETRIES=0 "$@"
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

fm_test_run \
  test_spawn_creates_instance_and_delegates_the_brief \
  test_spawn_replays_after_restart \
  test_refusals \
  test_liveness_status_mirror_and_cancel \
  test_steer_rides_the_instance_inbox \
  test_teardown_refuses_unlanded_work_then_lands_local_only
