{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.my.home.languages.markdown;

  rumdlConfigPath = lib.my.toToml cfg.lint.config;
  mplsArgs = ["--theme" "dark" "--enable-emoji" "--enable-footnotes" "--enable-wikilinks" "--no-auto" ];
in
{
  options.my.home.languages.markdown = {
    enable = lib.mkEnableOption "Whether to enable markdown language support.";
    lint.config = lib.mkOption {
      type = lib.types.attrs;
      default = {
        MD007 = {
          indent = 4;
        };
        MD013 = false;
      };
      description = "Markdownlint config.";
    };
  };
  config = lib.mkIf cfg.enable {
    my.home.languages.markdown.tooling = {
      extensions = [ ".md" ".markdown" ];
      diagnostics = [
        { command = [ "${lib.getExe pkgs.unstable.rumdl}" "check" "--config" "${rumdlConfigPath}" "{file}" ]; }
      ];
      # rumdl's `fmt --check` reports formatting diffs without writing,
      # mirroring the other languages' check-only formatter lanes; the
      # diagnostics lane above covers lint rules with no autofix.
      formatter = {
        command = [ "${lib.getExe pkgs.unstable.rumdl}" "fmt" "--check" "--config" "${rumdlConfigPath}" "{file}" ];
        scope = "checkOnly";
        rewrite = "checkOnly";
      };
    };

    my.home.editors.lspConfig = {
      marksman.cmd = [ "${lib.getExe pkgs.unstable.marksman}" "server" ];
      markdown_oxide.cmd = [ "${lib.getExe pkgs.unstable.markdown-oxide}" "server" ];
      panache.cmd = [ "${lib.getExe pkgs.unstable.panache}" "lsp" ];
      rumdl.cmd = [ "${lib.getExe pkgs.unstable.rumdl}" "server"
        "--config" rumdlConfigPath ];

      # Previewer
      mpls.cmd = [ "${lib.getExe pkgs.unstable.mpls}" ] ++ mplsArgs;
    };
    programs.vscode.profiles.default = {
      extensions = (pkgs.nix4vscode.forVscode [
        "rvben.rumdl"
        "arr.marksman"
        "jolars.panache"
      ]) ++ (with pkgs.my; [
        vscode-extension-mpls-vscode-client
      ]);
      userSettings = {
        "[markdown]" = {
          "editor.defaultFormatter" = "rvben.rumdl";
        };
        "rumdl.configPath" = rumdlConfigPath; # workaround of infinite recursion
      } // lib.my.flatten "_flattenIgnore" {
        rumdl = {
          server.path = "${lib.getExe pkgs.unstable.rumdl}";
          fixOnSave = false;
        };
        marksman = {
          customCommand = "${pkgs.unstable.marksman}/bin/marksman";
          trace.server = "messages";
        };
        mpls = {
          executablePath = lib.getExe pkgs.unstable.mpls;
          optionalArguments = mplsArgs;
          shutdownWhenAllClosed = true;
        };
        panache = {
          executableStrategy = "path";
          commandPath = lib.getExe pkgs.unstable.panache;
        };
      };
    };
    programs.zed-editor = {
      userSettings = {
        lsp = {
          rumdl = {
            binary = {
              path = lib.getExe pkgs.unstable.rumdl;
              arguments = [ "server" ];
            };
            settings = {
              enableAutoFix = true;
            };
          };
          marksman.binary.path = lib.getExe pkgs.unstable.marksman;
          # mpls.binary.path = lib.getExe pkgs.unstable.mpls;
          panache-language-server.binary = {
            path = lib.getExe pkgs.unstable.panache;
            arguments = [ "lsp" ];
          };
        };
      };
    };
    programs.zed-editor-extensions = {
      packages = with pkgs.zed-extensions; [
        rumdl
        marksman
        # mpls
        panache-language-server
      ];
    };
  };

}
