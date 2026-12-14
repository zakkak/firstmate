#!/usr/bin/env bash
# bin/backends/isx.sh - the isx (incus-spawn) MCP delegate adapter.
#
# Firstmate runs inside an isx coordinator instance and every ship or scout is
# a separate isx crew instance whose agent isx itself runs headless
# (`delegate`). There is no terminal and no local worktree: every primitive is
# one bin/fm-isx-mcp.sh tool call over the coordinator's shared isx session,
# and docs/isx-backend.md owns setup, the delivery paths, and the active
# limits.
#
# Target string shape: `<instance>:<isx task id>`, recorded as window= beside
# isx_instance= and isx_task_id=. A task's worktree= is
# `isx:<instance>:<in-instance repository directory>`, deliberately not a
# local path, so no local git, process reap, or removal ever acts on it.
#
# Primitive mapping:
#   spawn    create_instance, then exec to prepare the repository and the
#            mirrored Firstmate paths, then delegate the launch brief
#   steer    the durable inbox record is copied into the instance; a finished
#            turn is continued with send_message carrying the doorbell line
#   state    task_status (running/attached busy, finished idle, lost dead,
#            not_found missing)
#   capture  task_status plus the task_result report text
#   keys     Escape and Ctrl-C are cancel_task; Enter is a no-op
#   kill     destroy_instance, only after bin/fm-teardown.sh's landed proof
#
# Status mirror (fm_backend_isx_sync): the worker appends to the same absolute
# status, inbox, and report paths inside its instance that the brief names on
# the coordinator. One sync is one exec that copies undelivered inbox records
# in, returns the status bytes appended since the recorded offset
# (state/<id>.isx-status-offset), the report when its checksum changed
# (state/<id>.isx-report-sum), and the records the worker has moved to
# handled/, which are then acknowledged here by the same move. A crash
# between the status append and the offset write can repeat lines on the next
# sync; it never loses one. bin/fm-watch.sh calls fm_backend_isx_sync_all each
# cycle, which syncs only the tasks that changed (fm_backend_isx_due), several
# at once, and fm_backend_isx_wait_change in place of its blind sleep.
#
# Config (gitignored config/ of the active home): isx-templates, whose format
# docs/configuration.md "isx templates" owns.

# There is no composer, but the shared submit dispatcher in bin/fm-backend.sh
# prepares and reads the composer dialog sink around every adapter.
# shellcheck source=bin/fm-composer-lib.sh
. "$(dirname -- "${BASH_SOURCE[0]}")/../fm-composer-lib.sh"

FM_BACKEND_ISX_HELPER="$(cd "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)/fm-isx-mcp.sh"
FM_BACKEND_ISX_CHUNK=180000

# Sourced only through fm_backend_source in bin/fm-backend.sh, which owns
# FM_BACKEND_CONFIG_DIR.
fm_backend_isx_state_dir() {
  printf '%s' "${FM_STATE_OVERRIDE:-$FM_HOME/state}"
}

fm_backend_isx_tool_check() {
  local tool
  for tool in node jq git; do
    command -v "$tool" >/dev/null 2>&1 || { echo "error: backend=isx selected but '$tool' is not installed" >&2; return 1; }
  done
}

# fm_backend_isx_mcp <tool> [<arguments-json>]: one tool call over the
# coordinator's shared isx session; exit status and output are
# bin/fm-isx-mcp.sh's (0 answer, 3 refusal, 4 unreachable or lost). The
# arguments travel on stdin, so a large body never meets an argv limit.
fm_backend_isx_mcp() {
  printf '%s' "${2:-"{}"}" | "$FM_BACKEND_ISX_HELPER" call "$1" -
}

fm_backend_isx_b64d() {
  base64 -d 2>/dev/null || base64 -D
}

fm_backend_isx_b64e() {
  base64 | tr -d '\n'
}

fm_backend_isx_parse_target() {  # <target> -> FM_BACKEND_ISX_INSTANCE FM_BACKEND_ISX_TASK
  FM_BACKEND_ISX_INSTANCE=
  FM_BACKEND_ISX_TASK=
  case "$1" in
    *:*:*|:*|*:) return 1 ;;
    *:*) ;;
    *) return 1 ;;
  esac
  case "${1%%:*}" in ''|*[!a-z0-9-]*) return 1 ;; esac
  case "${1#*:}" in ''|*[!A-Za-z0-9_-]*) return 1 ;; esac
  FM_BACKEND_ISX_INSTANCE=${1%%:*}
  FM_BACKEND_ISX_TASK=${1#*:}
}

# The `isx` harness map. Antigravity CLI is Firstmate's `agy`.
fm_backend_isx_agent_for_harness() {  # <harness>
  case "$1" in
    claude|codex|pi|opencode) printf '%s' "$1" ;;
    agy) printf 'antigravity' ;;
    *) return 1 ;;
  esac
}

fm_backend_isx_validate_harness() {  # <harness>
  fm_backend_isx_agent_for_harness "$1" >/dev/null && return 0
  echo "error: backend=isx delegates only to claude, codex, pi, opencode, or agy (Antigravity CLI); refusing harness '$1'" >&2
  return 1
}

fm_backend_isx_runtime_check() {
  fm_backend_isx_tool_check || return 1
  fm_backend_isx_mcp list_templates '{}' >/dev/null || {
    echo "error: backend=isx cannot list templates from the isx MCP server; see docs/isx-backend.md \"Coordinator setup\"" >&2
    return 1
  }
}

# fm_backend_isx_template_for <config-dir> <project-name>: prints
# "<template>\t<repository directory>" from config/isx-templates, where a
# project's own row wins over the `*` row and the directory defaults to
# ~/<project-name>, where an isx template clones its repository by default.
fm_backend_isx_template_for() {
  local config=$1 project=$2 file line name template dir extra found_t='' found_d='' star_t='' star_d=''
  file="$config/isx-templates"
  [ -f "$file" ] || {
    echo "error: backend=isx needs config/isx-templates naming the isx template crew instances branch from (docs/configuration.md \"isx templates\")" >&2
    return 1
  }
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%%#*}
    name='' template='' dir='' extra=''
    read -r name template dir extra <<ROW
$line
ROW
    [ -n "$name" ] || continue
    if [ -z "$template" ] || [ -n "$extra" ]; then
      echo "error: config/isx-templates row '$line' is not '<project|*> <template> [<directory>]'" >&2
      return 1
    fi
    case "$template" in ''|*[!A-Za-z0-9._-]*)
      echo "error: config/isx-templates names an invalid template '$template'" >&2
      return 1
    esac
    case "$dir" in
      ''|[~]/?*|/?*) ;;
      *) echo "error: config/isx-templates directory '$dir' must start with ~/ or /" >&2; return 1 ;;
    esac
    if [ "$name" = '*' ]; then
      star_t=$template star_d=$dir
    elif [ "$name" = "$project" ]; then
      found_t=$template found_d=$dir
    fi
  done < "$file"
  if [ -z "$found_t" ]; then
    found_t=$star_t found_d=$star_d
  fi
  [ -n "$found_t" ] || {
    echo "error: config/isx-templates has no row for project '$project' and no '*' default" >&2
    return 1
  }
  printf '%s\t%s' "$found_t" "${found_d:-~/$project}"
}

