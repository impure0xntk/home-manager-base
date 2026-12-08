# The shared post-edit tooling option type. modules/languages/tooling.nix
# generates one `tooling` option per language directory from this type,
# and grouped language modules without a directory of their own (data:
# json/toml/yaml/xml) declare their child languages' `tooling` options
# from the same type, so no placeholder module is needed for them.
{ lib }:

languageName:
lib.types.submodule {
  options = {
    extensions = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      description = "File extensions (with dot) the post-edit hook routes to this language.";
    };
    treeSitter = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = languageName;
      description = ''
        tree-sitter grammar package suffix under pkgs.tree-sitter-grammars
        (tree-sitter-<name>) the harness builds for the generic parse
        lane, or null to opt the language out. Declared by the
        language module; defaults to the language name, so only a
        language whose grammar package differs (shell -> bash) or
        that wants no lane needs to set it.
      '';
    };
    syntaxOnly = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Whether only the syntax lane runs for this language. When
        true the harness drops diagnostics, formatter (including any
        rewrite/auto-fix) and the tree-sitter second signal from the
        registry, keeping the declared `syntax` lane (or, when the
        language declares none, the blocking tree-sitter gate). Use it
        where a formatter would force edits the user did not ask for,
        or where format findings would be noise (for example when no
        diff-scoped lint is available to judge them against).
      '';
    };
    syntax = lib.mkOption {
      type = lib.types.nullOr (
        lib.types.submodule {
          options.command = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            description = ''
              Parse-only syntax check argv. A non-zero exit (or ERROR /
              MISSING nodes for a tree-sitter command) blocks the edit
              flow. `{file}` is replaced with the edited path.
            '';
          };
          options.blocking = lib.mkOption {
            type = lib.types.bool;
            default = true;
            description = ''
              Whether a failure blocks the edit flow. The generic
              tree-sitter lane is blocking only for languages without a
              declared syntax lane; as a second signal it is reported
              without blocking.
            '';
          };
        }
      );
      default = null;
    };
    diagnostics = lib.mkOption {
      type = lib.types.listOf (
        lib.types.submodule {
          options.command = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            description = "Diagnostic argv run on the edited file. `{file}` is replaced at hook time.";
          };
          options.severity = lib.mkOption {
            type = lib.types.enum [
              "error"
              "warning"
            ];
            default = "warning";
            description = "Reported severity. Diagnostics never block an edit.";
          };
        }
      );
      default = [ ];
    };
    formatter = lib.mkOption {
      type = lib.types.nullOr (
        lib.types.submodule {
          options.command = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            description = ''
              Formatter argv. `{file}` is replaced at hook time; a range
              formatter uses the `{start}:{end}` placeholder for the
              edited lines and reads/writes stdin/stdout.
            '';
          };
          options.scope = lib.mkOption {
            type = lib.types.enum [
              "range"
              "file"
              "checkOnly"
            ];
            description = "How much of the file the formatter applies to.";
          };
          options.stdoutCompare = lib.mkOption {
            type = lib.types.bool;
            default = false;
            description = ''
              Whether a check-only formatter is judged by comparing its
              stdout with the file instead of its exit code. For tools
              that always exit 0 and print the reformatted document
              (xmllint --format --output -): differing stdout means the
              file is not formatted. The runner only takes this branch
              when the formatter exited 0 with output on stdout.
            '';
          };
          options.rewrite = lib.mkOption {
            type = lib.types.enum [
              "rewrite"
              "checkOnly"
            ];
            default = "checkOnly";
            description = "Whether the hook may let the formatter write, or only report the diff.";
          };
        }
      );
      default = null;
    };
  };
}
