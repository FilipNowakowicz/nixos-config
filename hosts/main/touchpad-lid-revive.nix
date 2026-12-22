# The lid-open touchpad fix (touchpad-lid-revive.sh). `tools` supplies gdbus;
# hosts/main/checks.nix (touchpad-lid-revive-behaviour) passes a stub.
{
  pkgs,
  tools ? [ pkgs.glib ],
}:
pkgs.writeShellApplication {
  name = "touchpad-lid-revive";
  runtimeInputs = tools ++ [
    pkgs.coreutils
    pkgs.gawk
  ];
  text = builtins.readFile ./touchpad-lid-revive.sh;
}
