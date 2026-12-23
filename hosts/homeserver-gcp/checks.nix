# Invariants that guard hosts/homeserver-gcp alone, beside the config they
# read. flake/checks.nix layers `invariants` on the fleet baseline for
# `invariants-homeserver-gcp` and feeds `inventoryAssertions` to the inventory.
{
  lib,
  pkgs,
  invariants,
  nixosConfigurations,
  ...
}:
let
  inherit (invariants) mkResult requirePaths;

  homeserverSshAndHttpsTailscaleOnly = {
    name = "SSH, HTTPS, ntfy, the binary cache and the fintrack page stay Tailscale-only";
    check =
      cfg:
      invariants.checkTCPPortsRestrictedToInterface {
        interface = "tailscale0";
        ports = [
          22
          443
          (import ../../lib/ntfy.nix { }).port
          (import ../../lib/binary-cache.nix).fleetCache.port
          cfg.profiles.homeserverFintrackOverview.port
        ];
      } cfg;
  };

  homeserverGcpB2BackupUsesCriticalPolicy = {
    name = "homeserver-gcp B2 backup uses critical policy";
    check =
      cfg:
      let
        backup = cfg.services.restic.backups.b2;
        # Same source modules/nixos/profiles/backup.nix uses, so this can't
        # drift out of sync with the policy that's actually applied.
        # Pinned literally (not read from lib/backup-policy.nix): a shared
        # source would let a retention cut change policy and expectation together.
        expectedPruneOpts = [
          "--group-by host"
          "--keep-daily 14"
          "--keep-weekly 8"
          "--keep-monthly 6"
          "--keep-yearly 2"
        ];
        pathCheck = requirePaths backup.paths [
          "/var/lib/grafana"
          "/var/lib/restic-backup-canary"
          "/var/lib/restic-staging/adguardhome"
          "/var/lib/spotify-poller/raw"
        ];
        # fintrack's overview page is personal financial data that fintrack
        # can rebuild at any time, and the phone usage records are personal
        # data the laptop backs up, so both stay out of the off-site backups.
        # Any backup root that contains the directory counts, not just an
        # exact match, and so does anything inside it.
        pathsTouching =
          dir:
          lib.filter (
            p:
            let
              root = lib.removeSuffix "/" p;
            in
            lib.hasPrefix "${root}/" "${dir}/" || lib.hasPrefix "${dir}/" "${root}/"
          ) backup.paths;
        tokenPaths = [
          "/var/lib"
          "/var/lib/spotify-poller"
          "/var/lib/spotify-poller/token.json"
        ];
        violations = lib.filter (msg: msg != "") [
          (lib.optionalString (
            !(lib.hasPrefix "/run/secrets/" (backup.repositoryFile or ""))
          ) "services.restic.backups.b2.repositoryFile must come from /run/secrets/*")
          (lib.optionalString (
            !(lib.hasPrefix "/run/secrets/" (backup.passwordFile or ""))
          ) "services.restic.backups.b2.passwordFile must come from /run/secrets/*")
          (lib.optionalString (
            !(lib.hasPrefix "/run/secrets/" (backup.environmentFile or ""))
          ) "services.restic.backups.b2.environmentFile must come from /run/secrets/*")
          (lib.optionalString (!backup.initialize) "services.restic.backups.b2.initialize must be true")
          (lib.optionalString (
            backup.pruneOpts != expectedPruneOpts
          ) "services.restic.backups.b2.pruneOpts must match the critical retention class")
          (lib.optionalString (
            (backup.timerConfig.OnCalendar or null) != "daily"
          ) "services.restic.backups.b2.timerConfig.OnCalendar must be \"daily\"")
          (lib.optionalString (!pathCheck.passed) pathCheck.message)
          (lib.optionalString (
            lib.intersectLists tokenPaths backup.paths != [ ]
          ) "the Spotify refresh token must stay out of services.restic.backups.b2.paths")
          (lib.optionalString (
            pathsTouching cfg.profiles.homeserverFintrackOverview.dir != [ ]
          ) "the fintrack overview page must stay out of services.restic.backups.b2.paths")
          (lib.optionalString (
            pathsTouching cfg.profiles.homeserverPhoneUsage.dir != [ ]
          ) "the phone usage records must stay out of services.restic.backups.b2.paths")
        ];
      in
      mkResult (violations == [ ]) (lib.concatStringsSep "; " violations);
  };

  alertDeliveryHasFailedUnitFallback = {
    name = "alerting and ntfy stack has direct failed-unit fallback";
    check =
      cfg:
      let
        notifier = cfg.services.systemd-failure-notify;
        # The units the local ntfy server and the alert path depend on report
        # through the public fallback topic, never through ntfy itself.
        expectedUnits = [
          "alertmanager"
          "heartbeat-ping"
          "nginx"
          "ntfy-sh"
          "tailscaled"
        ];
        actualUnits = lib.sort builtins.lessThan notifier.fallbackServices;
        violations = lib.filter (msg: msg != "") [
          (lib.optionalString (!notifier.enable) "services.systemd-failure-notify.enable must be true")
          (lib.optionalString (
            notifier.webhookUrlFile != "/run/secrets/ntfy_fallback_url"
          ) "services.systemd-failure-notify.webhookUrlFile must use /run/secrets/ntfy_fallback_url")
          (lib.optionalString (actualUnits != expectedUnits)
            "services.systemd-failure-notify.fallbackServices must cover the alerting, ntfy and reachability stack"
          )
        ];
      in
      mkResult (violations == [ ]) (lib.concatStringsSep "; " violations);
  };
