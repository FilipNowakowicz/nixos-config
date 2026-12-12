# Log what the computer is doing, for looking at its use later: focused
# windows, presence (idle, locked, asleep, lid), power, Wi-Fi, VPN, Bluetooth,
# sound, brightness, the focused terminal and the busiest processes. JSON lines
# in ~/.local/state/activity/events-YYYY-MM.jsonl, never rotated; fintrack
# imports them into its archive. Event schema: docs/activity-log.md.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  activityLog = pkgs.writers.writePython3Bin "activity-log" {
    libraries = [ pkgs.python3Packages.dbus-next ];
    flakeIgnore = [ "E501" ];
  } (builtins.readFile ../files/scripts/activity-log.py);

  # The tools it samples, whatever the session's PATH holds. mullvad comes from
  # the system, so the CLI always matches the running daemon.
  wrapped = pkgs.symlinkJoin {
    name = "activity-log";
    paths = [ activityLog ];
    nativeBuildInputs = [ pkgs.makeWrapper ];
    postBuild = ''
      wrapProgram $out/bin/activity-log --prefix PATH : ${
        lib.makeBinPath [
          pkgs.kitty
          pkgs.networkmanager
          pkgs.wireplumber
        ]
      } --suffix PATH : /run/current-system/sw/bin
    '';
    meta.mainProgram = "activity-log";
  };
in
{
  home.packages = [ wrapped ];

  # Idle and back: hypridle sees input, the logger cannot. Two minutes, well
  # before the lock at five. ignore_inhibit: a playing video, a busy Claude
  # session or the shell's Keep awake holds an inhibit lock that skips every
  # other listener, but the log should still see that no one is at the keys.
  services.hypridle.settings.listener = [
    {
      timeout = 120;
      ignore_inhibit = true;
      on-timeout = "${lib.getExe wrapped} mark idle";
      on-resume = "${lib.getExe wrapped} mark active";
    }
  ];

  systemd.user = {
    services.activity-log = {
      Unit = {
        Description = "Log computer activity to ~/.local/state/activity";
        After = [ "graphical-session.target" ];
        PartOf = [ "graphical-session.target" ];
      };
      Service = {
        ExecStart = lib.getExe wrapped;
        Restart = "always";
        RestartSec = 5;
        Nice = 10;
      };
      Install.WantedBy = [ "graphical-session.target" ];
    };

    # Created before the first event; the restic backup lists the directory.
    tmpfiles.rules = [ "d ${config.xdg.stateHome}/activity 0700 - - -" ];
  };
}