# Stable idempotency keys: a spawn replayed after a restart asks isx for the
# same instance and the same delegated task instead of making new ones.
fm_backend_isx_key() {  # <home> <task-id> <suffix>
  local hash
  hash=$(printf '%s|%s' "$1" "$2" | git hash-object --stdin) || return 1
  printf 'fm-%s-%s' "${hash:0:16}" "$3"
}

fm_backend_isx_name_hint() {  # <task-id>
  local hint
  hint=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9-' '-')
  hint=${hint:0:16}
  while [ "${hint%-}" != "$hint" ]; do hint=${hint%-}; done
  while [ "${hint#-}" != "$hint" ]; do hint=${hint#-}; done
  printf '%s' "${hint:-fm}"
}

# Refuse a template isx would not let this coordinator use, or one that
# cannot run the requested agent, before anything is created.
fm_backend_isx_template_ready() {  # <template> <agent>
  local out row note
  out=$(fm_backend_isx_mcp list_templates '{}') || return 1
  row=$(printf '%s' "$out" | jq -c --arg t "$1" '.templates[]? | select(.template == $t)' | head -1)
  if [ -z "$row" ]; then
    note=$(printf '%s' "$out" | jq -r '.scope_note // empty')
    echo "error: isx template '$1' is not available to this coordinator: approve it in the host's ~/.config/incus-spawn/mcp.yaml templates and list it in this coordinator template's coordinator.control-over${note:+ ($note)}" >&2
    return 1
  fi
  [ "$(printf '%s' "$row" | jq -r '.built')" = true ] || { echo "error: isx template '$1' is not built; build it on the host first" >&2; return 1; }
  [ "$(printf '%s' "$row" | jq -r '.supports_delegate')" = true ] || { echo "error: isx template '$1' cannot run a delegated agent" >&2; return 1; }
  if ! printf '%s' "$row" | jq -e --arg a "$2" '[.delegate_agents[]?.agent] | index($a) != null' >/dev/null; then
    echo "error: isx template '$1' has no $2 agent installed for delegate" >&2
    return 1
  fi
}

fm_backend_isx_exec() {  # <instance> <cwd> <script> <env-json> [stdin]
  local args
  args=$(printf '%s' "${5-}" | jq -nc --arg i "$1" --arg d "$2" --arg c "$3" --argjson e "$4" --rawfile s /dev/stdin \
    '{instance:$i, command:$c, env:$e, max_output_bytes:262144, timeout_seconds:300}
     + (if $d == "" then {} else {cwd:$d} end) + (if $s == "" then {} else {stdin:$s} end)') || return 1
  fm_backend_isx_mcp exec "$args"
}

# The exec answer's stdout, refused unless the command exited 0, the output
# was not truncated, and its last line is the script's `end` sentinel.
fm_backend_isx_exec_stdout() {  # <exec-json> <label>
  local out=$1 code trunc
  code=$(printf '%s' "$out" | jq -r '.exit_code // empty')
  trunc=$(printf '%s' "$out" | jq -r '.truncated // false')
  if [ "$code" != 0 ] || [ "$trunc" != false ]; then
    echo "error: isx $2 failed in the crew instance (exit ${code:-?}${trunc:+, truncated=$trunc}): $(printf '%s' "$out" | jq -r '.stderr // empty' | tail -n 3 | tr '\n' ' ')" >&2
    return 1
  fi
  out=$(printf '%s' "$out" | jq -r '.stdout // empty')
  [ "$(printf '%s\n' "$out" | tail -n 1)" = end ] || {
    echo "error: isx $2 returned incomplete output" >&2
    return 1
  }
  printf '%s\n' "$out"
}

# --- instance-side scripts --------------------------------------------------
# Every path reaches these scripts through the environment, never spliced into
# the command text, so no path needs quoting and the mock server in the tests
# can map them under its instance root.

fm_backend_isx_prepare_script() {
  cat <<'EOF'
set -u
for d in "$FM_ISX_STATE_DIR" "$FM_ISX_INBOX/handled" "$FM_ISX_TASK_DATA"; do
  mkdir -p "$d" 2>/dev/null || { sudo mkdir -p "$d" && sudo chown "$(id -u):$(id -g)" "$d"; } || exit 1
done
git rev-parse --show-toplevel >/dev/null 2>&1 || { echo "not a git repository: $PWD" >&2; exit 3; }
if [ -n "$FM_ISX_BASE_SHA" ]; then
  if ! git cat-file -e "$FM_ISX_BASE_SHA^{commit}" 2>/dev/null; then
    git fetch --quiet origin 2>/dev/null || true
  fi
  if ! git cat-file -e "$FM_ISX_BASE_SHA^{commit}" 2>/dev/null && [ "$FM_ISX_HAS_BUNDLE" = 1 ]; then
    b=$(mktemp)
    base64 -d > "$b" 2>/dev/null || base64 -D > "$b"
    git fetch --quiet "$b" "+$FM_ISX_BASE_REF:refs/fm/isx-base" || { rm -f "$b"; echo "the coordinator's base could not be loaded" >&2; exit 4; }
    rm -f "$b"
  fi
  git cat-file -e "$FM_ISX_BASE_SHA^{commit}" 2>/dev/null || { echo "base commit $FM_ISX_BASE_SHA is not available in the crew instance" >&2; exit 4; }
  git checkout --quiet --detach "$FM_ISX_BASE_SHA" || exit 4
elif [ -n "$FM_ISX_BASE_BRANCH" ]; then
  if git fetch --quiet origin "$FM_ISX_BASE_BRANCH" 2>/dev/null; then
    git checkout --quiet --detach FETCH_HEAD || exit 4
  else
    echo "warning: could not fetch $FM_ISX_BASE_BRANCH from origin; the crew starts from the template's copy" >&2
  fi
elif git fetch --quiet origin 2>/dev/null && git rev-parse --verify --quiet refs/remotes/origin/HEAD >/dev/null; then
  git checkout --quiet --detach refs/remotes/origin/HEAD || exit 4
fi
printf 'head %s\n' "$(git rev-parse HEAD)"
echo end
EOF
}

fm_backend_isx_sync_script() {
  cat <<'EOF'
set -u
ib=$FM_ISX_INBOX
mkdir -p "$ib/handled" 2>/dev/null || true
while IFS=' ' read -r name b64 || [ -n "${name:-}" ]; do
  case "$name" in ''|.*|*/*) continue ;; esac
  if [ ! -e "$ib/$name" ] && [ ! -e "$ib/handled/$name" ]; then
    if printf '%s' "$b64" | { base64 -d 2>/dev/null || base64 -D; } > "$ib/.$name.tmp"; then
      mv -f "$ib/.$name.tmp" "$ib/$name"
    else
      rm -f "$ib/.$name.tmp"
    fi
  fi
  [ ! -e "$ib/handled/$name" ] || printf 'handled %s\n' "$name"
done
st=$FM_ISX_STATUS
off=$FM_ISX_OFFSET
if [ -f "$st" ]; then
  size=$(wc -c < "$st" | tr -d ' ')
  [ "$size" -ge "$off" ] || off=0
  n=0
  if [ "$size" -gt "$off" ]; then
    tmp=$(mktemp)
    tail -c +"$((off + 1))" "$st" | head -c 65536 > "$tmp"
    n=$(wc -c < "$tmp" | tr -d ' ')
    if [ "$(tail -c 1 "$tmp" | od -An -tx1 | tr -d ' \n')" != 0a ]; then
      n=$((n - $(tail -n 1 "$tmp" | wc -c | tr -d ' ')))
    fi
    [ "$n" -le 0 ] || printf 'status %s %s\n' "$((off + n))" "$(head -c "$n" "$tmp" | base64 | tr -d '\n')"
    rm -f "$tmp"
  fi
  [ "$n" -gt 0 ] || [ "$off" = "$FM_ISX_OFFSET" ] || printf 'status %s -\n' "$off"
fi
rp=$FM_ISX_REPORT
if [ -f "$rp" ]; then
  sum=$(cksum < "$rp" | tr ' ' '-')
  if [ "$sum" != "$FM_ISX_REPORT_SUM" ]; then
    if [ "$(wc -c < "$rp" | tr -d ' ')" -gt 180000 ]; then
      printf 'report-too-large %s\n' "$sum"
    else
      printf 'report %s %s\n' "$sum" "$(base64 < "$rp" | tr -d '\n')"
    fi
  fi
fi
echo end
EOF
}

# One line: `nohead`, `dirty`, `pushed <sha>` (HEAD is on a remote-tracking
# ref after a fetch), or `local <sha>`.
# First line: `nohead`, `dirty` (uncommitted, untracked, or stashed work),
# `pushed <sha>` (HEAD is on a remote-tracking ref), or `local <sha>`. Then one
# `unpushed <sha>` line per other local branch whose head is on no remote, so
# a branch the worker left behind is never mistaken for landed work.
fm_backend_isx_head_script() {
  cat <<'EOF'
set -u
on_remote() { [ -n "$(git for-each-ref --contains "$1" --format='%(refname)' refs/remotes 2>/dev/null | head -n 1)" ]; }
if ! git rev-parse --verify --quiet HEAD >/dev/null; then
  echo nohead
elif ! dirty=$(git status --porcelain --untracked-files=all); then
  echo nohead
elif [ -n "$dirty" ] || git rev-parse --verify --quiet refs/stash >/dev/null; then
  echo dirty
else
  head=$(git rev-parse HEAD)
  [ "$FM_ISX_FETCH" != 1 ] || git fetch --quiet --all 2>/dev/null || true
  if on_remote "$head"; then
    echo "pushed $head"
  else
    echo "local $head"
  fi
  git for-each-ref --format='%(objectname)' refs/heads | sort -u | while read -r sha; do
    [ "$sha" = "$head" ] || on_remote "$sha" || echo "unpushed $sha"
  done
fi
echo end
EOF
}

fm_backend_isx_bundle_script() {
  cat <<'EOF'
set -u
ref="refs/heads/$FM_ISX_BRANCH"
if ! head=$(git rev-parse --verify --quiet "$ref^{commit}"); then
  echo nobranch
elif [ -n "$FM_ISX_EXCLUDE" ] && git cat-file -e "$FM_ISX_EXCLUDE^{commit}" 2>/dev/null \
  && git merge-base --is-ancestor "$head" "$FM_ISX_EXCLUDE"; then
  echo "contained $head"
else
  b=$(mktemp)
  if [ -n "$FM_ISX_EXCLUDE" ] && git cat-file -e "$FM_ISX_EXCLUDE^{commit}" 2>/dev/null; then
    git bundle create "$b" "$ref" "^$FM_ISX_EXCLUDE" 2>/dev/null
  else
    git bundle create "$b" "$ref" --not --remotes 2>/dev/null
  fi || { rm -f "$b"; echo bundle-failed; echo end; exit 0; }
  printf 'bundle %s %s %s\n' "$head" "$(wc -c < "$b" | tr -d ' ')" "$b"
fi
echo end
EOF
}

fm_backend_isx_chunk_script() {
  cat <<'EOF'
set -u
if [ "$FM_ISX_DONE" = 1 ]; then rm -f "$FM_ISX_FILE"; echo end; exit 0; fi
printf 'chunk %s\n' "$(tail -c +"$((FM_ISX_OFFSET + 1))" "$FM_ISX_FILE" | head -c "$FM_ISX_LENGTH" | base64 | tr -d '\n')"
echo end
EOF
}

# --- spawn ------------------------------------------------------------------

# fm_backend_isx_create <template> <name-hint> <purpose> <key>: prints the
# instance name. A replay after a restart returns the instance it made before.
fm_backend_isx_create() {
  local args out instance
  args=$(jq -nc --arg t "$1" --arg h "$2" --arg p "$3" --arg k "$4" \
    '{template:$t, name_hint:$h, purpose:$p, idempotency_key:$k}') || return 1
  out=$(fm_backend_isx_mcp create_instance "$args") || return 1
  instance=$(printf '%s' "$out" | jq -r '.instance // empty')
  case "$instance" in ''|*[!a-z0-9-]*)
    echo "error: isx create_instance returned no usable instance name" >&2
    return 1
  esac
  printf '%s' "$instance"
}

# fm_backend_isx_prepare <instance> <dir> <state> <data> <id> <base-sha> <base-ref> <base-branch> [bundle-b64]
# Creates the mirrored Firstmate paths and moves the repository to the task's
# base: an exact coordinator commit (local-only, loaded from the bundle on
# stdin when the instance cannot fetch it), else a named branch, else
# origin's default branch.
fm_backend_isx_prepare() {
  local env out
  env=$(jq -nc --arg s "$3" --arg i "$3/$5.inbox" --arg d "$4/$5" --arg sha "$6" --arg ref "$7" --arg b "$8" \
    --arg has "$([ -n "${9-}" ] && echo 1 || echo 0)" \
    '{FM_ISX_STATE_DIR:$s, FM_ISX_INBOX:$i, FM_ISX_TASK_DATA:$d, FM_ISX_BASE_SHA:$sha, FM_ISX_BASE_REF:$ref,
      FM_ISX_BASE_BRANCH:$b, FM_ISX_HAS_BUNDLE:$has}') || return 1
  out=$(fm_backend_isx_exec "$1" "$2" "$(fm_backend_isx_prepare_script)" "$env" "${9-}") || return 1
  fm_backend_isx_exec_stdout "$out" "repository preparation" >/dev/null
}

# fm_backend_isx_delegate <instance> <agent> <cwd> <model> <effort> <activity> <key> <instruction-file>
# Prints the task id.
fm_backend_isx_delegate() {
  local args out task
  args=$(jq -nc --arg i "$1" --arg a "$2" --arg d "$3" --arg m "$4" --arg e "$5" --arg act "$6" --arg k "$7" \
    --rawfile ins "$8" \
    '{instance:$i, agent:$a, cwd:$d, instruction:$ins, activity:$act, idempotency_key:$k}
     + (if $m == "" or $m == "default" then {} else {model:$m} end)
     + (if $e == "" or $e == "default" then {} else {effort:$e} end)') || return 1
  out=$(fm_backend_isx_mcp delegate "$args") || return 1
  task=$(printf '%s' "$out" | jq -r '.task_id // empty')
  case "$task" in ''|*[!A-Za-z0-9_-]*)
    echo "error: isx delegate returned no usable task id" >&2
    return 1
  esac
  printf '%s' "$task"
}

# The coordinator-side landing branch of a local-only task: its recorded base,
# else the project's default branch by the rule bin/fm-merge-local.sh applies.
fm_backend_isx_landing_branch() {  # <project> <base-branch>
  local ref branch
  if [ -n "$2" ]; then printf '%s' "$2"; return 0; fi
  ref=$(git -C "$1" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null || true)
  if [ -n "$ref" ]; then printf '%s' "${ref#origin/}"; return 0; fi
  for branch in main master; do
    if git -C "$1" show-ref --verify --quiet "refs/heads/$branch"; then
      printf '%s' "$branch"
      return 0
    fi
  done
  return 1
}

# --- state ------------------------------------------------------------------

# One word: running, finished, attached, lost, unknown, missing (isx has no
# such task), or unreadable.
fm_backend_isx_probe() {  # <target>
  local out rc=0 state
  fm_backend_isx_parse_target "$1" || { printf 'unreadable'; return 0; }
  out=$(fm_backend_isx_mcp task_status "$(jq -nc --arg t "$FM_BACKEND_ISX_TASK" '{task_id:$t}')" 2>/dev/null) || rc=$?
  case "$rc" in
    0)
      state=$(printf '%s' "$out" | jq -r '.state // "unknown"')
      case "$state" in
        running|finished|attached|lost) printf '%s' "$state" ;;
        *) printf 'unknown' ;;
      esac
      ;;
    3)
      case "$(printf '%s' "$out" | jq -r '.error // empty')" in
        not_found) printf 'missing' ;;
        *) printf 'unreadable' ;;
      esac
      ;;
    *) printf 'unreadable' ;;
  esac
}

# "<busy verdict> <agent state>" for one probe word. An attached task has a
# person in its conversation, and send_message refuses it, so it reads busy.
fm_backend_isx_state_row() {  # <probe-word>
  case "$1" in
    running|attached) printf 'busy alive' ;;
    finished) printf 'idle alive' ;;
    lost) printf 'unknown dead' ;;
    missing) printf 'unknown missing' ;;
    *) printf 'unknown unreadable' ;;
  esac
}

fm_backend_isx_busy_state() {  # <target>
  local row
  row=$(fm_backend_isx_state_row "$(fm_backend_isx_probe "$1")")
  printf '%s' "${row%% *}"
}

fm_backend_isx_agent_state() {  # <target>
  local row
  row=$(fm_backend_isx_state_row "$(fm_backend_isx_probe "$1")")
  printf '%s' "${row#* }"
}

fm_backend_isx_target_exists() {  # <target>
  case "$(fm_backend_isx_agent_state "$1")" in
    alive|dead) return 0 ;;
  esac
  return 1
}

# No composer: a reachable task is always ready for a steer.
fm_backend_isx_composer_state() {  # <target> [expected-label]
  case "$(fm_backend_isx_probe "$1")" in
    missing|unreadable) printf 'unknown' ;;
    *) printf 'empty' ;;
  esac
}

fm_backend_isx_capture() {  # <target> <lines>
  local lines=${2:-40} status result
  fm_backend_isx_parse_target "$1" || { echo "error: malformed isx target '$1'" >&2; return 1; }
  status=$(fm_backend_isx_mcp task_status "$(jq -nc --arg t "$FM_BACKEND_ISX_TASK" '{task_id:$t}')") || return 1
  printf '%s' "$status" | jq -r --arg i "$FM_BACKEND_ISX_INSTANCE" --arg t "$FM_BACKEND_ISX_TASK" \
    '"isx task \($t) in \($i): \(.state // "unknown") (run \(.run // "?"), last activity \(.last_activity // "unknown"))"'
  case "$(printf '%s' "$status" | jq -r '.state // empty')" in
    finished|lost)
      result=$(fm_backend_isx_mcp task_result "$(jq -nc --arg t "$FM_BACKEND_ISX_TASK" '{task_id:$t}')" 2>/dev/null) || result=
      [ -z "$result" ] || printf '%s' "$result" | jq -r '.report // empty' | tail -n "$lines"
      ;;
    *)
      printf '%s' "$status" | jq -r '.agent_stderr // empty' | tail -n "$lines"
      ;;
  esac
}

# --- steering -----------------------------------------------------------------

fm_backend_isx_task_for_target() {  # <target>
  local state meta
  state=$(fm_backend_isx_state_dir)
  for meta in "$state"/*.meta; do
    [ -f "$meta" ] || continue
    [ "$(fm_meta_get "$meta" backend)" = isx ] || continue
    [ "$(fm_meta_get "$meta" window)" = "$1" ] || continue
    meta=${meta##*/}
    printf '%s' "${meta%.meta}"
    return 0
  done
  return 1
}

# The doorbell: copy the inbox in first, so a running worker finds the record
# at its next inbox checkpoint, then continue a finished turn with the
# doorbell line. empty: delivered to the instance inbox (and, for a finished
# turn, a new turn started); send-failed: proven not delivered.
fm_backend_isx_send_text_submit() {  # <target> <text> <retries> <enter-sleep> <settle>
  local id rc=0 out
  if id=$(fm_backend_isx_task_for_target "$1"); then
    fm_backend_isx_sync "$(fm_backend_isx_state_dir)" "${FM_DATA_OVERRIDE:-$FM_HOME/data}" "$id" >/dev/null 2>&1 || {
      printf 'send-failed'
      return 0
    }
  fi
  case "$(fm_backend_isx_probe "$1")" in
    running|attached) printf 'empty'; return 0 ;;
    finished) ;;
    *) printf 'send-failed'; return 0 ;;
  esac
  fm_backend_isx_parse_target "$1" || { printf 'send-failed'; return 0; }
  out=$(fm_backend_isx_mcp send_message "$(jq -nc --arg t "$FM_BACKEND_ISX_TASK" --arg m "$2" '{task_id:$t, message:$m}')" 2>/dev/null) || rc=$?
  case "$rc" in
    0) printf 'empty' ;;
    3)
      # A turn that started meanwhile already has the record in its inbox.
      if [ "$(printf '%s' "$out" | jq -r '.error // empty')" = wrong_state ]; then
        printf 'empty'
      else
        printf 'send-failed'
      fi
      ;;
    *) printf 'send-failed' ;;
  esac
}

