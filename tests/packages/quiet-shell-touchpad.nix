# The touchpad key (scripts/touchpad.sh) against a stub hyprctl and EC switch.
{
  nixpkgs,
  system,
  ...
}:
let
  pkgs = nixpkgs.legacyPackages.${system};
  hyprctl = pkgs.writeShellScriptBin "hyprctl" ''
    if [ "$1" = devices ]; then
      echo '{"mice": [{"name": "a-mouse"}, {"name": "msft0001:00-touchpad"}]}'
    else
      echo "$2" >>"$CALLS"
    fi
  '';
in
pkgs.runCommand "quiet-shell-touchpad-tests"
  {
    nativeBuildInputs = [
      hyprctl
      pkgs.python3
    ];
  }
  ''
    export CALLS=$PWD/calls QUIET_TOUCHPAD_EC=$PWD/ec

    # press NAME WANT_PRINTED WANT_ENABLED ARGUMENT
    press() {
      : >calls
      got=$(sh ${../../packages/quiet-shell/shell/scripts/touchpad.sh} "$4")
      want="hl.device({name='msft0001:00-touchpad', enabled=$3})"
      [ "$got" = "$2" ] && [ "$(cat calls)" = "$want" ] ||
        { echo "$1: printed '$got' and ran '$(cat calls)'" >&2; exit 1; }
    }

    # The EC sends the key on a lid close, and may send no second one on opening.
    echo 0 >ec
    press "the EC switched the touchpad off" false true false
    press "a second key while it is off" false true true
    echo 1 >ec
    press "the EC switched it on" true true false

    rm ec
    press "off without an EC switch" false false false
    press "on without an EC switch" true true true
    touch "$out"
  ''
