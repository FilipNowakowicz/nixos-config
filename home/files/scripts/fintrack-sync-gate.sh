# shellcheck shell=bash
# Keep fintrack-sync inside the bank's daily call budget. A timer that
# catches up after the laptop was off (Persistent=true) can fire shortly before
# the next scheduled slot; two syncs back to back would spend twice the calls.
#
#   check    exit 1 (the unit is skipped, not failed) when a sync imported
#            something within $MIN_GAP_HOURS; the scheduled slots are 12 hours
#            apart, so they are never held back
#   publish  after a sync: start fintrack-publish.service if it imported
#            something
#
# fintrack rewrites $stamp in a sync that did not fail and imported at least one
# account. The exit status cannot stand in for it: an offline run and one with a
# single bank down both exit 75. Without the file, every run goes ahead.
stamp=$HOME/.local/share/fintrack/state/last-sync
started=${RUNTIME_DIRECTORY:?set by the unit}/started

case ${1:?usage: fintrack-sync-gate check|publish} in
check)
  if [[ -e $stamp ]]; then
    age=$(($(date +%s) - $(stat -c %Y "$stamp")))
    if ((age < MIN_GAP_HOURS * 3600)); then
      echo "fintrack-sync: last import ${age}s ago, under ${MIN_GAP_HOURS}h; skipping"
      exit 1
    fi
  fi
  touch "$started"
  ;;
publish)
  if [[ $stamp -nt $started ]]; then
    systemctl --user start --no-block fintrack-publish.service
  else
    echo "fintrack-sync: nothing imported; not publishing"
  fi
  ;;
*)
  echo "usage: fintrack-sync-gate check|publish" >&2
  exit 2
  ;;
esac