fm_backend_isx_send_key() {  # <target> <key>
  case "$2" in
    Escape|escape|Esc|esc|C-c|ctrl+c|Ctrl-c|Ctrl-C)
      fm_backend_isx_cancel "$1"
      ;;
    Enter|enter) return 0 ;;
    *)
      echo "error: unsupported isx key '$2'" >&2
      return 1
      ;;
  esac
}

# Stop the delegated turn. A task that is not running is already stopped.
fm_backend_isx_cancel() {  # <target>
  local out rc=0
  fm_backend_isx_parse_target "$1" || return 1
  out=$(fm_backend_isx_mcp cancel_task "$(jq -nc --arg t "$FM_BACKEND_ISX_TASK" '{task_id:$t}')" 2>/dev/null) || rc=$?
  case "$rc" in
    0) return 0 ;;
    3)
      case "$(printf '%s' "$out" | jq -r '.error // empty')" in
        wrong_state|not_found) return 0 ;;
      esac
      ;;
  esac
  echo "error: could not cancel isx task $FM_BACKEND_ISX_TASK" >&2
  return 1
}

# Destroy the crew instance. bin/fm-teardown.sh runs this only after its
# landed proof; an instance isx no longer has is already the end state.
fm_backend_isx_kill() {  # <target>
  local out rc=0
  fm_backend_isx_parse_target "$1" || { echo "error: malformed isx target '$1'" >&2; return 1; }
  out=$(fm_backend_isx_mcp destroy_instance "$(jq -nc --arg i "$FM_BACKEND_ISX_INSTANCE" '{instance:$i}')" 2>/dev/null) || rc=$?
  case "$rc" in
    0) return 0 ;;
    3) [ "$(printf '%s' "$out" | jq -r '.error // empty')" = not_found ] && return 0 ;;
  esac
  echo "error: could not destroy isx instance $FM_BACKEND_ISX_INSTANCE" >&2
  return 1
}

