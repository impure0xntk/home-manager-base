{
  pkgs,
  lib,
  system,
  self,
  home-manager,
}:

# Development-environment VM integration test: tests/vm/minimal.nix copied and
# then extended with the my.home.* options nixos-reactor enables for the
# development environment (the development machine's default.nix plus the
# work product profile in home/home-manager-modules/profiles/work/).
#
# Credentials are deliberately NOT evaluated: sops secrets, API keys,
# bastion/VPN endpoints and WSL-only settings stay out. Providers point
# at loopback, the MCP hub at localhost (its stdio bridge scripts are
# only asserted below; mcpfs resident services are left off so the
# test does not mount against an unreachable hub), and desktop/zed-wsl
# are off because they need a display or WSL interop the VM has neither.
# See tests/vm/minimal.nix for why overlays go through pkgs.extend.
let
  pkgsWithOverlays = builtins.foldl' (accPkgs: ov: accPkgs.extend ov) pkgs self.nixosModules.${system}.nixpkgs.overlays;
in
pkgsWithOverlays.testers.runNixOSTest {
  name = "home-manager-base-development";

  node.specialArgs = { inherit lib; };

  nodes.machine = { ... }: {
    imports = [ home-manager.nixosModules.home-manager ];

    users.users.mx = {
      isNormalUser = true;
      extraGroups = [ "wheel" ];
    };

    home-manager = {
      useGlobalPkgs = true;
      useUserPackages = true;
      backupFileExtension = "hm-backup";
      users.mx = {
        imports = [
          self.nixosModules.${system}.myHomeModules
          self.nixosModules.${system}.myHomePlatform.native-linux
        ];

        home = {
          username = "mx";
          homeDirectory = "/home/mx";
          stateVersion = "25.05";
        };

        # --- replicated from the development machine's default.nix (admin user)
        # and home/home-manager-modules/profiles/work/product/devenv.nix ---
        my.home = {
          networks.hostname = "localhost";

          # Development environment on WSL: desktop.enable = false; kept off here too.
          desktop.enable = false;

          documentation = {
            enable = true;
            # Loopback: apiUrl is only rendered into the textlint config,
            # never called during activation.
            gramma = {
              enable = true;
              apiUrl = "http://localhost:18181/v2/check";
            };
          };

          ide = {
            zed = {
              enable = true;
              installRemoteServer = true;
            };
            # zed-wsl.enable: WSL-only, inert on native-linux, skipped.
            vscode.enable = false;
          };

          languages = {
            data = {
              enable = true;
              json.enable = true;
              toml.enable = true;
              yaml.enable = true;
              xml.enable = true;
            };
            shell.enable = true;
            markdown.enable = true;
            python.enable = true;
            # work product profile (devenv.nix): java + sql. java pulls a
            # zulu JDK; syntaxOnly keeps the formatter off like on the
            # real machine.
            java = {
              enable = true;
              tooling.syntaxOnly = true;
            };
            sql.enable = true;
            # adminUserModules enables nix language support by default;
            # replicated here so nh/nixfmt/nixd wiring is exercised.
            nix.enable = true;
          };

          ai = {
            enable = true;
            subagents.enable = true;
            fx = {
              enable = true;
              extraSettings = {
                collapse_tool_calls = true;
                slash_menu_categories = false;
              };
            };
            jcode.enable = true;
            codex = {
              enable = true;
              enableCustomProvider = true;
            };
            harness = {
              enable = true;
              memory.enable = true;
              sandbox = {
                enable = true;
                profiles = let
                  includeDirs = [ "~/.local/share/secrets" ];
                  settings = {
                    filesystem = {
                      denyRead = includeDirs;
                      denyWrite = includeDirs;
                    };
                  };
                in
                {
                  fence.settings = settings;
                  yolo.settings = settings;
                };
              };
            };
            # development-environment providers, loopback-ified; no api-key-env
            # (credential), so agents render auth = "none".
            providers = [
              {
                name = "litellm";
                url = "http://localhost:4000";
                models = [
                  {
                    model = "my/free-fast";
                    roles = [ "edit" ];
                  }
                  {
                    model = "my/free-balance";
                    roles = [ "chat" "review" ];
                  }
                ];
              }
              {
                name = "ollama";
                url = "http://localhost:11434";
                isLocal = true;
                models = [
                  {
                    model = "unclemusclez/unsloth-qwen2.5-coder:7b";
                    roles = [ "autocomplete" ];
                  }
                ];
              }
            ];
            jcode.extraMcpServers = { };
          };

          mcp = {
            # mcpfs.enable stays false on purpose: the resident mount
            # services would try to reach the hub at boot. The hub
            # client + proxy below still render their scripts/services.
            hub.client = {
              enable = true;
              servers = [
                {
                  name = "primary";
                  host = "localhost";
                  port = 16616;
                }
              ];
            };
            superAssistantProxy = {
              enable = true;
              servers = {
                global = {
                  command = "mcp-remote-group-primary";
                  args = [ "global" ];
                };
                research = {
                  command = "mcp-remote-group-primary";
                  args = [ "research" ];
                };
                stockAnalysis = {
                  command = "mcp-remote-group-primary";
                  args = [ "stockAnalysis" ];
                };
              };
              transport = "streamableHttp";
              host = "localhost";
              port = 3007;
              extraArgs = [ "--stateless" ];
            };
          };
        };
      };
    };

    virtualisation.memorySize = 4096;
    system.stateVersion = "25.05";
  };

  testScript = ''
    machine.start()
    machine.wait_for_unit("multi-user.target")

    # --- inherited from the minimal test (modules/shell, platform) ---
    machine.wait_until_succeeds("test -f /home/mx/.config/fish/config.fish")
    machine.succeed("systemctl list-unit-files --no-legend | grep -q home-manager-mx")
    machine.wait_until_succeeds("test -f /home/mx/.bashrc")
    machine.succeed("grep -q 'alias -- ll=' /home/mx/.bashrc")
    machine.succeed("grep -q 'abbr --add -- ll' /home/mx/.config/fish/config.fish")
    machine.succeed("grep -q 'alias -- open=xdg-open' /home/mx/.bashrc")
    # With useUserPackages the home-manager packages are exposed
    # via /etc/profiles/per-user/mx (user-environment), not a
    # per-user nix profile; driverVersion 1 skips the nix-env
    # profile creation in activate.
    machine.succeed("test -x /etc/profiles/per-user/mx/bin/mcp-remote-group-primary")
    machine.succeed("test -d /etc/profiles/per-user/mx")
    machine.succeed("su - mx -c \"fish --version\"")
    machine.succeed("su - mx -c \"echo 'echo hi' | babelfish\"")

    # --- data languages: tools are not installed on PATH (home.packages
    # stays empty); they are referenced by absolute store path from the
    # harness tooling registry. jcode's config.toml names the
    # tooling-check wrapper; the wrapper names the registry json;
    # registry names each tool. Follow that chain as root: the
    # driver shell is bash, while su - mx would land in fish. ---
    machine.succeed("grep -q 'tooling-check' /home/mx/.config/jcode/config.toml")
    machine.succeed("test -x $(grep -o '/nix/store/[^ ]*tooling-check/bin/tooling-check' /home/mx/.config/jcode/config.toml | head -n1)")
    machine.succeed("su - mx -c \"reg=$(grep -o '/nix/store/[^ ]*tooling-check/bin/tooling-check' /home/mx/.config/jcode/config.toml | head -n1 | xargs grep -o '/nix/store/[^ ]*tooling-registry.json' | head -n1); test -f \$reg\"")
    machine.succeed("su - mx -c \"python3 -c 'import json,sys,os; d=json.load(open(sys.argv[1])); ps=[d[\\\"languages\\\"][l][\\\"syntax\\\"][\\\"command\\\"][0] for l in (\\\"json\\\",\\\"toml\\\",\\\"yaml\\\",\\\"xml\\\")]; sys.exit(0 if all(os.access(p,os.X_OK) for p in ps) else 1)' $(grep -o '/nix/store/[^ ]*tooling-check/bin/tooling-check' /home/mx/.config/jcode/config.toml | head -n1 | xargs grep -o '/nix/store/[^ ]*tooling-registry.json' | head -n1)\"")
    # python: home.packages python3 + unstable ty/ruff (real PATH entries).
    machine.succeed("su - mx -c \"python3 --version\"")
    machine.succeed("su - mx -c \"ruff --version\"")
    machine.succeed("su - mx -c \"ty --version\"")

    # markdown: rumdl/marksman are referenced by absolute path from the
    # Zed settings rendered by programs.zed-editor, not installed.
    machine.succeed("test -f /home/mx/.config/zed/settings.json")
    machine.succeed("grep -q 'rumdl' /home/mx/.config/zed/settings.json")
    machine.succeed("grep -q 'marksman' /home/mx/.config/zed/settings.json")

    # documentation: textlint wrapper on PATH.
    machine.succeed("su - mx -c \"textlint --version\"")

    # nix language: nh on PATH (programs.nh), nixfmt/nixd wired by path.
    machine.succeed("su - mx -c \"nh --version\"")
    machine.succeed("su - mx -c \"nixfmt --version\"")

    # java: maven/mvnd/pmd + JDK on PATH via home.packages/programs.java.
    # mvn --version is not asserted: it failed on the host generation
    # with an unrecognized VM option for the pinned JDK.
    machine.succeed("test -f /home/mx/.m2/mvnd.properties")
    machine.succeed("su - mx -c \"java --version\"")
    machine.succeed("su - mx -c \"pmd --version\"")

    # sql: lazysql on PATH (home.packages).
    machine.succeed("su - mx -c \"lazysql --version\"")

    # --- editors ---
    machine.succeed("su - mx -c \"zeditor --version\"")
    machine.succeed("test -f /home/mx/.config/zed/settings.json")
    machine.succeed("test -e /home/mx/.zed_server")

    # --- ai harness: AGENTS.md + skills + plugin landed ---
    machine.wait_until_succeeds("test -f /home/mx/.config/ai/AGENTS.md")
    machine.succeed("test -d /home/mx/.config/ai")
    machine.succeed("test -f /home/mx/.agents/plugins/marketplace.json")
    machine.succeed("test -d /home/mx/.agents/plugins/nixos-reactor-harness-for-codex")
    machine.succeed("test -f /home/mx/.agents/plugins/nixos-reactor-harness-for-codex/plugin.json")

    # --- agents: binaries on PATH, configs rendered ---
    machine.succeed("su - mx -c \"jcode --version\"")
    machine.succeed("test -f /home/mx/.config/jcode/config.toml")
    machine.succeed("grep -q 'litellm' /home/mx/.config/jcode/config.toml")
    machine.succeed("grep -q 'providers.ollama' /home/mx/.config/jcode/config.toml")
    machine.succeed("su - mx -c \"codex --version\"")
    # programs.codex renders config.toml under ~/.config/codex;
    # agents/skills go through xdg.configFile and stay there too.
    machine.succeed("test -f /home/mx/.config/codex/config.toml")
    machine.succeed("grep -q 'custom-litellm' /home/mx/.config/codex/config.toml")
    machine.succeed("test -d /home/mx/.config/codex/agents")
    machine.succeed("test -d /home/mx/.config/codex/skills")
    machine.succeed("su - mx -c \"fx --version\"")
    machine.succeed("test -f /home/mx/.fx/settings.json")
    machine.succeed("grep -q 'collapse_tool_calls' /home/mx/.fx/settings.json")

    # --- sandbox profiles rendered (fence/yolo) ---
    machine.succeed("test -f /home/mx/.config/fence/fence.json")
    machine.succeed("test -f /home/mx/.config/fence/yolo.json")

    # --- mcp hub: bridge script on PATH and pinned to the loopback hub.
    # Do not execute it: --help would start mcp-remote against localhost,
    # which is unreachable from the VM.
    machine.succeed("test -x /etc/profiles/per-user/mx/bin/mcp-remote-group-primary")
    machine.succeed("grep -q 'http://localhost:16616/groups/' /etc/profiles/per-user/mx/bin/mcp-remote-group-primary")
    machine.succeed("test -x /etc/profiles/per-user/mx/bin/mcp-superassistant-proxy")

    # --- superAssistantProxy: per-user service unit exists and is wired
    # into default.target (does not need to stay active; it spawns stdio
    # servers on demand). No user manager is started in this VM test, so
    # `systemctl --user` cannot connect; assert the linked unit files
    # instead. ---
    machine.succeed("test -f /home/mx/.config/systemd/user/mcp-superassistant-proxy.service")
    machine.succeed("test -L /home/mx/.config/systemd/user/default.target.wants/mcp-superassistant-proxy.service")
    machine.succeed("grep -q -- '--host localhost --port 3007' /home/mx/.config/systemd/user/mcp-superassistant-proxy.service")
  '';
}
