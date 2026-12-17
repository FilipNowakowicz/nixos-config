# Show fleet notifications as desktop notifications (#630). Two subscriptions:
#
# - the self-hosted ntfy server on homeserver-gcp, over the tailnet with an
#   access token. Homeserver alerts and failures, main's own failures, the
#   builder's prebuild result, on-worker jobs and the phone backup check post
#   there. Its cache keeps a week, which covers suspend and reboots.
# - the public ntfy.sh fallback topic, for what can't go through that server:
#   failures of its own path on homeserver-gcp (nginx, ntfy, tailscaled,
#   Alertmanager, heartbeat), GitHub deploy failures and healthchecks.io.
#
# Each message carries a `source-*` tag (lib/ntfy.nix). It picks the app name
# and glyph, so a notification reads as coming from its source and the quiet
# shell groups it with that source. ntfy priority maps to urgency.
#
# With fleet.ntfy.investigate.enable, firing alerts and failures carry an
# Investigate button: a click opens kitty running `claude` in the repo, asked
# to diagnose the alert with the host's runbook (home/files/scripts/
# fleet-investigate.sh). Only a click starts it.
#
# The same messages (the button's `offer` filter) go to every command in
# fleet.ntfy.onAlert; fleet triage queues them there (home/agents/triage.nix).
{
  config,
  hostRegistry,
  lib,
  pkgs,
  ...
}:
let
  ntfy = import ../../lib/ntfy.nix { inherit hostRegistry; };
  inherit (config.sops) secrets;
  cfg = config.fleet.ntfy;
  stateDir = "${config.xdg.stateHome}/ntfy-notifications";

  investigate = import ../files/scripts/fleet-investigate.nix {
    inherit hostRegistry lib pkgs;
    inherit (cfg.investigate) repo;
  };

  # Runs once per message with ntfy's NTFY_* environment, plus the
  # subscription's NOTIFY_DEFAULT_SOURCE.
  showMessage = pkgs.writeShellApplication {
    name = "fleet-show-message";
    runtimeInputs = with pkgs; [
      coreutils
      libnotify
    ];
    text = ''
      source=$NOTIFY_DEFAULT_SOURCE
      IFS=, read -ra tags <<<"''${NTFY_TAGS:-}"
      for tag in "''${tags[@]}"; do
        [[ $tag != source-* ]] || source=''${tag#source-}
      done

      case $source in
      ${lib.concatStrings (
        lib.mapAttrsToList (name: s: ''
          ${name}) app=${lib.escapeShellArg s.appName} glyph=${lib.escapeShellArg s.glyph} ;;
        '') ntfy.sources
      )}
      *) app=Notifications glyph=bell ;;
      esac

      case ''${NTFY_PRIORITY:-3} in
      1 | 2) urgency=low ;;
      4 | 5) urgency=critical ;;
      *) urgency=normal ;;
      esac

      show() {
        notify-send --app-name="$app" --urgency="$urgency" \
          --hint=string:x-quiet-shell-glyph:"$glyph" \
          "$@" -- "''${NTFY_TITLE:-$app}" "''${NTFY_MESSAGE:-}"
      }
      ${lib.optionalString (cfg.investigate.enable || cfg.onAlert != [ ]) ''
        host=$(${lib.getExe investigate} offer "$source" "''${NTFY_PRIORITY:-3}" "''${NTFY_TITLE:-}") || host=
      ''}
      ${lib.optionalString (cfg.onAlert != [ ]) ''
        # Resolved alerts go too: they cancel the same alert while it is queued.
        alert_host=$host
        if [[ -z $alert_host && ''${NTFY_TITLE:-} == "[RESOLVED"* ]]; then
          alert_host=$(${lib.getExe investigate} host "$source" "''${NTFY_TITLE:-}") || alert_host=
        fi
        if [[ -n $alert_host ]]; then
          ${lib.concatMapStrings (command: ''
            ${command} "$alert_host" "$source" "$app" "''${NTFY_ID:-}" "''${NTFY_TIME:-}" \
              "''${NTFY_PRIORITY:-3}" "''${NTFY_TITLE:-}" "''${NTFY_MESSAGE:-}" "''${NTFY_TAGS:-}" || true
          '') cfg.onAlert}
        fi
      ''}
      ${
        if cfg.investigate.enable then
          ''
            if [[ -n $host ]]; then
              # A button needs notify-send to wait for the click, which can
              # take days, so it waits in the background. It prints the action
              # clicked, or nothing once the notification is dismissed.
              (
                if [[ $(show --action=investigate=Investigate) == investigate ]]; then
                  ${lib.getExe investigate} open "$host" "$app" "''${NTFY_TITLE:-$app}" "''${NTFY_MESSAGE:-}"
                fi
              ) </dev/null >/dev/null 2>&1 &
            else
              show || true
            fi
          ''
        else
          ''
            show || true
          ''
      }
    '';
  };

  subscribe = import ../files/scripts/fleet-subscribe.nix {
    inherit pkgs;
    command = lib.getExe showMessage;
  };

  mkSubscription =
    {
      description,
      name,
      url,
      tokenFile ? "",
      defaultSource,
    }:
    {
      Unit = {
        Description = description;
        After = [
          "graphical-session.target"
          "sops-nix.service"
        ];
        Wants = [ "sops-nix.service" ];
        PartOf = [ "graphical-session.target" ];
      };
      Service = {
        Environment = [
          "NOTIFY_DEFAULT_SOURCE=${defaultSource}"
          "NOTIFY_STATE_DIR=${stateDir}"
        ];
        ExecStart = "${subscribe}/bin/fleet-subscribe ${name} ${url} ${tokenFile}";
        Restart = "always";
        RestartSec = 30;
      };
      Install.WantedBy = [ "graphical-session.target" ];
    };
