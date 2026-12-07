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
  # splits the URL into a second backend argument, which mcp-compressor
  # rejects with "streamable HTTP backend URLs do not accept command
  # arguments". The default is "global": the hub has no "input group"
  # tool group, so that default only ever produced a clear config error;
  # callers that pass an explicit group (agent MCP settings, MCPFS_GROUP)
  # are unaffected.
  defaultGroup = "global";

  mcpRemoteGroupScript =
    server:
    pkgs.writeShellScriptBin "mcp-remote-group-${server.name}" ''
      group="''${1:-${defaultGroup}}"
      encoded=$(printf %s "$group" | sed -e 's/%/%25/g' -e 's/ /%20/g' -e 's/#/%23/g' -e 's/?/%3F/g')
      ${pkgs.my.mcp-compressor}/bin/mcp-compressor --compression medium -- \
        http://${server.host}:${builtins.toString server.port}/v0/groups/$encoded/mcp \
        -H "Authorization:Bearer [REDACTED:Authorization header]"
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
