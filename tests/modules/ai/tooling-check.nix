# Post-edit tooling hook reflection: what is generated for each agent
# must run the same tooling-check package, and the packaged runner must
# embed the registry built from the enabled languages' declarations.
#
# - the common plugin (codex PostToolUse, goose AfterFileEdit) carries
#   the package on both events, and the goose matcher covers every
#   enabled language's extensions (a missing extension silently skips
#   that language on goose even though the registry has it);
# - the per-agent settings (jcode post_tool_feedback, qwen-code and
#   junie PostToolUse) route to the same package (zerostack is covered
#   by tests/modules/ai/zerostack.nix);
# - the packaged wrapper embeds the generated registry and script
#   paths, so a drift between hooks.nix projection and the runner
#   script fails here instead of at first edit;
# - the registry itself must carry the enabled languages'
#   syntax/diagnostics/formatter declarations with `{file}` intact, plus
#   the generic tree-sitter syntax lane the harness projects for every
#   language that has a tree-sitter-grammars package (blocking where the
#   language declares no syntax lane of its own, second and non-blocking
#   under `treeSitterSyntax` otherwise).
{
  config,
  lib,
  pkgs,
  ...
}:

let
  harness = config.my.home.ai.harness;
  toolingCheck = lib.getExe harness.hooks.toolingCheck.package;
  diffLintCheck = lib.getExe harness.hooks.diffLintCheck.package;
  diffLintCheckPostToolUse = lib.getExe harness.hooks.diffLintCheckPostToolUse.package;
  diffLintCheckFeedback = lib.getExe harness.hooks.diffLintCheckFeedback.package;

  hookCommands = entries: lib.flatten (map (entry: map (hook: hook.command) entry.hooks) entries);

  commonPlugin = harness.plugins."nixos-reactor-harness-for-all-agents"."hooks/hooks.json".hooks;
  commonPost = hookCommands (commonPlugin.PostToolUse or [ ]);
  commonAfter = hookCommands (commonPlugin.AfterFileEdit or [ ]);

  read = path: builtins.unsafeDiscardStringContext (builtins.readFile path);

  # Projects the same registry the runner consumes, from the evaluated
  # language tooling declarations instead of reading the built
  # registry file back: a generated store path is not readable in the
  # pure evaluation `nix flake check` runs. Mirrors hooks.nix,
  # including the generic tree-sitter lane, so a drift in either
  # projection fails here.
  treeSitterCli = lib.getExe pkgs.tree-sitter;
  treeSitterGrammarFor =
    grammarName:
    let
      attr = "tree-sitter-${grammarName}";
    in
    if pkgs ? tree-sitter-grammars && pkgs.tree-sitter-grammars ? ${attr} then
      pkgs.tree-sitter.withPlugins (_: [ pkgs.tree-sitter-grammars.${attr} ])
    else
      null;
  withTreeSitterSyntax =
    tooling:
    let
      grammarName = tooling.treeSitter or null;
      grammar = if grammarName == null then null else treeSitterGrammarFor grammarName;
    in
    if grammar == null then
      tooling
    else
      let
        lane = {
          command = [
            treeSitterCli
            "parse"
            "-q"
            "--lib-path"
            "${grammar}/${grammarName}.so"
            "{file}"
          ];
          blocking = !(tooling ? syntax) || (tooling.syntax or { }) == null;
        };
      in
      if tooling ? syntax && tooling.syntax != null then
        if (tooling.syntaxOnly or false) then
          tooling
        else
          tooling
          // {
            treeSitterSyntax = lane // {
              blocking = false;
            };
          }
      else
        tooling // { syntax = lane; };
  withSyntaxOnly =
    tooling:
    if (tooling.syntaxOnly or false) then
      {
        inherit (tooling) extensions;
      }
      // lib.optionalAttrs (tooling ? syntax && tooling.syntax != null) { inherit (tooling) syntax; }
      // {
        syntaxOnly = true;
      }
    else
      tooling;
  languageToolings = lib.filterAttrs (_: v: v != null) (
    lib.mapAttrs (
      _: tooling:
      let
        projected =
          if tooling == null then
            null
          else
            lib.filterAttrs (n: v: v != null && n != "treeSitter") (withSyntaxOnly tooling);
      in
      if projected == null then
        null
      else
        lib.filterAttrs (n: v: n != "syntaxOnly") (
          withTreeSitterSyntax (projected // { treeSitter = tooling.treeSitter or null; })
        )
    ) (lib.mapAttrs (_: lang: lang.tooling or null) config.my.home.languages)
  );
  registry = {
    languages = languageToolings;
  };

  hasLanguage = name: builtins.hasAttr name registry.languages;
  lang = name: registry.languages.${name} or { };
  commandsOf =
    entry:
    (entry.syntax.command or [ ])
    ++ ((entry.treeSitterSyntax or { }).command or [ ])
    ++ lib.flatten (map (d: d.command) (entry.diagnostics or [ ]))
    ++ ((entry.formatter or { }).command or [ ]);
  hasTreeSitterLane =
    name:
    (
      lang name ? syntax && lib.any (c: lib.hasInfix "tree-sitter" c) ((lang name).syntax.command or [ ])
    )
    || (lang name ? treeSitterSyntax);
  isTreeSitterSyntax =
    entry: lib.any (c: lib.hasInfix "tree-sitter" c) (((entry.syntax or { }).command or [ ]));
  hasFilePlaceholder = name: lib.any (c: lib.hasInfix "{file}" c) (commandsOf (lang name));

  # Which tree-sitter grammar each language resolves to, read off the
  # `--lib-path <...>/<grammar>.so` element of the projected lane,
  # where the lane is `syntax` for languages without their own checker
  # and `treeSitterSyntax` everywhere else. Pinning the grammar name
  # (not just that some lane exists) catches the two selection bugs
  # this lane is prone to: the language name used verbatim for shell,
  # which would resolve to the nonexistent tree-sitter-shell grammar
  # and silently drop the lane, and a default that stops deriving
  # from the language name for the languages that set nothing.
  treeSitterCommandOf =
    name:
    let
      e = lang name;
    in
    if e ? treeSitterSyntax then e.treeSitterSyntax.command or [ ] else e.syntax.command or [ ];
  treeSitterGrammarOf =
    name:
    let
      cmd = treeSitterCommandOf name;
      libPath = lib.findFirst (c: lib.hasSuffix ".so" c) "" cmd;
    in
    if libPath == "" then null else lib.removeSuffix ".so" (builtins.baseNameOf libPath);
  expectedGrammars = {
    java = "java";
    json = "json";
    toml = "toml";
    yaml = "yaml";
    xml = "xml";
    nix = "nix";
    python = "python";
    shell = "bash";
    markdown = "markdown";
    sql = "sql";
  };
  selectsExpectedGrammar =
    name: expectedGrammars ? ${name} && treeSitterGrammarOf name == expectedGrammars.${name};
  declaredTreeSitter = name: (config.my.home.languages.${name}.tooling or { }).treeSitter or null;

  jcodeSettings = builtins.fromTOML (read config.xdg.configFile."jcode/config.toml.orig".source);
  jcodeHooks = jcodeSettings.hooks or { };
  jcodeFeedback = jcodeHooks.post_tool_feedback or [ ];
  jcodeFeedbackList = if lib.isList jcodeFeedback then jcodeFeedback else [ jcodeFeedback ];
  runsFeedback = lib.any (c: lib.hasInfix "tooling-check" c) jcodeFeedbackList;

  qwenSettings = builtins.fromJSON (read config.xdg.configFile."qwen/settings.json".source);
  qwenPost = lib.flatten (
    map (e: map (h: h.command) e.hooks) ((qwenSettings.hooks or { }).PostToolUse or [ ])
  );

  junieSettings = builtins.fromJSON (read config.xdg.configFile."junie/config.json".source);
  juniePost = lib.flatten (
    map (e: map (h: h.command) e.hooks) ((junieSettings.hooks or { }).PostToolUse or [ ])
  );

  # goose AfterFileEdit entries carry a `matcher` regex over file
  # extensions; the tooling-check entry must exist and its matcher must
  # cover every enabled language's extensions.
  gooseEntries = commonPlugin.AfterFileEdit or [ ];
  toolingGooseEntries = lib.filter (
    entry: lib.elem toolingCheck (map (h: h.command) (entry.hooks or [ ]))
  ) gooseEntries;
  gooseMatcher =
    if toolingGooseEntries == [ ] then "" else (lib.head toolingGooseEntries).matcher or "";
  enabledExtensions = lib.unique (
    lib.concatMap (lang: (lang.extensions or [ ])) (lib.attrValues registry.languages)
  );
  matcherCovers = ext: gooseMatcher != "" && lib.hasInfix (lib.removePrefix "." ext) gooseMatcher;

  toolingWrapper = builtins.readFile (harness.hooks.toolingCheck.package + "/bin/tooling-check");
  diffLintWrapper = builtins.readFile (harness.hooks.diffLintCheck.package + "/bin/diff-lint-check");
  diffLintPostToolUseWrapper = builtins.readFile (
    harness.hooks.diffLintCheckPostToolUse.package + "/bin/diff-lint-check-posttooluse"
  );
  diffLintFeedbackWrapper = builtins.readFile (
    harness.hooks.diffLintCheckFeedback.package + "/bin/diff-lint-check-feedback"
  );

  # The projected diff-lint registry, mirrors hooks.nix: one lane per
  # declared diffLint entry, named <lang>-<index>, independent of
  # syntaxOnly (python is syntaxOnly in this test but declares no
  # diffLint; java declares one and must keep it).
  diffLintLanes =
    lib.concatMapAttrs
      (
        lang: tooling:
        lib.listToAttrs (
          lib.imap0 (
            index: lane:
            lib.nameValuePair "${lang}-${toString index}" (
              lib.filterAttrs (_: v: v != null && v != [ ] && v != { }) lane
            )
          ) (tooling.diffLint or [ ])
        )
      )
      (
        lib.filterAttrs (_: tooling: tooling != null && (tooling.diffLint or [ ]) != [ ]) (
          lib.mapAttrs (_: lang: lang.tooling or null) config.my.home.languages
        )
      );
  javaDiffLane = diffLintLanes.java-0 or { };
  javaPmdDiffLane = diffLintLanes.java-1 or { };
  javaDiffLanesPresent = diffLintLanes ? java-0;
  javaDiffCommand = javaDiffLane.command or [ ];
  javaPmdCommand = javaPmdDiffLane.command or [ ];
in
{
  config = {
    my.home.ai.harness.enable = true;
    my.home.ai.jcode.enable = true;
    my.home.ai.codex.enable = true;
    my.home.ai.goose.enable = true;
    my.home.ai.qwen-code.enable = true;
    my.home.ai.junie.enable = true;
    my.home.languages.java.enable = true;
    my.home.languages.nix.enable = true;
    my.home.languages.python.enable = true;
    my.home.languages.shell.enable = true;
    my.home.languages.markdown.enable = true;
    my.home.languages.data = {
      enable = true;
      json.enable = true;
      toml.enable = true;
      yaml.enable = true;
      xml.enable = true;
    };
    my.home.languages.sql.enable = true;
    # syntaxOnly suppresses every non-syntax lane for this language:
    # python normally declares a check-only formatter and the harness
    # adds a tree-sitter second signal, both must drop from the
    # registry while the syntax lane (and blocking tree-sitter gate
    # where the language has no syntax lane of its own) remains.
    my.home.languages.python.tooling.syntaxOnly = true;

    assertions = [
      {
        assertion = lib.elem toolingCheck commonPost;
        message = "common plugin must run tooling-check on PostToolUse (codex).";
      }
      {
        assertion = lib.elem toolingCheck commonAfter;
        message = "common plugin must run tooling-check on AfterFileEdit (goose).";
      }
      {
        assertion = runsFeedback;
        message = "jcode must route post_tool_feedback to tooling-check.";
      }
      {
        assertion = qwenPost != [ ] -> lib.elem toolingCheck qwenPost;
        message = "qwen-code must run tooling-check on PostToolUse when wired.";
      }
      {
        assertion = juniePost != [ ] -> lib.elem toolingCheck juniePost;
        message = "junie must run tooling-check on PostToolUse when wired.";
      }
      {
        assertion = toolingGooseEntries != [ ];
        message = "common plugin must carry a tooling-check AfterFileEdit entry for goose.";
      }
      {
        assertion = lib.all matcherCovers enabledExtensions;
        message = "goose AfterFileEdit matcher must cover every enabled language extension (${lib.concatStringsSep "," enabledExtensions}).";
      }
      {
        assertion =
          lib.hasInfix "tooling-registry.json" toolingWrapper
          && lib.hasInfix "tooling-check.py" toolingWrapper;
        message = "the packaged tooling-check wrapper must embed the generated registry and runner script.";
      }
      {
        assertion = lib.all (name: (registry.languages.${name}.extensions or [ ]) != [ ]) (
          lib.attrNames registry.languages
        );
        message = "every language in the tooling registry must declare at least one extension.";
      }
      {
        assertion =
          hasLanguage "python"
          && (lang "python" ? syntax)
          && !(lang "python" ? formatter)
          && !(lang "python" ? treeSitterSyntax);
        message = "syntaxOnly must keep the syntax lane and drop formatter and tree-sitter second signal.";
      }
      {
        assertion = hasLanguage "python" && ((lang "python").diagnostics or [ ]) == [ ];
        message = "syntaxOnly must drop diagnostics lanes.";
      }
      {
        assertion =
          hasLanguage "nix"
          && (lang "nix" ? syntax)
          && lib.any (c: lib.hasSuffix "nix-instantiate" c) (lang "nix").syntax.command
          && !(lang "nix" ? formatter);
        message = "nix tooling must declare a nix-instantiate parse-only syntax lane (the `nix` multicall has no `instantiate` subcommand); formatting has no diff lane (nixfmt --check emits no diff), so there is no whole-file formatter.";
      }
      {
        assertion = hasLanguage "python" && (lang "python" ? syntax);
        message = "python tooling must declare a syntax lane (kept under syntaxOnly).";
      }
      {
        assertion = hasLanguage "shell" && (lang "shell" ? syntax);
        message = "shell tooling must declare a bash -n syntax lane.";
      }
      {
        assertion =
          hasLanguage "markdown"
          && (lang "markdown").diagnostics or [ ] == [ ]
          && !(lang "markdown" ? formatter)
          && (diffLintLanes.markdown-0 or { }).mode == "added";
        message = "markdown tooling must be diff-scoped only (rumdl SARIF lane, no whole-file diagnostics or formatter).";
      }
      {
        assertion =
          hasLanguage "sql"
          && (lang "sql").diagnostics or [ ] == [ ]
          && !(lang "sql" ? formatter)
          && (diffLintLanes.sql-0 or { }).stream == "stderr";
        message = "sql tooling must be a diff-scoped sqruff lane reading stderr (github-annotation), never an auto-fix.";
      }
      {
        assertion =
          hasLanguage "json"
          && (lang "json" ? syntax)
          && (lang "json" ? treeSitterSyntax)
          && !(lang "json" ? formatter);
        message = "json tooling must declare a jq syntax lane and keep tree-sitter as the second signal.";
      }
      {
        assertion =
          hasLanguage "toml"
          && (lang "toml" ? syntax)
          && ((lang "toml").diagnostics or [ ]) == [ ]
          && !(lang "toml" ? formatter)
          && (diffLintLanes.toml-0 or { }).format == "diff"
          && (diffLintLanes.toml-0 or { }).mode == "added"
          && lib.hasInfix "taplo-diff" (
            lib.concatStringsSep " " (diffLintLanes.toml-0 or { }).command or [ ]
          );
        message = "toml tooling must declare a taplo syntax lane and a diff-scoped taplo format lane (no whole-file formatter or diagnostics).";
      }
      {
        assertion =
          hasLanguage "yaml"
          && (lang "yaml" ? syntax)
          && (lang "yaml").diagnostics or [ ] == [ ]
          && !(lang "yaml" ? formatter)
          && (diffLintLanes.yaml-0 or { }).format == "yamllint";
        message = "yaml tooling must declare a yq syntax lane and a diff-scoped yamllint lane.";
      }
      {
        assertion = hasLanguage "xml" && (lang "xml" ? syntax) && !(lang "xml" ? formatter);
        message = "xml tooling must declare an xmllint syntax lane; xmllint has no diff mode, so there is no formatter lane.";
      }
      {
        # python is syntaxOnly in this test, so it carries no tree-sitter lane.
        assertion = lib.all hasTreeSitterLane [
          "java"
          "json"
          "toml"
          "yaml"
          "xml"
          "nix"
          "shell"
          "markdown"
          "sql"
        ];
        message = "every enabled language with a grammar package must carry a tree-sitter syntax lane.";
      }
      {
        assertion = lib.all selectsExpectedGrammar [
          "java"
          "json"
          "toml"
          "yaml"
          "xml"
          "nix"
          "shell"
          "markdown"
          "sql"
        ];
        message = "each enabled language must project its expected tree-sitter grammar (shell -> bash, the rest by language name).";
      }
      {
        assertion =
          let
            defaults = lib.filterAttrs (n: _: declaredTreeSitter n != null) (
              lib.removeAttrs expectedGrammars [ "shell" ]
            );
          in
          lib.all (n: declaredTreeSitter n == n) (lib.attrNames defaults);
        message = "languages that set no treeSitter must resolve to the default derived from the language name.";
      }
      {
        assertion = declaredTreeSitter "shell" == "bash";
        message = "shell must override the default grammar with bash, since no tree-sitter-shell grammar exists.";
      }
      {
        assertion = (lang "nix" ? treeSitterSyntax) && !(lang "nix").treeSitterSyntax.blocking;
        message = "nix keeps its own syntax lane; tree-sitter must be the non-blocking second signal.";
      }
      {
        assertion =
          (lang "markdown" ? syntax)
          && (lang "markdown").syntax.blocking
          && isTreeSitterSyntax (lang "markdown");
        message = "markdown has no syntax lane of its own, so tree-sitter must be its blocking syntax gate.";
      }
      {
        assertion =
          hasLanguage "java" && !(lang "java" ? formatter) && ((lang "java").diagnostics or [ ]) == [ ];
        message = "java, when enabled, must carry no whole-file formatter or diagnostics (diff-scoped lanes only; nothing auto-rewrites).";
      }
      {
        assertion = lib.all hasFilePlaceholder [
          "java"
          "json"
          "toml"
          "yaml"
          "xml"
          "nix"
          "python"
          "shell"
          "markdown"
          "sql"
        ];
        message = "every enabled language lane must keep the {file} placeholder for hook-time substitution.";
      }
      {
        assertion = lib.elem diffLintCheckPostToolUse commonPost;
        message = "common plugin must run the diff-lint PostToolUse adapter on PostToolUse (codex).";
      }
      {
        assertion =
          lib.hasInfix "diff-lint-registry.json" diffLintWrapper
          && lib.hasInfix "diff-lint-check.py" diffLintWrapper
          && lib.hasInfix "reviewdog" diffLintWrapper
          && !lib.hasInfix "diff-lint-filter.py" diffLintWrapper
          && !lib.hasInfix "JCODE_HOOK" diffLintWrapper;
        message = "the packaged diff-lint-check wrapper must embed the generated registry and the runner, pass the nixpkgs reviewdog binary, carry no custom filter script, and stay agent-independent (no JCODE_* env reads in the generic runner).";
      }
      {
        assertion =
          lib.hasInfix "diff-lint-check" diffLintPostToolUseWrapper
          && lib.hasInfix "additionalContext" diffLintPostToolUseWrapper;
        message = "the PostToolUse adapter must carry the generic runner's report as additionalContext.";
      }
      {
        assertion = lib.hasInfix "JCODE_HOOK_CWD" diffLintFeedbackWrapper;
        message = "the feedback adapter must resolve the session directory from JCODE_HOOK_CWD.";
      }
      {
        assertion =
          javaDiffLanesPresent
          && (javaDiffLane.mode or null) == "added"
          && lib.any (c: lib.hasSuffix "checkstyle" c) javaDiffCommand
          && lib.any (c: c == "sarif") javaDiffCommand
          && lib.any (c: c == "{files}") javaDiffCommand
          && lib.any (c: c == "{config}") javaDiffCommand
          && (javaDiffLane.config or null) != null;
        message = "java must declare a diff-scoped checkstyle SARIF lane (added mode, {files}/{config} placeholders, bundled config).";
      }
      {
        assertion =
          (javaPmdDiffLane.mode or null) == "added"
          && lib.any (c: lib.hasSuffix "pmd" c) javaPmdCommand
          && lib.any (c: c == "check") javaPmdCommand
          && lib.any (c: c == "category/java/bestpractices.xml") javaPmdCommand
          && lib.any (c: c == "sarif") javaPmdCommand
          && lib.any (c: c == "{files}") javaPmdCommand
          && lib.any (c: c == "--no-cache") javaPmdCommand
          && !lib.elem "--apply" javaPmdCommand;
        message = "java must declare a report-only diff-scoped PMD SARIF lane (added mode, bestpractices ruleset, no cache, never an auto-fix).";
      }
      {
        # python is syntaxOnly in this test: its tooling-check lanes
        # drop, but a diffLint lane (none declared here) would survive;
        # java's lane surviving proves the projection is independent.
        assertion = javaDiffLanesPresent && !(lang "java" ? formatter);
        message = "syntaxOnly must not drop java diff-lint lanes (projection independent of the tooling-check registry).";
      }
      {
        assertion =
          (diffLintLanes.python-0 or { }).mode == "added"
          && lib.any (c: c == "--output-format=sarif") ((diffLintLanes.python-0 or { }).command or [ ])
          && (diffLintLanes.python-1 or { }).format == "diff";
        message = "python must declare diff-scoped ruff SARIF and ruff format diff lanes even under syntaxOnly.";
      }
      {
        assertion =
          (diffLintLanes.shell-0 or { }).format == "checkstyle"
          && (diffLintLanes.shell-1 or { }).format == "diff"
          && (diffLintLanes.nix-0 or { }).errorformat == "%f>%l:%c:%t:%*[^:]:%m"
          && lib.any (c: c == "{files}") ((diffLintLanes.nix-0 or { }).command or [ ]);
        message = "shell must declare checkstyle and shfmt diff lanes; nix must declare a statix errfmt lane over {files}.";
      }
    ];
  };
}
