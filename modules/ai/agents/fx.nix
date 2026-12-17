# fx: tiny, open, native coding agent. https://github.com/vercel-labs/fx
#
# Packaged by llm-agents.nix, so no nix-pkgs entry is needed here.
#
# fx keeps all of its state under `$HOME/.fx` and exposes no environment
# variable to move it: `src/core/shared/profile_paths.zig` derives the
# directory from `$HOME` alone. Unlike codex (CODEX_HOME) or qwen (QWEN_HOME)
# the wrapper cannot redirect it, so every file below goes through
# `home.file` rather than `xdg.configFile`. Inside the directory the agent
# uses the names the harness already owns:
#
#   harness AGENTS.md -> ~/.fx/AGENTS.md.orig (installed as a real file
#                        by activation; fx skips store symlinks there)
#   harness skills    -> ~/.fx/skills.orig   (same materialization)
#   harness MCP       -> ~/.fx/mcp.json   (separate file from settings.json)
#
# fx 0.0.19 reads its hooks from `~/.fx/hooks.json` in the Claude hook
# dialect, behind `experimental.hooks`, and runs a hook file only while its
# sha256 sits in `~/.fx/hooks-trust.json`. The harness hooks are wired into
# that file below, each in the shape fx accepts for its event:
#
#   SessionStart      refresh-index (silent unless the index governs cwd)
#                     plus the mcpfs tool list (plain stdout)
#   UserPromptSubmit  translate-prompt, answering with `updatedPrompt`
#   PreToolUse        fence-audit, which only speaks decisions
#   PostToolUse       tooling-check through the fx wrapper below, because
#                     fx drops a PostToolUse block and takes text only
{
  config,
  pkgs,
  lib,
  searchModelByRole,
  ...
}:

