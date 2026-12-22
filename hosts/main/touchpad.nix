# Revive the touchpad after the lid opens.
#
# The Yoga 9's EC switches the I2C touchpad off when the lid closes and on
# again when it opens (it reports each change as an unknown atkbd scancode:
# 0xf3 off, 0xf6 on). Two things then went wrong:
#
# - The EC's own "on" sometimes does not take after a close without a suspend
#   (Keep awake), and the touchpad raises no interrupts (2026-12-02). So on each
#   lid open, touchpad-lid-revive.sh cycles the EC switch once more.
# - With its own "off" the EC often sends the touchpad key as well, and never
#   with its "on". quiet-shell counted presses, so such a close or open left
#   the touchpad disabled in Hyprland until the key was pressed: interrupts,
#   but no pointer. All 12 of the shell's toggles from 2026-12-21 to 12-22 came
#   with an EC "off" that this service had not caused, and exactly the 5 opens
#   that found the shell at "off" needed the key. The shell now reads the EC
#   switch instead (packages/quiet-shell/shell/scripts/touchpad.sh). Rebinding
#   i2c_hid_acpi here (#772) did not help, because Hyprland applies its disable
#   to the new device too.
#
# It acts only after a close. logind repeats LidClosed=false whenever an input
# device with buttons appears (Bluetooth earbuds, a keyboard), and over half
# the cycles up to 2026-12-21 had no lid open, cutting a touchpad in use.
#
# ideapad_laptop only exposes the EC switch with touchpad_ctrl_via_ec, which is
# opt-in because it misbehaves on some Ideapads; it works on this one.
#
# Each open logs when the EC's "on" came, when the cycle was done, how long the
# touchpad then took to raise its first interrupt, and how many keyboard
# interrupts came meanwhile (many means you were using the laptop and the
# touchpad was dead, not idle). Interrupts alone do not prove the pointer works:
# compare with the shell's "touchpad key" lines. Read it with
# journalctl -u touchpad-lid-revive.
{ lib, pkgs, ... }:
{
  boot.kernelParams = [ "ideapad_laptop.touchpad_ctrl_via_ec=1" ];

  systemd.services.touchpad-lid-revive = {
    description = "Cycle the touchpad's EC switch when the lid opens";
    wantedBy = [ "multi-user.target" ];
    after = [ "systemd-logind.service" ];
    serviceConfig = {
      ExecStart = lib.getExe (import ./touchpad-lid-revive.nix { inherit pkgs; });
      Restart = "always";
      RestartSec = 5;
    };
  };

  # Writes one sysfs file, reads /proc/interrupts and listens on the system
  # bus; nothing else.
  services.hardened.touchpad-lid-revive = {
    relaxBase = [
      "ProtectKernelTunables"
      "ProcSubset"
    ];
    extraConfig.RestrictAddressFamilies = [ "AF_UNIX" ];
  };
}
