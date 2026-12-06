{ config, lib, ... }:

let
  agentsMdText = builtins.readFile config.my.home.ai.harness.agentsMd.source;
in
{
  config = {
    my.home.ai.harness.enable = true;
    my.home.ai.harness.memory.enable = true;
    my.home.mcp.hub.client.enable = true;

    # Dropping a fragment must not drop the tool itself: emptying
    # `agentsMdExtraText.rtk` removes only the RTK prompt section, the
    # `rtk` package stays installed through `codingAgentTools`.
    my.home.ai.harness.agentsMdExtraText.rtk = "";

    assertions = [
      {
        assertion =
          lib.hasInfix "MCP tools behind mcp-compressor" agentsMdText
          && lib.hasInfix "`get_tool_schema`" agentsMdText;
        message = "Default agentsMd must tell agents to call get_tool_schema first when a tool is reached through mcp-compressor (hub bridges).";
      }
      {
        assertion =
          lib.hasInfix "### Codegraph" agentsMdText
          && lib.hasInfix "### ctx" agentsMdText
          && lib.hasInfix "## MCP tools behind mcp-compressor" agentsMdText;
        message = "Default agentsMd must contain the codegraph, ctx and mcp-hub prompt fragments contributed through agentsMdExtraText.";
      }
      {
        assertion = !lib.hasInfix "### RTK" agentsMdText;
        message = "Setting agentsMdExtraText.rtk to an empty string must omit the RTK fragment from the default agentsMd.";
      }
      {
        assertion = config.my.home.ai.harness.codingAgentTools ? rtk;
        message = "Emptying agentsMdExtraText.rtk must not remove the rtk tool from codingAgentTools.";
      }
      {
        assertion = !lib.hasInfix "## Coding Agent Tools" agentsMdText;
        message = "The default agentsMd must not carry the old 'Coding Agent Tools' section header; fragments are appended directly.";
      }
    ];
  };
}
