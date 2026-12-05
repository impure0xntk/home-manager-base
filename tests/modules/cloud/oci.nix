# Client half of cloud/oci: what lands in ~/.ssh/config.
#
# Worth pinning:
#
# - Bastion only negotiates ssh-rsa, so its block must carry ssh-rsa in both
#   the host key and the pubkey algorithm lists. Without them a modern client
#   dies with "no mutual signature algorithm" before auth is attempted.
# - The block must also be emitted *before* `Host *`: ssh_config uses the first
#   obtained value for each keyword, so a later relaxation would be shadowed by
#   the narrower client-wide policy and silently leave ssh-rsa banned.
# - The leading `+` matters: it appends to the client-wide list instead of
#   replacing it, so every other host keeps the modern policy.

{ config, lib, ... }:

let
  cfg = config.programs.ssh;
  # `settings` is a DAG: each block is an entry whose OpenSSH directives live
  # under `data`, so assertions read there.
  block = cfg.settings."host.bastion.*.oci.oraclecloud.com" or { };
  settings = block.data or { };
  # Rendered config: `Host *` is emitted last by the ssh module, so the Bastion
  # block must precede it or its own narrower policy wins for ssh-rsa.
  rendered = config.home.file.".ssh/config".text or "";
  lines = lib.splitString "\n" rendered;
  # First line index holding `needle`, or -1.
  indexOf =
    needle:
    lib.lists.findFirst (i: lib.elemAt lines i == needle) (-1) (
      lib.range 0 (builtins.length lines - 1)
    );
  bastionIndex = indexOf "Host host.bastion.*.oci.oraclecloud.com";
  starIndex = indexOf "Host *";
in
{
  config = {
    my.home.cloud.oci.enable = true;

    assertions = [
      {
        assertion = cfg.enable;
        message = "my.home.cloud.oci.enable must turn the SSH client on.";
      }
      {
        assertion = lib.hasAttr "host.bastion.*.oci.oraclecloud.com" cfg.settings;
        message = "The Bastion host pattern must become one programs.ssh.settings block.";
      }
      {
        assertion = settings.HostKeyAlgorithms or "" == "+ssh-rsa";
        message = "Bastion host keys are ssh-rsa: HostKeyAlgorithms must be appended, not replaced.";
      }
      {
        assertion = settings.PubkeyAcceptedAlgorithms or "" == "+ssh-rsa";
        message = "Bastion accepts ssh-rsa client keys: PubkeyAcceptedAlgorithms must be appended.";
      }
      {
        assertion = lib.hasPrefix "+" (settings.KexAlgorithms or "");
        message = "KexAlgorithms must append too, because modules/connection narrows the client-wide kex to PQC.";
      }
      {
        assertion = bastionIndex >= 0 && (starIndex < 0 || bastionIndex < starIndex);
        message = "The Bastion block must precede `Host *`, which ssh_config resolves first.";
      }
    ];
  };
}
