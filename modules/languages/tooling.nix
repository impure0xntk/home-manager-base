# Post-edit tooling declarations for every language module.
#
# Each language module declares its tree-sitter grammar explicitly
# under `my.home.languages.<lang>.tooling.treeSitter` (grammar package
# name; null opts out, and the harness default below derives it from
# the language name). The harness (modules/ai/harness/hooks.nix) only
# projects the declared lanes into the tooling-check registry and
# builds the grammar library from the declared package; a language
# whose declaration names a package that does not exist keeps the lane
# out silently, exactly like a missing tool. A language that needs a
# different grammar than its own name (shell uses the bash grammar)
# overrides the declaration on its side instead of special-casing the
# harness. The editor-side LSP declarations in each language module
# stay untouched: this registry feeds the agent hook lane (syntax
# blocks, diagnostics and format checks after an edit), not the editor.
#
# `{file}` in a command is replaced with the edited file's path at hook
# time; `{start}`/`{end}` (range formatters only) become the edited line
# range. `scope` is `range` (line ranges), `file` (whole-file rewrite) or
# `checkOnly` (report diffs, never write); languages whose formatter
# cannot scope a rewrite always use `checkOnly` with rewrite `checkOnly`.
#
# On top of each language's own `syntax` declaration the language
# module may declare a tree-sitter grammar (`treeSitter` below); the
# harness projects it into a generic parse lane and the runner fails
# the file when the parse tree carries ERROR or MISSING nodes. For a
# language with no parse-only compiler lane (Java needs a build for
# javac, but a single file can still be checked for collapse) that
# lane becomes the blocking syntax gate; for a language with its own
# deterministic checker it runs as a second, non-blocking signal.
# The default grammar name is the language name itself, so a language
# module that sets nothing still gets the lane; set `treeSitter = null`
# to opt out (for example a language whose files are not single files
# a grammar can parse alone).

{ lib, ... }:

let
  # Built per language by the genAttrs below, so the default can name
  # the directory being declared: a language module only overrides it
  # when its grammar differs from its own name (shell -> bash) or when
  # it opts out entirely. The type itself lives in tooling-type.nix so
  # grouped modules without a directory of their own (data) can declare
  # their child languages' tooling options from the same type.
  toolingTypeFor = import ./tooling-type.nix { inherit lib; };
  toolingDescription = ''
    Post-edit hook tooling (syntax, diagnostics, formatter, treeSitter)
    projected into the harness tooling-check registry. Set by the
    language module while the language is enabled; null keeps the
    language out of the hook lane. The option is generated per language
    directory (my.home.languages.<lang>.tooling) so it merges into the
    namespace the language module already opens for enable etc.
    Grouped modules without a directory of their own (data) declare
    their child languages' tooling options from the same type.
  '';
  # One subdirectory per language under modules/languages/; a new
  # folder gets its `tooling` option without touching this file. The
  # grouped data languages are excluded: data declares their tooling
  # options itself (see ./data/default.nix).
  languageNames = lib.attrNames (
    lib.filterAttrs (
      name: type: type == "directory" && !(lib.elem name [ "json" "toml" "yaml" "xml" ])
    ) (builtins.readDir ./.)
  );
in
{
  options.my.home.languages = lib.genAttrs languageNames (name: {
    tooling = lib.mkOption {
      type = lib.types.nullOr (toolingTypeFor name);
      default = null;
      description = toolingDescription;
    };
  });
}
