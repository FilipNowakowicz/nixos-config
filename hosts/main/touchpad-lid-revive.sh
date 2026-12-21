# shellcheck shell=bash
# On each real lid open: cycle the EC's touchpad switch, then rebind the
# touchpad's driver so the kernel sets the touchpad up again. Why both, and why
# only on a real open: see touchpad.nix.
set -euo pipefail

attr=${TOUCHPAD_EC_SWITCH:-/sys/bus/platform/devices/VPC2004:00/touchpad}
driver=${TOUCHPAD_DRIVER:-/sys/bus/i2c/drivers/i2c_hid_acpi}
interrupts=${TOUCHPAD_INTERRUPTS:-/proc/interrupts}
device=i2c-MSFT0001:00
irq=MSFT0001:00
# Tests set these to 0.
settle=${TOUCHPAD_SETTLE:-2}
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

# Log how long the touchpad takes to raise its first interrupt.
watch_recovery() {
  local start=$SECONDS pad kbd now
  pad=$(irqs "$irq")
  kbd=$(irqs i8042)
  while ((SECONDS - start < watch)); do
    sleep 1
    now=$(irqs "$irq")
    if [[ $now != "$pad" ]]; then
      echo "touchpad: first interrupt $((SECONDS - start))s after the cycle ($((now - pad)) in that second; keyboard interrupts meanwhile: $(($(irqs i8042) - kbd)))"
      return
    fi
  done
  echo "touchpad: no interrupt for $((watch / 60)) min after the cycle (keyboard interrupts meanwhile: $(($(irqs i8042) - kbd)))"
}

rebind() {
  local _
  if [[ -e $driver/$device ]]; then
    echo "$device" >"$driver/unbind" || true
  fi
  # A failed bind would leave no touchpad at all, so try a few times.
  for _ in 1 2 3 4 5; do
    if echo "$device" >"$driver/bind" && [[ -e $driver/$device ]]; then
      return 0
    fi
    sleep "$pause"
  done
  return 1
}

revive() {
  if [[ ! -w $attr ]]; then
    echo "lid opened: $attr missing, is touchpad_ctrl_via_ec set?" >&2
    return
  fi
  echo 0 >"$attr"
  sleep "$pause"
  echo 1 >"$attr"
  sleep "$pause"
  if rebind; then
    echo "lid opened: cycled the touchpad and rebound its driver"
  else
    echo "lid opened: cycled the touchpad, but its driver did not bind again" >&2
  fi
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
      # Let the EC's own "on" land first.
      sleep "$settle"
      # Shut again meanwhile: its own signal is next, and the next open acts.
      if lid_closed; then continue; fi
      closed=
      revive
      stop_watch
      watch_recovery &
      watcher=$!
      ;;
    esac
  done
