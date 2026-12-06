{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.my.home.ai;
  defaultPrompts = { };
  defaultAgentsMd = pkgs.writeText "AGENTS.md" (
    (builtins.readFile ./AGENTS.md)
    + lib.concatStringsSep "\n" cfg.harness.agentsMdExtraText
    + (lib.optionalString (cfg.harness.codingAgentTools != { }) ''
      ## Coding Agent Tools

      The following tools are available as standalone commands and to coding agents.

      ${lib.concatStringsSep "\n\n" (
        lib.mapAttrsToList (
          name: tool:
          lib.optionalString (tool.prompt != null) ''
            ${tool.prompt}
          ''
        ) cfg.harness.codingAgentTools
      )}
    '')
  );
in
{
  options.my.home.ai.harness =
    with lib;
    with lib.types;
    {
      prompts = mkOption {
        description = "Prompt files to install into the prompts directory.";
        type = attrsOf (submodule {
          options = {
            text = mkOption {
              type = str;
              default = "";
              description = "The prompt content as text.";
            };
            source = mkOption {
              type = nullOr path;
              default = null;
              description = "Path to a file containing the prompt content.";
            };
          };
        });
        default = defaultPrompts;
      };

      agentsMd = mkOption {
        description = "AGENTS.md file to install.";
        type = submodule {
          options = {
            text = mkOption {
              type = str;
              default = "";
              description = "The AGENTS.md content as text.";
            };
            source = mkOption {
              type = nullOr path;
              default = null;
              description = "Path to a file containing the AGENTS.md content.";
            };
          };
        };
        default = {
          source = defaultAgentsMd;
        };
      };

      # Sibling modules (currently `mcp/hub.nix`) contribute prompt fragments
      # for a tool surface the default agentsMd cannot describe on its own,
      # e.g. "call get_tool_schema first" for a surface reached only through
      # `mcp-compressor`. Declared as a separate option rather than folding
      # into `agentsMd.text` because a machine config that sets `agentsMd`
      # wholesale would otherwise silently drop the fragment. `listOf str` so
      # several modules can each contribute one fragment and have the module
      # system concatenate the lists instead of raising a conflicting
      # definition error a `str` option would hit.
      agentsMdExtraText = mkOption {
        type = listOf str;
        default = [ ];
        description = "Extra prompt fragments appended after the base AGENTS.md in the default agentsMd.";
      };
    };

  config = lib.mkIf cfg.harness.enable {
    xdg.configFile = lib.mkMerge [
      (lib.mapAttrs' (name: prompt: {
        name = "ai/prompts/${name}";
        value = {
          source = prompt.source or (pkgs.writeText "${name}" prompt.text);
        };
      }) cfg.harness.prompts)
      (lib.optionalAttrs (cfg.harness.agentsMd.source != null || cfg.harness.agentsMd.text != "") {
        "ai/AGENTS.md" = {
          source = cfg.harness.agentsMd.source or (pkgs.writeText "AGENTS.md" cfg.harness.agentsMd.text);
        };
      })
    ];
  };
}