# --- status mirror ------------------------------------------------------------

fm_backend_isx_lock() {  # <lockdir> <wait-tenths>
  local waited=0 holder
  while ! mkdir "$1" 2>/dev/null; do
    holder=$(cat "$1/pid" 2>/dev/null || true)
    if [ -n "$holder" ] && ! kill -0 "$holder" 2>/dev/null; then
      rm -f "$1/pid"; rmdir "$1" 2>/dev/null || true
      continue
    fi
    [ "$waited" -lt "$2" ] || return 1
    sleep 0.1
    waited=$((waited + 1))
  done
  printf '%s\n' "${BASHPID:-$$}" > "$1/pid"
}

fm_backend_isx_unlock() {  # <lockdir>
  rm -f "$1/pid"
  rmdir "$1" 2>/dev/null || true
}

# fm_backend_isx_sync <state-dir> <data-dir> <task-id>: one mirror round for
# an isx task (header above). 0 when the round completed or another round
# holds the task's mirror lock; 1 when the instance could not be read.
fm_backend_isx_sync() {
  local state=$1 data=$2 id=$3 meta instance wt dir lock off rsum stdin env out rc=0
  meta="$state/$id.meta"
  [ "$(fm_meta_get "$meta" backend)" = isx ] || return 0
  instance=$(fm_meta_get "$meta" isx_instance)
  wt=$(fm_meta_get "$meta" worktree)
  dir=${wt#isx:"$instance":}
  [ -n "$instance" ] && [ "$dir" != "$wt" ] || { echo "error: task $id has no isx instance in its record" >&2; return 1; }
  lock="$state/.$id.isx-sync.lock"
  fm_backend_isx_lock "$lock" 300 || return 0
  off=$(cat "$state/$id.isx-status-offset" 2>/dev/null || true)
  case "$off" in ''|*[!0-9]*) off=0 ;; esac
  rsum=$(cat "$state/$id.isx-report-sum" 2>/dev/null || true)
  stdin=$(
    for f in "$state/$id.inbox"/*.msg; do
      [ -f "$f" ] || continue
      printf '%s %s\n' "${f##*/}" "$(fm_backend_isx_b64e < "$f")"
    done
  )
  env=$(jq -nc --arg s "$state/$id.status" --arg i "$state/$id.inbox" --arg r "$data/$id/report.md" \
    --arg o "$off" --arg sum "$rsum" \
    '{FM_ISX_STATUS:$s, FM_ISX_INBOX:$i, FM_ISX_REPORT:$r, FM_ISX_OFFSET:$o, FM_ISX_REPORT_SUM:$sum}')
  if out=$(fm_backend_isx_exec "$instance" "$dir" "$(fm_backend_isx_sync_script)" "$env" "$stdin") \
    && out=$(fm_backend_isx_exec_stdout "$out" "status mirror"); then
    fm_backend_isx_sync_apply "$state" "$data" "$id" "$out" || rc=1
    # A completed round records its offset even before the worker writes a
    # status line, so the task no longer reads as never synced.
    [ "$rc" != 0 ] || [ -e "$state/$id.isx-status-offset" ] || printf '%s\n' "$off" > "$state/$id.isx-status-offset"
  else
    rc=1
  fi
  fm_backend_isx_unlock "$lock"
  return "$rc"
}

