{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.my.home.ai;

  # Fence matches `network.allowedDomains` by host name, so a provider URL only
  # becomes an allow rule once reduced to host and port. The scheme supplies the
  # default port, because a loopback provider reached on its implicit port still
  # needs its own bridge on Linux.
  parseProviderUrl =
    url:
    let
      separated = lib.my.separateHostAndPort url;
      scheme = lib.head (lib.splitString "://" url);
    in
    {
      host = lib.removePrefix "${scheme}://" separated.schemaAndHost;
      port =
        if separated.port != "" then
          lib.toInt separated.port
        else if scheme == "https" then
          443
        else if scheme == "http" then
          80
        else
          null;
    };

  providerEndpoints = map (provider: parseProviderUrl provider.url) (cfg.providers or [ ]);

  isLoopbackHost =
    host:
    lib.elem host [
      "localhost"
      "[::1]"
      "::1"
    ]
    || lib.hasPrefix "127." host;

  remoteHosts = lib.unique (
    lib.filter (host: !(isLoopbackHost host)) (map (endpoint: endpoint.host) providerEndpoints)
  );

  localPorts =
    let
      ports = map (endpoint: endpoint.port) (
        builtins.filter (endpoint: isLoopbackHost endpoint.host) providerEndpoints
      );
    in
    lib.unique (lib.filter (port: port != null) ports);

  # A provider URL with neither an explicit port nor a scheme to default it
  # from leaves nothing for the loopback bridge to forward, so the agent could
  # never reach it.
  localProvidersWithoutPort = map (provider: provider.name) (
    builtins.filter (
      provider:
      let
        endpoint = parseProviderUrl provider.url;
      in
      isLoopbackHost endpoint.host && endpoint.port == null
    ) (cfg.providers or [ ])
  );

  # The AI providers are not the only endpoints a harness session talks to:
  # every agent here also dials the MCP hub servers in `my.home.mcp.hub.client`,
  # and a host fence has no rule for is denied with a proxy 403 before the
  # request is ever made. Deriving the rules from that list too keeps the
  # sandbox in step with the servers the machine actually configures, instead
  # of repeating a hostname that a profile edit can drift away from.
  mcpHubEndpoints =
    if config.my.home.mcp.hub.client.enable then
      map (server: {
        inherit (server) host port;
      }) config.my.home.mcp.hub.client.servers
    else
      [ ];
  mcpHubHosts = lib.unique (
    lib.filter (host: !(isLoopbackHost host)) (map (endpoint: endpoint.host) mcpHubEndpoints)
  );
  mcpHubPorts = lib.unique (
    map (endpoint: endpoint.port) (
      builtins.filter (endpoint: isLoopbackHost endpoint.host) mcpHubEndpoints
    )
  );

  settingsForNetwork =
    let
      remote = lib.unique (remoteHosts ++ mcpHubHosts);
      local = lib.unique (localPorts ++ mcpHubPorts);
    in
    if remote == [ ] && local == [ ] then
      { }
    else
      {
        network = {
          allowedDomains = remote;
        }
        // lib.optionalAttrs (local != [ ]) {
          allowLocalOutbound = true;
          allowLocalOutboundPorts = local;
        };
      };

  # The prompt an agent reads when fence refuses a command: stop that
  # operation instead of retrying a second, changed spelling of it. The
  # fence-audit hook already names fence's own reason on a deny, and the
  # sandbox runtime answers the same deny list, so both surfaces are the
  # one policy this fragment has to describe. It is injected through
  # `agentsMdExtraText.fence` below, gated on `sandbox.enable`, so disabling
  # the sandbox removes the fragment with it instead of leaving rules for a
  # policy nothing enforces.
  fencePrompt = ''
    ### Fence sandbox
    - When a command is denied by the fence sandbox or its PreToolUse
      audit hook (a `permissionDecision: deny` / `block` answer, or a fence
      error such as a proxy 403, a read-only filesystem error or a
      command-policy denial), stop that operation at once: report the
      fence reason to the user verbatim and end the turn without retrying.
    - Never work around a fence denial. Do not rephrase the same command,
      wrap it (`sh -c`, `eval`, `rtk proxy`, `env`, a subshell, a script
      file), run it outside the sandbox, or split it into pieces whose
      combined effect is the denied operation. A denial applies to the
      intent, not to the exact spelling that was refused.
    - Only resume the denied operation when the user explicitly says so in
      a later message, or after the sandbox profile itself has been
      changed by the user. An unrelated failing command is not permission
      to try the denied one another way.
  '';

  # fence does NOT support multi extends, so concat via nix
  templates =
    let
      # jsonc to json
      toPureJsonFile =
        name: file:
        pkgs.runCommand "${name}-clean-json" { nativeBuildInputs = [ pkgs.gnused ]; } ''
          sed -E 's|^[[:space:]]*//.*||g; s|//.*||g' ${file} > $out
        '';
      toSettingsFromDrv = name: drv: builtins.fromJSON (builtins.readFile (toPureJsonFile name drv));
    in
    {
      gitReadOnly = toSettingsFromDrv "git-readonly" (
        pkgs.fetchurl {
          url = "https://raw.githubusercontent.com/fencesandbox/fence/refs/tags/v0.1.67/internal/templates/git-readonly.json";
          hash = "sha256-CggaCxO6Du65zLvJH+3y3KS3I8aNTrjI4soFd95RIkk=";
        }
      );
    };
  defaultProfiles =
    let
      gitReadOnlyStrictCommand = [
        # Commit object / tree object
        "git commit"
        "git commit-tree"
        "git write-tree"
        "git hash-object -w"
        "git am"
        "git fast-import"
        # Reference manipulation
        "git update-ref"
        "git symbolic-ref"
        "git branch -f"
        "git tag -f"
        "git checkout -B"
        "git switch -C"
        "git worktree add"
        # History manipulation
        "git cherry-pick"
        "git revert"
        "git stash"
        "git filter-branch"
        # Remote
        "git fetch"
        "git pull"
      ];
      dangerousCommand = [
        # https://github.com/nolabs-ai/nono/blob/e1f84a33bdfecad82490285ea65058fdabe2028a/crates/nono-cli/data/policy.json#L595
        "rm"
        "rmdir"
        "dd"
        "chmod"
        "chown"
        "chgrp"
        "mv"
        "cp"
        "truncate"
        "scp"
        "rsync"
        "sftp"
        "ftp"
        "xargs"
        "sudo"
        "su"
        "doas"
        "pip"
        "npm"
        "kill"
        "killall"
        "pkill"
        "shutdown"
        "reboot"
        "halt"
        "poweroff"

        # https://github.com/nolabs-ai/nono/blob/e1f84a33bdfecad82490285ea65058fdabe2028a/crates/nono-cli/data/policy.json#L639
        "shred"
        "mkfs"
        "mkfs.ext4"
        "mkfs.xfs"
        "mkfs.btrfs"
        "mkswap"
        "fdisk"
        "parted"
        "gdisk"
        "wipefs"
        "chattr"
        "init"
        "systemctl"
        "apt"
        "apt-get"
        "dpkg"
        "yum"
        "dnf"
        "pacman"
        "pkexec"

        # additional
        "ssh"
        "fence config init"

        # nix
        "switch-to-configuration"
        "nixos-rebuild switch"
        "nixos-rebuild boot"
        "nixos-rebuild test"
        "nixos-install"
        "nixos-enter"
        "nix-env -p /nix/var/nix/profiles/system"
        "nix-env --profile /nix/var/nix/profiles/system"
      ];
    in
    {
      yolo = {
        settings = {
          extends = "code-relaxed"; # https://github.com/fencesandbox/fence/blob/main/internal/templates/code.json
          # command.runtimeExecPolicy = "argv"; # Not work on WSL2
        };
      };

      fence = {
        # fence.json is the `fence` command default settings
        settings = {
          extends = "code-strict";
          command = {
            # runtimeExecPolicy = "argv"; # Not work on WSL2
            deny = gitReadOnlyStrictCommand ++ dangerousCommand;
          };
        };
      };
    };

  # Fence masks a whole executable path for a runtime deny, so denying one
  # coreutils command such as `chroot` would also block `cat`, `head` and every
  # other alias sharing the same binary. Accepting every coreutils command
  # keeps the deny rule preflight-only instead of masking the shared binary.
  # Both variants ship because PATH inside the sandbox may pick either one.
  coreutilsCommands = lib.unique (
    lib.concatMap (pkg: builtins.attrNames (builtins.readDir "${pkg}/bin")) [ pkgs.coreutils-full ]
  );

  # Baseline every profile gets: the Nix-provided binaries must stay readable
  # and runnable inside the sandbox, the state directories the agents and tools
  # write must stay writable, and the AI providers plus MCP hub servers the
  # harness is configured with must stay reachable.
  settingsForNixEnv =
    let
      # Mount root owned by modules/mcp/mcpfs.nix (`mountRoot` option);
      # gated on the same switches so disabling the service removes
      # the allowance with it. It lives under the XDG data home, not
      # /tmp: fence over-mounts /tmp with a private tmpfs and would hide
      # a host FUSE mount there (verified: /tmp/mcpfs was invisible).
      mcpfsMountEnabled = config.my.home.mcp.hub.client.enable && config.my.home.mcp.mcpfs.enable;
      mountRoot = config.my.home.mcp.mcpfs.mountRoot;
      fs = [
        # https://github.com/nolabs-ai/nono/blob/e1f84a33bdfecad82490285ea65058fdabe2028a/crates/nono-cli/data/policy.json#L560
        "~/.nix-profile"
        "~/.local/state/nix/profile"
        "~/.local/state/nix/profiles"
        "~/.nix-defexpr"
        "~/.local/state/nix/defexpr"
        "/run/current-system/sw"
        "/etc/profiles/per-user"
        "/nix/var/nix/profiles"
        "/nix/store"
      ];
      # Each enabled agent and tool keeps state outside the working directory, so
      # a profile allowing only the workspace leaves those on a read-only bind and
      # the agent fails with EROFS on its first write. Derived from the switches
      # that install them rather than hardcoded, so disabling one removes its
      # directory.
      #
      # Absolute paths only: a literal `~` resolves against fence's own sandbox
      # home, not the user's, and a bare relative name against the working
      # directory, so either form allows nothing useful.
      stateRoots =
        let
          tools = cfg.harness.codingAgentTools or { };
        in
        lib.unique (
          lib.optionals (cfg.jcode.enable or false) [
            "${config.xdg.configHome}/jcode"
            "${config.xdg.cacheHome}/jcode"
          ]
          ++ lib.optionals (cfg.codex.enable or false) [ "${config.xdg.configHome}/codex" ]
          ++ lib.optionals (cfg.goose.enable or false) [ "${config.xdg.configHome}/goose" ]
          ++ lib.optionals (cfg.qwen-code.enable or false) [ "${config.xdg.configHome}/qwen" ]
          ++ lib.optionals (cfg.copilot-cli.enable or false) [ "${config.xdg.configHome}/copilot" ]
          ++ lib.optionals (cfg.fx.enable or false) [ "${config.home.homeDirectory}/.fx" ]
          ++ lib.optionals (cfg.hermesAgent.enable or false) [ "${config.home.homeDirectory}/.hermes" ]
          ++ lib.optionals (cfg.junie.enable or false) [ "${config.xdg.dataHome}/junie" ]
          ++ lib.optionals ((tools.ctx.mcpServer or null) != null) [
            "${config.xdg.dataHome}/ctx"
            "${config.xdg.stateHome}/ctx"
          ]
          ++ lib.optionals ((tools.rtk.package or null) != null) [ "${config.xdg.dataHome}/rtk" ]
        );
    in
    {
      "$schema" =
        "https://raw.githubusercontent.com/fencesandbox/fence/main/docs/schema/fence.schema.json";
      filesystem = {
        # The mount root joins here, not as a later `//` override: fence
        # templates (code-strict via extends) set their own allowExecute,
        # and a shallow `//` merge replaces the inherited list wholesale.
        # `fs` merged through deepMerge keeps both the store paths and
        # the mount root.
        # `stateRoots` is the single writer for all three lists: the agent
        # modules used to contribute their own `profiles` leaves, but two
        # agents defining the same `allowRead` leaf collide and Nix keeps
        # only one, so the other's state root silently vanishes from the
        # render. Folding the roots in here removes the collision.
        allowRead = fs ++ lib.optionals mcpfsMountEnabled [ mountRoot ] ++ stateRoots;
        allowExecute = fs ++ lib.optionals mcpfsMountEnabled [ mountRoot ] ++ stateRoots;
        allowWrite = stateRoots;
      };
      command.acceptSharedBinaryCannotRuntimeDeny = coreutilsCommands;
    }
    // lib.optionalAttrs config.my.home.mcp.hub.client.enable {
      # mcpfs (mcpfs-mount-*) mounts hub groups over FUSE, so the sandbox must
      # expose /dev/fuse whenever a hub client is configured. The mount itself
      # is made host-side by the mcpfs user service (an in-sandbox mount
      # cannot work: NoNewPrivs neutralises setuid fusermount3); read and
      # execute on the mount root come from `fs` above (deep-merged), never
      # from a `//` override here, which would replace the template's lists.
      devices = {
        mode = "minimal";
        allow = [ "/dev/fuse" ];
      };
    }
    // settingsForNetwork;

  mergedProfiles = lib.my.deepMerge defaultProfiles cfg.harness.sandbox.profiles;

  finalProfiles = lib.mapAttrs' (name: entry: {
    inherit name;
    value = lib.my.deepMerge entry { settings = settingsForNixEnv; };
  }) mergedProfiles;

  profileAliases = lib.mapAttrs' (name: _: {
    name = "fence-worktree-${name}";
    value = "fence-worktree --settings ${config.xdg.configHome}/fence/${name}.json";
  }) (lib.filterAttrs (name: _: name != "fence") finalProfiles);

  # fence does NOT support worktree: if uses fence in worktree, git commands will fail because .git directory is out of the sandbox.
  # So use custom script.
  fence-worktree = pkgs.callPackage ./fence-worktree.nix {
    inherit (pkgs) fence;
  };
