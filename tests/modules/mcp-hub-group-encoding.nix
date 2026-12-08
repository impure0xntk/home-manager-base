# mcp-remote-group-* must percent-encode the group name into the hub URL path.
#
# Regression: the bridge interpolated the raw name (`${1:-input group}`), so
# the default group put a literal space in the URL. mcp-compressor then saw
# two backend arguments (".../groups/input" + "group/mcp") and failed every
# launch (including mcpfs mounts, which spawn the bridge with no argument)
# with "streamable HTTP backend URLs do not accept command arguments".
# The default is also "global", not the space-bearing name: the hub has no
# "input group" tool group (404), so a space-free default is required for
# argument-less launches (mcpfs mounts) to work at all.
{
  config,
  pkgs,
  lib,
  ...
}:

let
  # Do not read the built store scripts: their output paths do not exist
  # during pure evaluation of the test, so `readFile` on them fails before
  # the assertions run. Instead assert on the derivation attributes that
  # are visible without building (name) and on the helper's exported
  # default group, then pin the encoding fragments in the source text of
  # `scripts.nix` itself, which is already on disk.
  scripts = import (./. + "/../../modules/mcp/scripts.nix") { inherit pkgs lib; };
  server = lib.head config.my.home.mcp.hub.client.servers;
  bridgePkg = scripts.mcpRemoteGroupScript server;
  mountPkg = scripts.mcpfsMountScript server;
  scriptsText = builtins.readFile (./. + "/../../modules/mcp/scripts.nix");
in
{
  config = {
    my.home.mcp.hub.client = {
      enable = true;
      servers = [
        {
          name = "primary";
          host = "127.0.0.1";
          port = 16616;
        }
      ];
    };
    assertions = [
      {
        # The helper derivations exist with the expected per-server names;
        # their output paths are not read (they do not exist in pure eval).
        assertion =
          bridgePkg.name == "mcp-remote-group-${server.name}"
          && mountPkg.name == "mcpfs-mount-${server.name}";
        message = "the shared helpers must build one bridge and one mount script per hub server, named after the server.";
      }
      {
        # The encoding fragments live in scripts.nix source: percent-encode
        # before interpolating into the hub URL, defaulting to "global".
        assertion =
          lib.hasInfix "sed" scriptsText
          && lib.hasInfix "%20" scriptsText
          && lib.hasInfix "groups/$encoded/mcp" scriptsText
          && lib.hasInfix "group=\"" scriptsText
          && scripts.defaultGroup == "global";
        message = "mcp-remote-group bridge must percent-encode the group name (space -> %20), interpolate the encoded value, and default to the existing \"global\" group.";
      }
      {
        assertion = lib.hasInfix "MCPFS_GROUP" scriptsText && scripts.defaultGroup == "global";
        message = "mcpfs-mount must default MCPFS_GROUP to \"global\" like the bridge.";
      }
    ];
  };
}
