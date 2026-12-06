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
  # The group name lands in a URL path, so percent-encode it: a raw space
  # splits the URL into a second backend argument, which mcp-compressor
  # rejects with "streamable HTTP backend URLs do not accept command arguments".
  # The default is "global": the hub has no "input group" tool group, so
  # that default only ever produced a clear config error; callers that pass
  # an explicit group (agent MCP settings, MCPFS_GROUP) are unaffected.
  defaultGroup = "global";
  mcpRemoteGroupScript = server:
    pkgs.writeShellScriptBin "mcp-remote-group-${server.name}" ''
      group="''${1:-${defaultGroup}}"
      encoded=$(printf %s "$group" | sed -e 's/%/%25/g' -e 's/ /%20/g' -e 's/#/%23/g' -e 's/?/%3F/g')
      ${pkgs.my.mcp-compressor}/bin/mcp-compressor --compression medium -- \
        http://${server.host}:${builtins.toString server.port}/v0/groups/$encoded/mcp \
        -H "Authorization:Bearer dummy"
    '';

  mcp-remote-group-scripts = map mcpRemoteGroupScript cfg.hub.client.servers;

  # Mount the stdio bridge above through mcpfs, so the group's tools, resources
  # and skills are plain files under <mountpoint>/<server>/. The group defaults
  # to "${defaultGroup}" as in the bridge (which URL-encodes it); override with MCPFS_GROUP.
  mcpfsMountScript = server:
    pkgs.writeShellScriptBin "mcpfs-mount-${server.name}" ''
      set -eu
      mountpoint="''${1:-''${XDG_RUNTIME_DIR:-/tmp}/mcpfs/${server.name}}"
      mkdir -p "$mountpoint"
      trap 'fusermount3 -uz -- "$mountpoint" 2>/dev/null || true' EXIT INT TERM
      exec ${lib.getExe' pkgs.my.mcpfs "mcpfs-fusefs"} mount "$mountpoint" \
        --server ${lib.escapeShellArg server.name} stdio:// \
        --command ${mcpRemoteGroupScript server}/bin/mcp-remote-group-${server.name} \
        "''${MCPFS_GROUP:-${defaultGroup}}"
    '';

  mcpfs-mount-scripts = map mcpfsMountScript cfg.hub.client.servers;

  # The prompt the harness appends to `harness.agentsMd`, gated on this hub
  # being enabled. The stdio bridges above are `mcp-compressor` processes, so
  # a hub tool's arguments are not resident in the prompt: without this the
  # agent guesses them and burns a round trip on the error. The wrapper names
  # are per group, so the prompt names the `get_tool_schema` pattern rather
  # than a concrete `primary_get_tool_schema`: a backend name an agent cannot
  # call is worse than no name at all.
  hubPrompt = ''
    ### MCP tools behind mcp-compressor

    - Tool schemas are compressed by `mcp-compressor`: before calling an MCP
      tool for the first time in a session, call its `get_tool_schema` wrapper
      first (the `<backend>_get_tool_schema` tool exposed for that backend, or
      `get_tool_schema` when there is only one) to load its arguments, then
      call the tool itself through the matching `invoke_tool` wrapper.
    - Do not guess an MCP tool's arguments from its name alone; the schema
      call is what tells you the parameter names and types.
  '';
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

    # Appended to the harness prompt (the default `harness.agentsMd` source
    # that `prompts/default.nix` builds and every agent installs) so an
    # agent told to use a hub tool via `mcp-remote-group-*` loads its schema
    # through `get_tool_schema` before the first real call.
    my.home.ai.harness.agentsMdExtraText.mcpHub = lib.mkDefault hubPrompt;
  };
}
