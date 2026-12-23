# The agent setup of a workstation, as one Home Manager import: the Claude Code
# and Codex launchers, their global instructions and skills, the guards and
# usage hooks merged into their own settings files, the lid guard, the learning
# loop and fleet triage.
#
# This folder is only the Home Manager wiring. What it installs lives in
# agents/ at the repository root (agents/README.md maps it). The two are kept
# apart on purpose: learning-loop PRs that touch only agents/learning/
# auto-merge, and that must not extend to the units and secrets defined here.
{
  imports = [
    ./claude.nix
    ./codex.nix
    ./desktop.nix
    ./guards.nix
    ./instructions.nix
    ./learning.nix
    ./lid-guard.nix
    ./shell.nix
    ./skills.nix
    ./triage.nix
    ./usage.nix
  ];
}
