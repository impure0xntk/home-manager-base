{
  pkgs,
  lib,
  system,
  self,
  home-manager,
}:

# Minimal VM integration test: the lean module set used when first
# wiring up home-manager-base, kept as the smallest-configuration
# baseline. The other checks (tests/flake/*.nix) only build a
# home-manager activationPackage; this one boots a NixOS node with the
# home-manager NixOS module and lets Home Manager activation actually run
# against a real user account, which is how nixos-reactor consumes
# myHomeModules (see home/default.nix in the parent repo: useGlobalPkgs,
# overlays passed on the NixOS side). Module set is deliberately lean
# (shell language + native-linux platform, as in tests/flake/nixos.nix):
# the full ai/* set is already covered at build time by that check, and
# enabling it here would pull agent package builds into every VM run.
# Real-machine coverage lives in tests/vm/development.nix.
# https://wiki.nixos.org/wiki/NixOS_VM_tests
let
  # runNixOSTest instantiates pkgs from the test driver's own nixpkgs and
  # marks nixpkgs.config/overlays readOnly inside the node, so setting
  # them in the node module fails. Applying the overlays on the driver
  # pkgs (pkgs.extend, same pattern as nixos-base's pkgsWith* tests) is
  # what makes pkgs.unstable.* / pkgs.my.* resolve inside the node.
  pkgsWithOverlays = builtins.foldl' (accPkgs: ov: accPkgs.extend ov) pkgs self.nixosModules.${system}.nixpkgs.overlays;
in
pkgsWithOverlays.testers.runNixOSTest {
  name = "home-manager-base-minimal";

  # nix-lib lib carries lib.my.* helpers the modules call; same wiring
  # as nixos-base's VM tests (node.specialArgs).
  node.specialArgs = { inherit lib; };

  nodes.machine = { ... }: {
    imports = [ home-manager.nixosModules.home-manager ];

    users.users.mx = {
      isNormalUser = true;
      extraGroups = [ "wheel" ];
    };

    home-manager = {
      useGlobalPkgs = true;
      useUserPackages = true;
      backupFileExtension = "hm-backup";
      users.mx = {
        imports = [
          self.nixosModules.${system}.myHomeModules
          self.nixosModules.${system}.myHomePlatform.native-linux
        ];

        home = {
          username = "mx";
          homeDirectory = "/home/mx";
          stateVersion = "25.05";
        };

        my.home = {
          networks.hostname = "localhost";
          languages.shell.enable = true;
        };
      };
    };

    virtualisation.memorySize = 2048;
    system.stateVersion = "25.05";
  };

  testScript = ''
    machine.start()
    machine.wait_for_unit("multi-user.target")

    # Home Manager activation ran for mx at boot: its oneshot unit exists
    # and the generated shell configs landed in the home directory.
    machine.wait_until_succeeds("test -f /home/mx/.config/fish/config.fish")
    machine.succeed("systemctl list-unit-files --no-legend | grep -q home-manager-mx")
    machine.wait_until_succeeds("test -f /home/mx/.bashrc")

    # modules/shell: bash aliases and fish config (shellAbbrs inherit them).
    # Home Manager renders each alias as `alias -- <name>=<value>`.
    machine.succeed("grep -q 'alias -- ll=' /home/mx/.bashrc")
    machine.succeed("grep -q 'abbr --add -- ll' /home/mx/.config/fish/config.fish")

    # platform/native-linux: bash alias contributed by the platform module.
    machine.succeed("grep -q 'alias -- open=xdg-open' /home/mx/.bashrc")

    # modules/shell home packages landed in the per-user profile, and the
    # user shell can actually execute them after activation. With
    # useUserPackages the profile lives at ~/.nix-profile; its bin/ is a
    # symlink into the activated generation's home-path.
    machine.succeed("test -L /home/mx/.nix-profile")
    machine.succeed("su - mx -c \"fish --version\"")
    # babelfish has no --version flag; it transpiles fish stdin to bash.
    machine.succeed("su - mx -c \"echo 'echo hi' | babelfish\"")
  '';
}
