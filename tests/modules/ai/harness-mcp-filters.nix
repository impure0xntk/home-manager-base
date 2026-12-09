# The filters are a property of the declaration, not of the transport, so
# this test reads the compressor vector from `mcp.args` instead of from the
# `mcpServers` entry: the combined check enables mcpfs, which drops that entry
# because the same backends become mounts, and `mcp.args` is the projection
# that survives both.
{ config, lib, ... }:

let
  compressedArgs = config.my.home.ai.harness.mcp.args;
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
          builtins.elem "--exclude-tools" compressedArgs
          && builtins.elem "graph_query,graph_stats" compressedArgs;
        message = "Excluded backend tool names must be deduplicated, sorted and merged into one --exclude-tools flag.";
      }
    ];
  };
}
