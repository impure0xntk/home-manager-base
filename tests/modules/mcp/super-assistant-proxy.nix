# MCP SuperAssistant proxy unit assertions.
#
# The proxy has no config file of its own beyond the JSON this module
# renders, so the systemd unit and the rendered config are the only
# observable decisions. The assertions below read both.
#
# What is worth pinning:
#
#   - the proxy binary must be installed: the unit ExecStart points at
#     the store path, and hand use (debugging the proxy) needs the same
#     binary on home.packages.
#   - `ExecStart` must carry `--config <store file>`: without it the
#     proxy cannot see any `mcpServers` entry.
#   - `ExecStart` must carry `--outputTransport`, `--host` and
#     `--port`: these decide the URL the extension sidebar connects
#     to, so hardcoding upstream's values would silently ignore the
#     options.
#   - the unit must be wired into `default.target`, otherwise enabling
#     the option installs a package and a unit that never start.
#   - the rendered config must contain each server in Claude Desktop
#     `mcpServers` shape (`command`, plus `args`/`env` only when set).
{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.my.home.mcp.superAssistantProxy;

  unit = config.systemd.user.services.mcp-superassistant-proxy;
  service = unit.Service;

  execStart = service.ExecStart or [ ];
  execStartList = if lib.isList execStart then execStart else [ execStart ];
  execStartText = lib.concatStringsSep " " execStartList;

  words = lib.splitString " " execStartText;
  configFlagIndex = lib.findFirst (idx: lib.elemAt words idx == "--config") 0 (
    lib.range 0 (lib.length words - 1)
  );
  configPath = lib.elemAt words (configFlagIndex + 1);
  renderedConfig = builtins.readFile configPath;
  rendered = builtins.fromJSON renderedConfig;

  # A package's store name carries its pname, so matching on the name works
  # whether the entry is a derivation or a symlinkJoin.
  installed = p: lib.any (entry: lib.hasInfix p entry.name or false) config.home.packages;
in
{
  config = {
    my.home.mcp.superAssistantProxy = {
      enable = true;
      servers = {
        desktop-commander = {
          command = "npx";
          args = [
            "-y"
            "@wonderwhy-er/desktop-commander"
          ];
        };
        env-server = {
          command = "/bin/true";
          env = {
            SAMPLE_TOKEN = "sample";
          };
        };
      };
      # Non-defaults, so no assertion can pass on an upstream fallback.
      transport = "streamableHttp";
      host = "[IP_ADDRESS]";
      port = 3007;
      corsOrigin = "https://example.invalid";
      extraArgs = [ "--stateless" ];
    };

    assertions = [
      {
        assertion = installed "mcp-superassistant-proxy";
        message = "enabling the proxy must install the proxy binary; the unit shells out to it.";
      }
      {
        assertion = lib.hasInfix "/bin/mcp-superassistant-proxy" execStartText;
        message = "the unit must start the proxy binary.";
      }
      {
        assertion =
          lib.hasInfix "--config /nix/store/" execStartText
          && lib.hasInfix "--outputTransport streamableHttp" execStartText
          && lib.hasInfix "--host [IP_ADDRESS]" execStartText
          && lib.hasInfix "--port 3007" execStartText
          && lib.hasInfix "--corsOrigin https://example.invalid" execStartText
          && lib.hasInfix "--stateless" execStartText;
        message = "the unit must pass config file, transport, host, port and extra args from the options.";
      }
      {
        assertion = lib.elem "default.target" unit.Install.WantedBy;
        message = "the proxy must be enabled in default.target, or enabling the option produces a unit that never starts.";
      }
      {
        assertion = service.Type == "simple" && service.Restart == "on-failure";
        message = "the proxy is a long-lived process, so the unit must be simple and restart on failure.";
      }
      {
        # `args`/`env` are omitted when empty so the rendered config
        # matches the Claude Desktop shape exactly; a present-but-empty
        # list would still work upstream, but pinning the omission
        # keeps the file diffable against a hand-written config.
        assertion =
          rendered.mcpServers.desktop-commander.command == "npx"
          &&
            rendered.mcpServers.desktop-commander.args == [
              "-y"
              "@wonderwhy-er/desktop-commander"
            ]
          && !(rendered.mcpServers.desktop-commander ? env)
          && rendered.mcpServers.env-server.env.SAMPLE_TOKEN == "sample"
          && !(rendered.mcpServers.env-server ? args);
        message = "the rendered config must carry each server as { command, args?, env? } in mcpServers shape.";
      }
      {
        # The proxy is a per-user listener reached by the browser on the
        # same host.
        assertion = cfg.port >= 1024;
        message = "the proxy port must be unprivileged.";
      }
    ];
  };
}
