attrs@{config, pkgs, lib, ...}:
{
  imports = [ ./tooling.nix ] ++ (lib.my.listDirs {path = ./.; excludeDirPaths=[./tooling.nix];});
}
