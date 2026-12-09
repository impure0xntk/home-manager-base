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
# Every declared backend is multiplexed behind a single `mcp-compressor`
# process through its `--multi-server` flag, so agents register one MCP server
# instead of one per tool. With more than one backend, `mcp-compressor` prefixes
# its wrapper tools with the backend name (`codegraph_invoke_tool`,
# `zg_get_tool_schema`, ...), hence the backend name is the tool name. Per tool
# env rides inside its own `--multi-server` value, never on the compressor.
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
  # below stays empty and no agent registers the multiplexed compressor
  # entry. This module is the publisher: it hands each enabled backend
  # to the generic mount method (modules/mcp/mcpfs-mount.nix) under
  # `core-<tool>/` via `coreMounts`. Toggling mcpfs off restores the
  # registration and drops the mounts.
  mcpfsEnabled = config.my.home.mcp.hub.client.enable && config.my.home.mcp.mcpfs.enable;

  # Tools without an MCP surface (rtk) declare `mcpServer = null`.
  toolMcpServers = lib.filterAttrs (_: mcp: mcp != null) (
    lib.mapAttrs (_: tool: tool.mcpServer) harness.codingAgentTools
  );
  enabledMcpServers = lib.filterAttrs (_: mcp: mcp.enabled) toolMcpServers;

  # `--multi-server "name=command [args...]"`, one flag per backend. The value is
  # re-split into words by the backend argument parser, so a command, its
  # arguments and the env declarations must not contain whitespace.
  # `mcp-compressor` has no per backend env flag, so the tool env leads the
  # backend command and reaches the backend as its own arguments:
  # `<name>=<env> KEY=VALUE ... <command> [args...]`. Putting env on the backend
  # rather than on the compressor keeps two tools declaring the same key with
  # different values independent instead of a global merge conflict.
  multiServerArgs = lib.concatMap (
    name:
    let
      mcp = toolMcpServers.${name};
      envAssignments = lib.mapAttrsToList (key: value: "${key}=${value}") mcp.env;
      spec = lib.concatStringsSep " " (
        lib.flatten [
          (lib.getExe' pkgs.coreutils "env")
          envAssignments
          mcp.command
          mcp.args
        ]
      );
    in
    lib.optionals mcp.enabled [
      "--multi-server"
      "${name}=${spec}"
    ]
  ) (lib.attrNames toolMcpServers);

  # A single `invoke_tool` call pays for the compressor plus its backend, so the
  # shared entry inherits the largest declared per-tool timeout.
  # `mcp-compressor` has no per backend filter flag: `--include-tools` and
  # `--exclude-tools` are process wide, so every backend contributes to a
  # single deduplicated pair of flags. Names are matched literally, therefore
  # two backends exposing the same tool name cannot be filtered apart.
  toolFilterArgs =
    flag: optionName:
    let
      names = lib.unique (
        lib.sort builtins.lessThan (lib.concatMap (mcp: mcp.${optionName}) (lib.attrValues toolMcpServers))
      );
    in
    lib.optionals (names != [ ]) [
      flag
      (lib.concatStringsSep "," names)
    ];

  includeToolArgs = toolFilterArgs "--include-tools" "includeTools";
  excludeToolArgs = toolFilterArgs "--exclude-tools" "excludeTools";

  timeout = lib.foldl' (acc: mcp: lib.max acc mcp.timeout) 0 (lib.attrValues enabledMcpServers);

  # Mount wrapper builder for plain stdio servers, from the generic
  # mcpfs mount method. The mount root is read from the readOnly option
  # in modules/mcp/mcpfs.nix so the wrapper's default mountpoint cannot
  # drift from the service, prompt and sandbox paths.
  mountScriptHelper = import ../../mcp/mount-script.nix {
    inherit pkgs lib;
    mountRoot = config.my.home.mcp.mcpfs.mountRoot;
  };

  # Published core mounts (`core-<tool>` -> wrapper), only while mcpfs is
  # on. The include/exclude filters are compressor-side only and have no
  # mcpfs equivalent, so a mount exposes every tool the backend itself
  # exposes -- exactly the surface the stdio server would have had
  # without the compressor in front of it.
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

  # Compressor argument vector. It stays defined even when mcpfs drops the
  # registration below: the filters are a property of the declarations, so a
  # config that turns mcpfs on only changes the transport, not what the
  # per-backend filters merge into.
  compressedArgs = [
    "--compression"
    cfg.compression
    "--toonify"
  ]
  ++ multiServerArgs
  ++ includeToolArgs
  ++ excludeToolArgs;
in
{
  options.my.home.ai.harness.mcp = {
    name = lib.mkOption {
      type = lib.types.str;
      default = "compressed-tools";
      description = ''
        Name agents register the multiplexed MCP server under
        (`mcp_servers.<name>` in codex, `extensions.<name>` in goose).
      '';
    };
    # `max` only drops a name-level listing (`<tool>name</tool>`) and adds a
    # `list_tools` tool, so the agent has to spend a round trip on `list_tools`
    # before it even knows the argument names. `high` puts them in the
    # `get_tool_schema` description itself, so the first call is already an
    # `invoke_tool`. Measured per backend: `max` is 3 frontend tools and
    # 1031 B of `tools/list`; `high` is 2 frontend tools and 1182 B, i.e.
    # about 37 tokens more resident per backend in exchange for removing the
    # discovery round trip.
    compression = lib.mkOption {
      type = lib.types.enum [
        "low"
        "medium"
        "high"
        "max"
      ];
      default = "high";
      description = "mcp-compressor compression level used for the multiplexed server.";
    };
    args = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      readOnly = true;
      default = compressedArgs;
      description = ''
        Argument vector the multiplexed `mcp-compressor` server would be run
        with, including the process wide `--include-tools` /
        `--exclude-tools` pair merged from every backend. Readable even when
        `mcpServers` is empty because mcpfs owns those backends as mounts;
        mcpfs itself has no filter flags, so this is where the declared
        filters stay observable.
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
    default = lib.optionalAttrs (enabledMcpServers != { } && !mcpfsEnabled) {
      ${cfg.name} = {
        command = lib.getExe pkgs.my.mcp-compressor;
        args = compressedArgs;
        inherit timeout;
      };
    };
    description = ''
      MCP servers declared in `codingAgentTools`, multiplexed into the single
      `mcp-compressor` server named by `harness.mcp.name`. Tools without
      `mcpServer` and tools with `enabled = false` are omitted. When
      `my.home.mcp.mcpfs.enable` is on the entry is omitted entirely: the
      same backends are exposed as files under the mcpfs mount root
      instead of as an MCP server, and `harness.mcp.args` still carries the
      argument vector they would have had. The
      `mcpServer.includeTools` and `mcpServer.excludeTools` of every backend
      are merged into the single process wide `--include-tools` and
      `--exclude-tools` pair that `mcp-compressor` accepts.
    '';
  };

  config = lib.mkIf mcpfsEnabled {
    # Feed every enabled core backend into mcpfs (see `coreMounts`).
    my.home.mcp.mcpfs.mounts = coreMounts;
  };
}
