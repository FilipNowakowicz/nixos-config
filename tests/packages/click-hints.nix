# Which controls get a click hint, over trees like the ones apps describe.
{
  nixpkgs,
  system,
  ...
}:
let
  pkgs = nixpkgs.legacyPackages.${system};
in
pkgs.runCommand "click-hints-tests"
  {
    nativeBuildInputs = [ (pkgs.python3.withPackages (p: [ p.jeepney ])) ];
  }
  ''
    python3 ${./click-hints.py} ${../../packages/click-hints/click-hints.py}
    touch $out
  ''
