# shellcheck shell=bash
# On battery with the lid closed, main suspends within a bounded time whatever
# idle inhibitors are held (Claude Code sessions, Agent Desktop, media).
#
# logind alone does not guarantee it: any lid block held
# when the lid closes (Keep awake, left on both nights of 18-20 Dec) keeps the
# machine up, IdleAction never fires while any idle lock is held, and
# UPower's critical action fires once, when the battery crosses its action
# level. On 2026-12-19 that suspend woke again within seconds (07:42), lid
# still shut, and nothing suspended it again before the battery ran flat.
#
# Every interval, with the lid closed and no AC:
#   - battery at or below the floor: suspend, whatever is held;
#   - a lid block other than the agent's own (quiet-shell's Keep awake, a
#     Sunshine stream, a hand-run systemd-inhibit) or an external display
#     (docked): an explicit wish to stay up, kept until the floor;
#   - a sleep block (a switch in progress): wait for it, until the floor;
#   - otherwise suspend once the lid has been closed on battery for the grace.
# After a suspend the grace starts again, so a machine that wakes with the lid
# still shut is suspended again a grace later instead of draining.
set -euo pipefail

interval=${LID_BATTERY_INTERVAL:-15}
grace=${LID_BATTERY_GRACE:-120}
floor=${LID_BATTERY_FLOOR:-10}
supplies=${LID_BATTERY_SUPPLIES:-/sys/class/power_supply}
# Tests stop after this many checks; 0 runs forever.
ticks=${LID_BATTERY_TICKS:-0}
# The agent's lid block lifts on battery by itself; it never means "stay up".
agent_holder="Claude Code (on AC)"

on_ac() {
  local s
  for s in "$supplies"/*; do
    [[ -r $s/type && -r $s/online ]] || continue
    [[ $(<"$s/type") == Mains && $(<"$s/online") == 1 ]] && return 0
  done
  return 1
}

# The lowest battery charge in percent, or 100 when none reports one.
battery() {
  local s level=100 c
  for s in "$supplies"/*; do
    [[ -r $s/type && -r $s/capacity ]] || continue
    [[ $(<"$s/type") == Battery ]] || continue
    c=$(<"$s/capacity")
    ((c < level)) && level=$c
  done
  echo "$level"
}

manager() {
  busctl --json=short "$1" org.freedesktop.login1 /org/freedesktop/login1 \
    org.freedesktop.login1.Manager "${@:2}"
}

flag() {
  [[ $(manager get-property "$1" 2>/dev/null | jq -r .data) == true ]]
}

# Block inhibitors on $1 (a `what`), leaving out those whose holder is $2.
blocked() {
  manager call ListInhibitors 2>/dev/null |
    jq -e --arg what "$1" --arg skip "${2-}" '[.data[0][]
      | select(.[3] == "block" and .[1] != $skip
          and (.[0] | split(":") | index($what)))] | length > 0' >/dev/null
}

closed_since=
held=
n=0
while :; do
  now=$(date +%s)
  if on_ac || ! flag LidClosed; then
    closed_since=
    held=
  else
    : "${closed_since:=$now}"
    level=$(battery)
    reason=
    if ((level <= floor)); then
      reason="battery at ${level}% (floor ${floor}%)"
    elif blocked handle-lid-switch "$agent_holder" || flag Docked; then
      [[ -n $held ]] || echo "lid closed on battery, kept up by a lid block or an external display until ${floor}%"
      held=1
    elif blocked sleep; then
      :
    elif ((now - closed_since >= grace)); then
      reason="lid closed on battery for $((now - closed_since))s"
    fi
    if [[ -n $reason ]]; then
      echo "suspending: $reason"
      systemctl suspend || echo "suspend failed" >&2
      closed_since=$now
      held=
    fi
  fi
  n=$((n + 1))
  ((ticks == 0 || n < ticks)) || exit 0
  sleep "$interval" &
  wait $! || true
done
