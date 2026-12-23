# shellcheck shell=bash
# Watch Mullvad's paid time and the tunnel. Run every few minutes by
# mullvad-watch.timer as `mullvad-watch check`; `mullvad-watch offer` is
# mullvad-offer.service, which waits for a click.
#
# - 7, 3 and 1 days before the account expires: one notification each.
# - Expired and blocked: a critical notification with a "Go without VPN"
#   button. The kill switch is never turned off without that click.
# - VPN or kill switch off for 30 minutes: a reminder, once a day.
#
# Everything is shown locally, as this must work with the internet blocked.
state=${XDG_STATE_HOME:-$HOME/.local/state}/mullvad-watch
run=${XDG_RUNTIME_DIR:?}/mullvad-watch # gone after a reboot, so the offer comes back
mkdir -p "$state" "$run"
now=$(date +%s)

read_number() {
  local n=0
  [[ ! -s $1 ]] || n=$(<"$1")
  [[ $n =~ ^[0-9]+$ ]] || n=0
  echo "$n"
}

show() {
  notify-send --app-name=Mullvad --hint=string:x-quiet-shell-glyph:shield "$@"
}

tunnel() {
  mullvad status -j 2>/dev/null | jq -r '.state' 2>/dev/null || echo unreachable
}

# Mullvad limits how often it answers, so ask every 6 hours, or every hour once
# expired, and keep the last answer. A refused lookup counts as asked. The
# account number is on another line of the output, which must not be logged.
update_expiry() {
  local asked gap=21600 text at
  asked=$(read_number "$state/asked")
  ((expiry == 0 || expiry > now)) || gap=3600
  ((now - asked >= gap)) || return 0
  echo "$now" >"$state/asked"
  text=$(mullvad account get 2>/dev/null | sed -n 's/^Expires at:[[:space:]]*//p') || return 0
  [[ -n $text ]] && at=$(date -d "$text" +%s 2>/dev/null) || return 0
  echo "$at" >"$state/expiry"
  expiry=$at
}

warn_before_expiry() {
  local left=$((expiry - now)) stage='' day
  for day in 1 3 7; do
    if ((left <= day * 86400)); then
      stage=$day
      break
    fi
  done
  [[ -n $stage ]] || return 0
  [[ ! -e $state/warned || $(<"$state/warned") != "$expiry $stage" ]] || return 0
  show --urgency=normal -- "Mullvad expires soon" \
    "Paid until $(date -d "@$expiry" '+%a %-d %b %H:%M'). After that the kill switch blocks the internet until you add time."
  echo "$expiry $stage" >"$state/warned"
}

remind_daily() {
  ((now - $(read_number "$state/reminded") >= 86400)) || return 0
  show --urgency=normal -- "$1" "$2"
  echo "$now" >"$state/reminded"
}

check() {
  local tunnel lockdown=off expiry since
  tunnel=$(tunnel)
  ! mullvad lockdown-mode get 2>/dev/null | grep -q ': on$' || lockdown=on
  expiry=$(read_number "$state/expiry")
  update_expiry

  ((expiry <= now)) || warn_before_expiry

  if [[ $tunnel == connected && $lockdown == on ]]; then
    rm -f "$run/off-since" "$run/offered" "$state/reminded"
    return 0
  fi

  if [[ $tunnel != connected ]] && ((expiry > 0 && expiry <= now)); then
    if [[ $tunnel != disconnected || $lockdown == on ]]; then
      # Dismissed: again after 6 hours. Still on screen: starting it does nothing.
      ((now - $(read_number "$run/offered") < 21600)) ||
        systemctl --user start --no-block mullvad-offer.service
    else
      remind_daily "Mullvad has expired" \
        "Your traffic goes outside the VPN. Add time, then: mullvad connect && mullvad lockdown-mode set on"
    fi
    return 0
  fi

  since=$(read_number "$run/off-since")
  if ((since == 0)); then
    echo "$now" >"$run/off-since"
  elif ((now - since >= 1800)); then
    if [[ $tunnel == connected ]]; then
      remind_daily "Mullvad's kill switch is off" \
        "If the VPN drops, traffic goes outside it. Turn it on: mullvad lockdown-mode set on"
    else
      remind_daily "Mullvad is not connected" \
        "State: $tunnel, kill switch $lockdown. Reconnect: mullvad connect && mullvad lockdown-mode set on"
    fi
  fi
}

offer() {
  local clicked
  clicked=$(show --urgency=critical --action=bypass="Go without VPN" -- "Mullvad has expired: internet blocked" \
    "The kill switch is holding traffic back. Add time at mullvad.net from another device, or go on without the VPN.")
  date +%s >"$run/offered"
  [[ $clicked == bypass ]] || return 0
  # The click can come long after the notification.
  if [[ $(tunnel) == connected ]]; then
    show --urgency=normal -- "Mullvad is connected again" "Nothing was changed."
    return 0
  fi
  mullvad disconnect
  mullvad lockdown-mode set off
  # The first reminder comes a day from now.
  date +%s >"$state/reminded"
  show --urgency=normal -- "Going without the VPN" \
    "The kill switch is off until you turn it on or restart."
}

case ${1:-} in
check) check ;;
offer) offer ;;
*)
  echo "usage: mullvad-watch check|offer" >&2
  exit 2
  ;;
esac
