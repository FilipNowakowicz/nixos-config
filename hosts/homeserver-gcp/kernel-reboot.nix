{ pkgs, ... }:
# Reboot into a new kernel overnight.
#
# Deploys switch the running system but never reboot it, so a kernel update
# (security fixes included) only took effect whenever the VM happened to
# restart: on 2026-12-04 it was still running 6.18.60 while its configuration
# had been on 6.18.64 for days. Each night this compares the booted kernel,
# initrd and modules with the activated system's and reboots only when they
# differ, so a night without a kernel change costs nothing.
#
# The reboot takes about a minute, during which tailnet DNS (AdGuard Home) and
# the dashboards are down; 03:30 sits clear of the backup (around midnight) and
# the restore canary (04:30).
let
  rebootIfKernelChanged = pkgs.writeShellScript "reboot-if-kernel-changed" ''
    set -eu
    # Hold the switch lock from the first generation read through the reboot
    # request. A concurrent deploy or rollback could change the decision.
    # The first switch after boot normally creates this directory.
    ${pkgs.coreutils}/bin/mkdir -p -m 0755 /run/nixos
    exec 9>>/run/nixos/switch-to-configuration.lock
    if ! ${pkgs.util-linux}/bin/flock --nonblock 9; then
      echo "A deploy is switching the system; not rebooting tonight."
      exit 0
    fi

    changed=
    for part in kernel initrd kernel-modules; do
      booted=$(${pkgs.coreutils}/bin/readlink -f /run/booted-system/$part)
      current=$(${pkgs.coreutils}/bin/readlink -f /run/current-system/$part)
      if [ "$booted" != "$current" ]; then
        echo "$part: booted $booted, activated $current"
        changed=1
      fi
    done
    if [ -z "$changed" ]; then
      echo "Booted kernel matches the activated system; no reboot needed."
      exit 0
    fi

    echo "Rebooting into the new kernel."
    ${pkgs.systemd}/bin/systemctl reboot
  '';
in
{
  systemd = {
    services.reboot-if-kernel-changed = {
      description = "Reboot when the activated system has a different kernel";
      serviceConfig = {
        Type = "oneshot";
        ExecStart = rebootIfKernelChanged;
      };
    };

    timers.reboot-if-kernel-changed = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "03:30";
        # No catch-up: a missed night is retried the next one, and a fresh boot
        # already runs the activated kernel.
        Persistent = false;
      };
    };
  };
}
