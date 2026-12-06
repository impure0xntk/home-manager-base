{ config, lib, ... }:

let
  agentsMdText = builtins.readFile config.my.home.ai.harness.agentsMd.source;
in
{
  config = {
    my.home.ai.harness.enable = true;
    my.home.mcp.hub.client.enable = true;

    assertions = [
      {
        assertion = lib.hasInfix "MCP tools behind mcp-compressor" agentsMdText
          && lib.hasInfix "`get_tool_schema`" agentsMdText;
        message = "Default agentsMd must tell agents to call get_tool_schema first when a tool is reached through mcp-compressor (hub bridges).";
      }
    ];
  };
}
