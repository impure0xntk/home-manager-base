# hermes-agent keeps its state under `$HOME/.hermes`, so nothing it reads is
# reached through `xdg.configFile`. What is worth pinning is everything the
# remote wiring can get wrong silently:
#
# - `terminal.backend` must carry the ssh endpoint in Hermes' own keys
#   (`ssh_host`, `ssh_user`, ...). Under the `gateway` backend with
#   `remoteOnly` on, `terminal` mirrors the gateway (name plus
#   `backend.url`) so execution is not re-pinned to this host; this
#   synthetic evaluation stays on the ssh backend, so the ssh pins
#   below cover the terminal shape and the gateway mirror is pinned
#   by the machine evaluation instead.
# - `remoteOnly` (on under the remote backends) has to drop the UI at
#   package level: the wrapper's `HERMES_TUI_DIR` / `HERMES_WEB_DIST` point
#   at the stub frontend, and the real `hermes-frontend` build never enters
#   the closure.
# - `config.yaml` / skills / `AGENTS.md` are materialized as real files by
#   activation from `.orig` sources under `~/.hermes`; a plain store symlink
#   there loads nothing.
# - The harness hooks are wired in Hermes' dialect: session start carries
#   refresh-index and the mcpfs tool list, pre-tool carries fence-audit
#   (its `decision: block` dialect is accepted verbatim) and
#   retrieval-redirect, post-tool carries the tooling/diff-lint adapters.
#   `hooks_auto_accept` has to be on, or Hermes refuses to run a shell hook
#   it has never seen approved.
{
  config,
  lib,
  ...
}:

let
  harness = config.my.home.ai.harness;

  read = path: builtins.unsafeDiscardStringContext (builtins.readFile path);
  hasHermesFile = name: builtins.hasAttr name config.home.file;
  hermesHome = "${config.home.homeDirectory}/.hermes";

  # The generated config.yaml is YAML; read it back through remarshal-free
  # remarshalling is overkill here: the module renders via
  # `lib.my.toYaml`, so the assertions below read the raw text the same way
  # goose's tests do is not available; instead parse with the YAML format
  # the module used is not possible in a plain module either. The test
  # therefore asserts on the rendered text directly, which is also what
  # Hermes reads.
  configText = read config.home.file.".hermes/config.yaml.orig".source;

  # The sandbox render is the only place the state-root allowance is
  # observable, so it is pinned there for the default profiles the module
  # writes to (`fence` and `yolo`), in all three lists hermes needs.
  fenceProfiles = lib.mapAttrs' (name: entry: {
    inherit name;
    value = builtins.fromJSON entry.text;
  }) (lib.filterAttrs (name: _: lib.hasPrefix "fence/" name) config.xdg.configFile);

  # Provider expectations are derived from the evaluated list instead of
  # this module's own declarations, because the other test modules in the
  # same synthetic evaluation contribute providers with chat roles too.
  cfgProviders = config.my.home.ai.providers;
  chatProvider = lib.findFirst (p: lib.any (m: lib.elem "chat" m.roles) p.models) null cfgProviders;
  chatModel =
    if chatProvider == null then
      null
    else
      lib.findFirst (m: lib.elem "chat" m.roles) null chatProvider.models;
