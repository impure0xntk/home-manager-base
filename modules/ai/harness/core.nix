{
  config,
  pkgs,
  lib,
  ...
}:
let
  # Shared SessionStart command for the mcpfs tool list, used by the
  # plugin (codex/goose) and by the agents that wire hooks themselves.
  # Empty when the hub or the mcpfs service is off, so every consumer
  # can splice it in with lib.optionals without re-deriving the mount
  # root or server list -- mcpfs.nix owns both.
  mcpfsCommand = config.my.home.ai.harness.hooks.mcpfsTools.command;
  mcpfsEnabled = mcpfsCommand != "";
  dtreeCommand = lib.getExe config.my.home.ai.harness.hooks.dtree.package;
in
{
  options.my.home.ai.harness =
    with lib;
    with lib.types;
    {
      enable = mkEnableOption "Enable Nix-native AI skill/prompt distribution (replaces openskills)";

      skillsDir = mkOption {
        type = path;
        default = "${config.xdg.configHome}/ai/skills";
        readOnly = true;
        description = "Target directory for installed skill symlinks / clones";
      };

      promptsDir = mkOption {
        type = path;
        default = "${config.xdg.configHome}/ai/prompts";
        readOnly = true;
        description = "Target directory for installed prompt files";
      };

      pluginDir = mkOption {
        type = path;
        default = "${config.home.homeDirectory}/.agents/plugins";
        readOnly = true;
        description = "Target directory for installed plugin files";
      };

      pluginPackages = mkOption {
        type = attrsOf package;
        default = { };
        description = "Packages to install as plugins for the harness";
      };
    };
  config = lib.mkIf config.my.home.ai.harness.enable {
    my.home.ai.harness = {
      mcp.name = "harness-tools-core";
      plugins = {
        "nixos-reactor-harness-for-all-agents" = {
          "plugin.json" = {
            # No "$schema": codex loads plugin hooks only for legacy-format
            # manifests (loader.rs skips hooks when the manifest declares
            # the agent-plugins schema).
            name = "nixos-reactor-harness-for-all-agents";
            version = "1.0.0";
            description = "NixOS Reactor Harness Plugin for all agents.";
          };
          "hooks/hooks.json" = {
            hooks = {
              SessionStart =
                (lib.optionals (builtins.hasAttr "codegraph" config.my.home.ai.harness.codingAgentTools) [
                  {
                    hooks = [
                      {
                        type = "command";
                        command = "${config.my.home.ai.harness.hooks.refreshIndex.package}/bin/refresh-index .codegraph ${config.my.home.ai.harness.codingAgentTools.codegraph.package}/bin/codegraph sync --quiet";
                        timeout = 30;
                      }
                    ];
                  }
                ])
                ++ lib.optionals mcpfsEnabled [
                  {
                    hooks = [
                      {
                        type = "command";
                        command = mcpfsCommand;
                        timeout = config.my.home.mcp.mcpfs.waitSeconds + 30;
                      }
                    ];
                  }
                ]
                ++ [
                  {
                    hooks = [
                      {
                        type = "command";
                        command = dtreeCommand;
                        timeout = 10;
                      }
                    ];
                  }
                ];
              UserPromptSubmit =
                lib.optionals (builtins.hasAttr "codegraph" config.my.home.ai.harness.codingAgentTools)
                  [
                    {
                      hooks = [
                        {
                          type = "command";
                          command = "${config.my.home.ai.harness.hooks.translatePrompt.package}/bin/translate-prompt | ${config.my.home.ai.harness.codingAgentTools.codegraph.package}/bin/codegraph prompt-hook || true";
                          timeout = 30;
                        }
                      ];
                    }
                  ];
              PostToolUse = [
                {
                  hooks = [
                    {
                      type = "command";
                      command = lib.getExe config.my.home.ai.harness.hooks.toolingCheck.package;
                      timeout = 60;
                    }
                  ];
                }
              ];
              AfterFileEdit = [
                {
                  matcher = "\\.(nix|py|sh|bash|inc|java|md|markdown|sql|json|toml|yaml|yml|xml)$";
                  hooks = [
                    {
                      type = "command";
                      command = lib.getExe config.my.home.ai.harness.hooks.toolingCheck.package;
                      timeout = 60;
                    }
                  ];
                }
              ];
              Stop = [
                {
                  hooks = [
                    {
                      type = "command";
                      command = "${pkgs.libnotify}/bin/notify-send --category \"Agent\" --expire-time 10 \"Task completed.\"";
                      timeout = 10;
                    }
                  ];
                }
              ];
            };
          };
        };
      };
    };
  };
}
