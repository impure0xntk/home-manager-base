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
{ config, pkgs, lib, ... }:
let
  # The bridge scripts are installed as home packages; read the built store
  # path's source to assert the encoding is present (running it would need a
  # live hub).
  bridge = lib.findFirst
    (pkg: lib.hasPrefix "mcp-remote-group-" (pkg.pname or ""))
    null
    config.home.packages;
  mount = lib.findFirst
    (pkg: lib.hasPrefix "mcpfs-mount-" (pkg.pname or ""))
    null
    config.home.packages;
  bridgeText = if bridge == null then "" else builtins.readFile "${bridge}/bin/mcp-remote-group-primary";
  mountText = if mount == null then "" else builtins.readFile "${mount}/bin/mcpfs-mount-primary";
in
{
  config = {
    my.home.mcp.hub.client = {
      enable = true;
      servers = [
        {
          name = "primary";
          host = "10.0.0.1";
          port = 16616;
        }
      ];
    };
    assertions = [
      {
        assertion = bridge != null;
        message = "mcp-remote-group-* bridge must be installed when the hub client is enabled.";
      }
      {
        # builtins.readFile on the store script: it must encode before use
        # and default to a group that exists on the hub.
        assertion = bridge != null
          && lib.hasInfix "sed" bridgeText
          && lib.hasInfix "%20" bridgeText
          && lib.hasInfix "groups/$encoded/mcp" bridgeText
          && lib.hasInfix "group=\"$" bridgeText
          && lib.hasInfix "global" bridgeText;
        message = "mcp-remote-group bridge must percent-encode the group name (space -> %20), interpolate the encoded value, and default to the existing \"global\" group.";
      }
      {
        assertion = mount != null && lib.hasInfix "MCPFS_GROUP" mountText && lib.hasInfix "global" mountText;
        message = "mcpfs-mount must default MCPFS_GROUP to \"global\" like the bridge.";
      }
    ];
  };
}
