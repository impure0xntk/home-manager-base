# Hook scripts shared by codex and goose, one packaged script per event.
#
# retrieval-redirect is the PreToolUse hook that keeps both agents off raw
# read/grep calls. codegraph is already registered with both agents as MCP
# servers (see mcp.nix), so a raw cat/rg spends context on a weaker answer
# than the index returns with line numbers and call paths attached. Both
# agents speak the Claude hook dialect, so one script serves both: only the
# tool name in each plugin's matcher differs, and the script judges the
# leading command fragment instead of the tool name.
#
# refresh-index is the SessionStart counterpart: it runs the refresh command
# only where the index already governs the working directory the session was
# started in.
#
# mcpfs-tools is the other SessionStart hook: it reads the already-mounted
# mcpfs tree (a host-side systemd user service owns the mount, see
# modules/mcp/mcpfs.nix) and prints the one-line tool list enumerated from
# each mount's tools directory, so a session starts knowing which tools
# exist. Missing mount, empty answer: stdout stays empty and the session
# is unaffected.
#
# tooling-check is the PostToolUse counterpart: language modules declare
# syntax/diagnostics/formatter lanes under my.home.languages.<lang>.tooling
# (types in modules/languages/tooling.nix, declarations in each language
# module), and this module only projects the enabled ones into a registry
# JSON the runner reads. A syntax failure blocks the edit flow; diagnostics
# and format checks are reported without blocking; only range formatters
# (Java) rewrite, and only the edited lines.
#
# diff-lint-check is the repository-scoped sibling: languages declare
# SARIF linter lanes under my.home.languages.<lang>.tooling.diffLint
# (types in modules/languages/tooling-type.nix), and this module only
# projects them into a second registry. The generic runner
# (hooks/diff-lint-check.py) is agent-independent: it re-derives the
# change set from Git on every run (staged, unstaged, untracked), runs
# each linter on the changed files only, and lets reviewdog (nixpkgs)
# keep only the findings on changed lines, so a large codebase's
# pre-existing violations never surface. It prints plain
# text (or JSON/SARIF with --format) on stdout and exits 0 when there
# is nothing to report, 1 with findings, 2 on a usage error; a missing
# linter or a non-repository directory skips the lane silently with
# exit 0. Unlike the tooling-check registry, syntaxOnly does not drop
# diff-scoped lanes - they are exactly the findings a syntaxOnly
# language can still safely receive. The agent modules below wrap the
# generic runner into each agent's hook dialect (PostToolUse
# additionalContext, jcode feedback text, fx payload echo); that
# adaptation lives with the agents, never in the runner.
#
# The scripts under hooks/ are packaged here so both agent modules point at a
# single store path. `writeShellApplication` prepends its runtimeInputs to an
# inherited PATH, so anything a script shells out to has to be declared there:
# a hook that finds its own tools only by luck of the launching agent's
# environment works in a login shell and drops the prompt or the tool input in
# a hook process, which is the only shape a hook is ever run in.

{
  config,
  lib,
  pkgs,
  ...
}:

