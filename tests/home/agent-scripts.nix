# The cross-project agent tooling's scripts, against fake session stores and
# fake repos: the learning digest (agents/learning/scripts/digest.py) and the
# repo-status skill (agents/skills/repo-status/status.py), and the builder
# subagent's report check (agents/hooks/builder-report-check.py). Also this repo's
# .agents/scripts/ci-failure, against made-up CI logs.
{
  nixpkgs,
  system,
  ...
}:
let
  pkgs = nixpkgs.legacyPackages.${system};
in
pkgs.runCommand "agent-scripts-tests"
  {
    nativeBuildInputs = [
      pkgs.python3
      pkgs.git
    ];
  }
  ''
    export HOME=$TMPDIR
    python3 ${./agent-learning-digest.py} ${../../agents/learning/scripts/digest.py}
    python3 ${./repo-status.py} ${../../agents/skills/repo-status/status.py}
    python3 ${./builder-report-check.py} ${../../agents/hooks/builder-report-check.py}
    python3 ${./ci-failure.py} ${../../.agents/scripts/ci-failure}
    touch $out
  ''
