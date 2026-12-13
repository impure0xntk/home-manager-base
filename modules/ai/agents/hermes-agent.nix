# hermes-agent: Nous Research's self-improving coding agent.
# https://github.com/NousResearch/hermes-agent
#
# Packaged by llm-agents.nix, so no nix-pkgs entry is needed here.
#
# Hermes keeps all of its state under its home directory, which defaults to
# `~/.hermes` and is overridable through `HERMES_HOME`. This module pins
# `HERMES_HOME` to `~/.hermes` in the wrapper so the on-disk layout never
# drifts from what the activation below writes. `config.yaml` lives at
# `$HERMES_HOME/config.yaml` and is merged by Hermes itself on every load
# (keys absent from the file survive), so it is written as a real file by
# activation: the same pattern as fx's settings.json and goose's
# config.yaml. The `.orig` sources stay under `~/.hermes` only because
# Hermes never writes them; skills are materialized for the same reason fx
# materializes its tree: a store symlink there is skipped by every reader
# that resolves it.
#
# The point of this module is remote execution, not a local install. Hermes
# already hosts its gateway on another machine (oci-arm); this host only
# needs the client. Two remote shapes exist upstream and they are not the
# same thing:
#
#   ssh     The local Hermes process runs the agent loop here and forwards
#           every terminal/file tool call over SSH. Sessions, memory and
#           config stay on this host; only tool execution crosses the wire.
#           This is the mode "run locally-held repositories on the remote
#           host" needs: the repository stays local, the commands run there.
#   gateway The process attaches to an already-running `hermes serve`
#           backend (the one the desktop app and TUI talk to) and runs
#           turns inside that gateway's process, so session state, skills
#           and tools all live on the gateway host. There is no standalone
#           `hermes gateway attach` CLI in the agent CLI; attaching is what
#           the desktop and TUI do through the gateway's `/api/ws` socket,
#           and the officially supported knob is `backend.url` below.
#           Under `remoteOnly` the terminal backend mirrors the gateway
#           as well; without it the terminal stays local.
#
# `local` keeps today's default behaviour.
#
# Remote-only builds drop the UI at package level, not at runtime: the
# llm-agents package rebuilds one `hermes-frontend` (the Vite web app plus
# the TUI entry) and the outer wrapper points `HERMES_WEB_DIST` /
# `HERMES_TUI_DIR` at it. For a client that never serves a dashboard and
# never launches the TUI, that build is pure weight, so `remoteOnly`
# (default under the ssh/gateway backends) rebuilds the outer package with
# a stub frontend and a reduced extras set: the wrapper then points the
# two env vars at an empty shell that exits 1, and the npm build never
# happens. Pointing the env vars at an empty directory alone would not do
# it: the TUI falls back to a bundled `tui_dist/entry.js` inside the
# Python package.
{
  config,
  pkgs,
  lib,
  inputs ? { },
  searchModelByRole,
  ...
}:

