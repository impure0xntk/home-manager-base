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
        language declares none, the blocking tree-sitter gate). Diff-
        scoped lint lanes (`diffLint` below) are kept even then: they
        report only on changed lines, so they are not the whole-file
        noise this opt-out exists to avoid. Use it where a formatter
        would force edits the user did not ask for, or where format
        findings would be noise (for example when no diff-scoped lint
        is available to judge them against).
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
    diffLint = lib.mkOption {
      type = lib.types.listOf (
        lib.types.submodule {
          options = {
            extensions = lib.mkOption {
              type = lib.types.listOf lib.types.str;
              description = "File extensions (with dot) whose changed files this lane lints.";
            };
            command = lib.mkOption {
              type = lib.types.listOf lib.types.str;
              description = ''
                Linter argv run on the changed files only, emitting
                diagnostics in the lane's `format` (default SARIF).
                `{files}` expands to the changed files (staged,
                unstaged and untracked), `{repo}` to the repository
                root, `{config}` to the resolved lint config (see
                `config` / `configFile`), `{sarifOut}` / `{out}` to a
                temp file the linter may write its diagnostics
                (SARIF, or a formatter diff) to instead of stdout,
                and `{file}` to the first (or, with `fileStdin`, the
                current) changed file. Findings are filtered to
                changed lines by reviewdog and reported without ever
                blocking the edit flow.
              '';
            };
            format = lib.mkOption {
              type = lib.types.str;
              default = "sarif";
              description = "reviewdog input format for this lane's linter output (`-f`), e.g. sarif, checkstyle, diff (formatter lanes), or a named format from `reviewdog -list`. Ignored when `errorformat` is set.";
            };
            errorformat = lib.mkOption {
              type = lib.types.nullOr (lib.types.either lib.types.str (lib.types.listOf lib.types.str));
              default = null;
              description = "reviewdog errorformat(s) (`-efm`, repeatable) used instead of `format`, for linters with no named reviewdog format (e.g. sqruff's github-annotation lines, statix errfmt lines). A list is passed as one `-efm` per entry; errorformat literals are required (no `%*[^,]` wildcards, reviewdog's errorformat parser does not support them).";
            };
            stream = lib.mkOption {
              type = lib.types.enum [
                "stdout"
                "stderr"
              ];
              default = "stdout";
              description = "Which stream carries the linter's diagnostics when it does not write `{out}` / `{sarifOut}`. stderr lanes exist for tools that print annotations to stderr (sqruff github-annotation-native).";
            };
            fileStdin = lib.mkOption {
              type = lib.types.bool;
              default = false;
              description = "Run the command once per changed file with the file's bytes on stdin (`{file}` is the current file), filtering each run separately. For stdin-only linters (statix --stdin).";
            };
            mode = lib.mkOption {
              type = lib.types.enum [
                "added"
                "context"
                "file"
              ];
              default = "added";
              description = "Which findings survive reviewdog's filter: added lines only, added lines widened by the diff context, or every finding in a changed file.";
            };
            config = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = null;
              description = "Bundled default lint config (store path), substituted for `{config}` when no `configFile` candidate exists in the repository.";
            };
            configFile = lib.mkOption {
              type = lib.types.listOf lib.types.str;
              default = [ ];
              description = "Repository-relative lint config candidates, in priority order; the first that exists in the edited repository wins over the bundled `config`, so a project keeps its own style rules.";
            };
            env = lib.mkOption {
              type = lib.types.attrsOf lib.types.str;
              default = { };
              description = "Extra environment variables for the linter process.";
            };
          };
        }
      );
      default = [ ];
      description = ''
        Diff-scoped lint lanes projected into the harness diff-lint
        registry (separate from the per-edit tooling-check registry):
        the hook runs the declared SARIF linter on the repository's
        changed files and reports only the findings that land on
        changed lines. Report-only by contract.
      '';
    };
  };
}
