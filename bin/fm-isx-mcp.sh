#!/usr/bin/env bash
# fm-isx-mcp.sh - one isx MCP tool call from a shell script.
#
# The isx runtime backend (bin/backends/isx.sh; docs/isx-backend.md owns setup
# and limits) drives crew instances through the `isx` MCP server that an isx
# coordinator instance reaches through the isx proxy. This helper is the one
# client every adapter primitive goes through: no daemon, one session per call.
#
# Usage:
#   fm-isx-mcp.sh call <tool> [<arguments-json>]
#   fm-isx-mcp.sh --help
#
# Exit status and output:
#   0  the tool answered; stdout is its structuredContent JSON object, or
#      {"text":"..."} when the answer carried only text.
#   3  the tool refused; stdout is {"error":"<code>","message":"<text>"} with
#      isx's own error code (not_found, wrong_state, not_approved, busy, ...),
#      `protocol` for a JSON-RPC error, and `refused` when a refusal names no
#      code; stderr carries one line naming the tool and the code.
#   4  the server could not be reached, the call lock could not be taken in
#      time, or the answer was outside the protocol; stderr says why and stdout
#      is empty.
#   2  usage error.
#
# Transport:
#   By default, MCP Streamable HTTP to FM_ISX_MCP_URL
#   (https://mcp.isx.internal/mcp), the isx proxy's bridge for an instance
#   started with `isx branch --mcp-client`. Each request carries the
#   X-Isx-Instance-Secret header read from FM_ISX_MCP_SECRET_FILE
#   (/run/isx/instance-secret) at call time, because the secret rotates on
#   every instance start; curl reads it from a mode-0600 header file, so the
#   secret never appears in a process listing. curl verifies TLS against the
#   system store, which the isx proxy's CA is bound into.
#   With FM_ISX_MCP_COMMAND set, that command line (run with bash -c) is the
#   stdio MCP server instead; the portable tests point it at a mock.
#
# Sessions: every call is initialize, notifications/initialized, tools/call,
# then session end. The isx proxy serves ONE session per caller instance and a
# new initialize ends the previous one, killing its in-flight calls, so every
# call in this coordinator serializes on one lock: FM_ISX_MCP_LOCK (default
# ${TMPDIR:-/tmp}/fm-isx-mcp-<uid>.lock), waited for at most
# FM_ISX_MCP_LOCK_WAIT seconds (default 120). The coordinator's own agent must
# not call its isx tools while this home supervises isx crew, because its
# session and this helper's would end each other (docs/isx-backend.md).
# A session that takes instances back adopts their tasks in the background,
# so a task-scoped tool answered not_found right after initialize is retried
# in the same session, FM_ISX_MCP_NOT_FOUND_RETRIES times (default 5) one
# second apart, before the refusal stands.
#
# FM_ISX_MCP_TIMEOUT bounds each request in seconds (default 300).

set -u

usage() {
  sed -n '2,/^$/{s/^# \{0,1\}//;p;}' "$0" | sed '$d'
}

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
  call) ;;
  *) usage >&2; exit 2 ;;
esac
TOOL=${2:-}
ARGS=${3:-}
[ -n "$ARGS" ] || ARGS='{}'
case "$TOOL" in
  ''|*[!a-z_]*) echo "error: fm-isx-mcp: invalid tool name '$TOOL'" >&2; exit 2 ;;
esac
command -v jq >/dev/null 2>&1 || { echo "error: fm-isx-mcp: jq is not installed" >&2; exit 4; }
if ! printf '%s' "$ARGS" | jq -e 'type == "object"' >/dev/null 2>&1; then
  echo "error: fm-isx-mcp: arguments for $TOOL are not a JSON object" >&2
  exit 2
fi

