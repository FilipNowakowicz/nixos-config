# Keeps the monthly scrub timer (services.btrfs.autoScrub) alive across sleep.
#
# Before Linux 6.19 nixpkgs makes the scrub conflict with sleep.target. A timer
# that comes due while the machine sleeps fires during resume, when starting the
# scrub would cancel the sleep job still in flight. systemd refuses, the timer
# fails and nothing schedules another scrub (2026-12-01). So the timer starts a
# helper without that conflict, ordered after the sleep targets, and the helper
# starts the scrub.
{ config, ... }:
{
  systemd = {
    services."btrfs-scrub-start@" = {
      description = "Start the btrfs scrub on %f once any sleep has ended";
      after = [
        "suspend.target"
        "hibernate.target"
        "hybrid-sleep.target"
        "suspend-then-hibernate.target"
      ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${config.systemd.package}/bin/systemctl start --no-block btrfs-scrub@%i.service";
      };
    };
    timers."btrfs-scrub@".timerConfig.Unit = "btrfs-scrub-start@%i.service";
  };
}
