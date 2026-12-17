# jcode: RAM-efficient coding agent TUI. https://github.com/1jehuang/jcode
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

  # Shared builder turning this agent's sessions into a ctx history source.
  # Imported rather than read off `harness.memory`: deriving the plugin and unit
  # from arguments keeps this contribution out of the namespace it lands in,
  # which is what building a shared registry there evaluated as infinite
  # recursion for. Only `memory.package` is read, and nothing here contributes
  # to that.
  historySources = import ../harness/memory/history-source.nix { inherit lib pkgs; };

  # jcode's own sessions, exported for ctx. The exporter ships here, so the
  # plugin and refresh unit are built in place rather than declared into a
  # registry elsewhere. Sessions live under `JCODE_HOME` and the exporter reads
  # its destination from the environment, so both are pinned rather than
  # inherited.
  jcodeHistory = historySources.mkHistorySource {
    package = config.my.home.ai.harness.memory.package;
    source = {
      providerKey = "jcode";
      sourceFormat = "jcode-session-json-v1";
      exporter = {
        script = ../harness/memory/plugins/jcode/jcode-ctx-export;
        outputEnvVar = "JCODE_CTX_HISTORY_PATH";
        environment = {
          JCODE_SESSION_DIR = "${config.xdg.configHome}/jcode/sessions";
          JCODE_HOME = "${config.xdg.configHome}/jcode";
        };
      };
    };
  };

  chatModel = searchModelByRole "chat";
  reviewModel = searchModelByRole "review";

  jcodePkg = pkgs.jcode.overrideAttrs (old: {
    patches = (old.patches or [ ]) ++ [
      ../patches/jcode/ui-toggles.patch
      ../patches/jcode/system-prompt.patch
    ];
    # By default, enable "pdf" and "bedrock": https://github.com/1jehuang/jcode/blob/master/Cargo.toml
    cargoBuildFeatures = lib.unique [ ];
  });

  jcode = pkgs.writeShellApplication {
    name = "jcode";
    runtimeInputs = [ jcodePkg ];
    runtimeEnv = {
      JCODE_HOME = "${config.xdg.configHome}/jcode";
      JCODE_NO_TELEMETRY = 1;
      JCODE_NO_AUTO_UPDATE = 1;
    }
    // cfg.jcode.environmentVariables;
    text = ''
      exec ${lib.getExe jcodePkg} "$@"
    '';
  };

  defaultModelOf =
    provider:
    let
      byRole = builtins.filter (model: builtins.elem "chat" model.roles) provider.models;
    in
    if byRole != [ ] then
      (builtins.head byRole).model
    else if provider.models != [ ] then
      (lib.head provider.models).model
    else
      null;

  apiKeyEnvOf =
    provider:
    let
      name = provider.api-key-env;
    in
    if name != null && builtins.match "[A-Z0-9_]+" name != null then name else null;

  jcodeProviders = lib.mapAttrs' (
    name: provider:
    let
      apiKeyEnv = apiKeyEnvOf provider;
    in
    lib.nameValuePair name (
      {
        type = "openai-compatible";
        # jcode appends `/chat/completions` itself, so the version segment is
        # part of the base URL. `my.home.ai.providers.<n>.url` carries only the
        # host, the same way qwen builds its `baseUrl` from it.
        base_url = "${provider.url}/v1";
        # jcode calls a profile "not configured" whenever its credential env var
        # is unset, and a local endpoint has no credential to set. Unlike qwen,
        # jcode has a first-class unauthenticated transport, so a provider with
        # no `api-key-env` declares `auth = "none"` instead of borrowing a
        # placeholder name that jcode would then send as a bearer token.
        auth = if apiKeyEnv != null then "bearer" else "none";
        models = map (model: { id = model.model; }) provider.models;
      }
      // lib.optionalAttrs (apiKeyEnv != null) {
        api_key_env = apiKeyEnv;
      }
      // lib.optionalAttrs (defaultModelOf provider != null) {
        default_model = defaultModelOf provider;
      }
    )
  ) (lib.listToAttrs (map (provider: lib.nameValuePair provider.name provider) cfg.providers));

  jcodeMcpServers =
    (lib.mapAttrs (name: mcp: {
      inherit (mcp)
        command
        args
        env
        enabled
        ;
      # Each backend is a plain stdio server now (no compressor frontend),
      # but the flag is kept: a shared stateless stdio bridge is still one
      # process per server per session either way.
      shared = true;
      # Already in seconds here, where qwen has to convert the same registry
      # value to milliseconds.
      timeout_secs = mcp.timeout;
    }) harness.mcpServers)
    // cfg.jcode.extraMcpServers;

  jcodePreTool = pkgs.writeShellApplication {
    name = "jcode-pre-tool";
    runtimeInputs = [
      pkgs.jq
      pkgs.coreutils
    ];
    text = lib.removePrefix "#!/usr/bin/env bash\n" (
      builtins.readFile ../harness/hooks/jcode-pre-tool.sh
    );
  };

  jcodePreToolTransform = pkgs.writeShellApplication {
    name = "jcode-pre-tool-transform";
    runtimeInputs = [
      pkgs.jq
      pkgs.coreutils
    ];
    text = lib.removePrefix "#!/usr/bin/env bash\n" (
      builtins.readFile ../harness/hooks/jcode-pre-tool-transform.sh
    );
  };

  # The mcpfs tool-list hook, spliced into session_start under the same
  # condition the mount service exists (hub on, mcpfs on). Empty when
  # either is off; the script itself also stays silent without a mount.
  mcpfsCommand = harness.hooks.mcpfsTools.command;
  mcpfsEnabled = mcpfsCommand != "";

  # Shared lifecycle notification commands (harness/notify.nix): empty when
  # notifications or the event are off. jcode observers carry their state in
  # JCODE_HOOK_* env vars, which notify-dispatch.sh reads; there is no stdin
  # payload to drain. jcode has no approval-prompt hook, so approval is not
  # wired here.
  notifyCommands = harness.notify.commands;
  notifyComplete = notifyCommands.complete;
  notifySessionEnd = notifyCommands.sessionEnd;

  harnessHooks = lib.optionalAttrs harness.enable {
    hooks = {
      session_start = [
        "${harness.hooks.refreshIndex.package}/bin/refresh-index .codegraph ${harness.codingAgentTools.codegraph.package}/bin/codegraph sync --quiet"
      ]
      ++ lib.optionals mcpfsEnabled [ mcpfsCommand ];
      pre_tool = lib.optionals (harness.sandbox.enable) [
        "${lib.getExe jcodePreTool} ${lib.getExe harness.hooks.fenceAudit.package}"
      ];
      pre_tool_timeout_ms = 10000;
      pre_tool_transform = [
        "${lib.getExe jcodePreToolTransform} ${harness.codingAgentTools.rtk.package}/bin/rtk ${lib.getExe harness.hooks.retrievalRedirect.package}"
      ];
      pre_tool_transform_timeout_ms = 2000;
      post_tool_feedback = [
        "${lib.getExe harness.hooks.toolingCheck.package}"
        "${lib.getExe harness.hooks.diffLintCheckFeedback.package}"
      ];
      post_tool_feedback_timeout_ms = 180000;
      turn_end = lib.optionals (notifyComplete != "") [ notifyComplete ];
      session_end = lib.optionals (notifySessionEnd != "") [ notifySessionEnd ];
    };
  };

  baseTools = [
    # "agentgrep"
    "apply_patch"
    "bash"
    "batch"
    # "bg"
    # "browser"
    # "compile_remote"
    # "conversation_search"
    "edit"
    # "gmail"
    "integration_tools"
    "invalid"
    "jcode_docs"
    # "ls"
    # "maintainer_feedback"
    "mcp"
    "memory"
    "open"
    # "panel"
    "read"
    "replace"
    # "schedule"
    # "session_search"
    # "side_panel"
    # "skill_manage"
    "swarm"
    "todo"
    # "webfetch"
    # "websearch"
    "write"
  ];

  # `disable_base_tools` and `enabled` can only control tools
  toolsSettings = {
    disable_base_tools = cfg.jcode.baseTools.enabled == [ ];
    enabled = cfg.jcode.baseTools.enabled;
  };

  generateSwarm = cfg.subagents.enable && builtins.elem "jcode" cfg.subagents.targets;
  allSubagentProfiles = cfg.subagents.profiles // cfg.subagents.extraProfiles;
  swarmWorkerProfiles = lib.filterAttrs (_: profile: searchModelByRole profile.model_role != null) (
    lib.optionalAttrs generateSwarm allSubagentProfiles
  );

  swarmProfile =
    swarmWorkerProfiles.worker or (
      if builtins.length (builtins.attrNames swarmWorkerProfiles) == 1 then
        builtins.head (builtins.attrValues swarmWorkerProfiles)
      else
        null
    );

  swarmSettings =
    (lib.optionalAttrs (swarmProfile != null) {
      swarm_model = (searchModelByRole swarmProfile.model_role).model;
      swarm_effort = swarmProfile.reasoning_effort;
      swarm_spawn_mode = "inline"; # visible, that spawns with tmux does not work on tmux
    })
    // cfg.jcode.swarm;

  swarmPrompt = lib.optionalAttrs generateSwarm ''
    # Sub-agent roles

    These are the worker roles available in this repo. Name one in the `label`
    of a `swarm spawn` call so the coordinator can route by role.

    ${lib.concatStringsSep "\n" (
      lib.mapAttrsToList (name: profile: "## ${name}\n\n${profile.instructions}") allSubagentProfiles
    )}
  '';

  settings = lib.my.deepMerge (lib.my.deepMerge (lib.my.deepMerge
    {
      tools = toolsSettings;
      features.check_updates = false;
      display.auto_server_reload = false;

      display.show_thinking = false;
      display.reasoning_display = "current";
      display.latex.rendering = "unicode";

      # Upstream defaults this true: it emits an unsolicited "KV cache
      # miss" line per call.
      features.kv_cache_miss_notices = false;

      features.swarm = true;

      # `reviewModel` is the whole model record (`provider` / `url` / `model`
      # / `roles`). `[autoreview].model` is `Option<String>`, so emitting the
      # record makes TOML type-check the table as a map and fail -- and one
      # bad key rejects the whole `config.toml`, which silently falls jcode
      # back to built-in defaults. Hence `.model`, as every other agent module
      # does with `searchModelByRole`.
      autoreview = lib.optionalAttrs (reviewModel != null) {
        enabled = true;
        model = reviewModel.model;
      };

      # Chrome this machine's TUI does not want. Upstream hard-wires all of
      # it; the patch adds the keys behind the upstream defaults, so this is
      # the only place that has to be revisited on a version bump.
      #   features.onboarding          - the telemetry notice plus the guided
      #                                  login walkthrough, which on a machine
      #                                  whose providers are all `auth = "none"`
      #                                  is a startup wall, not guidance.
      #   display.show_header          - everything above the transcript: the
      #                                  `jcode` / `server:` / `client:` identity
      #                                  lines with their version labels, the
      #                                  provider + model line, and the
      #                                  `/login to add provider` inventory with
      #                                  one dot per unconfigured provider.
      #   display.show_prompt_numbers  - the `1> ` turn counter on the input line.
      #   display.show_info_widget     - the model / provider / session / token
      #                                  / spend / git box docked in the right
      #                                  transcript margin. This one only sets the
      #                                  launch state: `info_widget_toggle`
      #                                  (Alt+I) still brings it back.
      # `keybinding_hints` is upstream, not from the patch: it silences the
      # "learn this keybinding" nudges and the periodic status tips, which are
      # the same class of unsolicited line.
      features.onboarding = false;
      display.show_header = false;
      display.show_prompt_numbers = false;
      display.show_info_widget = false;
      display.keybinding_hints = false;
      # `[provider]` holds the session defaults; `[providers.<name>]` holds the
      # profiles they select from.
      provider = lib.optionalAttrs (chatModel != null) {
        default_provider = chatModel.provider;
        default_model = chatModel.model;
      };
      providers = jcodeProviders;
    }
    (lib.optionalAttrs (swarmSettings != { }) { agents = swarmSettings; })
  ) harnessHooks) cfg.jcode.extraSettings;

  additionalPrompt = ''
    ## Jcode specific instructions

    ### Tools

    - Use the `batch` tool if available. This command allows you to run multiple requests in parallel.

    ### Skills

    - Identify relevant Skills based on the task requirements and
      available Skill descriptions.
    - When a Skill is relevant, load and follow its instructions
      before performing the work it covers.
    - Prefer applicable Skills over independently recreating
      their workflows or procedures.
    - Combine multiple Skills when the task spans multiple domains.
    - Re-evaluate Skill relevance when the task scope changes.
    - Do not load unrelated Skills or enumerate all available Skills.
    - Do not silently ignore clearly applicable Skills.

    ### Swarm and Subagents

    - Actively evaluate whether a task would benefit from delegation
      to swarm agents.
    - Prefer parallel execution when a task contains independent
      workstreams that can be investigated or executed concurrently.
    - Consider delegation for:
      - Independent codebase exploration and architecture analysis.
      - Research across different upstream projects or documentation.
      - Independent implementation and testing.
      - Separate code review and verification.
    - Decompose delegated work into clearly bounded subtasks.
    - Assign each agent a specific objective, scope, constraints,
      and expected deliverables.
    - Run independent subtasks concurrently whenever possible.
    - Avoid duplicate assignments and unnecessary delegation.
    - Do not delegate trivial tasks or inherently sequential work
      when coordination overhead exceeds the expected benefit.
    - Treat agent results as unverified input and verify important
      findings independently.
    - The main agent remains responsible for coordinating agents,
      integrating results, resolving conflicts, and completing
      the overall task.

    ### Spawning swarm workers

    Decide delegation at the start of every turn, before doing the work
    yourself. If part of the task can be delegated, spawn it first, then
    continue your own part while it runs.

    - Spawn with `swarm spawn`, always naming one of the roles listed in
      the swarm prompt as `label`; the coordinator routes by role.
    - Make the spawn subject specific: `[Action verb] + [Target/Scope] +
      [Context]`. Never `"research"`, `"explore"`, or empty.
    - Give every worker in its prompt: objective, explicit scope boundary,
      one-sentence completion criteria, the validation it must run, and
      the output shape (findings plus `file:line` evidence).
    - Spawn all independent workers in a single `batch` call. Sequential
      spawns throw away the parallelism that is the point of spawning.
    - 2-4 workers by default. Beyond that, coordination cost beats the
      speedup; scale up only for bulk mechanical work.
    - Pass only what the subtask needs. Never paste the parent transcript
      or unrelated history into a spawn prompt: it costs the worker context
      and it is how wrong assumptions propagate.
    - Parallel workers must not own the same files. When write ownership
      overlaps, sequence them instead.
    - Keep architecture decisions, integration, and final validation with
      yourself; delegate research, exploration, independent edits, and review.
    - A finished worker is idle, not done with its budget. Integrate its
      result, then `swarm stop` it rather than leaving it to accumulate.
    - For work that decomposes into a plan, prefer a `todo` lane with
      `lane_owner = "worker"` over hand-spawning: the lane queue spawns the
      worker when its prerequisites are met and keeps the plan in sync.
  '';
