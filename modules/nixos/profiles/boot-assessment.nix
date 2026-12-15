# Boot counting (systemd's Automatic Boot Assessment) with a local health
# check that decides whether a boot was good.
#
# A newly installed boot entry gets `tries` attempts. systemd-boot counts one
# down on every boot of it; once the booted system reaches
# `boot-complete.target`, `systemd-bless-boot` drops the counter and the entry
# is good for good. An entry whose tries run out sorts last, so the boot
# loader picks the newest entry that is not bad: the previous generation.
#
# `boot-health-check.service` is what `boot-complete.target` requires. It
# checks local, system-level state only (mounts, units, and per-host checks),
# never the internet, so a network outage cannot mark a generation bad.
#
# The last generation that reached `boot-complete.target` is kept bootable:
# its profile link is copied to /nix/var/nix/gcroots/boot-assessment, which
# keeps its closure alive, and put back whenever a garbage collection or
# `nix-env --delete-generations` removes it, so the next boot loader install
# still writes its entry. Lanzaboote's configurationLimit spares it through
# `protectedSystem`; for systemd-boot the module requires no limit.
{
  config,
  lib,
  options,
  pkgs,
  ...
}:
let
  cfg = config.profiles.bootAssessment;

  recordDir = "/nix/var/nix/gcroots/boot-assessment";
  profilesDir = "/nix/var/nix/profiles";

  isAutoMounted =
    fs:
    !(
      lib.elem "noauto" fs.options
      || lib.elem "nofail" fs.options
      || lib.elem "x-systemd.automount" fs.options
    );

  healthCheck = pkgs.writeShellApplication {
    name = "boot-health-check";
    runtimeInputs = [
      config.systemd.package
      pkgs.util-linux
    ];
    text = ''
      failed=0
      fail() {
        echo "FAIL: $*"
        failed=1
      }

      ${lib.concatMapStrings (m: ''
        mountpoint -q ${lib.escapeShellArg m} || fail ${lib.escapeShellArg "${m} is not mounted"}
      '') cfg.mounts}
      ${lib.concatMapStrings (u: ''
        state=$(systemctl is-active ${lib.escapeShellArg u} || true)
        [ "$state" = active ] || fail ${lib.escapeShellArg u}" is $state"
      '') cfg.units}
      ${lib.concatStrings (
        # Each check is its own script: errexit does not apply inside an
        # `if` condition, so an inline subshell would only test its last line.
        lib.mapAttrsToList (name: script: ''
          if ! ${pkgs.writeShellScript "boot-health-${name}" ''
            set -euo pipefail
            ${script}
          ''}; then
            fail ${lib.escapeShellArg "check ${name} failed"}
          fi
        '') cfg.checks
      )}
      if [ "$failed" -ne 0 ]; then
        echo "This boot is not good; boot-complete.target is not reached."
        exit 1
      fi
      echo "Boot health check passed."
    '';
  };

  # Copies the profile link of the booted generation into the record
  # directory. `system` is the stable name lanzaboote protects; the
  # `system-N-link` copy keeps the generation number for restoring.
  recordBlessed = pkgs.writeShellApplication {
    name = "boot-record-blessed";
    runtimeInputs = [ pkgs.coreutils ];
    text = ''
      booted=$(readlink -f /run/booted-system)
      gen=
      toplevel=
      for link in ${profilesDir}/system-*-link; do
        [ -L "$link" ] || continue
        target=$(readlink -f "$link")
        match=
        if [ "$target" = "$booted" ]; then
          match=1
        else
          for spec in "$target"/specialisation/*; do
            if [ -e "$spec" ] && [ "$(readlink -f "$spec")" = "$booted" ]; then
              match=1
            fi
          done
        fi
        if [ -n "$match" ]; then
          gen=$(basename "$link")
          toplevel=$target
        fi
      done
      if [ -z "$gen" ]; then
        echo "The booted system $booted is no generation of the system profile; keeping the previous record."
        exit 0
      fi

      mkdir -p ${recordDir}
      ln -sfn "$toplevel" "${recordDir}/$gen"
      ln -sfn "$toplevel" ${recordDir}/system.new
      mv -T ${recordDir}/system.new ${recordDir}/system
      for old in ${recordDir}/system-*-link; do
        [ "$(basename "$old")" = "$gen" ] || rm -f "$old"
      done
      echo "Recorded $gen ($toplevel) as the last good boot."
    '';
  };

  restoreBlessed = pkgs.writeShellApplication {
    name = "boot-restore-blessed";
    runtimeInputs = [ pkgs.coreutils ];
    text = ''
      restore() {
        for rec in ${recordDir}/system-*-link; do
          [ -L "$rec" ] || continue
          name=$(basename "$rec")
          # A number nix-env reused for a newer generation is left alone.
          if [ -L "${profilesDir}/$name" ] || [ -e "${profilesDir}/$name" ]; then
            continue
          fi
          ln -s "$(readlink "$rec")" "${profilesDir}/$name"
          echo "Restored $name, the last good boot, to the system profile."
        done
      }
      restore
      # A garbage collection deletes generations in a burst; the path unit
      # does not trigger again for deletions made while this runs.
      sleep 2
      restore
    '';
  };
in
{
  options.profiles.bootAssessment = {
    enable = lib.mkEnableOption "boot counting with a local health check that blesses good boots";

    tries = lib.mkOption {
      type = lib.types.ints.positive;
      default = 3;
      description = "Boots a new entry gets before it counts as bad.";
    };

    mounts = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = lib.mapAttrsToList (_: fs: fs.mountPoint) (
        lib.filterAttrs (_: isAutoMounted) config.fileSystems
      );
      defaultText = lib.literalMD "every `fileSystems` entry mounted at boot";
      description = "Mount points that must be mounted for a boot to be good.";
    };

    units = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "sshd.service" ];
      description = ''
        Units that must be active for a boot to be good. The health check is
        ordered after them, so it waits for them to finish starting.
      '';
    };

    checks = lib.mkOption {
      type = lib.types.attrsOf lib.types.lines;
      default = { };
      example = {
        default-route = "ip route show default | grep -q .";
      };
      description = ''
        Named shell checks run with `set -e`; one that fails makes the boot
        bad. Local state only: never depend on the internet.
      '';
    };

    path = lib.mkOption {
      type = lib.types.listOf lib.types.package;
      default = [ ];
      description = "Packages on PATH for `checks`.";
    };
  };

  config = lib.mkIf cfg.enable (
    lib.mkMerge [
      {
        assertions = [
          {
            assertion = config.boot.loader.systemd-boot.enable || (config.boot.lanzaboote.enable or false);
            message = "profiles.bootAssessment needs systemd-boot or lanzaboote.";
          }
          {
            # The systemd-boot builder keeps only the newest generations up to
            # the limit and knows nothing of blessing, so a limit could drop
            # the last good boot. Lanzaboote protects it (protectedSystem).
            assertion =
              !config.boot.loader.systemd-boot.enable
              || config.boot.loader.systemd-boot.configurationLimit == null;
            message = "profiles.bootAssessment: boot.loader.systemd-boot.configurationLimit must be null, or it can drop the last good boot entry.";
          }
          {
            assertion = lib.all (u: config.systemd.units ? ${u}) cfg.units;
            message = "profiles.bootAssessment.units names units this host does not define: ${
              lib.concatStringsSep ", " (lib.filter (u: !(config.systemd.units ? ${u})) cfg.units)
            }";
          }
        ];

        boot.loader.systemd-boot.bootCounting = lib.mkIf config.boot.loader.systemd-boot.enable {
          enable = true;
          inherit (cfg) tries;
        };

        systemd = {
          services = {
            boot-health-check = {
              description = "Check that this boot is good enough to bless";
              requiredBy = [ "boot-complete.target" ];
              before = [ "boot-complete.target" ];
              after = cfg.units;
              inherit (cfg) path;
              # Boot assessment only: a switch never re-runs it.
              restartIfChanged = false;
              serviceConfig = {
                Type = "oneshot";
                RemainAfterExit = true;
                ExecStart = lib.getExe healthCheck;
              };
            };

            # Pulls boot-complete.target into every boot, counted or not, so
            # the health check always runs and a good boot is always recorded.
            boot-record-blessed = {
              description = "Record the booted generation as the last good boot";
              wantedBy = [ "multi-user.target" ];
              requires = [ "boot-complete.target" ];
              after = [
                "boot-complete.target"
                "systemd-bless-boot.service"
              ];
              restartIfChanged = false;
              serviceConfig = {
                Type = "oneshot";
                RemainAfterExit = true;
                ExecStart = lib.getExe recordBlessed;
              };
            };

            boot-restore-blessed = {
              description = "Put the last good boot back into the system profile";
              wantedBy = [ "multi-user.target" ];
              after = [ "boot-record-blessed.service" ];
              # Every switch and collection touches the profile directory.
              startLimitIntervalSec = 0;
              serviceConfig = {
                Type = "oneshot";
                ExecStart = lib.getExe restoreBlessed;
              };
            };
          };

          paths.boot-restore-blessed = {
            description = "Watch the system profile for a deleted last good boot";
            wantedBy = [ "multi-user.target" ];
            pathConfig.PathChanged = profilesDir;
          };
        };
      }

      (lib.optionalAttrs (options.boot ? lanzaboote) {
        boot.lanzaboote = lib.mkIf config.boot.lanzaboote.enable {
          bootCounting.initialTries = cfg.tries;
          # Keep the last good boot on the ESP past configurationLimit, rather
          # than the booted system (the default), which may be the bad one.
          protectedSystem = "${recordDir}/system";
        };
      })
    ]
  );
}
