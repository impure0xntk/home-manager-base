# Agent plugins are materialised by a home-manager activation step because
# codex copies plugin contents into its cache without following symlinks:
# a symlinked plugin installs empty and its hooks disappear. The activation
# script is the only place that install is observable, so these assertions
# pin its shape rather than the filesystem after a real activation:
#
#   - each plugin is staged into a fresh temporary directory next to its
#     destination and renamed into place, so a failed copy never leaves a
#     half-installed plugin behind (the pre-fix script removed the
#     destination first and then copied into it).
#   - the previous install is moved aside and restored when the rename
#     fails, and removed only after the new install lands.
#   - a staging failure aborts the activation (`exit 1`) instead of
#     continuing with a missing or partial plugin tree.
#
# The script text comes from the evaluated `home.activation` entry; the
# assertions are about the install algorithm, not about any one plugin's
# file set.
{
  config,
  lib,
  ...
}:

let
  # `lib.hm.dag.entryAfter` wraps the script with dependency bookkeeping;
  # the `.data` string is the script the module generated.
  activation = config.home.activation.installAgentPlugins.data or "";

  stagesBesideDest =
    lib.hasInfix "mktemp -d" activation && lib.hasInfix ".stage." activation;
  renamesIntoPlace = lib.hasInfix "mv \"$pluginStage\" \"$pluginDest\"" activation;
  restoresOldOnFailure =
    lib.hasInfix ".old.$$" activation
    && lib.hasInfix "mv \"$pluginDest.old.$$\" \"$pluginDest\"" activation;
  abortsOnFailure = lib.hasInfix "exit 1" activation;
  # The pre-fix shape removed the destination before copying into it; any
  # failure in between left no plugin at all until the next activation.
  # (lib.findFirstIndex is not in this libev, so the scan is spelled out.)
  firstIndexWhere =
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
  removesDestBeforeCopy =
    let
      lines = lib.splitString "\n" activation;
      destRemoval = firstIndexWhere (
        line:
        lib.hasInfix "rm -rf" line
        && lib.hasInfix "/.agents/plugins/" line
        && !(lib.hasInfix ".old." line)
      ) lines;
      firstCopy = firstIndexWhere (line: lib.hasInfix "cp -r" line) lines;
    in
    destRemoval != -1 && firstCopy != -1 && destRemoval < firstCopy;
in
{
  config = {
    my.home.ai.harness.enable = true;
    my.home.ai.codex.enable = true;

    assertions = [
      {
        assertion = activation != "";
        message = "the harness must install agent plugins through a home-manager activation step (codex skips symlinked plugin files, so home.file links alone would install empty plugins).";
      }
      {
        assertion = stagesBesideDest && renamesIntoPlace;
        message = "each plugin must be staged beside its destination and renamed into place atomically; copying straight into the destination leaves a half-installed plugin when the copy fails midway.";
      }
      {
        assertion = restoresOldOnFailure && abortsOnFailure;
        message = "when the staged rename fails the previous install must be restored and the activation must abort; silently continuing leaves either no plugin or a stale one masquerading as current.";
      }
      {
        assertion = !removesDestBeforeCopy;
        message = "the activation must not remove the destination before the new copy exists; that ordering loses the working plugin on any failure between the removal and the copy.";
      }
    ];
  };
}
