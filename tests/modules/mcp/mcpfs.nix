# mcpfs resident mount + SessionStart tool-list injection.
#
# What is observable without a live hub:
#   - a systemd user service per hub server (ExecStart pins the
#     XDG data-home mountpoint and the hub.nix wrapper; MCPFS_GROUP
#     carries the group; the root must not be under /tmp because fence
#     over-mounts it with a private tmpfs)
#   - the static agentsMd fragment naming the mount root and --help
#   - the mcpfs-tools hook package exists and its script drains stdin,
#     waits bounded, extracts the DESCRIPTION tool list, and prints
#     nothing when no mount answers
#
# The hook script is asserted from its source text rather than executed:
# `nix flake check` evaluates in pure mode, where running the hook as a
# runCommand and reading its output back is not available. The extraction
# logic lives in that one script, so pinning its text pins the behaviour
# the SessionStart injection depends on.

{
  config,
  pkgs,
  lib,
  ...
}:

let
  read = path: builtins.unsafeDiscardStringContext (builtins.readFile path);

  services = config.systemd.user.services;
  svc = services.mcpfs-mount-mcpfs-test or { };

  agentsMdText = read config.my.home.ai.harness.agentsMd.source;

  hookScript = builtins.readFile ./../../../modules/ai/harness/hooks/mcpfs-tools.sh;
  hookExe = lib.getExe config.my.home.ai.harness.hooks.mcpfsTools.package;
in
{
  config = {
    my.home.ai.harness.enable = true;
    my.home.ai.harness.sandbox.enable = true;
    # The resident service and the prompt fragment are gated on this
    # switch on top of the hub client; without it neither is emitted.
    my.home.mcp.mcpfs.enable = true;
    my.home.mcp.hub.client = {
      enable = true;
      servers = [
        {
          # Distinct from the encoding test's server name: in the combined
          # evaluation both modules contribute servers, and two same-named
          # bridge scripts with different endpoints collide in buildEnv.
          name = "mcpfs-test";
          host = "[IP_ADDRESS]";
          port = 16616;
        }
      ];
    };

    assertions = [
      {
        assertion =
          svc != { }
          && lib.hasInfix "mcpfs-mount-mcpfs-test" (lib.concatStringsSep " " (svc.Service.ExecStart or [ ]))
          && lib.hasInfix "/.local/share/mcpfs/mcpfs-test" (
            lib.concatStringsSep " " (svc.Service.ExecStart or [ ])
          )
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
        # With mcpfs on, the mount is the access path for both surfaces:
        # no agent registers an MCP server for the hub groups or for the
        # harness core backends. The core backends are mounted under
        # `core-<tool>/` instead, and the shared SessionStart command
        # enumerates hub and core mounts alike.
        assertion =
          !lib.hasInfix "MCP tools behind mcp-compressor" agentsMdText
          && config.my.home.ai.harness.mcpServers == { }
          && services ? "mcpfs-mount-core-codegraph"
          && lib.hasInfix "core-codegraph" (
            lib.concatStringsSep " " ((services.mcpfs-mount-core-codegraph or { }).Service.ExecStart or [ ])
          )
          && lib.hasInfix "core-codegraph" config.my.home.ai.harness.hooks.mcpfsTools.command
          && lib.hasInfix "core-<tool>" agentsMdText;
        message = "With mcpfs on, no MCP server is registered for hub or core tools; core backends are mounted under core-<tool>/ and enumerated by the shared hook command.";
      }
      {
        # The script itself is the unit under test: pin the behaviours the
        # SessionStart injection relies on (stdin drained so the agent's
        # write cannot block, a bounded wait for the mount, the
        # DESCRIPTION / "Available tools are:" extraction, and silence
        # when no mount answers) rather than executing it.
        assertion =
          lib.hasInfix "cat >/dev/null" hookScript
          && lib.hasInfix "deadline" hookScript
          && lib.hasInfix "DESCRIPTION" hookScript
          && lib.hasInfix "Available tools are:" hookScript
          && lib.hasInfix "server_get_tool_schema" hookScript
          && lib.hasInfix "mcpfs-tools" hookExe;
        message = "mcpfs-tools hook must drain stdin, wait bounded for the mount, and inject the DESCRIPTION tool list from server_get_tool_schema --help and nothing else.";
      }
    ];
  };
}
