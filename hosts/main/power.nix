# Thermal and power-profile daemons, lid, idle and critical-battery suspend,
# and battery metrics.
_: {
  services = {
    # The battery, on top of the collectors every host gets; servers have none.
    prometheus.exporters.node.enabledCollectors = [ "powersupplyclass" ];

    thermald.enable = true;
    power-profiles-daemon.enable = true;

    # The lid is blocked while a Claude Code session works on AC
    # (home/profiles/agent-lid-guard.nix); logind rechecks a closed lid when
    # that lock goes, so it then suspends.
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
    # Keep awake only inhibits idle and the lid switch, so this still fires.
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
