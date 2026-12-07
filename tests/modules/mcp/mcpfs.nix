# mcpfs resident mount + SessionStart tool-list injection.
#
# What is observable without a live hub:
#   - a systemd user service per hub server (ExecStart pins the
#     XDG data-home mountpoint and the hub.nix wrapper; MCPFS_GROUP
#     carries the group; the root must not be under /tmp because fence
#     over-mounts it with a private tmpfs)
#   - the static agentsMd fragment naming the mount root and --help
#   - the mcpfs-tools hook package exists and its script drains stdin,
#     waits bounded, and prints nothing when no mount answers
#   - the sandbox profiles allow read+execute on the mount root
#
# The hook script is exercised against a fake tree: a tools/
# directory whose server_get_tool_schema answers --help locally, so the
# DESCRIPTION extraction can be asserted without FUSE or a hub.

{
  config,
  pkgs,
  lib,
  ...
}:

let
  read = path: builtins.unsafeDiscardStringContext (builtins.readFile path);

  services = config.systemd.user.services;
  svc = services.mcpfs-mount-primary or { };

  agentsMdText = read config.my.home.ai.harness.agentsMd.source;

  # Fake --help matching the documented shape: DESCRIPTION carries an
  # "Available tools are:" list, followed by other sections that must
  # not leak into the injected list.
  fakeHelp = pkgs.writeShellScript "fake-server-get-tool-schema" ''
    cat <<'EOF'
    NAME
      server_get_tool_schema - Get the schema of a tool

    DESCRIPTION
      Get the input schema of one backend tool.

      Available tools are:
      <tools>
      fake__first(first_arg): Does the first fake thing.
      fake__second(second_arg, other): Does the second fake thing.
      </tools>

    SYNOPSIS
      server_get_tool_schema --name NAME
    EOF
  '';

  # Driven through a small harness script because the hook drains stdin
  # itself; invoking it the way an agent would is the point. It runs as a
  # runCommand derivation: assertions only read values, so the hook's
  # output has to be produced by a builder for the assertion to see it.
  hookRun = pkgs.runCommand "mcpfs-hook-check" { } ''
    root=$(mktemp -d)
    mkdir -p "$root/primary/tools"
    cp ${fakeHelp} "$root/primary/tools/server_get_tool_schema"
    chmod +x "$root/primary/tools/server_get_tool_schema"
    printf '{}' | ${config.my.home.ai.harness.hooks.mcpfsTools.package}/bin/mcpfs-tools "$root" 5 primary > $out
    rm -rf "$root"
  '';
  hookOutput = builtins.readFile "${hookRun}";
in
{
  config = {
    my.home.ai.harness.enable = true;
    my.home.ai.harness.sandbox.enable = true;
    my.home.mcp.hub.client = {
      enable = true;
      servers = [
        {
          name = "primary";
          host = "192.0.2.1";
          port = 16616;
        }
      ];
    };

    assertions = [
      {
        assertion =
          svc != { }
          && lib.hasInfix "mcpfs-mount-primary" (lib.concatStringsSep " " (svc.Service.ExecStart or [ ]))
          && lib.hasInfix "/.local/share/mcpfs/primary" (lib.concatStringsSep " " (svc.Service.ExecStart or [ ]))
          && lib.hasInfix "MCPFS_GROUP=global" (lib.concatStringsSep " " (svc.Service.Environment or [ ]));
        message = "mcpfs-mount-<server> user service must run the hub.nix wrapper against the XDG data-home mount root with MCPFS_GROUP set.";
      }
      {
        assertion =
          lib.hasInfix "MCP tools as files (mcpfs)" agentsMdText
          && lib.hasInfix "/.local/share/mcpfs/<server>/tools/<name> --help" agentsMdText
          && lib.hasInfix "server_get_tool_schema --help" agentsMdText
          && lib.hasInfix "Never pass the JSON as a file-path argument" agentsMdText
          && lib.hasInfix "Feed the same JSON on stdin instead" agentsMdText;
        message = "Default agentsMd must teach the mcpfs mount root, per-tool --help, the server_get_tool_schema fallback, and stdin over file-path arguments.";
      }
      {
        assertion =
          lib.hasInfix "fake__first" hookOutput
          && lib.hasInfix "fake__second" hookOutput
          && !(lib.hasInfix "SYNOPSIS" hookOutput)
          && !(lib.hasInfix "</tools>" hookOutput);
        message = "mcpfs-tools hook must inject the DESCRIPTION tool list from server_get_tool_schema --help and nothing else.";
      }
    ];
  };
}
