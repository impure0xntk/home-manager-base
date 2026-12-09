{ config, lib, ... }:

let
  agentsMdText = builtins.readFile config.my.home.ai.harness.agentsMd.source;

  # This combined evaluation turns mcpfs on (tests/modules/mcp/mcpfs.nix), and
  # the hub fragment is dropped while it is: the same tools arrive as files and
  # no MCP server is registered for them, so the mcp-compressor section would
  # describe a server that does not exist. Its absence is asserted with the
  # mcpfs config rather than here; this module keeps pinning everything that
  # does not depend on the transport.
  mcpfsEnabled = config.my.home.mcp.hub.client.enable && config.my.home.mcp.mcpfs.enable;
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
          lib.hasInfix "### Codegraph" agentsMdText
          && lib.hasInfix "### ctx" agentsMdText
          && (lib.hasInfix "## MCP tools behind mcp-compressor" agentsMdText || mcpfsEnabled);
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
