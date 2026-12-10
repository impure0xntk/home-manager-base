# The filters are a property of the declaration, not of the transport.
# With mcpfs on (the combined check) the backends are mounts, and the
# mount wrapper carries the filter env: this test reads the rendered
# core-ctx mount wrapper instead of a compressor argument vector.
{ config, lib, ... }:

let
  read = path: builtins.unsafeDiscardStringContext (builtins.readFile path);
  ctxMount = config.my.home.ai.harness.mcp.coreMounts.core-ctx.script or null;
  wrapperText = if ctxMount == null then "" else read "${ctxMount}/bin/mcpfs-mount-core-ctx";
in
{
  config = {
    my.home.ai.harness = {
      enable = true;
      memory.enable = true;
      # Drive the filter through the memory module's own knob: it folds
      # `memory.mcp.excludeTools` into the ctx backend's exclude list, so
      # setting it here keeps the rtk/codegraph/ctx contributions (each a
      # whole-set mkDefault on `codingAgentTools`) intact instead of
      # shadowing the ctx leaf and dropping its command.
      memory.mcp.excludeTools = [
        "graph_stats"
        "graph_query"
        "graph_stats"
      ];
    };

    assertions = [
      {
        assertion =
          ctxMount != null && lib.hasInfix "MCP_FILTER_EXCLUDE=graph_query,graph_stats" wrapperText;
        message = "Excluded ctx tool names must be deduplicated, sorted and carried into the mount wrapper filter env.";
      }
    ];
  };
}
