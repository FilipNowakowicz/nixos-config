{
  config,
  pkgs,
  hostMeta,
  ...
}:
let
  canaryDir = "/var/lib/restic-backup-canary";
  canaryFile = "${canaryDir}/homeserver-gcp.txt";
  canaryContent = "restic restore canary: homeserver-gcp";
  inherit (config.lib.profiles.observability) mkPromScript nodeExporterTextfileDir;
  # Not directly under /var/lib/grafana: Grafana keeps it in data/.
  grafanaDb = config.services.grafana.settings.database.path;
  checkGrafanaSnapshot = import ./grafana-snapshot-check.nix { inherit pkgs; };
  metric = (import ../../lib/backup-evidence.nix).metrics.restoreTest;
in
{
  # The registry flag is what makes BackupEvidenceMissing expect this stamp.
  assertions = [
    {
      assertion = hostMeta.backup.restoreTest or false;
      message = "homeserver-gcp runs a restore canary: set backup.restoreTest = true in lib/hosts.nix";
    }
  ];

  systemd = {
    services = {
      # The backup itself, its metric and the weekly check come from
      # profiles/backup.nix.
      restic-check-b2 = {
        description = "Restic B2 repository integrity check";
        after = [ "network-online.target" ];
        wants = [ "network-online.target" ];
      };

      restic-restore-canary-b2 = {
        description = "Restic B2 restore canary";
        after = [ "network-online.target" ];
        wants = [ "network-online.target" ];
        environment.RESTIC_PASSWORD_FILE = config.sops.secrets.restic_password.path;
        serviceConfig = {
          Type = "oneshot";
          EnvironmentFile = config.sops.secrets.b2_credentials.path;
          ExecStart = pkgs.writeShellScript "restic-restore-canary" ''
            set -eu

            canary_path=${canaryFile}
            # The unit's private /tmp: everything else is read-only here.
            workdir=$(${pkgs.coreutils}/bin/mktemp -d /tmp/restic-restore-canary.XXXXXX)
            trap '${pkgs.coreutils}/bin/rm -rf "$workdir"' EXIT

            ${pkgs.restic}/bin/restic \
              --repository-file=${config.sops.secrets.restic_repository.path} \
              --no-cache \
              dump --path ${canaryDir} latest "$canary_path" > "$workdir/canary.txt"
            ${pkgs.gnugrep}/bin/grep -qx '${canaryContent}' "$workdir/canary.txt"

            # The file canary above proves the repo is restorable, but not that a
            # database in it is intact. Restore the consistent Grafana snapshot
            # (grafana.db.backup, produced by backupPrepareCommand; the live
            # grafana.db is excluded) and check it, so a torn or corrupt backup
            # fails here instead of being discovered during a real restore.
            ${pkgs.restic}/bin/restic \
              --repository-file=${config.sops.secrets.restic_repository.path} \
              --no-cache \
              dump --path /var/lib/grafana latest /var/lib/grafana/grafana.db.backup \
              > "$workdir/grafana.db"
            ${checkGrafanaSnapshot} "$workdir/grafana.db"

            ${mkPromScript {
              name = "restic_restore_canary.prom";
              lines = [
                "# HELP ${metric} Unix timestamp of last successful restic restore canary"
                "# TYPE ${metric} gauge"
                "${metric} $(${pkgs.coreutils}/bin/date +%s)"
              ];
            }}
          '';
        };
      };
    };

    timers.restic-restore-canary-b2 = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "04:30";
        Persistent = true;
        RandomizedDelaySec = "30m";
      };
    };

    tmpfiles.rules = [
      "d ${canaryDir} 0755 root root -"
      "d /var/lib/restic-staging 0750 root root -"
    ];
  };

  # Reads the repository over the network and writes only its scratch copy
  # (private /tmp) and the freshness stamp.
  services.hardened.restic-restore-canary-b2.extraConfig.ReadWritePaths = [
    nodeExporterTextfileDir
  ];

  services.restic.backups.b2 = {
    paths = [
      "/var/lib/grafana"
      canaryDir
      "/var/lib/restic-staging/adguardhome"
      # Only raw/: the refresh token beside it stays out of B2. After a restore,
      # connect the account again.
      "/var/lib/spotify-poller/raw"
      "/var/lib/elia-forecast/raw"
    ];
    # Grafana keeps live SQLite state (grafana.db + WAL) in /var/lib/grafana/data.
    # Backing up the live file risks capturing a torn mid-write state, so emit a
    # consistent snapshot with sqlite3 .backup and exclude the live db/WAL files.
    #
    # The restic module runs this as a script of its own without `set -e`, so
    # without the line below only the last command's status counted: a failed
    # copy of AdGuard's state was backed up half-done and reported as a success.
    backupPrepareCommand = ''
      set -eu

      ${pkgs.coreutils}/bin/printf '%s\n' '${canaryContent}' > ${canaryFile}

      ${pkgs.coreutils}/bin/install -d -m 0750 /var/lib/restic-staging/adguardhome
      # 24: a file vanished while copying. AdGuard rewrites its files by
      # renaming a temporary one, so that is not a failed copy.
      rc=0
      ${pkgs.rsync}/bin/rsync -a --delete --no-owner --no-group /var/lib/AdGuardHome/ /var/lib/restic-staging/adguardhome/ || rc=$?
      [ "$rc" -eq 0 ] || [ "$rc" -eq 24 ] || exit "$rc"

      # sqlite3 would create a missing database and back up nothing, which is
      # what happened here until 2026-12 with a wrong path.
      [ -s ${grafanaDb} ] || { echo "no Grafana database at ${grafanaDb}" >&2; exit 1; }
      # Without a timeout a moment in which Grafana writes fails the whole backup.
      ${pkgs.sqlite}/bin/sqlite3 -cmd '.timeout 30000' ${grafanaDb} ".backup '/var/lib/grafana/grafana.db.backup'"
      ${checkGrafanaSnapshot} /var/lib/grafana/grafana.db.backup
    '';
    exclude = [
      grafanaDb
      "${grafanaDb}-wal"
      "${grafanaDb}-shm"
      # AdGuard's query log (90-day retention, tailnet-wide DNS traffic) is
      # 289M+ and growing — it's the main driver behind the B2 storage-cap
      # exhaustion that stopped backups on 2026-07-11. It's rewritten whole
      # on every backup run, so restic can't dedup it between snapshots, and
      # it isn't needed to restore AdGuard's actual state (filters, custom
      # rules, client policy) — see restore-adguard.md.
      "/var/lib/restic-staging/adguardhome/data/querylog.json"
    ];
  };
}
