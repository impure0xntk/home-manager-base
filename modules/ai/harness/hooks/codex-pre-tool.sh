#!/usr/bin/env bash

# Codex PreToolUse hook: rtk rewrite and fence audit in ONE process.
#
# Codex runs every matching command hook for an event in parallel, so
# the previous two-entry shape (rtk hook, then fence-audit hook) could
# not guarantee the audit ever saw the rewritten command: the audit
# judged the ORIGINAL command while rtk's `updatedInput` rewrote it
# separately. Sequencing here makes the audit judge the command that
# will actually run. The audit itself normalises launchers (`rtk`,
# `rtk proxy`, `env`, `command`, ...) off, so passing it the rewritten
# command still reaches the underlying verb fence denies.
#
# Contract (pinned by test_codex_pre_tool.py):
#   - rtk rewrite output with no permissionDecision -> add `allow`
#     (codex would otherwise prompt on a command rtk itself generated).
#   - rtk output carrying ANY explicit permissionDecision (deny, ask,
#     allow) -> passed through exactly; a deny is never rewritten.
#   - no rewrite -> rtk's output (usually empty/{}) passes through.
#   - fence deny on the REWRITTEN command -> fence's deny JSON wins
#     over any rewrite, and no `allow` is ever added.
#   - fence-audit argument omitted (sandbox off) -> rewrite only.
#
# stdin is the codex payload, read once and handed to both stages.
# rtk speaks the Claude envelope and answers with
# hookSpecificOutput.updatedInput; fence-audit answers `{}` or its deny
# JSON. Fail-open throughout: an unparseable stage result leaves the
# input untouched rather than stalling the session.
#
# usage: codex-pre-tool.sh <rtk-binary> [fence-audit-binary]

set -uo pipefail

rtk=$1
fence_audit=${2:-}

payload=$(cat)

rewrite=$(
  printf '%s' "$payload" | "$rtk" hook claude 2>/dev/null
) || rewrite=""

# No rewrite (rtk printed nothing or failed): audit the original
# command exactly as the standalone fence-audit hook would.
if [[ -z $rewrite ]]; then
  if [[ -n $fence_audit ]]; then
    printf '%s' "$payload" | "$fence_audit"
  fi
  exit 0
fi

# A rewrite rtk actually produced. Extract the rewritten command; when
# there is none, pass rtk's output through untouched (this also covers
# an explicit permissionDecision with no updatedInput).
rewritten=$(printf '%s' "$rewrite" | jq -r '.hookSpecificOutput.updatedInput.command // empty' 2>/dev/null) || rewritten=""

if [[ -z $rewritten ]]; then
  printf '%s\n' "$rewrite"
  exit 0
fi

# Audit the REWRITTEN command: rebuild a payload carrying it, so the
# standalone audit sees the exact string codex will execute. A deny
# here wins over the rewrite; the rewritten command never runs.
if [[ -n $fence_audit ]]; then
  audit_payload=$(printf '%s' "$payload" | jq -c --arg cmd "$rewritten" '.tool_input.command = $cmd' 2>/dev/null) || audit_payload=""
  if [[ -n $audit_payload ]]; then
    verdict=$(printf '%s' "$audit_payload" | "$fence_audit" 2>/dev/null) || verdict=""
    decision=$(printf '%s' "$verdict" | jq -r '.hookSpecificOutput.permissionDecision // .permissionDecision // empty' 2>/dev/null) || decision=""
    case $decision in
      deny | block)
        printf '%s\n' "$verdict"
        exit 0
        ;;
    esac
  fi
fi

# Fence passed (or is off): emit the rewrite, adding `allow` ONLY when
# rtk carried no permissionDecision of its own. An explicit decision
# from rtk (deny/ask/allow) is never rewritten.
printf '%s' "$rewrite" | jq -c '
  if type == "object"
     and (.hookSpecificOutput? | type == "object")
     and (.hookSpecificOutput | has("permissionDecision") | not)
  then .hookSpecificOutput.permissionDecision = "allow"
  elif type == "object" and (has("permissionDecision") | not)
  then .permissionDecision = "allow"
  else .
  end
' 2>/dev/null || printf '%s\n' "$rewrite"
