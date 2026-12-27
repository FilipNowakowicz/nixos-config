#!/usr/bin/env bash
# The names of the checks that failed in a builder log, for the failure message:
# "light, homeserver-gcp-smoke (disk full)". Prints only [a-z0-9-] names and that
# fixed text, since the message goes to a public ntfy topic.
#
# usage: failed-checks.sh LOG
set -euo pipefail
names=$(sed -nE 's/^FAIL ([a-z0-9-]+) \(exit [0-9]+\)$/\1/p' "$1" | awk '!seen[$0]++')
# "checks" is the deploy build's name for all of ci-builder-checks.sh.
if [[ $(grep -cv '^checks$' <<<"$names") -gt 0 ]]; then names=$(grep -v '^checks$' <<<"$names"); fi
names=${names//$'\n'/, }
if grep -qE 'No space left on device|^FAIL disk-space ' "$1"; then names+=" (disk full)"; fi
printf '%s\n' "${names# }"