let
  # Every language under my.home.languages contributes its declared
  # tooling (null while disabled or undeclared); the per-language
  # `tooling` options themselves are generated in
  # modules/languages/tooling.nix, so a new language needs no edit here.
  #
  # On top of the declared lanes the registry gains one tree-sitter
  # syntax lane per language that declares a grammar under
  # `my.home.languages.<lang>.tooling.treeSitter` (the grammar package
  # suffix under pkgs.tree-sitter-grammars): the official CLI parses
  # the edited file with the grammar library built from that package
  # (`tree-sitter parse -q --lib-path <lib>.so {file}`). The CLI exits
  # non-zero when the tree carries ERROR/MISSING nodes, so a language
  # with no parse-only lane of its own (Java needs a build for javac,
  # but a single file can still be checked for collapse) gets a
  # blocking syntax gate via `syntax`, while a language that declares
  # its own syntax lane keeps that deterministic checker as the primary
  # gate and tree-sitter runs as a second, non-blocking signal under
  # `treeSitterSyntax`. A language that declares no grammar
  # (`treeSitter = null`) or names a package that does not exist skips
  # the lane silently, exactly like a missing tool does; which grammar
  # a language uses is the language module's declaration, never this
  # file's guess.
  #
  # The CLI is passed by absolute store path on purpose: the global
  # tree-sitter config the user keeps for the editor may point at
  # other parser directories, and `--lib-path` pins the exact grammar
  # the registry was built from.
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
  # syntaxOnly (per-language opt-out in tooling-type.nix): keep only
  # the syntax lane. When the language declares no syntax lane of its
  # own the generic tree-sitter gate below still applies as the
  # blocking syntax check; the second signal and every other lane
  # (diagnostics, formatter including rewrites) are dropped.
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
  toolingRegistry = pkgs.writeText "tooling-registry.json" (
    builtins.toJSON { languages = languageToolings; }
  );
  toolingCheckScript = pkgs.writeText "tooling-check.py" (builtins.readFile ./hooks/tooling-check.py);
  toolingCheck = pkgs.writeShellApplication {
    name = "tooling-check";
    text = ''
      exec ${lib.getExe pkgs.python3} ${toolingCheckScript} ${toolingRegistry} "$@"
    '';
    runtimeInputs = [
      pkgs.coreutils
      pkgs.git
    ];
  };
  # Diff-scoped lint registry: one lane per declared diffLint entry,
  # named <lang>-<index> so a language can declare several linters.
  # The projection is deliberately independent of tooling-check's
  # syntaxOnly filtering: a language that opts out of whole-file
  # diagnostics/formatting still receives changed-line findings.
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
        # config.my.home.languages values are the per-language option
        # sets; the declared lanes live under their `tooling` option,
        # exactly as languageToolings maps them above.
        lib.filterAttrs (_: tooling: tooling != null && (tooling.diffLint or [ ]) != [ ]) (
          lib.mapAttrs (_: lang: lang.tooling or null) config.my.home.languages
        )
      );
  diffLintRegistry = pkgs.writeText "diff-lint-registry.json" (
    builtins.toJSON { lanes = diffLintLanes; }
  );
  diffLintCheckScript = pkgs.writeText "diff-lint-check.py" (
    builtins.readFile ./hooks/diff-lint-check.py
  );
  diffLintCheck = pkgs.writeShellApplication {
    name = "diff-lint-check";
    text = ''
      exec ${lib.getExe pkgs.python3} ${diffLintCheckScript} ${diffLintRegistry} --reviewdog ${lib.getExe pkgs.reviewdog} "$@"
    '';
    runtimeInputs = [
      pkgs.coreutils
      pkgs.git
      pkgs.reviewdog
    ];
  };
  # Agent-dialect adapters route the generic runner's plain-text
  # report into each hook shape without teaching the runner about
  # agents: the Claude-dialect PostToolUse hooks (common plugin,
  # qwen-code, junie, zerostack) carry it as additionalContext, and
  # jcode's post_tool_feedback takes it as plain stdout text. Both are
  # thin shells over diffLintCheck; fx keeps its own stdin-echo
  # wrapper in modules/ai/agents/fx.nix because it ignores stderr and
  # needs the payload file path only as a working directory.
  diffLintCheckPostToolUse = pkgs.writeShellApplication {
    name = "diff-lint-check-posttooluse";
    text = ''
      payload=$(cat)
      cwd=$(printf '%s' "$payload" | ${pkgs.jq}/bin/jq -r '.cwd // .working_dir // "."' 2>/dev/null || echo .)
      # Resolve the edited file's own repository (a submodule included)
      # so the runner lints there, not in the superproject whose diff
      # only carries the submodule pointer.
      target=$(printf '%s' "$payload" | ${pkgs.jq}/bin/jq -r '([.. | objects | (.file_path // .path // .filePath // empty)] + [.. | strings | capture("^\\*\\*\\* (?:Add|Update|Delete) File: (?<f>.+)"; "m")?.f // empty]) | first // empty' 2>/dev/null)
      if [ -n "$target" ]; then
        case "$target" in
          /*) ;;
          *) target="$cwd/$target" ;;
        esac
        report=$(${lib.getExe diffLintCheck} --repo "$cwd" --targets "$target" 2>/dev/null) || true
      else
        report=$(${lib.getExe diffLintCheck} --repo "$cwd" 2>/dev/null) || true
      fi
      [ -n "$report" ] || exit 0
      ${pkgs.jq}/bin/jq -cn --arg context "$report" '{hookSpecificOutput: {hookEventName: "PostToolUse", additionalContext: $context}}'
    '';
    runtimeInputs = [
      pkgs.coreutils
      pkgs.jq
    ];
  };
  diffLintCheckFeedback = pkgs.writeShellApplication {
    name = "diff-lint-check-feedback";
    text = ''
      # jcode post_tool_feedback: stdin is the bare tool input, which
      # carries no cwd; JCODE_HOOK_CWD (when the harness sets it) is
      # the working directory, and the current directory is the
      # fallback the generic runner already defaults to. The edited
      # file (stdin file_path, else JCODE_HOOK_TOUCHED_PATHS) picks its
      # own repository, so a submodule edit is linted there instead of
      # in the superproject that only carries its pointer.
      cwd="''${JCODE_HOOK_CWD:-.}"
      target=$(cat | ${pkgs.jq}/bin/jq -r '([.. | objects | (.file_path // .path // .filePath // empty)] + [.. | strings | capture("^\\*\\*\\* (?:Add|Update|Delete) File: (?<f>.+)"; "m")?.f // empty]) | first // empty' 2>/dev/null)
      if [ -z "$target" ]; then
        target=$(printf '%s' "''${JCODE_HOOK_TOUCHED_PATHS:-}" | head -n 1)
      fi
      if [ -n "$target" ]; then
        case "$target" in
          /*) ;;
          *) target="$cwd/$target" ;;
        esac
        ${lib.getExe diffLintCheck} --repo "$cwd" --targets "$target" "$@" || true
      else
        ${lib.getExe diffLintCheck} --repo "$cwd" "$@" || true
      fi
    '';
    runtimeInputs = [ pkgs.coreutils pkgs.jq ];
  };
in
{
  options.my.home.ai.harness.hooks = {
    retrievalRedirect = {
      package = lib.mkOption {
        type = lib.types.package;
        readOnly = true;
        default = pkgs.writeShellApplication {
          name = "retrieval-redirect";
          text = lib.removePrefix "#!/usr/bin/env bash\n" (builtins.readFile ./hooks/redirect-read-grep.sh);
          runtimeInputs = [
            pkgs.jq
            pkgs.coreutils
          ];
        };
        defaultText = lib.literalExpression ''pkgs.writeShellApplication { name = "retrieval-redirect"; ... }'';
        description = ''
          PreToolUse hook that denies read/grep-shaped tool calls and names the
          codegraph MCP tool to call instead. Anything the hook does
          not recognise, including searches confined to a single non-source file,
          passes through as an empty object, so it never becomes the reason a
          task stalls.
        '';
      };
    };

    refreshIndex = {
      package = lib.mkOption {
        type = lib.types.package;
        readOnly = true;
        default = pkgs.writeShellApplication {
          name = "refresh-index";
          text = lib.removePrefix "#!/usr/bin/env bash\n" (builtins.readFile ./hooks/refresh-index.sh);
          runtimeInputs = [ pkgs.coreutils ];
        };
        defaultText = lib.literalExpression ''pkgs.writeShellApplication { name = "refresh-index"; ... }'';
        description = ''
          SessionStart hook wrapper that runs its command only when the index
          named by the first argument (the tool's own marker directory, resolved
          by walking up from the session's working directory) already covers the
          session. Skips otherwise, so an un-indexed tree pays no scan cost and
          never gets an index silently created under it.
        '';
      };
    };

    fenceAudit = {
      package = lib.mkOption {
        type = lib.types.package;
        readOnly = true;
        default = pkgs.writeShellApplication {
          name = "fence-audit";
          text = lib.removePrefix "#!/usr/bin/env bash\n" (builtins.readFile ./hooks/fence-audit.sh);
          runtimeInputs = [
            pkgs.jq
            pkgs.coreutils
            pkgs.fence
          ];
        };
        defaultText = lib.literalExpression ''pkgs.writeShellApplication { name = "fence-audit"; ... }'';
        description = ''
          PreToolUse hook asks fence the same command question its
          sandbox profile already answers at runtime, so an agent that
          never enters a fence session still meets the command deny
          list. The command is normalised first: fence matches a rule
          as a literal prefix, so `rtk`, `rtk proxy`, `RTK_DISABLED=1`,
          `env`, `command` and `exec` are peeled off or the harness
          becomes a bypass of the policy it enforces.

          Deny answers carry fence's own reason. A fence that cannot be
          run, or whose settings do not load, is answered allow: this
          hook must not become the reason a session stalls.
        '';
      };
    };

    codexPreTool = {
      package = lib.mkOption {
        type = lib.types.package;
        readOnly = true;
        default = pkgs.writeShellApplication {
          name = "codex-pre-tool";
          text = lib.removePrefix "#!/usr/bin/env bash\n" (builtins.readFile ./hooks/codex-pre-tool.sh);
          runtimeInputs = [
            pkgs.jq
            pkgs.coreutils
          ];
        };
        defaultText = lib.literalExpression ''pkgs.writeShellApplication { name = "codex-pre-tool"; ... }'';
        description = ''
          Codex PreToolUse hook that runs the rtk command rewrite and
          the fence command audit in ONE process, in that order.
          Codex executes every matching command hook for an event in
          parallel, so splitting the rewrite and the audit across two
          hooks could never guarantee the audit judged the rewritten
          command; here the audit sees the exact string codex will run,
          and a fence deny wins over the rewrite (no `allow` added).
          The rewrite gains `allow` only when rtk carried no explicit
          `permissionDecision` of its own, so a deny/ask from rtk is
          never rewritten. Arguments are `<rtk-binary>` and, when the
          sandbox is enabled, `<fence-audit-binary>`.
        '';
      };
    };

    translatePrompt = {
      package = lib.mkOption {
        type = lib.types.package;
        readOnly = true;
        default = pkgs.writeShellApplication {
          name = "translate-prompt";
          text = lib.removePrefix "#!/usr/bin/env bash\n" (builtins.readFile ./hooks/translate-prompt.sh);
          runtimeInputs = [
            pkgs.jq
            pkgs.coreutils
            pkgs.translate-shell
          ];
        };
        defaultText = lib.literalExpression ''pkgs.writeShellApplication { name = "translate-prompt"; ... }'';
        description = ''
          UserPromptSubmit hook wrapper that translates the prompt using an external tool
          (e.g., Google Translate). The translation is done by running a command
          that reads the prompt from standard input, translates it to English,
          and writes the translated prompt back to standard output. This hook can be
          used to automatically translate prompts before they are submitted for
          processing.
        '';
      };
    };

    toolingCheck = {
      package = lib.mkOption {
        type = lib.types.package;
        readOnly = true;
        default = toolingCheck;
        defaultText = lib.literalExpression ''pkgs.writeShellApplication { name = "tooling-check"; ... }'';
        description = ''
          PostToolUse hook that verifies the just-edited file with the
          enabled languages' declared tools: a parse-only syntax check
          (deterministic block `decision` on failure), diagnostics
          (reported on stderr, never blocking) and a formatter lane
          (range rewrite for Java, diff-only check for the rest). The
          registry projects my.home.languages.<lang>.tooling from the
          enabled language modules; a missing tool, timeout or exception
          skips that lane, and the exit code is always 0.
        '';
      };
    };

    diffLintCheck = {
      package = lib.mkOption {
        type = lib.types.package;
        readOnly = true;
        default = diffLintCheck;
        defaultText = lib.literalExpression ''pkgs.writeShellApplication { name = "diff-lint-check"; ... }'';
        description = ''
          Generic, agent-independent runner for each enabled language's
          diff-scoped SARIF linter lanes
          (my.home.languages.<lang>.tooling.diffLint): runs the linters
          on the files changed against HEAD (staged, unstaged and
          untracked), lets reviewdog keep only the findings on changed
          lines, and prints survivors as plain text on
          stdout (`--format json|sarif` for machine shapes). It knows
          nothing about agents or hook payloads; the per-agent dialect
          adapters below (diffLintCheckPostToolUse,
          diffLintCheckFeedback) and fx's own wrapper carry its report
          into each hook. Exit 0 = nothing to report (or lane skipped:
          missing linter, non-repository), 1 = findings reported,
          2 = usage error. syntaxOnly languages keep their diff lanes.
        '';
      };
    };

    diffLintCheckPostToolUse = {
      package = lib.mkOption {
        type = lib.types.package;
        readOnly = true;
        default = diffLintCheckPostToolUse;
        defaultText = lib.literalExpression ''pkgs.writeShellApplication { name = "diff-lint-check-posttooluse"; ... }'';
        description = ''
          Claude-dialect PostToolUse adapter over diffLintCheck: reads
          the payload's cwd, runs the generic runner there, and carries
          survivors back as additionalContext on stdout. Silent and
          exit 0 when there is nothing to report, so the hook never
          blocks the edit flow on a lint lane.
        '';
      };
    };

    diffLintCheckFeedback = {
      package = lib.mkOption {
        type = lib.types.package;
        readOnly = true;
        default = diffLintCheckFeedback;
        defaultText = lib.literalExpression ''pkgs.writeShellApplication { name = "diff-lint-check-feedback"; ... }'';
        description = ''
          jcode post_tool_feedback adapter over diffLintCheck: plain
          text on stdout for the session working directory
          ($JCODE_HOOK_CWD when set, else the current directory).
          Always exit 0, so a lint finding never breaks the feedback
          channel.
        '';
      };
    };

    mcpfsTools = {
      package = lib.mkOption {
        type = lib.types.package;
        readOnly = true;
        default = pkgs.writeShellApplication {
          name = "mcpfs-tools";
          text = lib.removePrefix "#!/usr/bin/env bash\n" (builtins.readFile ./hooks/mcpfs-tools.sh);
          runtimeInputs = [
            pkgs.coreutils
            pkgs.gawk
            pkgs.gnugrep
          ];
        };
        defaultText = lib.literalExpression ''pkgs.writeShellApplication { name = "mcpfs-tools"; ... }'';
        description = ''
          SessionStart hook that prints the one-line MCP tool list of each
          already-mounted mcpfs surface (hub groups and core backends),
          enumerated from the mount's tools directory. Arguments are
          `<mount-root> <wait-seconds> <server>...`. A missing or slow mount
          yields empty stdout, so the hook never stalls or fails a session.
          The mount itself is owned by the systemd user services that
          `modules/mcp/mcpfs-mount.nix` generates from the published
          mounts, never by this hook.
        '';
      };
      # Server names the SessionStart hook is handed, in mount order: hub
      # group names plus the enabled harness core backends
      # (`harness.mcpServers` would-be children) mounted under the same
      # root. `mcpfs.nix` owns both lists, so consumers splice this in
      # instead of re-deriving the mount root or server names.
      # SessionStart command line the agents splice in. Derived here from
      # the published mcpfs mounts (`my.home.mcp.mcpfs.mounts`): when mcpfs
      # is off, or nothing is mounted, the command is empty so consumers
      # splice nothing instead of re-deriving mount names themselves.
      command = lib.mkOption {
        type = lib.types.str;
        readOnly = true;
        default =
          let
            mcpfsCfg = config.my.home.mcp.mcpfs;
            mountedNames = lib.attrNames (mcpfsCfg.mounts or { });
          in
          lib.optionalString (config.my.home.mcp.hub.client.enable && mcpfsCfg.enable && mountedNames != [ ])
            (
              lib.concatStringsSep " " (
                [
                  "${config.my.home.ai.harness.hooks.mcpfsTools.package}/bin/mcpfs-tools"
                  mcpfsCfg.mountRoot
                  (toString mcpfsCfg.waitSeconds)
                ]
                ++ mountedNames
              )
            );
        description = "Shared SessionStart command line for the mcpfs tool list; empty when no mount exists.";
      };
      # Mount directory names the SessionStart hook enumerates, derived
      # from the published mcpfs mounts (`my.home.mcp.mcpfs.mounts`)
      # rather than any publisher's own list, so hub and core mounts are
      # always enumerated together and in one order. Empty while mcpfs
      # is off. Consumers splice `command` in instead of re-deriving the
      # mount root or server names.
      servers = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        readOnly = true;
        default =
          let
            mcpfsCfg = config.my.home.mcp.mcpfs;
          in
          lib.optionals (config.my.home.mcp.hub.client.enable && mcpfsCfg.enable) (
            lib.attrNames (mcpfsCfg.mounts or { })
          );
        description = "Mount directory names under `my.home.mcp.mcpfs.mountRoot` the tool-list hook enumerates.";
      };
    };

  };
}
