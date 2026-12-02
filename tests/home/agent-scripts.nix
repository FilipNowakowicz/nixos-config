# The cross-project agent tooling's scripts, against fake session stores and
# fake repos: the learning digest (.agents/learning/scripts/digest.py) and the
# repo-status skill (home/files/agents/skills/repo-status/status.py).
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
    python3 ${./agent-learning-digest.py} ${../../.agents/learning/scripts/digest.py}
    python3 ${./repo-status.py} ${../../home/files/agents/skills/repo-status/status.py}
    touch $out
  ''