URL=${FM_ISX_MCP_URL:-https://mcp.isx.internal/mcp}
SECRET_FILE=${FM_ISX_MCP_SECRET_FILE:-/run/isx/instance-secret}
TIMEOUT=${FM_ISX_MCP_TIMEOUT:-300}
LOCK_WAIT=${FM_ISX_MCP_LOCK_WAIT:-120}
NOT_FOUND_RETRIES=${FM_ISX_MCP_NOT_FOUND_RETRIES:-5}
case "$TIMEOUT$LOCK_WAIT$NOT_FOUND_RETRIES" in
  *[!0-9]*) echo "error: fm-isx-mcp: FM_ISX_MCP_TIMEOUT, FM_ISX_MCP_LOCK_WAIT, and FM_ISX_MCP_NOT_FOUND_RETRIES take whole seconds or counts" >&2; exit 2 ;;
esac
LOCK=${FM_ISX_MCP_LOCK:-${TMPDIR:-/tmp}/fm-isx-mcp-$(id -u).lock}

WORK=
LOCK_HELD=0
SERVER_PID=
SESSION=

cleanup() {
  if [ -n "$SERVER_PID" ]; then
    exec 7>&- 8<&-
    kill "$SERVER_PID" 2>/dev/null || true
    wait "$SERVER_PID" 2>/dev/null || true
  fi
  [ -z "$WORK" ] || rm -rf "$WORK"
  if [ "$LOCK_HELD" = 1 ]; then
    rm -f "$LOCK/pid" 2>/dev/null || true
    rmdir "$LOCK" 2>/dev/null || true
  fi
}
trap cleanup EXIT
trap 'exit 4' HUP INT TERM

# A plain mkdir lock with the holder's pid inside: a holder whose process is
# gone is reaped, so a killed call never wedges the coordinator.
lock_acquire() {
  local waited=0 holder
  while ! mkdir "$LOCK" 2>/dev/null; do
    holder=$(cat "$LOCK/pid" 2>/dev/null || true)
    case "$holder" in
      ''|*[!0-9]*)
        # A lock directory still being created has no pid yet; only an old
        # pidless one is abandoned.
        if [ -n "$(find "$LOCK" -maxdepth 0 -mmin +1 2>/dev/null)" ]; then
          rm -f "$LOCK/pid" 2>/dev/null; rmdir "$LOCK" 2>/dev/null || true
          continue
        fi
        ;;
      *)
        if ! kill -0 "$holder" 2>/dev/null; then
          rm -f "$LOCK/pid" 2>/dev/null; rmdir "$LOCK" 2>/dev/null || true
          continue
        fi
        ;;
    esac
    if [ "$waited" -ge $((LOCK_WAIT * 10)) ]; then
      echo "error: fm-isx-mcp: another isx call held $LOCK for ${LOCK_WAIT}s; refusing $TOOL rather than ending its session" >&2
      return 1
    fi
    sleep 0.1
    waited=$((waited + 1))
  done
  LOCK_HELD=1
  printf '%s\n' "$$" > "$LOCK/pid"
}

# --- HTTP transport -------------------------------------------------------

http_post() {  # <json> -> HTTP_CODE, $WORK/body, $WORK/hdr
  local -a session_header=()
  [ -z "$SESSION" ] || session_header=(-H "Mcp-Session-Id: $SESSION")
  printf '%s' "$1" > "$WORK/req"
  : > "$WORK/body"
  : > "$WORK/hdr"
  HTTP_CODE=$(curl -sS --max-time "$TIMEOUT" -o "$WORK/body" -D "$WORK/hdr" -w '%{http_code}' \
    -X POST -H @"$WORK/auth" -H 'Content-Type: application/json' \
    -H 'Accept: application/json, text/event-stream' \
    ${session_header[@]+"${session_header[@]}"} \
    --data-binary @"$WORK/req" "$URL" 2>"$WORK/curl.err") || {
    echo "error: fm-isx-mcp: could not reach $URL: $(tr '\n' ' ' < "$WORK/curl.err")" >&2
    return 1
  }
}

