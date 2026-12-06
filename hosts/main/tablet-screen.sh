#!/bin/bash
# Run by Sunshine as the prep and undo commands of its streaming apps
# (hosts/main/tablet-streaming.nix), and by hand to recover.
#
#   tablet-screen awake    hold off lid and idle suspend while a stream runs
#   tablet-screen on       give the stream a display of its own, sized to the
#                          client, and mirror the laptop screen onto it
#   tablet-screen off      remove that display and let the laptop have its
#                          screens back; also drops the suspend inhibitor
#   tablet-screen watch    run by `on` as a unit of its own: give the laptop
#                          its screens back once no client has been connected
#                          for a while, or when the laptop wakes without one
#
# `on` reads the client's mode from Sunshine's SUNSHINE_CLIENT_WIDTH,
# SUNSHINE_CLIENT_HEIGHT and SUNSHINE_CLIENT_FPS.

set -euo pipefail

output=TABLET
inhibitor=tablet-stream-inhibit.service
watcher=tablet-screen-watch.service
# How long a left stream (Moonlight in the background, the tablet asleep)
# keeps the tablet layout before the laptop gets its screens back.
grace=${TABLET_SCREEN_GRACE:-300}

eval_lua() {
  local reply
  reply=$(hyprctl eval "$1")
  [[ $reply == ok ]] || {
    echo "tablet-screen: hyprctl eval '$1': $reply" >&2
    return 1
  }
}

has_output() {
  hyprctl -j monitors all | jq -e --arg name "$output" 'any(.[]; .name == $name)' >/dev/null
}

# The largest scale Hyprland accepts exactly (whole logical pixels both ways)
# whose logical height is closest to the laptop's 1080, so windows look about
# the size they do on the laptop. Ties go to the smaller scale.
pick_scale() {
  local width=$1 height=$2
  jq -rn --argjson w "$width" --argjson h "$height" '
    [1, 1.25, 1.5, 1.6, 1.75, 2, 2.25, 2.5, 3]
    | map(select((($w / .) | floor) == ($w / .) and (($h / .) | floor) == ($h / .)))
    | min_by((($h / .) - 1080) | fabs)'
}

awake() {
  systemctl --user is-active --quiet "$inhibitor" && return
  systemd-run --user --quiet --collect --unit="$inhibitor" \
    systemd-inhibit --what=handle-lid-switch:idle --who=Sunshine \
    --why="Streaming to a tablet" sleep infinity
}

on() {
  local width=${SUNSHINE_CLIENT_WIDTH:-2800} height=${SUNSHINE_CLIENT_HEIGHT:-1752}
  local fps=${SUNSHINE_CLIENT_FPS:-60} scale others other workspace current
  scale=$(pick_scale "$width" "$height")
  # The new output opens a workspace of its own; come back to this one.
  current=$(hyprctl -j monitors | jq -r 'first(.[] | select(.focused)) | .activeWorkspace.id')

  if ! has_output; then
    hyprctl output create headless "$output" >/dev/null
    for _ in $(seq 1 20); do
      has_output && break
      sleep 0.1
    done
    has_output || {
      echo "tablet-screen: Hyprland did not create $output" >&2
      return 1
    }
  fi

  # Every other screen shows the tablet's picture, so the desktop is one
  # display: touch and the absolute pointer land where the tablet shows them,
  # and the laptop screen still shows what is going on. Mirror them first, so
  # TABLET can take 0x0 without overlapping them.
  others=$(hyprctl -j monitors | jq -r --arg name "$output" '.[] | select(.name != $name) | .name')
  for other in $others; do
    eval_lua "hl.monitor({output='$other',mode='preferred',position='auto',scale=1,mirror='$output'})"
  done
  eval_lua "hl.monitor({output='$output',mode='${width}x${height}@${fps}',position='0x0',scale=$scale})"

  for workspace in $(seq 1 10); do
    hyprctl dispatch "hl.dsp.workspace.move({workspace=${workspace},monitor='$output'})" >/dev/null
  done
  hyprctl dispatch "hl.dsp.focus({monitor='$output'})" >/dev/null
  if [[ $current =~ ^[0-9]+$ ]]; then
    hyprctl dispatch "hl.dsp.focus({workspace=$current})" >/dev/null
  fi

  systemctl --user is-active --quiet "$watcher" ||
    systemd-run --user --quiet --collect --unit="$watcher" "$(readlink -f "$0")" watch
}