let
  cfg = config.my.home.ai;
  harness = config.my.home.ai.harness;
  fxHome = "${config.home.homeDirectory}/.fx";

  chatModel = searchModelByRole "chat";
  reviewModel = searchModelByRole "review";

  # Roles that reach the model through chat completions. An embedding or
  # rerank model declared alongside them is not selectable in fx, so it gets
  # no metadata entry.
  chatRoles = [
    "chat"
    "edit"
    "apply"
    "review"
  ];
  hasChatRole = model: lib.any (role: builtins.elem role chatRoles) model.roles;

  # fx accepts a connection id matching [A-Za-z][A-Za-z0-9_-]* and reserves
  # `gateway`, `codex` and `grok` case-insensitively. `my.home.ai.providers`
  # constrains `name` to `str`, so a name is scrubbed here rather than
  # emitted into a settings.json fx refuses to parse.
  reservedIds = [
    "gateway"
    "codex"
    "grok"
  ];
  providerId =
    name:
    let
      keep = c: if builtins.match "[A-Za-z0-9_-]" c != null then c else "-";
      scrubbed = lib.concatStrings (map keep (lib.stringToCharacters name));
      started = if builtins.match "[A-Za-z].*" scrubbed != null then scrubbed else "p-${scrubbed}";
    in
    if lib.elem (lib.toLower started) reservedIds then "local-${started}" else started;

  # fx names only the variable holding the credential, never the value, so a
  # provider without `api-key-env` declares no auth at all and fx omits the
  # Authorization header instead of sending a placeholder token.
  apiKeyEnvOf =
    provider:
    let
      name = provider.api-key-env;
    in
    if name != null && builtins.match "[A-Za-z_][A-Za-z0-9_]*" name != null then name else null;

  sameProviderReview =
    reviewModel != null && chatModel != null && reviewModel.provider == chatModel.provider;

  # Every declared provider gets a named connection, so `fx provider <name>`
  # can move between them without editing settings. `provider`/`models` below
  # only pick the default.
  connections = lib.listToAttrs (
    map (
      provider:
      let
        apiKeyEnv = apiKeyEnvOf provider;
        metadata = builtins.filter hasChatRole provider.models;
      in
      lib.nameValuePair (providerId provider.name) (
        {
          protocol = "openai-chat-completions";
          # The shared provider URL carries only the origin; fx appends
          # `/chat/completions` to whatever API prefix it is given. Anything
          # but loopback has to be HTTPS: `validate_url` rejects plain HTTP
          # elsewhere, and one rejected entry drops the whole providers
          # table, so a LAN gateway needs TLS or a local proxy.
          base_url = "${lib.removeSuffix "/" provider.url}/v1";
          auth =
            if apiKeyEnv == null then
              { type = "none"; }
            else
              {
                type = "bearer";
                env = apiKeyEnv;
              };
          # fx omits tool choice unless told to send it, and a coding agent
          # without tool calls is not a coding agent.
          tool_choice_mode = "send";
          # Without a declared window fx cannot work out when to compact,
          # so it never does and a long session dies on the context limit.
          model_metadata = lib.listToAttrs (
            map (model: lib.nameValuePair model.model cfg.fx.modelMetadata) metadata
          );
        }
        // lib.optionalAttrs sameProviderReview { reviewer_model = reviewModel.model; }
      )
    ) cfg.providers
  );

  # Shared stdio MCP registry. fx takes the command as one argv list rather
  # than a command plus args, and reads its own `mcp.json` instead of folding
  # servers into settings.json.
  mcpServers = lib.mapAttrs (
    _: mcp:
    {
      type = "stdio";
      command = [ mcp.command ] ++ mcp.args;
    }
    // lib.optionalAttrs (mcp.env != { }) { env = mcp.env; }
    // lib.optionalAttrs (!mcp.enabled) { enabled = false; }
  ) harness.mcpServers;

  # The harness hooks in fx's own dialect. fx accepts the Claude envelope on
  # stdin, so the shared scripts run unmodified where fx reads their answer:
  # a `decision: block` denies a PreToolUse call and plain stdout becomes
  # `additional_context` on SessionStart. Two events need fx's own answer
  # shape instead. UserPromptSubmit replaces the prompt through
  # `hookSpecificOutput.updatedPrompt`, which `translate-prompt` cannot emit,
  # so its `.prompt` rewrite is translated here. PostToolUse drops a block
  # outright and keeps only text, while tooling-check reports on stderr and
  # blocks by exit code in every other dialect, so the fx wrapper below
  # renders its report as `additionalContext`.
  #
  # No matcher anywhere: fx matches against a context string a hook test
  # cannot reproduce from the payload alone, so an unanchored pattern would
  # silently stop every PreToolUse hook from running. The scripts judge the
  # payload themselves -- fence-audit reads `.tool_input.command`, and an
  # empty command passes -- which makes the matcher redundant rather than
  # load-bearing.
  mcpfsCommand = harness.hooks.mcpfsTools.command;
  mcpfsEnabled = mcpfsCommand != "";
  hasCodegraph = builtins.hasAttr "codegraph" harness.codingAgentTools;

  # Shared lifecycle notification commands (harness/notify.nix): empty when
  # notifications or the event are off. Approval rides on Notification with
  # no matcher: fx matches matchers against a context string the hook test
  # cannot reproduce, so an unanchored pattern would silently stop the hook
  # (see the note above).
  notifyCommands = harness.notify.commands;
  notifyComplete = notifyCommands.complete;
  notifyApproval = notifyCommands.approval;
  notifySessionEnd = notifyCommands.sessionEnd;

  translateForFx = pkgs.writeShellApplication {
    name = "translate-for-fx";
    text = ''
      input="$(${lib.getExe harness.hooks.translatePrompt.package})" || exit 0
      prompt=$(printf '%s' "$input" | ${pkgs.jq}/bin/jq -r '.prompt // empty' 2>/dev/null) || exit 0
      [ -n "$prompt" ] || exit 0
      ${pkgs.jq}/bin/jq -cn --arg prompt "$prompt" '{hookSpecificOutput: {hookEventName: "UserPromptSubmit", updatedPrompt: $prompt}}'
    '';
    runtimeInputs = [ pkgs.jq ];
  };

  # tooling-check speaks to Claude clients on stdout and to the rest on
  # stderr, and blocks through `decision` only where the client honours it.
  # fx neither reads its stderr nor honours a PostToolUse block, so the
  # report is carried back as text the model can act on. diff-lint-check
  # is the generic runner (plain text on stdout, no agent dialect), so
  # this wrapper only echoes the payload for its cwd and wraps stdout.
  toolingCheckForFx = pkgs.writeShellApplication {
    name = "tooling-check-for-fx";
    text = ''
      payload=$(cat)
      report=$(printf '%s' "$payload" | ${lib.getExe harness.hooks.toolingCheck.package} 2>&1 >/dev/null) || true
      [ -n "$report" ] || exit 0
      ${pkgs.jq}/bin/jq -cn --arg context "$report" '{hookSpecificOutput: {hookEventName: "PostToolUse", additionalContext: $context}}'
    '';
    runtimeInputs = [ pkgs.jq ];
  };

  diffLintCheckForFx = pkgs.writeShellApplication {
    name = "diff-lint-check-for-fx";
    text = ''
      payload=$(cat)
      cwd=$(printf '%s' "$payload" | ${pkgs.jq}/bin/jq -r '.cwd // .working_dir // "."' 2>/dev/null || echo .)
      target=$(printf '%s' "$payload" | ${pkgs.jq}/bin/jq -r '([.. | objects | (.file_path // .path // .filePath // empty)] + [.. | strings | capture("^\\*\\*\\* (?:Add|Update|Delete) File: (?<f>.+)"; "m")?.f // empty]) | first // empty' 2>/dev/null)
      if [ -n "$target" ]; then
        case "$target" in
          /*) ;;
          *) target="$cwd/$target" ;;
        esac
        report=$(printf '%s' "$payload" | ${lib.getExe harness.hooks.diffLintCheck.package} --repo "$cwd" --targets "$target" 2>/dev/null) || true
      else
        report=$(printf '%s' "$payload" | ${lib.getExe harness.hooks.diffLintCheck.package} --repo "$cwd" 2>/dev/null) || true
      fi
      [ -n "$report" ] || exit 0
      ${pkgs.jq}/bin/jq -cn --arg context "$report" '{hookSpecificOutput: {hookEventName: "PostToolUse", additionalContext: $context}}'
    '';
    runtimeInputs = [ pkgs.jq pkgs.coreutils ];
  };

  harnessHooks = lib.filterAttrs (_: groups: groups != [ ]) (
    lib.optionalAttrs harness.enable ({
      SessionStart =
        lib.optionals hasCodegraph [
          {
            hooks = [
              {
                type = "command";
                command = "${harness.hooks.refreshIndex.package}/bin/refresh-index .codegraph ${harness.codingAgentTools.codegraph.package}/bin/codegraph sync --quiet";
                timeout = 30;
              }
            ];
          }
        ]
        ++ lib.optionals mcpfsEnabled [
          {
            hooks = [
              {
                type = "command";
                command = mcpfsCommand;
                timeout = config.my.home.mcp.mcpfs.waitSeconds + 30;
              }
            ];
          }
        ];
      UserPromptSubmit = lib.optionals hasCodegraph [
        {
          hooks = [
            {
              type = "command";
              command = lib.getExe translateForFx;
              timeout = 30;
            }
          ];
        }
      ];
      PreToolUse = lib.optionals harness.sandbox.enable [
        {
          hooks = [
            {
              type = "command";
              command = lib.getExe harness.hooks.fenceAudit.package;
              timeout = 10;
            }
          ];
        }
      ];
      PostToolUse = [
        {
          hooks = [
            {
              type = "command";
              command = lib.getExe toolingCheckForFx;
              timeout = 60;
            }
            {
              type = "command";
              command = lib.getExe diffLintCheckForFx;
              timeout = 180;
            }
          ];
        }
      ];
      Stop =
        lib.optionals (notifyComplete != "") [
          {
            hooks = [
              {
                type = "command";
                command = notifyComplete;
                timeout = 10;
              }
            ];
          }
        ];
      Notification =
        lib.optionals (notifyApproval != "") [
          {
            hooks = [
              {
                type = "command";
                command = notifyApproval;
                timeout = 10;
              }
            ];
          }
        ];
      SessionEnd =
        lib.optionals (notifySessionEnd != "") [
          {
            hooks = [
              {
                type = "command";
                command = notifySessionEnd;
                timeout = 10;
              }
            ];
          }
        ];
    })
  );

  # An event whose hooks are all switched off must not be declared at
  # all: an empty group would claim hooks that never run. extraHooks
  # merge over the harness entries event by event, and hooks stand on
  # their own when the harness is off, so enablement follows the
  # merged table rather than harness.enable alone.
  fxHooks = lib.filterAttrs (_: groups: groups != [ ]) (harnessHooks // cfg.fx.extraHooks);

  hooksEnabled = fxHooks != { };

  fxHooksFile = pkgs.writeText "fx-hooks.json" (
    builtins.toJSON {
      hooks = fxHooks;
    }
  );

  # fx looks up its global rules and its personal skills under `~/.fx`
  # and skips anything that resolves into the Nix store: a symlinked
  # AGENTS.md or skills tree under `~/.fx` loads nothing, while the same
  # content as a real file loads. The harness document and skills are
  # therefore materialized as real files by activation, below, and the
  # Nix sources stay beside them as `*.orig`. The skills source is the
  # shared store tree every other agent links to; activation copies its
  # contents on every switch.
  fxAgentsMd = pkgs.writeText "fx-AGENTS.md" (
    (
      if harness.agentsMd.source != null then
        builtins.readFile harness.agentsMd.source
      else
        harness.agentsMd.text
    )
    + additionalPrompt
  );

  fxAgentsEnabled =
    harness.enable && (harness.agentsMd.source != null || harness.agentsMd.text != "");

  settings = lib.my.deepMerge (
    {
      permission_mode = cfg.fx.permissionMode;
      # Titles cost one extra model request per session for a label fx can
      # derive from the transcript it already has.
      session_titles = false;
      sound_level = "off";
    }
    // lib.optionalAttrs hooksEnabled { experimental.hooks = true; }
    // lib.optionalAttrs (connections != { }) { providers = connections; }
    // lib.optionalAttrs (chatModel != null) {
      provider = providerId chatModel.provider;
      models = {
        ${providerId chatModel.provider} = chatModel.model;
      };
    }
  ) cfg.fx.extraSettings;

  additionalPrompt = ''
    ## fx specific instructions

    - `~/.fx/mcp.json` exposes the coding-agent tool registry as MCP servers. Prefer those
      tools over shelling out to search or structure commands: they answer from an index
      that is already built, so they cost less context than reading the files yourself.
  '';

  fx = pkgs.writeShellApplication {
    name = "fx";
    runtimeInputs = [ cfg.fx.package ];
    runtimeEnv = cfg.fx.environmentVariables;
    text = ''
      # Upstream checks a release manifest on startup and every 30 minutes; a
      # Nix-installed binary has no `fx upgrade` to run, so the check is noise.
      FX_AUTO_UPGRADE="''${FX_AUTO_UPGRADE:-0}"
      export FX_AUTO_UPGRADE
      exec ${lib.getExe cfg.fx.package} "$@"
    '';
  };
in

{
  options.my.home.ai.fx = {
    enable = lib.mkEnableOption "Enable fx coding agent";

    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.fx;
      defaultText = lib.literalExpression "pkgs.fx";
      description = "The fx package to install. Ships with llm-agents.nix.";
    };

    permissionMode = lib.mkOption {
      type = lib.types.enum [
        "ask"
        "auto"
        "full-access"
      ];
      default = "auto";
      description = ''
        How fx handles tool calls that need permission. `auto` runs routine
        work and sends anything else to a review model before running it,
        which is the mode fx itself defaults to.
      '';
    };

    modelMetadata = lib.mkOption {
      type = lib.types.attrsOf lib.types.int;
      default = {
        context_window = 131072;
        max_output_tokens = 32768;
      };
      description = ''
        Context budget declared for every model of every provider. fx needs a
        known `context_window` to compact before it runs out of one, and a
        known `max_output_tokens` to bound a reply; neither can be read from
        an OpenAI-compatible endpoint. Set this per provider through
        `extraSettings.providers.<name>.model_metadata` when a model differs.
      '';
    };

    environmentVariables = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      description = "Additional environment variables set for fx.";
    };

    extraSettings = lib.mkOption {
      type = lib.types.attrs;
      default = { };
      description = "Additional fx settings.json content, merged last.";
    };

    extraMcpServers = lib.mkOption {
      type = lib.types.attrs;
      default = { };
      description = "Additional entries for fx's mcp.json `mcpServers` table.";
    };

    extraHooks = lib.mkOption {
      type = lib.types.attrs;
      default = { };
      description = ''
        Additional hooks for fx's hooks.json `hooks` table, merged over the
        harness hooks event by event. An event set here replaces the harness
        entry for that event entirely.
      '';
    };
  };

  config = lib.mkIf cfg.fx.enable {
    home.packages = [ fx ];

    # fx keeps every bit of its state under `$HOME/.fx` and writes there on
    # ordinary use (sessions, settings edits, hook state), so a sandbox that
    # cannot see that directory makes fx unusable inside it. The harness
    # sandbox folds `$HOME/.fx` into every profile's
    # allowRead/allowWrite/allowExecute from `stateRoots` when fx is
    # enabled, so this module contributes no profile leaves of its own:
    # two agents defining the same leaf collide and only one survives.

    assertions = [
      {
        # configured_provider.zig rejects this pair outright and the whole
        # providers table with it, leaving fx with no connection at all.
        assertion = cfg.fx.modelMetadata.max_output_tokens or 0 < cfg.fx.modelMetadata.context_window or 1;
        message = "my.home.ai.fx.modelMetadata: max_output_tokens must be smaller than context_window";
      }
    ];

    # fx skips anything under `~/.fx` that resolves into the Nix store,
    # so the globals are written as real files by activation (below)
    # and only their `*.orig` Nix sources land here. settings.json
    # follows the same pattern because `/settings` writes back into it.
    home.file = lib.mkMerge [
      {
        ".fx/settings.json.orig".source = pkgs.writeText "fx-settings.json" (builtins.toJSON settings);
      }
      (lib.optionalAttrs (harness.enable) {
        ".fx/mcp.json".source = pkgs.writeText "fx-mcp.json" (
          builtins.toJSON { mcpServers = mcpServers // cfg.fx.extraMcpServers; }
        );
      })
      (lib.optionalAttrs hooksEnabled {
        ".fx/hooks.json".source = fxHooksFile;
      })
      (lib.optionalAttrs harness.enable {
        ".fx/skills.orig" = {
          source = harness.skillsDir;
          force = true;
        };
      })
      (lib.optionalAttrs fxAgentsEnabled {
        ".fx/AGENTS.md.orig".source = fxAgentsMd;
      })
    ];

    home.activation.installFxSettings = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
      rm -f "${fxHome}/settings.json"
      install -m 644 -D "${fxHome}/settings.json.orig" "${fxHome}/settings.json"
    '';

    # fx reads its global rules and personal skills only as real files
    # under `~/.fx`; anything resolving into the store is skipped, so a
    # plain home.file symlink installs an empty skill list and no rules.
    # Materialize both from their `*.orig` sources, dereferencing the
    # skills tree so every entry is a real file fx will load.
    home.activation.installFxGlobals = lib.hm.dag.entryAfter [ "writeBoundary" ] (
      (lib.optionalString fxAgentsEnabled ''
        rm -f "${fxHome}/AGENTS.md"
        install -m 644 -D "${fxHome}/AGENTS.md.orig" "${fxHome}/AGENTS.md"
      '')
      + (lib.optionalString harness.enable ''
        if [ -e "${fxHome}/skills.orig" ]; then
          rm -rf "${fxHome}/skills"
          cp -rL "${fxHome}/skills.orig" "${fxHome}/skills"
          chmod -R u+w "${fxHome}/skills"
        fi
      '')
    );

    # fx approves a hook file by recording a hash of its normalized
    # entries in hooks-trust.json, and refuses a trust file it did not
    # write, so the approval cannot be rebuilt by hand here. Activation
    # instead lets fx approve the hooks itself: `fx hook trust` runs
    # unattended and records the symlink path home.file installed.
    # It must run outside `~/.fx`, which fx refuses to trust as a whole
    # folder, so activation uses a neutral directory instead. A
    # refused trust file makes that command fail until it is removed,
    # so refusal is detected from `fx hook list` output (list exits 0
    # either way) and the file rebuilt from a clean state. A trust file
    # other users can write is refused the same way, hence the chmod.
    home.activation.installFxHooksTrust = lib.mkIf hooksEnabled (
      lib.hm.dag.entryAfter [ "writeBoundary" ] ''
        trust_file="${fxHome}/hooks-trust.json"
        fx_bin=${lib.getExe cfg.fx.package}
        if [ -f "$trust_file" ]; then
          chmod 600 "$trust_file" 2>/dev/null || true
          if ! (cd /tmp && "$fx_bin" hook trust </dev/null >/dev/null 2>&1); then
            list_out=$(cd /tmp && "$fx_bin" hook list </dev/null 2>&1 || true)
            case "$list_out" in
              *[Rr]efused*|*REFUSED*) rm -f "$trust_file" ;;
            esac
          fi
        fi
        if ! (cd /tmp && "$fx_bin" hook trust </dev/null >/dev/null 2>&1); then
          echo "warning: could not approve fx hooks; run 'fx hook trust' manually" >&2
        fi
        [ -f "$trust_file" ] && chmod 600 "$trust_file" || true
      ''
    );
  };
}
