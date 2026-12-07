# Post-edit tooling hook wires each enabled language's declared lanes
# through one packaged runner. What is worth pinning is the projection,
# not the script: the common plugin (codex/goose, PostToolUse and
# AfterFileEdit) and the per-agent settings (jcode feedback, qwen-code,
# junie, zerostack PostToolUse) must all run the same tooling-check
# package, and the runner's registry must carry the enabled languages'
# syntax/diagnostics/formatter declarations with `{file}` intact.
{ config, lib, ... }:

let
  harness = config.my.home.ai.harness;
  toolingCheck = lib.getExe harness.hooks.toolingCheck.package;

  hookCommands =
    entries: lib.flatten (map (entry: map (hook: hook.command) entry.hooks) entries);

  commonPlugin = harness.plugins."nixos-reactor-harness-for-all-agents"."hooks/hooks.json".hooks;
  commonPost = hookCommands (commonPlugin.PostToolUse or [ ]);
  commonAfter = hookCommands (commonPlugin.AfterFileEdit or [ ]);

  read = path: builtins.unsafeDiscardStringContext (builtins.readFile path);
  runnerText = read (toString harness.hooks.toolingCheck.package);
  registryPath = lib.head (lib.filter (lib.hasInfix "tooling-registry.json") (
    lib.splitString "\n" runnerText
  ));
  registry = builtins.fromJSON (read (lib.head (lib.splitString " " registryPath)));

  hasLanguage = name: builtins.hasAttr name registry.languages;
  lang = name: registry.languages.${name} or { };
  commandsOf = entry: (entry.syntax.command or [ ]) ++ lib.flatten (map (d: d.command) (entry.diagnostics or [ ])) ++ ((entry.formatter or { }).command or [ ]);
  hasFilePlaceholder = name: lib.any (c: lib.hasInfix "{file}" c) (commandsOf (lang name));

  jcodeHooks = builtins.fromTOML (read config.xdg.configFile."jcode/config.toml".source).hooks or { };
  jcodeFeedback = jcodeHooks.post_tool_feedback or [ ];
  jcodeFeedbackList = if lib.isList jcodeFeedback then jcodeFeedback else [ jcodeFeedback ];
  runsFeedback = lib.any (c: lib.hasInfix "tooling-check" c) jcodeFeedbackList;

  qwenPost = lib.flatten (map (e: map (h: h.command) e.hooks) ((config.xdg.configFile."qwen-code/settings.json".source or { }).hooks.PostToolUse or [ ]));
in
{
  config = {
    my.home.ai.harness.enable = true;
    my.home.ai.jcode.enable = true;
    my.home.ai.codex.enable = true;
    my.home.ai.goose.enable = true;
    my.home.languages.nix.enable = true;
    my.home.languages.python.enable = true;
    my.home.languages.shell.enable = true;
    my.home.languages.markdown.enable = true;
    my.home.languages.sql.enable = true;

    assertions = [
      {
        assertion = lib.elem toolingCheck commonPost;
        message = "common plugin must run tooling-check on PostToolUse (codex).";
      }
      {
        assertion = lib.elem toolingCheck commonAfter;
        message = "common plugin must run tooling-check on AfterFileEdit (goose).";
      }
      {
        assertion = runsFeedback;
        message = "jcode must route post_tool_feedback to tooling-check.";
      }
      {
        assertion = qwenPost != [ ] -> lib.elem toolingCheck qwenPost;
        message = "qwen-code must run tooling-check on PostToolUse when wired.";
      }
      {
        assertion = hasLanguage "nix" && (lang "nix").syntax != null && (lang "nix").formatter.scope == "checkOnly";
        message = "nix tooling must declare a parse-only syntax lane and a check-only formatter.";
      }
      {
        assertion = hasLanguage "python" && (lang "python").formatter.scope == "checkOnly";
        message = "python tooling must declare a check-only formatter lane.";
      }
      {
        assertion = hasLanguage "shell" && (lang "shell").syntax != null;
        message = "shell tooling must declare a bash -n syntax lane.";
      }
      {
        assertion = hasLanguage "markdown" && (lang "markdown").diagnostics != [ ];
        message = "markdown tooling must declare rumdl diagnostics.";
      }
      {
        assertion = hasLanguage "sql" && (lang "sql").diagnostics != [ ] && (lang "sql").formatter == null;
        message = "sql tooling must be diagnostics-only (sqruff lint, never fix).";
      }
      {
        assertion = !hasLanguage "java" || (lang "java").formatter.scope == "range";
        message = "java, when enabled, must declare a range formatter.";
      }
      {
        assertion = lib.all hasFilePlaceholder [
          "nix"
          "python"
          "shell"
          "markdown"
          "sql"
        ];
        message = "every enabled language lane must keep the {file} placeholder for hook-time substitution.";
      }
    ];
  };
}
