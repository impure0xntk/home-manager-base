# fx keeps its whole configuration under `$HOME/.fx`, so nothing it reads can
# be reached through `xdg.configFile`. What is worth pinning is everything fx
# refuses rather than ignores: `configured_provider.zig` drops the entire
# providers table on one invalid entry, so a bad base_url, a bad connection id
# or an inverted token budget leaves fx with no connection at all. The rest are
# the places fx diverges from codex, jcode and qwen-code:
#
# - MCP servers live in their own `~/.fx/mcp.json` under `mcpServers`, with the
#   command as one argv list rather than a command plus args.
# - A provider with no credential declares `auth.type = "none"` instead of
#   naming a placeholder variable, because fx names only the variable and
#   omits the header when there is none.
# - `provider` and `models` select one connection; every declared provider
#   still gets its own entry under `providers`.
# - fx 0.0.19 reads its hooks from `~/.fx/hooks.json` behind
#   `experimental.hooks`, and runs a hook file only while its sha256 is
#   approved in `~/.fx/hooks-trust.json`. The harness hooks are wired into
#   that file, and the trust approval is written at activation, so the test
#   pins the declared hooks and the switch that enables them.
{
  config,
  lib,
  ...
}:

let
  harness = config.my.home.ai.harness;

  # Store paths inside generated files come back with string context, which
  # `fromJSON` refuses; the assertions are about content, so context is
  # dropped.
  read = path: builtins.unsafeDiscardStringContext (builtins.readFile path);
  hasFxFile = name: builtins.hasAttr name config.home.file;

  settings = builtins.fromJSON (read config.home.file.".fx/settings.json.orig".source);
  mcp = builtins.fromJSON (read config.home.file.".fx/mcp.json".source);
  hooks = builtins.fromJSON (read config.home.file.".fx/hooks.json".source);

  # fx keeps every bit of its state under `$HOME/.fx` and writes there on
  # ordinary use, so an fx that cannot see that directory in the sandbox
  # fails to start inside fence-worktree. The sandbox render is the only
  # place the allowance is observable, so it is pinned there for the
  # default profiles the module writes to (`fence` and `yolo`), in all
  # three lists fx needs: read for its configuration and rules, write for
  # its sessions and state, and execute because the directory carries the
  # hook scripts it runs.
  fenceProfiles = lib.mapAttrs' (name: entry: {
    inherit name;
    value = builtins.fromJSON entry.text;
  }) (lib.filterAttrs (name: _: lib.hasPrefix "fence/" name) config.xdg.configFile);
  fxHome = "${config.home.homeDirectory}/.fx";

  local = settings.providers.fx-test-local;
  remote = settings.providers.fx-test-remote;
  # ids must match [A-Za-z][A-Za-z0-9_-]*; anything else has to be scrubbed
  # rather than emitted, or the whole table is dropped.
  dotted = settings.providers.fx-test-dotted;
  reserved = settings.providers.local-Gateway;

  serverNames = builtins.attrNames mcp.mcpServers;

  # `providers` is a concatenating list, so other test modules in the same
  # synthetic evaluation contribute their own providers and the chat/review
  # roles resolve to whichever provider comes first. The assertions below
  # therefore derive their expectations from the evaluated list instead of
  # assuming this module's four providers are the only ones present.
  cfgProviders = config.my.home.ai.providers;
  chatProvider = lib.findFirst (p: lib.any (m: lib.elem "chat" m.roles) p.models) null cfgProviders;
  reviewProvider = lib.findFirst (
    p: lib.any (m: lib.elem "review" m.roles) p.models
  ) null cfgProviders;
  reviewModel =
    if reviewProvider == null then
      null
    else
      lib.findFirst (m: lib.elem "review" m.roles) null reviewProvider.models;
  sameProviderReview =
    chatProvider != null && reviewProvider != null && reviewProvider.name == chatProvider.name;
in

