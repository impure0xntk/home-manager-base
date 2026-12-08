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
    let
      extraText = lib.filter (text: text != "") (
        builtins.attrValues cfg.harness.agentsMdExtraText
      );
    in
    (builtins.readFile ./AGENTS.md)
    + (lib.optionalString (extraText != [ ]) ("\n" + lib.concatStringsSep "\n" extraText))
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

      # Sibling modules (`harness/tools/*`, `harness/memory`, `mcp/hub.nix`)
      # contribute named prompt fragments for a tool surface the default
      # agentsMd cannot describe on its own, each with `mkDefault` so a
      # machine config can override or drop one fragment by name
      # (`agentsMdExtraText.rtk = "";` drops the RTK fragment). Fragments are
      # concatenated in name order. Declared as a separate option rather
      # than folding into `agentsMd.text` because a machine config that sets
      # `agentsMd` wholesale would otherwise silently drop every fragment.
      agentsMdExtraText = mkOption {
        type = attrsOf str;
        default = { };
        description = "Named prompt fragments appended to the default agentsMd, in name order.";
      };
    };

  config = lib.mkIf cfg.harness.enable {
    xdg.configFile = lib.mkMerge [
      (lib.mapAttrs' (name: prompt: {
        name = "ai/prompts/${name}";
        value = {
          source = if prompt.source != null then prompt.source else pkgs.writeText "${name}" prompt.text;
        };
      }) cfg.harness.prompts)
      (lib.optionalAttrs (cfg.harness.agentsMd.source != null || cfg.harness.agentsMd.text != "") {
        "ai/AGENTS.md" = {
          source = if cfg.harness.agentsMd.source != null then cfg.harness.agentsMd.source else pkgs.writeText "AGENTS.md" cfg.harness.agentsMd.text;
        };
      })
    ];
  };
}