let
  cfg = config.my.home.ai;
  harness = cfg.harness;
  hermesHome = "${config.home.homeDirectory}/.hermes";

  chatModel = searchModelByRole "chat";

  # The default package this module wraps. `pkgs.hermes-agent` is the
  # llm-agents outer wrapper; its `unwrapped` attr is what carries
  # `wrapperArgs` and the real frontend.
  basePkg = pkgs.hermes-agent;

  # Empty frontend replacing the real one in remote-only builds. The real
  # build is one npm workspace build producing both `lib/hermes-tui` (the
  # TUI entry the wrapper points at) and `share/hermes-web` (the dashboard
  # bundle `hermes dashboard` serves). The stub keeps both paths present
  # but inert: a TUI launch fails fast instead of falling back to the
  # bundled copy, and a dashboard launch has nothing to serve.
  stubFrontend = pkgs.runCommandLocal "hermes-frontend-stub" { } ''
    mkdir -p $out/lib/hermes-tui/dist $out/share/hermes-web
    printf '#!/usr/bin/env node\nprocess.exit(1);\n' > $out/lib/hermes-tui/dist/entry.js
    chmod +x $out/lib/hermes-tui/dist/entry.js
    printf '<!doctype html><title>disabled</title>\n' > $out/share/hermes-web/index.html
    printf '{}' > $out/lib/hermes-tui/package.json
  '';

  # Rewrite the value after a `--set KEY VALUE` pair in the unwrapped
  # package's `wrapperArgs` list. The list is the single place the outer
  # wrapper reads its environment wiring from, so the stub is a swap here
  # rather than a second makeWrapper layer that would fight it.
  replaceAfter =
    needle: replacement: list:
    if list == [ ] then
      [ ]
    else if builtins.head list == needle then
      replacement ++ replaceAfter needle replacement (builtins.tail (builtins.tail list))
    else
      [ (builtins.head list) ] ++ replaceAfter needle replacement (builtins.tail list);

  # The unwrapped package bakes its own `makeWrapperArgs` at build time
  # from the original `wrapperArgs`, so replacing only `passthru.wrapperArgs`
  # leaves the built `bin/hermes` wrappers (and thus the closure) pointing
  # at the real frontend. Both must be rewritten from the same function.
  stubWrapperArgs =
    { out, env }:
    let
      orig = basePkg.unwrapped.passthru.wrapperArgs { inherit out env; };
    in
    replaceAfter "HERMES_TUI_DIR" [
      "HERMES_TUI_DIR"
      "${stubFrontend}/lib/hermes-tui"
    ] (
      replaceAfter "HERMES_WEB_DIST" [
        "HERMES_WEB_DIST"
        "${stubFrontend}/share/hermes-web"
      ] orig
    );

  stubbedUnwrapped = basePkg.unwrapped.overrideAttrs (old: {
    # The upstream install check asserts the real frontend files exist;
    # the stub is deliberately not the real frontend.
    doInstallCheck = false;
    postInstallCheck = "";
    makeWrapperArgs = stubWrapperArgs {
      out = placeholder "out";
      env = basePkg.passthru.pythonEnv;
    };
    passthru = (old.passthru or { }) // {
      hermes-frontend = stubFrontend;
      wrapperArgs = stubWrapperArgs;
    };
  });

  # Rebuild the outer wrapper from the llm-agents `package.nix` itself so
  # the reduced extras apply to the Python environment. `pkgs.hermes-agent`
  # comes from that same file through the overlay, and `package` below is
  # the user-facing override point: a caller who sets it gets it verbatim
  # and neither the stub nor the extras reduction happens.
  llmAgentsPkgNix = "${inputs.llm-agents.outPath}/packages/hermes-agent/package.nix";
  reducedPkg = import llmAgentsPkgNix {
    inherit (pkgs)
      lib
      stdenv
      callPackage
      runCommand
      makeWrapper
      ;
    mkUpdater = _kind: { };
    hermes-agent-unwrapped = stubbedUnwrapped;
    extras = cfg.hermesAgent.extras;
    extraPythonPackages = _: [ ];
  };

  remoteOnly = cfg.hermesAgent.remoteOnly;
  hermesPkg = if remoteOnly then reducedPkg else basePkg;

  # Providers in Hermes' own shape. `model.provider: custom:<key>` routes
  # through the named endpoint in `providers:`; `key_env` names the
  # variable holding the credential (never the value), and an empty env
  # name omits the key entirely so a credential-less local endpoint sends
  # no Authorization header instead of a placeholder.
  providers = lib.listToAttrs (
    map (
      provider:
      lib.nameValuePair provider.name (
        {
          base_url = "${lib.removeSuffix "/" provider.url}/v1";
        }
        // lib.optionalAttrs (provider.api-key-env != null) {
          key_env = provider.api-key-env;
        }
        // lib.optionalAttrs (provider.api-key-env == null) {
          api_key = "";
        }
      )
    ) cfg.providers
  );

  # Terminal backend. Under the `gateway` backend the turn already runs
  # inside the gateway process, so the local `terminal` block must not
  # re-pin execution to this host: it mirrors the gateway backend (name
  # plus URL) whenever this client is remote-only, and falls back to
  # `local` when the full local package is kept. Only `backend.url`
  # carries the target.
  terminalOf =
    backend:
    {
      local = { backend = "local"; };
      ssh =
        {
          backend = "ssh";
          ssh_host = cfg.hermesAgent.ssh.host;
          ssh_user = cfg.hermesAgent.ssh.user;
          persistent_shell = true;
        }
        // lib.optionalAttrs (cfg.hermesAgent.ssh.port != 22) {
          ssh_port = cfg.hermesAgent.ssh.port;
        }
        // lib.optionalAttrs (cfg.hermesAgent.ssh.key != null) {
          ssh_key = cfg.hermesAgent.ssh.key;
        }
        // lib.optionalAttrs (cfg.hermesAgent.ssh.cwd != null) {
          cwd = cfg.hermesAgent.ssh.cwd;
        };
      gateway =
        if cfg.hermesAgent.remoteOnly then
          {
            backend = "gateway";
            url = cfg.hermesAgent.gateway.url;
          }
          // lib.optionalAttrs (cfg.hermesAgent.gateway.tokenEnv != null) {
            token_env = cfg.hermesAgent.gateway.tokenEnv;
          }
        else
          { backend = "local"; };
    }
    .${backend};

  # MCP servers in Hermes' shape: stdio entries carry command/args/env,
  # HTTP entries carry url/headers. The harness registry is stdio only, so
  # the HTTP branch only ever comes from `extraMcpServers`.
  mcpServers = lib.mapAttrs (
    _name: mcp:
    lib.optionalAttrs (mcp ? command && mcp.command != null) (
      { command = mcp.command; }
      // lib.optionalAttrs (mcp ? args) { inherit (mcp) args; }
    )
    // lib.optionalAttrs (mcp ? url && mcp.url != null) { inherit (mcp) url; }
    // lib.optionalAttrs (mcp ? headers && mcp.headers != { }) { inherit (mcp) headers; }
    // lib.optionalAttrs ((mcp.env or { }) != { }) { inherit (mcp) env; }
    // lib.optionalAttrs ((mcp.enabled or true) == false) { enabled = false; }
    // lib.optionalAttrs ((mcp.timeout or null) != null) { timeout = mcp.timeout; }
    // lib.optionalAttrs ((mcp.connect_timeout or null) != null) {
      connect_timeout = mcp.connect_timeout;
    }
    // lib.optionalAttrs (
      (mcp.includeTools or [ ]) != [ ] || (mcp.excludeTools or [ ]) != [ ]
    ) {
      tools = lib.filterAttrs (_: v: v != [ ]) {
        include = mcp.includeTools or [ ];
        exclude = mcp.excludeTools or [ ];
      };
    }
  ) (harness.mcpServers // cfg.hermesAgent.extraMcpServers);

  # SessionStart hooks answer with plain text that Hermes injects as
  # context on the first turn; the harness scripts already do exactly
  # that (refresh-index is silent unless the index governs the cwd, and
  # mcpfs-tools prints the one-line tool list), so they run unmodified.
  # The one adaptation is stdin: both drain it themselves, so the Hermes
  # payload shape never reaches them.
  mcpfsCommand = harness.hooks.mcpfsTools.command;
  mcpfsEnabled = mcpfsCommand != "";
  hasCodegraph = builtins.hasAttr "codegraph" harness.codingAgentTools;

  # PreToolUse in the harness speaks `decision: block` / `reason` on
  # stdout. Hermes' parser accepts that dialect for `pre_tool_call`
  # verbatim (its `_PRE_TOOL_DIALECTS` translates `decision`/`reason`
  # into `action`/`message`), and an empty object passes. So the
  # fence-audit and retrieval-redirect scripts run unmodified; the
  # matchers that Claude-style clients need are meaningless here because
  # Hermes matches against the tool name it fires with, and the scripts
  # judge the payload themselves.
  #
  # PostToolUse is the other way round: Hermes reads `{"context": ...}`
  # from `post_tool_call` and ignores everything else, while
  # tooling-check reports on stderr and blocks by `decision`. The
  # adapter below re-renders its stderr report (plus any stdout) as
  # Hermes context, so a syntax failure reaches the agent as text it can
  # act on instead of a block it cannot see. diff-lint-check is the same
  # shape over the generic runner, echoing the payload cwd the way the
  # fx wrapper does.
  toolingCheckForHermes = pkgs.writeShellApplication {
    name = "tooling-check-for-hermes";
    text = ''
      payload=$(cat)
      report=$(printf '%s' "$payload" | ${lib.getExe harness.hooks.toolingCheck.package} 2>&1 >/dev/null) || true
      [ -n "$report" ] || exit 0
      ${pkgs.jq}/bin/jq -cn --arg context "$report" '{context: $context}'
    '';
    runtimeInputs = [ pkgs.jq ];
  };

  diffLintCheckForHermes = pkgs.writeShellApplication {
    name = "diff-lint-check-for-hermes";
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
      ${pkgs.jq}/bin/jq -cn --arg context "$report" '{context: $context}'
    '';
    runtimeInputs = [
      pkgs.coreutils
      pkgs.jq
    ];
  };

  harnessHooks = lib.filterAttrs (_: entries: entries != [ ]) (
    lib.optionalAttrs harness.enable {
      on_session_start =
        lib.optionals hasCodegraph [
          {
            command = "${harness.hooks.refreshIndex.package}/bin/refresh-index .codegraph ${harness.codingAgentTools.codegraph.package}/bin/codegraph sync --quiet";
            timeout = 30;
          }
        ]
        ++ lib.optionals mcpfsEnabled [
          {
            command = mcpfsCommand;
            timeout = config.my.home.mcp.mcpfs.waitSeconds + 30;
          }
        ];
      pre_tool_call =
        lib.optionals harness.sandbox.enable [
          {
            command = lib.getExe harness.hooks.fenceAudit.package;
            timeout = 10;
          }
        ]
        ++ lib.optionals hasCodegraph [
          {
            command = lib.getExe harness.hooks.retrievalRedirect.package;
            timeout = 10;
          }
        ];
      post_tool_call = [
        {
          command = lib.getExe toolingCheckForHermes;
          timeout = 60;
        }
        {
          command = lib.getExe diffLintCheckForHermes;
          timeout = 180;
        }
      ];
    }
  );

  hermesHooks = lib.filterAttrs (_: entries: entries != [ ]) (
    harnessHooks // cfg.hermesAgent.extraHooks
  );
  hooksEnabled = hermesHooks != { };

  # Hermes loads exactly one project context file, in this priority:
  # `.hermes.md`/`HERMES.md` nearest the cwd, then the `AGENTS.md` chain
  # from the git root, then `CLAUDE.md`. The harness document is already
  # an `AGENTS.md`, so it loads as-is; the module only adds
  # Hermes-specific guidance below.
  hermesAgentsMd = pkgs.writeText "hermes-AGENTS.md" (
    (
      if harness.agentsMd.source != null then
        builtins.readFile harness.agentsMd.source
      else
        harness.agentsMd.text
    )
    + additionalPrompt
  );
  hermesAgentsEnabled =
    harness.enable && (harness.agentsMd.source != null || harness.agentsMd.text != "");

  additionalPrompt = ''
    ## hermes-agent specific instructions
    - `~/.hermes/skills/` holds the shared skill tree and `~/.hermes/config.yaml`
      holds the harness MCP servers under `mcp_servers`. Prefer the MCP tools
      over shelling out to search or structure commands: they answer from the
      index already built, so they cost less context than reading files yourself.
    - Tool commands run through the configured terminal backend. Name paths
      relative to the repository you are working in.
  '';

  settings = lib.my.deepMerge (
    {
      terminal = terminalOf cfg.hermesAgent.backend;
    }
    // lib.optionalAttrs (cfg.hermesAgent.backend == "gateway") {
      backend = {
        url = cfg.hermesAgent.gateway.url;
      }
      // lib.optionalAttrs (cfg.hermesAgent.gateway.tokenEnv != null) {
        token_env = cfg.hermesAgent.gateway.tokenEnv;
      };
    }
    // lib.optionalAttrs (chatModel != null) {
      model = {
        provider = "custom:${chatModel.provider}";
        default = chatModel.model;
      };
    }
    // lib.optionalAttrs (providers != { }) { inherit providers; }
    // lib.optionalAttrs (harness.enable && mcpServers != { }) {
      mcp_servers = mcpServers;
    }
    // lib.optionalAttrs hooksEnabled {
      hooks = hermesHooks;
      # The harness hooks are Nix-managed store paths, and Hermes refuses
      # to run a shell hook it has not seen approved. auto-accepting the
      # declared ones is what makes the declared hooks.json below live
      # instead of a prompt on every first launch.
      hooks_auto_accept = true;
    }
  ) cfg.hermesAgent.extraSettings;

  hermes = pkgs.writeShellApplication {
    name = "hermes";
    runtimeInputs = [ hermesPkg ];
    runtimeEnv = {
      HERMES_HOME = hermesHome;
    }
    // cfg.hermesAgent.environmentVariables;
    text = ''
      exec ${lib.getExe hermesPkg} "$@"
    '';
  };
