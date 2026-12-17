# mcpfs: mount each MCP hub group as a read-only filesystem.
#
# hub.nix already builds the per-server pieces (the stdio bridge
# `mcp-remote-group-<server>` and the foreground mount wrapper
# `mcpfs-mount-<server>`); this module publishes one mount per hub
# server to the generic mount method in ./mcpfs-mount.nix, which
# schedules each as a resident systemd user service. The prompt
# fragment below is owned here; the mount itself cannot be made from a
# SessionStart hook: hooks run inside the agent sandbox (NoNewPrivs,
# single-mapping user namespace), where the setuid fusermount3 is
# neutralised and the mount fails with "Operation not permitted". So
# the mount is a host-side service and the hook only reads the result.
# See docs/mcpfs-utilization.md and the repo-root note
# mcpfs-mount-operation-not-permitted.md.

{
  config,
  pkgs,
  lib,
  ...
}:
let
  hub = config.my.home.mcp.hub.client;
  mcpfsCfg = config.my.home.mcp.mcpfs;

  # The mount root is the readOnly `mountRoot` option below, defaulting
  # to ${xdg.dataHome}/mcpfs. It must not live under /tmp: fence mounts
  # a private tmpfs over /tmp inside the sandbox (the `code` template's
  # allowWrite entry), which hides every host mount under it. Verified
  # 2026-12-07: the FUSE mount at /tmp/mcpfs/primary was completely
  # invisible inside the sandbox despite allowRead/allowExecute.
  # Under dataHome the parent directory is already bind-mounted from
  # the host (the sandbox stateRoots), so the host-side FUSE mount
  # shows through into the sandbox. Every consumer (service, prompt,
  # SessionStart hooks, sandbox allowances) reads this one option.
  mountRoot = mcpfsCfg.mountRoot;

  # Per-server scripts (stdio bridge and mount wrapper) shared with
  # hub.nix: it installs them on home.packages for hand use, this module
  # schedules the mount wrapper as a resident service. Both are built
  # from the same helpers in hub.nix so the service and the manual
  # command can never drift; resolving through home.packages is not an
  # option, that list is what the module system is still computing.
  mountScripts = import ./scripts.nix { inherit pkgs lib; };

  # The mount wrapper per server, built by the shared helper. Looking
  # it up by pname in the generated list would force evaluation of every
  # package only to find one by name; building it directly is cheaper
  # and cannot miss.
  mountScriptFor = server: mountScripts.mcpfsMountScript server;

  # Static guidance for the mounted tree. The dynamic part (the actual
  # tool list) is injected per session by the SessionStart hook; this
  # fragment only teaches where the tree is and how to read it, so it
  # stays true when the mount is absent.
  #
  # The pipe/composition section below carries the proactive-use rules:
  # prefer mcpfs scripts over the MCP round-trip, and pipe structured
  # output straight into jq/grep/sort instead of dumping it whole or
  # routing it through a temp file. Every pipe example here was run
  # against the live `primary` mount (2026-12-07).
  mcpfsPrompt = ''
    ### MCP tools as files (mcpfs)

    - MCP hub groups are also mounted as read-only filesystems under
      `${mountRoot}/<server>/` (one directory per hub server). Inside,
      `<server>/tools/<name>` is an executable script per MCP tool and
      `<server>/resources/` holds MCP resources.
    - Harness core backends (codegraph, ctx) are mounted the same way
      under `${mountRoot}/core-<tool>/` when mcpfs is on, instead of
      being registered as MCP servers; `${mountRoot}/core-<tool>/tools/<name> --help`
      works there too.
    - To learn a tool's arguments without a round trip, run
      `${mountRoot}/<server>/tools/<name> --help`: it prints the
      embedded name, description and input schema, and makes no MCP
      call. When several servers are mounted, a merged `tools/` also
      appears at the mount root; colliding names are exposed as
      `tools/<server>:<tool>`.
    - Without a mount (mcpfs off), learn a server's tool schema with
      `server_get_tool_schema --help` followed by `server_get_tool_schema`
      itself; the mount `--help` form above is the same lookup offline.
    - Executing a tool script is a real MCP call with side effects --
      the read-only filesystem only describes how it looks, not what it
      does. Tools are exposed uncompressed: `<server>/tools/<name>` is
      the real tool, with its real schema on `--help`. Use
      `server_get_tool_schema --help` when no mount answers; there is no
      schema-wrapper fallback.
    - The mount is a shared host resource managed by the
      `mcpfs-mount-<server>` user service; do not unmount it, start it
      again, or mount elsewhere. A session-start hook injects the
      current one-line tool list; if that list is missing, list
      `${mountRoot}/<server>/tools/` directly.

    #### Use mcpfs proactively, as shell pipelines (not one call at a time)

    Treat the mount as a Unix toolkit, not a file browser. `ls`/`cat`
    alone waste it: the win is composing tool scripts with `jq`, `grep`,
    `sort`, `wc` and command substitution in a single pipeline, so only
    the distilled result reaches context. Prefer an mcpfs script over
    the matching MCP tool whenever the mount answers -- it is cheaper,
    scriptable, and needs no schema round trip (`--help` first if
    unsure).

    - Discover before you call: `${mountRoot}/<server>/search --tools <word>`
      (add `--resources`/`--skills`) lists matching paths from the local
      catalog with no MCP round trip. Then run `<tool> --help` for that
      one tool only; never dump every `--help`.
    - Pipe structured output straight into `jq` -- do not save it to a
      temp file first, and do not paste the whole JSON into context.
      Each tool script takes its arguments as named options (`--help`
      lists them) and prints the tool result as JSON:

      ```sh
      ${mountRoot}/<server>/tools/devtools-all_internet_search \
        --query '["Java CVE critical 2025"]' --count 5 \
        | jq -r '.searches[0].results[] | "\(.title) | \(.url)"'
      ```

      `--pretty` is accepted before the options when JSON reaches `jq`;
      plain text results (single text block) must go to `grep`/`head`,
      not `jq` (jq exits with a parse error).
    - Chain tools with command substitution instead of copying URLs or
      IDs by hand:

      ```sh
      url=$(${mountRoot}/<server>/tools/devtools-all_internet_search \
        --query '["Java4Shell"]' --count 1 \
        | jq -r '.searches[0].results[0].url')
      ${mountRoot}/<server>/tools/devtools-all_fetch_url \
        --url "$url" --max_length 8000 | jq -r .content
      ```

    - Feed JSON on stdin when building input with `jq` (no temp files).
      The script's stdin form expects the bare tool input object:

      ```sh
      jq -n '{query:["CVE-2026-91403"],count:3}' \
        | ${mountRoot}/<server>/tools/devtools-all_internet_search \
        | jq -r '.searches[0].results[].url'
      ```

      Named-option form (`--name VALUE`, `--name=VALUE`) is the other
      supported shape, and `--pretty` must precede them.
    - Never pass the JSON as a file-path argument
      (`devtools-all_internet_search input.json`): `--help` advertises
      that form, but the live mount rejects the path itself as JSON
      (`expected a JSON object: expected value at line 1 column 1`).
      Feed the same JSON on stdin instead (`... | <tool>` or
      `< input.json`); inline JSON and named options also work.
    - Aggregate locally before reporting: run several queries in one
      call (the tool fans them out), then pipe once:

      ```sh
      ${mountRoot}/<server>/tools/devtools-all_internet_search \
        --query '["a","b"]' --count 5 \
        | jq -r '.searches[].query, (.searches[].results[].description)' \
        | grep -oE 'CVE-[0-9]{4}-[0-9]+' | sort | uniq -c | sort -rn
      ```

    - Read resources/skills as files (`cat`, `head`); their xattrs via
      `getfattr -d -m '^user\.mcp\.' <path>` give name/description/schema
      without executing anything. Executing any tool script is a live
      MCP call with side effects -- the read-only mount does not make
      it safe. Do not unmount or remount; the service owns the mount.
  '';
