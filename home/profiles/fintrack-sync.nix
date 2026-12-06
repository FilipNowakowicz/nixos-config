# Sync fintrack's bank transactions twice a day. fintrack is a uv project in
# ~/finance-tracking, outside this repo: it keeps its code, its secrets
# (~/.config/fintrack) and its ledger (~/.local/share/fintrack), and this unit
# only runs it. Its contrib/systemd units are the reference.
#
# 07:00 and 19:00 keep to mBank's ~4 unattended calls a day at 2 per sync, so
# there is no jitter and no retry: a catch-up after the laptop was off runs
# once, when the user manager starts (`Persistent`), and the gate skips it when
# a sync succeeded in the last 6 hours (a 06:30 catch-up before the 07:00 slot). fintrack exits non-zero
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

  gate = pkgs.writeShellApplication {
    name = "fintrack-sync-gate";
    runtimeInputs = [ pkgs.coreutils ];
    text = builtins.readFile ../files/scripts/fintrack-sync-gate.sh;
  };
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
        Environment = [ "MIN_GAP_HOURS=6" ];
        # A catch-up run just before a scheduled slot would spend the bank's
        # daily calls twice; the gate skips it (exit 1 skips, never fails).
        ExecCondition = "${lib.getExe gate} check";
        ExecStartPost = "${lib.getExe gate} done";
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
