# The learning loop (#650, #673). Daily, a miner model reads the day's Claude
# Code and Codex sessions in every project (not only ~/nix) and files learning
# candidates. A review gate starts reviewers once enough candidates wait (or a
# week has passed): each a separate model with fresh context in its own
# worktree of origin/main, which verifies a batch against the source and
# implements or rejects it in one PR. PRs auto-merge through merge-gate when
# they only touch the agent surface. See agents/learning/README.md.
#
# The miner runs on Codex and the reviewer on Claude, so the two subscriptions
# share the load and the model that files a lesson never judges it.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.fleet.agentLearning;
  ntfy = import ../../lib/ntfy.nix { };
  home = config.home.homeDirectory;

  # The scripts and prompts are copied into the store, so a run uses what was
  # deployed, not whatever branch ~/nix has checked out.
  learning = lib.fileset.toSource {
    root = ../../agents/learning;
    fileset = lib.fileset.unions [
      ../../agents/learning/scripts
      ../../agents/learning/prompts
      ../../agents/learning/TEMPLATE.yml
    ];
  };

  # `agent-learning mine|review|status`: the units below, and by hand.
  # `agent-learning query|capture|template`: the capture-learning-candidate
  # skill, from any repo.
  cli = pkgs.writeShellApplication {
    name = "agent-learning";
    # claude and codex come from the user profile on PATH; nix for the
    # reviewer's validation from the system.
    runtimeInputs = with pkgs; [
      coreutils
      curl
      findutils
      gawk
      gh
      git
      gnugrep
      gnused
      jq
      python3
      util-linux
    ];
    text = ''
      export LEARNING_ARCHIVE=''${LEARNING_ARCHIVE:-${home}/nix/.agents/learning/candidates/archive}
      case ''${1:-} in
      mine | review | status)
        command=$1
        shift
        exec bash ${learning}/scripts/"$command".sh "$@"
        ;;
      query)
        shift
        exec bash ${learning}/scripts/query-candidates.sh "$@"
        ;;
      capture)
        shift
        exec bash ${learning}/scripts/file-candidate.sh --repo-from-cwd "$@"
        ;;
      template)
        exec cat ${learning}/TEMPLATE.yml
        ;;
      *)
        echo "usage: agent-learning mine [--replay RUN_DIR] [--no-review] | review [--force] [--plan] | status [N]" >&2
        echo "       agent-learning query TERMS... | capture FILE.yml | template" >&2
        exit 2
        ;;
      esac
    '';
  };