fm_backend_isx_sync_apply() {  # <state> <data> <id> <sync-output>
  local state=$1 data=$2 id=$3 kind a b tmp config
  config=${FM_BACKEND_CONFIG_DIR:-$FM_HOME/config}
  while IFS=' ' read -r kind a b; do
    case "$kind" in
      handled)
        case "$a" in ''|.*|*/*) continue ;; esac
        if [ -f "$state/$id.inbox/$a" ]; then
          mkdir -p "$state/$id.inbox/handled" && mv -f "$state/$id.inbox/$a" "$state/$id.inbox/handled/$a"
        fi
        ;;
      status)
        case "$a" in ''|*[!0-9]*) return 1 ;; esac
        if [ "$b" != - ]; then
          tmp="$state/.$id.isx-status.$$"
          printf '%s' "$b" | fm_backend_isx_b64d > "$tmp" || { rm -f "$tmp"; return 1; }
          cat "$tmp" >> "$state/$id.status" || { rm -f "$tmp"; return 1; }
          rm -f "$tmp"
          [ ! -e "$config/fleet-ledger" ] \
            || "$FM_ROOT/bin/fm-fleet-ledger.sh" appended "$config" "$state/$id.status" >/dev/null 2>&1 || true
        fi
        printf '%s\n' "$a" > "$state/.$id.isx-status-offset.tmp" \
          && mv -f "$state/.$id.isx-status-offset.tmp" "$state/$id.isx-status-offset"
        ;;
      report)
        mkdir -p "$data/$id" || return 1
        tmp="$data/$id/.report.md.isx.$$"
        printf '%s' "$b" | fm_backend_isx_b64d > "$tmp" || { rm -f "$tmp"; return 1; }
        mv -f "$tmp" "$data/$id/report.md" || return 1
        printf '%s\n' "$a" > "$state/$id.isx-report-sum"
        ;;
      report-too-large)
        echo "warning: task $id's report in its isx instance is over 180000 bytes and was not mirrored" >&2
        ;;
    esac
  done <<EOF
$4
EOF
}

# --- change-driven mirroring --------------------------------------------------
# The broker (bin/fm-isx-broker.mjs) writes <broker dir>/changed/<isx task id>
# for every isx/task_changed notification, and changed/.all with the epoch
# second of every new session, since notifications to an ended session are
# lost. A task is due for a sync when its marker exists, when it has never
# been synced, when a steering record waits in its inbox, or when this home's
# last full sweep (state/.isx-sweep-stamp, an epoch second) is older than
# changed/.all or than FM_ISX_SWEEP_SECONDS (default 300), the backstop for a
# missed notification. Markers of other homes' tasks are never touched.

fm_backend_isx_broker_dir() {
  "$FM_BACKEND_ISX_HELPER" dir 2>/dev/null
}

# fm_backend_isx_task_ids <state-dir>: "<firstmate id> <isx task id>" lines.
fm_backend_isx_task_ids() {
  local meta task
  for meta in "$1"/*.meta; do
    [ -f "$meta" ] || continue
    [ "$(fm_meta_get "$meta" backend)" = isx ] || continue
    task=$(fm_meta_get "$meta" isx_task_id)
    case "$task" in ''|*[!A-Za-z0-9_-]*) continue ;; esac
    meta=${meta##*/}
    printf '%s %s\n' "${meta%.meta}" "$task"
  done
}

