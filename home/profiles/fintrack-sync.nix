# Sync fintrack's bank transactions twice a day. fintrack is a uv project in
# ~/finance-tracking, outside this repo: it keeps its code, its secrets
# (~/.config/fintrack) and its ledger (~/.local/share/fintrack), and this unit
# only runs it. Its contrib/systemd units are the reference.
#
# 07:00 and 19:00 keep to mBank's ~4 unattended calls a day at 2 per sync, so
# there is no jitter and no retry: a catch-up after the laptop was off runs
# once, when the user manager starts (`Persistent`), and the gate skips it when
# a sync imported something in the last 6 hours (a 06:30 catch-up before the
# 07:00 slot), going by the file fintrack keeps for that. fintrack exits 1
# when a session expired, a fetch failed or a bank was unreachable twice in a row
# (once is 75, which counts as success), and that alerts through
# user-failure-notify.nix. It also logs "consent ends in N days" to the
# journal: journalctl --user -u fintrack-sync
#
# fintrack uploads the overview itself but only prints a failed upload and exits
# 0, so it is silent. fintrack-publish.service repeats the upload after each
# sync that imported something (`fintrack publish` exits non-zero) and alerts when it still
# fails after four tries over 30 minutes. The retries matter after a boot: the
# catch-up sync runs before the passphrase-protected SSH key is in the agent.
# They spend no bank calls.
#
# `sync --html` also refreshes the ECB rates and rebuilds
# ~/.local/share/fintrack/overview.html after a good sync; a failed sync or
# rebuild exits non-zero and takes the same alert.
#
# A second timer checks the bank consents once a day (09:00). `eb sessions
# --warn-days 14` only looks sessions up, so it spends none of the call budget
# and needs no gate; it exits 1 when a session is not AUTHORIZED or ends within
# 14 days. A run while offline fails too, so it is tried four times over 30
# minutes before it alerts: a catch-up at boot can run before the network is up,
# and on 2026-12-25 that reported valid consents as ending.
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
    runtimeInputs = [
      pkgs.coreutils
      pkgs.systemd
    ];
    text = builtins.readFile ../files/scripts/fintrack-sync-gate.sh;
  };
in
{
  imports = [ ./user-failure-notify.nix ];

  # Instance drop-in: the generic "unit failed" alert would not say what to do.
  xdg.configFile."systemd/user/notify-failure@fintrack-consent.service.d/message.conf".text = ''
    [Service]
    Environment="NOTIFY_TITLE=fintrack: bank consent check failed"
    Environment="NOTIFY_DETAIL=A bank session is expired or ends within 14 days, or the check stayed offline for 30 minutes. If the journal shows a session ending, re-link with `fintrack eb`."
  '';

  xdg.configFile."systemd/user/notify-failure@fintrack-publish.service.d/message.conf".text = ''
    [Service]
    Environment="NOTIFY_TITLE=fintrack: overview upload failed"
    Environment="NOTIFY_DETAIL=homeserver-gcp has an old overview. If the SSH key is locked, run `ssh-add`, then `fintrack publish`."
  '';

  systemd.user = {
    services = {
      fintrack-publish = {
        Unit = {
          Description = "fintrack: upload the overview page";
          OnFailure = config.fleet.failureNotify.onFailure;
          StartLimitIntervalSec = "1h";
          StartLimitBurst = 4;
        };
        Service = {
          Type = "oneshot";
          WorkingDirectory = "%h/finance-tracking";
          ExecStart = "${lib.getExe pkgs.uv} run --frozen fintrack publish";
          TimeoutStartSec = "5min";
          Restart = "on-failure";
          RestartSec = "10min";
          # Stay out of `failed` between tries, so OnFailure= fires once, at the end.
          RestartMode = "direct";
          Nice = 10;
        };
      };

      fintrack-sync = {
        Unit = {
          Description = "fintrack: import recent bank transactions";
          OnFailure = config.fleet.failureNotify.onFailure;
        };
        Service = {
          Type = "oneshot";
          WorkingDirectory = "%h/finance-tracking";
          Environment = [ "MIN_GAP_HOURS=6" ];
          RuntimeDirectory = "fintrack-sync"; # when this run started, for the gate
          # A catch-up run just before a scheduled slot would spend the bank's
          # daily calls twice; the gate skips it (exit 1 skips, never fails).
          ExecCondition = "${lib.getExe gate} check";
          # Only after a sync that imported something: not one the gate skipped,
          # nor an offline one, whose upload could only fail.
          ExecStartPost = "${lib.getExe gate} publish";
          # --frozen: a sync never rewrites the project's lockfile.
          ExecStart = "${lib.getExe pkgs.uv} run --frozen fintrack sync --html";
          # 75: a bank was unreachable once, or the laptop was offline. The next run
          # catches up; fintrack exits 1 if the same bank fails again.
          SuccessExitStatus = 75;
          TimeoutStartSec = "10min";
          Nice = 10;
        };
      };

      fintrack-consent = {
        Unit = {
          Description = "fintrack: check bank consents are valid for 14 more days";
          OnFailure = config.fleet.failureNotify.onFailure;
          StartLimitIntervalSec = "1h";
          StartLimitBurst = 4;
        };
        Service = {
          Type = "oneshot";
          WorkingDirectory = "%h/finance-tracking";
          ExecStart = "${lib.getExe pkgs.uv} run --frozen fintrack eb sessions --warn-days 14";
          TimeoutStartSec = "2min";
          Restart = "on-failure";
          RestartSec = "10min";
          # As for fintrack-publish: OnFailure= fires once, after the last try.
          RestartMode = "direct";
          Nice = 10;
        };
      };
    };

    timers.fintrack-consent = gen.systemd.userTimer { schedule = "*-*-* 09:00:00"; } // {
      Unit.Description = "fintrack: check bank consents daily";
    };

    timers.fintrack-sync = gen.systemd.userTimer { schedule = "*-*-* 07,19:00:00"; } // {
      Unit.Description = "fintrack: import bank transactions twice a day";
    };
  };
}
