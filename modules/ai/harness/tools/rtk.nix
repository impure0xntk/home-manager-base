# rtk: output condensing tool for coding agents.
#
# Declared here as a `mkDefault` contribution to `codingAgentTools`, so a machine
# config can remove it (`codingAgentTools = lib.attrWithout [ "rtk" ] ...`) or
# override its package, and drop its prompt via `agentsMdExtraText = { rtk = ""; ... }`
{ config, lib, pkgs, ... }:
let
  cfg = config.my.home.ai.harness;
in
{
  config = lib.mkIf cfg.enable {
    my.home.ai.harness.codingAgentTools = lib.mkDefault {
      rtk = {
        package = pkgs.rtk;
      };
    };
    my.home.ai.harness.agentsMdExtraText.rtk = lib.mkDefault (builtins.readFile ./RTK.md);
  };
}
