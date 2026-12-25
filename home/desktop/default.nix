# The Hyprland desktop: compositor config, Quiet Shell and the session services
# around them. Separate from the workstation's dev tools and secrets so a VM test
# can import exactly this (tests/nixos/desktop-session.nix).
{
  config,
  lib,
  pkgs,
  ...
}:
let
  quietShell = pkgs.callPackage ../../packages/quiet-shell {
    # kitty, nvim, hyprctl and theme-switch belong to the desktop, not the shell
    # package; theme-switch also calls back into the shell, so packaging it would
    # be a cycle. These directories guarantee them however the shell is started.
    extraPath = [
      "${config.home.profileDirectory}/bin"
      "/run/current-system/sw/bin"
    ];
  };

  # Under the Lua config, `hyprctl dispatch` takes a Lua dispatcher expression.
  # The legacy `dispatch dpms on` form fails with a Lua syntax error, which
  # left the screen dark after resume. An unknown action toggles instead of
  # failing, so only pass "on" or "off".
  dpms = action: "hyprctl dispatch \"hl.dsp.dpms({ action = '${action}' })\"";
in
{
  imports = [ ../theme/module.nix ];

  xdg.userDirs.pictures = "${config.xdg.dataHome}/pictures";

  home.packages = [
    (pkgs.writeShellApplication {
      name = "hypr-spotify-autostart";
      runtimeInputs = [ pkgs.systemd ];
      text = builtins.readFile ../files/scripts/hypr-spotify-autostart.sh;
    })

    quietShell

    # Click hints for every app (SUPER+G in hyprland.lua). wl-kbptr draws them; its
    # config follows the theme, so home/theme/module.nix writes it.
    (pkgs.callPackage ../../packages/click-hints { })
    pkgs.wl-kbptr
  ];

  xdg.configFile = {
    "kitty/kitty.conf".source = ../files/kitty/kitty.conf;
    "hypr/hyprland.lua".source = ../files/hypr/hyprland.lua;
    "hypr/hyprlock.conf".source = ../files/hypr/hyprlock.conf;
    "hypr/lock-status".source = lib.getExe (
      pkgs.writeShellApplication {
        name = "lock-status";
        text = builtins.readFile ../files/hypr/lock-status.sh;
      }
    );
  };

  services = {
    cliphist.enable = true;

    # Hyprland-native idle daemon. Single source of truth for desktop idle
    # behavior: lock at 5 minutes, screen off at 5:30, suspend at 15 minutes.
    # Uses loginctl lock-session so Hyprland's session-lock protocol handles
    # hyprlock lifecycle independently of the idle timer.
    hypridle = {
      enable = true;
      settings = {
        general = {
          after_sleep_cmd = dpms "on";
          before_sleep_cmd = "loginctl lock-session";
          lock_cmd = "pidof hyprlock || ${pkgs.hyprlock}/bin/hyprlock";
        };
        listener = [
          # Idle locks only: a few seconds to move the mouse and carry on
          # without a password. Manual and before-sleep locks go through
          # lock_cmd above and always ask.
          {
            timeout = 300;
            on-timeout = "pidof hyprlock > /dev/null || ${pkgs.hyprlock}/bin/hyprlock --grace 5";
          }
          {
            timeout = 330;
            on-timeout = dpms "off";
            on-resume = dpms "on";
          }
          {
            timeout = 900;
            on-timeout = "${pkgs.systemd}/bin/systemctl suspend";
          }
        ];
      };
    };
  };

  # The shell's notes file (SUPER+SHIFT+N). Created empty if missing, never
  # overwritten; the restic backup lists it and would warn if it were absent.
  systemd.user.tmpfiles.rules = [
    "d %h/.local/share/quiet-shell 0700 - - -"
    "f %h/.local/share/quiet-shell/notes.md 0600 - - -"
  ];

  home.activation = {
    # Move the directory as a whole before XDG creates the destination. Never
    # merge two existing trees or follow a user-created Pictures symlink.
    movePicturesOutOfHome =
      lib.hm.dag.entryBetween [ "createXdgUserDirectories" ] [ "writeBoundary" ]
        ''
          old="$HOME/Pictures"
          new="${config.xdg.userDirs.pictures}"
          if [[ -d $old && ! -L $old ]]; then
            if [[ -e $new || -L $new ]]; then
              warnEcho "Not moving $old: $new already exists. Merge them by hand."
            else
              run mkdir -p "$(dirname "$new")"
              run mv -T -- "$old" "$new"
            fi
          fi
        '';

    # Brings the notes along from ~/notes.md, their old home. Runs at the switch that
    # changes the path, so the file and the shell move together. An empty new file is
    # only the tmpfiles placeholder; real notes there are never overwritten.
    moveNotesOutOfHome = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
      old="$HOME/notes.md"
      new="${config.xdg.dataHome}/quiet-shell/notes.md"
      if [[ -f $old && ! -L $old ]]; then
        if [[ -s $new ]]; then
          warnEcho "Not moving $old: $new already has notes. Merge them by hand."
        else
          run mkdir -p "$(dirname "$new")"
          run mv -f "$old" "$new"
        fi
      fi
    '';
  };

  systemd.user = {
    # Every minute: cheap while nothing is switched on, and a reset is caught
    # within a minute of when it falls.
    timers.quiet-agent-resume = {
      Unit = {
        Description = "Check for Claude sessions to resume after a usage limit";
        PartOf = [ "graphical-session.target" ];
      };
      Timer = {
        OnCalendar = "minutely";
        AccuracySec = "10s";
      };
      Install.WantedBy = [ "graphical-session.target" ];
    };

    services = {
      # A unit so it heals by itself when a rebuild severs its Wayland connection.
      # Holds the tray's registry so it outlives shell restarts; Spotify aborted
      # whenever the registry vanished with the shell.
      tray-watcher = {
        Unit = {
          Description = "Tray icon registry";
          After = [ "graphical-session.target" ];
          PartOf = [ "graphical-session.target" ];
        };
        Service = {
          Type = "dbus";
          BusName = "org.kde.StatusNotifierWatcher";
          ExecStart = "${quietShell.trayWatcher}/bin/quiet-tray-watcher";
          Restart = "always";
          RestartSec = 2;
        };
        Install.WantedBy = [ "graphical-session.target" ];
      };
      # Carries on a Claude session switched on in the overview once the usage
      # limit that stopped it resets; see packages/quiet-shell/shell/scripts/resume.py.
      quiet-agent-resume = {
        Unit = {
          Description = "Resume Claude sessions after their usage limit resets";
          After = [ "graphical-session.target" ];
        };
        Service = {
          Type = "oneshot";
          ExecStart = lib.getExe' quietShell "quiet-agent-resume";
        };
      };
      quiet-shell = {
        Unit = {
          Description = "Quiet desktop shell";
          After = [
            "graphical-session.target"
            "tray-watcher.service"
          ];
          Wants = [ "tray-watcher.service" ];
          PartOf = [ "graphical-session.target" ];
        };
        Service = {
          # Agent Desktop runs from its checkout, which is on no PATH. Without this
          # the shell never hears that an agent needs you or is using the screen.
          Environment = "\"QUIET_AGENT_EVENTS=exec %h/agent-desktop/.venv/bin/agent-desktop events --follow\"";
          ExecStart = "${quietShell}/bin/quiet-shell";
          Restart = "always";
          RestartSec = 2;
        };
        Install.WantedBy = [ "graphical-session.target" ];
      };
    };
  };
}
