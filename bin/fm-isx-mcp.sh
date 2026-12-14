#!/usr/bin/env bash
# fm-isx-mcp.sh - isx MCP tool calls from a shell script, over the
# coordinator's one shared isx session.
#
# The isx runtime backend (bin/backends/isx.sh; docs/isx-backend.md owns setup
# and limits) drives crew instances through the `isx` MCP server that an isx
# coordinator instance reaches through the isx proxy. isx serves one session
# per caller instance and a new `initialize` ends the previous one, so a
# broker process (bin/fm-isx-broker.mjs, which owns the session, retry, and
# notification rules) holds that session and every call rides it
# concurrently. This script is the CLI every adapter primitive goes through,
# and it owns the broker's start and stop.
#
# Usage:
#   fm-isx-mcp.sh call <tool> [<arguments-json> | -]
#                            `-` reads the arguments from stdin, for a body
#                            larger than one command-line argument may be
#   fm-isx-mcp.sh ensure     start the broker unless it already runs
#   fm-isx-mcp.sh stop       stop this coordinator's broker, ending its session
#   fm-isx-mcp.sh dir        print the broker directory
#   fm-isx-mcp.sh --help
#
# Exit status and output of `call`:
#   0  the tool answered; stdout is its structuredContent JSON object, or
#      {"text":"..."} when the answer carried only text.
#   3  the tool refused; stdout is {"error":"<code>","message":"<text>"} with
#      isx's own error code (not_found, wrong_state, not_approved, busy, ...),
#      `protocol` for a JSON-RPC error, and `refused` when a refusal names no
#      code; stderr carries one line naming the tool and the code.
#   4  the server could not be reached, the broker could not start, or the
#      call's answer was lost with its session; stderr says why (including
#      whether the call may have run) and stdout is empty.
#   2  usage error.
#
# The broker: one per coordinator user and endpoint, shared by every Firstmate
# home in the instance, because two sessions from one instance would end each
# other. Its directory is FM_ISX_BROKER_DIR, by default
# ${XDG_RUNTIME_DIR or TMPDIR or /tmp}/fm-isx-broker-<uid>-<endpoint cksum>
# (mode 0700), holding the socket `s`, `pid`, `log`, and the change markers
# under `changed/`. `call` starts the broker on demand; a start takes the
# directory's `start.lock`, so concurrent callers start one broker. `stop`
# signals only the pid recorded in that directory, and only when that process
# runs bin/fm-isx-broker.mjs.
#
# Environment: FM_ISX_MCP_URL (default https://mcp.isx.internal/mcp),
# FM_ISX_MCP_SECRET_FILE (default /run/isx/instance-secret), FM_ISX_BROKER_DIR,
# FM_ISX_BROKER_IDLE, FM_ISX_MCP_NOT_FOUND_RETRIES, and FM_ISX_MCP_TIMEOUT,
# read by the broker as its header describes. A started broker keeps the
# values it started with.

set -u

usage() {
  sed -n '2,/^$/{s/^# \{0,1\}//;p;}' "$0" | sed '$d'
}

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BROKER="$SCRIPT_DIR/fm-isx-broker.mjs"
: "${FM_ISX_MCP_URL:=https://mcp.isx.internal/mcp}"
: "${FM_ISX_MCP_SECRET_FILE:=/run/isx/instance-secret}"
export FM_ISX_MCP_URL FM_ISX_MCP_SECRET_FILE

broker_dir() {
  local base sum
  if [ -n "${FM_ISX_BROKER_DIR:-}" ]; then
    printf '%s' "$FM_ISX_BROKER_DIR"
    return 0
  fi
  base=${XDG_RUNTIME_DIR:-}
  if [ -z "$base" ] || [ ! -d "$base" ] || [ ! -w "$base" ]; then
    base=${TMPDIR:-/tmp}
  fi
  sum=$(printf '%s' "$FM_ISX_MCP_URL" | cksum | cut -d' ' -f1)
  printf '%s/fm-isx-broker-%s-%s' "${base%/}" "$(id -u)" "$sum"
}

DIR=$(broker_dir)
export FM_ISX_BROKER_DIR=$DIR

