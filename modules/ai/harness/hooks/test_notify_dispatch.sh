#!/usr/bin/env bash
# Integration test for notify-dispatch.sh. Stub commands on PATH and
# assert what each backend receives. Invariants:
#
#  1. local backend (function): command receives title/body as args, exit 0
#  2. telegram backend (string): command receives event, title, body via stdin, exit 0
#  3. approval events are never debounced; complete events are
#  4. missing env file / missing backend arguments: silent, exit 0
#  5. jcode env vars (no stdin payload) drive the same flow
set -u

FAILURES=0
expect_eq() {
    if [ "$2" = "$3" ]; then
        echo "ok $1"
    else
        echo "FAIL $1: got [$2] want [$3]"
        FAILURES=$((FAILURES + 1))
    fi
}
expect_contains() {
    case "$3" in
        *"$2"*) echo "ok $1" ;;
        *) echo "FAIL $1: [$3] does not contain [$2]"; FAILURES=$((FAILURES + 1)) ;;
    esac
}

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
DISPATCH="$SCRIPT_DIR/notify-dispatch.sh"

WORK=$(mktemp -d)
trap 'rm -rf -- "$WORK"' EXIT
mkdir -p "$WORK/bin" "$WORK/state"

# Stub commands that record when they are called
cat >"$WORK/bin/notify-send" <<'EOF'
#!/usr/bin/env bash
echo "called $*" >>"$NOTIFY_LOG.local"
exit 0
EOF
cat >"$WORK/bin/apprise" <<'EOF'
#!/usr/bin/env bash
echo "called $*" >>"$NOTIFY_LOG.apprise"
cat >/dev/null  # consume stdin
exit 0
EOF
chmod +x "$WORK/bin/notify-send" "$WORK/bin/apprise"

export PATH="$WORK/bin:$PATH"
export NOTIFY_LOG="$WORK/log"
export XDG_STATE_HOME="$WORK/state"
export AI_HARNESS_NOTIFY_DEBOUNCE_SECONDS=0

# --- Test 1: local backend (function format - pre-rendered command) ---
: >"$NOTIFY_LOG"
: >"$NOTIFY_LOG.local"
export AI_HARNESS_NOTIFY_BACKEND_LOCAL_CMD="notify-send 'Agent completed' 'repo on host: turn completed'"
export AI_HARNESS_NOTIFY_BACKEND_LOCAL_ENV=""
printf '{"session_id":"s1","cwd":"/work/repo","hook_event_name":"Stop"}' \
    | bash "$DISPATCH" complete local
expect_eq "local exit" "0" "$?"
expect_eq "local called" "1" "$(wc -l <"$NOTIFY_LOG.local" | tr -d ' ')"
expect_contains "local has title" "Agent completed" "$(cat "$NOTIFY_LOG.local")"
expect_contains "local has body" "repo on host: turn completed" "$(cat "$NOTIFY_LOG.local")"

# --- Test 2: telegram backend (string format - reads JSON from stdin) ---
cat >"$WORK/telegram.env" <<'EOF'
TELEGRAM_BOT_TOKEN=test-token
TELEGRAM_CHAT_ID=12345
EOF
export AI_HARNESS_NOTIFY_BACKEND_TELEGRAM_CMD="apprise"
export AI_HARNESS_NOTIFY_BACKEND_TELEGRAM_ENV="$WORK/telegram.env"
: >"$NOTIFY_LOG"
: >"$NOTIFY_LOG.apprise"
printf '{"session_id":"s1","cwd":"/work/repo","hook_event_name":"Stop"}' \
    | bash "$DISPATCH" complete telegram
expect_eq "telegram exit" "0" "$?"
expect_eq "telegram called" "1" "$(wc -l <"$NOTIFY_LOG.apprise" | tr -d ' ')"

