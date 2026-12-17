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
  # Shared lifecycle notification commands (notify.nix): empty strings when
  # notifications or the event are off, so the plugin below splices them in
  # with lib.optionals and declares no empty hook group.
  notifyCommands = config.my.home.ai.harness.notify.commands;
  notifyComplete = notifyCommands.complete;
  notifyApproval = notifyCommands.approval;
  notifySessionEnd = notifyCommands.sessionEnd;
in
{
  options.my.home.ai.harness =
    with lib;
    with lib.types;
    {
      enable = mkEnableOption "Enable Nix-native AI skill/prompt distribution (replaces openskills)";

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
                    {
                      type = "command";
                      command = lib.getExe config.my.home.ai.harness.hooks.diffLintCheckPostToolUse.package;
                      timeout = 180;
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
              Stop =
                lib.optionals (notifyComplete != "") [
                  {
                    hooks = [
                      {
                        type = "command";
                        command = notifyComplete;
                        timeout = 10;
                      }
                    ];
                  }
                ];
              Notification =
                lib.optionals (notifyApproval != "") [
                  {
                    matcher = "permission_prompt";
                    hooks = [
                      {
                        type = "command";
                        command = notifyApproval;
                        timeout = 10;
                      }
                    ];
                  }
                ];
              PermissionRequest =
                lib.optionals (notifyApproval != "") [
                  {
                    hooks = [
                      {
                        type = "command";
                        command = notifyApproval;
                        timeout = 10;
                      }
                    ];
                  }
                ];
              SessionEnd =
                lib.optionals (notifySessionEnd != "") [
                  {
                    hooks = [
                      {
                        type = "command";
                        command = notifySessionEnd;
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
