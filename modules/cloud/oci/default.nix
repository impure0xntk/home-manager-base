# OCI client configuration.
#
# OCI Bastion terminates managed SSH sessions with an ssh-rsa host key and
# accepts ssh-rsa client keys only, while modern OpenSSH (8.8+/9.x) dropped
# ssh-rsa from the default HostKeyAlgorithms/PubkeyAcceptedAlgorithms. Without
# this module a connection to a Bastion host fails with
# "no mutual signature algorithm" before the login even happens.
#
# Options are spelled with a leading `+` so they *append* to whatever the
# client-wide defaults are instead of replacing them: modules/connection keeps
# the AEAD-only/PQC-first policy for every other host, and only Bastion hosts
# fall back to the legacy algorithms. That is why this module owns a small
# `programs.ssh.settings` block and nothing else.
#
# Written against `programs.ssh.settings`, not `programs.ssh.matchBlocks`,
# because matchBlocks is now a deprecated alias of it and emits a warning.
#
# The CLI wrappers live here, not in the caller, because they wrap *packages*.
# The CLI has no flag for a config file - it reads $OCI_CLI_CONFIG_FILE or
# ~/.oci/config - so pointing it at a generated config means rebuilding the
# script that exports the variable. The proxy wrapper then pins OCI_BIN to that
# same wrapped CLI: shipped on its own it would resolve `oci` from PATH and end
# up back at the default config.
#
# This is only the client side. The server half lives in
# nixos-base my.system.cloud.oci.bastion, and enabling the Bastion plugin on
# the instance is still an OCI control-plane action; see
# ../../docs/oci-bastion-nixos.md.

{ config, lib, pkgs, ... }:

let
  cfg = config.my.home.cloud.oci;
  ociCli = cfg.oci-cli;

  bastionSshSettings = {
    # Must use old crypto algorithms for Managed SSH.
    # https://medium.com/@liana.lixandru/using-oracle-cloud-infrastructure-bastion-with-openssh-8-8-or-greater-45cdb33ad61a
    "host.bastion.*.oci.oraclecloud.com" = {
      HostKeyAlgorithms = "+ssh-rsa";
      PubkeyAcceptedAlgorithms = "+ssh-rsa";

      KexAlgorithms = "+" + lib.concatStringsSep "," [
        "curve25519-sha256"
        "curve25519-sha256@libssh.org"
        "ecdh-sha2-nistp256"
      ];
      Ciphers = "+" + lib.concatStringsSep "," [
        "chacha20-poly1305@openssh.com"
        "aes256-gcm@openssh.com"
        "aes128-gcm@openssh.com"
        "aes256-ctr"
        "aes128-ctr"
      ];
      Macs = "+" + lib.concatStringsSep "," [
        "hmac-sha2-512-etm@openssh.com"
        "hmac-sha2-256-etm@openssh.com"
        "hmac-sha2-512"
        "hmac-sha2-256"
      ];
    };
  };
in
{
  options.my.home.cloud.oci = {
    enable = lib.mkEnableOption ''
      Configure this user's OCI CLI. That means wrapping the CLI so it reads
      the generated config file, and letting OCI Bastion managed sessions reach
      their targets: it relaxes the modern OpenSSH algorithm policy for the
      Bastion host and any target reached through it, because those connections
      are still ssh-rsa based. Pair it with my.system.cloud.oci.bastion on the
      target instance.
    '';
    bastion = {
      enable = lib.mkEnableOption "Whether to enable using bastion";
    };
    oci-cli = {
      package = lib.mkOption {
        type = lib.types.package;
        default = pkgs.oci-cli;
        defaultText = lib.literalExpression "pkgs.oci-cli";
        example = lib.literalExpression "pkgs.unstable.oci-cli";
        description = ''
          The `oci` CLI package to wrap. `oci-bastion-proxy` is told to use this
          build through OCI_BIN, so overriding it changes both commands.
        '';
      };
      configFile = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "/run/user/1000/secrets/oci-cli-config";
        description = ''
          Path of the CLI config file to use, normally a sops-nix template that
          renders user, fingerprint, key_file, tenancy and region. The CLI reads
          ~/.oci/config when it is unset, which is why this lives in $OCI_CLI_CONFIG_FILE
          inside the wrapper rather than in a config file only this module knows.
        '';
      };
      finalPackage = lib.mkOption {
        type = lib.types.package;
        readOnly = true;
        description = "The wrapped `oci` CLI. Reference it instead of rebuilding the wrapper.";
      };
    };
    oci-bastion-proxy = {
      package = lib.mkOption {
        type = lib.types.package;
        default = pkgs.my.oci-bastion-proxy;
        defaultText = lib.literalExpression "pkgs.my.oci-bastion-proxy";
        description = "The package creating OCI Bastion managed SSH sessions.";
      };
      finalPackage = lib.mkOption {
        type = lib.types.package;
        readOnly = true;
        description = ''
          The wrapped proxy, whose OCI_BIN points at my.home.cloud.oci.oci-cli.finalPackage.
          Use it for ssh ProxyCommand instead of wrapping the proxy again.
        '';
      };
    };
  };

  config = lib.mkMerge [
    {
      # Assigned outside of `enable` so callers can reference the packages even
      # before deciding whether to install them, e.g. from an ssh ProxyCommand
      # that another module renders unconditionally.
      my.home.cloud.oci = {
        oci-cli.finalPackage = pkgs.writeShellApplication {
          name = "oci";
          runtimeInputs = [ ociCli.package ];
          runtimeEnv =
            lib.optionalAttrs (ociCli.configFile != null) {
              OCI_CLI_CONFIG_FILE = ociCli.configFile;
            }
            // {
              # The file lives outside ~/.oci only so sops can own it, which the CLI warns about.
              OCI_CLI_SUPPRESS_FILE_PERMISSIONS_WARNING = "True";
            };
          text = ''
            exec ${lib.getExe ociCli.package} "$@"
          '';
        };
        oci-bastion-proxy.finalPackage = pkgs.writeShellApplication {
          name = "oci-bastion-proxy";
          runtimeInputs = [ cfg.oci-cli.finalPackage ];
          runtimeEnv = {
            OCI_BIN = lib.getExe cfg.oci-cli.finalPackage;
          };
          text = ''
            exec ${lib.getExe cfg.oci-bastion-proxy.package} "$@"
          '';
        };
      };
    }
    (lib.mkIf cfg.enable {
      home.packages = [
        cfg.oci-cli.finalPackage
        cfg.oci-bastion-proxy.finalPackage
      ];
      programs.ssh = lib.mkIf cfg.bastion.enable {
        settings = bastionSshSettings;
      };
    })
  ];
}