# --- Test 3: approval is never debounced even with a nonzero window ---
export AI_HARNESS_NOTIFY_DEBOUNCE_SECONDS=3600
: >"$NOTIFY_LOG"
: >"$NOTIFY_LOG.local"
export AI_HARNESS_NOTIFY_BACKEND_LOCAL_CMD="notify-send 'Agent approval needed' 'repo on host: waiting for approval (Bash)'"
printf '{"session_id":"s2","cwd":"/work/repo","hook_event_name":"Notification","notification_type":"permission_prompt","tool_name":"Bash"}' \
    | bash "$DISPATCH" approval local
printf '{"session_id":"s2","cwd":"/work/repo","hook_event_name":"Notification","notification_type":"permission_prompt","tool_name":"Bash"}' \
    | bash "$DISPATCH" approval local
expect_eq "approval twice" "2" "$(wc -l <"$NOTIFY_LOG.local" | tr -d ' ')"

# --- Test 4: complete is debounced inside the window ---
: >"$NOTIFY_LOG"
: >"$NOTIFY_LOG.local"
export AI_HARNESS_NOTIFY_BACKEND_LOCAL_CMD="notify-send 'Agent completed' 'repo on host: turn completed'"
printf '{"session_id":"s3","cwd":"/work/repo","hook_event_name":"Stop"}' \
    | bash "$DISPATCH" complete local
printf '{"session_id":"s3","cwd":"/work/repo","hook_event_name":"Stop"}' \
    | bash "$DISPATCH" complete local
expect_eq "complete debounced" "1" "$(wc -l <"$NOTIFY_LOG.local" | tr -d ' ')"

# --- Test 5: missing env file: silent success ---
export AI_HARNESS_NOTIFY_BACKEND_TELEGRAM_ENV="$WORK/nope.env"
: >"$NOTIFY_LOG"
: >"$NOTIFY_LOG.apprise"
printf '{"session_id":"s1","cwd":"/work/repo","hook_event_name":"Stop"}' \
    | bash "$DISPATCH" complete telegram
expect_eq "missing env exit" "0" "$?"
expect_eq "missing env silent" "0" "$(wc -l <"$NOTIFY_LOG.apprise" | tr -d ' ')"

# --- Test 6: no backends selected: silent success ---
: >"$NOTIFY_LOG"
printf '{"session_id":"s1","cwd":"/work/repo","hook_event_name":"Stop"}' \
    | bash "$DISPATCH" complete
expect_eq "no backend exit" "0" "$?"

# --- Test 7: jcode observer: env vars only, no stdin payload ---
export AI_HARNESS_NOTIFY_DEBOUNCE_SECONDS=0
: >"$NOTIFY_LOG"
: >"$NOTIFY_LOG.local"
export AI_HARNESS_NOTIFY_BACKEND_LOCAL_CMD="notify-send 'Agent completed' 'repo on host: turn completed'"
JCODE_HOOK_EVENT=turn_end JCODE_HOOK_STATUS=ok JCODE_HOOK_SESSION_ID=j1 \
JCODE_HOOK_CWD=/work/repo bash "$DISPATCH" complete local </dev/null
expect_eq "jcode exit" "0" "$?"
expect_eq "jcode called" "1" "$(wc -l <"$NOTIFY_LOG.local" | tr -d ' ')"

# --- Test 8: jcode error turn reports failure ---
: >"$NOTIFY_LOG"
: >"$NOTIFY_LOG.local"
export AI_HARNESS_NOTIFY_BACKEND_LOCAL_CMD="notify-send 'Agent failed' 'repo on host: turn failed'"
JCODE_HOOK_EVENT=turn_end JCODE_HOOK_STATUS=error JCODE_HOOK_SESSION_ID=j2 \
JCODE_HOOK_CWD=/work/repo bash "$DISPATCH" complete local </dev/null
expect_eq "jcode error called" "1" "$(wc -l <"$NOTIFY_LOG.local" | tr -d ' ')"

if [ "$FAILURES" -ne 0 ]; then
    echo "FAILURES: $FAILURES" >&2
    exit 1
fi
echo "all ok"