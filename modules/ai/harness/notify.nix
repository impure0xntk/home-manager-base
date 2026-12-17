{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.my.home.ai.harness.notify;

  # The dispatcher script (hooks/notify-dispatch.sh) does the payload
  # normalisation and sending; this module owns the policy around it: which
  # backends are selected, which events are wired, and where the secrets
  # for the external backends live. Hooks and agents only ever splice in the
  # derived `commands` below, the same empty-string-when-off convention the
  # mcpfs SessionStart command uses (hooks.mcpfsTools.command).
  dispatch = pkgs.writeShellApplication {
    name = "ai-notify";
    text = lib.removePrefix "#!/usr/bin/env bash\n" (builtins.readFile ./hooks/notify-dispatch.sh);
    runtimeEnv = {
      AI_HARNESS_NOTIFY_DEBOUNCE_SECONDS = toString cfg.debounceSeconds;
      AI_HARNESS_NOTIFY_LOCAL_EXPIRE_MS = toString cfg.local.expireTimeMs;
    }
    // lib.optionalAttrs (cfg.telegram.environmentFile != null) {
      AI_HARNESS_NOTIFY_TELEGRAM_ENV_FILE = cfg.telegram.environmentFile;
    }
    // lib.optionalAttrs (cfg.apprise.environmentFile != null) {
      AI_HARNESS_NOTIFY_APPRISE_ENV_FILE = cfg.apprise.environmentFile;
    };
    runtimeInputs = [
      pkgs.coreutils
      pkgs.jq
      pkgs.libnotify
    ]
    ++ lib.optionals (lib.elem "telegram" cfg.backends || lib.elem "apprise" cfg.backends) [
      pkgs.python3Packages.apprise
    ];
  };

  backendsArg = lib.escapeShellArgs cfg.backends;
  commandFor = event: "${lib.getExe dispatch} ${event} ${backendsArg}";
in
{
  options.my.home.ai.harness.notify = {
    enable = lib.mkEnableOption "agent lifecycle notifications (completion, approval, session end)";

    backends = lib.mkOption {
      type = lib.types.listOf (
        lib.types.enum [
          "local"
          "telegram"
          "apprise"
        ]
      );
      default = [ "local" ];
      description = ''
        Notification destinations the dispatcher sends to. An empty list is
        equivalent to disabling notifications for the events that stay wired.

        - `local`: `notify-send` (libnotify; on WSL the Windows toast
          replacement applies transparently).
        - `telegram`: Apprise with a bot token and chat id read from the
          sops env file at `telegram.environmentFile` (`TELEGRAM_BOT_TOKEN=`,
          `TELEGRAM_CHAT_ID=`).
        - `apprise`: Apprise with service URLs read from the sops env file at
          `apprise.environmentFile` (`APPRISE_URLS=` as a space-separated
          list of Apprise service URLs).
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

    local.expireTimeMs = lib.mkOption {
      type = lib.types.ints.unsigned;
      default = 10000;
      description = "How long a local notification stays on screen, in milliseconds. Matches the previous hardcoded Stop hook.";
    };

    telegram.environmentFile = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = ''
        Path to a sops-generated env file holding `TELEGRAM_BOT_TOKEN=` and
        `TELEGRAM_CHAT_ID=`. Read as data at send time; never sourced and
        never copied into the Nix store.
      '';
    };

    apprise.environmentFile = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = ''
        Path to a sops-generated env file holding `APPRISE_URLS=` as a
        space-separated list of Apprise service URLs. Read as data at send
        time; never sourced and never copied into the Nix store.
      '';
    };

    commands = {
      complete = lib.mkOption {
        type = lib.types.str;
        readOnly = true;
        default = lib.optionalString (cfg.enable && cfg.events.complete) (commandFor "complete");
        description = "Shared `complete` hook command line; empty when notifications or the event are off.";
      };
      approval = lib.mkOption {
        type = lib.types.str;
        readOnly = true;
        default = lib.optionalString (cfg.enable && cfg.events.approval) (commandFor "approval");
        description = "Shared `approval` hook command line; empty when notifications or the event are off.";
      };
      sessionEnd = lib.mkOption {
        type = lib.types.str;
        readOnly = true;
        default = lib.optionalString (cfg.enable && cfg.events.sessionEnd) (commandFor "session-end");
        description = "Shared `session-end` hook command line; empty when notifications or the event are off.";
      };
    };
  };

  config.assertions = [
    {
      assertion = !(lib.elem "telegram" cfg.backends) || cfg.telegram.environmentFile != null;
      message = "my.home.ai.harness.notify: the telegram backend needs telegram.environmentFile pointing at a sops env file with TELEGRAM_BOT_TOKEN and TELEGRAM_CHAT_ID";
    }
    {
      assertion = !(lib.elem "apprise" cfg.backends) || cfg.apprise.environmentFile != null;
      message = "my.home.ai.harness.notify: the apprise backend needs apprise.environmentFile pointing at a sops env file with APPRISE_URLS";
    }
  ];
}
