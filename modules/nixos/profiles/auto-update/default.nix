# The host updates itself from the head of its Git branch (#741).
#
# A root-owned timer fetches the branch into a root-owned mirror (never a
# user's checkout), builds the host's system from it and then:
# - switches live when on AC power and the user is away (screen locked, idle,
#   or logged out), checks health, and switches back when anything regressed;
# - otherwise stages it for the next boot (switch-to-configuration boot), and
#   switches live on a later run once the user is away;
# - holds, doing nothing, while the running system is something the branch
#   does not contain (a branch tried with `nixos-switch-main --rev`, a dirty
#   build, an older generation picked by hand), after a rollback, or by hand.
#   A branch hold ends once the branch contains that commit, also as a
#   squash-merged pull request; the others need `nixos-auto-update release`.
# Each action posts one ntfy message and logs to the journal.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.profiles.autoUpdate;
  ntfyLib = import ../../../../lib/ntfy.nix { };

  activate = import ./activate.nix { inherit pkgs; };

  buildSize = pkgs.writeShellScript "nix-build-size" ''
    export PATH=${
      lib.makeBinPath [
        pkgs.coreutils
        pkgs.gnugrep
        pkgs.gnused
        pkgs.jq
        config.nix.package
      ]
    }:$PATH
    ${builtins.readFile ../../../../scripts/nix-build-size.sh}
  '';

  checkNames = lib.attrNames cfg.healthChecks;

  autoUpdate = pkgs.writeShellApplication {
    name = "nixos-auto-update";
    runtimeInputs = [
      activate
      config.nix.package
      config.systemd.package
      pkgs.coreutils
      pkgs.curl
      pkgs.findutils
      pkgs.gawk
      pkgs.git
      pkgs.gnugrep
      pkgs.jq
      pkgs.procps
      pkgs.util-linux
    ];
    text = ''
      STATE_DIR=/var/lib/nixos-auto-update
      REPOSITORY=${lib.escapeShellArg cfg.repository}
      BRANCH=${lib.escapeShellArg cfg.branch}
      ATTRIBUTE=${lib.escapeShellArg cfg.attribute}
      HOST=${lib.escapeShellArg config.networking.hostName}
      USER_NAME=${lib.escapeShellArg cfg.user}
      ACTIVITY_DIR=${lib.escapeShellArg (toString cfg.activityLogDir)}
      IDLE_MINUTES=${toString cfg.idleMinutes}
      SETTLE_SECONDS=${toString cfg.settleSeconds}
      POWER_DIR=${lib.escapeShellArg cfg.powerSupplyDir}
      REMOTE_BUILDERS=${lib.escapeShellArg (toString cfg.remoteBuilders)}
      BUILD_SIZE=${buildSize}
      BUILD_COMMAND=${lib.escapeShellArg (toString cfg.buildCommand)}
      NTFY_URL=${lib.escapeShellArg (toString cfg.ntfy.url)}
      NTFY_TAGS=${lib.escapeShellArg (ntfyLib.tags cfg.ntfy.source)}
      USER_UNITS=(${lib.escapeShellArgs cfg.userUnits})
      HEALTH_CHECKS=(${lib.escapeShellArgs checkNames})
      export NIX_BUILD_SIZE_TIMEOUT=900
      # The number of builds does not make an update large, only a big one does.
      export NIX_BUILD_SIZE_MAX_REAL=1000000

      # health_check NAME: one of profiles.autoUpdate.healthChecks.
      health_check() {
        case $1 in
        ${lib.concatStrings (
          lib.mapAttrsToList (name: command: ''
            ${lib.escapeShellArg name}) ${command} ;;
          '') cfg.healthChecks
        )}
        *) return 1 ;;
        esac
      }

      ${builtins.readFile ./auto-update.sh}
    '';
  };
