#!/usr/bin/env bash
# SessionStart hook: inject the one-line tool list of each mounted MCP
# surface into the session prompt.
#
# The mount is a host-side resource (systemd user service, see
# modules/mcp/mcpfs.nix); this hook only reads it. The list comes from
# the mount itself with no MCP call: hub mounts (transparent bridge)
# expose one executable per real tool under tools/, core mounts do the
# same. This hook enumerates those files -- the cheap, side-effect
# free catalogue. A mount that still exposes only a schema wrapper is
# handled by parsing its --help DESCRIPTION the same way, so a stale
# mount from before the transparent bridge still yields a list.
# Anything missing, unmounted or slow yields empty stdout (like
# refresh-index.sh): a hook must never stall or fail a session over a
# tool catalogue.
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

  # The resident service may still be fetching the catalogue when the
  # session starts; wait out the shared deadline, then give up quietly.
  while ((SECONDS < deadline)); do
    if timeout 2 test -d "${mountpoint}/tools" 2>/dev/null; then
      break
    fi
    sleep 1
  done
  timeout 2 test -d "${mountpoint}/tools" 2>/dev/null || continue

  tool_list=""
  # Transparent mounts: one file per real tool. Names alone, plus a
  # pointer to --help for the full schema.
  if [[ -d ${mountpoint}/tools ]]; then
    tool_names=()
    for tool_file in "${mountpoint}"/tools/*; do
      [[ -e ${tool_file} ]] || continue
      tool_names+=("${tool_file##*/}")
    done
    if ((${#tool_names[@]} > 0)); then
      tool_list="$(printf '%s\n' "${tool_names[@]}" | head -n 160)"
    fi
  fi
  # Legacy compressed mounts exposed only the schema wrapper: recover
  # the tool names from its --help DESCRIPTION.
  if [[ -z ${tool_list} && -x ${mountpoint}/tools/server_get_tool_schema ]]; then
    help="$(timeout 20 "${mountpoint}/tools/server_get_tool_schema" --help 2>/dev/null)" || help=""
    if [[ -n ${help} ]]; then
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
    fi
  fi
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