# The JSON-RPC response with <id> from the last POST, whether it came back as
# application/json or as an event stream of `data:` lines.
http_response() {  # <id>
  if grep -qi '^content-type:[[:space:]]*application/json' "$WORK/hdr"; then
    jq -c --argjson id "$1" 'select(type == "object" and .id == $id)' "$WORK/body" 2>/dev/null | head -1
  else
    sed -n 's/^data:[[:space:]]\{0,1\}//p' "$WORK/body" | tr -d '\r' \
      | jq -R -c --argjson id "$1" 'fromjson? | select(type == "object" and .id == $id)' 2>/dev/null | head -1
  fi
}

http_request() {  # <id> <json>
  http_post "$2" || return 1
  if [ "$HTTP_CODE" = 404 ] && [ -n "$SESSION" ]; then
    echo "error: fm-isx-mcp: the isx session ended during $TOOL (another initialize from this instance replaced it)" >&2
    return 1
  fi
  case "$HTTP_CODE" in
    2??) ;;
    *)
      echo "error: fm-isx-mcp: $URL answered HTTP $HTTP_CODE: $(head -c 300 "$WORK/body" | tr '\n' ' ')" >&2
      return 1
      ;;
  esac
  http_response "$1"
}

http_notify() {  # <json>
  http_post "$1" || return 1
  case "$HTTP_CODE" in
    2??) return 0 ;;
  esac
  echo "error: fm-isx-mcp: $URL answered HTTP $HTTP_CODE to a notification" >&2
  return 1
}

http_open() {
  local secret
  command -v curl >/dev/null 2>&1 || { echo "error: fm-isx-mcp: curl is not installed" >&2; return 1; }
  [ -r "$SECRET_FILE" ] || {
    echo "error: fm-isx-mcp: cannot read the instance secret at $SECRET_FILE; is this an isx instance started with --mcp-client?" >&2
    return 1
  }
  secret=$(tr -d '\r\n' < "$SECRET_FILE")
  [ -n "$secret" ] || { echo "error: fm-isx-mcp: the instance secret at $SECRET_FILE is empty" >&2; return 1; }
  ( umask 077; printf 'X-Isx-Instance-Secret: %s\n' "$secret" > "$WORK/auth" )
}

http_session_from_headers() {
  SESSION=$(grep -i '^mcp-session-id:' "$WORK/hdr" | tail -1 | cut -d: -f2- | tr -d ' \r\t')
}

http_close() {
  [ -n "$SESSION" ] || return 0
  curl -sS --max-time 10 -o /dev/null -X DELETE -H @"$WORK/auth" \
    -H "Mcp-Session-Id: $SESSION" "$URL" 2>/dev/null || true
}

# --- stdio transport ------------------------------------------------------

stdio_open() {
  mkfifo "$WORK/in" "$WORK/out" || return 1
  bash -c "$FM_ISX_MCP_COMMAND" < "$WORK/in" > "$WORK/out" 2>"$WORK/server.err" &
  SERVER_PID=$!
  exec 7>"$WORK/in" 8<"$WORK/out"
}

stdio_request() {  # <id> <json>
  local line match
  printf '%s\n' "$2" >&7 2>/dev/null || {
    echo "error: fm-isx-mcp: the stdio MCP server exited: $(tail -n 3 "$WORK/server.err" | tr '\n' ' ')" >&2
    return 1
  }
  while IFS= read -r -t "$TIMEOUT" line <&8; do
    match=$(printf '%s\n' "$line" | jq -R -c --argjson id "$1" 'fromjson? | select(type == "object" and .id == $id)' 2>/dev/null)
    if [ -n "$match" ]; then
      printf '%s\n' "$match"
      return 0
    fi
  done
  echo "error: fm-isx-mcp: no answer from the stdio MCP server: $(tail -n 3 "$WORK/server.err" | tr '\n' ' ')" >&2
  return 1
}