{
  config = {
    my.home.ai.harness.enable = true;
    my.home.ai.harness.sandbox.enable = true;
    my.home.ai.fx.enable = true;

    my.home.ai.providers = [
      {
        name = "fx-test-local";
        url = "http://localhost:4000";
        isLocal = true;
        models = [
          {
            model = "chat-model";
            roles = [ "chat" ];
          }
          {
            model = "edit-model";
            roles = [ "edit" ];
          }
          {
            model = "embed-model";
            roles = [ "embed" ];
          }
        ];
      }
      {
        name = "fx-test-remote";
        url = "https://api.example.com";
        api-key-env = "FX_TEST_API_KEY";
        models = [
          {
            model = "remote-chat-model";
            roles = [ "chat" ];
          }
          {
            model = "remote-review-model";
            roles = [ "review" ];
          }
        ];
      }
      {
        name = "fx.test-dotted";
        url = "http://127.0.0.1:4000";
        models = [
          {
            model = "dotted-chat-model";
            roles = [ "chat" ];
          }
        ];
      }
      # `gateway`, `codex` and `grok` are reserved case-insensitively.
      {
        name = "Gateway";
        url = "http://localhost:4001";
        models = [
          {
            model = "reserved-chat-model";
            roles = [ "chat" ];
          }
        ];
      }
    ];

    assertions = [
      {
        # fx derives this directory from `$HOME` alone and exposes no variable
        # to move it, so `home.file` is the only route in.
        assertion = hasFxFile ".fx/settings.json.orig" && hasFxFile ".fx/mcp.json";
        message = "fx's settings and MCP files must be written under the home directory, not XDG config home.";
      }
      {
        # `mcp.json` is a sibling of settings.json, not a table inside it.
        assertion = !builtins.hasAttr "mcpServers" settings;
        message = "fx reads MCP servers from its own mcp.json, never from settings.json.";
      }
      {
        assertion = builtins.hasAttr "mcpServers" mcp;
        message = "fx reads its MCP file under the mcpServers key.";
      }
      {
        assertion = serverNames == builtins.attrNames harness.mcpServers;
        message = "fx must register exactly the harness MCP server registry.";
      }
      {
        # fx takes the command as one argv list, so a `command` string plus a
        # separate `args` array would either drop the arguments or try to run
        # one long word.
        assertion = lib.all (
          server:
          server.type == "stdio" && builtins.isList server.command && builtins.length server.command > 0
        ) (builtins.attrValues mcp.mcpServers);
        message = "every fx MCP server must be a stdio server whose command is one argv list including its arguments.";
      }
      {
        assertion = local.base_url == "http://localhost:4000/v1";
        message = "fx base_url must carry the /v1 prefix, because fx appends /chat/completions to whatever it is given.";
      }
      {
        assertion = remote.base_url == "https://api.example.com/v1";
        message = "fx base_url must carry the /v1 prefix, because fx appends /chat/completions to whatever it is given.";
      }
      {
        assertion = local.auth == { type = "none"; };
        message = "a fx provider without api-key-env must declare auth type none, so fx omits the header instead of naming an unset variable.";
      }
      {
        assertion =
          remote.auth == {
            type = "bearer";
            env = "FX_TEST_API_KEY";
          };
        message = "a fx provider with api-key-env must declare bearer auth naming that variable.";
      }
      {
        # fx omits tool choice unless told to send it, and a coding agent that
        # cannot select a tool cannot call one.
        assertion = local.tool_choice_mode == "send" && remote.tool_choice_mode == "send";
        message = "every fx provider must set tool_choice_mode = send, or fx omits tool choice and the model cannot select a tool.";
      }
      {
        # Without a window fx cannot compact before it runs out of context.
        # An embedding model is not selectable in fx, so it gets no entry:
        # `model_metadata` is what `fx models` lists.
        assertion =
          builtins.attrNames local.model_metadata == [
            "chat-model"
            "edit-model"
          ];
        message = "fx model_metadata must cover every chat-capable model of the provider and none of its embedding models.";
      }
      {
        assertion =
          local.model_metadata.chat-model.context_window > 0
          &&
            local.model_metadata.chat-model.max_output_tokens < local.model_metadata.chat-model.context_window;
        message = "fx model_metadata must declare a context window larger than max_output_tokens, or fx rejects the whole providers table.";
      }
      {
        # Scrubbing has to happen before emission: one invalid id drops every
        # connection, not only the one carrying it.
        assertion = dotted.base_url == "http://127.0.0.1:4000/v1";
        message = "a provider name fx cannot use as a connection id must still be reachable under a scrubbed id.";
      }
      {
        assertion = reserved.base_url == "http://localhost:4001/v1";
        message = "a provider named after a reserved connection id must still be reachable under a prefixed id.";
      }
      {
        assertion = settings.provider == "fx-test-local" || settings.provider == chatProvider.name;
        message = "fx must open on the connection of the model carrying the chat role.";
      }
      {
        assertion =
          (settings.models ? fx-test-local -> settings.models.fx-test-local == "chat-model")
          && (
            settings.models ? ${chatProvider.name}
            ->
              settings.models.${chatProvider.name}
              == (lib.findFirst (m: lib.elem "chat" m.roles) { model = ""; } chatProvider.models).model
          );
        message = "fx's selected model must come from the chat role, not the first declared model.";
      }
      {
        # Every provider gets a connection; `provider`/`models` only pick a
        # default, so the other ones stay selectable with `fx provider <name>`.
        # The count is the evaluated provider list rather than this module's
        # own four, because other test modules in the same evaluation
        # contribute providers of their own.
        assertion =
          builtins.length (builtins.attrNames settings.providers)
          == builtins.length (lib.unique (map (p: p.name) cfgProviders));
        message = "fx must declare one connection per configured provider, not only the selected one.";
      }
      {
        # `reviewer_model` is emitted on every connection when the chat and
        # review roles resolve to the same provider, and on no connection
        # when they do not: fx names per-connection models, so a reviewer
        # model has to be one the connection serves, and the module only
        # emits it when the selected connection serves both roles.
        assertion = lib.all (
          name:
          let
            conn = settings.providers.${name};
          in
          if sameProviderReview then
            builtins.hasAttr "reviewer_model" conn && conn.reviewer_model == reviewModel.model
          else
            !(builtins.hasAttr "reviewer_model" conn)
        ) (builtins.attrNames settings.providers);
        message = "fx must name the review model as reviewer_model on every connection when chat and review share a provider, and on none otherwise.";
      }
      {
        assertion = config.my.home.ai.fx.permissionMode == "auto";
        message = "fx must default to its own auto review rather than asking for every call.";
      }
      {
        assertion = settings.session_titles == false;
        message = "fx must not spend a separate model request on a session title.";
      }
      {
        # fx skips anything under `~/.fx` that resolves into the Nix
        # store, so the document and skills cannot be plain home.file
        # symlinks: they land as `*.orig` sources and activation
        # materializes real files at the paths fx reads. The skills
        # source is the out-of-store tree every agent shares.
        assertion =
          hasFxFile ".fx/AGENTS.md.orig"
          && hasFxFile ".fx/skills.orig"
          && !hasFxFile ".fx/AGENTS.md"
          && !hasFxFile ".fx/skills"
          && lib.hasAttr "installFxGlobals" config.home.activation;
        message = "the harness document and skills must reach fx as real files under $HOME/.fx, materialized by activation from their .orig sources, or fx loads neither.";
      }
      {
        # The fx-specific prompt rides on the harness document, so the
        # global rules fx reads must carry it past the shared text.
        assertion = lib.hasInfix "fx specific instructions" (
          read config.home.file.".fx/AGENTS.md.orig".source
        );
        message = "fx's AGENTS.md source must carry the fx-specific prompt past the harness document.";
      }
      {
        # fx runs no hook while `experimental.hooks` is off, so a hooks.json
        # without the switch is dead configuration.
        assertion = settings.experimental.hooks == true;
        message = "fx must enable experimental.hooks, or none of the declared hooks run.";
      }
      {
        assertion = hasFxFile ".fx/hooks.json";
        message = "fx must receive its hooks under $HOME/.fx/hooks.json, the only file it reads them from.";
      }
      {
        # Every hook the harness wires must be present, and only those:
        # SessionStart carries refresh-index, UserPromptSubmit the prompt
        # translation, PreToolUse the fence audit and PostToolUse the
        # tooling check. An event fx drops (a PostToolUse block) or an
        # answer shape fx cannot read would leave the entry dead.
        assertion =
          let
            hasCodegraph = builtins.hasAttr "codegraph" harness.codingAgentTools;
            mcpfsEnabled = harness.hooks.mcpfsTools.command != "";
            expectedEvents = lib.sort (a: b: a < b) (
              (lib.optional (hasCodegraph || mcpfsEnabled) "SessionStart")
              ++ (lib.optional hasCodegraph "UserPromptSubmit")
              ++ (lib.optional harness.sandbox.enable "PreToolUse")
              ++ [ "PostToolUse" ]
            );
          in
          builtins.attrNames hooks.hooks == expectedEvents
          && lib.all (groups: groups != [ ]) (builtins.attrValues hooks.hooks);
        message = "fx must declare the harness hooks for SessionStart, UserPromptSubmit, PreToolUse and PostToolUse.";
      }
      {
        # fx matches a hook group against a context string a hook test
        # cannot reproduce from the payload, so a matcher would silently
        # stop a hook from running. The scripts judge the payload
        # themselves, which makes any matcher here a liability.
        assertion = lib.all (groups: lib.all (group: !(group ? matcher)) groups) (
          builtins.attrValues hooks.hooks
        );
        message = "fx hook groups must not declare a matcher, or fx will not run them.";
      }
      {
        # Every default profile the module writes to is rendered, and each
        # one must carry the allowance in all three lists; a profile the
        # machine adds is outside this module's reach (see fx.nix) and is
        # not asserted here.
        assertion =
          lib.all (name: builtins.hasAttr "fence/${name}.json" fenceProfiles) [
            "fence"
            "yolo"
          ]
          &&
            lib.all
              (
                profile:
                lib.elem fxHome (profile.filesystem.allowRead or [ ])
                && lib.elem fxHome (profile.filesystem.allowWrite or [ ])
                && lib.elem fxHome (profile.filesystem.allowExecute or [ ])
              )
              (
                lib.attrValues (
                  builtins.intersectAttrs {
                    "fence/fence.json" = { };
                    "fence/yolo.json" = { };
                  } fenceProfiles
                )
              );
        message = "with fx enabled, the default sandbox profiles (fence and yolo) must allow read, write and execute on $HOME/.fx, or fx cannot start inside fence-worktree.";
      }
    ];
  };
}
