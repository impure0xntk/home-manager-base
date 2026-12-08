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
        syntax.command = [ "${lib.getExe pkgs.jq}" "-e" "." "{file}" ];
      };
      toml.tooling = lib.mkIf cfg.toml.enable {
        extensions = [ ".toml" ];
        syntax.command = [ "${lib.getExe pkgs.taplo}" "lint" "{file}" ];
        formatter = {
          command = [ "${lib.getExe pkgs.taplo}" "format" "--check" "--diff" "{file}" ];
          scope = "checkOnly";
          rewrite = "checkOnly";
        };
      };
      yaml.tooling = lib.mkIf cfg.yaml.enable {
        extensions = [ ".yaml" ".yml" ];
        syntax.command = [ "${lib.getExe pkgs.yq-go}" "eval" "." "{file}" ];
        diagnostics = [
          { command = [ "${lib.getExe pkgs.yamllint}" "{file}" ]; }
        ];
      };
      xml.tooling = lib.mkIf cfg.xml.enable {
        extensions = [ ".xml" ];
        syntax.command = [ "${lib.getExe' pkgs.libxml2 "xmllint"}" "--noout" "{file}" ];
        formatter = {
          # xmllint --format exits 0 on unformatted input and prints the
          # reformatted document, so the check-only lane must compare
          # stdout against the file (stdoutCompare) to report anything.
          command = [ "${lib.getExe' pkgs.libxml2 "xmllint"}" "--format" "--output" "-" "{file}" ];
          scope = "checkOnly";
          rewrite = "checkOnly";
          stdoutCompare = true;
        };
      };
    };
  };
}
