# Revive the touchpad after the lid opens.
#
# The Yoga 9's EC switches the I2C touchpad off when the lid closes and on
# again when it opens (it reports each change as an unknown atkbd scancode:
# 0xf3 off, 0xf6 on). After a suspend the kernel's resume path sets the
# touchpad up again. When the lid closes without a suspend (Keep awake, a
# working Claude Code session on AC), nothing does, and the touchpad can stay
# unusable: no interrupts at all (2026-12-02, 2026-12-04), or interrupts but no
# working pointer until the touchpad key turns it off and on (2026-12-21).
#
# So on each lid open, touchpad-lid-revive.sh:
# - cycles the EC switch, because the EC's own "on" sometimes does not take;
# - then unbinds and binds i2c_hid_acpi, which powers up, resets and
#   configures the touchpad and gives libinput a new device. The cycle alone
#   (#667) cuts the power behind the driver's back and leaves that out. The
#   order matters: a rebind with the EC switch off reaches nothing.
#
# It acts only after a close. logind repeats LidClosed=false whenever an input
# device with buttons appears (Bluetooth earbuds, a keyboard), and over half
# the cycles up to 2026-12-21 had no lid open, cutting a touchpad in use.
#
# ideapad_laptop only exposes the EC switch with touchpad_ctrl_via_ec, which is
# opt-in because it misbehaves on some Ideapads; it works on this one.
#
# Each open also logs how long the touchpad takes to raise its first
# interrupt, and how many keyboard interrupts came meanwhile (many means you
# were using the laptop and the touchpad was dead, not idle). Interrupts alone
# do not prove the pointer works. Read it with
# journalctl -u touchpad-lid-revive.
{ lib, pkgs, ... }:
{
  boot.kernelParams = [ "ideapad_laptop.touchpad_ctrl_via_ec=1" ];

  systemd.services.touchpad-lid-revive = {
    description = "Set the touchpad up again when the lid opens";
    wantedBy = [ "multi-user.target" ];
    after = [ "systemd-logind.service" ];
    serviceConfig = {
      ExecStart = lib.getExe (import ./touchpad-lid-revive.nix { inherit pkgs; });
      Restart = "always";
      RestartSec = 5;
    };
  };

  # Writes three sysfs files, reads /proc/interrupts and listens on the
  # system bus; nothing else.
  services.hardened.touchpad-lid-revive = {
    relaxBase = [
      "ProtectKernelTunables"
      "ProcSubset"
    ];
    extraConfig.RestrictAddressFamilies = [ "AF_UNIX" ];
  };
}