in
{
  options.profiles.autoUpdate = {
    enable = lib.mkEnableOption "updating this host from the head of its Git branch";

    repository = lib.mkOption {
      type = lib.types.str;
      description = "Git URL the branch is fetched from.";
      example = "https://github.com/example/nixos-config";
    };

    branch = lib.mkOption {
      type = lib.types.str;
      default = "main";
      description = "Branch to follow. Every commit on it should have passed CI.";
    };

    attribute = lib.mkOption {
      type = lib.types.str;
      default = "nixosConfigurations.${config.networking.hostName}.config.system.build.toplevel";
      defaultText = lib.literalExpression ''"nixosConfigurations.''${config.networking.hostName}.config.system.build.toplevel"'';
      description = "Flake output that is this host's system.";
    };

    user = lib.mkOption {
      type = lib.types.str;
      default = config.profiles.primaryUser;
      defaultText = lib.literalExpression "config.profiles.primaryUser";
      description = "User whose presence decides between switching live and staging for boot.";
    };

    activityLogDir = lib.mkOption {
      type = with lib.types; nullOr str;
      default = null;
      description = ''
        Directory of the user's activity log (home/profiles/activity-log.nix).
        Its last presence line tells whether the user is at the keys; logind's
        idle hint stays unset under Hyprland.
      '';
    };

    idleMinutes = lib.mkOption {
      type = lib.types.ints.positive;
      default = 3;
      description = ''
        Minutes the activity log must have said idle or locked (which it says
        after two minutes without input) before switching live.
      '';
    };

    onCalendar = lib.mkOption {
      type = lib.types.str;
      default = "*:07/15";
      description = ''
        When to check. A run with nothing new only fetches, so it can be
        frequent, which also catches the user away more often. Runs missed
        while asleep happen on resume.
      '';
    };

    settleSeconds = lib.mkOption {
      type = lib.types.ints.unsigned;
      default = 30;
      description = "Seconds after a live switch before the health check.";
    };

    healthChecks = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      description = ''
        Shell commands that must still succeed after a live switch. Each one
        that succeeded before it is retried for a minute afterwards; one that
        already failed (no network, say) is not held against the update. New
        failed system units are always a failure.
      '';
      example = {
        network = "nm-online --quiet --timeout 30";
      };
    };

    userUnits = lib.mkOption {
      type = with lib.types; listOf str;
      default = [ ];
      description = "The user's units that, if running before a live switch, must run after it.";
      example = [ "quiet-shell.service" ];
    };

    remoteBuilders = lib.mkOption {
      type = with lib.types; nullOr str;
      default = null;
      description = ''
        A `nix --builders` spec. An update with a very big build in it (one
        scripts/nix-build-size.sh says needs a big machine) runs there if the
        builder answers; otherwise it waits and says so. Every other update is
        built on this host.
      '';
    };

    ntfy = {
      url = lib.mkOption {
        type = with lib.types; nullOr str;
        default = null;
        description = "ntfy topic URL every action is posted to.";
      };
      tokenFile = lib.mkOption {
        type = with lib.types; nullOr path;
        default = null;
        description = "Runtime file with the ntfy access token, passed as a systemd credential.";
      };
      source = lib.mkOption {
        type = lib.types.str;
        default = "updates";
        description = "Notification source (lib/ntfy.nix) the messages are tagged with.";
      };
    };

    # For the VM test, which cannot build a flake inside the VM.
    buildCommand = lib.mkOption {
      type = with lib.types; nullOr path;
      default = null;
      internal = true;
      description = "Program given the mirror and a commit that prints the built system instead of `nix build`.";
    };
    powerSupplyDir = lib.mkOption {
      type = lib.types.str;
      default = "/sys/class/power_supply";
      internal = true;
      description = "Where AC and battery state is read.";
    };

    package = lib.mkOption {
      type = lib.types.package;
      default = autoUpdate;
      readOnly = true;
      internal = true;
      description = "The nixos-auto-update command.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = (cfg.ntfy.url == null) == (cfg.ntfy.tokenFile == null);
        message = "profiles.autoUpdate: ntfy.url and ntfy.tokenFile go together";
      }
    ];

    environment.systemPackages = [ autoUpdate ];

    systemd.services.nixos-auto-update = {
      description = "Update this host from the head of its Git branch";
      wants = [ "network-online.target" ];
      after = [ "network-online.target" ];
      # It runs switch-to-configuration itself: a switch must neither restart
      # nor stop the unit doing it (the same as nixpkgs' nixos-upgrade).
      restartIfChanged = false;
      unitConfig.X-StopOnRemoval = false;
      environment = {
        HOME = "/root";
        XDG_CACHE_HOME = "/var/cache/nixos-auto-update";
      };
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${lib.getExe autoUpdate} run";
        StateDirectory = "nixos-auto-update";
        StateDirectoryMode = "0755";
        CacheDirectory = "nixos-auto-update";
        LoadCredential = lib.optional (
          cfg.ntfy.tokenFile != null
        ) "ntfy_token:${toString cfg.ntfy.tokenFile}";
        # Builds run in this process tree (root uses the store directly), so
        # these keep a local build out of the user's way.
        Nice = 15;
        IOSchedulingClass = "idle";
        CPUWeight = 20;
        TimeoutStartSec = "6h";
      };
    };

    systemd.timers.nixos-auto-update = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = cfg.onCalendar;
        OnBootSec = "10min";
        RandomizedDelaySec = "2min";
      };
    };
  };
}
