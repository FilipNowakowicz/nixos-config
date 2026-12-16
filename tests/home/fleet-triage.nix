# Fleet triage (home/profiles/fleet-triage.nix) end to end, with claude, gh,
# bwrap, curl, journalctl and systemctl stubbed (fleet-triage-test.sh): the
# sandbox's arguments and environment, the patch checks, redaction, the
# private incident and draft fix PR, dedup and recurrence, caps and budget
# reservation, the durable queue and publication retries, resolved and
# expired alerts, the sweep, lesson quarantine and replay scoring. Also checks
# the replay fixtures of real incidents are well-formed.
{
  nixpkgs,
  system,
  ...
}:
let
  pkgs = nixpkgs.legacyPackages.${system};
  inherit (nixpkgs) lib;

  src = lib.fileset.toSource {
    root = ../..;
    fileset = lib.fileset.unions [
      ../../agents/learning/scripts
      ../../home/files/fleet-triage
    ];
  };
  investigate = import ../../home/files/scripts/fleet-investigate.nix {
    inherit pkgs lib;
    repo = "/nonexistent";
  };

in
pkgs.runCommand "fleet-triage-tests"
  {
    # claude, gh, bwrap, curl, journalctl and systemctl are stubs the test
    # script writes itself.
    nativeBuildInputs = [
      pkgs.bashInteractive
      pkgs.coreutils
      pkgs.diffutils
      pkgs.findutils
      pkgs.gawk
      pkgs.git
      pkgs.gnugrep
      pkgs.gnused
      pkgs.jq
      pkgs.perl
      pkgs.util-linux
    ];
  }
  ''
    set -euo pipefail
    export ANSWER=$PWD/work/answer.json
    bash ${./fleet-triage-test.sh} ${src}/home/files/fleet-triage/triage.sh ${lib.getExe investigate}

    # Every replay fixture is a past incident with a commit to replay at, the
    # alert, the evidence of the time and the facts the cause must name.
    for f in ${src}/home/files/fleet-triage/fixtures/*.json; do
      jq -e '(.rev | test("^[0-9a-f]{40}$")) and (.item.title | length > 0) and (.item.host | length > 0)
        and (.evidence | length > 0) and (.cause | length > 0)
        and (.must_mention | length > 0 and all(.[]; length > 0))' "$f" >/dev/null ||
        { echo "FAIL: malformed fixture $f" >&2; exit 1; }
    done
    jq -e .properties ${src}/home/files/fleet-triage/prompts/schema.json >/dev/null
    touch $out
  ''
