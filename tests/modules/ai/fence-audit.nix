# The fence command audit is the only thing standing between a shell call and
# the deny list the sandbox module declares, so assert the wiring rather than
# the script: both agents must run the same packaged hook, codex must sequence
# rtk rewrite before the audit in one hook (codex runs matching command hooks
# in parallel, so two entries would audit the pre-rewrite command), and jcode
# must reach it through the adapter that turns fence's JSON deny into its
# exit-code form.
{ config, lib, ... }:
let
  harness = config.my.home.ai.harness;
  audit = lib.getExe harness.hooks.fenceAudit.package;

  hookCommandsOf = entries: lib.flatten (map (entry: map (hook: hook.command) entry.hooks) entries);

  codexPreToolUse =
    harness.plugins."nixos-reactor-harness-for-codex"."com.openai/hooks/hooks.json".hooks.PreToolUse;
  codexHookCommands = hookCommandsOf codexPreToolUse;

  findIndex =
    pred: list:
    let
      go =
        i: xs:
        if xs == [ ] then
          -1
        else if pred (builtins.head xs) then
          i
        else
          go (i + 1) (builtins.tail xs);
    in
    go 0 list;

  # The merged hook is a single command line: codex-pre-tool binary, then the
  # rtk binary, then (when the sandbox is on) the fence-audit binary. Codex
  # runs matching command hooks in parallel, so rtk and the audit as two
  # entries would race: the audit would see the pre-rewrite command. Sequencing
  # inside one hook is the only order codex guarantees. What used to be checked
  # as "audit after rtk" across entries is now checked as argument order
  # inside the single command, plus the merge itself (exactly one Bash
  # PreToolUse entry, and it is the merged hook).
  # Strip string context first: a store path embedded in a regex/substring
  # pattern is rejected by the evaluator.
  stripCtx = builtins.unsafeDiscardStringContext;
  codexPreToolExe = lib.getExe harness.hooks.codexPreTool.package;
  mergedIndex = findIndex (
    c: lib.hasInfix (stripCtx codexPreToolExe) (stripCtx c)
  ) codexHookCommands;
  mergedCommand =
    if mergedIndex == -1 then "" else builtins.elemAt codexHookCommands mergedIndex;

  # Character position of the first occurrence of `needle` in `haystack`,
  # or -1. Both operands are context-stripped by the caller.
  firstPos =
    needle: haystack:
    let
      n = lib.stringLength needle;
      go =
        i: xs:
        if xs == [ ] then
          -1
        else if lib.concatStrings (lib.take n xs) == needle then
          i
        else
          go (i + 1) (builtins.tail xs);
    in
    go 0 (lib.stringToCharacters haystack);

  occurrences = {
    rtk = firstPos (stripCtx harness.codingAgentTools.rtk.package.outPath) (stripCtx mergedCommand);
    audit = firstPos (stripCtx audit) (stripCtx mergedCommand);
  };

  codexBashEntries = lib.filter (
    entry: lib.any (hook: (hook.matcher or "") == "Bash") entry.hooks
  ) codexPreToolUse;
  singleMergedHook = lib.length codexBashEntries == 1 && mergedIndex != -1;
  auditAfterRtk = occurrences.rtk != -1 && occurrences.audit > occurrences.rtk;

  # The merged hook must never rewrite an explicit permission decision. Real
  # rtk output for a rewrite carries `updatedInput` and no
  # `permissionDecision` at all, and codex would otherwise ask for approval on
  # a command rtk itself generated -- so codex-pre-tool adds `allow` only when
  # the decision is absent. That logic lives in the codex-pre-tool script (see
  # test_codex_pre_tool.py), not in this command line; here we pin the wiring:
  # the merged entry exists and no leftover inline jq filter re-emits a
  # decision. The old pre-fix shape turned a `deny` into an `allow`; it must
  # stay gone.

  jcodeHooks = config.xdg.configFile."jcode/config.toml.orig";
  jcodeParsed = builtins.fromTOML (
    builtins.unsafeDiscardStringContext (builtins.readFile jcodeHooks.source)
  );
  jcodePreTool = jcodeParsed.hooks.pre_tool or [ ];
  jcodePreToolTransform = jcodeParsed.hooks.pre_tool_transform or [ ];

  # jcode resolves decisions by exit code, so the adapter is what makes fence's
  # stdout JSON reachable at all. A hook wired without it would be read as allow.
  jcodeRunsAudit = lib.any (
    command: lib.hasInfix "jcode-pre-tool " command && lib.hasInfix "/fence-audit" command
  ) jcodePreTool;
in
{
  config = {
    my.home.ai.harness.enable = true;
    my.home.ai.harness.sandbox.enable = true;
    my.home.ai.codex.enable = true;
    my.home.ai.jcode.enable = true;

    assertions = [
      {
        assertion = singleMergedHook;
        message = "codex must run exactly one Bash PreToolUse entry (the merged codex-pre-tool hook); codex runs matching command hooks in parallel, so separate rtk and fence-audit entries would race and the audit would see the pre-rewrite command.";
      }
      {
        assertion = auditAfterRtk;
        message = "the merged codex-pre-tool command must pass the rtk binary before the fence-audit binary: the script runs rtk first and audits the rewritten command, so an audit argument ahead of rtk would audit the form no agent runs.";
      }
      {
        assertion =
          !lib.hasInfix "permissionDecision //" mergedCommand
          && !lib.hasInfix "!= \"allow\"" mergedCommand;
        message = "no inline permission-decision filter may remain in the codex hook command: the allow-only-when-absent logic lives in codex-pre-tool.sh (covered by test_codex_pre_tool.py), and an inline rewrite would turn a `deny` into an `allow` and bypass the permission layer.";
      }
      {
        assertion = jcodeRunsAudit;
        message = "the jcode pre_tool gate must run the fence audit through its adapter, since jcode reads the decision from the exit code and not from hook JSON.";
      }
      {
        # retrieval-redirect is the gate that denies raw read and grep, and it is
        # deliberately off: this audit must never stand in for it. A deny list
        # that also denied reads would block the whole retrieval path.
        assertion = !lib.any (command: lib.hasInfix "/retrieval-redirect" command) jcodePreTool;
        message = "the jcode pre_tool gate must stay the fence audit alone; adding retrieval-redirect back to it denies every raw read and grep on this machine.";
      }
    ];
  };
}
