# The phone backup's stale check stays quiet for a week, then tells a phone
# that was away (low priority, no Investigate) from one that was here and still
# did not back up (high priority).
{
  nixpkgs,
  system,
  ...
}:
let
  pkgs = nixpkgs.legacyPackages.${system};

  # ntfy: record the title and priority headers of each post.
  curl = pkgs.writeShellScriptBin "curl" ''
    for arg; do
      case $arg in
        Title:* | Priority:*) printf '%s\n' "$arg" >>"$STATE_DIR/posts" ;;
      esac
    done
  '';

  check = pkgs.writeShellApplication {
    name = "phone-backup-stale-check";
    runtimeInputs = [
      curl
      pkgs.coreutils
    ];
    text = builtins.readFile ../../home/files/scripts/phone-backup-stale-check.sh;
  };
in
pkgs.runCommand "phone-backup-stale-check-tests" { } ''
  set -euo pipefail
  export STATE_DIR=$PWD/state NTFY_TOKEN_FILE=$PWD/token NTFY_TOPIC_URL=http://ntfy.invalid/t NTFY_TAGS=t
  echo token >"$NTFY_TOKEN_FILE"
  run() { rm -f "$STATE_DIR/posts"; ${pkgs.lib.getExe check}; }
  ago() { echo $(($(date +%s) - $1 * 86400)) >"$STATE_DIR/$2"; }
  posted() { cat "$STATE_DIR/posts" 2>/dev/null | tr '\n' ' '; }

  run
  [ -s "$STATE_DIR/first-seen" ] || { echo "the first run must stamp first-seen" >&2; exit 1; }
  [ -z "$(posted)" ] || { echo "a fresh install posted: $(posted)" >&2; exit 1; }

  ago 6 last-success
  run
  [ -z "$(posted)" ] || { echo "a 6-day-old backup posted: $(posted)" >&2; exit 1; }

  # Away: not seen since the last backup.
  ago 8 last-success
  ago 9 last-seen
  run
  [ "$(posted)" = "Title: Phone away: backup waiting Priority: low " ] ||
    { echo "an absent phone posted: $(posted)" >&2; exit 1; }

  # Here, but no backup since.
  ago 2 last-seen
  run
  [ "$(posted)" = "Title: Phone backup is stale Priority: high " ] ||
    { echo "a phone seen 2 days ago posted: $(posted)" >&2; exit 1; }

  # Never backed up, never seen: away; seen once: a fault.
  rm "$STATE_DIR/last-success" "$STATE_DIR/last-seen"
  ago 8 first-seen
  run
  [ "$(posted)" = "Title: Phone away: backup waiting Priority: low " ] ||
    { echo "a never-seen phone posted: $(posted)" >&2; exit 1; }
  ago 1 last-seen
  run
  [ "$(posted)" = "Title: Phone backup is stale Priority: high " ] ||
    { echo "a never-backed-up but seen phone posted: $(posted)" >&2; exit 1; }

  touch $out
''
