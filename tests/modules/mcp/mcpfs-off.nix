# The mcpfs switch has to stay a transport choice, not a removal: with it off
# every surface mcpfs replaces has to come back. That reverse direction cannot
# be asserted inside the combined evaluation, where another module turns mcpfs
# on (see tests/modules/mcp/mcpfs.nix), and it cannot be toggled per module, so
# it is a second evaluation (tests/flake/home-manager-mcpfs-off.nix) that only
# differs by leaving the switch disabled. Everything here is therefore the
# default configuration, and every assertion is the mcpfs.nix counterpart with
# the polarity flipped.
{
  config,
  lib,
  ...
}:

let
  harness = config.my.home.ai.harness;
  agentsMdText = builtins.readFile config.my.home.ai.harness.agentsMd.source;
in
{
  config = {
    my.home.ai = {
      # Harness modules are gated on this; the core backends and their
      # compressor entry only exist to be restored if it is on. A provider is
      # required alongside it and is not what this test is about.
      enable = true;
      providers = [
        {
          name = "mcpfs-off-test";
          url = "http://localhost:12345";
          api-key-env = "MCPFS_OFF_TEST_API_KEY";
          models = [
            {
              model = "model";
              roles = [ "chat" ];
            }
          ];
        }
      ];
    };
    my.home.ai.harness.enable = true;
    my.home.mcp.hub.client.enable = true;

    assertions = [
      {
        assertion = !config.my.home.mcp.mcpfs.enable;
        message = "This evaluation must leave mcpfs disabled: it pins the MCP-server transport that toggling mcpfs off restores.";
      }
      {
        # Core backends: the multiplexed compressor entry is registered again,
        # and no per-backend mount service exists to replace it.
        assertion =
          builtins.attrNames harness.mcpServers == [ harness.mcp.name ]
          && !config.systemd.user.services ? "mcpfs-mount-core-codegraph";
        message = "With mcpfs off the harness core backends must be registered as one MCP server and must not be mounted under core-<tool>.";
      }
      {
        # No shared SessionStart command: the hook would have nothing to
        # enumerate, and an agent must not be handed a mount that is off.
        assertion = harness.hooks.mcpfsTools.command == "";
        message = "With mcpfs off the shared mcpfs SessionStart command must stay empty so no agent splices in a hook for a mount that does not exist.";
      }
      {
        assertion = lib.hasInfix "MCP tools behind mcp-compressor" agentsMdText;
        message = "With mcpfs off agentsMd must keep the mcp-compressor fragment, because the hub tools arrive as an MCP server again.";
      }
      {
        assertion = !lib.hasInfix "MCP tools as files (mcpfs)" agentsMdText;
        message = "With mcpfs off agentsMd must not teach the mount tree, because nothing is mounted.";
      }
    ];
  };
}
