# Post-edit tooling declarations for every language module.
#
# The `tooling` option is generated for each language directory under
# modules/languages/ (see languageNames below), so adding a language
# folder is enough: the language module sets
# `my.home.languages.<lang>.tooling` when enabled, the harness
# (modules/ai/harness/hooks.nix) projects every declared (non-null)
# tooling into the tooling-check registry, and no per-language option
# boilerplate is needed. The editor-side LSP declarations in each
# language module stay untouched: this registry feeds the agent hook
# lane (syntax blocks, diagnostics and format checks after an edit),
# not the editor.
#
# `{file}` in a command is replaced with the edited file's path at hook
# time; `{start}`/`{end}` (range formatters only) become the edited line
# range. `scope` is `range` (line ranges), `file` (whole-file rewrite) or
# `checkOnly` (report diffs, never write); languages whose formatter
# cannot scope a rewrite always use `checkOnly` with rewrite `checkOnly`.

{ lib, ... }:

let
  toolingDescription = ''
    Post-edit hook tooling (syntax, diagnostics, formatter) projected
    into the harness tooling-check registry. Set by the language
    module while the language is enabled; null keeps the language out
    of the hook lane. The option is generated per language directory
    (my.home.languages.<lang>.tooling) so it merges into the namespace
    the language module already opens for enable etc.
  '';
  toolingType = lib.types.submodule {
    options = {
      extensions = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        description = "File extensions (with dot) the post-edit hook routes to this language.";
      };
      syntax = lib.mkOption {
        type = lib.types.nullOr (lib.types.submodule {
          options.command = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            description = ''
              Parse-only syntax check argv. A non-zero exit blocks the edit
              flow. `{file}` is replaced with the edited path.
            '';
          };
        });
        default = null;
      };
      diagnostics = lib.mkOption {
        type = lib.types.listOf (lib.types.submodule {
          options.command = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            description = "Diagnostic argv run on the edited file. `{file}` is replaced at hook time.";
          };
          options.severity = lib.mkOption {
            type = lib.types.enum [ "error" "warning" ];
            default = "warning";
            description = "Reported severity. Diagnostics never block an edit.";
          };
        });
        default = [ ];
      };
      formatter = lib.mkOption {
        type = lib.types.nullOr (lib.types.submodule {
          options.command = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            description = ''
              Formatter argv. `{file}` is replaced at hook time; a range
              formatter uses the `{start}:{end}` placeholder for the
              edited lines and reads/writes stdin/stdout.
            '';
          };
          options.scope = lib.mkOption {
            type = lib.types.enum [ "range" "file" "checkOnly" ];
            description = "How much of the file the formatter applies to.";
          };
          options.rewrite = lib.mkOption {
            type = lib.types.enum [ "rewrite" "checkOnly" ];
            default = "checkOnly";
            description = "Whether the hook may let the formatter write, or only report the diff.";
          };
        });
        default = null;
      };
    };
  };
  # One subdirectory per language under modules/languages/; a new
  # folder gets its `tooling` option without touching this file.
  languageNames = lib.attrNames (lib.filterAttrs (_: type: type == "directory") (builtins.readDir ./.));
in
{
  options.my.home.languages = lib.genAttrs languageNames (name: {
    tooling = lib.mkOption {
      type = lib.types.nullOr toolingType;
      default = null;
      description = toolingDescription;
    };
  });
}
