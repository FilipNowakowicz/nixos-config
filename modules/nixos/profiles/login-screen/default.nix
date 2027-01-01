# The login screen: the lock screen's look (clock over the current theme's
# blurred wallpaper), drawn by Quickshell in a bare Hyprland and logging in
# through greetd. If it fails to come up, the same tty falls back to tuigreet.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.loginScreen;
  user = config.profiles.primaryUser;
  themeState = "${config.users.users.${user}.home or "/home/${user}"}/.local/state/theme/active";
  quietShell = pkgs.callPackage ../../../../packages/quiet-shell { };

  stateDir = "/run/login-screen";
  passwordFlag = "${stateDir}/password";
  launchedFlag = "${stateDir}/launched";
  shownFlag = "${stateDir}/shown";
  themeFile = "/run/login-theme/name";

  # The desktop starts on the picture the login screen ends on. Hyprland alone
  # shows an empty screen first and then a plain one until the wallpaper loads.
  hyprland = pkgs.hyprland.overrideAttrs (old: {
    patches = (old.patches or [ ]) ++ [ ./hyprland-background.patch ];
  });
  startSession = pkgs.writeShellScript "start-session" ''
    theme=
    [[ ! -r ${themeState} ]] || read -r theme <${themeState} || true
    [[ $theme =~ ^[a-z0-9-]+$ && -d ${themes}/$theme ]] || theme=${defaultTheme}
    export HYPRLAND_BACKGROUND=${themes}/$theme/desktop.png
    exec ${hyprland}/bin/start-hyprland --path ${hyprland}/bin/Hyprland
  '';

  # Every theme's colours and wallpaper. The greeter cannot read the user's
  # home, so it gets them from the store and only learns the theme's name.
  themeSources = ../../../../home/theme/themes;
  themes =
    pkgs.runCommandLocal "login-themes"
      {
        nativeBuildInputs = [
          pkgs.imagemagick
          pkgs.zstd
        ];
      }
      (
        lib.concatMapStrings (
          file:
          let
            name = lib.removeSuffix ".nix" file;
            theme = import (themeSources + "/${file}");
            colors = pkgs.writeText "${name}-colors.json" (
              builtins.toJSON {
                inherit name;
                inherit (theme.colors) bg accent text;
                appearance = theme.appearance or "dark";
              }
            );
          in
          ''
            mkdir -p $out/${name}
            ln -s ${colors} $out/${name}/colors.json
            # Blurred and dimmed once here, like hyprlock.conf does live.
            magick ${theme.wallpaper} -strip -alpha off -resize '1920x1080^' \
              -gravity center -extent 1920x1080 -blur 0x24 \
              -evaluate multiply 0.55 -quality 95 $out/${name}/background.jpg
            # As the desktop shows it: for the login screen to end on, and as raw
            # pixels for the console.
            magick ${theme.wallpaper} -strip -alpha off -colorspace sRGB -resize '1920x1080^' \
              -gravity center -extent 1920x1080 -define png:compression-level=1 \
              PNG24:$out/${name}/desktop.png
            magick $out/${name}/desktop.png -depth 8 BGRA:- | zstd -q -o $out/${name}/desktop.zst
          ''
        ) (lib.filter (lib.hasSuffix ".nix") (builtins.attrNames (builtins.readDir themeSources)))
      );
  defaultTheme = (import ../../../../home/theme/active.nix).name;

  keepScreen = pkgs.runCommandCC "keep-screen" { } ''
    mkdir -p $out/bin
    $CC -O2 -Wall -Wextra -Werror ${./keep-screen.c} -o $out/bin/keep-screen
  '';

  # Hyprland switches the panel off when it exits, a second of black with the
  # backlight flashing. After a login the desktop takes over the picture, so end
  # it without that, and while the login screen still draws: without it, Hyprland
  # would draw its own black background last. Its launcher goes too, or it would
  # start it again. keep-screen does both and keeps the picture up; the rest is
  # in case it fails.
  loginEnd = pkgs.writeShellScript "login-end" ''
    ${pkgs.util-linux}/bin/kill -USR1 \
      -q "$(${pkgs.procps}/bin/pgrep -n -u "$UID" '^[.]?Hyprland')" "$KEEP_SCREEN_PID" &&
      ${pkgs.coreutils}/bin/sleep 1
    exec ${pkgs.procps}/bin/pkill -KILL -u "$UID" '^[.]?(start-hyprland|Hyprland)'
  '';

  loginUi = pkgs.writeShellScript "login-ui" ''
    echo "$LOGIN_THEME" >${shownFlag}
    ${pkgs.quickshell}/bin/qs -p ${quietShell}/share/quiet-shell/greeter.qml
    [[ ! -e ${launchedFlag} ]] || exec ${loginEnd}
    exec ${pkgs.hyprland}/bin/hyprctl dispatch 'hl.dsp.exit()'
  '';

  greeter = pkgs.writeShellApplication {
    name = "login-screen";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.hyprland
      pkgs.tuigreet
      config.systemd.package
    ];
    text = ''
      rm -f ${passwordFlag} ${launchedFlag}
      theme=
      # Missing until a theme has been picked; the error would show on the tty.
      read -r theme 2>/dev/null <${themeFile} || true
      [[ $theme =~ ^[a-z0-9-]+$ && -d ${themes}/$theme ]] || theme=${defaultTheme}

      # The greeter account has no home to write to.
      export HOME=$XDG_RUNTIME_DIR
      # The desktop's pointer (home/profiles/desktop.nix), not Hyprland's own.
      export XCURSOR_THEME=Bibata-Modern-Classic XCURSOR_SIZE=24
      export XCURSOR_PATH=${pkgs.bibata-cursors}/share/icons
      export QUIET_COLORS=${themes}/$theme/colors.json
      export LOGIN_THEME=$theme
      export LOGIN_BACKGROUND=${themes}/$theme/background.jpg
      export LOGIN_DESKTOP=${themes}/$theme/desktop.png
      export LOGIN_UI=${loginUi}
      export LOGIN_END=${loginEnd}
      export LOGIN_USER=${user}
      export LOGIN_SESSION=${startSession}
      export LOGIN_PASSWORD_FLAG=${passwordFlag}
      export LOGIN_LAUNCHED_FLAG=${launchedFlag}
      export LOGIN_FINGERPRINT=${if cfg.fingerprint then "1" else "0"}
      # Not a desktop session: without this, Hyprland starts everything that
      # belongs to one (portals, Sunshine) while the screen is trying to draw.
      export HYPRLAND_NO_SD_TARGET=1
      # The shell would report on the tty that it was killed (loginUi).
      { systemd-cat -t login-screen ${keepScreen}/bin/keep-screen start-hyprland -- -c ${./greeter.lua} || true; } 2>/dev/null

      # Leaving without a login means the screen broke. greetd would give up for
      # good then, so ask for the password in text instead.
      [[ ! -e ${launchedFlag} ]] || exit 0
      unset HYPRLAND_NO_SD_TARGET
      touch ${passwordFlag}
      exec tuigreet --time --remember --cmd ${startSession}
    '';
  };

  # What the login screen reads from disk before it can draw: the binaries, the
  # libraries they link, and the graphics driver they open at run time.
  preloadFiles =
    pkgs.runCommand "login-screen-preload"
      {
        nativeBuildInputs = [
          pkgs.file
          pkgs.glibc.bin
        ];
      }
      ''
        shopt -s nullglob
        roots=(
          ${pkgs.hyprland}/bin/{.,}*
          ${pkgs.quickshell}/bin/{.,}*
          ${pkgs.mesa}/lib/lib{gallium,EGL_mesa,GLX_mesa}*.so*
          ${pkgs.mesa}/lib/gbm/*.so
          ${pkgs.qt6.qtwayland}/lib/qt-6/plugins/*/*.so
          ${pkgs.qt6.qtdeclarative}/lib/qt-6/qml/QtQuick/*.so
        )
        for root in "''${roots[@]}"; do
          [[ -f $root ]] || continue
          file=$(readlink -f "$root")
          [[ $(file -b "$file") == ELF* ]] || continue
          echo "$file"
          ldd "$file" | grep -o '/nix/store/[^ ]*' | xargs -r readlink -f
        done | sort -u > $out
        # An empty or gutted list would silently bring the slow start back.
        grep -q /libLLVM $out
        grep -q /libQt6Quick $out
      '';

  fingerprint = pkgs.writeShellApplication {
    name = "login-fingerprint";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gnugrep
      cfg.fprintd
    ];
    text = ''
      PASSWORD_FLAG=${passwordFlag}
    ''
    + builtins.readFile ./fingerprint.sh;
  };
in
{
  imports = [ ../meta.nix ];

  options.loginScreen = {
    fingerprint = lib.mkEnableOption "logging in with a finger, at any moment a password could be typed";
    fprintd = lib.mkOption {
      type = lib.types.package;
      default = config.services.fprintd.package;
      defaultText = lib.literalExpression "config.services.fprintd.package";
      description = "Provides `fprintd-verify`.";
    };
  };

  config = {
    assertions = [
      {
        # A configuration with no accounts yet has nobody to lock out.
        assertion =
          config.users.users ? ${user} || !lib.any (u: u.isNormalUser) (lib.attrValues config.users.users);
        message = "The login screen logs in profiles.primaryUser, but there is no account named ${user}.";
      }
    ];

    services.greetd = {
      enable = true;
      settings.default_session = {
        command = lib.getExe greeter;
        user = "greeter";
      };
    };

    security.pam.services = {
      # The password half, on its own so that the console login keeps its rules.
      greetd-password = {
        fprintAuth = false;
        enableGnomeKeyring = true;
      };
      greetd.rules.auth = {
        fingerprint = lib.mkIf cfg.fingerprint {
          order = config.security.pam.services.greetd.rules.auth.login.order - 10;
          control = "sufficient";
          modulePath = "${config.security.pam.package}/lib/security/pam_exec.so";
          args = [
            "quiet"
            "stdout"
            (lib.getExe fingerprint)
          ];
        };
        login.modulePath = lib.mkForce "greetd-password";
      };
    };

    systemd = {
      tmpfiles.rules = [ "d ${stateDir} 0755 greeter greeter -" ];

      services = {
        # "idle" holds the login back for up to five seconds so that boot
        # messages cannot print over a text greeter.
        greetd.serviceConfig.Type = lib.mkForce "simple";

        # Reads the login screen's files into memory while the disk is idle early
        # in boot. Loading them only when it starts costs over half a second.
        # Nothing waits for this.
        login-screen-preload = {
          description = "Read the login screen's files into memory";
          wantedBy = [ "sysinit.target" ];
          unitConfig = {
            DefaultDependencies = false;
            RequiresMountsFor = [ "/nix/store" ];
          };
          conflicts = [ "shutdown.target" ];
          before = [ "shutdown.target" ];
          serviceConfig = {
            Type = "simple";
            Nice = 10;
          };
          script = "xargs -a ${preloadFiles} cat > /dev/null";
        };

        # After a login the kernel shows its console until the desktop draws, about
        # a second. The splash is still in there and would flash up again: once the
        # login screen covers it, put the picture there that the login ends on.
        login-screen-console = {
          description = "Put the wallpaper on the console behind the login screen";
          unitConfig.StartLimitIntervalSec = 0;
          path = [ pkgs.zstd ];
          serviceConfig = {
            Type = "oneshot";
            User = "greeter";
            SupplementaryGroups = [ "video" ];
          };
          script = ''
            fb=/sys/class/graphics/fb0
            [[ -e /dev/fb0 ]] || exit 0
            sleep 1
            size=$(<$fb/virtual_size) stride=$(<$fb/stride)
            if [[ $size == 1920,1080 && $stride == 7680 ]]; then
              zstd -dcq "${themes}/$(<${shownFlag})/desktop.zst" >/dev/fb0
            else
              head -c $((''${size#*,} * stride)) /dev/zero >/dev/fb0
            fi
          '';
        };

        # Runs as the user: nothing privileged reads a file they control.
        login-theme = {
          description = "Tell the login screen which theme is in use";
          wantedBy = [ "greetd.service" ];
          before = [ "greetd.service" ];
          # Started by the path unit below: quick theme switches must not hit the limit.
          unitConfig.StartLimitIntervalSec = 0;
          serviceConfig = {
            Type = "oneshot";
            User = user;
            RuntimeDirectory = "login-theme";
            RuntimeDirectoryPreserve = true;
          };
          script = ''
            state=${lib.escapeShellArg themeState}
            [ ! -r "$state" ] || install -m 0644 "$state" ${themeFile}
          '';
        };
      };
      paths = {
        login-theme = {
          description = "Follow theme switches for the login screen";
          wantedBy = [ "multi-user.target" ];
          pathConfig.PathChanged = themeState;
        };
        login-screen-console = {
          description = "Wait for the login screen to cover the console";
          wantedBy = [ "greetd.service" ];
          before = [ "greetd.service" ];
          pathConfig.PathChanged = shownFlag;
        };
      };
    };
  };
}
