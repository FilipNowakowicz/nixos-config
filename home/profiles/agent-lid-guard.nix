# Closing the lid does not suspend main while a Claude Code session is working
# and main is on AC (home/files/scripts/agent-lid-guard.sh). Claude Code's own
# inhibitor covers idle only, so without this a lid closed at the desk
# suspended work in progress.
{ lib, pkgs, ... }:
let
  guard = pkgs.writeShellApplication {
    name = "agent-lid-guard";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.jq
      pkgs.systemd
    ];
    text = builtins.readFile ../files/scripts/agent-lid-guard.sh;
  };
in
{
  systemd.user.services.agent-lid-guard = {
    Unit = {
      Description = "Block the lid switch while a Claude Code session works on AC";
      PartOf = [ "graphical-session.target" ];
      After = [ "graphical-session.target" ];
    };
    Service = {
      ExecStart = lib.getExe guard;
      Restart = "always";
      RestartSec = 5;
    };
    Install.WantedBy = [ "graphical-session.target" ];
  };
}
