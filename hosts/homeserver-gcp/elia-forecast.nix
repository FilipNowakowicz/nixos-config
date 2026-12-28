# Elia's near-real-time solar forecast for Belgium, captured every hour because
# Elia overwrites it in place and no archive keeps the old versions
# (elia-forecast/capture.py). Captures are never changed or deleted.
#
# The data is public. The primary user is in the service's group only so that
# raw/ can be copied over SSH without sudo.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.profiles.homeserverEliaForecast;
  gen = import ../../lib/generators.nix { inherit lib; };
  inherit (config.lib.profiles.observability) mkPromScript;
  metric = "elia_forecast_last_capture_timestamp_seconds";
  name = "elia-forecast";
  stateDir = "/var/lib/${name}";
in
{
  options.profiles.homeserverEliaForecast.enable = lib.mkEnableOption "the hourly capture of Elia's solar forecast";

  config = lib.mkIf cfg.enable {
    users = {
      users = {
        ${name} = {
          isSystemUser = true;
          group = name;
        };
        ${config.profiles.primaryUser}.extraGroups = [ name ];
      };
      groups.${name} = { };
    };

    systemd = {
      # Not StateDirectory: the backup needs raw/ to exist before the first run.
      # last-good starts at its creation time, so the alert also covers a
      # capture that never succeeds.
      tmpfiles.rules = [
        "d ${stateDir} 0750 ${name} ${name} -"
        "d ${stateDir}/raw 0750 ${name} ${name} -"
        "f ${stateDir}/last-good 0640 ${name} ${name} -"
      ];

      services.${name} = {
        description = "Capture Elia's solar forecast";
        after = [ "network-online.target" ];
        wants = [ "network-online.target" ];
        serviceConfig = {
          Type = "oneshot";
          User = name;
          Group = name;
          UMask = "0027";
          ExecStart = "${lib.getExe pkgs.python3} ${./elia-forecast/capture.py} ${stateDir}";
          # As root, which owns the metrics directory. It runs after an outage
          # too and then repeats the old time, so EliaForecastStale sees the gap.
          ExecStartPost = "+${
            mkPromScript {
              name = "elia_forecast.prom";
              lines = [
                "# HELP ${metric} Unix timestamp of the last good capture of Elia's solar forecast"
                "# TYPE ${metric} gauge"
                "${metric} $(${pkgs.coreutils}/bin/stat -c %Y ${stateDir}/last-good)"
              ];
            }
          }";
          TimeoutStartSec = "30min";
        };
      };

      # Between two of Elia's five-minute reloads (see capture.py), hence the
      # short jitter. Not persistent: a late catch-up run cannot recover a
      # missed hour.
      timers.${name} = gen.systemd.timer {
        schedule = "*:12:00 UTC";
        jitter = "1min";
        persistent = false;
      };
    };

    services.hardened.${name}.extraConfig.ReadWritePaths = [ stateDir ];
  };
}
