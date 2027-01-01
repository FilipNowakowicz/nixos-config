# Remind of subscriptions renewing soon: after a fintrack sync
# (fintrack-sync.nix), post `fintrack subscriptions --due 3 --redact` to ntfy
# at low priority, once a day and only when something is due.
#
# An offline sync counts as success (exit 75), so after a boot this can run
# before the tailnet is up. As for fintrack-consent, it is tried four times over
# 30 minutes before it alerts: on 2027-01-01 the post failed 20 seconds after
# boot, and the tailnet came up a minute later.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  ntfy = import ../../lib/ntfy.nix { };

  renewals = pkgs.writeShellApplication {
    name = "fintrack-renewals";
    runtimeInputs = with pkgs; [
      coreutils
      curl
      uv
    ];
    text = builtins.readFile ../files/scripts/fintrack-renewals.sh;
  };
in
{
  # The access token comes from ntfy-notifications.nix.
  imports = [
    ./ntfy-notifications.nix
    ./user-failure-notify.nix
  ];

  systemd.user.services = {
    fintrack-sync.Unit.OnSuccess = [ "fintrack-renewals.service" ];

    fintrack-renewals = {
      Unit = {
        Description = "fintrack: notify about subscriptions renewing soon";
        After = [ "sops-nix.service" ];
        Wants = [ "sops-nix.service" ];
        OnFailure = config.fleet.failureNotify.onFailure;
        StartLimitIntervalSec = "1h";
        StartLimitBurst = 4;
      };
      Service = {
        Type = "oneshot";
        WorkingDirectory = "%h/finance-tracking";
        Environment = [
          "NOTIFY_URL=${ntfy.topicUrl}"
          "NOTIFY_TOKEN_FILE=${config.sops.secrets.ntfy-token.path}"
          "NOTIFY_TAGS=${ntfy.tags "jobs"}"
        ];
        ExecStart = lib.getExe renewals;
        TimeoutStartSec = "2min";
        Restart = "on-failure";
        RestartSec = "10min";
        # Stay out of `failed` between tries, so OnFailure= fires once, at the end.
        RestartMode = "direct";
        Nice = 10;
      };
    };
  };
}
