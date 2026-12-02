# fleet-investigate (fleet-investigate.sh) with the fleet's facts filled in:
# the host registry and the host each ntfy source's alerts are about
# (lib/ntfy.nix). Shared by the ntfy subscriber and its test.
#
# kitty, claude and systemd-run come from the caller's PATH, as for an app
# launched from the desktop.
{
  pkgs,
  lib,
  repo,
  hostRegistry ? import ../../../lib/hosts.nix,
}:
let
  ntfy = import ../../../lib/ntfy.nix { inherit hostRegistry; };
in
pkgs.writeShellApplication {
  name = "fleet-investigate";
  text = ''
    repo=${lib.escapeShellArg repo}
    hosts=(${lib.escapeShellArgs (builtins.attrNames hostRegistry)})
    declare -A source_hosts=(
    ${
      lib.concatStrings (
        lib.mapAttrsToList (
          name: s: "  [${name}]=${lib.escapeShellArg (if s.host == null then "" else s.host)}\n"
        ) ntfy.sources
      )
    })
  ''
  + builtins.readFile ./fleet-investigate.sh;
}
