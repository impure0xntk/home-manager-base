# The retrieval-redirect hook is deliberately NOT wired into codex or goose
# PreToolUse: the deny was judged too strict for raw shell use and disabled
# there. What remains wired is its role as the gate argument to jcode's rtk
# transform adapter, which drops a rewrite the gate would deny so the
# original command reaches the gate untouched. Assert both halves: absent
# from the agent PreToolUse hooks, present in the jcode transform.

{ config, lib, ... }:

let
  harness = config.my.home.ai.harness;
  # Match on the program name, not the full store path: embedding a store
  # path in a substring pattern is rejected by the evaluator.
  redirectName = "retrieval-redirect";
  hookCommands = entries: lib.flatten (map (entry: map (hook: hook.command) entry.hooks) entries);
  goosePreToolUse =
    harness.plugins."nixos-reactor-harness-for-goose"."hooks/hooks.json".hooks.PreToolUse;
  codexPreToolUse =
    harness.plugins."nixos-reactor-harness-for-codex"."com.openai/hooks/hooks.json".hooks.PreToolUse;

  read = path: builtins.unsafeDiscardStringContext (builtins.readFile path);
  jcodeParsed = builtins.fromTOML (read config.xdg.configFile."jcode/config.toml.orig".source);
  jcodeTransform = jcodeParsed.hooks.pre_tool_transform or [ ];
in
{
  config = {
    # Each agent module declares its plugin inside the matching `enable` gate, so
    # all three have to be on before the wiring can be asserted.
    my.home.ai.harness.enable = true;
    my.home.ai.codex.enable = true;
    my.home.ai.goose.enable = true;
    my.home.ai.jcode.enable = true;

    assertions = [
      {
        assertion = !lib.any (c: lib.hasInfix redirectName c) (hookCommands goosePreToolUse);
        message = "goose PreToolUse must stay free of the retrieval-redirect hook, which was deliberately disabled there.";
      }
      {
        assertion = !lib.any (c: lib.hasInfix redirectName c) (hookCommands codexPreToolUse);
        message = "codex PreToolUse must stay free of the retrieval-redirect hook, which was deliberately disabled there.";
      }
      {
        assertion = lib.any (c: lib.hasInfix redirectName c) jcodeTransform;
        message = "jcode pre_tool_transform must still pass the retrieval-redirect gate to its adapter, so a rewrite the gate denies is dropped.";
      }
    ];
  };
}
