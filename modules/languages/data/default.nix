{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.my.home.languages.data;
  toolingTypeFor = import ../tooling-type.nix { inherit lib; };
  # Post-edit tooling options for the grouped data languages. Declared
  # here (same type as the per-directory generation in ../tooling.nix)
  # so json/toml/yaml/xml need no placeholder module of their own.
  toolingOptionFor =
    name:
    lib.mkOption {
      type = lib.types.nullOr (toolingTypeFor name);
      default = null;
      description = ''
        Post-edit hook tooling (syntax, diagnostics, formatter, treeSitter)
        for the grouped data language `${name}`, set by this module while
        data.${name}.enable is on; null keeps it out of the hook lane.
      '';
    };
  # Each grouped language also gets its own `enable` (defaulting to
  # the data.<lang>.enable flag) so harness code that iterates
  # `my.home.languages` and reads `.enable` keeps working.
  enableOptionFor =
    name:
    lib.mkOption {
      type = lib.types.bool;
      default = cfg.enable && cfg.${name}.enable;
      description = "Whether ${name} post-edit tooling is enabled (mirrors data.${name}.enable).";
    };
  # taplo --diff prints ANSI colours, a//<abs path> headers and
  # 0-based hunks that reviewdog mis-maps; the wrapper rewrites them
  # into ordinary repo-relative unified diffs for the diff lane.
  taploDiff = pkgs.writeTextFile {
    name = "taplo-diff.py";
    executable = true;
    destination = "/bin/taplo-diff";
    text = builtins.readFile ./taplo-diff.py;
  };
in
{
  options.my.home.languages = {
    data = {
      enable = lib.mkEnableOption "Whether to enable JSON, TOML, YAML and XML tooling.";
      json.enable = lib.mkEnableOption "Whether to enable JSON tooling.";
      toml.enable = lib.mkEnableOption "Whether to enable TOML tooling.";
      yaml.enable = lib.mkEnableOption "Whether to enable YAML tooling.";
      xml.enable = lib.mkEnableOption "Whether to enable XML tooling.";
    };
  }
  // lib.genAttrs [ "json" "toml" "yaml" "xml" ] (name: {
    enable = enableOptionFor name;
    tooling = toolingOptionFor name;
  });
  config = lib.mkIf cfg.enable {
    my.home.languages = {
      json.tooling = lib.mkIf cfg.json.enable {
        extensions = [ ".json" ];
        syntax.command = [
          "${lib.getExe pkgs.jq}"
          "-e"
          "."
          "{file}"
        ];
      };
      toml.tooling = lib.mkIf cfg.toml.enable {
        extensions = [ ".toml" ];
        syntax.command = [
          "${lib.getExe pkgs.taplo}"
          "lint"
          "{file}"
        ];
        # Diff-scoped format checks only: taplo --diff through the
        # wrapper above, findings on added lines only. The lint
        # syntax lane above stays the blocking gate.
        diffLint = [
          {
            extensions = [ ".toml" ];
            command = [
              "${lib.getExe pkgs.python3}"
              "${taploDiff}/bin/taplo-diff"
              "--taplo"
              "${lib.getExe pkgs.taplo}"
              "--repo"
              "{repo}"
              "{files}"
            ];
            format = "diff";
            mode = "added";
          }
        ];
      };
      yaml.tooling = lib.mkIf cfg.yaml.enable {
        extensions = [
          ".yaml"
          ".yml"
        ];
        syntax.command = [
          "${lib.getExe pkgs.yq-go}"
          "eval"
          "."
          "{file}"
        ];
        # Diff-scoped only: yamllint parsable output via reviewdog's
        # named yamllint format; findings on added lines only.
        diffLint = [
          {
            extensions = [
              ".yaml"
              ".yml"
            ];
            command = [
              "${lib.getExe pkgs.yamllint}"
              "-f"
              "parsable"
              "{files}"
            ];
            format = "yamllint";
            mode = "added";
          }
        ];
      };
      xml.tooling = lib.mkIf cfg.xml.enable {
        extensions = [ ".xml" ];
        syntax.command = [
          "${lib.getExe' pkgs.libxml2 "xmllint"}"
          "--noout"
          "{file}"
        ];
        # xmllint reformats to stdout with no diff mode; a diff lane
        # would need the runner to diff formatted output itself, so
        # XML keeps its parse gate only (see hooks.nix TODO lanes).
      };
    };
  };
}