in
{
  options.my.home.ai.harness.sandbox =
    with lib;
    with lib.types;
    {
      enable = mkEnableOption "Whether to enable the AI harness sandbox";
      profiles = mkOption {
        type = attrsOf (submodule {
          options = {
            settings = mkOption {
              type = attrs;
              description = ''
                Settings for the sandbox profile, merged with the settings every
                profile needs: the schema URL, read and execute access to
                `/nix/store`, write access to the state directories the enabled
                agents and harness tools keep, and network access to the providers
                in `my.home.ai.providers` plus the servers in
                `my.home.mcp.hub.client.servers`. Rendered as JSON for Fence, see
                https://github.com/fencesandbox/fence/blob/main/docs/configuration.md

                Each profile also gets a `fence-<name>` shell alias running
                `fence --settings <configHome>/fence/<name>.json`, so the profile can
                be started without typing the path.
              '';
            };
          };
        });
        default = { };
        description = ''
          Fence sandbox profiles. Each profile is written to
          `fence/<name>.json`, and the single profile with `default = true` is
          copied to `fence/fence.json`, the config Fence loads when it finds no
          project-local config. Without one, `fence/fence.json` is not written.

          One `fence-<name>` alias is added per profile, so `fence-default` starts
          Fence with that profile's settings file.
        '';
      };
    };
  config = lib.mkIf (cfg.harness.enable && cfg.harness.sandbox.enable) {
    # Appended to the default agentsMd (built by prompts/default.nix and
    # installed by every agent module) so an agent that meets a fence deny
    # stops instead of hunting for a spelling the audit hook lets through.
    # `mkDefault`, so a machine config can drop the fragment with
    # `agentsMdExtraText.fence = "";` without touching this module.
    my.home.ai.harness.agentsMdExtraText.fence = lib.mkDefault fencePrompt;

    home.packages = with pkgs; [
      # fence
      fence-worktree
    ];

    programs.bash.shellAliases = profileAliases;

    programs.fish.shellAbbrs = profileAliases;

    xdg.configFile = lib.mkMerge [
      (lib.mapAttrs' (name: entry: {
        name = "fence/${name}.json";
        value.text = builtins.toJSON entry.settings + "\n";
      }) finalProfiles)
    ];

    assertions = [
      {
        assertion = localProvidersWithoutPort == [ ];
        message = "my.home.ai.providers: a loopback provider URL needs an explicit port, or a scheme to default the port from, for Fence to bridge it: ${lib.concatStringsSep ", " localProvidersWithoutPort}";
      }
    ];
  };
}
