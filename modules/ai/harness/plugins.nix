{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.my.home.ai;

  # Codex copies plugin contents into its cache without following symlinks
  # (entry.file_type() skips symlinked files), so home.file symlinks install an
  # empty plugin and hooks disappear. Materialize real files via activation.
  installAgentPlugins = plugins:
    lib.concatStringsSep "\n" (
      lib.mapAttrsToList (pluginName: pkg: ''
        pluginDest="${config.home.homeDirectory}/.agents/plugins/${pluginName}"
        mkdir -p "${config.home.homeDirectory}/.agents/plugins"
        # Stage beside the destination and rename into place, so a failed
        # copy never leaves a half-installed plugin behind.
        pluginStage=$(mktemp -d "${config.home.homeDirectory}/.agents/plugins/.${pluginName}.stage.XXXXXX")
        trap 'rm -rf -- "$pluginStage" "$pluginDest.old.$$"' EXIT
        cp -r "${pkg}/." "$pluginStage"
        chmod -R u+w "$pluginStage"
        rm -rf "$pluginDest.old.$$"
        if [ -e "$pluginDest" ]; then mv "$pluginDest" "$pluginDest.old.$$"; fi
        if ! mv "$pluginStage" "$pluginDest"; then
          if [ -e "$pluginDest.old.$$" ]; then mv "$pluginDest.old.$$" "$pluginDest"; fi
          exit 1
        fi
        rm -rf "$pluginDest.old.$$"
        trap - EXIT
      '') plugins
    );

  pluginPackages = lib.mapAttrs (
    pluginName: files:
    pkgs.runCommand pluginName {} ''
      mkdir -p "$out"

      ${lib.concatStringsSep "\n" (
        lib.mapAttrsToList (
          fileName: value:
          let
            json = builtins.toJSON value;
          in
          ''
            mkdir -p "$out/$(dirname '${fileName}')"
            cat > "$out/${fileName}" <<'EOF'
            ${json}
            EOF
          ''
        )
        files
      )}
    ''
  ) cfg.harness.plugins;
in
{
  options.my.home.ai.harness.plugins =
    with lib;
    with lib.types;
    mkOption {
      description = ''
        Agent plugin file sets, keyed by plugin name. Each value maps a
        plugin-relative file name to its JSON or TOML content, and every
        agent module contributes its own entry here.

        Empty by default: the modules that define plugins set what they need,
        so a machine enabling the harness without any agent gets no plugin
        tree rather than a reference to a set this module never builds.
      '';
      type = attrs;
      default = { };
    };

  config = lib.mkIf cfg.harness.enable {
    home.activation.installAgentPlugins =
      lib.hm.dag.entryAfter [ "writeBoundary" ] (installAgentPlugins pluginPackages);
    my.home.ai.harness.pluginPackages = pluginPackages;
  };
}
