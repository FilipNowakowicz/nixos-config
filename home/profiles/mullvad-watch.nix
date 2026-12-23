# Warn before the Mullvad account expires, explain a blocked internet once it
# has, and remind while the VPN or its kill switch is off
# (home/files/scripts/mullvad-watch.sh). An expired account with lockdown on cut
# main off for three hours without a word on 2026-12-23 (fleet-incidents #14).
{ lib, pkgs, ... }:
let
  watch = pkgs.writeShellApplication {
    name = "mullvad-watch";
    runtimeInputs = with pkgs; [
      coreutils
      gnugrep
      gnused
      jq
      libnotify
      systemd
    ];
    # mullvad comes from the system, so the CLI matches the running daemon.
    text = ''
      PATH=$PATH:/run/current-system/sw/bin
    ''
    + builtins.readFile ../files/scripts/mullvad-watch.sh;
  };
in
{
  systemd.user = {
    services = {
      mullvad-watch = {
        Unit.Description = "Check Mullvad's paid time, tunnel and kill switch";
        Service = {
          Type = "oneshot";
          ExecStart = "${lib.getExe watch} check";
          TimeoutStartSec = "1min";
        };
      };

      # Its own unit: it waits for a click, which can take days.
      mullvad-offer = {
        Unit = {
          Description = "Offer to go without the VPN after Mullvad expired";
          PartOf = [ "graphical-session.target" ];
        };
        Service = {
          Type = "exec";
          ExecStart = "${lib.getExe watch} offer";
        };
      };
    };

    # Tied to the desktop session, which shows the notifications.
    timers.mullvad-watch = {
      Unit = {
        Description = "Check Mullvad every 10 minutes";
        PartOf = [ "graphical-session.target" ];
      };
      Timer = {
        OnActiveSec = "1min";
        OnUnitActiveSec = "10min";
      };
      Install.WantedBy = [ "graphical-session.target" ];
    };
  };
}