in
{
  checks = {
    homeserver-spotify-poller = pkgs.runCommand "homeserver-spotify-poller" { } ''
      cp ${./spotify-poller}/*.py .
      ${lib.getExe pkgs.python3} test_poll.py
      touch "$out"
    '';

    # A failed prepare step must fail the backup unit. The script runs as the
    # restic module runs it, an executable file without a shebang started from
    # the unit's `set -e` pre-start, but against a scratch /var/lib.
    homeserver-backup-prepare =
      let
        prepare = nixosConfigurations.homeserver-gcp.config.services.restic.backups.b2.backupPrepareCommand;
        checkSnapshot = import ./grafana-snapshot-check.nix { inherit pkgs; };
      in
      pkgs.runCommand "homeserver-backup-prepare"
        {
          inherit prepare;
          passAsFile = [ "prepare" ];
        }
        ''
          mkdir -p lib/{restic-backup-canary,restic-staging,grafana/data,AdGuardHome}
          substitute "$preparePath" prepare --replace-fail /var/lib "$PWD/lib"
          chmod +x prepare
          echo config >lib/AdGuardHome/AdGuardHome.yaml
          ${lib.getExe pkgs.sqlite} lib/grafana/data/grafana.db 'CREATE TABLE org (id); INSERT INTO org VALUES (1);'
          ./prepare
          cmp lib/AdGuardHome/AdGuardHome.yaml lib/restic-staging/adguardhome/AdGuardHome.yaml
          ${checkSnapshot} lib/grafana/grafana.db.backup

          # Grafana may be writing: the copy waits for it.
          (echo 'BEGIN EXCLUSIVE;'; touch locked; sleep 3; echo 'COMMIT;') |
            ${lib.getExe pkgs.sqlite} lib/grafana/data/grafana.db &
          until [ -e locked ]; do sleep 0.1; done
          sleep 1
          ./prepare
          wait

          # What the restore canary and drill must refuse.
          touch empty.db
          ${lib.getExe pkgs.sqlite} no-org.db 'CREATE TABLE org (id);'
          head -c 5000 /dev/urandom >corrupt.db
          for db in empty.db no-org.db corrupt.db missing.db; do
            if ${checkSnapshot} "$db"; then
              echo "FAIL: the restore check accepted $db" >&2
              exit 1
            fi
          done

          mv lib/AdGuardHome lib/gone
          if ./prepare; then
            echo "FAIL: AdGuard's state could not be copied, but the prepare step succeeded" >&2
            exit 1
          fi
          mv lib/gone lib/AdGuardHome

          echo 'not a database, long enough to be read as a page header' >lib/grafana/data/grafana.db
          if ./prepare; then
            echo "FAIL: Grafana's snapshot failed, but the prepare step succeeded" >&2
            exit 1
          fi

          rm lib/grafana/data/grafana.db
          if ./prepare; then
            echo "FAIL: Grafana's database is missing, but the prepare step succeeded" >&2
            exit 1
          fi
          touch "$out"
        '';

    homeserver-kernel-reboot =
      let
        service = nixosConfigurations.homeserver-gcp.config.systemd.services.reboot-if-kernel-changed;
        mockSystemctl = pkgs.writeShellScript "mock-systemctl" ''
          set -eu
          test "$1" = reboot
          if ${pkgs.util-linux}/bin/flock --nonblock "$PWD/run/nixos/switch-to-configuration.lock" true; then
            echo "Switch lock was released before the reboot request" >&2
            exit 1
          fi
          touch reboot-requested
        '';
      in
      pkgs.runCommand "homeserver-kernel-reboot" { } ''
        substitute ${service.serviceConfig.ExecStart} check-reboot \
          --replace-fail /run/ "$PWD/run/" \
          --replace-fail ${pkgs.systemd}/bin/systemctl ${mockSystemctl}
        # Fresh boot, before the first activation has created /run/nixos.
        mkdir -p run/{booted-system,current-system}
        for part in kernel initrd kernel-modules; do
          touch "$part"
          ln -s "$PWD/$part" "run/booted-system/$part"
          ln -s "$PWD/$part" "run/current-system/$part"
        done
        bash check-reboot
        test ! -e reboot-requested
        test -f run/nixos/switch-to-configuration.lock

        # The switch owns the lock. Even the current generation is unavailable.
        mv run/current-system run/switching
        ${pkgs.util-linux}/bin/flock run/nixos/switch-to-configuration.lock bash check-reboot
        test ! -e reboot-requested
        mv run/switching run/current-system

        touch new-kernel
        ln -sfn "$PWD/new-kernel" run/current-system/kernel
        bash check-reboot
        test -e reboot-requested
        touch "$out"
      '';
  };

  invariants = invariants.deployTargetAccessAssertions ++ [
    homeserverSshAndHttpsTailscaleOnly
    homeserverGcpB2BackupUsesCriticalPolicy
    alertDeliveryHasFailedUnitFallback
  ];

  # The subset reported per host in the generated inventory.
  inventoryAssertions = invariants.deployTargetAccessAssertions ++ [
    homeserverSshAndHttpsTailscaleOnly
  ];
}
