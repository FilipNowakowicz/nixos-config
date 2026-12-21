# The lid-on-battery suspend watchdog (lid-battery-suspend.sh). `tools`
# supplies busctl and systemctl; hosts/main/checks.nix
# (lid-battery-suspend-behaviour) passes stubs.
{
  pkgs,
  tools ? [ pkgs.systemd ],
}:
pkgs.writeShellApplication {
  name = "lid-battery-suspend";
  runtimeInputs = tools ++ [
    pkgs.coreutils
    pkgs.jq
  ];
  text = builtins.readFile ./lid-battery-suspend.sh;
}
