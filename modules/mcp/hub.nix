# Need mcp-server-nix as overlays, NOT module.
# Because module generates json file on build, so it's not possible to use it as Nix home-manager configuration.

{
  config,
  pkgs,
  lib,
  ...
}:
with lib;
with lib.types;
let
  cfg = config.my.home.mcp;

  # stdio bridge to one hub group: this is the MCP server the agents spawn, and
  # the program mcpfs drives when it mounts the same group as files.
  mcpRemoteGroupScript = server:
    pkgs.writeShellScriptBin "mcp-remote-group-${server.name}" ''
      ${pkgs.my.mcp-compressor}/bin/mcp-compressor --compression medium -- \
        http://${server.host}:${builtins.toString server.port}/v0/groups/''${1:-input group}/mcp \
        -H "Authorization:Bearer dummy"
    '';

  mcp-remote-group-scripts = map mcpRemoteGroupScript cfg.hub.client.servers;

  # Mount the stdio bridge above through mcpfs, so the group's tools, resources
  # and skills are plain files under <mountpoint>/<server>/. The group defaults
  # to "input group" as in the bridge; override with MCPFS_GROUP.
  mcpfsMountScript = server:
    pkgs.writeShellScriptBin "mcpfs-mount-${server.name}" ''
      set -eu
      mountpoint="''${1:-''${XDG_RUNTIME_DIR:-/tmp}/mcpfs/${server.name}}"
      mkdir -p "$mountpoint"
      trap 'fusermount3 -uz -- "$mountpoint" 2>/dev/null || true' EXIT INT TERM
      exec ${lib.getExe' pkgs.my.mcpfs "mcpfs-fusefs"} mount "$mountpoint" \
        --server ${lib.escapeShellArg server.name} stdio:// \
        --command ${mcpRemoteGroupScript server}/bin/mcp-remote-group-${server.name} \
        "''${MCPFS_GROUP:-input group}"
    '';

  mcpfs-mount-scripts = map mcpfsMountScript cfg.hub.client.servers;
in
{
  options.my.home.mcp.hub.client = {
    enable = mkEnableOption "Enable MCP client for MCP Hub";
    servers = mkOption {
      description = "List of MCP hub servers";
      type = types.listOf (types.submodule {
        options = {
          name = mkOption {
            description = "Name of the server";
            type = types.str;
          };
          host = mkOption {
            description = "Host of MCP hub";
            type = types.str;
            default = "127.0.0.1";
          };
          port = mkOption {
            description = "Port number of MCP hub client";
            type = types.port;
            default = 3001;
          };
        };
      });
      default = [
        {
          name = "default";
          host = "127.0.0.1";
          port = 3001;
        }
      ];
    };
  };

  config = lib.mkIf config.my.home.mcp.hub.client.enable {
    # For CLI
    home.packages = mcp-remote-group-scripts ++ mcpfs-mount-scripts;
  };
}
