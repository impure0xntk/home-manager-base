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
# Backends are chosen by the Nix options baked into the generated wrapper
# this script is invoked through (see harness/notify.nix):
#
#   local     notify-send (libnotify, which on WSL resolves to the Windows
#             toast replacement)
#   telegram  Apprise, with the bot token and chat id read from a sops env
#             file at send time and never written into the store
#   apprise   Apprise with a list of service URLs, likewise assembled from
#             sops env files at send time
#
# An event with no selected backend, a missing env file or a failed send
# never blocks or fails the session: like every other harness hook, this one
# fails open and always exits 0. Sending to the outside world must not be
# able to stall a turn. Complete events are debounced per session so a burst
# of short turns does not become a burst of identical notifications; approval
# events are never debounced, because the user is the thing being waited on.
#
# usage: notify-dispatch.sh <complete|approval|session-end> <backend>...
# with AI_HARNESS_NOTIFY_* environment variables set by the wrapper.

set -uo pipefail

event=${1:-complete}
shift || true

payload=$(cat 2>/dev/null || true)

# --- normalise the payload -------------------------------------------------
# Claude dialect carries everything on stdin; jcode carries it in the
# environment and pipes nothing.
session_id=""
cwd="$PWD"
status=""
notification_type=""
tool_name=""

jq_get() {
  local expr=$1
  if [ -n "$payload" ]; then
    printf '%s' "$payload" | jq -r "$expr // empty" 2>/dev/null || true
  fi
}

if [ -n "$payload" ]; then
  session_id=$(jq_get '.session_id')
  cwd=$(jq_get '.cwd // .working_dir')
  notification_type=$(jq_get '.notification_type')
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
    if [ -n "$status" ]; then
      [ "$status" = error ] && word="failed" || word="completed"
    elif [ -n "$notification_type" ] && [ "$notification_type" = "agent_completed" ]; then
      word="completed"
    else
      word="completed"
    fi
    title="Agent ${word}"
    body="${repo} on ${host}: turn ${word}"
    ;;
  approval)
    word="approval needed"
    title="Agent approval needed"
    if [ -n "$tool_name" ]; then
      body="${repo} on ${host}: waiting for approval (${tool_name})"
    else
      body="${repo} on ${host}: waiting for approval"
    fi
    ;;
  session-end)
    word="session ended"
    title="Agent session ended"
    body="${repo} on ${host}: session ended"
    ;;
  *)
    exit 0
    ;;
esac

# --- debounce complete events ----------------------------------------------
# Turns can complete in rapid succession (retries, subagent churn); repeated
# identical notifications are noise. Approval and session-end are one-off
# events by nature and always go through.
debounce_seconds=${AI_HARNESS_NOTIFY_DEBOUNCE_SECONDS:-0}
if [ "$event" = complete ] && [ "$debounce_seconds" -gt 0 ] 2>/dev/null; then
  state_dir="${XDG_STATE_HOME:-$HOME/.local/state}/ai-harness/notify"
  mkdir -p "$state_dir" 2>/dev/null || true
  key=$(printf '%s' "${session_id:-$cwd}" | tr -c 'a-zA-Z0-9._-' '_')
  stamp_file="${state_dir}/${key}.complete"
  now=$(date +%s 2>/dev/null || echo 0)
  last=0
  [ -f "$stamp_file" ] && last=$(cat "$stamp_file" 2>/dev/null || echo 0)
  if [ "$now" -gt 0 ] && [ "$last" -gt 0 ] && [ $((now - last)) -lt "$debounce_seconds" ]; then
    exit 0
  fi
  printf '%s' "$now" >"$stamp_file" 2>/dev/null || true
fi

# --- read a sops env file without evaluating it -----------------------------
# The generated env files hold KEY=value lines assembled from sops
# placeholders; reading them as data (never sourcing) keeps a compromised
# secret file from executing code inside a hook that runs on every event.
env_value() {
  local file=$1 key=$2
  [ -f "$file" ] || return 0
  while IFS='=' read -r k v; do
    case "$k" in
      "$key")
        v=${v#\"}
        v=${v%\"}
        v=${v#\'}
        v=${v%\'}
        printf '%s' "$v"
        return 0
        ;;
      \#* | "") ;;
    esac
  done <"$file"
}

# --- send to each selected backend ------------------------------------------
for backend in "$@"; do
  case "$backend" in
    local)
      if command -v notify-send >/dev/null 2>&1; then
        timeout 5 notify-send --category Agent --expire-time "${AI_HARNESS_NOTIFY_LOCAL_EXPIRE_MS:-10000}" "$title" "$body" >/dev/null 2>&1 || true
      fi
      ;;
    telegram)
      env_file=${AI_HARNESS_NOTIFY_TELEGRAM_ENV_FILE:-}
      [ -n "$env_file" ] || continue
      token=$(env_value "$env_file" TELEGRAM_BOT_TOKEN)
      chat_id=$(env_value "$env_file" TELEGRAM_CHAT_ID)
      [ -n "$token" ] && [ -n "$chat_id" ] || continue
      # Apprise takes the token in the URL; build it here so the store never
      # carries it and argv stays the only place it appears.
      timeout 15 apprise --title "$title" --body "$body" "tgram://${token}/${chat_id}/" >/dev/null 2>&1 || true
      ;;
    apprise)
      env_file=${AI_HARNESS_NOTIFY_APPRISE_ENV_FILE:-}
      [ -n "$env_file" ] || continue
      urls=$(env_value "$env_file" APPRISE_URLS)
      [ -n "$urls" ] || continue
      # APPRISE_URLS is space-separated; each entry is one service URL.
      old_ifs=$IFS
      IFS=' '
      for url in $urls; do
        timeout 15 apprise --title "$title" --body "$body" "$url" >/dev/null 2>&1 || true
      done
      IFS=$old_ifs
      ;;
  esac
done

exit 0
