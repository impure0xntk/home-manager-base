{
  config,
  lib,
  pkgs,
  inputs ? { },
  ...
}@args:
let
  cfg = config.my.home.ai;

  useContinueDev = lib.any (p: p.isLocal) cfg.providers;

  # Search for a model by role across all providers
  # Returns: { provider, url, model, roles }
  searchModelByRole =
    role:
    let
      models = builtins.concatLists (
        builtins.map (
          provider:
          builtins.filter (m: builtins.elem role m.roles) (
            builtins.map (m_: {
              inherit (provider) url;
              inherit (m_) model roles;
              provider = provider.name;
            }) provider.models
          )
        ) cfg.providers
      );
    in
    if builtins.length models > 0 then builtins.head models else null;

  litellm-chatgpt-login = import ./litellm-provider-login.nix (args // { providerName = "chatgpt"; });
  litellm-github-copilot-login = import ./litellm-provider-login.nix (args // { providerName = "github_copilot"; });
in
{
  imports = [
    # Harness (Nix-native skill distribution, replaces skills.nix)
    ./harness

    # Sub-agent profiles (planner/worker/reviewer)
    ./subagents.nix

    # CLI agents module
    (import ./agents (args // { inherit searchModelByRole; }))

    ./orchestration

    # Model gateways that sit between agents and an upstream provider
    ./gateways
  ];

  options.my.home.ai =
    with lib;
    with lib.types;
    {
      enable = mkEnableOption "Enable AI features";
      providers = mkOption {
        description = "AI provider and model configuration";
        type = listOf (submodule {
          options = {
            name = mkOption {
              description = "Provider and model name";
              type = str;
            };
            url = mkOption {
              description = "Provider URL or model endpoint";
              type = str;
              example = "https://localhost:11434";
            };
            api-key-env = mkOption {
              description = "API Key environment variable name";
              type = nullOr str;
              example = "OPENAI_API_KEY";
              default = null;
            };
            isLocal = mkEnableOption "Whether the model is hosted locally (e.g., Ollama or Litellm proxy) or remotely. Local models may have different performance and capabilities.";
            # Off by default: the probe adds a startup request to each
            # provider, so it stays opt-in per provider rather than global.
            modelCatalog = mkOption {
              description = "Whether to query the provider's /v1/models endpoint at runtime and let any served model id be selected, instead of offering only the statically declared ones.";
              type = bool;
              default = false;
            };
            models = mkOption {
              description = "List of models with roles";
              type = listOf (submodule {
                options = {
                  model = mkOption {
                    description = "Model identifier";
                    type = str;
                    example = "gemma3:12b";
                  };
                  roles = mkOption {
                    description = "Roles for the AI model.";
                    type = listOf (enum [
                      "chat"
                      "edit"
                      "review"
                      "autocomplete"
                      "embed"
                      "rerank"
                    ]);
                  };
                };
              });
              example = [
                {
                  model = "gemma3:12b";
                  roles = [
                    "chat"
                    "edit"
                    "apply"
                  ];
                }
                {
                  model = "deepseek-coder-v2:16b";
                  roles = [ "autocomplete" ];
                }
              ];
            };
            example = {
              name = "ollama";
              url = "http://localhost:11434";
              isLocal = true;
              models = [
                rec {
                  model = "gemma3:12b";
                  roles = [
                    "chat"
                    "edit"
                    "apply"
                  ];
                }
                rec {
                  model = "deepseek-coder-v2:16b";
                  roles = [ "autocomplete" ];
                }
              ];
            };
          };
        });
      };
    };
  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.providers != [ ];
        message = "At least one provider must be specified";
      }
    ];

    programs.vscode.profiles.default = {
      extensions = (pkgs.nix4vscode.forVscode [
        "GitHub.copilot-chat"
        "ozzafar.debugmcpextension"
      ]) ++ lib.optionals useContinueDev (pkgs.nix4vscode.forVscode [
        "continue.continue"
      ]);
      userSettings =
        let
          debugmcpServerPort = 23001;
        in {
            # This section is to avoid infinite recursion of programs.vscode.userSettings.
            # If possible, edit settings into lib.my.flatten to ensure nix attrset.

            # Settings that cannot use flatten
            "github.copilot.enable" = {
              "*" = !useContinueDev;
              "plaintext" = false;
              "markdown" = false;
              "scminput" = false;
              # secret files
              "xml" = false;
              "json" = false;
              "yaml" = false;
              "toml" = false;
            };
        }
        // (lib.my.flatten "_flattenIgnore" {
          continue = lib.optionalAttrs useContinueDev {
            enableTabAutocomplete = true;
            telemetryEnabled = false;
          };
          debugmcp.serverPort = debugmcpServerPort;
          # The main agent is GitHub Copilot, but it uses only remote models for completions.
          # Thus, use Continue.dev for completion only, and use GitHub Copilot for others.
          github.copilot = {
            chat = {
              codesearch.enabled = true;
              localeOverride = lib.head (lib.splitString "-" config.my.home.ide.vscode.languages.chat);

              editor.temporalContext.enabled = true;
              edits.temporalContext.enabled = true;

              # prompts
              # Refer file to avoid redundant settings.
              # TODO: add ability to add prompts from another modules
              reviewSelection.instructions = [
                {
                  "file" = "${config.xdg.configHome}/github-copilot/instructions/Code Refactor.md";
                }
              ];
              commitMessageGeneration.instructions = [
                {
                  "file" = "${config.xdg.configHome}/github-copilot/instructions/Commit Message Generator.md";
                }
              ];
            };
          };
          chat = {
            agent.enabled = true;
            useAgentSkills = true;
            customAgentInSubagent.enabled = true;
            commandCenter.enabled = false; # disabled title bar icon
            agentHost.byokModels.enabled = true;
            mcp = lib.optionalAttrs config.my.home.mcp.hub.client.enable {
              access = "all";
              discovery.enabled = { # conflict: https://github.com/microsoft/vscode/issues/243687#issuecomment-2734934398
                "claude-desktop" = false;
                "windsurf" = false;
                "cursor-global" = false;
                "cursor-workspace" = false;
                _flattenIgnore = true;
              };
            };
            promptFilesLocations = {
              "${lib.replaceStrings ["${config.xdg.configHome}"] ["~/.config"] config.my.home.ai.harness.promptsDir}" = true;
              _flattenIgnore = true;
            };
          };
          inlineChat = {
            enableV2 = true;
            hideOnRequest = true;
          };
        })
        // {
          # The hub's `vscode` groups reach VS Code as stdio MCP servers,
          # unless mcpfs is on: then the same groups are files under the
          # mount and no MCP server is registered for them here. The
          # `mcp.servers` table itself stays (empty), as VS Code expects
          # the key when the hub client is configured.
          mcp = {
            servers = lib.optionalAttrs (
              config.my.home.mcp.hub.client.enable && !config.my.home.mcp.mcpfs.enable
            ) {
              vscode = {
                command = "mcp-remote-group-primary";
                args = [ "vscode" ];
              };
              vscode-local = {
                command = "mcp-remote-group-secondary";
                args = [ "vscode" ];
              };
            };
          };
        };
    };
    programs.zed-editor.userSettings =
    let
      # chatModelInfo = searchModelByRole "chat";
      autoCompleteModelInfo = searchModelByRole "autocomplete";

      # generateModelSetting = modelInfo: {
      #   api_url = modelInfo.url;
      #   available_models = [ { name = modelInfo.model; max_tokens = 2000000; } ];
      # };
    in {
      # language_models = {
      #   openai_compatible."${chatModelInfo.provider}" = generateModelSetting chatModelInfo;
      #   openai_compatible."${autoCompleteModelInfo.provider}" = generateModelSetting autoCompleteModelInfo;
      # };
      agent = {
        enabled = true;
        # default = {
        #   provider = chatModelInfo.provider;
        #   model = chatModelInfo.model;
        # };
        commit_message_instructions = "Use the Conventional Commits format: <type>(<scope>): <description>.";
        commit_message_model = lib.optionalAttrs (autoCompleteModelInfo != null) {
          provider = autoCompleteModelInfo.provider;
          model = autoCompleteModelInfo.model;
        } ;
      };
      edit_predictions = lib.optionalAttrs (autoCompleteModelInfo != null) (
        {
          provider = autoCompleteModelInfo.provider;
        }
        // {
          ${autoCompleteModelInfo.provider} = {
            model = autoCompleteModelInfo.model;
            prompt_format = if lib.hasInfix "qwen" autoCompleteModelInfo.model then "qwen" else "infer";
            max_output_tokens = 64;
          };
        }
      );
    };

    home.packages = [
      litellm-chatgpt-login
      litellm-github-copilot-login
    ];

    home.file = lib.optionalAttrs useContinueDev {
      ".continue/config.yaml".source = lib.my.toYaml {
        name = "Local Assistant";
        version = "1.0.0";
        schema = "v1";
        models = lib.flatten (
          lib.concatMap (
            v:
            (map (m: {
              name = m.name or m.model;
              provider = v.name;
              model = m.model;
              roles = m.roles;
              apiBase = v.url;
            }) v.models)
          ) cfg.providers
        );
        context = [
          { provider = "code"; }
          { provider = "docs"; }
          { provider = "diff"; }
          { provider = "terminal"; }
          { provider = "problems"; }
          { provider = "folder"; }
          { provider = "codebase"; }
        ];
      };
    };

    # xdg.configFile = let modelInfo = searchModelByRole "autocomplete"; in {
    #   "fish-ai.ini".text = ''
    #     [fish-ai]
    #     configuration = custom
    #     history_size = 5

    #     keymap_1 = 'ctrl-o'
    #     keymap_2 = 'ctrl-_'

    #     [custom]
    #     provider = self-hosted
    #     model = ${modelInfo.model}
    #     server = ${modelInfo.url}/v1
    #   '';
    # };
  };
}