in
{
  options.fleet.ntfy = {
    sopsFile = lib.mkOption {
      type = lib.types.path;
      description = ''
        sops file holding the ntfy secrets: `token` (this user's access token on
        the self-hosted server), `builder_token` (the builder's publish token,
        which on-worker seeds) and `topic_url` (the public fallback topic URL).
      '';
    };
    onAlert = lib.mkOption {
      type = with lib.types; listOf str;
      default = [ ];
      internal = true;
      description = ''
        Commands run once for each message that qualifies for the Investigate
        button, with the arguments HOST SOURCE APP ID TIME PRIORITY TITLE
        MESSAGE TAGS. They must return quickly.
      '';
    };
    investigate = {
      enable = lib.mkEnableOption ''
        an Investigate button on firing alerts and failures, which opens kitty
        running `claude` in {option}`fleet.ntfy.investigate.repo` with the alert
        and the host's runbook. Needs kitty and claude on the session's PATH
      '';
      repo = lib.mkOption {
        type = lib.types.str;
        default = "${config.home.homeDirectory}/nix";
        defaultText = lib.literalExpression ''"''${config.home.homeDirectory}/nix"'';
        description = "Checkout the investigating session starts in.";
      };
    };
  };

  config = {
    sops.secrets = {
      ntfy-token = {
        inherit (config.fleet.ntfy) sopsFile;
        key = "token";
      };
      ntfy-builder-token = {
        inherit (config.fleet.ntfy) sopsFile;
        key = "builder_token";
      };
      ntfy-topic-url = {
        inherit (config.fleet.ntfy) sopsFile;
        key = "topic_url";
      };
    };

    systemd.user.services = {
      ntfy-notifications = mkSubscription {
        description = "Desktop notifications from the self-hosted ntfy server";
        name = "fleet";
        url = ntfy.topicUrl;
        tokenFile = secrets.ntfy-token.path;
        defaultSource = "system";
      };
      ntfy-notifications-fallback = mkSubscription {
        description = "Desktop notifications from the public ntfy.sh fallback topic";
        name = "fallback";
        url = "@${secrets.ntfy-topic-url.path}";
        defaultSource = "homeserver";
      };
    };
  };
}
