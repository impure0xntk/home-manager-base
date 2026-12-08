# zerostack keeps its config in a writable $XDG_CONFIG_HOME/zerostack dir:
# home-manager writes config.toml.orig and activation installs the writable
# copy, because zerostack may rewrite its own config at runtime.
#
# What is worth pinning:
#
# - provider URLs gain the /v1 prefix (shared registry URLs carry the origin
#   only) and only valid upper-case env names become api_key_env.
# - quick_models route the chat/review/worker roles, and the advisor only
#   appears when chat and review share a provider, since zerostack has no
#   advisor provider field.
# - with the harness and sandbox on, the fence-audit pre-tool hook and the
#   tooling-check post-tool hook are wired; SessionStart stays empty because
#   zerostack calls it synchronously at startup.
{
  config,
  lib,
  ...
}:
let
  read = path: builtins.unsafeDiscardStringContext (builtins.readFile path);
  settings = builtins.fromTOML (read config.xdg.configFile."zerostack/config.toml.orig".source);
  hookSettings = builtins.fromJSON (read config.xdg.configFile."zerostack/settings.json".source);

  firstHookCommand =
    entries: if entries == [ ] then "" else (lib.head (lib.head entries).hooks).command;
in
{
  config = {
    my.home.ai = {
      enable = true;
      harness.enable = true;
      harness.sandbox.enable = true;
      zerostack.enable = true;
      providers = [
        {
          name = "test-provider";
          url = "http://localhost:4000";
          api-key-env = "TEST_API_KEY";
          models = [
            {
              model = "chat-model";
              roles = [ "chat" ];
            }
            {
              model = "review-model";
              roles = [ "review" ];
            }
          ];
        }
      ];
    };

    assertions = [
      {
        assertion = settings.provider == "test-provider" && settings.model == "chat-model";
        message = "zerostack must default to the chat role provider and model.";
      }
      {
        assertion =
          settings.custom_providers.test-provider.base_url == "http://localhost:4000/v1"
          && settings.custom_providers.test-provider.api_key_env == "TEST_API_KEY"
          && settings.custom_providers.test-provider.api_style == "completions";
        message = "custom providers must gain the /v1 suffix and carry the api key env.";
      }
      {
        assertion =
          settings.quick_models.chat.model == "chat-model"
          && settings.quick_models.review.model == "review-model"
          && settings.quick_models.chat.provider == "test-provider";
        message = "quick_models must route each role to its registry model.";
      }
      {
        assertion = settings.advisor.enabled == true && settings.advisor.model == "review-model";
        message = "the advisor must be enabled with the review model when chat and review share a provider.";
      }
      {
        assertion = settings.prompt_to_model.code == "chat" && settings.prompt_to_model.review == "review";
        message = "prompt_to_model must map the code and review prompts to their roles.";
      }
      {
        assertion = settings.rtk.enabled == true && lib.hasInfix "/rtk" settings.rtk.path;
        message = "the harness rtk integration must point at the packaged rtk binary.";
      }
      {
        assertion = lib.hasInfix "/fence-audit" (firstHookCommand (hookSettings.hooks.PreToolUse or [ ]));
        message = "the sandbox fence-audit hook must gate zerostack Bash calls.";
      }
      {
        assertion = lib.hasInfix "/tooling-check" (
          firstHookCommand (hookSettings.hooks.PostToolUse or [ ])
        );
        message = "the tooling-check hook must run after zerostack file edits.";
      }
      {
        assertion =
          (config.my.home.mcp.hub.client.enable && config.my.home.mcp.mcpfs.enable)
          || !(hookSettings.hooks ? SessionStart);
        message = "zerostack calls SessionStart hooks synchronously, so none may be wired.";
      }
      {
        assertion = config.programs.bash.shellAliases.zs == "zerostack";
        message = "the zs alias must launch zerostack.";
      }
      {
        assertion = lib.hasAttr "installZerostackConfig" config.home.activation;
        message = "activation must install the writable config.toml from config.toml.orig.";
      }
    ];
  };
}
