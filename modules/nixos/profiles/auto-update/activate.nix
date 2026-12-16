# The one way a built system becomes the running or the next-boot system:
# point the system profile at it, then run its switch-to-configuration.
# nixos-switch-main (hosts/main/agent-maintenance.nix) and nixos-auto-update
# both activate through this, so a hand switch and an automatic one can
# never interleave their profile and bootloader writes.
#
#   nixos-activate [--expect-current PATH] TOPLEVEL switch|boot
#
# --expect-current makes it refuse, with exit status 75 and nothing changed,
# when the running system is no longer PATH: someone switched by hand after
# the caller decided what to do.
{ pkgs }:
pkgs.writeShellApplication {
  name = "nixos-activate";
  runtimeInputs = [
    pkgs.coreutils
    pkgs.nix
    pkgs.util-linux
  ];
  text = ''
    expect=
    if [[ ''${1:-} == --expect-current ]]; then
      expect=''${2:?--expect-current takes a path}
      shift 2
    fi
    if [[ $# -ne 2 || ! $2 =~ ^(switch|boot)$ ]]; then
      echo "usage: nixos-activate [--expect-current PATH] TOPLEVEL switch|boot" >&2
      exit 2
    fi
    toplevel=$1 action=$2
    if [[ ! -x $toplevel/bin/switch-to-configuration ]]; then
      echo "nixos-activate: $toplevel is not a NixOS system" >&2
      exit 2
    fi

    # Held through switch-to-configuration, which inherits the descriptor.
    exec 9>/run/nixos-activate.lock
    flock 9
    if [[ -n $expect && $(readlink -f /run/current-system) != "$expect" ]]; then
      echo "nixos-activate: the running system changed; not activating $toplevel" >&2
      exit 75
    fi
    nix-env --profile /nix/var/nix/profiles/system --set "$toplevel"
    exec "$toplevel/bin/switch-to-configuration" "$action"
  '';
}
