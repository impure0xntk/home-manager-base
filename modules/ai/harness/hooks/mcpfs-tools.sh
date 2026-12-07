#!/usr/bin/env bash
# SessionStart hook: inject the one-line tool list of each mounted MCP hub
# group into the session prompt.
#
# The mount is a host-side resource (systemd user service, see
# modules/mcp/mcpfs.nix); this hook only reads it. The list itself comes
# from `<mount>/tools/server_get_tool_schema --help`, whose DESCRIPTION
# section already carries every backend tool as "name(args): one-line
# description" -- running --help makes no MCP call, so this stays cheap
# and side-effect free. Anything missing, unmounted or slow yields empty
# stdout (like refresh-index.sh): a hook must never stall or fail a
# session over a tool catalogue.
#
# usage: mcpfs-tools.sh <mount-root> <wait-seconds> <server> [server...]

set -uo pipefail

# The agent pipes the hook payload on stdin; drain it so the write cannot
# block on a full pipe buffer while a mount is being waited on.
cat >/dev/null 2>&1 || true

mount_root=${1:-"${XDG_DATA_HOME:-$HOME/.local/share}/mcpfs"}
wait_seconds=${2:-15}
if (($# >= 2)); then
  shift 2
else
  shift $#
fi

deadline=$((SECONDS + wait_seconds))
output=""

for server in "$@"; do
  mountpoint="${mount_root}/${server}"
  help_tool="${mountpoint}/tools/server_get_tool_schema"

  # The resident service may still be fetching the catalogue when the
  # session starts; wait out the shared deadline, then give up quietly.
  while ((SECONDS < deadline)); do
    if timeout 2 test -r "${help_tool}" 2>/dev/null; then
      break
    fi
    sleep 1
  done
  timeout 2 test -r "${help_tool}" 2>/dev/null || continue

  if [[ -x ${help_tool} ]]; then
    help="$(timeout 20 "${help_tool}" --help 2>/dev/null)" || continue
  else
    help="$(timeout 20 bash "${help_tool}" --help 2>/dev/null)" || continue
  fi
  [[ -n ${help} ]] || continue

  # Prefer the explicit "Available tools are:" list inside DESCRIPTION;
  # fall back to the DESCRIPTION section itself. Either way the input
  # schemas stay out -- they are fetched on demand with --help or
  # get_tool_schema.
  tool_list="$(
    printf '%s\n' "${help}" |
      awk '
        /^DESCRIPTION:?$/ { desc = 1; next }
        desc && /^[A-Z][A-Z ]*$/ { desc = 0 }
        desc { section = section $0 ORS }
        /^Available tools are:/ { list_active = 1; next }
        list_active && /^<\/tools>/ { list_active = 0 }
        list_active && /^[A-Z][A-Z ]*$/ { list_active = 0 }
        list_active { listing = listing $0 ORS }
        END { print (listing != "" ? listing : section) }
      ' |
      grep -v '^</\?tools>$' |
      head -n 160 || true
  )"
  [[ -n ${tool_list} ]] || continue

  if [[ -z ${output} ]]; then
    output="MCP tools available through mcpfs mounts under ${mount_root}. Run <mount>/tools/<name> --help for a tool's full input schema; executing a tool script performs the real MCP call."
  fi
  output="${output}

[${server}: ${mountpoint}]
${tool_list}"
done

if [[ -n ${output} ]]; then
  printf '%s\n' "${output}"
fi

# Explicit success: the last test's status must not leak out as the hook's
# exit code, or a session with no mount would read as a failed hook.
exit 0
