#!/usr/bin/env bash
# shellcheck disable=SC2029,SC2154
# Run a command on gcp-builder against a copy of this checkout, so evaluation,
# builds and VM tests all use the builder's CPU and memory instead of this one.
#
#   bash scripts/on-builder.sh nix build .#packages.x86_64-linux.foo --no-link
#   bash scripts/on-builder.sh true     # just start the VM
#
# The copy has the files Git tracks, with their current contents, the same set a
# dirty Git flake evaluates. Each run gets its own directory, so runs from several
# worktrees do not interfere. Build results stay on the builder.
set -euo pipefail

CDPATH='' cd -- "$(git rev-parse --show-toplevel)"
# shellcheck source=scripts/lib/builder.sh disable=SC1091
source scripts/lib/builder.sh

if [[ $# -eq 0 ]]; then
  echo "usage: $0 <command> [args...]" >&2
  exit 2
fi

# A misspelled check, package or VM test would only fail after the VM has
# started. Ask local Nix whether the name exists (it reads names, evaluates
# nothing under them) and stop here when it does not. When local Nix cannot
# tell, leave it to the builder.
has_output() {
  [[ $(nix eval --json "$1" --apply "set: builtins.hasAttr \"$2\" set" 2>/dev/null) == true ]]
}
if [[ $1 == nix ]]; then
  for arg in "${@:2}"; do
    [[ $arg =~ ^\.#(checks\.[^.]+|packages\.[^.]+|legacyPackages\.[^.]+\.ciTests)\.([A-Za-z0-9_-]+)$ ]] || continue
    parent=".#${BASH_REMATCH[1]}" name=${BASH_REMATCH[2]}
    nix eval --json "$parent" --apply 'set: true' >/dev/null 2>&1 || continue
    has_output "$parent" "$name" && continue
    system=$(cut -d. -f2 <<<"${BASH_REMATCH[1]}")
    echo "on-builder: $arg does not exist; the builder was not started." >&2
    for other in ".#checks.$system" ".#legacyPackages.$system.ciTests" ".#packages.$system"; do
      if [[ $other != "$parent" ]] && has_output "$other" "$name"; then
        echo "  did you mean $other.$name? (VM tests are under legacyPackages.$system.ciTests)" >&2
      fi
    done
    exit 1
  done
fi

if [[ ${BUILDER_READY:-0} == 1 ]]; then
  resolve_builder_fqdn
else
  # Waiting beats failing here: there is no local fallback.
  BUILDER_QUOTA_WAIT=${BUILDER_QUOTA_WAIT:-1800} start_builder
fi

mapfile -t ssh_opts < <(builder_ssh_opts)
target="$builder_user@$builder_fqdn"
run_dir="work/run-$(date +%s)-$$"

# Runs interrupted by a lost connection cannot clean up after themselves.
ssh "${ssh_opts[@]}" "$target" \
  "mkdir -p '$run_dir' && find work -mindepth 1 -maxdepth 1 -name 'run-*' -mmin +1440 -exec rm -rf {} +"

git ls-files -z --cached |
  rsync -a --from0 --files-from=- --ignore-missing-args \
    -e "ssh ${ssh_opts[*]}" ./ "$target:$run_dir/"

printf -v remote_command '%q ' "$@"
ssh "${ssh_opts[@]}" "$target" \
  "cd '$run_dir' && ON_BUILDER=1 $remote_command; rc=\$?; cd && rm -rf '$run_dir'; exit \$rc"
