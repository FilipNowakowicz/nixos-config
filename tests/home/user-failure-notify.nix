# The user failure notifier posts the unit name to ntfy with the token in a
# curl --config pipe (never argv), and fails when the post fails, so systemd
# retries it.
{
  nixpkgs,
  system,
  ...
}:
let
  pkgs = nixpkgs.legacyPackages.${system};

  # Records its arguments and the --config file it is given, then exits with
  # $CURL_STATUS.
  curl = pkgs.writeShellScriptBin "curl" ''
    printf '%s\n' "$@" >"$STATE/argv"
    while [[ $# -gt 0 ]]; do
      if [[ $1 == --config ]]; then cat "$2" >"$STATE/config"; fi
      shift
    done
    exit "''${CURL_STATUS:-0}"
  '';

  notify = pkgs.writeShellApplication {
    name = "user-failure-notify";
    # The stub comes first, so `curl` is not the real one.
    runtimeInputs = [
      curl
      pkgs.coreutils
    ];
    text = builtins.readFile ../../home/files/scripts/user-failure-notify.sh;
  };
in
pkgs.runCommand "user-failure-notify-tests" { } ''
  set -euo pipefail
  export STATE=$PWD/state
  mkdir -p "$STATE"
  echo s3cret >token
  export NOTIFY_URL=https://ntfy.example/fleet NOTIFY_TOKEN_FILE=$PWD/token
  export NOTIFY_TAGS=source-jobs,alarm_clock

  ${pkgs.lib.getExe notify} fintrack-sync.service

  argv=$(<"$STATE/argv")
  grep -qx 'Title: fintrack-sync failed on .*' <<<"$argv" || { echo "no title" >&2; exit 1; }
  grep -qx 'Tags: source-jobs,alarm_clock' <<<"$argv"
  grep -qx 'https://ntfy.example/fleet' <<<"$argv"
  grep -q 'journalctl --user -u fintrack-sync$' <<<"$argv"
  grep -q s3cret <<<"$argv" && { echo "token leaked into argv" >&2; exit 1; }
  grep -qx 'header = "Authorization: Bearer s3cret"' "$STATE/config"

  NOTIFY_TITLE="fintrack: bank consent needs renewing" NOTIFY_DETAIL="Re-link." \
    ${pkgs.lib.getExe notify} fintrack-consent
  argv=$(<"$STATE/argv")
  grep -qx 'Title: fintrack: bank consent needs renewing' <<<"$argv"
  grep -q 'Re-link. fintrack-consent failed' <<<"$argv"

  status=0
  CURL_STATUS=22 ${pkgs.lib.getExe notify} fintrack-sync.service 2>/dev/null || status=$?
  [ "$status" = 22 ] || { echo "a failed post exited $status, not 22" >&2; exit 1; }

  # systemd retries a failed post; the retry reports when the job failed.
  export RUNTIME_DIRECTORY=$PWD/runtime
  mkdir "$RUNTIME_DIRECTORY"
  CURL_STATUS=6 ${pkgs.lib.getExe notify} fintrack-sync.service 2>/dev/null && exit 1
  [ -s "$RUNTIME_DIRECTORY/at" ]
  echo '2026-12-19 19:41:26' >"$RUNTIME_DIRECTORY/at"
  ${pkgs.lib.getExe notify} fintrack-sync.service
  grep -qF '[2026-12-19 19:41:26] fintrack-sync failed' "$STATE/argv"

  touch $out
''
