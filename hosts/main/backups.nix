{
  config,
  lib,
  pkgs,
  hostMeta,
  ...
}:
let
  user = config.profiles.primaryUser;
  inherit (config.users.users.${user}) home;

  # See restic-wait-repo.nix for why both units probe B2 before starting.
  waitForRepo =
    unit:
    import ./restic-wait-repo.nix { inherit pkgs; } {
      inherit unit;
      repositoryFile = config.sops.secrets.restic_repository.path;
    };

  # Back up a live SQLite database through SQLite's backup API, never by
  # copying the file. Runs as the user so no root-owned journal appears beside
  # it, writes mode 0600 into a 0700 directory, and swaps the copy in only once
  # integrity_check passes. A failure leaves the previous snapshot in place and
  # warns instead of failing the whole workstation backup.
  sqliteSnapshot =
    {
      name,
      db,
      dir,
    }:
    pkgs.writeShellScript "${name}-snapshot" ''
      db=${db}
      [ -e "$db" ] || exit 0
      if ! ${pkgs.util-linux}/bin/setpriv --reuid=${user} --regid=users --init-groups -- ${pkgs.writeShellScript "${name}-snapshot-user" ''
        set -eu
        umask 077
        sqlite=${pkgs.sqlite}/bin/sqlite3
        ${pkgs.coreutils}/bin/install -d -m 0700 ${dir}
        tmp=${dir}/${baseNameOf db}.tmp
        ${pkgs.coreutils}/bin/rm -f "$tmp"
        "$sqlite" -readonly ${db} ".backup '$tmp'"
        [ "$("$sqlite" -readonly "$tmp" 'PRAGMA integrity_check;')" = ok ]
        ${pkgs.coreutils}/bin/mv -f "$tmp" ${dir}/${baseNameOf db}
      ''}; then
        echo "${name}-snapshot: snapshot failed; backing up the previous one" >&2
      fi
    '';

  # anki-generator's docs/recovery.md forbids copying its live SQLite file.
  ankiLocal = "${home}/academic/anki-generator/local";
  ankiSnapshotDir = "${ankiLocal}/restic-snapshot";
  ankiSnapshot = sqliteSnapshot {
    name = "anki-generator";
    db = "${ankiLocal}/workspace/state.sqlite3";
    dir = ankiSnapshotDir;
  };

  # fintrack's ledger is written by a user timer (07:00 and 19:00), so the
  # backup must not read it live either. Its config, rules and bank sessions
  # are small files and are listed directly.
  fintrackData = "${home}/.local/share/fintrack";
  fintrackSnapshotDir = "${fintrackData}/restic-snapshot";
  fintrackSnapshot = sqliteSnapshot {
    name = "fintrack";
    db = "${fintrackData}/ledger.sqlite";
    dir = fintrackSnapshotDir;
  };

  # Browsing history that Firefox itself expires; written by the same timer.
  fintrackArchiveSnapshot = sqliteSnapshot {
    name = "fintrack-archive";
    db = "${fintrackData}/archive.sqlite";
    dir = fintrackSnapshotDir;
  };

  prepareBackup = pkgs.writeShellScript "restic-backups-local-prepare" ''
    ${ankiSnapshot}
    ${fintrackSnapshot}
    ${fintrackArchiveSnapshot}
  '';

  inherit (config.lib.profiles.observability) mkPromScript;
  inherit (config.profiles.observability.collectors.metrics) durableTextfileDir;
  restoreTestMetric = (import ../../lib/backup-evidence.nix).metrics.restoreTest;

  restoreCanary = import ./restic-restore-canary.nix { inherit pkgs; };
  restoreStamp = mkPromScript {
    name = "restic_restore_canary.prom";
    # Survives a reboot, like the backup and check stamps (profiles/backup.nix).
    dir = durableTextfileDir;
    lines = [
      "# HELP ${restoreTestMetric} Unix timestamp of last successful restic restore canary"
      "# TYPE ${restoreTestMetric} gauge"
      "${restoreTestMetric} $(${pkgs.coreutils}/bin/date +%s)"
    ];
  };
