# Remind of subscriptions renewing soon: after a fintrack sync
# (fintrack-sync.nix), post `fintrack subscriptions --due 3 --redact` to ntfy
# at low priority, once a day and only when something is due.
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
        Nice = 10;
      };
    };
  };
}
