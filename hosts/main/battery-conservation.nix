# Lenovo conservation mode: the firmware stops charging at a fixed level
# (~60-80%) so a laptop that lives on its charger does not sit at 100%. The
# battery held 77% of its design capacity after 866 cycles (2026-12-15).
#
# UPower owns the switch. On this kernel ideapad_laptop exposes conservation
# mode as BAT0's charge_types (Long_Life = on, Standard = off, the same EC bit
# as VPC2004:00/conservation_mode), and UPower 1.91 drives charge_types through
# its EnableChargeThreshold method. polkit lets the active session call it
# without a password (org.freedesktop.UPower.enable-charging-limit), so the
# toggle needs no sudo rule, udev permission change or extra daemon, and stays
# compatible with power-profiles-daemon (TLP would replace it).
#
# UPower remembers the choice in /var/lib/upower/charging-threshold-status and
# re-applies it when it starts. That directory is on the rolled-back root, so
# the tmpfiles rule writes "1" on every boot: conservation is on after each
# reboot, and `battery-conservation off` (charge to 100% before travel) lasts
# until the next reboot or `battery-conservation on`. `f` never overwrites, so
# a rebuild does not undo an "off".
#
# The EC is meant to hold the bit across suspend, but that was not tested here.
# After each resume a oneshot checks it and, if UPower says on but the
# firmware says Standard, logs that and turns it back on:
# journalctl -u battery-conservation-resume.
{ config, pkgs, ... }:
let
  stateFile = "/var/lib/upower/charging-threshold-status";
  chargeTypes = "/sys/class/power_supply/BAT0/charge_types";
  sleepTargets = [
    "suspend.target"
    "hibernate.target"
    "hybrid-sleep.target"
    "suspend-then-hibernate.target"
  ];

  battery-conservation = pkgs.writeShellApplication {
    name = "battery-conservation";
    runtimeInputs = [
      config.systemd.package
      pkgs.coreutils
    ];
    text = ''
      set_mode() {
        busctl call --system org.freedesktop.UPower \
          /org/freedesktop/UPower/devices/battery_BAT0 \
          org.freedesktop.UPower.Device EnableChargeThreshold b "$1"
      }

      case "''${1:-status}" in
        on) set_mode true ;;
        off) set_mode false ;;
        status) ;;
        *)
          echo "usage: battery-conservation on|off|status" >&2
          echo "  on:  stop charging at the firmware's limit (default after every boot)" >&2
          echo "  off: charge to 100% until the next reboot or 'on'" >&2
          exit 2
          ;;
      esac

      # The active type is the bracketed one: "[Standard] Long_Life".
      types=$(cat ${chargeTypes})
      case $types in
        *"[Long_Life]"*) mode=on ;;
        *) mode=off ;;
      esac
      echo "conservation mode: $mode ($types)"
      echo "battery: $(cat /sys/class/power_supply/BAT0/capacity)%, $(cat /sys/class/power_supply/BAT0/status)"
    '';
  };
in
{
  environment.systemPackages = [ battery-conservation ];

  # upower.service's StateDirectory= makes the directory only when it starts,
  # after tmpfiles has run at boot.
  systemd.tmpfiles.settings.battery-conservation = {
    "/var/lib/upower".d = {
      mode = "0755";
      user = "root";
      group = "root";
    };
    ${stateFile}.f = {
      mode = "0640";
      user = "root";
      group = "root";
      argument = "1";
    };
  };

  systemd.services.battery-conservation-resume = {
    description = "Re-apply battery conservation mode if the firmware dropped it in sleep";
    after = sleepTargets;
    wantedBy = sleepTargets;
    serviceConfig.Type = "oneshot";
    script = ''
      [ "$(cat ${stateFile} 2>/dev/null)" = 1 ] || exit 0
      [ -w ${chargeTypes} ] || exit 0
      types=$(cat ${chargeTypes})
      case $types in
        *"[Long_Life]"*) ;;
        *)
          echo "conservation mode was off after resume ($types); turning it back on"
          echo Long_Life >${chargeTypes}
          ;;
      esac
    '';
  };
}
