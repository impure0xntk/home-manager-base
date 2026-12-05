# OCI Bastion client configuration.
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
# This is only the client side. The server half lives in
# nixos-base my.system.cloud.oci.bastion, and enabling the Bastion plugin on
# the instance is still an OCI control-plane action; see
# ../../docs/oci-bastion-nixos.md.

{ config, lib, ... }:

let
  cfg = config.my.home.cloud.oci;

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
      Configure this user's SSH client for OCI. Currently that means letting
      OCI Bastion managed sessions reach their targets: it relaxes the modern
      OpenSSH algorithm policy for the Bastion host and any target reached
      through it, because those connections are still ssh-rsa based. Pair it
      with my.system.cloud.oci.bastion on the target instance.
    '';
    bastion = {
      enable = lib.mkEnableOption "Whether to enable using bastion";
    };
  };

  config = lib.mkIf cfg.enable {
    programs.ssh = lib.mkIf cfg.bastion.enable {
      settings = bastionSshSettings;
    };
  };
}
