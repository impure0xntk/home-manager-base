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

  # Script bodies live in ./scripts.nix, shared with mcpfs.nix (which
  # schedules the mount wrapper as a resident service); this module only
  # installs them for hand use and documents the hub prompt.
  scripts = import ./scripts.nix { inherit pkgs lib; };
  mcp-remote-group-scripts = scripts.remoteFor cfg.hub.client.servers;
  mcpfs-mount-scripts = scripts.mountFor cfg.hub.client.servers;

  # The prompt the harness appends to `harness.agentsMd`, gated on this hub
  # being enabled. The stdio bridges above are `mcp-compressor` processes, so
  # a hub tool's arguments are not resident in the prompt: without this the
  # agent guesses them and burns a round trip on the error. The wrapper names
  # are per group, so the prompt names the `get_tool_schema` pattern rather
  # than a concrete `primary_get_tool_schema`: a backend name an agent cannot
  # call is worse than no name at all.
  #
  # With mcpfs on the mount is the access path, not the MCP server, so this
  # fragment is dropped: the mcpfs prompt in mcpfs.nix already covers the
  # tool list hook and --help schema lookup, and a second fragment telling
  # the agent to call get_tool_schema on a server that is never registered
  # would point at tools that do not exist.
  hubPrompt = ''
    ### MCP tools behind mcp-compressor

    - Tool schemas are compressed by `mcp-compressor`: before calling an MCP
      tool for the first time in a session, call its `get_tool_schema` wrapper
      first (the `<backend>_get_tool_schema` tool exposed for that backend, or
      `get_tool_schema` when there is only one) to load its arguments, then
      call the tool itself through the matching `invoke_tool` wrapper.
    - Do not guess an MCP tool's arguments from its name alone; the schema
      call is what tells you the parameter names and types.
    - When an mcpfs mount is present (see the "MCP tools as files" section
      below), a tool's `--help` under the mount says the same thing without
      a round trip, and the session-start hook already injected the
      one-line tool list.
  '';
in
{
  options.my.home.mcp.hub.client = {
    enable = mkEnableOption "Enable MCP client for MCP Hub";
    servers = mkOption {
      description = "List of MCP hub servers";
      type = types.listOf (
        types.submodule {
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
        }
      );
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
    # through `get_tool_schema` before the first real call. Gated off when
    # mcpfs is on: the same tools then arrive as files under the mount and
    # this fragment would document an MCP server no agent registers.
    my.home.ai.harness.agentsMdExtraText.mcpHub = lib.mkDefault (
      lib.optionalString (!config.my.home.mcp.mcpfs.enable) hubPrompt
    );
  };
}