in
{
  options.my.home.ai.jcode = {
    enable = lib.mkEnableOption "Enable jcode agent";
    environmentVariables = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      description = "Additional environment variables set for jcode.";
    };
    baseTools = lib.mkOption {
      type = lib.types.submodule {
        options = {
          enabled = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = baseTools;
            defaultText = lib.literalExpression ''[ "agentgrep" ... ]'';
            description = ''
              Built-in tools to expose, matched literally against the names
              jcode ships. This is an allow-list over the whole tool surface,
              MCP tools included, so an entry here that names an MCP tool keeps
              it and a missing one drops it. The default is the full inventory
              jcode advertises, so declaring it pins the surface rather than
              narrowing it. Set to `[ ]` to expose MCP tools only.
            '';
            example = lib.literalExpression ''[ "read" "write" "bash" "mcp" ]'';
          };
        };
      };
      default = { };
      defaultText = lib.literalExpression "{ enabled = [ ...allBaseTools... ]; }";
      description = ''
        Which built-in tools the jcode agent exposes. `enabled` empty means
        base tools are hidden entirely, which is the point: it is the switch
        for "MCP-provided tools only", and the generated `[tools].enabled`
        allow-list is the way to name which of those survive.
      '';
    };
    swarm = lib.mkOption {
      type = lib.types.attrs;
      default = { };
      description = ''
        Swarm-wide behaviour for jcode, emitted into the `[agents]` table.

        This is only for the settings the shared `my.home.ai.subagents` schema
        has no word for. The per-role model, effort and instructions come from
        `my.home.ai.subagents.profiles`, and `swarm_model` / `swarm_effort` are
        derived from the `worker` role there; declaring a role again here would
        create a second source of truth. `sandbox_mode` has no counterpart
        because jcode's permission model is not per-agent.
      '';
    };
    extraSettings = lib.mkOption {
      type = lib.types.attrs;
      default = { };
      description = ''
        Extra jcode `config.toml` content, merged last. Merging is recursive
        and *concatenates* lists, so entries added to `hooks` or to
        `providers.<name>.models` are appended to the generated ones rather
        than replacing them.

        The swarm keys generated by this module are set here, so a key placed
        here wins over the generated one. `my.home.ai.jcode.swarm` is the
        typed route for the ones it covers; reach for this instead only for a
        swarm key added by a newer jcode than the option knows about.
      '';
    };
    extraMcpServers = lib.mkOption {
      type = lib.types.attrs;
      default = { };
      description = ''
        Extra jcode `mcp.json` content, merged last.
      '';
    };

  };

  config = lib.mkIf cfg.jcode.enable {
    home.packages = [
      jcode
    ];

    xdg.configFile = lib.mkMerge [
      {
        "jcode/config.toml.orig".source = lib.my.toToml settings; # see home.activation
        "jcode/mcp.json".source = pkgs.writeText "mcp.json" (
          builtins.toJSON { mcpServers = jcodeMcpServers; }
        );
        "jcode/skills" = lib.optionalAttrs harness.enable {
          source = harness.skillsDir;
          force = true;
        };
      }
      (lib.optionalAttrs
        (harness.enable && (harness.agentsMd.source != null || harness.agentsMd.text != ""))
        {
          "jcode/prompt-overlay.md".source = pkgs.writeText "prompt-overlay.md" (
            (builtins.readFile harness.agentsMd.source) + additionalPrompt
          );
        }
      )
      (lib.optionalAttrs generateSwarm {
        "jcode/swarm-prompt.md" = {
          source = pkgs.writeText "swarm-prompt.md" swarmPrompt;
          force = true;
        };
      })
    ];

    # Nothing indexes this history without ctx itself, hence the second gate on
    # `memory.enable`.
    xdg.dataFile = lib.mkIf config.my.home.ai.harness.memory.enable jcodeHistory.xdg.dataFile;
    systemd.user = lib.mkIf config.my.home.ai.harness.memory.enable jcodeHistory.systemd.user;

    # To use OAUTH provider
    home.activation."copy-jcode-config" = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
      rm -f ${config.xdg.configHome}/jcode/config.toml
      install -m 644 -D ${config.xdg.configHome}/jcode/config.toml{.orig,}
    '';
  };
}