# The recorded broker pid, when that process is alive and runs this broker.
broker_pid() {
  local pid
  pid=$(cat "$DIR/pid" 2>/dev/null) || return 1
  case "$pid" in ''|*[!0-9]*) return 1 ;; esac
  kill -0 "$pid" 2>/dev/null || return 1
  if [ -r "/proc/$pid/cmdline" ]; then
    tr '\0' ' ' < "/proc/$pid/cmdline" | grep -q 'fm-isx-broker\.mjs' || return 1
  fi
  printf '%s' "$pid"
}

lock_start() {
  local waited=0 holder
  while ! mkdir "$DIR/start.lock" 2>/dev/null; do
    holder=$(cat "$DIR/start.lock/pid" 2>/dev/null || true)
    if [ -n "$holder" ] && ! kill -0 "$holder" 2>/dev/null; then
      rm -f "$DIR/start.lock/pid"
      rmdir "$DIR/start.lock" 2>/dev/null || true
      continue
    fi
    [ "$waited" -lt 300 ] || return 1
    sleep 0.1
    waited=$((waited + 1))
  done
  printf '%s\n' "$$" > "$DIR/start.lock/pid"
}

unlock_start() {
  rm -f "$DIR/start.lock/pid"
  rmdir "$DIR/start.lock" 2>/dev/null || true
}

ensure_broker() {
  local waited=0 rc=0
  if ! mkdir -p "$DIR" 2>/dev/null || ! chmod 700 "$DIR" 2>/dev/null; then
    echo "error: cannot create the isx broker directory $DIR" >&2
    return 1
  fi
  if broker_pid >/dev/null && [ -S "$DIR/s" ]; then
    return 0
  fi
  command -v node >/dev/null 2>&1 || {
    echo "error: the isx broker needs node" >&2
    return 1
  }
  lock_start || {
    echo "error: could not take $DIR/start.lock to start the isx broker" >&2
    return 1
  }
  if ! broker_pid >/dev/null || [ ! -S "$DIR/s" ]; then
    rm -f "$DIR/s" "$DIR/pid"
    nohup node "$BROKER" serve "$DIR" </dev/null >>"$DIR/log" 2>&1 &
    while [ ! -S "$DIR/s" ] || ! broker_pid >/dev/null; do
      if [ "$waited" -ge 100 ]; then
        rc=1
        break
      fi
      sleep 0.1
      waited=$((waited + 1))
    done
  fi
  unlock_start
  if [ "$rc" -ne 0 ]; then
    echo "error: the isx broker did not start; see $DIR/log" >&2
    return 1
  fi
}

stop_broker() {
  local pid waited=0
  pid=$(broker_pid) || return 0
  kill -TERM "$pid" 2>/dev/null || return 0
  while kill -0 "$pid" 2>/dev/null && [ "$waited" -lt 100 ]; do
    sleep 0.1
    waited=$((waited + 1))
  done
}

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
  dir) printf '%s\n' "$DIR"; exit 0 ;;
  ensure) ensure_broker || exit 4; exit 0 ;;
  stop) stop_broker; exit 0 ;;
  call) ;;
  *) usage >&2; exit 2 ;;
esac

[ "$#" -ge 2 ] && [ "$#" -le 3 ] || { usage >&2; exit 2; }
TOOL=$2
ARGS=${3:-'{}'}
[ "$ARGS" != - ] || ARGS=$(cat)
case "$TOOL" in
  ''|*[!a-z_]*) echo "error: invalid isx tool name '$TOOL'" >&2; exit 2 ;;
esac
printf '%s' "$ARGS" | jq -e 'type == "object"' >/dev/null 2>&1 || {
  echo "error: isx $TOOL arguments must be one JSON object" >&2
  exit 2
}

rc=0
printf '%s' "$ARGS" | node "$BROKER" call "$TOOL" || rc=$?
if [ "$rc" -eq 5 ]; then
  ensure_broker || exit 4
  rc=0
  printf '%s' "$ARGS" | node "$BROKER" call "$TOOL" || rc=$?
  if [ "$rc" -eq 5 ]; then
    echo "error: the isx broker is not listening; see $DIR/log" >&2
    exit 4
  fi
fi
exit "$rc"
