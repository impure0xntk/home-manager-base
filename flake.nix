{
  inputs = {
    nixpkgs.url = "github:Nixos/nixpkgs/release-26.11";
    nixpkgs-unstable.url = "github:Nixos/nixpkgs/nixpkgs-unstable";
    flake-utils.url = "github:numtide/flake-utils";
    home-manager = {
      url = "github:nix-community/home-manager/release-26.11";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    nix4vscode = {
      url = "github:nix-community/nix4vscode";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    vscode-server.url = "github:nix-community/nixos-vscode-server";
    zed-extensions = {
      url = "github:SwornSystems/nix-zed-extensions";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    llm-agents = {
      url = "github:numtide/llm-agents.nix";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };
    sops-nix = {
      url = "github:Mic92/sops-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # Self-maid flakes in private repo. ssh config sets on run_once_before_01_ready.sh.tmpl
    # For old git that does not have -C option, this is temporary disabled (e.g. centos7)
    # sh-utils.url = "git+ssh://git@github.com/828132de77965787/sh-utils";
    nix-lib = {
      url = "github:impure0xntk/nix-lib";
      inputs = {
        nixpkgs.follows = "nixpkgs";
        flake-utils.follows = "flake-utils";
      };
    };
    nix-pkgs = {
      url = "github:impure0xntk/nix-pkgs";
      inputs = {
        nixpkgs.follows = "nixpkgs";
        nixpkgs-unstable.follows = "nixpkgs-unstable";
        flake-utils.follows = "flake-utils";
      };
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      flake-utils,
      home-manager,
      nix4vscode,
      zed-extensions,
      vscode-server,
      llm-agents,
      sops-nix,
      nix-lib,
      nix-pkgs,
      ...
    }: flake-utils.lib.eachSystem (
      with flake-utils.lib.system; [ # supported system
        x86_64-linux
        aarch64-linux
      ]
    ) (system:
    let
      # `basePkgs` only fetches the zerostack overlay source; using `pkgs`
      # itself there would be a self-reference while `pkgs` is being
      # defined.
      basePkgs = import nixpkgs { inherit system; };
      overlays = [
        nix-pkgs.overlays.${system}
        nix4vscode.overlays.forVscode
        zed-extensions.overlays.default
        # Add 3rd-party packages as overlays because no overlays are provided.
        (final: prev: llm-agents.packages.${system})
        (import "${basePkgs.fetchzip {
          url = "https://github.com/gi-dellav/zerostack/archive/refs/tags/v1.8.5.tar.gz";
          hash = "sha256-i6J+7OxXa3tD0Yq/yfHmMPf5kMn51tWvaXYzgRj6YS8=";
        }}/nix/overlay")
      ];
      pkgs = import nixpkgs {
        inherit system overlays;
      };
      lib = nix-lib.lib.${system};

      createModules = args: {...}: {
        # `args` carries plain config attributes (the home-manager
        # module's `nixpkgs` overrides). They must land under `config`,
        # because a module carrying an explicit `config` rejects other
        # top-level attributes; flattening them to the top level here
        # silently dropped the overlays and broke `pkgs.hermes-agent`.
        config = (removeAttrs args [ "imports" ]) // {
          _module.args.inputs = {
            inherit llm-agents;
          };
        };
        imports = (args.imports or [ ])
          ++ [
            vscode-server.homeModules.default
            sops-nix.homeManagerModules.sops
            zed-extensions.homeManagerModules.default
          ]
          ++ (lib.flatten (
            lib.forEach [ ./modules ] (path: lib.my.listDefaultNixDirs { inherit path; })
          ));
      };
      platform = {
        native-linux = {...}: {imports = [./platform/native-linux];};
        docker = {...}: {imports = [./platform/docker];};
        wsl = {...}: {imports = [./platform/wsl];};
      };

    in
    {
      # For nixos: import myHomeModules and overlays separately
      nixosModules = {
        myHomeModules = createModules {};
        myHomePlatform = platform;
        nixpkgs.overlays = overlays;
      };

      # For home-manager
      homeManagerModules = {
        myHomeModules = createModules {
          nixpkgs = {
            config.allowUnfree = true;
            overlays = overlays;
          };
        };
        myHomePlatform = platform;
      };

      checks = {
        homeManagerModules = import ./tests/flake/home-manager.nix {inherit pkgs lib system self home-manager;};
        # Separate evaluation: the mcpfs switch cannot be toggled per module
        # inside the combined one, so the transport mcpfs replaces is pinned
        # here with the switch left off.
        homeManagerModulesMcpfsOff = import ./tests/flake/home-manager-mcpfs-off.nix {inherit pkgs lib system self home-manager;};
        nixosModules = import ./tests/flake/nixos.nix {inherit pkgs lib system self home-manager;};
        # VM integration tests (testers.runNixOSTest): boot a NixOS node
        # and run real Home Manager activation, unlike the
        # activationPackage builds above. Skips automatically where
        # /dev/kvm is unavailable. minimal is the lean baseline;
        # development replicates the nixos-reactor development
        # environment my.home.* options (credentials excluded).
        vmHomeManagerMinimal = import ./tests/vm/minimal.nix {inherit pkgs lib system self home-manager;};
        vmHomeManagerDevelopment = import ./tests/vm/development.nix {inherit pkgs lib system self home-manager;};
      };
    });
}
