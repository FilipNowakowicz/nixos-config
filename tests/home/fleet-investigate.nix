# The Investigate button: offered on firing alerts and failures only, about the
# right host, and a click starts kitty running claude with that host's runbook,
# in a unit of its own.
{
  nixpkgs,
  system,
  ...
}:
let
  pkgs = nixpkgs.legacyPackages.${system};
  inherit (nixpkgs) lib;

  # A checkout with a runbook for homeserver-gcp only.
  checkout = pkgs.writeTextDir "hosts/homeserver-gcp/CLAUDE.md" "runbook";
  investigate = import ../../home/files/scripts/fleet-investigate.nix {
    inherit pkgs lib;
    repo = toString checkout;
  };
  # Records what it was asked to run instead of starting a terminal.
  systemdRun = pkgs.writeShellScriptBin "systemd-run" ''
    printf '%s\0' "$@" >"$CALLS"
  '';
in
pkgs.runCommand "fleet-investigate-tests"
  {
    nativeBuildInputs = [
      investigate
      systemdRun
    ];
  }
  ''
    set -euo pipefail
    offers() { # $1=expected host or "none", then source priority title
      local want=$1 got
      shift
      got=$(fleet-investigate offer "$@") || got=none
      if [[ $got != "$want" ]]; then
        echo "FAIL: offer $* -> '$got', want '$want'" >&2
        exit 1
      fi
    }
    # Firing alerts: the host the title names, else the source's.
    offers homeserver-gcp homeserver 3 "[FIRING] DiskAlmostFull on homeserver-gcp"
    offers gcp-builder homeserver 5 "[FIRING] NodeDown on gcp-builder:9100"
    offers homeserver-gcp homeserver 4 "[FIRING] BackupStale on the fleet"
    # Unit failures (high priority) name their host.
    offers main system 4 "restic-backups-local failed on main"
    offers gcp-builder builder 4 "Prebuild failed"
    offers homeserver-gcp deploys 4 "Homeserver deploy failed"
    # "main" inside another word is not the host.
    offers homeserver-gcp homeserver 5 "[FIRING] Domain expiry on mainframe"
    # No button: resolved alerts, normal reports, job results, unknown sources.
    offers none homeserver 2 "[RESOLVED] DiskAlmostFull on homeserver-gcp"
    offers none agents 3 "Learning review: 2 promoted"
    offers none on-worker 5 "job failed on gcp-builder"
    offers none nonsense 5 "[FIRING] x"

    # The prompt carries the alert and points at the host's runbook, or the
    # repo's CLAUDE.md for a host without one.
    prompt=$(fleet-investigate prompt homeserver-gcp Homeserver "[FIRING] DiskAlmostFull" "Disk 95% full")
    for want in "[FIRING] DiskAlmostFull" "Disk 95% full" "hosts/homeserver-gcp/CLAUDE.md" "Do not change"; do
      grep -qF -- "$want" <<<"$prompt" || { echo "FAIL: prompt lacks $want" >&2; exit 1; }
    done
    fleet-investigate prompt main System "x failed on main" "" | grep -qF "Read CLAUDE.md" ||
      { echo "FAIL: no fallback to CLAUDE.md" >&2; exit 1; }

    # A click: a transient user unit running kitty in the repo with claude.
    export CALLS=$PWD/calls
    fleet-investigate open homeserver-gcp Homeserver "[FIRING] DiskAlmostFull" "Disk 95% full"
    mapfile -d "" args <"$CALLS"
    [[ ''${args[0]} == --user && ''${args[3]} == -- && ''${args[4]} == kitty ]] ||
      { echo "FAIL: systemd-run args: ''${args[*]}" >&2; exit 1; }
    [[ ''${args[5]} == --directory && ''${args[6]} == ${checkout} ]] ||
      { echo "FAIL: kitty not started in the repo: ''${args[*]}" >&2; exit 1; }
    [[ ''${args[9]} == claude && ''${args[10]} == "$prompt" ]] ||
      { echo "FAIL: claude not given the prompt: ''${args[*]}" >&2; exit 1; }

    touch $out
  ''
