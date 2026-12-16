# Two skill repositories that ship the same skill name must fail
# evaluation instead of silently keeping whichever repository folds
# last. `flatSkills` merges per-repository skill sets with `//`, which
# overwrites on collision, so an unguarded merge installs one repo's
# skill under the other's name and nothing in the result shows it.
#
# The collision is forced at evaluation time by declaring both
# repositories here with `includes` narrowed to the shared skill name:
# each repo contributes exactly `5-whys`, `flatSkills` has to
# merge them, and the throw in `flatSkills` fires. If the guard is
# removed this module evaluates cleanly and the check below (which
# only runs once evaluation succeeds at all) is what reports it.
#
# NOTE: this module is intentionally NOT imported by
# tests/flake/home-manager.nix -- it exists to be evaluated in
# isolation (`nix eval` must fail), not as part of the passing suite.
{
  config,
  lib,
  pkgs,
  ...
}:

{
  config = {
    my.home.ai.harness = {
      enable = true;
      skills."collision-a" = {
        path = pkgs.fetchgit {
          url = "https://github.com/awesome-skills/5-whys-skill";
          rev = "353a57673f1978de4b47fb363bb065e2547fd024";
          sha256 = "sha256-Ixil5JL3Jtwl+/+Wv3hGg+yGvLBrtFdkzjCq/58gjD8=";
        };
        includes = [ "5-whys" ];
      };
      skills."collision-b" = {
        path = pkgs.fetchgit {
          url = "https://github.com/awesome-skills/5-whys-skill";
          rev = "353a57673f1978de4b47fb363bb065e2547fd024";
          sha256 = "sha256-Ixil5JL3Jtwl+/+Wv3hGg+yGvLBrtFdkzjCq/58gjD8=";
        };
        includes = [ "5-whys" ];
      };
    };

    assertions = [
      {
        # Only reached when evaluation succeeds, i.e. when the
        # collision guard has been removed or broken.
        assertion = false;
        message = "two repositories contributing the same skill name must fail evaluation (harness skills collision), never silently overwrite.";
      }
    ];
  };
}
