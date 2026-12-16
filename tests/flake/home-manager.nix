{
  pkgs,
  lib,
  system,
  self,
  home-manager,
}@args:
(home-manager.lib.homeManagerConfiguration {
  inherit pkgs lib;
  modules = [
    self.homeManagerModules.${system}.myHomeModules
    self.homeManagerModules.${system}.myHomePlatform.native-linux
    {
      home.stateVersion = "25.05";
      home.username = "nixos";
      home.homeDirectory = "/home/nixos";

      my.home.networks.hostname = "nixos";

      # my.home.ai.enable = true;
      # my.home.languages.java.enable = true; # zulu: x86_64-linux only
      my.home.languages.shell.enable = true;
    }
    (import ./../modules/test-option.nix)
    (import ./../modules/test-option-check.nix)
    (import ./../modules/cloud/oci.nix)
    (import ./../modules/ai/harness-skills.nix)
    (import ./../modules/ai/harness-skills-link.nix)
    (import ./../modules/ai/harness-plugins.nix)
    (import ./../modules/ai/retrieval-redirect.nix)
    (import ./../modules/ai/fence-audit.nix)
    (import ./../modules/ai/jcode.nix)
    (import ./../modules/ai/main-agent.nix)
    (import ./../modules/ai/harness-mcp-filters.nix)
    (import ./../modules/ai/harness-mcp-hub-prompt.nix)
    (import ./../modules/mcp-hub-group-encoding.nix)
    (import ./../modules/mcp/mcpfs.nix)
    (import ./../modules/mcp/super-assistant-proxy.nix)
    (import ./../modules/ai/harness-agentsmd-extra.nix)
    (import ./../modules/ai/harness-rtk-filters.nix)
    (import ./../modules/ai/harness-sandbox.nix)
    (import ./../modules/ai/jetbrains-central.nix)
    (import ./../modules/ai/junie.nix)
    (import ./../modules/ai/fx.nix)
    (import ./../modules/ai/tooling-check.nix)
    (import ./../modules/ai/copilot-cli.nix)
    # zerostack tests are excluded from flake check: building zerostack in
    # this sandbox fails on aws-lc-sys setup, unrelated to the module
    # assertions below (see tests/modules/ai/zerostack.nix, re-enable when
    # the upstream build works here again).
    # (import ./../modules/ai/zerostack.nix)
    (import ./../modules/ide/jetbrains-remote.nix)
    # (import ./../modules/languages/java.nix args)
  ];
}).activationPackage
