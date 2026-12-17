#!/usr/bin/env bash
# Integration test for notify-dispatch.sh. Stub notify-send and apprise on
# PATH and assert what each backend receives. Invariants:
#
#  1. local backend: notify-send called with title and body, exit 0
#  2. telegram backend: apprise called with a tgram:// URL built from the
#     env file (token and chat id never appear in the store-generated
#     wrapper; they are read here at send time), exit 0
#  3. apprise backend: apprise called once per URL in APPRISE_URLS
#  4. approval events are never debounced; complete events are
#  5. missing env file / missing backend arguments: silent, exit 0
#  6. jcode env vars (no stdin payload) drive the same flow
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

cat >"$WORK/bin/notify-send" <<'EOF'
#!/usr/bin/env bash
printf 'notify-send %s\n' "$*" >>"$NOTIFY_LOG"
exit 0
EOF
cat >"$WORK/bin/apprise" <<'EOF'
#!/usr/bin/env bash
printf 'apprise %s\n' "$*" >>"$NOTIFY_LOG"
exit 0
EOF
chmod +x "$WORK/bin/notify-send" "$WORK/bin/apprise"

export PATH="$WORK/bin:$PATH"
export NOTIFY_LOG="$WORK/log"
export XDG_STATE_HOME="$WORK/state"
export AI_HARNESS_NOTIFY_DEBOUNCE_SECONDS=0

: >"$NOTIFY_LOG"
printf '{"session_id":"s1","cwd":"/work/repo","hook_event_name":"Stop"}' \
    | bash "$DISPATCH" complete local
expect_eq "local exit" "0" "$?"
expect_contains "local called" "notify-send" "$(cat "$NOTIFY_LOG")"
expect_contains "local title" "Agent completed" "$(cat "$NOTIFY_LOG")"

cat >"$WORK/telegram.env" <<'EOF'
TELEGRAM_BOT_TOKEN=test-token
TELEGRAM_CHAT_ID=12345
EOF
export AI_HARNESS_NOTIFY_TELEGRAM_ENV_FILE="$WORK/telegram.env"
: >"$NOTIFY_LOG"
printf '{"session_id":"s1","cwd":"/work/repo","hook_event_name":"Stop"}' \
    | bash "$DISPATCH" complete telegram
expect_eq "telegram exit" "0" "$?"
expect_contains "telegram url" "tgram://test-token/12345/" "$(cat "$NOTIFY_LOG")"

cat >"$WORK/apprise.env" <<'EOF'
APPRISE_URLS=https://example.com/hook1 https://example.com/hook2
EOF
export AI_HARNESS_NOTIFY_APPRISE_ENV_FILE="$WORK/apprise.env"
: >"$NOTIFY_LOG"
printf '{"session_id":"s1","cwd":"/work/repo","hook_event_name":"Stop"}' \
    | bash "$DISPATCH" complete apprise
expect_eq "apprise exit" "0" "$?"
expect_eq "apprise call count" "2" "$(grep -c '^apprise' "$NOTIFY_LOG")"

# approval is never debounced even with a nonzero window
export AI_HARNESS_NOTIFY_DEBOUNCE_SECONDS=3600
: >"$NOTIFY_LOG"
printf '{"session_id":"s2","cwd":"/work/repo","hook_event_name":"Notification","notification_type":"permission_prompt","tool_name":"Bash"}' \
    | bash "$DISPATCH" approval local
printf '{"session_id":"s2","cwd":"/work/repo","hook_event_name":"Notification","notification_type":"permission_prompt","tool_name":"Bash"}' \
    | bash "$DISPATCH" approval local
expect_eq "approval twice" "2" "$(grep -c '^notify-send' "$NOTIFY_LOG")"

# complete is debounced inside the window
: >"$NOTIFY_LOG"
printf '{"session_id":"s3","cwd":"/work/repo","hook_event_name":"Stop"}' \
    | bash "$DISPATCH" complete local
printf '{"session_id":"s3","cwd":"/work/repo","hook_event_name":"Stop"}' \
    | bash "$DISPATCH" complete local
expect_eq "complete debounced" "1" "$(grep -c '^notify-send' "$NOTIFY_LOG")"

# missing env file: silent success
export AI_HARNESS_NOTIFY_TELEGRAM_ENV_FILE="$WORK/nope.env"
: >"$NOTIFY_LOG"
printf '{"session_id":"s1","cwd":"/work/repo","hook_event_name":"Stop"}' \
    | bash "$DISPATCH" complete telegram
expect_eq "missing env exit" "0" "$?"
expect_eq "missing env silent" "0" "$(wc -l <"$NOTIFY_LOG" | tr -d ' ')"

# no backends selected: silent success
: >"$NOTIFY_LOG"
printf '{"session_id":"s1","cwd":"/work/repo","hook_event_name":"Stop"}' \
    | bash "$DISPATCH" complete
expect_eq "no backend exit" "0" "$?"

# jcode observer: env vars only, no stdin payload
export AI_HARNESS_NOTIFY_DEBOUNCE_SECONDS=0
: >"$NOTIFY_LOG"
JCODE_HOOK_EVENT=turn_end JCODE_HOOK_STATUS=ok JCODE_HOOK_SESSION_ID=j1 \
JCODE_HOOK_CWD=/work/repo bash "$DISPATCH" complete local </dev/null
expect_eq "jcode exit" "0" "$?"
expect_contains "jcode title" "Agent completed" "$(cat "$NOTIFY_LOG")"

# jcode error turn reports failure
: >"$NOTIFY_LOG"
JCODE_HOOK_EVENT=turn_end JCODE_HOOK_STATUS=error JCODE_HOOK_SESSION_ID=j2 \
JCODE_HOOK_CWD=/work/repo bash "$DISPATCH" complete local </dev/null
expect_contains "jcode error title" "Agent failed" "$(cat "$NOTIFY_LOG")"

if [ "$FAILURES" -ne 0 ]; then
    echo "FAILURES: $FAILURES" >&2
    exit 1
fi
echo "all ok"
