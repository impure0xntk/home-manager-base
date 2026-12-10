# The shared skill tree every agent links to must resolve inside the
# store, not to a home-relative path that may not exist on the machine
# evaluating it. Home Manager only materializes `~/.config/ai/skills`
# (through `xdg.configFile."ai/skills/<name>"`) when this user's
# activation has run; before that the out-of-store symlink dangles and
# anything walking the closure (sbomnix, vulnerability scanners) dies
# on `os.path.exists` for a path whose target was never created here.
#
# `skillsDir` therefore has to name a store path that always exists.
# The five agent links (`codex/skills`, `jcode/skills`, ...) are pinned
# against that invariant; the tree itself is installed by
# `harness/skills.nix` as `xdg.configFile."ai/skills/<name>"` entries,
# so the assertion is on the path value, not on activation order.
{
  config,
  lib,
  ...
}:

let
  skillsDir = config.my.home.ai.harness.skillsDir;
  inStore = lib.hasPrefix builtins.storeDir (toString skillsDir);
in
{
  config = {
    assertions = [
      {
        assertion = inStore;
        message = "harness skillsDir must point inside the Nix store so agent skill links never dangle on a machine where the home was never activated.";
      }
    ];
  };
}
