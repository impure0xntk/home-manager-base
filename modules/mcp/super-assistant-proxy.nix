# MCP SuperAssistant proxy: a long-lived local HTTP bridge between the
# browser extension and stdio MCP servers.
#
# The extension side is deliberately out of scope here. It is a browser
# add-on installed by hand, so this module covers only its counterpart:
# the Node proxy from `@srbhptl39/mcp-superassistant-proxy`, which spawns
# the MCP servers named in its `mcpServers` config and serves them to the
# extension over SSE, streamable HTTP or WebSocket.
#
# The proxy stays resident as a user service. It reads one JSON config
# file (Claude Desktop / Cursor shape: `mcpServers = { name = { command,
# args, env }; }`), so the module declares the config as an option and
# renders it to a store file the service reads. Upstream defaults to SSE
# on port 3006 (`http://localhost:3006/sse`); the extension's sidebar
# connects to that URL in the browser, which is why the transport and
# host/port are options rather than being fixed to stdio.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.my.home.mcp.superAssistantProxy;

  proxyBin = lib.getExe pkgs.my.mcp-superassistant-proxy;

  serverType = lib.types.submodule {
    options = {
      command = lib.mkOption {
        type = lib.types.str;
        description = ''
          Command of the stdio MCP server the proxy spawns.

          Mirrors the Claude Desktop `mcpServers` entry shape. Remote
          (URL) servers need no entry here: the config accepts them too,
          but they are served by their own host, not by this proxy.
        '';
      };

      args = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = "Arguments passed to the MCP server command.";
      };

      env = lib.mkOption {
        type = lib.types.attrsOf lib.types.str;
        default = { };
        description = ''
          Environment for the spawned MCP server process only.

          Secrets belong here via sops/keyring paths, never inlined.
        '';
      };
    };
  };

  configFile = pkgs.writeText "mcp-superassistant-proxy-config.json" (
    builtins.toJSON {
      mcpServers = lib.mapAttrs (
        _name: server:
        {
          inherit (server) command;
        }
        // lib.optionalAttrs (server.args != [ ]) { args = server.args; }
        // lib.optionalAttrs (server.env != { }) { env = server.env; }
      ) cfg.servers;
    }
  );
in
{
  options.my.home.mcp.superAssistantProxy = {
    enable = lib.mkEnableOption "MCP SuperAssistant proxy for the browser extension";

    servers = lib.mkOption {
      type = lib.types.attrsOf serverType;
      default = { };
      example = lib.literalExpression ''
        {
          desktop-commander = {
            command = "npx";
            args = [
              "-y"
              "@wonderwhy-er/desktop-commander"
            ];
          };
        }
      '';
      description = ''
        Stdio MCP servers the proxy spawns, in Claude Desktop
        `mcpServers` shape. Each becomes one entry in the rendered
        config file.
      '';
    };

    transport = lib.mkOption {
      type = lib.types.enum [
        "sse"
        "streamableHttp"
        "ws"
      ];
      default = "sse";
      description = ''
        Output transport passed as `--outputTransport`. Decides which
        URL the extension sidebar connects to: `/sse` for SSE, `/mcp`
        for streamable HTTP, `/message` for WebSocket.
      '';
    };

    host = lib.mkOption {
      type = lib.types.str;
      default = "localhost";
      description = "Interface the proxy listens on. Keep it loopback unless the extension runs on another host.";
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 3006;
      description = "Port the proxy listens on (upstream default 3006).";
    };

    corsOrigin = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "https://chatgpt.com";
      description = ''
        `Access-Control-Allow-Origin` value for browser calls.
        Null keeps upstream behaviour (reflect the request origin);
        set it to the AI platform origin to restrict which web page
        may talk to the proxy.
      '';
    };

    extraArgs = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "--stateless" ];
      description = "Extra arguments appended to the proxy command line.";
    };
  };

  config = lib.mkIf cfg.enable {
    home.packages = [ pkgs.my.mcp-superassistant-proxy ];

    systemd.user.services.mcp-superassistant-proxy = {
      Unit = {
        Description = "MCP SuperAssistant proxy (browser extension bridge)";
        Documentation = [ "https://github.com/srbhptl39/MCP-SuperAssistant" ];
        After = [ "network-online.target" ];
        Wants = [ "network-online.target" ];
      };

      Service = {
        Type = "simple";
        Restart = "on-failure";
        RestartSec = "5s";

        ExecStart = lib.concatStringsSep " " (
          lib.flatten [
            proxyBin
            "--config"
            configFile
            "--outputTransport"
            cfg.transport
            "--host"
            cfg.host
            "--port"
            (toString cfg.port)
            (lib.optionals (cfg.corsOrigin != null) [
              "--corsOrigin"
              cfg.corsOrigin
            ])
            cfg.extraArgs
          ]
        );
      };

      Install.WantedBy = [ "default.target" ];
    };

    assertions = [
      {
        assertion = cfg.port >= 1024;
        message = "my.home.mcp.superAssistantProxy.port: use an unprivileged port; the proxy is a per-user service";
      }
    ];
  };
}
