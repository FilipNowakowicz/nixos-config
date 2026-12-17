# shellcheck shell=bash
# fleet: one entry point for this repository's operator scripts.
#
# Each command runs scripts/<name>.sh from the checkout you are in (a worktree
# runs its own copy), with the tools those scripts need on PATH, so they work
# from a bare shell without `nix develop`. Outside a checkout of this flake it
# uses $FLEET_REPO, or ~/nix.

usage() {
  cat <<'USAGE'
usage: fleet <command> [args...]

  rebuild [--remote|--prebuilt] [nh args]   switch this host (nh os switch),
                                            build on gcp-builder, or activate
                                            the builder's weekly closure
  validate <command> [args]                 scripts/validate.sh (`fleet validate --help`)
  doctor                                    clean-clone sanity checks
  rotate-secret <command> [args]            newline-safe sops rotation (`fleet rotate-secret --help`)
  on-builder <command...>                   run a command in a snapshot on gcp-builder
  build-size <installable...>               is a build small enough to run here?
  drift [host...]                           compare live hosts with the flake
  acl check|apply                           Tailscale policy drift, or apply it
  scan-secrets [files...]                   scan files for plaintext credentials
  provision [args]                          (re)install homeserver-gcp; runs in `nix develop`
  repo                                      print the checkout fleet acts on

Set FLEET_REPO to act on another checkout.
USAGE
}

is_fleet_repo() {
  [[ -f $1/lib/host-registry.nix && -f $1/scripts/validate.sh ]]
}

repo=
if top=$(git rev-parse --show-toplevel 2>/dev/null) && is_fleet_repo "$top"; then
  repo=$top
elif [[ -n ${FLEET_REPO:-} ]]; then
  repo=$FLEET_REPO
else
  repo=$HOME/nix
fi
if ! is_fleet_repo "$repo"; then
  echo "fleet: $repo is not a checkout of the fleet flake; set FLEET_REPO" >&2
  exit 2
fi
cd "$repo" || exit

run() { # $1=script name, rest=args
  local script=scripts/$1.sh
  shift
  exec bash "$script" "$@"
}

command=${1:-help}
shift || true
case $command in
rebuild)
  case ${1:-} in
  --remote) run rebuild-remote "${@:2}" ;;
  --prebuilt) run rebuild-prebuilt "${@:2}" ;;
  *) exec nh os switch --hostname "$(hostname)" . "$@" ;;
  esac
  ;;
validate | doctor | rotate-secret | on-builder) run "$command" "$@" ;;
build-size) run nix-build-size "$@" ;;
drift) run check-host-drift "$@" ;;
acl)
  case ${1:-} in
  check) run check-tailscale-acl-drift "${@:2}" ;;
  apply) run apply-tailscale-acl "${@:2}" ;;
  *)
    echo "usage: fleet acl check|apply" >&2
    exit 2
    ;;
  esac
  ;;
scan-secrets) run scan-plaintext-secrets "$@" ;;
# gcloud, OpenTofu and nixos-anywhere are too large to carry for a command run
# once per reinstall; the dev shell has them.
provision) exec nix develop --command bash scripts/deploy-gcp.sh "$@" ;;
repo) echo "$repo" ;;
help | -h | --help) usage ;;
*)
  echo "fleet: unknown command '$command'" >&2
  usage >&2
  exit 2
  ;;
esac
