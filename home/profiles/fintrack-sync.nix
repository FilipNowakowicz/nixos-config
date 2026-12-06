# Sync fintrack's bank transactions twice a day. fintrack is a uv project in
# ~/finance-tracking, outside this repo: it keeps its code, its secrets
# (~/.config/fintrack) and its ledger (~/.local/share/fintrack), and this unit
# only runs it. Its contrib/systemd units are the reference.
#
# 07:00 and 19:00 keep to mBank's ~4 unattended calls a day at 2 per sync, so
# there is no jitter and no retry: a catch-up after the laptop was off runs
# once, when the user manager starts (`Persistent`). fintrack exits non-zero
# when a session expired or a fetch failed, and that alerts through
# user-failure-notify.nix. It also logs "consent ends in N days" to the
# journal: journalctl --user -u fintrack-sync
#
# No ordering on network-online.target: a user unit cannot order against the
# system manager, so a run while offline fails visibly instead.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  gen = import ../../lib/generators.nix { inherit lib; };
in
{
  imports = [ ./user-failure-notify.nix ];

  systemd.user = {
    services.fintrack-sync = {
      Unit = {
        Description = "fintrack: import recent bank transactions";
        OnFailure = config.fleet.failureNotify.onFailure;
      };
      Service = {
        Type = "oneshot";
        WorkingDirectory = "%h/finance-tracking";
        # --frozen: a sync never rewrites the project's lockfile.
        ExecStart = "${lib.getExe pkgs.uv} run --frozen fintrack sync";
        TimeoutStartSec = "10min";
        Nice = 10;
      };
    };

    timers.fintrack-sync = gen.systemd.userTimer { schedule = "*-*-* 07,19:00:00"; } // {
      Unit.Description = "fintrack: import bank transactions twice a day";
    };
  };
}
