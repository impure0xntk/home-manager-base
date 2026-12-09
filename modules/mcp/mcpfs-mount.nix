# Generic mcpfs mount method, shared by every surface that exposes an MCP
# server as files: the hub groups (fed in by ./mcpfs.nix) and the harness
# core backends (fed in by ../ai/harness/mcp.nix, which registers the
# enabled `codingAgentTools` backends here when mcpfs is on).
#
# This module owns only the mount method itself:
#   - mountpoints resolved under `my.home.mcp.mcpfs.mountRoot`
#   - the resident systemd user service shape (clear a stale mount, run
#     the mount wrapper, unmount on stop) around an arbitrary wrapper
#
# Which servers get mounted is never decided here. Publishers register
# mounts under `my.home.mcp.mcpfs.mounts` (mount directory name -> wrapper
# script), and this module turns each entry into a resident service. The
# wrapper for a plain stdio server is built by ./mount-script.nix. The
# mount cannot be made from a SessionStart hook: hooks run inside the
# agent sandbox (NoNewPrivs, single-mapping user namespace), where the
# setuid fusermount3 is neutralised and the mount fails with "Operation
# not permitted". So every mount is a host-side service and the hook only
# reads the result. See docs/mcpfs-utilization.md and the repo-root note
# mcpfs-mount-operation-not-permitted.md.
{
  config,
  lib,
  ...
}:

let
  mcpfsCfg = config.my.home.mcp.mcpfs;

  # The mount root is the readOnly `mountRoot` option in mcpfs.nix,
  # defaulting to ${xdg.dataHome}/mcpfs. It must not live under /tmp:
  # fence mounts a private tmpfs over /tmp inside the sandbox (the `code`
  # template's allowWrite entry), which hides every host mount under it.
  # Verified 2026-12-07: a FUSE mount at /tmp/mcpfs/primary was completely
  # invisible inside the sandbox despite allowRead/allowExecute. Under
  # dataHome the parent directory is already bind-mounted from the host
  # (the sandbox stateRoots), so a host-side FUSE mount shows through
  # into the sandbox. Every consumer (service, prompt, SessionStart
  # hooks, sandbox allowances) reads this one option.
  mountRoot = mcpfsCfg.mountRoot;
  mountPoint = name: "${mountRoot}/${name}";

  # Use the system setuid wrapper, not the store fuse3 binary: the store
  # copy cannot unmount a mount it did not create and fails with
  # "Operation not permitted", leaving the stale mount for the next start
  # to trip over.
  unmount = mountpoint: "-/run/wrappers/bin/fusermount3 -uz -- ${mountpoint}";

  # Resident service wrapping one foreground mount script. The wrapper
  # execs mcpfs-fusefs, so Type=simple models it directly; ExecStopPost
  # removes the mountpoint because the wrapper's EXIT trap cannot fire
  # after exec. ExecStartPre clears a stale mountpoint left by a crashed
  # predecessor so the wrapper's mkdir/mount cannot fail on the "already
  # mounted" path; it is best-effort (- prefix) because nothing mounted
  # is a success case, not a failure. The service is wanted by
  # default.target so the mount exists before any agent session starts,
  # instead of being created lazily by the hook.
  residentService =
    {
      name,
      script,
      environment ? [ ],
    }:
    {
      Unit = {
        Description = "mcpfs mount of ${name} at ${mountPoint name}";
        Documentation = "https://github.com/openai/mcpfs";
        After = [ "network-online.target" ];
        Wants = [ "network-online.target" ];
      };
      Service = {
        Type = "simple";
        ExecStartPre = [ (unmount (mountPoint name)) ];
        ExecStart = [ "${lib.getExe script} ${mountPoint name}" ];
        ExecStopPost = [ (unmount (mountPoint name)) ];
        Environment = environment;
        # First catalogue fetch can be slow; do not kill the mount while
        # it is still answering the initial tools/list.
        TimeoutStartSec = "120";
        TimeoutStopSec = "30";
      };
      Install.WantedBy = [ "default.target" ];
    };

  # One resident service per published mount, named after the mount
  # directory (`mcpfs-mount-<name>`).
  mountServices = lib.listToAttrs (
    lib.mapAttrsToList (name: mount: {
      name = "mcpfs-mount-${name}";
      value = residentService {
        inherit name;
        script = mount.script;
        environment = mount.environment;
      };
    }) mcpfsCfg.mounts
  );
in
{
  options.my.home.mcp.mcpfs.mounts = lib.mkOption {
    type = lib.types.attrsOf (
      lib.types.submodule {
        options = {
          script = lib.mkOption {
            type = lib.types.package;
            description = ''
              Foreground mcpfs mount wrapper for this mount. The resident
              service execs it with the mountpoint as its first argument,
              after clearing any stale mount there.
            '';
          };
          environment = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = [ ];
            description = "Environment assignments the resident service hands to the mount wrapper.";
          };
        };
      }
    );
    default = { };
    description = ''
      MCP servers published for mcpfs mounting, keyed by mount directory
      name under `mountRoot` (for example `primary` for a hub group or
      `core-codegraph` for a harness core backend). Each entry becomes a
      resident `mcpfs-mount-<name>` systemd user service. Publishers: the
      hub groups in `modules/mcp/mcpfs.nix`, the harness core backends in
      `modules/ai/harness/mcp.nix` (enabled `codingAgentTools` only, and
      only while mcpfs is on).
    '';
  };

  config = lib.mkIf mcpfsCfg.enable {
    systemd.user.services = mountServices;
  };
}
