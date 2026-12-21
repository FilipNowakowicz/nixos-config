# Thermal and power-profile daemons, lid, idle and critical-battery suspend,
# and battery metrics.
{ lib, pkgs, ... }:
let
  lidBatterySuspend = import ./lid-battery-suspend.nix { inherit pkgs; };
in
{
  # On battery with the lid closed, suspend within a bounded time even when an
  # idle lock (a working Claude Code session, media) or a lost lid edge keeps
  # logind from it, and again if the machine wakes with the lid still shut.
  # An explicit lid block (Keep awake, a Sunshine stream) or an external
  # display keeps it up until the floor. On AC nothing changes. See
  # lid-battery-suspend.sh; journalctl -u lid-battery-suspend.
  systemd.services.lid-battery-suspend = {
    description = "Suspend main on battery with the lid closed";
    wantedBy = [ "multi-user.target" ];
    after = [ "systemd-logind.service" ];
    environment = {
      LID_BATTERY_GRACE = "120";
      # UPower's critical level: above its 5% action, so a suspend that wakes
      # again still leaves hours of sleep.
      LID_BATTERY_FLOOR = "10";
    };
    serviceConfig = {
      ExecStart = lib.getExe lidBatterySuspend;
      Restart = "always";
      RestartSec = 5;
    };
  };

  services = {
    # The battery, on top of the collectors every host gets; servers have none.
    prometheus.exporters.node.enabledCollectors = [ "powersupplyclass" ];

    thermald.enable = true;
    power-profiles-daemon.enable = true;

    # The lid is blocked while a Claude Code session works on AC
    # (home/agents/lid-guard.nix). When that lock goes on battery with the lid
    # already shut, lid-battery-suspend suspends it, as it does when an idle
    # lock keeps IdleAction from firing.
    logind.settings.Login = {
      HandleLidSwitch = "suspend";
      IdleAction = "suspend";
      IdleActionSec = "15min";
    };

    # Suspend at 5% so a flat battery doesn't cut power mid-session. Suspend
    # is "risky" to UPower because deep sleep still drains the battery, but
    # it buys an hour or more to plug in with the session intact, and running
    # flat while asleep is no worse than running flat while awake. Hibernate
    # was considered and dropped (#646): no disk swap, the initrd root
    # rollback would need ordering against resume, and frequent rebuilds
    # change the kernel under a saved image.
    # Keep awake only inhibits idle and the lid switch, so this still fires,
    # but only once per crossing: on 2026-12-19 its suspend woke again within
    # seconds and the battery ran flat with the lid shut. lid-battery-suspend
    # suspends again in that case.
    # The levels must descend (low > critical > action) or UPower falls back
    # to its defaults; quiet-shell's own banners (30/15/5%) are separate.
    upower = {
      enable = true;
      percentageLow = 15;
      percentageCritical = 10;
      percentageAction = 5;
      allowRiskyCriticalPowerAction = true;
      criticalPowerAction = "Suspend";
    };

    hardened = {
      # Root only to call logind's Suspend without polkit; it reads sysfs and
      # talks D-Bus.
      lid-battery-suspend.extraConfig.RestrictAddressFamilies = [ "AF_UNIX" ];

      # thermald: Intel thermal daemon running in --adaptive mode.
      # Needs /sys writes for thermal zones and perf_event_open for RAPL energy
      # readings; upstream NixOS unit ships with no SystemCallFilter so relaxing
      # the baseline filter would leave it completely unfiltered without this
      # explicit replacement.
      thermald = {
        relaxBase = [ "PrivateDevices" ];
        extraConfig = {
          SystemCallFilter = [
            "@system-service"
            "perf_event_open"
          ];
          ProtectProc = "invisible";
          ProcSubset = "pid";
          RestrictAddressFamilies = [ "AF_UNIX" ];
        };
      };

      # power-profiles-daemon: upstream unit ships its own tighter filter:
      #   @system-service ~@resources ~@privileged
      # Relax SystemCallFilter here so our baseline @system-service is not
      # appended after those denials (which would re-allow @resources /
      # @privileged). The upstream filter is intentionally preserved as-is.
      power-profiles-daemon = {
        relaxBase = [
          "PrivateDevices"
          "SystemCallFilter"
          "ProtectKernelTunables" # needs /sys writes for energy_perf_bias (performance profile)
        ];
        extraConfig = {
          ProtectProc = "invisible";
          ProcSubset = "pid";
          RestrictAddressFamilies = [ "AF_UNIX" ];
        };
      };
    };
  };
}
