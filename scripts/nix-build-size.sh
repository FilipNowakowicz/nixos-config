#!/usr/bin/env bash
# Is a `nix build` small enough to run here instead of on gcp-builder?
#
#   scripts/nix-build-size.sh [nix build arguments...]
#
# Exits 0 and prints "small: ..." when it is, 1 and "large: ..." when it is not,
# and 2 when it cannot tell (evaluation failed or took too long). The Bash guard
# (.claude/hooks/guard-bash.sh) asks this before sending a build to the builder.
#
# A dry run lists what is not already built or in a cache. Derivations marked
# preferLocalBuild (generated files, unit files, symlink trees: most of a config
# switch) cost nothing. Anything that needs a big-parallel, kvm or nixos-test
# machine is large on its own, and so are more than MAX_REAL other builds.
#
# NIX_BUILD_SIZE_LIST=FILE also writes the derivations that do real work there,
# one path per line.
set -uo pipefail

max_real=${NIX_BUILD_SIZE_MAX_REAL:-20}
list=${NIX_BUILD_SIZE_LIST:-/dev/null}
limit=${NIX_BUILD_SIZE_TIMEOUT:-60}

if ! dry=$(timeout "$limit" nix build --dry-run "$@" 2>&1); then
  echo "unknown: the dry run failed or took over ${limit}s"
  exit 2
fi

mapfile -t drvs < <(printf '%s\n' "$dry" |
  sed -n '/will be built:/,/will be fetched/p' | grep -o '/nix/store/[^ ]*\.drv')
if [ "${#drvs[@]}" -eq 0 ]; then
  : >"$list"
  echo "small: nothing to build"
  exit 0
fi

if ! shown=$(nix derivation show "${drvs[@]}" 2>/dev/null); then
  echo "unknown: could not read the derivations"
  exit 2
fi

# One line per derivation that does real work: "heavy NAME PATH" or "real NAME PATH".
mapfile -t real < <(jq -r '
  (.derivations // .) | to_entries[] | .value as $d
  | ($d.structuredAttrs // {}) as $sa
  | ($d.env.preferLocalBuild // $sa.preferLocalBuild // false) as $local
  | (($d.env.requiredSystemFeatures // "") | split(" ")) + ($sa.requiredSystemFeatures // []) as $features
  | if ($features | any(. == "big-parallel" or . == "kvm" or . == "nixos-test" or . == "benchmark"))
    then "heavy \($d.name) \(.key)"
    elif ($local == true or $local == "1") then empty
    else "real \($d.name) \(.key)" end' <<<"$shown")

# Newer Nix versions key derivations by file name, without the store directory.
printf '%s\n' "${real[@]}" | sed -n 's/^[^ ]* [^ ]* //p' | sed 's|^/nix/store/||; s|^|/nix/store/|' >"$list"

heavy=$(printf '%s\n' "${real[@]}" | sed -n 's/^heavy \([^ ]*\).*/\1/p' | head -3 | paste -sd, -)
if [ -n "$heavy" ]; then
  echo "large: needs a big machine for $heavy"
  exit 1
fi
if [ "${#real[@]}" -gt "$max_real" ]; then
  echo "large: ${#real[@]} derivations to build (over $max_real)"
  exit 1
fi
echo "small: ${#real[@]} of ${#drvs[@]} derivations do real work"
exit 0
