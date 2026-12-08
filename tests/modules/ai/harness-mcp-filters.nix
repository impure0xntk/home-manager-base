{ config, lib, ... }:

let
  compressedArgs = config.my.home.ai.harness.mcpServers.${config.my.home.ai.harness.mcp.name}.args;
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