in
{
  options.fleet.agentLearning = {
    miner = lib.mkOption {
      type = lib.types.enum [
        "codex"
        "claude"
      ];
      default = "codex";
      description = "Agent CLI that mines the session digest; the other one reviews (Claude reviews either way).";
    };
    autoMerge = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Enable auto-merge on review PRs that only touch the agent surface.";
    };
    mineSchedule = lib.mkOption {
      type = lib.types.str;
      default = "*-*-* 10:00";
      description = "systemd OnCalendar for mining; each run reads the sessions since the last one.";
    };
    reviewAt = lib.mkOption {
      type = lib.types.ints.positive;
      default = 5;
      description = "Start a review once this many candidates are reviewable.";
    };
    reviewDays = lib.mkOption {
      type = lib.types.ints.positive;
      default = 7;
      description = "Review any reviewable candidate once this many days have passed since the last review.";
    };
    maxReviewers = lib.mkOption {
      type = lib.types.ints.positive;
      default = 2;
      description = "Reviewers that may run at once, each on a batch of up to 8 candidates with its own PR.";
    };
    sopsFile = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = ''
        sops file holding `claude_token`, a long-lived Claude Code token from
        `claude setup-token`, for the unattended reviewer. Interactive sign-ins
        expire, and the run fails once they do. Set the value with
        `scripts/rotate-secret.sh set <file> claude_token`.
      '';
    };
  };

  config = {
    sops.secrets = lib.mkIf (cfg.sopsFile != null) {
      agent-learning-claude-token = {
        inherit (cfg) sopsFile;
        key = "claude_token";
      };
    };

    home.packages = [ cli ];

    systemd.user =
      let
        environment = [
          "AGENT_LEARNING_REPO=${home}/nix"
          "AGENT_LEARNING_WORKTREES=${home}/.local/share/worktrees/nix"
          "LEARNING_ARCHIVE=${home}/nix/.agents/learning/candidates/archive"
          "AGENT_LEARNING_MINER=${cfg.miner}"
          "AGENT_LEARNING_AUTO_MERGE=${if cfg.autoMerge then "1" else "0"}"
          "AGENT_LEARNING_REVIEW_AT=${toString cfg.reviewAt}"
          "AGENT_LEARNING_REVIEW_DAYS=${toString cfg.reviewDays}"
          "AGENT_LEARNING_MAX_REVIEWERS=${toString cfg.maxReviewers}"
          "AGENT_LEARNING_NTFY_URL=${ntfy.topicUrl}"
          "AGENT_LEARNING_NTFY_TOKEN_FILE=${config.sops.secrets.ntfy-token.path}"
          "AGENT_LEARNING_NTFY_TAGS=${ntfy.tags "agents"}"
        ]
        ++ lib.optional (
          cfg.sopsFile != null
        ) "AGENT_LEARNING_CLAUDE_TOKEN_FILE=${config.sops.secrets.agent-learning-claude-token.path}";
        unit = description: {
          Description = description;
          After = [ "sops-nix.service" ];
          Wants = [ "sops-nix.service" ];
          # A review runs for up to hours. Left to its default, a Home Manager
          # switch that changes the unit stops it (killing the reviewer) and
          # starts it again, then waits for it past its own 5-minute limit and
          # fails; on 2026-12-03 that killed three reviewers in a row. The
          # next timer or inbox change picks up the new definition instead.
          X-SwitchMethod = "keep-old";
        };
        inbox = "${config.xdg.stateHome}/agent-learning/inbox";
      in
      {
        services = {
          agent-learning-mine = {
            Unit = unit "Mine agent sessions for learning candidates";
            Service = {
              Type = "oneshot";
              ExecStart = "${lib.getExe cli} mine --no-review";
              # The gate runs in its own unit, so a review's log and timeout
              # are its own, and it also runs on days with nothing to mine.
              ExecStartPost = "${pkgs.systemd}/bin/systemctl --user start --no-block agent-learning-review.service";
              Environment = environment;
              TimeoutStartSec = "30m";
              # mine.sh exits 75 when the miners are out of usage or offline. Try again
              # each hour instead of failing and waiting for tomorrow's run.
              RestartForceExitStatus = 75;
              RestartSec = "1h";
              RestartMode = "direct"; # not `failed` between tries
              Nice = 10;
            };
          };
          agent-learning-review = {
            # The inbox path unit starts the gate for each candidate that
            # arrives on its own, and each start below the threshold or during
            # mining ends in milliseconds. On 2026-12-05 the miner filed seven
            # in a row: the default limit of five starts in ten seconds left
            # this unit and its path unit failed, and also refused the miner's
            # own start of the gate. The miner now files them together (that
            # also spares sops-nix.service, which every start pulls in), but
            # sessions file too. Concurrent runs are serialised by review.lock.
            Unit = unit "Review learning candidates when enough are waiting" // {
              StartLimitIntervalSec = 0;
            };
            Service = {
              Type = "oneshot";
              ExecStart = "${lib.getExe cli} review";
              Environment = environment;
              TimeoutStartSec = "4h";
              Nice = 10;
            };
          };
        };
        timers.agent-learning-mine = {
          Unit.Description = "Mine agent sessions daily";
          Timer = {
            OnCalendar = cfg.mineSchedule;
            RandomizedDelaySec = "30m";
            Persistent = true;
          };
          Install.WantedBy = [ "timers.target" ];
        };
        # The gate also holds a due review while Claude's 5-hour usage is high,
        # and nothing else wakes it when usage drops (on 2026-12-03 six
        # candidates waited overnight for the next mine). Recheck hourly; when
        # nothing is due it exits in well under a second.
        timers.agent-learning-review = {
          Unit.Description = "Recheck the learning review gate hourly";
          Timer = {
            OnCalendar = "hourly";
            RandomizedDelaySec = "5m";
          };
          Install.WantedBy = [ "timers.target" ];
        };
        # A session that files a candidate wakes the gate; below the threshold it
        # exits at once.
        paths.agent-learning-review = {
          Unit.Description = "Check the learning review gate when the inbox changes";
          Path = {
            PathChanged = inbox;
            MakeDirectory = true;
          };
          Install.WantedBy = [ "paths.target" ];
        };
      };
  };
}
