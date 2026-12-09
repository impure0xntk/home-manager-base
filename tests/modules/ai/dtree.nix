# SessionStart dtree hook reflection: every agent that wires a
# SessionStart hook must run the dtree package, so a session starts
# knowing the repo layout without a first `ls`. Mirrors the
# tooling-check reflection test (tests/modules/ai/tooling-check.nix).
{
  config,
  lib,
  pkgs,
  ...
}:

let
  harness = config.my.home.ai.harness;
  dtreeExe = lib.getExe harness.hooks.dtree.package;

  hookCommands = entries: lib.flatten (map (entry: map (hook: hook.command) entry.hooks) entries);

  read = path: builtins.unsafeDiscardStringContext (builtins.readFile path);

  commonPlugin = harness.plugins."nixos-reactor-harness-for-all-agents"."hooks/hooks.json".hooks;
  commonStart = hookCommands (commonPlugin.SessionStart or [ ]);

  jcodeSettings = builtins.fromTOML (read config.xdg.configFile."jcode/config.toml.orig".source);
  jcodeHooks = jcodeSettings.hooks or { };
  jcodeStart = jcodeHooks.session_start or [ ];
  jcodeStartList = if lib.isList jcodeStart then jcodeStart else [ jcodeStart ];
  jcodeRunsDtree = lib.any (c: lib.hasInfix "dtree" c) jcodeStartList;

  qwenSettings = builtins.fromJSON (read config.xdg.configFile."qwen/settings.json".source);
  qwenStart = hookCommands ((qwenSettings.hooks or { }).SessionStart or [ ]);

  junieSettings = builtins.fromJSON (read config.xdg.configFile."junie/config.json".source);
  junieStart = hookCommands ((junieSettings.hooks or { }).SessionStart or [ ]);
in
{
  config = {
    my.home.ai.harness.enable = true;
    my.home.ai.jcode.enable = true;
    my.home.ai.codex.enable = true;
    my.home.ai.goose.enable = true;
    my.home.ai.qwen-code.enable = true;
    my.home.ai.junie.enable = true;

    assertions = [
      {
        assertion = lib.elem dtreeExe commonStart;
        message = "common plugin must run dtree on SessionStart (codex/goose).";
      }
      {
        assertion = jcodeRunsDtree;
        message = "jcode must route session_start to dtree.";
      }
      {
        assertion = qwenStart != [ ] -> lib.elem dtreeExe qwenStart;
        message = "qwen-code must run dtree on SessionStart when wired.";
      }
      {
        assertion = junieStart != [ ] -> lib.elem dtreeExe junieStart;
        message = "junie must run dtree on SessionStart when wired.";
      }
    ];
  };
}
