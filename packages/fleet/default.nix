# `fleet`: the repository's operator scripts behind one command, with their
# tools on PATH (fleet.sh). The scripts themselves stay in scripts/, where CI
# and the tests call them by path.
#
# Tailscale and Nix are deliberately not here: the CLIs must match the host's
# daemons, so they come from the system.
{
  lib,
  writeShellApplication,
  age,
  coreutils,
  curl,
  findutils,
  gawk,
  gh,
  git,
  gnugrep,
  gnused,
  hostname,
  jq,
  mkpasswd,
  nh,
  openssh,
  python3,
  rsync,
  sops,
  ssh-to-age,
}:
writeShellApplication {
  name = "fleet";
  runtimeInputs = [
    age
    coreutils
    curl
    findutils
    gawk
    gh
    git
    gnugrep
    gnused
    hostname
    jq
    mkpasswd
    nh
    openssh
    python3
    rsync
    sops
    ssh-to-age
  ];
  text = builtins.readFile ./fleet.sh;
  meta = {
    description = "Run this flake's operator scripts with their tools on PATH";
    mainProgram = "fleet";
    platforms = lib.platforms.linux;
  };
}
