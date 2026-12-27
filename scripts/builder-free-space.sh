#!/usr/bin/env bash
# Runs on the builder before CI checks or a deploy build: make room now, or stop
# with a clear reason. Nix's own limit (min-free, 10 GiB) only starts collecting
# when builds have nearly filled the disk, and they go on writing meanwhile: on
# 2026-12-26 a deploy ran out of space during that collection.
set -euo pipefail

want_gib=${BUILDER_WANT_FREE_GIB:-25} # below this, collect up to it
need_gib=${BUILDER_NEED_FREE_GIB:-10} # still below this afterwards, stop

free_gib() { df --output=avail -B1G /nix/store | tail -n 1 | tr -d ' '; }

free=$(free_gib)
if ((free < want_gib)); then
  echo "builder disk: $free GiB free, collecting garbage up to $want_gib GiB"
  # Another run may hold the collector lock; checks can start without this one.
  timeout 900 nix store gc --max "$(((want_gib - free) * 1024 * 1024 * 1024))" >/dev/null 2>&1 ||
    echo "builder disk: the collection did not finish" >&2
  free=$(free_gib)
fi
echo "builder disk: $free GiB free"
if ((free < need_gib)); then
  echo "FAIL disk-space (exit 1)"
  echo "Only $free GiB is free on the builder and collecting garbage freed no more; $need_gib GiB is needed." >&2
  echo "Look for what holds it: /tmp, ~/.local/state/ci-results and nix-store --gc --print-roots." >&2
  exit 1
fi
