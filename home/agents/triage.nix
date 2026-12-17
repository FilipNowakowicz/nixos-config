# Fleet triage (#742): unattended investigation of alerts and anomalies.
#
# - Alerts and unit failures: every ntfy message that qualifies for the
#   Investigate button (fleet-investigate `offer`) is queued in
#   ~/.local/state/fleet-triage/queue/pending by the ntfy subscriber, which
#   also drains the server's week of cache after a suspend; resolved alerts
#   cancel what is still queued. A path unit starts the runner.
# - A daily sweep queues one run that reads the last 24 hours of logs across
#   the fleet for problems nobody wrote an alert for.
#
# Each run is `claude -p` in a bubblewrap sandbox with an empty root: the Nix
# store read-only, a throwaway clone of origin/main, evidence the runner
# exported, the read-only query credential and the Claude setup-token, nothing
# else of the user's. The trusted runner files or updates one incident issue
# per fingerprint in a private repo (level 0) and, for an alert with a small
# evidenced fix, re-checks the patch and opens a draft PR with `skip-builder`
# (level 1). It never merges, deploys or restarts anything. See
# docs/fleet-triage.md; `fleet-triage status|pause|resume`.
{
  config,
  hostRegistry,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.fleet.triage;
  ntfy = import ../../lib/ntfy.nix { inherit hostRegistry; };
  home = config.home.homeDirectory;
  inherit (config.sops) secrets;

  # The scripts and prompts are copied into the store, so a run uses what was
  # deployed, not whatever branch ~/nix has checked out. The learning loop's
  # scripts come along for headless.sh.
  src = lib.fileset.toSource {
    root = ../..;
    fileset = lib.fileset.unions [
      ../../agents/learning/scripts
      ../files/fleet-triage
    ];
  };

  # The only way the sandboxed agent reaches Loki and Prometheus: validated,
  # bounded, GET-only queries (query.sh).
  query = pkgs.writeShellApplication {
    name = "fleet-triage-query";
    runtimeInputs = with pkgs; [
      coreutils
      curl
      gnused
    ];
    text = ''exec bash ${src}/home/files/fleet-triage/query.sh "$@"'';
  };

  # Everything on the agent's PATH inside the sandbox (claude is added there).
  agentPath = lib.makeBinPath (
    [ query ]
    ++ (with pkgs; [
      bashInteractive
      coreutils
      deadnix
      diffutils
      file
      findutils
      gawk
      git
      gnugrep
      gnused
      gnutar
      gzip
      jq
      less
      nix
      nixfmt
      procps
      ripgrep
      shellcheck
      statix
      util-linux
      which
    ])
  );

  queryPwFile = lib.optionalString (cfg.sopsFile != null) secrets.fleet-triage-query-password.path;
  claudeTokenFile = lib.optionalString (
    secrets ? agent-learning-claude-token
  ) secrets.agent-learning-claude-token.path;

  # Defaults for the units and for `fleet-triage` by hand alike.
  environment = {
    FLEET_TRIAGE_REPO = "${home}/nix";
    FLEET_TRIAGE_INCIDENT_REPO = cfg.incidentRepo;
    FLEET_TRIAGE_FIX_REPO = cfg.fixRepo;
    FLEET_TRIAGE_AGENT_PATH = agentPath;
    FLEET_TRIAGE_MODEL = cfg.model;
    FLEET_TRIAGE_FIXES = if cfg.fixes then "1" else "0";
    FLEET_TRIAGE_MAX_RUNS = toString cfg.maxRunsPerDay;
    FLEET_TRIAGE_MAX_SPEND_USD = toString cfg.maxSpendPerDayUsd;
    FLEET_TRIAGE_RUN_BUDGET_USD = toString cfg.runBudgetUsd;
    FLEET_TRIAGE_DEDUP_DAYS = toString cfg.dedupDays;
    FLEET_TRIAGE_QUERY_URL = "https://${hostRegistry.homeserver-gcp.tailnetFQDN}/obs/query";
    FLEET_TRIAGE_QUERY_USER = "triage";
    FLEET_TRIAGE_QUERY_PASSWORD_FILE = queryPwFile;
    # Values that are never published, wherever they turn up.
    FLEET_TRIAGE_REDACT_FILES = lib.concatStringsSep ":" (
      lib.filter (f: f != "") [
        queryPwFile
        claudeTokenFile
        secrets.ntfy-token.path
      ]
    );
    AGENT_CLAUDE_TOKEN_FILE = claudeTokenFile;
    AGENT_NTFY_URL = ntfy.topicUrl;
    AGENT_NTFY_TOKEN_FILE = secrets.ntfy-token.path;
    # The triage tag keeps its own messages from queueing triage.
    AGENT_NTFY_TAGS = "${ntfy.tags "agents"},triage";
  };

  cli = pkgs.writeShellApplication {
    name = "fleet-triage";
    # claude (whose npx package the sandbox mounts) comes from the user
    # profile on PATH.
    runtimeInputs = with pkgs; [
      bubblewrap
      coreutils
      curl
      findutils
      gawk
      gh
      git
      gnugrep
      gnused
      jq
      perl
      systemd
      util-linux
    ];
    text = ''
      ${lib.concatStrings (
        lib.mapAttrsToList (name: value: ''
          : "''${${name}:=${value}}"
          export ${name}
        '') environment
      )}
      exec bash ${src}/home/files/fleet-triage/triage.sh "$@"
    '';
  };
  exe = lib.getExe cli;

  queue = "${config.xdg.stateHome}/fleet-triage/queue/pending";
in
{
  # The ntfy token and the Investigate filter come from here.
  imports = [ ../profiles/ntfy-notifications.nix ];

  options.fleet.triage = {
    enable = lib.mkEnableOption "unattended triage of fleet alerts and a daily log sweep";
    model = lib.mkOption {
      type = lib.types.str;
      default = "opus";
      description = "Claude model each triage run uses.";
    };
    fixes = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Level 1: let an alert run open a PR with a small, evidenced fix (never
        merged or deployed by triage). Off, runs only file incidents.
      '';
    };
    maxRunsPerDay = lib.mkOption {
      type = lib.types.ints.positive;
      default = 6;
      description = "Triage runs (alerts and the sweep) per day; the rest wait in the queue.";
    };
    maxSpendPerDayUsd = lib.mkOption {
      type = lib.types.ints.positive;
      default = 10;
      description = "Stop starting runs once the day's runs have cost this much, as Claude reports it.";
    };
    runBudgetUsd = lib.mkOption {
      type = lib.types.ints.positive;
      default = 3;
      description = "Claude's --max-budget-usd for one run.";
    };
    dedupDays = lib.mkOption {
      type = lib.types.ints.positive;
      default = 7;
      description = "A fingerprint triaged this recently only counts as a recurrence on its issue.";
    };
    incidentRepo = lib.mkOption {
      type = lib.types.strMatching "[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+";
      default = "FilipNowakowicz/fleet-incidents";
      description = ''
        Private GitHub repo (owner/name) for incident issues, recurrence
        comments, evidence and quarantined lessons. Keep it private: incidents
        quote the fleet's logs.
      '';
    };
    fixRepo = lib.mkOption {
      type = lib.types.strMatching "[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+";
      default = "FilipNowakowicz/nixos-config";
      description = ''
        Repo fix PRs go to, as drafts labelled `skip-builder`. Their title and
        body carry only a short redacted summary and the incident link.
      '';
    };
    sweepSchedule = lib.mkOption {
      type = lib.types.str;
      default = "*-*-* 09:00";
      description = "systemd OnCalendar for the daily sweep.";
    };
    sopsFile = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = ''
        sops file holding `triage_query_password`, the read-only credential
        for homeserver-gcp's /obs/query/ paths (set it and the server's
        htpasswd with `bash scripts/rotate-secret.sh triage-query`). Without
        it, runs read only main's own logs.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    sops.secrets.fleet-triage-query-password = lib.mkIf (cfg.sopsFile != null) {
      inherit (cfg) sopsFile;
      key = "triage_query_password";
    };

    fleet.ntfy.onAlert = [ "${exe} enqueue alert" ];

    home.packages = [ cli ];

    systemd.user = {
      services = {
        fleet-triage = {
          Unit = {
            Description = "Triage queued fleet alerts and the daily sweep";
            After = [ "sops-nix.service" ];
            Wants = [ "sops-nix.service" ];
            # A run takes up to 45 minutes; a switch must not kill it (see
            # home/agents/learning.nix). The next trigger picks up the new unit.
            X-SwitchMethod = "keep-old";
            # The path unit starts it once per queued message.
            StartLimitIntervalSec = 0;
          };
          Service = {
            Type = "oneshot";
            ExecStart = "${exe} drain";
            TimeoutStartSec = "6h";
            Nice = 10;
            # No sudo, not even the NOPASSWD allowlist, for anything it runs
            # (bubblewrap sets no_new_privs inside the sandbox as well).
            NoNewPrivileges = true;
          };
        };
        fleet-triage-sweep = {
          Unit.Description = "Queue the daily fleet triage sweep";
          Service = {
            Type = "oneshot";
            ExecStart = "${exe} enqueue sweep";
          };
        };
      };
      paths.fleet-triage = {
        Unit.Description = "Start fleet triage when something is queued";
        Path = {
          PathChanged = queue;
          MakeDirectory = true;
        };
        Install.WantedBy = [ "paths.target" ];
      };
      timers = {
        # Items left by the daily caps or Claude's usage wait for this.
        fleet-triage = {
          Unit.Description = "Retry queued fleet triage hourly";
          Timer = {
            OnCalendar = "hourly";
            RandomizedDelaySec = "5m";
          };
          Install.WantedBy = [ "timers.target" ];
        };
        fleet-triage-sweep = {
          Unit.Description = "Daily fleet triage sweep";
          Timer = {
            OnCalendar = cfg.sweepSchedule;
            RandomizedDelaySec = "30m";
            Persistent = true;
          };
          Install.WantedBy = [ "timers.target" ];
        };
      };
    };
  };
}
