# Merges nix's hook entries into a CLI's own settings file, keeping everything
# the CLI wrote there (agents/hooks/agent-settings-merge.sh).
{ pkgs }:
pkgs.writeShellApplication {
  name = "agent-settings-merge";
  runtimeInputs = [
    pkgs.coreutils
    pkgs.jq
  ];
  text = builtins.readFile ../../agents/hooks/agent-settings-merge.sh;
}