in
{
  options.my.home.ai.hermesAgent = {
    enable = lib.mkEnableOption "Enable hermes-agent coding agent";

    package = lib.mkOption {
      type = lib.types.package;
      default = hermesPkg;
      defaultText = lib.literalExpression "pkgs.hermes-agent";
      description = ''
        The hermes-agent package to install. Ships with llm-agents.nix.
        When `remoteOnly` is on this is the rebuilt package with the stub
        frontend and reduced extras; setting `package` explicitly opts
        out of the rebuild entirely.
      '';
    };

    backend = lib.mkOption {
      type = lib.types.enum [
        "local"
        "ssh"
        "gateway"
      ];
      default = "local";
      description = ''
        Where tool execution (and, for `gateway`, the whole turn) runs.

        - `local`   — commands run on this host. The desktop/TUI are
                      available and no remote wiring is written.
        - `ssh`     — the local process runs the agent loop and forwards
                      every terminal/file tool call over SSH to
                      `ssh.host`. Sessions, memory and config stay local.
        - `gateway` — attach to the already-running `hermes serve`
                      backend at `gateway.url`; turns execute inside
                      that gateway process, so state lives on the
                      gateway host.
                      Under `remoteOnly` the terminal backend mirrors
                      this gateway as well; otherwise it stays local.
      '';
    };

    ssh = {
      host = lib.mkOption {
        type = lib.types.str;
        default = "";
        description = "SSH host the `ssh` backend forwards tool calls to (e.g. oci-arm). Required when `backend = \"ssh\"`.";
      };
      user = lib.mkOption {
        type = lib.types.str;
        default = "";
        description = "SSH user on the remote host. Required when `backend = \"ssh\"`.";
      };
      port = lib.mkOption {
        type = lib.types.port;
        default = 22;
        description = "SSH port on the remote host.";
      };
      key = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Path to the SSH private key for the remote host. Unset uses the system default key selection.";
      };
      cwd = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = ''
          Working directory on the remote host (`terminal.cwd`). Unset
          keeps Hermes' default of the remote home directory. A leading
          `~` is expanded on the remote host, not locally.
        '';
      };
    };

    gateway = {
      url = lib.mkOption {
        type = lib.types.str;
        default = "";
        description = ''
          URL of the already-running `hermes serve` backend
          (e.g. `http://oci-arm:9119`). Required when `backend = "gateway"`.
          Connects to its `/api/ws` socket; no second backend is started.
        '';
      };
      tokenEnv = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Name of the environment variable holding the gateway session token. Unset leaves the token to the backend's own session handling.";
      };
    };

    remoteOnly = lib.mkOption {
      type = lib.types.bool;
      default = cfg.hermesAgent.backend != "local";
      description = ''
        Drop the UI/webapp at package level: rebuild the llm-agents
        package with a stub frontend (no npm build of the web app or the
        TUI) and the reduced `extras` set below. Defaults on under the
        `ssh` and `gateway` backends, where this host is only a client.
        Under the `gateway` backend this also mirrors the gateway into
        `terminal.backend`; turning it off keeps the terminal local.
        Turning it off under a remote backend restores the full package
        (and its dashboard/TUI) without changing where commands run.
      '';
    };

    extras = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "mcp" ];
      description = ''
        llm-agents optional-dependency groups kept in the remote-only
        rebuild. Only consulted when `remoteOnly` is on; defaults to just
        `mcp`, since a thin client needs MCP and the SSH/gateway wiring,
        not the messaging, voice and provider SDK extras of the full
        package.
      '';
    };

    environmentVariables = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      description = "Additional environment variables set for hermes-agent.";
    };

    extraSettings = lib.mkOption {
      type = lib.types.attrs;
      default = { };
      description = "Additional config.yaml content, merged last.";
    };

    extraMcpServers = lib.mkOption {
      type = lib.types.attrs;
      default = { };
      description = "Additional entries for the `mcp_servers` table in config.yaml.";
    };

    extraHooks = lib.mkOption {
      type = lib.types.attrs;
      default = { };
      description = ''
        Additional entries for the `hooks:` table in config.yaml, merged
        over the harness hooks event by event. An event set here
        replaces the harness entries for that event entirely.
      '';
    };
  };

  config = lib.mkIf cfg.hermesAgent.enable {
    assertions = [
      {
        assertion = cfg.hermesAgent.backend != "ssh" || cfg.hermesAgent.ssh.host != "";
        message = "my.home.ai.hermesAgent.ssh.host must be set when backend = \"ssh\".";
      }
      {
        assertion = cfg.hermesAgent.backend != "ssh" || cfg.hermesAgent.ssh.user != "";
        message = "my.home.ai.hermesAgent.ssh.user must be set when backend = \"ssh\".";
      }
      {
        assertion = cfg.hermesAgent.backend != "gateway" || cfg.hermesAgent.gateway.url != "";
        message = "my.home.ai.hermesAgent.gateway.url must be set when backend = \"gateway\".";
      }
      {
        # The unwrapped package's `passthru.hermes-frontend` is the real
        # frontend; the stub must have taken its place in the wrapper
        # args, or a remote-only build still ships the web app.
        assertion =
          cfg.hermesAgent.remoteOnly
          -> builtins.elem "${stubFrontend}/lib/hermes-tui" (
            stubbedUnwrapped.passthru.wrapperArgs {
              out = stubbedUnwrapped;
              env = reducedPkg.pythonEnv;
            }
          );
        message = "the remote-only hermes-agent build must point HERMES_TUI_DIR at the stub frontend, or the real web app still ships.";
      }
    ];

    # Hermes keeps every bit of state under `~/.hermes` and writes on
    # ordinary use (sessions, skills lifecycle, config edits), so a
    # sandbox that cannot see the directory makes hermes unusable inside
    # it. The harness sandbox folds `~/.hermes` into every profile's
    # allowRead/allowWrite/allowExecute from `stateRoots` when this agent
    # is enabled, so this module contributes no profile leaves of its
    # own: two agents defining the same leaf collide and only one
    # survives the merge.

    home = {
      packages = [ hermes ];

      # config.yaml is written by Hermes itself at runtime (`hermes config
      # set`), so the declared copy lands beside it as `.orig` and
      # activation materializes a real file at the path Hermes reads,
      # following the goose pattern. Skills and the AGENTS.md chain are
      # materialized the same way: Hermes resolves symlinks when it scans
      # them, so a store symlink under `~/.hermes` loads nothing.
      file = lib.mkMerge [
      {
        ".hermes/config.yaml.orig".source = lib.my.toYaml settings;
      }
      (lib.optionalAttrs harness.enable {
        ".hermes/skills.orig" = {
          source = harness.skillsDir;
          force = true;
        };
      })
      (lib.optionalAttrs hermesAgentsEnabled {
        ".hermes/AGENTS.md.orig".source = hermesAgentsMd;
      })
    ];

      activation.installHermesConfig = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
        rm -f "${hermesHome}/config.yaml"
        install -m 644 -D "${hermesHome}/config.yaml.orig" "${hermesHome}/config.yaml"
      '';

      activation.installHermesGlobals = lib.hm.dag.entryAfter [ "writeBoundary" ] (
        (lib.optionalString hermesAgentsEnabled ''
          rm -f "${hermesHome}/AGENTS.md"
          install -m 644 -D "${hermesHome}/AGENTS.md.orig" "${hermesHome}/AGENTS.md"
        '')
        + (lib.optionalString harness.enable ''
          if [ -e "${hermesHome}/skills.orig" ]; then
          # The previous tree came from the store (555/444), and rm
          # needs write on every parent directory; restore u+w first
          # or the recursive delete dies on read-only subdirectories.
          chmod -R u+w "${hermesHome}/skills" 2>/dev/null || true
          rm -rf "${hermesHome}/skills"
          cp -rL "${hermesHome}/skills.orig" "${hermesHome}/skills"
          chmod -R u+w "${hermesHome}/skills"
          fi
        '')
      );
    };
  };
}
