{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.my.home.ai.harness.notify;

  # Evaluate backend command functions at build time.
  # Runtime placeholders are substituted by the dispatcher.
  evalCommand = command:
    if lib.isFunction command then
      let
        title = "__AI_NOTIFY_TITLE__";
        body = "__AI_NOTIFY_BODY__";
        template = command title body;
      in
        builtins.replaceStrings
          [
            (lib.escapeShellArg title)
            (lib.escapeShellArg body)
          ]
          [
            "$AI_NOTIFY_TITLE"
            "$AI_NOTIFY_BODY"
          ]
          template
    else
      command;
  # Build environment variables for all configured backends.
  backendEnvironment = lib.foldl' (
    env: backend:
    env
    // {
      "AI_HARNESS_NOTIFY_BACKEND_${backend.name}_CMD" =
        evalCommand backend.command;
      "AI_HARNESS_NOTIFY_BACKEND_${backend.name}_MODE" =
        if lib.isFunction backend.command then "template" else "stdin";
    }
    // lib.optionalAttrs (backend.environmentFile != null) {
      "AI_HARNESS_NOTIFY_BACKEND_${backend.name}_ENV" =
        toString backend.environmentFile;
    }
  ) { } cfg.backends;

  # Build the dispatcher with all configured backends.
  dispatch = pkgs.writeShellApplication {
    name = "ai-notify";

    excludeShellChecks = [
      "SC2016"
      "SC2089"
      "SC2090"
    ];

    text = lib.removePrefix "#!/usr/bin/env bash\n" (
      builtins.readFile ./hooks/notify-dispatch.sh
    );

    runtimeEnv = {
      AI_HARNESS_NOTIFY_DEBOUNCE_SECONDS =
        toString cfg.debounceSeconds;

      AI_HARNESS_NOTIFY_LOCAL_EXPIRE_MS =
        toString cfg.local.expireTimeMs;
    }
    // lib.optionalAttrs (cfg.local.notifySend != null) {
      AI_HARNESS_NOTIFY_LOCAL_CMD = cfg.local.notifySend;
    }
    // backendEnvironment;

    runtimeInputs = [
      pkgs.coreutils
      pkgs.jq
      pkgs.libnotify
    ]
    ++ lib.concatMap (backend: backend.runtimeInputs) cfg.backends;
  };

  # Pass backend names as positional arguments to the dispatcher.
  backendsArg = map (backend: backend.name) cfg.backends;

  commandFor = event:
    "${lib.getExe dispatch} ${
      lib.escapeShellArgs ([ event ] ++ backendsArg)
    }";

in
{
  options.my.home.ai.harness.notify = {
    enable = lib.mkEnableOption
      "agent lifecycle notifications (completion, approval, session end)";

    backends = lib.mkOption {
      type = lib.types.listOf (lib.types.submodule {
        options = {
          name = lib.mkOption {
            type = lib.types.str;
            description = "Unique identifier for this backend (used in env var names).";
          };

          command = lib.mkOption {
            type = lib.types.either lib.types.str (
              lib.types.functionTo (
                lib.types.functionTo lib.types.str
              )
            );

            description = ''
              Command or function to execute for sending notifications.

              If a string, it is executed as a shell command receiving JSON on stdin:
                {"event":"...","title":"...","body":"..."}

              If a function, it is called with:
                title: string -> body: string -> command: string

              The function is evaluated at build time with placeholder values.
            '';
          };

          environmentFile = lib.mkOption {
            type = lib.types.nullOr lib.types.path;
            default = null;
            description = "Path to a sops-generated env file with secrets for this backend. Read as data at send time; never sourced and never copied into the Nix store.";
          };

          runtimeInputs = lib.mkOption {
            type = lib.types.listOf lib.types.package;
            default = [ ];
            description = "Additional packages needed by this backend's command.";
          };
        };
      });

      default = [
        {
          name = "local";

          command = title: body:
            "${pkgs.libnotify}/bin/notify-send --category Agent --expire-time ${
              toString cfg.local.expireTimeMs
            } "
            + lib.escapeShellArg title
            + " "
            + lib.escapeShellArg body;

          environmentFile = null;
          runtimeInputs = [ pkgs.libnotify ];
        }
      ];

      description = ''
        List of notification backends. Each backend specifies a command or function
        to run and an optional sops env file for secrets.

        - As a string command: receives event, title, body via stdin as JSON.
        - As a function: called with (title, body) returning the shell command.
      '';
    };

    events = {
      complete = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Notify when a turn completes (Claude dialect `Stop`, jcode `turn_end`).";
      };

      approval = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = ''
          Notify when the agent is parked waiting for the user to approve a
          tool call (Claude dialect `Notification` / `PermissionRequest`).
          Agents without such an event simply never fire it.
        '';
      };

      sessionEnd = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Notify when a session ends (Claude dialect `SessionEnd`, jcode `session_end`).";
      };
    };

    debounceSeconds = lib.mkOption {
      type = lib.types.ints.unsigned;
      default = 30;
      description = ''
        Minimum seconds between two `complete` notifications for the same
        session. Approval and session-end events are never debounced.
      '';
    };

    local = {
      notifySend = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = "${pkgs.libnotify}/bin/notify-send --category Agent --expire-time ${toString cfg.local.expireTimeMs}";
        description = "Command for the built-in local backend (notify-send).";
      };

      expireTimeMs = lib.mkOption {
        type = lib.types.ints.unsigned;
        default = 10000;
        description = "How long a local notification stays on screen, in milliseconds.";
      };
    };

    commands = {
      complete = lib.mkOption {
        type = lib.types.str;
        readOnly = true;
        default = lib.optionalString (
          cfg.enable && cfg.events.complete
        ) (commandFor "complete");
        description = "Shared `complete` hook command line; empty when notifications or the event are off.";
      };

      approval = lib.mkOption {
        type = lib.types.str;
        readOnly = true;
        default = lib.optionalString (
          cfg.enable && cfg.events.approval
        ) (commandFor "approval");
        description = "Shared `approval` hook command line; empty when notifications or the event are off.";
      };

      sessionEnd = lib.mkOption {
        type = lib.types.str;
        readOnly = true;
        default = lib.optionalString (
          cfg.enable && cfg.events.sessionEnd
        ) (commandFor "session-end");
        description = "Shared `session-end` hook command line; empty when notifications or the event are off.";
      };
    };
  };

  config.assertions = [
    {
      assertion = cfg.enable -> (builtins.length cfg.backends > 0);
      message = "my.home.ai.harness.notify: at least one backend must be configured when notifications are enabled";
    }
  ];
}

