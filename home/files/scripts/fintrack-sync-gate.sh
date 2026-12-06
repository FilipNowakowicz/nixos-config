# shellcheck shell=bash
# Keep fintrack-sync inside the bank's daily call budget. A timer that
# catches up after the laptop was off (Persistent=true) can fire shortly before
# the next scheduled slot; two syncs back to back would spend twice the calls.
#
#   check  exit 1 (the unit is skipped, not failed) when a sync succeeded
#          within $MIN_GAP_HOURS; the scheduled slots are 12 hours apart, so
#          they are never held back
#   done   record a successful sync
#
# Only success is recorded, so a failed run can be retried by hand.
stamp=${XDG_STATE_HOME:-$HOME/.local/state}/fintrack-sync/last-success

case ${1:?usage: fintrack-sync-gate check|done} in
check)
  [[ -e $stamp ]] || exit 0
  age=$(($(date +%s) - $(stat -c %Y "$stamp")))
  if ((age < MIN_GAP_HOURS * 3600)); then
    echo "fintrack-sync: last success ${age}s ago, under ${MIN_GAP_HOURS}h; skipping"
    exit 1
  fi
  ;;
done)
  mkdir -p "$(dirname "$stamp")"
  touch "$stamp"
  ;;
*)
  echo "usage: fintrack-sync-gate check|done" >&2
  exit 2
  ;;
esac
