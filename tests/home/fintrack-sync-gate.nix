# The gate skips a sync within MIN_GAP_HOURS of the last successful one and
# leaves the scheduled slots (12 hours apart) and a first run alone.
{
  nixpkgs,
  system,
  ...
}:
let
  pkgs = nixpkgs.legacyPackages.${system};
  gate = pkgs.writeShellApplication {
    name = "fintrack-sync-gate";
    runtimeInputs = [ pkgs.coreutils ];
    text = builtins.readFile ../../home/files/scripts/fintrack-sync-gate.sh;
  };
in
pkgs.runCommand "fintrack-sync-gate-tests" { } ''
  set -euo pipefail
  export HOME=$PWD XDG_STATE_HOME=$PWD/state MIN_GAP_HOURS=6
  g=${pkgs.lib.getExe gate}
  stamp=$XDG_STATE_HOME/fintrack-sync/last-success

  $g check || { echo "a first run must go ahead" >&2; exit 1; }

  $g done
  [ -e "$stamp" ]
  status=0; $g check >/dev/null || status=$?
  [ "$status" = 1 ] || { echo "a run right after a success exited $status, not 1" >&2; exit 1; }

  touch -d '5 hours ago' "$stamp"
  status=0; $g check >/dev/null || status=$?
  [ "$status" = 1 ] || { echo "a run 5h after a success exited $status, not 1" >&2; exit 1; }

  touch -d '12 hours ago' "$stamp"
  $g check || { echo "the next scheduled slot (12h later) must go ahead" >&2; exit 1; }

  status=0; $g bogus 2>/dev/null || status=$?
  [ "$status" = 2 ] || { echo "a bad argument exited $status, not 2" >&2; exit 1; }

  touch $out
''
