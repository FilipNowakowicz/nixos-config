#!/usr/bin/env bash
# Regression from .agents/learning/candidates/archive/2026-11-07-blacklisted-module-loader-needs-boot-trigger.yml
set -euo pipefail
checks=(lib-invariants invariants-main invariants-main-ci)

# validate.sh light builds every check it lists here itself. Make sure these are
# among them, rather than evaluate both of main's systems once more.
if [[ -n ${LIGHT_CHECKS:-} ]]; then
  for check in "${checks[@]}"; do
    grep -qx -- "$check" <<<"$LIGHT_CHECKS" || {
      echo "the light checks no longer include $check" >&2
      exit 1
    }
  done
  exit 0
fi

nix build --no-link "${checks[@]/#/.#checks.x86_64-linux.}"
