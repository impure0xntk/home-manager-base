{
  pkgs,
  lib,
  config,
  ...
}:
let
  cfg = config.my.home.languages.nix;

  statix = pkgs.unstable.statix;

  # For nixd
  formatterPath = lib.getExe pkgs.nixfmt;
  serverSettings = {
    "nixd" = {
      "formatting" = {
        "command" = [ formatterPath ];
      };
      options = cfg.currentConfigurations;
    };
    _flattenIgnore = true;
  };
in
{
  options.my.home.languages.nix = {
    enable = lib.mkEnableOption "Whether to enable nix language support.";
    currentConfigurations = lib.mkOption {
      type = lib.types.attrs;
      description = "Current configurations to handle nix language server";
      default = { };
      example = {
        nixos = {
          expr = "(builtins.getFlake \"/absolute/path/to/flake\").nixosConfigurations.<name>.options";
        };
        home-manager = {
          expr = "(builtins.getFlake \"/absolute/path/to/flake\").homeConfigurations.<name>.options";
        };
      };
    };
  };

  config = lib.mkIf cfg.enable {
    my.home.languages.nix.tooling = {
      extensions = [ ".nix" ];
      # `nix-instantiate` is the standalone parse-only binary; the `nix'
      # multicall has no `instantiate` subcommand and exits 1 on every
      # file, which made this lane block all nix edits unconditionally.
      syntax.command = [
        "${lib.getExe' pkgs.nix "nix-instantiate"}"
        "--parse"
        "{file}"
      ];
      # Diff-scoped only: statix errfmt (errorformat) over changed
      # files. File arguments (not --stdin) so errfmt carries the real
      # path reviewdog can match against the diff; --stdin reports
      # `<stdin>` and never matches. nixfmt has no diff-producing mode
      # (--check prints only "file: not formatted"), so formatting
      # stays with the repo-wide fmt task instead of a per-edit lane.
      diffLint = [
        {
          extensions = [ ".nix" ];
          command = [
            "${lib.getExe statix}"
            "check"
            "--format=errfmt"
            "{files}"
          ];
          errorformat = "%f>%l:%c:%t:%*[^:]:%m";
          mode = "added";
        }
      ];
    };

    my.home.editors = {
      lspConfig = {
        nixd = {
          cmd = [ "${lib.getExe pkgs.unstable.nixd}" ];
          settings = serverSettings;
        };
      };
      lspIntegrationConfig = lib.forEach [
        ''code_actions.statix.with({ command = "${lib.getExe statix}" })''
        ''diagnostics.statix.with({ command = "${lib.getExe statix}" })''
      ] (source: "null_ls.builtins.${source}");
    };

    home.packages = with pkgs; [
      nixfmt
      nix-tree
      nvd
      nurl
      hydra-check
      nix-update # update package versions/hashes in nix expressions
      flake-edit # edit flake.nix inputs (follow/pin/update)
    ];

    programs.nh = {
      enable = true;
      clean = {
        enable = true;
        dates = "weekly";
        extraArgs = "--keep 5 --keep-since 7d";
      };
    };

    programs.nix-index = {
      enable = true;
      enableBashIntegration = true;
      enableFishIntegration = true;
    };

    programs.nix-your-shell = {
      enable = true;
      enableFishIntegration = true;
    };

    programs.vscode = {
      profiles.default = {
        extensions = pkgs.nix4vscode.forVscode [
          "arrterian.nix-env-selector"
          "jnoortheen.nix-ide"
        ];

        userSettings = {
          "[nix]" = {
            "editor.defaultFormatter" = "jnoortheen.nix-ide";
          };
        }
        // lib.my.flatten "_flattenIgnore" {
          nix = rec {
            enableLanguageServer = true;
            serverPath = lib.getExe pkgs.nixd; # nixd depends old llvm(too large)...
            # The workaround of "textDocument/documentHighlight failed".
            # https://github.com/nix-community/vscode-nix-ide/issues/411
            hiddenLanguageServerErrors = [
              "textDocument/definition"
            ];
            inherit formatterPath serverSettings;
          };
        };
      };
    };
    programs.zed-editor = {
      userSettings = {
        languages.Nix.language_servers = [
          "nixd"
          "!nil"
        ];
        lsp.nixd = {
          binary.path = lib.getExe pkgs.unstable.nixd;
          settings = serverSettings."nixd";
        };
      };
    };
    programs.zed-editor-extensions = {
      packages = with pkgs.zed-extensions; [
        nix
      ];
    };

    my.home.ai.harness.sandbox.profiles =
      let
        allowedDomains = [
          "hydra.nixos.org" # For cache search
          "tracker.security.nixos.org" # For security triage
        ];
        settings = {
          network.allowedDomains = allowedDomains;
        };
      in
      {
        fence.settings = settings;
        yolo.settings = settings;
      };
  };
}
