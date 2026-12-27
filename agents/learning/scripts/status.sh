#!/usr/bin/env bash
# runtime.sh (sourced below) sets the shared paths: repo, state, inbox, ...
# shellcheck disable=SC1091,SC2154
# How the learning loop is doing: the queue, the last runs and what they cost,
# and when the next run is due. Read-only.
#
# usage: status.sh [N]   (N: how many recent runs to list, default 10)
set -euo pipefail

script_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source-path=SCRIPTDIR source=runtime.sh
. "$script_dir/runtime.sh"

count() { grep -l "^status:[[:space:]]*$1" "$inbox"/*.yml 2>/dev/null | wc -l; }
since() { # epoch -> "N days ago" / "never"
  local t
  t=$(cat "$1" 2>/dev/null) || {
    echo never
    return
  }
  echo "$((($(date +%s) - t) / 3600))h ago"
}

echo "Queue: $(count open) open, $(count deferred) deferred, $(reviewable | wc -l) reviewable now"
echo "Last mined $(since "$state/last-mined"), last reviewed $(since "$state/last-reviewed")"
# Fleet triage proposes lessons too, but they never enter the inbox: a person
# decides. Names only, since the text is a model's and unreviewed.
lessons=${XDG_STATE_HOME:-$HOME/.local/state}/fleet-triage/lessons
unread=$(find "$lessons" -maxdepth 1 -name '*.yml' -printf '  %f\n' 2>/dev/null | sort || true)
if [[ -n $unread ]]; then
  echo "Fleet triage lessons nobody has read: $(wc -l <<<"$unread") in $lessons (when done, move to read/ there)"
  echo "$unread"
fi
echo "Review gate: $(bash "$script_dir/review.sh" --plan 2>&1 | head -1 | sed 's/^agent-learning: //')"

if [[ -s $metrics ]]; then
  echo
  echo "Recent runs (newest last):"
  tail -n "${1:-10}" "$metrics" | jq -r '
    (.at | strftime("%m-%d %H:%M")) + "  " +
    (if .kind == "review" then
      "review b\(.batch): \(.candidates) candidates -> \(.decisions | to_entries | map("\(.value) \(.key)") | join(", "))" +
      (if .pr then "  \(.pr)" else "" end)
    else
      "\(.kind) (\(.agent // "-")): \(.sessions // "-") sessions, \((.prompt_bytes // .digest_bytes // 0) / 1024 | floor) KB prompt, \(.filed // .proposed // 0) filed"
    end) +
    "  [\(.tokens_in // "?") in / \(.tokens_out // "?") out tokens" +
    (if .cost_usd then ", $\(.cost_usd * 100 | round / 100)" else "" end) + ", \(.seconds)s]"'
fi

if command -v systemctl >/dev/null; then
  echo
  systemctl --user list-timers --all --no-pager 2>/dev/null | grep -E 'NEXT|agent-learning' || true
fi
