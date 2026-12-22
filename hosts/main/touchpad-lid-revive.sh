# shellcheck shell=bash
# On each real lid open: once the EC has switched the touchpad on by itself,
# cycle its switch once more, and log the times. Why, and why only on a real
# open: see touchpad.nix.
set -euo pipefail

attr=${TOUCHPAD_EC_SWITCH:-/sys/bus/platform/devices/VPC2004:00/touchpad}
interrupts=${TOUCHPAD_INTERRUPTS:-/proc/interrupts}
irq=MSFT0001:00
# Tests set these to 0.
step=${TOUCHPAD_STEP:-0.1}
pause=${TOUCHPAD_PAUSE:-0.5}
watch=${TOUCHPAD_WATCH:-600}

login1=(--system --dest org.freedesktop.login1 --object-path /org/freedesktop/login1)

lid_closed() {
  [[ $(gdbus call "${login1[@]}" --method org.freedesktop.DBus.Properties.Get \
    org.freedesktop.login1.Manager LidClosed 2>/dev/null) == *true* ]]
}

# Interrupts so far on the IRQ line named $1, summed over all CPUs.
irqs() {
  awk -v name="$1" '$NF == name { for (i = 2; i <= NF; i++) if ($i ~ /^[0-9]+$/) s += $i } END { print s + 0 }' "$interrupts"
}

# Tenths of a second, for the times in the log.
now() {
  local t=${EPOCHREALTIME/[.,]/}
  echo $((t / 100000))
}

# "1.4s" since the time $1.
since() {
  local d=$(($(now) - $1))
  echo "$((d / 10)).$((d % 10))s"
}

# Log how long the touchpad takes to raise its first interrupt: to 0.1 s for
# about 10 s, then to the second.
watch_recovery() {
  local start pad kbd new polls=0
  start=$(now)
  pad=$(irqs "$irq")
  kbd=$(irqs i8042)
  while (($(now) - start < watch * 10)); do
    if ((polls++ < 100)); then sleep "$step"; else sleep 1; fi
    new=$(irqs "$irq")
    if [[ $new != "$pad" ]]; then
      echo "touchpad: first interrupt $(since "$start") after the cycle (keyboard interrupts meanwhile: $(($(irqs i8042) - kbd)))"
      return
    fi
  done
  echo "touchpad: no interrupt for $((watch / 60)) min after the cycle (keyboard interrupts meanwhile: $(($(irqs i8042) - kbd)))"
}

# Wait up to about 2 s for the EC's own "on". It can switch the touchpad off
# just after the open, so the first reads do not count.
await_ec_on() {
  local i
  for ((i = 0; i < 20; i++)); do
    sleep "$step"
    if ((i >= 2)) && [[ $(cat "$attr") == 1 ]]; then return 0; fi
  done
  return 1
}

# Cycle the switch after the lid opened at $1, with the switch as described by $2.
revive() {
  echo 0 >"$attr"
  sleep "$pause"
  echo 1 >"$attr"
  echo "lid opened: EC switch $2, cycled the touchpad by $(since "$1")"
}

watcher=
stop_watch() {
  if [[ -n $watcher ]]; then kill "$watcher" 2>/dev/null || true; fi
  watcher=
}

closed=
if lid_closed; then closed=1; fi

gdbus monitor "${login1[@]}" |
  while read -r line; do
    case $line in
    *"'LidClosed': <true>"*)
      closed=1
      # The lid is shut, so silence says nothing about the touchpad.
      stop_watch
      ;;
    *"'LidClosed': <false>"*)
      # logind also sends this when any input device with buttons appears.
      [[ -n $closed ]] || continue
      opened=$(now)
      if [[ ! -w $attr ]]; then
        echo "lid opened: $attr missing, is touchpad_ctrl_via_ec set?" >&2
        closed=
        continue
      fi
      if await_ec_on; then ec=on; else ec="still off"; fi
      ec="$ec after $(since "$opened")"
      # Shut again meanwhile: its own signal is next, and the next open acts.
      if lid_closed; then continue; fi
      closed=
      revive "$opened" "$ec"
      stop_watch
      watch_recovery &
      watcher=$!
      ;;
    esac
  done
