# Revive the touchpad after the lid opens.
#
# The Yoga 9's EC switches the I2C touchpad off when the lid closes and on
# again when it opens (it reports each change as an unknown atkbd scancode:
# 0xf3 off, 0xf6 on). After a long close without suspend (Keep awake), that
# first "on" sometimes does not take: the touchpad raises no interrupts at all,
# and neither Hyprland's device toggle nor rebinding i2c_hid_acpi can reach it.
# Another off/on cycle of the EC switch, which is what the touchpad key does,
# brings it back. So run that cycle on every lid open.
#
# ideapad_laptop only exposes the EC switch with touchpad_ctrl_via_ec, which is
# opt-in because it misbehaves on some Ideapads; it works on this one.
#
# The cycle is not the whole story: on 2026-12-04 the touchpad stayed silent
# for minutes after it and then came back with no EC event at all. So after
# each lid open the service also logs how long the touchpad takes to raise its
# first interrupt, and how many keyboard interrupts came meanwhile (many means
# you were using the laptop and the touchpad was dead, not idle). Read it with
# journalctl -u touchpad-lid-revive.
{ lib, pkgs, ... }:
let
  attr = "/sys/bus/platform/devices/VPC2004:00/touchpad";
  revive = pkgs.writeShellApplication {
    name = "touchpad-lid-revive";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gawk
      pkgs.glib
    ];
    text = ''
      # Interrupts so far on the IRQ line named $1, summed over all CPUs.
      irqs() {
        awk -v name="$1" '$NF == name { s = 0; for (i = 2; i <= NF; i++) if ($i ~ /^[0-9]+$/) s += $i; print s }' /proc/interrupts
      }

      # Wait up to 10 minutes for the touchpad's first interrupt and log the delay.
      watch_recovery() {
        local start=$SECONDS pad kbd now
        pad=$(irqs MSFT0001:00)
        kbd=$(irqs i8042)
        while ((SECONDS - start < 600)); do
          sleep 1
          now=$(irqs MSFT0001:00)
          if [ "$now" != "$pad" ]; then
            echo "touchpad: first interrupt $((SECONDS - start))s after the cycle ($((now - pad)) in that second; keyboard interrupts meanwhile: $(($(irqs i8042) - kbd)))"
            return
          fi
        done
        echo "touchpad: no interrupt for 10 min after the cycle (keyboard interrupts meanwhile: $(($(irqs i8042) - kbd)))"
      }

      watcher=""
      gdbus monitor --system --dest org.freedesktop.login1 --object-path /org/freedesktop/login1 |
        while read -r line; do
          case $line in
            *"'LidClosed': <false>"*)
              # Let the EC's own "on" land first, then cycle it.
              sleep 2
              if [ -w ${attr} ]; then
                echo 0 >${attr}
                sleep 1
                echo 1 >${attr}
                echo "lid opened: cycled the touchpad"
                # A newer lid open replaces the previous watch.
                if [ -n "$watcher" ]; then kill "$watcher" 2>/dev/null || true; fi
                watch_recovery &
                watcher=$!
              else
                echo "lid opened: ${attr} missing, is touchpad_ctrl_via_ec set?" >&2
              fi
              ;;
          esac
        done
    '';
  };
in
{
  boot.kernelParams = [ "ideapad_laptop.touchpad_ctrl_via_ec=1" ];

  systemd.services.touchpad-lid-revive = {
    description = "Cycle the touchpad's EC switch when the lid opens";
    wantedBy = [ "multi-user.target" ];
    after = [ "systemd-logind.service" ];
    serviceConfig = {
      ExecStart = lib.getExe revive;
      Restart = "always";
      RestartSec = 5;
    };
  };

  # Writes one sysfs attribute, reads /proc/interrupts and listens on the
  # system bus; nothing else.
  services.hardened.touchpad-lid-revive = {
    relaxBase = [
      "ProtectKernelTunables"
      "ProcSubset"
    ];
    extraConfig.RestrictAddressFamilies = [ "AF_UNIX" ];
  };
}
