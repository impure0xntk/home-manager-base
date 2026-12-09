# Second home-manager evaluation for the reverse of tests/modules/mcp/mcpfs.nix.
#
# The combined evaluation turns mcpfs on, and the same module cannot be toggled
# per module inside one evaluation: `mkForce false` in a test module would
# either lose to or beat the other module's setting depending on priority, and
# would silently change what every other test observes. So the "mcpfs off"
# transport gets its own evaluation, identical except for that switch, and
# tests/modules/mcp/mcpfs-off.nix asserts everything that has to come back.
{
  pkgs,
  lib,
  system,
  self,
  home-manager,
}:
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

      my.home.languages.shell.enable = true;
    }
    (import ./../modules/mcp/mcpfs-off.nix)
  ];
}).activationPackage