in
{
  # The registry flag is what makes BackupEvidenceMissing expect this stamp.
  assertions = [
    {
      assertion = hostMeta.backup.restoreTest or false;
      message = "main runs a restore canary: set backup.restoreTest = true in lib/hosts.nix";
    }
  ];

  # Hidden maintenance mount for the filesystem top-level. btrbk snapshots
  # subvolumes by their real top-level names (`@home`, `@persist`) rather than
  # via nested mount paths.
  fileSystems."/.btrfs-root" = {
    device = "/dev/disk/by-label/main-root";
    fsType = "btrfs";
    options = [
      "subvol=/"
      "noatime"
      "discard=async"
    ];
  };

  services = {
    btrbk.instances.local = {
      onCalendar = "daily";
      snapshotOnly = true;
      settings = {
        snapshot_preserve_min = "2d";
        snapshot_preserve = "14d";
        volume."/.btrfs-root" = {
          snapshot_dir = ".snapshots";
          subvolume = {
            "@home" = { };
            "@persist" = { };
          };
        };
      };
    };

    restic.backups.local = {
      paths = [
        "${home}/.ssh"
        "${home}/.gnupg"
        "${home}/nix"
        "${home}/.mozilla/firefox"
        "${home}/.config/mozilla/firefox"
        "${home}/.config/spotify"
        "${home}/.config/discord"
        "${home}/.config/gh"
        "${home}/.config/gcloud"
        "${home}/.local/share/Anki2"
        "${home}/.config/chromium"
        "${home}/.local/share/kwalletd"
        "${home}/.codex"
        "${home}/.claude"
        "${home}/.claude.json"
        "${home}/.local/share/quiet-shell/notes.md" # quick notes (SUPER+SHIFT+N)
        "${home}/.local/state/shell-log/commands.tsv" # home/profiles/shell-log.nix
        "${home}/.local/state/activity" # home/profiles/activity-log.nix
        "${home}/.config/sops"
        "/etc/machine-id"
        "/etc/ssh/ssh_host_ed25519_key"
        "/etc/ssh/ssh_host_ed25519_key.pub"
        "/etc/NetworkManager/system-connections"
        "/etc/mullvad-vpn"
        "/var/lib/tailscale"
        "/var/lib/bluetooth"
        "/var/lib/fprint"
        "/var/lib/tudor"
        "/var/lib/sbctl"
        "/var/lib/usbguard"
        # Project work that exists only on this laptop. Tracked code is on
        # GitHub and linked worktrees are temporary, so neither is listed.
        "${home}/trading/secrets" # gitignored credentials
        # Research outputs; the downloaded market data beside them is refetchable.
        "${home}/trading/data/s004"
        "${home}/trading/data/s004-effort"
        "${home}/trading/data/astra"
        # anki-generator's card database lives outside Git (its docs/recovery.md).
        # Its workspace minus the live database, which ankiSnapshot copies safely.
        "${ankiLocal}/workspace"
        "${ankiLocal}/paths.json"
        "${ankiLocal}/anki-courses.json"
        "${ankiSnapshotDir}"
        # The checked study profile is hand-written and steers every generation
        # run; past runs and reviews record why cards exist. The course library
        # and Canvas sync runs beside them are refetchable from Canvas.
        "${ankiLocal}/profile"
        "${ankiLocal}/generation"
        "${ankiLocal}/reviews"
        # fintrack (~/finance-tracking): hand-tuned category rules exist
        # nowhere else; the ledger is ~1000 rows. Bank sessions save two
        # sign-ins. The ledger and the browsing archive go in as
        # verified copies (fintrackSnapshot, fintrackArchiveSnapshot).
        # Not listed: raw/, rates/ and overview.html (refetchable or
        # regenerated) and enablebanking.pem (the API key; reissue it in the
        # Enable Banking dashboard). Everything is encrypted by restic before
        # it reaches B2.
        "${home}/.config/fintrack/categories.toml"
        "${home}/.config/fintrack/config.toml"
        "${fintrackData}/state/sessions.json"
        "${fintrackSnapshotDir}"
        # VM images are deliberately not backed up. Whonix (/var/lib/libvirt)
        # and the user-session Kali VM (~/.local/share/kali-vm) are
        # near-default images that can be re-downloaded upstream; their qcow2
        # disks were most of this repo's B2 usage. Both persist locally only.
      ];
      exclude = [
        # Token/credential caches — not durable; regenerated on next gcloud auth
        "${home}/.config/gcloud/access_tokens.db"
        "${home}/.config/gcloud/credentials.db"
        "${home}/.config/gcloud/logs"
        "${home}/.config/gcloud/legacy_credentials"
        # The app's own rotating copies; restic history replaces them.
        "${ankiLocal}/workspace/backups"
        # Never read the live database; the verified snapshot stands in for it.
        "${ankiLocal}/workspace/state.sqlite3*"
      ];
      backupPrepareCommand = "${prepareBackup}";
    };
  };

  systemd = {
    services = {
      restic-backups-local.serviceConfig = {
        # Runs before the restic module's own pre-start, which opens the repo
        # and fails hard on the first DNS error. Inherits the module's
        # EnvironmentFile (B2 creds) and RESTIC_PASSWORD_FILE.
        ExecStartPre = lib.mkBefore [ (waitForRepo "restic-backups-local") ];
      };
      # Every successful backup is followed by a restore of part of it, so
      # the canary's freshness tracks the backup's.
      restic-backups-local.unitConfig.OnSuccess = [ "restic-restore-canary-local.service" ];

      restic-restore-canary-local = {
        description = "Restic workstation restore canary";
        environment.RESTIC_PASSWORD_FILE = config.sops.secrets.restic_password.path;
        serviceConfig = {
          Type = "oneshot";
          EnvironmentFile = config.sops.secrets.b2_credentials.path;
          ExecStartPre = waitForRepo "restic-restore-canary-local";
          ExecStart = "${restoreCanary} ${config.sops.secrets.restic_repository.path} /etc/machine-id ${ankiLocal}";
          ExecStartPost = restoreStamp;
          PrivateTmp = true;
        };
      };

      btrbk-local-snapshot-dir = {
        description = "Ensure btrbk local snapshot directory exists";
        requiredBy = [ "btrbk-local.service" ];
        before = [ "btrbk-local.service" ];
        unitConfig.RequiresMountsFor = "/.btrfs-root";
        serviceConfig.Type = "oneshot";
        script = ''
          ${pkgs.coreutils}/bin/install -d -m 0750 -o btrbk -g btrbk /.btrfs-root/.snapshots
        '';
      };

      restic-check-local = {
        description = "Restic workstation repository integrity check";
        # See waitForRepo above for why this probes B2 instead of relying on
        # network-online.target. The rest comes from profiles/backup.nix.
        serviceConfig.ExecStartPre = waitForRepo "restic-check-local";
      };
    };
  };
}
