# shellcheck shell=bash
# While a Claude Code session is working (it then holds its own `idle` block
# inhibitor) and the laptop is on AC, also block the lid switch, so closing
# the lid at the desk does not suspend work in progress. On battery the lid
# suspends as usual: a closed laptop should not keep running in a bag.
set -euo pipefail

interval=${AGENT_LID_GUARD_INTERVAL:-5}
supplies=${AGENT_LID_GUARD_SUPPLIES:-/sys/class/power_supply}
uid=$(id -u)
holder=

on_ac() {
  local s
  for s in "$supplies"/*; do
    [[ -r $s/type && -r $s/online ]] || continue
    [[ $(<"$s/type") == Mains && $(<"$s/online") == 1 ]] && return 0
  done
  return 1
}

# A block inhibitor on idle, taken by Claude Code for this user.
agent_working() {
  busctl --json=short call org.freedesktop.login1 /org/freedesktop/login1 \
    org.freedesktop.login1.Manager ListInhibitors 2>/dev/null |
    jq -e --argjson uid "$uid" '[.data[0][]
      | select(.[1] == "Claude Code" and .[3] == "block" and .[4] == $uid
          and (.[0] | split(":") | index("idle")))] | length > 0' >/dev/null
}

release() {
  if [[ -n $holder ]]; then
    kill "$holder" 2>/dev/null || true
    wait "$holder" 2>/dev/null || true
    holder=
    echo "released the lid"
  fi
}
trap 'release; exit 0' INT TERM

while :; do
  if on_ac && agent_working; then
    if [[ -z $holder ]] || ! kill -0 "$holder" 2>/dev/null; then
      systemd-inhibit --what=handle-lid-switch --mode=block --who="Claude Code (on AC)" \
        --why="A session is working; the lid suspends again on battery or when it stops" \
        sleep infinity &
      holder=$!
      echo "holding the lid"
    fi
  else
    release
  fi
  sleep "$interval" &
  wait $! || true
done
