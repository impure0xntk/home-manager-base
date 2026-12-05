{ pkgs, lib, ... }:
let
in {
  home.packages = with pkgs; [
    openssh
    sshpass
    ssh-copy-id
    connect # for ssh proxy
  ];
  programs.ssh = {
    enable = true;
    enableDefaultConfig = false;
    settings."*" = {
      Compression = true;
      ForwardAgent = true;
      ControlMaster = "auto";
      ControlPersist = "60s";
      ControlPath = "~/.ssh/cm-%C";

      UserKnownHostsFile = "/dev/null";
      HashKnownHosts = false;  # for host completion
      ServerAliveCountMax = 3; # keepalive
      ServerAliveInterval = 30; # keepalive
      # AEAD only, matching the server side.
      Ciphers = lib.concatStringsSep "," [
        "chacha20-poly1305@openssh.com"
        "aes256-gcm@openssh.com"
        "aes128-gcm@openssh.com"
      ];
      # The server list there is authoritative; this only keeps the client from offering something weaker.
      # Both algorithms are OpenSSH 9.9+ and 8.5+ respectively, and the client
      # already ships a matching OpenSSH, so no version gate is needed.
      kexAlgorithms = lib.concatStringsSep "," [
        "mlkem768x25519-sha256" # FIPS 203 ML-KEM-768 + X25519
        "sntrup761x25519-sha512" # NTRU Prime + X25519
        "curve25519-sha256" # classical fallback for peers predating 8.5
      ];
      Macs = lib.concatStringsSep "," [
        "hmac-sha2-512-etm@openssh.com"
        "hmac-sha2-256-etm@openssh.com"
      ];
      IgnoreUnknown = lib.concatStringsSep "," [
        "UseKeychain"
      ];
      UseKeychain = "yes";
      StrictHostKeyChecking = "no";
      LogLevel = "QUIET";
    };
  };
}