off() {
  local workspace others other
  if has_output; then
    workspace=$(hyprctl -j monitors | jq -r --arg name "$output" '.[] | select(.name == $name) | .activeWorkspace.id')

    # Unmirror the other screens before TABLET goes. Removing the only screen
    # in the layout while the rest mirror it leaves Hyprland with no monitor
    # at all: it enters its "unsafe state" and keeps no focused monitor
    # afterwards, so workspace keys stop working.
    others=$(hyprctl -j monitors all | jq -r --arg name "$output" '.[] | select(.name != $name) | .name')
    for other in $others; do
      # A rule without `mirror` keeps the old one; it has to be cleared.
      eval_lua "hl.monitor({output='$other',mode='preferred',position='auto',scale=1,mirror=''})"
    done
    for _ in $(seq 1 30); do
      hyprctl -j monitors | jq -e --arg name "$output" \
        'any(.[]; .name != $name and .mirrorOf == "none")' >/dev/null && break
      sleep 0.1
    done

    # Removing the output fires Hyprland's monitor.removed hook, which runs
    # hypr-display-mode: it applies the laptop (or dock) screen policy again
    # and moves the workspaces onto them.
    hyprctl output remove "$output" >/dev/null

    # The hook's workspace moves leave an empty workspace in front; once it
    # is done (it holds this lock while it works), show the one in use again.
    local lock="${XDG_RUNTIME_DIR:-/tmp}/hypr-display-mode.lock"
    for _ in $(seq 1 20); do
      flock -n "$lock" true || break
      sleep 0.1
    done
    flock -w 20 "$lock" true || true
    if [[ $workspace =~ ^[0-9]+$ ]]; then
      hyprctl dispatch "hl.dsp.focus({workspace=$workspace})" >/dev/null
    fi
  fi
  systemctl --user stop "$inhibitor" 2>/dev/null || true
  # Last: when the watcher itself runs this, stopping its unit ends it.
  systemctl --user stop --no-block "$watcher" 2>/dev/null || true
}

# While the laptop mirrors TABLET, Hyprland redraws the laptop screen only
# when TABLET draws, and it never brings a mirror back on its own: after the
# lid has been shut or the laptop has slept with the stream left (not quit),
# the laptop screen stays black until `off` sets it up again. So `off` once
# the stream has been left for $grace seconds, and at once when the laptop
# wakes or its lid opens with no client connected.
watch() {
  local connected=1 since=$SECONDS line status
  # Two event streams that sleep until something happens: Sunshine's client
  # connects (only those lines; its log is chatty while streaming) and
  # logind's lid and sleep signals. The read timeout checks the grace period
  # without a timer process of its own.
  {
    journalctl --user --unit=sunshine --follow --lines=0 --output=cat \
      --grep='CLIENT (DIS)?CONNECTED' &
    gdbus monitor --system --dest org.freedesktop.login1 \
      --object-path /org/freedesktop/login1 &
    wait
  } | while :; do
    if read -r -t 30 line; then
      :
    else
      status=$?
      ((status > 128)) || return 0 # both streams ended
      line=
    fi
    case $line in
    *"CLIENT CONNECTED"*) connected=1 ;;
    *"CLIENT DISCONNECTED"*)
      connected=0
      since=$SECONDS
      ;;
    *"'LidClosed': <false>"* | *"PrepareForSleep (false"*)
      if ((! connected)); then
        # Let Hyprland finish its own resume first.
        sleep 2
        echo "tablet-screen: the laptop woke with no client; giving it its screens back" >&2
        off || systemctl --user stop --no-block "$watcher"
        return
      fi
      ;;
    esac
    if ((! connected && SECONDS - since >= grace)); then
      echo "tablet-screen: no client for ${grace}s; giving the laptop its screens back" >&2
      off || systemctl --user stop --no-block "$watcher"
      return
    fi
  done
}

case "${1:-}" in
awake) awake ;;
on) on ;;
off) off ;;
watch) watch ;;
*)
  echo "usage: tablet-screen awake|on|off|watch" >&2
  exit 2
  ;;
esac
