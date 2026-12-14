# Per-server MCP hub scripts shared by hub.nix and mcpfs.nix.
#
# Both modules need the same two scripts per hub server:
#   - mcp-remote-group-<server>: stdio bridge to one hub group. This is
#     the MCP server agents spawn, and the program mcpfs drives when it
#     mounts the same group as files.
#   - mcpfs-mount-<server>: foreground wrapper that mounts that bridge
#     through mcpfs. hub.nix puts it on home.packages for hand use;
#     mcpfs.nix schedules it as a resident systemd user service.
#
# Keeping one definition here is what lets the service and the manual
# command stay identical. Reading the scripts back out of home.packages
# is not an option: that list is what the module system is computing.
{ pkgs, lib }:
let
  # The group name lands in a URL path, so percent-encode it: a raw space
  # would split the URL and break the bridge. The default is "global":
  # the hub has no "input group" tool group, so that default only ever
  # produced a clear config error; callers that pass an explicit group
  # (agent MCP settings, MCPFS_GROUP) are unaffected.
  defaultGroup = "global";

  # Order-restoring relay (order-relay.py) in front of mcp-remote: rmcp
  # Auto sends discover (id 0) then initialize (id 1) without waiting, and
  # the hub's two HTTP streams can answer id 1 first, which rmcp's
  # initialize wait rejects as uncorrelated against the late id 0 error.
  # The relay holds that error behind the initialize result; see the
  # relay docstring. Same writeScriptBin shape as mount-script.nix.
  orderRelay = pkgs.writeScriptBin "mcp-order-relay" (
    "#!${pkgs.python3.interpreter}\n" + builtins.readFile ./order-relay.py
  );

  mcpRemoteGroupScript =
    server:
    pkgs.writeShellScriptBin "mcp-remote-group-${server.name}" ''
      group="''${1:-${defaultGroup}}"
      encoded=$(printf %s "$group" | sed -e 's/%/%25/g' -e 's/ /%20/g' -e 's/#/%23/g' -e 's/?/%3F/g')
      # Transparent stdio bridge to the hub streamable HTTP endpoint: tools/list
      # passes through uncompressed, so the agent sees the real tool names and
      # input schemas instead of a compressed frontend. mcp-remote comes from
      # llm-agents.nix (pkgs.mcp-remote, 0.18.3). --protocol legacy is
      # load-bearing for mcpfs: rmcp starts with server/discover (id 0), gets
      # the hub's correlated -32601, then falls back to initialize (id 1).
      # --protocol auto instead probes with its own discover (id
      # "mcp-remote-discover-1", _meta protocolVersion 2026-07-28), times out
      # because the legacy hub rejected that probe before answering, and then
      # forwards initialize; the hub's error for the client's discover also
      # reaches mcpfs, whose expect_response rejects id 0 against id 1.
      # Legacy forwarding alone is still racy: the hub answers id 1 over
      # its stream before id 0's error over the other, and rmcp aborts on
      # the late id 0. The order relay below removes that race entirely
      # (verified: initialize-first mounts, plain legacy usually aborts).
      # --allow-http is required for the plain-HTTP LAN hub URL; without it
      # mcp-remote exits before connecting.
      # --no-oauth: the hub is unauthenticated, so a 401 must error out rather
      # than open a browser sign-in flow inside the bridge.
      # Logs go to stderr (mcp-remote's log/debugLog), keeping stdout pure
      # JSON-RPC. Proxy env is not read without --enable-proxy, so the LAN hub
      # is reached directly regardless of ALL_PROXY.
      backend_cmd=$(printf '%s\n' \
        ${lib.getExe pkgs.mcp-remote} \
        "http://${server.host}:${builtins.toString server.port}/groups/$encoded/mcp" \
        --protocol legacy --no-oauth --transport http-only --allow-http)
      export MCP_ORDER_CMD=$(printf '%s\n' "$backend_cmd" | ${lib.getExe pkgs.jq} -R . | ${lib.getExe pkgs.jq} -s .)
      exec ${lib.getExe orderRelay} "$@"
    '';

  # Mount the stdio bridge above through mcpfs, so the group's tools,
  # resources and skills are plain files under <mountpoint>/<server>/.
  # The group defaults to "${defaultGroup}" as in the bridge (which
  # URL-encodes it); override with MCPFS_GROUP.
  mcpfsMountScript =
    server:
    pkgs.writeShellScriptBin "mcpfs-mount-${server.name}" ''
      set -eu
      # The setuid fusermount3 only exists behind the system wrapper; a
      # store copy comes first on PATH inside a user session and its
      # mount fails with "Operation not permitted". Prefix it explicitly
      # (see mcpfs-mount-operation-not-permitted.md).
      export PATH="/run/wrappers/bin:$PATH"
      # Clear a stale mount left by a crashed predecessor, and treat an
      # existing plain directory as empty. Plain `mkdir -p` fails on a
      # stale FUSE mountpoint (File exists), which killed the service on
      # its first restart after the initial manual mount.
      mountpoint="''${1:-''${XDG_RUNTIME_DIR:-/tmp}/mcpfs/${server.name}}"
      fusermount3 -uz -- "$mountpoint" 2>/dev/null || true
      mkdir -p "$mountpoint"
      trap 'fusermount3 -uz -- "$mountpoint" 2>/dev/null || true' EXIT INT TERM
      exec ${lib.getExe' pkgs.my.mcpfs "mcpfs-fusefs"} mount "$mountpoint" \
        --server ${lib.escapeShellArg server.name} stdio:// \
        --command ${mcpRemoteGroupScript server}/bin/mcp-remote-group-${server.name} \
        "''${MCPFS_GROUP:-${defaultGroup}}"
    '';
in
{
  inherit defaultGroup mcpRemoteGroupScript mcpfsMountScript;

  remoteFor = servers: map mcpRemoteGroupScript servers;
  mountFor = servers: map mcpfsMountScript servers;
}