in
{
  options.my.home.mcp.mcpfs = {
    enable = lib.mkEnableOption ''
      Mount each hub server's groups via mcpfs as a resident systemd
      user service and document the tree in the harness prompt.
      Requires `my.home.mcp.hub.client.enable`; with the hub disabled
      this option is inert. Set to `false` to keep the CLI mount
      wrappers from hub.nix without the resident service or prompt.
    '';

    group = lib.mkOption {
      type = lib.types.str;
      default = "global";
      description = ''
        Hub group mounted by the services, passed to the mount wrapper
        as `MCPFS_GROUP`. Matches the default the stdio bridge uses
        when launched with no argument.
      '';
    };

    mountRoot = lib.mkOption {
      type = lib.types.str;
      default = "${config.xdg.dataHome}/mcpfs";
      readOnly = true;
      description = ''
        Root of the per-server mcpfs mounts (one subdirectory per hub
        server). Lives under the XDG data home, not /tmp, because fence
        over-mounts /tmp with a private tmpfs inside the sandbox and
        would hide a host FUSE mount there. Read-only: derived so the
        service, hooks, prompt and sandbox allowances cannot drift.
      '';
    };

    waitSeconds = lib.mkOption {
      type = lib.types.ints.unsigned;
      default = 15;
      description = ''
        How long the SessionStart hook waits for a mount to answer
        before giving up silently. The hook must never stall or fail a
        session over a missing mount.
      '';
    };
  };

  config = lib.mkIf (hub.enable && mcpfsCfg.enable) {
    home.packages = with pkgs; [
      jq
    ];

    # One published mount per hub server, scheduled resident by the
    # generic mount method in ./mcpfs-mount.nix. The hub wrapper
    # (mcpfsMountScript) is a foreground process, and the service pins
    # the mount root so every consumer (hook, prompt, sandbox) agrees on
    # one path; MCPFS_GROUP selects the hub group.
    my.home.mcp.mcpfs.mounts = lib.listToAttrs (
      map (server: {
        name = server.name;
        value = {
          script = mountScriptFor server;
          environment = [ "MCPFS_GROUP=${mcpfsCfg.group}" ];
        };
      }) hub.servers
    );

    # Static prompt fragment; the per-session tool list is the hook's job.
    my.home.ai.harness.agentsMdExtraText.mcpfs = lib.mkDefault mcpfsPrompt;

    assertions = [
      {
        assertion = lib.all (s: mountScriptFor s != null) hub.servers;
        message = "my.home.mcp.mcpfs: every hub server needs its mcpfs-mount-<server> script from the shared helper before a service can schedule it.";
      }
    ];
  };
}
