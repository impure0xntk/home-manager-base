# Agent agnostic MCP server registry.
#
# `my.home.ai.harness.codingAgentTools.<tool>.mcpServer` stays the single
# source of truth. This module only projects those declarations into
# `mcpServers`, so every agent module can translate the same registry into its
# own configuration format without knowing about other agents:
#
# - codex: `[mcp_servers.<name>]` tables in ~/.codex/config.toml
# - goose: `extensions.<name>` `type: stdio` in ~/.config/goose/config.yaml
#
# Each enabled backend is registered as its own stdio MCP server with its
# real tool names and input schemas: compression hid the schemas behind a
# `get_tool_schema` round trip and degraded call accuracy, so the
# compressor frontend is gone. Registering per backend also keeps the
# filters honest: `includeTools` / `excludeTools` now have a mount-side
# home in `mount-script.nix` instead of compressing away.
{
  config,
  pkgs,
  lib,
  ...
}:

let
  harness = config.my.home.ai.harness;
  cfg = harness.mcp;

  # With mcpfs on, the same stdio backends are mounted as files under the
  # mcpfs root instead of registered as MCP servers, so the projection
  # below stays empty. This module is the publisher: it hands each enabled
  # backend to the generic mount method (modules/mcp/mcpfs-mount.nix) under
  # `core-<tool>/` via `coreMounts`. Toggling mcpfs off restores the
  # registration and drops the mounts.
  mcpfsEnabled = config.my.home.mcp.hub.client.enable && config.my.home.mcp.mcpfs.enable;

  # Tools without an MCP surface (rtk) declare `mcpServer = null`.
  toolMcpServers = lib.filterAttrs (_: mcp: mcp != null) (
    lib.mapAttrs (_: tool: tool.mcpServer) harness.codingAgentTools
  );
  enabledMcpServers = lib.filterAttrs (_: mcp: mcp.enabled) toolMcpServers;

  # Mount wrapper builder for plain stdio servers, from the generic
  # mcpfs mount method. The mount root is read from the readOnly option
  # in modules/mcp/mcpfs.nix so the wrapper's default mountpoint cannot
  # drift from the service, prompt and sandbox paths.
  mountScriptHelper = import ../../mcp/mount-script.nix {
    inherit pkgs lib;
    mountRoot = config.my.home.mcp.mcpfs.mountRoot;
  };

  # Published core mounts (`core-<tool>` -> wrapper), only while mcpfs is
  # on. Include/exclude filters are applied by the mount wrapper itself
  # (see mount-script.nix), so a mount exposes the same filtered surface
  # the stdio server exposes without the compressor in front of it.
  coreMounts =
    if mcpfsEnabled then
      lib.mapAttrs' (
        tool: mcp:
        lib.nameValuePair "core-${tool}" {
          script = mountScriptHelper.stdioMountScript {
            name = "core-${tool}";
            inherit mcp;
          };
        }
      ) enabledMcpServers
    else
      { };

  # Per-backend registration: one entry per enabled backend, keyed by the
  # backend (tool) name, inheriting that backend's own command, args, env
  # and timeout. There is no shared entry any more, so no backend needs a
  # name prefix and no timeout is inherited from a sibling.
  registeredServers = lib.mapAttrs (_name: mcp: {
    inherit (mcp)
      command
      args
      env
      timeout
      ;
  }) enabledMcpServers;
in
{
  options.my.home.ai.harness.mcp = {
    name = lib.mkOption {
      type = lib.types.str;
      default = "compressed-tools";
      description = ''
        Compatibility name kept for existing references. Nothing registers
        under it any more: backends are registered under their own
        `codingAgentTools` names.
      '';
    };
    args = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      readOnly = true;
      default = [ ];
      description = ''
        Compatibility option kept for existing references. The multiplexed
        compressor argument vector no longer exists: each backend is
        registered with its own command and args, and mcpfs mounts apply
        the declared include/exclude filters in the wrapper.
      '';
    };
    coreMounts = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.submodule {
          options = {
            script = lib.mkOption {
              type = lib.types.package;
              description = "Foreground mcpfs mount wrapper for this core backend.";
            };
          };
        }
      );
      readOnly = true;
      default = coreMounts;
      description = ''
        Enabled `codingAgentTools` backends published to mcpfs while
        `my.home.mcp.mcpfs.enable` is on, keyed by mount directory name
        (`core-<tool>`). This module is the publisher: the generic
        mount method in `modules/mcp/mcpfs-mount.nix` turns each entry
        into a resident `mcpfs-mount-core-<tool>` user service. Empty
        while mcpfs is off, when the backends are registered as MCP
        servers instead (see `mcpServers`).
      '';
    };
  };

  options.my.home.ai.harness.mcpServers = lib.mkOption {
    type = lib.types.attrsOf (import ./mcp-server-type.nix { inherit lib; });
    readOnly = true;
    default = lib.optionalAttrs (!mcpfsEnabled) registeredServers;
    description = ''
      MCP servers declared in `codingAgentTools`, registered one per
      enabled backend under the backend name with its real tools and
      schemas. Tools without `mcpServer` and tools with
      `enabled = false` are omitted. When
      `my.home.mcp.mcpfs.enable` is on the entries are omitted entirely:
      the same backends are exposed as files under the mcpfs mount root
      instead of as MCP servers, with the declared
      `mcpServer.includeTools` / `excludeTools` applied by the mount
      wrapper.
    '';
  };

  config = lib.mkIf mcpfsEnabled {
    # Feed every enabled core backend into mcpfs (see `coreMounts`).
    my.home.mcp.mcpfs.mounts = coreMounts;
  };
}
