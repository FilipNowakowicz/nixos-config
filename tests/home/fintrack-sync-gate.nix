# The gate skips a sync within MIN_GAP_HOURS of the last one that imported
# something (fintrack's own last-sync file) and leaves the scheduled slots
# (12 hours apart), a first run and one after an offline run alone. The overview
# is published only after a run that imported something.
{
  nixpkgs,
  system,
  ...
}:
let
  pkgs = nixpkgs.legacyPackages.${system};
  systemctl = pkgs.writeShellScriptBin "systemctl" ''echo "$*" >>"$HOME/systemctl.log"'';
  gate = pkgs.writeShellApplication {
    name = "fintrack-sync-gate";
    runtimeInputs = [
      pkgs.coreutils
      systemctl
    ];
    text = builtins.readFile ../../home/files/scripts/fintrack-sync-gate.sh;
  };
in
pkgs.runCommand "fintrack-sync-gate-tests" { } ''
  set -euo pipefail
  export HOME=$PWD MIN_GAP_HOURS=6 RUNTIME_DIRECTORY=$PWD/run
  mkdir -p "$RUNTIME_DIRECTORY" .local/share/fintrack/state
  g=${pkgs.lib.getExe gate}
  stamp=$HOME/.local/share/fintrack/state/last-sync

  goes_ahead() { $g check || { echo "$1: must go ahead" >&2; exit 1; }; }
  skipped() {
    status=0; $g check >/dev/null || status=$?
    [ "$status" = 1 ] || { echo "$1: exited $status, not 1" >&2; exit 1; }
  }
  published() { # what $1 = yes|no
    rm -f systemctl.log
    $g publish || { echo "$2: publish failed" >&2; exit 1; }
    got=no; [ ! -e systemctl.log ] || got=yes
    [ "$got" = "$1" ] || { echo "$2: published: $got, want $1" >&2; exit 1; }
  }

  goes_ahead "no file (a first run, or a fintrack that does not write it)"
  published no "a run that wrote no file"

  # An import, whether the run exited 0 or 75 with another bank down.
  goes_ahead "a first run"
  sleep 0.05; touch "$stamp"
  published yes "a run that imported"
  grep -qx -- '--user start --no-block fintrack-publish.service' systemctl.log
  skipped "right after an import"

  touch -d '1 hour ago' "$stamp"
  skipped "1h after an import"
  touch -d '7 hours ago' "$stamp"
  goes_ahead "7h after an import"

  # Offline at 15:00: exit 75, the file stays old. The 19:00 slot still runs.
  published no "an offline run"
  goes_ahead "the slot after an offline run"

  status=0; $g bogus 2>/dev/null || status=$?
  [ "$status" = 2 ] || { echo "a bad argument exited $status, not 2" >&2; exit 1; }

  touch $out
''
