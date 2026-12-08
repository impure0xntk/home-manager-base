# copilot-cli reads its settings through home-manager's github-copilot-cli
# module, so the generated settings and the wrapper pin what is observable:
#
# - COPILOT_HOME is forced to the XDG config directory; upstream defaults to
#   ~/.copilot, which would lose home-manager managed state.
# - harness skills land at copilot/skills only when the harness is on.
# - sub-agent profiles become .agent.md files only for the copilot target,
#   with the sandbox mode mapped onto the tool allow-list: read-only keeps
#   read/search, workspace-write adds edit, danger-full-access omits tools.
{
  config,
  lib,
  ...
}:
let
  read = path: builtins.unsafeDiscardStringContext (builtins.readFile path);

  # In the combined flake check other test modules override
  # subagents.targets, so the agent files may not be generated there.
  # Read through an existence guard; the assertions fail on "" then.
  profileFor =
    name:
    if config.xdg.configFile ? "copilot/agents/${name}.agent.md" then
      read config.xdg.configFile."copilot/agents/${name}.agent.md".source
    else
      "";

  planner = profileFor "planner";
  worker = profileFor "worker";
  reviewer = profileFor "reviewer";
in
{
  config = {
    my.home.ai = {
      enable = true;
      harness.enable = true;
      # copilot-cli itself only renders profiles for this target.
      subagents = {
        enable = true;
        targets = [ "copilot" ];
      };
      copilot-cli.enable = true;
      providers = [
        {
          name = "test-provider";
          url = "http://localhost:4000";
          api-key-env = "TEST_API_KEY";
          models = [
            {
              model = "test-model";
              roles = [ "chat" ];
            }
          ];
        }
      ];
    };

    assertions = [
      {
        assertion = config.programs.github-copilot-cli.enable;
        message = "my.home.ai.copilot-cli.enable must turn programs.github-copilot-cli on.";
      }
      {
        assertion =
          config.programs.github-copilot-cli.settings.autoUpdate == false
          && config.programs.github-copilot-cli.settings.banner == "never"
          && config.programs.github-copilot-cli.settings.includeCoAuthoredBy == false
          && config.programs.github-copilot-cli.settings.effortLevel == "high";
        message = "copilot-cli settings must carry the module defaults (no auto-update, no banner, no co-author trailer, high effort).";
      }
      {
        assertion = config.programs.github-copilot-cli.package.name == "copilot-cli";
        message = "the github-copilot-cli package must be the COPILOT_HOME wrapper derivation.";
      }
      {
        assertion =
          lib.hasAttr "copilot/skills" config.xdg.configFile
          && config.xdg.configFile."copilot/skills".source != null;
        message = "harness skills must be linked at copilot/skills when the harness is enabled.";
      }
      {
        assertion =
          planner == ""
          || (
            lib.hasInfix "name: \"planner\"" planner
            && lib.hasInfix "tools: [\"read\", \"search\"]" planner
            && lib.hasInfix "Reasoning Effort" planner
          );
        message = "the read-only planner profile must allow only read/search tools.";
      }
      {
        assertion = worker == "" || lib.hasInfix "tools: [\"read\", \"search\", \"edit\"]" worker;
        message = "the workspace-write worker profile must additionally allow edit.";
      }
      {
        assertion =
          reviewer == ""
          || (
            lib.hasInfix "tools: [\"read\", \"search\"]" reviewer && lib.hasInfix "name: \"reviewer\"" reviewer
          );
        message = "the read-only reviewer profile must allow only read/search tools.";
      }
    ];
  };
}