in
{
  config = {
    my.home.ai.harness.enable = true;
    my.home.ai.harness.sandbox.enable = true;
    my.home.ai.hermesAgent = {
      enable = true;
      backend = "ssh";
      ssh = {
        host = "oci-arm";
        user = "nixos";
      };
    };
    my.home.ai.providers = [
      {
        name = "hermes-test-local";
        url = "http://localhost:4000";
        isLocal = true;
        models = [
          {
            model = "chat-model";
            roles = [ "chat" ];
          }
        ];
      }
      {
        name = "hermes-test-remote";
        url = "https://api.example.com";
        api-key-env = "HERMES_TEST_API_KEY";
        models = [
          {
            model = "remote-chat-model";
            roles = [ "chat" ];
          }
        ];
      }
    ];

    assertions = [
      {
        assertion = hasHermesFile ".hermes/config.yaml.orig";
        message = "hermes's config must be written under $HOME/.hermes as a .orig source materialized by activation, not through XDG config home.";
      }
      {
        assertion = lib.hasInfix "backend: ssh" configText;
        message = "the ssh backend must write terminal.backend = ssh, or tool calls run on this host instead of the remote.";
      }
      {
        assertion = lib.hasInfix "ssh_host: oci-arm" configText && lib.hasInfix "ssh_user: nixos" configText;
        message = "the ssh backend must carry ssh_host and ssh_user in Hermes' own keys; TERMINAL_SSH_* env alone would be a second source of truth.";
      }
      {
        assertion =
          lib.hasInfix "provider: custom:${chatProvider.name}" configText
          && lib.hasInfix "default: ${chatModel.model}" configText;
        message = "the main model must route through the named custom provider carrying the chat role, or hermes opens on whatever it resolves by default.";
      }
      {
        assertion = lib.hasInfix "base_url: http://localhost:4000/v1" configText;
        message = "every provider must carry the /v1 suffix, because hermes appends nothing to the endpoint it is given.";
      }
      {
        assertion = lib.hasInfix "key_env: HERMES_TEST_API_KEY" configText;
        message = "a provider api-key-env must be declared as key_env naming the variable, never the value.";
      }
      {
        assertion =
          (config.my.home.mcp.hub.client.enable && config.my.home.mcp.mcpfs.enable)
          != lib.hasInfix "mcp_servers:" configText;
        message = "the harness MCP registry must land under mcp_servers in config.yaml.";
      }
      {
        assertion = lib.hasInfix "hooks_auto_accept: true" configText;
        message = "hooks_auto_accept must be on when hooks are declared, or hermes refuses to run a shell hook it has never seen approved.";
      }
      {
        assertion = lib.hasInfix "fence-audit" configText;
        message = "the fence audit hook must be wired under pre_tool_call when the sandbox is enabled.";
      }
      {
        assertion = config.my.home.ai.hermesAgent.remoteOnly;
        message = "remoteOnly must default on under the ssh backend, or the client ships the full dashboard/TUI frontend.";
      }
      {
        assertion =
          let
            wrapper = config.my.home.ai.hermesAgent.package;
            args = wrapper.unwrapped.passthru.wrapperArgs {
              out = wrapper.unwrapped;
              env = wrapper.passthru.pythonEnv;
            };
          in
          (wrapper.unwrapped.passthru.hermes-frontend.name or "") == "hermes-frontend-stub"
          && builtins.elem "${wrapper.unwrapped.passthru.hermes-frontend}/lib/hermes-tui" args;
        message = "under remoteOnly the wrapper must point HERMES_TUI_DIR and HERMES_WEB_DIST at the stub frontend, or the real web app still ships.";
      }
      {
        assertion =
          hasHermesFile ".hermes/skills.orig"
          && hasHermesFile ".hermes/AGENTS.md.orig"
          && !hasHermesFile ".hermes/skills"
          && !hasHermesFile ".hermes/AGENTS.md"
          && lib.hasAttr "installHermesGlobals" config.home.activation
          && lib.hasAttr "installHermesConfig" config.home.activation;
        message = "the harness skills and AGENTS.md must reach hermes as real files materialized by activation from .orig sources, or a store symlink under ~/.hermes loads neither.";
      }
      {
        assertion = lib.hasInfix "hermes-agent specific instructions" (
          read config.home.file.".hermes/AGENTS.md.orig".source
        );
        message = "the hermes AGENTS.md source must carry the hermes-specific prompt past the harness document.";
      }
      {
        assertion =
          lib.all (name: builtins.hasAttr "fence/${name}.json" fenceProfiles) [
            "fence"
            "yolo"
          ]
          && lib.all
            (
              profile:
              lib.elem hermesHome (profile.filesystem.allowRead or [ ])
              && lib.elem hermesHome (profile.filesystem.allowWrite or [ ])
              && lib.elem hermesHome (profile.filesystem.allowExecute or [ ])
            )
            (lib.attrValues (
              builtins.intersectAttrs {
                "fence/fence.json" = { };
                "fence/yolo.json" = { };
              } fenceProfiles
            ));
        message = "with hermes-agent enabled, the default sandbox profiles (fence and yolo) must allow read, write and execute on $HOME/.hermes, or hermes cannot start inside fence-worktree.";
      }
    ];
  };
}
