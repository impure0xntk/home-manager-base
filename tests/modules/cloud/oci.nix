# Client half of cloud/oci: what lands in ~/.ssh/config plus the two CLI wrappers.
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
# - `oci` takes no --config-file flag: either the wrapper exports
#   OCI_CLI_CONFIG_FILE or the CLI reads ~/.oci/config and quietly ignores the
#   generated one. Same for the proxy, whose OCI_BIN must point at that wrapper
#   rather than letting PATH resolve an unwrapped `oci`.

{ config, lib, ... }:

let
  cfg = config.programs.ssh;
  oci = config.my.home.cloud.oci;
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
  hasOciCliInPath = lib.lists.any (p: oci.oci-cli.finalPackage == p) config.home.packages;
  hasProxyInPath = lib.lists.any (p: oci.oci-bastion-proxy.finalPackage == p) config.home.packages;
in
{
  config = {
    my.home.cloud.oci.enable = true;
    # The Bastion SSH block is gated on bastion.enable separately from the
    # CLI wrappers, so both switches have to be on for it to be emitted.
    my.home.cloud.oci.bastion.enable = true;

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
      {
        assertion = hasOciCliInPath && hasProxyInPath;
        message = "Enabling this module must put both wrapped CLIs in home.packages.";
      }
      {
        assertion = oci.oci-cli.finalPackage.meta.mainProgram or null == "oci";
        message = "The wrapper must keep the `oci` command name, otherwise the proxy's OCI_BIN points at nothing.";
      }
    ];
  };
}
