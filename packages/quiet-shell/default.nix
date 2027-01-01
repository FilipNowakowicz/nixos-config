{
  lib,
  bash,
  stdenvNoCC,
  makeWrapper,
  writers,
  quickshell,
  python3,
  bluez,
  coreutils,
  brightnessctl,
  cliphist,
  curl,
  fd,
  glib,
  grim,
  hyprlock,
  khal,
  mullvad-vpn,
  networkmanager,
  networkmanagerapplet,
  pipewire,
  power-profiles-daemon,
  procps,
  slurp,
  sox,
  systemd,
  tailscale,
  tesseract,
  tzdata,
  util-linux,
  wireplumber,
  wl-clipboard,
  wlsunset,
  xdg-user-dirs,
  xdg-utils,
  # Directories for commands the desktop provides. They come last on PATH, so the
  # session and test fakes still win.
  extraPath ? [ ],
}:

let
  # Text capture reads English and Polish; by default tesseract bundles every language.
  ocr = tesseract.override {
    enableLanguages = [
      "eng"
      "pol"
    ];
  };
  # status.py and Sys.qml call these by name, so the shell behaves the same however
  # it is launched. Tests put fakes first on PATH instead of a separate test mode.
  # No input method runs here, and Qt's text-input support is the likely reason the
  # letter typed right after Ctrl+Backspace in Spotlight went missing.
  textInput = [
    "zwp_text_input_manager_v1"
    "zwp_text_input_manager_v2"
    "zwp_text_input_manager_v3"
    "qt_text_input_method_manager_v1"
  ];
  runtime = [
    python3
    bluez
    brightnessctl
    cliphist
    curl
    fd
    glib
    grim
    hyprlock
    khal
    mullvad-vpn
    networkmanager
    networkmanagerapplet
    pipewire
    power-profiles-daemon
    procps
    slurp
    systemd
    tailscale
    ocr
    util-linux
    wireplumber
    wl-clipboard
    wlsunset
    xdg-user-dirs
    xdg-utils
  ];
in
stdenvNoCC.mkDerivation {
  pname = "quiet-shell";
  version = "0.1.0";
  src = ./shell;
  nativeBuildInputs = [
    makeWrapper
    sox
  ];
  dontBuild = true;

  installPhase = ''
    runHook preInstall
    mkdir -p $out/share/quiet-shell $out/bin
    cp -r . $out/share/quiet-shell
    # Towns for Spotlight's location search, from GeoNames (CC BY 4.0); see update-cities.py.
    gzip -d $out/share/quiet-shell/data/cities.tsv.gz
    bash scripts/make-chime.sh $out/share/quiet-shell/assets/chime.flac
    makeWrapper ${quickshell}/bin/qs $out/bin/quiet-shell \
      --add-flags "-p $out/share/quiet-shell" \
      --set QT_WAYLAND_DISABLED_INTERFACES ${lib.concatStringsSep "," textInput} \
      --set QUIET_ZONE_TAB ${tzdata}/share/zoneinfo/zone.tab \
      --set QUIET_COUNTRY_TAB ${tzdata}/share/zoneinfo/iso3166.tab \
      --set QUIET_TIMER_RING $out/bin/quiet-timer-ring \
      --suffix PATH : ${
        lib.concatStringsSep ":" (
          [
            (lib.makeBinPath runtime)
            "$out/bin"
          ]
          ++ extraPath
        )
      }
    makeWrapper ${python3}/bin/python3 $out/bin/quiet-buds \
      --add-flags "$out/share/quiet-shell/scripts/buds.py" \
      --suffix PATH : ${lib.makeBinPath [ bluez ]}
    # For `quiet-spotify connect`, which its owner runs once in a terminal.
    makeWrapper ${python3}/bin/python3 $out/bin/quiet-spotify \
      --add-flags "$out/share/quiet-shell/scripts/spotify.py"
    makeWrapper ${lib.getExe bash} $out/bin/quiet-timer-ring \
      --add-flags "$out/share/quiet-shell/scripts/timer-ring.sh" \
      --set PATH ${
        lib.makeBinPath [
          coreutils
          pipewire
        ]
      } \
      --set QUIET_ALARM_SOUND $out/share/quiet-shell/assets/chime.flac
    # Run by a user timer (home/desktop); it types into kitty like the agents card does.
    makeWrapper ${python3}/bin/python3 $out/bin/quiet-agent-resume \
      --add-flags "$out/share/quiet-shell/scripts/resume.py" \
      --suffix PATH : ${lib.concatStringsSep ":" ([ (lib.makeBinPath [ coreutils ]) ] ++ extraPath)}
    # Reaches the shell started from this package. When none is (the running shell
    # is a newer or older build, for example after only part of a switch landed),
    # it falls back to the quiet-shell service's own process, so hooks and
    # theme-switch keep reaching the desktop's shell.
    cat >$out/bin/quiet-shell-ipc <<EOF
    #!${lib.getExe bash}
    reply=\$(${quickshell}/bin/qs ipc -p $out/share/quiet-shell call shell "\$@" 2>&1)
    status=\$?
    case \$reply in
    "No running instances"* | "Could not open config"*)
      pid=\$(${systemd}/bin/systemctl --user show -p MainPID --value quiet-shell.service 2>/dev/null)
      [ "\''${pid:-0}" -gt 0 ] && exec ${quickshell}/bin/qs ipc --pid "\$pid" call shell "\$@"
      ;;
    esac
    [ -z "\$reply" ] || printf '%s\\n' "\$reply"
    exit \$status
    EOF
    chmod +x $out/bin/quiet-shell-ipc
    runHook postInstall
  '';

  # Tests run the helper scripts with the same tools the shell gives them.
  passthru = {
    inherit runtime;
    # The tray's registry, as its own package: inside the shell's, every shell
    # rebuild would restart it too, which is what it exists to avoid.
    trayWatcher = writers.writePython3Bin "quiet-tray-watcher" {
      libraries = [ python3.pkgs.dbus-next ];
      # dbus-next spells D-Bus types as string annotations ("as"), which flake8 reads as names.
      flakeIgnore = [
        "E501"
        "F821"
        "F722"
      ];
    } (builtins.readFile ./tray-watcher.py);
  };

  meta = {
    description = "Quiet, auto-hiding desktop shell for Hyprland";
    mainProgram = "quiet-shell";
    platforms = lib.platforms.linux;
  };
}
