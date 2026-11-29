{ lib, config, ... }:
let
  promptSymbol = ''\$'';
  transientPromptFunc = ''
    printf "\e[1;32m${promptSymbol}\e[0m "
  '';
in {
  programs.powerline-go = {
    # enable = true;
    modules = [
      "host" "cwd" "venv" "git" "hg" "docker" "wsl"
    ];
    modulesRight = [
      "newline" "time" "exit" "root"
    ];
    settings = {
      hostname-only-if-ssh = true;
      numeric-exit-codes = true;
      mode = "flat";
      cwd-max-depth = 5;
      cwd-max-dir-size = 10;
      cwd-mode = "simple";
      git-mode = "simple";
    };
  };

  programs.starship = {
    enable = true;
    enableTransience = true;

    # Fish-only: init in interactive shells so transience keeps working.
    enableInteractive = true;
    settings = {

      add_newline = true;
      package.disabled = true;
      username = {
        show_always = true;
      };
      battery = {
        format = lib.concatStrings [
          "$symbol"
          "$percentage"
          "($style)"
          " "
        ];
        full_symbol = "🔋";
        charging_symbol = "⚡";
        discharging_symbol = "🔋";
        unknown_symbol = "❓";
        empty_symbol = "🪫";
      };
      cmd_duration.format = lib.concatStrings [
        "⌛ "
        "$duration "
        "($style)"
      ];
      scan_timeout = 10;
      character = {
        success_symbol = "[${promptSymbol}](bold green)";
        error_symbol = "[${promptSymbol}](bold red)";
        vimcmd_symbol = "[<](bold green)";
      };
      directory = {
        truncation_length = 5;
        truncation_symbol = "…/";
        truncate_to_repo = false;
        format = "[$path]($style)[$lock_symbol]($lock_style) ";
        read_only = "🔒";
        substitutions = {
          "/github.com/" = "/gh/";
        };
      };
      git_status = {
        ahead = "⇡\${count}";
        diverged = "⇕⇡\${ahead_count}⇣\${behind_count}";
        behind = "⇣\${count}";
        up_to_date = "✓";
        stashed = "📦";
      };
      git_commit.tag_symbol = "🔖 ";
      git_branch.symbol = "🌱 "; # alacritty default font cannot load default symbol.
      # default symbols are emojis
    };
  };
  # To change transient prompt symbol from ">", must define starship_transient_prompt_func
  programs.fish.interactiveShellInit = ''
    function starship_transient_prompt_func
      ${transientPromptFunc}
    end
  '';
}
