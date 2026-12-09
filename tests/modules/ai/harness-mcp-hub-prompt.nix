{ config, lib, ... }:

let
  agentsMdText = builtins.readFile config.my.home.ai.harness.agentsMd.source;

  # Other modules in this combined evaluation turn mcpfs on, and then the hub
  # fragment is dropped on purpose: the same tools arrive as files and no MCP
  # server exists for them, so telling the agent to call `get_tool_schema` on a
  # server nobody registered would point at tools that are not there. This
  # module asserts what the MCP transport promises, so it only applies while
  # that transport is the one in use; tests/modules/mcp/mcpfs.nix pins the
  # mcpfs counterpart.
  mcpfsEnabled = config.my.home.mcp.hub.client.enable && config.my.home.mcp.mcpfs.enable;
in
{
  config = {
    my.home.ai.harness.enable = true;
    my.home.mcp.hub.client.enable = true;

    assertions = lib.optionals (!mcpfsEnabled) [
      {
        assertion =
          lib.hasInfix "MCP tools behind mcp-compressor" agentsMdText
          && lib.hasInfix "`get_tool_schema`" agentsMdText;
        message = "Default agentsMd must tell agents to call get_tool_schema first when a tool is reached through mcp-compressor (hub bridges).";
      }
    ];
  };
}
