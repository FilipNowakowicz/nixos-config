# status.py is the only reader of system state, so check it against the same faked
# commands the acceptance suite uses, including every tool being absent.
{
  nixpkgs,
  system,
  ...
}:
let
  pkgs = nixpkgs.legacyPackages.${system};
in
pkgs.runCommand "quiet-shell-status-tests"
  {
    nativeBuildInputs = [ pkgs.python3 ];
  }
  ''
    python3 ${./quiet-shell-status.py} \
      ${../../packages/quiet-shell/shell/scripts}/status.py \
      ${../quiet-shell/fakes/fake.py} \
      ${../../packages/quiet-shell/shell/scripts/location.py} \
      ${../../packages/quiet-shell/shell/scripts/buds.py} \
      ${../../packages/quiet-shell/shell/scripts/agenda.py}
    python3 ${./quiet-shell-hidpp.py} ${../../packages/quiet-shell/shell/scripts}/hidpp.py
    python3 ${./quiet-shell-agents.py} ${../../packages/quiet-shell/shell/scripts/agents.py}
    python3 ${./quiet-shell-caption.py} ${../../packages/quiet-shell/shell/scripts}/caption.py
    python3 ${./quiet-shell-resume.py} ${../../packages/quiet-shell/shell/scripts}/resume.py ${./quiet-shell-resume-screens}
    python3 ${./quiet-shell-phone.py} ${../../packages/quiet-shell/shell/scripts/phone.py}
    python3 ${./quiet-shell-screenshot.py} ${../../packages/quiet-shell/shell/scripts/screenshot.py}
    python3 ${./quiet-shell-spotify.py} ${../../packages/quiet-shell/shell/scripts}/spotify.py ${../quiet-shell/fakes}
    touch $out
  ''
