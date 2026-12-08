# JetBrains remote development needs FHS-wrapped IDEs: since 2025-08-30 the
# IDEs only launch inside buildFHSEnv, and the module wraps each IDE twice
# (main program and remote-dev-server) and rewires the bin symlinks at it.
#
# What is observable without building the FHS envs:
#
# - enabling turns programs.jetbrains-remote on with one wrapped IDE per
#   requested IDE, each wrapped derivation keeping the unwrapped package in
#   its passthru.
# - the activation entry registers each IDE's remote-dev-server with the
#   gateway and links the dist under the cache dir with dashes flattened to
#   underscores, clearing stale _nix_store links first.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.my.home.ide.jetbrains-remote;
  ide = pkgs.jetbrains.idea;
  activationScript = config.home.activation.jetBrainsRemote.data;
in
{
  config = {
    my.home.ide.jetbrains-remote = {
      enable = true;
      ides = [ ide ];
    };

    assertions = [
      {
        assertion = cfg.enable && config.programs.jetbrains-remote.enable;
        message = "my.home.ide.jetbrains-remote.enable must turn programs.jetbrains-remote on.";
      }
      {
        assertion = builtins.length config.programs.jetbrains-remote.ides == builtins.length cfg.ides;
        message = "each requested IDE must produce exactly one FHS-wrapped IDE.";
      }
      {
        assertion = lib.head config.programs.jetbrains-remote.ides != ide;
        message = "each requested IDE must be replaced by its FHS-wrapped derivation.";
      }
      {
        assertion = lib.hasInfix "registerBackendLocationForGateway" activationScript;
        message = "activation must register the IDE remote-dev-server with the gateway.";
      }
      {
        assertion =
          let
            distName = lib.replaceStrings [ "-" ] [ "_" ] ide.pname;
          in
          lib.hasInfix distName activationScript && lib.hasInfix "_nix_store" activationScript;
        message = "activation must link the dist with dashes flattened and clear stale _nix_store links.";
      }
    ];
  };
}
