# Spotify listening history: keeps the API's raw "recently played" responses,
# because Spotify only returns the last 50 plays.
#
# The laptop side is fintrack (FilipNowakowicz/finance-tracking). Over SSH as
# the primary user it installs token.json with sudo, and pulls raw/ with a plain
# rsync. That rsync is why the primary user is in the service's group: the group
# reads raw/, while the token stays readable by the service alone.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.profiles.homeserverSpotifyPoller;
  gen = import ../../lib/generators.nix { inherit lib; };
  ntfy = import ../../lib/ntfy.nix { };
  name = "spotify-poller";
  stateDir = "/var/lib/${name}";
in
{
  options.profiles.homeserverSpotifyPoller = {
    enable = lib.mkEnableOption "the Spotify recently played poller";

    ntfyTokenFile = lib.mkOption {
      type = lib.types.path;
      description = "Runtime file with an ntfy access token that may publish to the fleet topic.";
    };
  };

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
      # Not StateDirectory: the directory has to exist before the first run,
      # which waits for the token fintrack installs into it.
      tmpfiles.rules = [
        "d ${stateDir} 0750 ${name} ${name} -"
        "d ${stateDir}/raw 0750 ${name} ${name} -"
      ];

      services.${name} = {
        description = "Store Spotify's recently played tracks";
        after = [
          "network-online.target"
          "ntfy-sh.service"
        ];
        wants = [ "network-online.target" ];
        # Skipped, not failed, until an account is connected.
        unitConfig.ConditionPathExists = "${stateDir}/token.json";
        environment = {
          NTFY_URL = ntfy.localTopicUrl;
          NTFY_TAGS = ntfy.tags "homeserver";
        };
        serviceConfig = {
          Type = "oneshot";
          User = name;
          Group = name;
          UMask = "0027";
          LoadCredential = [ "ntfy_token:${toString cfg.ntfyTokenFile}" ];
          ExecStart = "${lib.getExe pkgs.python3} ${./spotify-poller/poll.py} ${stateDir}";
          TimeoutStartSec = "5min";
        };
      };

      timers.${name} = gen.systemd.timer { schedule = "*:0/30"; };
    };

    services.hardened.${name}.extraConfig.ReadWritePaths = [ stateDir ];
  };
}
