# Tell the self-hosted ntfy server when a user unit fails. The NixOS
# `systemd-failure-notify` module covers system units only; a user job opts in
# with `Unit.OnFailure = config.fleet.failureNotify.onFailure`.
#
# The template runs in the user manager and needs neither a display nor the
# graphical session, so a timer that fires at the login prompt still reports.
# It posts with the same token and topic as ntfy-notifications.nix, which
# shows the message on the desktop. A failed post is retried until it goes out:
# jobs often fail because the laptop is offline (just booted or resumed), and
# the post fails with them. It never starts another notifier.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  ntfy = import ../../lib/ntfy.nix { };

  notify = pkgs.writeShellApplication {
    name = "user-failure-notify";
    runtimeInputs = with pkgs; [
      coreutils
      curl
    ];
    text = builtins.readFile ../files/scripts/user-failure-notify.sh;
  };
in
{
  # The access token comes from ntfy-notifications.nix.
  imports = [ ./ntfy-notifications.nix ];

  options.fleet.failureNotify.onFailure = lib.mkOption {
    type = with lib.types; listOf str;
    # %N, not %n: the instance is the unit name without ".service", which is
    # also the name a drop-in for one unit's message uses.
    default = [ "notify-failure@%N.service" ];
    readOnly = true;
    description = "Value for `Unit.OnFailure` on a user service that should alert when it fails.";
  };

  config.systemd.user.services."notify-failure@" = {
    Unit = {
      Description = "Notify that %i failed";
      After = [ "sops-nix.service" ];
      Wants = [ "sops-nix.service" ];
      # No limit on the retries below.
      StartLimitIntervalSec = 0;
    };
    Service = {
      Type = "oneshot";
      # After 1 minute at first, then less often, up to every 10 minutes.
      Restart = "on-failure";
      RestartSec = "1min";
      RestartSteps = 4;
      RestartMaxDelaySec = "10min";
      # Holds the time of the failure, for the message a retry sends.
      RuntimeDirectory = "notify-failure/%i";
      RuntimeDirectoryPreserve = "restart";
      Environment = [
        "NOTIFY_URL=${ntfy.topicUrl}"
        "NOTIFY_TOKEN_FILE=${config.sops.secrets.ntfy-token.path}"
        "NOTIFY_TAGS=${ntfy.tags "jobs"}"
      ];
      ExecStart = "${lib.getExe notify} %i";
    };
  };
}
