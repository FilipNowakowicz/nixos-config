# shellcheck shell=bash
# Claude Code hook (Stop, Notification): tells the quiet shell the moment a turn
# ends or Claude needs the person, so it can say so in one notification. Claude
# Code's own terminal notifications are off (home/agents/usage.nix): they came late, and
# the shell's agents panel already knows which session is which.
#
# Reads the hook's JSON on stdin. Never fails the hook: without the shell there
# is simply no notification.

input=$(cat)
field() { jq -r --arg k "$1" '.[$k] // "" | tostring' <<<"$input"; }

case $(field hook_event_name) in
Stop)
  event=finished
  # The reply's first line of prose: headings and blank lines say little.
  text=$(field last_assistant_message | grep -v -e '^\s*$' -e '^\s*#' | head -n 1 | sed -e 's/[*`]//g' | cut -c 1-200)
  ;;
Notification)
  # A session that has sat idle for a minute is old news after Stop; a sign-in
  # succeeding needs nothing.
  case $(field notification_type) in
  idle_prompt | auth_success) exit 0 ;;
  esac
  event=waiting
  text=$(field message | cut -c 1-200)
  ;;
*) exit 0 ;;
esac

# Looking at that very terminal already (its kitty window, tab and the window on
# screen all focused): nothing to say, only to clear what was said before.
if [ -n "${KITTY_WINDOW_ID:-}" ] && [ -n "${KITTY_LISTEN_ON:-}" ] && command -v kitty >/dev/null &&
  kitty @ --to "$KITTY_LISTEN_ON" ls --match "id:$KITTY_WINDOW_ID" 2>/dev/null |
  jq -e --argjson id "$KITTY_WINDOW_ID" \
    'any(.[] | select(.is_focused) | .tabs[] | select(.is_focused) | .windows[]; .id == $id and .is_focused)' >/dev/null 2>&1; then
  event=seen
fi

if command -v quiet-shell-ipc >/dev/null; then
  quiet-shell-ipc agentEvent "$event" "$(field session_id)" "$(field cwd)" "$text" >/dev/null 2>&1 || true
fi
exit 0