# 0 when this home's full sweep is due (header above); prints nothing.
fm_backend_isx_sweep_due() {  # <state-dir> <broker-dir>
  local stamp all now
  stamp=$(cat "$1/.isx-sweep-stamp" 2>/dev/null || true)
  case "$stamp" in ''|*[!0-9]*) return 0 ;; esac
  all=$(cat "$2/changed/.all" 2>/dev/null || true)
  case "$all" in ''|*[!0-9]*) ;; *) [ "$all" -lt "$stamp" ] || return 0 ;; esac
  now=$(date +%s)
  [ $((now - stamp)) -lt "${FM_ISX_SWEEP_SECONDS:-300}" ] || return 0
  return 1
}

# fm_backend_isx_due <state-dir> <firstmate-id> <isx-task-id> <broker-dir>
fm_backend_isx_due() {
  local f
  [ -e "$4/changed/$3" ] && return 0
  [ -e "$1/$2.isx-status-offset" ] || return 0
  for f in "$1/$2.inbox"/*.msg; do
    [ -f "$f" ] && return 0
  done
  return 1
}

# fm_backend_isx_wait_change <state-dir> <timeout-seconds>: return 0 as soon
# as an isx task of this home is due for a sync, or 1 after the timeout; the
# watcher's wait between cycles. Starts the broker when it is down, so its
# notifications flow.
fm_backend_isx_wait_change() {
  local state=$1 limit=$2 dir pairs waited=0 id task
  pairs=$(fm_backend_isx_task_ids "$state")
  if [ -z "$pairs" ] || ! dir=$(fm_backend_isx_broker_dir); then
    sleep "$limit"
    return 1
  fi
  "$FM_BACKEND_ISX_HELPER" ensure >/dev/null 2>&1 || true
  while [ "$waited" -lt "$limit" ]; do
    fm_backend_isx_sweep_due "$state" "$dir" && return 0
    while IFS=' ' read -r id task; do
      [ -n "$task" ] || continue
      [ ! -e "$dir/changed/$task" ] || return 0
    done <<EOF
$pairs
EOF
    sleep 1
    waited=$((waited + 1))
  done
  return 1
}

# fm_backend_isx_sync_all <state-dir> <data-dir>: one mirror round for every
# isx task of this home that is due (header above), up to
# FM_ISX_SYNC_PARALLEL (default 8) at a time; bin/fm-watch.sh calls it once
# per cycle. A marker is consumed before its sync starts, so a notification
# that arrives during the sync makes the task due again, and a failed sync
# marks its task again so the next cycle retries it.
fm_backend_isx_sync_all() {
  local state=$1 data=$2 dir pairs sweep=0 id task max pids=() n
  pairs=$(fm_backend_isx_task_ids "$state")
  [ -n "$pairs" ] || return 0
  dir=$(fm_backend_isx_broker_dir) || return 1
  "$FM_BACKEND_ISX_HELPER" ensure >/dev/null 2>&1 || true
  if fm_backend_isx_sweep_due "$state" "$dir"; then
    sweep=1
    date +%s > "$state/.isx-sweep-stamp.tmp" && mv -f "$state/.isx-sweep-stamp.tmp" "$state/.isx-sweep-stamp"
  fi
  max=${FM_ISX_SYNC_PARALLEL:-8}
  case "$max" in ''|*[!0-9]*|0) max=8 ;; esac
  while IFS=' ' read -r id task; do
    [ -n "$task" ] || continue
    [ "$sweep" = 1 ] || fm_backend_isx_due "$state" "$id" "$task" "$dir" || continue
    rm -f "$dir/changed/$task"
    if [ "${#pids[@]}" -ge "$max" ]; then
      wait "${pids[0]}" 2>/dev/null || true
      pids=("${pids[@]:1}")
    fi
    { fm_backend_isx_sync "$state" "$data" "$id" || : > "$dir/changed/$task"; } &
    pids+=("$!")
  done <<EOF
$pairs
EOF
  for n in ${pids[@]+"${pids[@]}"}; do
    wait "$n" 2>/dev/null || true
  done
  return 0
}

# fm_backend_isx_forget <isx-task-id>: drop the task's change marker at cleanup.
fm_backend_isx_forget() {
  local dir
  case "$1" in ''|*[!A-Za-z0-9_-]*) return 0 ;; esac
  dir=$(fm_backend_isx_broker_dir) || return 0
  rm -f "$dir/changed/$1"
}

# --- landing ------------------------------------------------------------------

# fm_backend_isx_head <meta> <fetch:0|1>: the head-script lines for the task's
# instance (fm_backend_isx_head_script) without its sentinel, or
# `missing`/`unreadable`.
fm_backend_isx_head() {
  local meta=$1 instance wt dir out rc=0
  instance=$(fm_meta_get "$meta" isx_instance)
  wt=$(fm_meta_get "$meta" worktree)
  dir=${wt#isx:"$instance":}
  [ -n "$instance" ] && [ "$dir" != "$wt" ] || { printf 'unreadable'; return 0; }
  out=$(fm_backend_isx_exec "$instance" "$dir" "$(fm_backend_isx_head_script)" \
    "$(jq -nc --arg f "$2" '{FM_ISX_FETCH:$f}')" 2>/dev/null) || rc=$?
  if [ "$rc" = 3 ] && [ "$(printf '%s' "$out" | jq -r '.error // empty')" = not_found ]; then
    printf 'missing'
    return 0
  fi
  if [ "$rc" != 0 ] || ! out=$(fm_backend_isx_exec_stdout "$out" "head check" 2>/dev/null); then
    printf 'unreadable'
    return 0
  fi
  printf '%s\n' "$out" | sed '$d'
}

# 0 when <sha> is a commit in <project> reachable from its local landing
# branch or from any remote-tracking ref there.
fm_backend_isx_landed_in_project() {  # <project> <landing> <sha>
  local ref
  git -C "$1" cat-file -e "$3^{commit}" 2>/dev/null || return 1
  if [ -n "$2" ] && git -C "$1" merge-base --is-ancestor "$3" "refs/heads/$2" 2>/dev/null; then
    return 0
  fi
  ref=$(git -C "$1" for-each-ref --contains "$3" --format='%(refname)' refs/remotes 2>/dev/null | head -n 1)
  [ -n "$ref" ]
}

# fm_backend_isx_landed <meta>: 0 when the crew instance holds no unlanded
# work: its copy is clean and its HEAD is on a remote branch (pushed), or is
# in the coordinator project's landing branch or remote refs. An instance isx
# no longer has passes only when the recorded local-only head landed. On
# refusal, stdout holds one reason.
fm_backend_isx_landed() {
  local meta=$1 project landing lines line sha done_head
  project=$(fm_meta_get "$meta" project)
  landing=$(fm_backend_isx_landing_branch "$project" "$(fm_meta_get "$meta" base_branch)" 2>/dev/null) || landing=
  lines=$(fm_backend_isx_head "$meta" 1)
  line=$(printf '%s\n' "$lines" | head -n 1)
  case "$line" in
    pushed\ *|local\ *)
      while IFS=' ' read -r line sha; do
        case "$line" in
          pushed) ;;
          local|unpushed)
            fm_backend_isx_landed_in_project "$project" "$landing" "$sha" && continue
            printf '%s\n' "the crew instance's commit $sha is not on any remote branch and not in the project's ${landing:-landing} branch"
            return 1
            ;;
          *) printf '%s\n' "the crew instance answered the landed check unexpectedly"; return 1 ;;
        esac
      done <<EOF
$lines
EOF
      return 0
      ;;
    dirty) printf '%s\n' "the crew instance's repository has uncommitted changes"; return 1 ;;
    nohead) printf '%s\n' "the crew instance's repository state could not be read"; return 1 ;;
    missing)
      done_head=$(fm_meta_get "$meta" local_done_head)
      if [ -n "$done_head" ] && fm_backend_isx_landed_in_project "$project" "$landing" "$done_head"; then
        return 0
      fi
      printf '%s\n' "the crew instance no longer exists, so its work cannot be proven landed"
      return 1
      ;;
  esac
  printf '%s\n' "the crew instance could not be reached to prove its work landed"
  return 1
}

# fm_backend_isx_import_branch <meta> <branch> <landing>: copy the ship
# branch from the crew instance into the coordinator project as
# refs/heads/<branch>, preserving its commits, through a git bundle read in
# chunks. Never forces: an existing different branch refuses. Prints the
# imported head; on refusal stdout holds one reason.
fm_backend_isx_import_branch() {
  local meta=$1 branch=$2 landing=$3 project instance wt dir exclude env out line head size file tmp off len chunk
  project=$(fm_meta_get "$meta" project)
  instance=$(fm_meta_get "$meta" isx_instance)
  wt=$(fm_meta_get "$meta" worktree)
  dir=${wt#isx:"$instance":}
  exclude=$(git -C "$project" rev-parse --verify --quiet "refs/heads/$landing^{commit}" 2>/dev/null || true)
  env=$(jq -nc --arg b "$branch" --arg x "$exclude" '{FM_ISX_BRANCH:$b, FM_ISX_EXCLUDE:$x}')
  if ! out=$(fm_backend_isx_exec "$instance" "$dir" "$(fm_backend_isx_bundle_script)" "$env" 2>/dev/null) \
    || ! out=$(fm_backend_isx_exec_stdout "$out" "bundle" 2>/dev/null); then
    printf '%s\n' "the ship branch could not be read from the crew instance"
    return 1
  fi
  line=$(printf '%s\n' "$out" | head -n 1)
  case "$line" in
    nobranch) printf '%s\n' "the crew instance has no branch $branch"; return 1 ;;
    contained\ *)
      head=${line#contained }
      ;;
    bundle\ *)
      # shellcheck disable=SC2086 # Deliberate field splitting of one answer line.
      set -- $line
      head=$2 size=$3 file=$4
      case "$size" in ''|*[!0-9]*) printf '%s\n' "the bundle size is unreadable"; return 1 ;; esac
      tmp=$(mktemp "${TMPDIR:-/tmp}/fm-isx-bundle.XXXXXX") || return 1
      off=0
      while [ "$off" -lt "$size" ]; do
        len=$FM_BACKEND_ISX_CHUNK
        env=$(jq -nc --arg f "$file" --arg o "$off" --arg l "$len" '{FM_ISX_FILE:$f, FM_ISX_OFFSET:$o, FM_ISX_LENGTH:$l, FM_ISX_DONE:"0"}')
        if ! chunk=$(fm_backend_isx_exec "$instance" "$dir" "$(fm_backend_isx_chunk_script)" "$env" 2>/dev/null) \
          || ! chunk=$(fm_backend_isx_exec_stdout "$chunk" "bundle read" 2>/dev/null); then
          rm -f "$tmp"
          printf '%s\n' "the bundle could not be read from the crew instance"
          return 1
        fi
        chunk=$(printf '%s\n' "$chunk" | sed -n 's/^chunk //p')
        printf '%s' "$chunk" | fm_backend_isx_b64d >> "$tmp" || { rm -f "$tmp"; return 1; }
        off=$((off + len))
      done
      env=$(jq -nc --arg f "$file" '{FM_ISX_FILE:$f, FM_ISX_OFFSET:"0", FM_ISX_LENGTH:"0", FM_ISX_DONE:"1"}')
      fm_backend_isx_exec "$instance" "$dir" "$(fm_backend_isx_chunk_script)" "$env" >/dev/null 2>&1 || true
      if [ "$(wc -c < "$tmp" | tr -d ' ')" != "$size" ] \
        || ! git -C "$project" bundle verify "$tmp" >/dev/null 2>&1; then
        rm -f "$tmp"
        printf '%s\n' "the bundle from the crew instance does not apply to the project; refresh the project's local copy and retry"
        return 1
      fi
      if ! git -C "$project" fetch --quiet "$tmp" "refs/heads/$branch:refs/heads/$branch" 2>/dev/null; then
        rm -f "$tmp"
        printf '%s\n' "the project's branch $branch could not take the crew's head (it exists and differs, or the fetch failed)"
        return 1
      fi
      rm -f "$tmp"
      ;;
    *) printf '%s\n' "the crew instance answered the bundle request unexpectedly"; return 1 ;;
  esac
  if ! git -C "$project" cat-file -e "$head^{commit}" 2>/dev/null; then
    printf '%s\n' "the crew's head $head is not in the project after import"
    return 1
  fi
  if git -C "$project" show-ref --verify --quiet "refs/heads/$branch"; then
    [ "$(git -C "$project" rev-parse "refs/heads/$branch")" = "$head" ] || {
      printf '%s\n' "the project's branch $branch exists and differs from the crew's head $head"
      return 1
    }
  else
    git -C "$project" update-ref "refs/heads/$branch" "$head" "" 2>/dev/null || {
      printf '%s\n' "the project's branch $branch could not be created"
      return 1
    }
  fi
  printf '%s\n' "$head"
}

# fm_backend_isx_accept_done <mode> <meta>: the isx arm of bin/fm-dod-lib.sh's
# ship done gate. direct-PR: the instance's clean HEAD is on a remote branch.
# local-only: the ship branch is imported into the coordinator project and its
# head printed for the caller to pin. On refusal, stdout holds one reason.
fm_backend_isx_accept_done() {
  local mode=$1 meta=$2 line sha branch landing head
  # No fetch: a worker's own push updates its remote-tracking ref, and this
  # gate runs inside callers' short per-task bounds.
  line=$(fm_backend_isx_head "$meta" 0 | head -n 1)
  case "$line" in
    dirty) printf '%s\n' "the crew instance's repository has uncommitted changes"; return 1 ;;
    pushed\ *|local\ *) sha=${line#* } ;;
    missing) printf '%s\n' "named head cannot be verified: the crew instance no longer exists"; return 1 ;;
    *) printf '%s\n' "named head cannot be verified: the crew instance could not be read"; return 1 ;;
  esac
  case "$mode" in
    local-only)
      branch=$(fm_meta_get "$meta" branch)
      landing=$(fm_backend_isx_landing_branch "$(fm_meta_get "$meta" project)" "$(fm_meta_get "$meta" base_branch)") || {
        printf '%s\n' "the project's landing branch could not be determined"
        return 1
      }
      head=$(git -C "$(fm_meta_get "$meta" project)" rev-parse --verify --quiet "refs/heads/$branch^{commit}" 2>/dev/null || true)
      if [ "$head" != "$sha" ]; then
        head=$(fm_backend_isx_import_branch "$meta" "$branch" "$landing") || { printf '%s\n' "$head"; return 1; }
      fi
      [ "$head" = "$sha" ] || {
        printf '%s\n' "the crew instance's HEAD $sha is not the head of its branch $branch ($head)"
        return 1
      }
      printf '%s\n' "$sha"
      ;;
    *)
      case "$line" in
        pushed\ *) printf '%s\n' "$sha" ;;
        *) printf '%s\n' "named head $sha is unreachable outside the crew instance"; return 1 ;;
      esac
      ;;
  esac
}
