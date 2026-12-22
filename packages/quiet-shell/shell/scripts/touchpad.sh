#!/bin/sh
# touchpad.sh true|false: answer the touchpad key, then print the state it left
# the touchpad in (true or false).
#
# Where the laptop's EC exposes its touchpad switch, the EC has already done the
# switching, so this only reads the result and never turns the touchpad off in
# Hyprland. The EC also sends the key by itself when the lid moves, and sends
# nothing when it switches the touchpad back on, so counting presses left it
# disabled in Hyprland after some lid moves. Elsewhere the argument is
# the state to set, for this Hyprland session.
ec=${QUIET_TOUCHPAD_EC:-/sys/bus/platform/devices/VPC2004:00/touchpad}

set_touchpads() {
  hyprctl devices -j |
    python3 -c 'import json, sys; print(*[m["name"] for m in json.load(sys.stdin)["mice"] if "touchpad" in m["name"]], sep="\n")' |
    while read -r device; do
      hyprctl eval "hl.device({name='$device', enabled=$1})" >/dev/null
    done
}

if [ -r "$ec" ]; then
  # Undoes a disable left by an older shell.
  set_touchpads true
  # An unreadable switch says nothing, so do not claim the touchpad is off.
  case $(cat "$ec" 2>/dev/null) in
  0) echo false ;;
  *) echo true ;;
  esac
else
  set_touchpads "$1"
  echo "$1"
fi