stdio_notify() {  # <json>
  printf '%s\n' "$1" >&7 2>/dev/null
}

# --- protocol ---------------------------------------------------------------

request() {  # <id> <json>
  if [ -n "${FM_ISX_MCP_COMMAND:-}" ]; then stdio_request "$@"; else http_request "$@"; fi
}

notify() {  # <json>
  if [ -n "${FM_ISX_MCP_COMMAND:-}" ]; then stdio_notify "$@"; else http_notify "$@"; fi
}

session_open() {
  local init resp
  if [ -n "${FM_ISX_MCP_COMMAND:-}" ]; then stdio_open || return 1; else http_open || return 1; fi
  init='{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"firstmate-isx","version":"1"}}}'
  resp=$(request 1 "$init") || return 1
  if [ -z "$resp" ] || ! printf '%s' "$resp" | jq -e '.result.protocolVersion' >/dev/null 2>&1; then
    echo "error: fm-isx-mcp: the isx MCP server did not complete initialize${resp:+: $(printf '%s' "$resp" | head -c 300)}" >&2
    return 1
  fi
  [ -n "${FM_ISX_MCP_COMMAND:-}" ] || http_session_from_headers
  notify '{"jsonrpc":"2.0","method":"notifications/initialized"}' || return 1
}

session_close() {
  [ -n "${FM_ISX_MCP_COMMAND:-}" ] || http_close
}

task_scoped() {
  case "$TOOL" in
    task_status|task_result|send_message|cancel_task|get_diff|wait_any|reclaim_task) return 0 ;;
  esac
  return 1
}

# One tools/call; prints the result object or returns 1 on transport failure.
tool_call() {  # <id>
  local body
  body=$(jq -c -n --arg name "$TOOL" --argjson args "$ARGS" --argjson id "$1" \
    '{jsonrpc:"2.0", id:$id, method:"tools/call", params:{name:$name, arguments:$args}}')
  request "$1" "$body"
}

main() {
  local resp code message id=2 tries=0
  WORK=$(mktemp -d "${TMPDIR:-/tmp}/fm-isx-mcp.XXXXXX") || exit 4
  lock_acquire || exit 4
  session_open || exit 4
  while :; do
    resp=$(tool_call "$id") || exit 4
    if [ -z "$resp" ]; then
      echo "error: fm-isx-mcp: no response to $TOOL" >&2
      exit 4
    fi
    if printf '%s' "$resp" | jq -e 'has("error")' >/dev/null 2>&1; then
      message=$(printf '%s' "$resp" | jq -r '.error.message // "JSON-RPC error"')
      jq -c -n --arg m "$message" '{error:"protocol", message:$m}'
      echo "error: fm-isx-mcp: $TOOL refused: protocol: $message" >&2
      session_close
      exit 3
    fi
    if printf '%s' "$resp" | jq -e '.result.isError == true or (.result._meta["dev.incusspawn/error"] != null)' >/dev/null 2>&1; then
      code=$(printf '%s' "$resp" | jq -r '.result._meta["dev.incusspawn/error"].code // "refused"')
      message=$(printf '%s' "$resp" | jq -r '.result._meta["dev.incusspawn/error"].message // ([.result.content[]? | select(.type == "text") | .text] | join("\n"))')
      if [ "$code" = not_found ] && task_scoped && [ "$tries" -lt "$NOT_FOUND_RETRIES" ]; then
        tries=$((tries + 1))
        id=$((id + 1))
        sleep 1
        continue
      fi
      jq -c -n --arg c "$code" --arg m "$message" '{error:$c, message:$m}'
      echo "error: fm-isx-mcp: $TOOL refused: $code: $(printf '%s' "$message" | head -n 1)" >&2
      session_close
      exit 3
    fi
    printf '%s' "$resp" | jq -c '.result.structuredContent // {text: ([.result.content[]? | select(.type == "text") | .text] | join("\n"))}' || exit 4
    session_close
    exit 0
  done
}

main
