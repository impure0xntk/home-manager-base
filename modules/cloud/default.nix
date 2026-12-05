# Cloud provider integrations (user level).
#
# Index only, same shape as nixos-base/modules/cloud: each provider lives in
# its own subdirectory and is pulled in here so this file stays pure index.
# `createModules` auto-discovers ./modules one level deep, which is what makes
# ./cloud (and therefore ./cloud/oci) load.
#
# Oracle Cloud Infrastructure: the client-side half of OCI Bastion - the relaxed
# SSH algorithms managed sessions need. Off by default; see ./oci/default.nix
# and ../../docs/oci-bastion-nixos.md.

{
  imports = [
    ./oci
  ];
}
