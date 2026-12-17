#!/usr/bin/env bash
# Notification dispatcher for agent lifecycle events.
#
# Agents fire this script from their lifecycle hooks with the same event
# vocabulary, so one dispatcher serves every agent without one wiring change
# per client:
#
#   complete     the turn finished (Claude dialect `Stop`, jcode `turn_end`)
#   approval     the agent is parked on a permission prompt asking the user
#                for a decision (Claude dialect `Notification` with the
#                `permission_prompt` matcher, `PermissionRequest`)
#   session-end  the session closed (Claude dialect `SessionEnd`, jcode
#                `session_end`)
#
# Callers differ only in how the payload arrives. Claude-dialect agents pipe
# the hook JSON on stdin; jcode observers receive no stdin and carry the
# state in JCODE_HOOK_* environment variables instead. Both are read here.
#
# Backends are configured in Nix options and passed as command-line arguments:
#   notify-dispatch.sh <complete|approval|session-end> <backend-name>...
#
# Backend environment variables:
#   AI_HARNESS_NOTIFY_BACKEND_<NAME>_CMD   command or command template
#   AI_HARNESS_NOTIFY_BACKEND_<NAME>_MODE  "stdin" or "template"
#   AI_HARNESS_NOTIFY_BACKEND_<NAME>_ENV   optional environment file path
#
# String commands ("stdin" mode) receive JSON on stdin:
#   {"event":"...","title":"...","body":"..."}
#
# Function commands ("template" mode) receive:
#   AI_NOTIFY_TITLE
#   AI_NOTIFY_BODY
#
# AI_HARNESS_NOTIFY_ENV_FILE contains the optional environment file path.
# The file is never sourced by this dispatcher.
#
# An event with no selected backend, a missing env file or a failed send
# never blocks or fails the session. This hook always exits 0.
#
# Complete events are debounced per session. Approval and session-end events
# are never debounced.

set -uo pipefail

event=${1:-complete}
shift || true

payload=$(cat 2>/dev/null || true)

# --- normalise the payload -------------------------------------------------

session_id=""
cwd="$PWD"
status=""
tool_name=""

jq_get() {
  local expr=$1

  if [ -n "$payload" ]; then
    printf '%s' "$payload" |
      jq -r "$expr // empty" 2>/dev/null || true
  fi
}

if [ -n "$payload" ]; then
  session_id=$(jq_get '.session_id')
  cwd=$(jq_get '.cwd // .working_dir')
  tool_name=$(jq_get '.tool_name // .tool_input.name')
fi

if [ -n "${JCODE_HOOK_EVENT:-}" ]; then
  session_id=${session_id:-${JCODE_HOOK_SESSION_ID:-}}
  cwd=${JCODE_HOOK_CWD:-$cwd}
  status=${JCODE_HOOK_STATUS:-}
fi

[ -n "$cwd" ] || cwd="$PWD"

host=$(hostname 2>/dev/null || echo unknown)
repo=$(basename "$cwd")

case "$event" in
  complete)
    if [ -n "$status" ] && [ "$status" = error ]; then
      word="failed"
    else
      word="completed"
    fi

    title="Agent ${word}"
    body="${repo} on ${host}: turn ${word}"
    ;;

  approval)
    title="Agent approval needed"

    if [ -n "$tool_name" ]; then
      body="${repo} on ${host}: waiting for approval (${tool_name})"
    else
      body="${repo} on ${host}: waiting for approval"
    fi
    ;;

  session-end)
    title="Agent session ended"
    body="${repo} on ${host}: session ended"
    ;;

  *)
    exit 0
    ;;
esac

# --- debounce complete events ----------------------------------------------

debounce_seconds=${AI_HARNESS_NOTIFY_DEBOUNCE_SECONDS:-0}

if [ "$event" = complete ] && [ "$debounce_seconds" -gt 0 ] 2>/dev/null; then
  state_dir="${XDG_STATE_HOME:-${HOME:-/tmp}/.local/state}/ai-harness/notify"

  mkdir -p "$state_dir" 2>/dev/null || true

  key=$(printf '%s' "${session_id:-$cwd}" | tr -c 'a-zA-Z0-9._-' '_')
  stamp_file="${state_dir}/${key}.complete"

  now=$(date +%s 2>/dev/null || echo 0)
  last=0

  if [ -f "$stamp_file" ]; then
    last=$(cat "$stamp_file" 2>/dev/null || echo 0)
  fi

  if [ "$now" -gt 0 ] &&
    [ "$last" -gt 0 ] &&
    [ $((now - last)) -lt "$debounce_seconds" ]; then
    exit 0
  fi

  printf '%s' "$now" >"$stamp_file" 2>/dev/null || true
fi

# --- prepare the backend payload -------------------------------------------

backend_payload=$(
  jq -cn \
    --arg event "$event" \
    --arg title "$title" \
    --arg body "$body" \
    '{event: $event, title: $title, body: $body}' 2>/dev/null
) || backend_payload=""

# --- send to each selected backend -----------------------------------------

for backend in "$@"; do
  prefix="AI_HARNESS_NOTIFY_BACKEND_${backend}"

  cmd_var="${prefix}_CMD"
  mode_var="${prefix}_MODE"
  env_var="${prefix}_ENV"

  cmd=${!cmd_var:-}
  [ -n "$cmd" ] || continue

  mode=${!mode_var:-stdin}
  env_file=${!env_var:-}

  # Skip backends whose configured environment file is unavailable.
  if [ -n "$env_file" ] && [ ! -f "$env_file" ]; then
    continue
  fi

  # Export the environment file path as data; never source the file.
  if [ -n "$env_file" ]; then
    export AI_HARNESS_NOTIFY_ENV_FILE="$env_file"
  else
    unset AI_HARNESS_NOTIFY_ENV_FILE || true
  fi

  case "$mode" in
    template)
      # The Nix module converts escaped placeholder arguments into quoted
      # shell variable references. Runtime values are not interpolated into
      # the command source passed to eval.
      export AI_NOTIFY_TITLE="$title"
      export AI_NOTIFY_BODY="$body"

      eval "$cmd" >/dev/null 2>&1 || true

      unset AI_NOTIFY_TITLE AI_NOTIFY_BODY
      ;;

    stdin)
      # String commands receive the normalized JSON payload on stdin.
      printf '%s\n' "$backend_payload" |
        bash -c "$cmd" >/dev/null 2>&1 || true
      ;;

    *)
      # Unknown modes are ignored.
      continue
      ;;
  esac

  unset AI_HARNESS_NOTIFY_ENV_FILE || true
done

exit 0

