# Quiet shell

A quiet, auto-hiding desktop shell for Hyprland, built on Quickshell.

Everything goes through `scripts/status.sh` and ordinary system commands, so tests
swap those commands with fakes rather than using a separate test mode.

Fonts: Open Runde (SIL OFL, see `assets/fonts/OFL.txt`).
Icons: Lucide 0.469 (ISC).

## Battery warnings

`Sys.qml` warns at 30%, 15% and 5% while discharging. The 30% banner hides by
itself and Focus silences it. The 15% and 5% banners show even in Focus and stay
until dismissed or the laptop starts charging. Only the latest warning is kept.

The battery menu's Limit Charging row runs the host's `battery-conservation` command.
It shows only where the kernel lists a `Long_Life` charge type for the battery.

## Notifications and Spotlight

The notification panel (SUPER+N) lists a card for every app and scrolls them under
the weather and calendar. In Spotlight, choosing an app whose windows are all
minimised brings back the last one used; Ctrl+Enter starts the app anyway.

## Dock

SUPER+E hands the dock the keyboard, starting on the app in front. Left and Right
(or h and l, Tab and Shift+Tab, Home and End) move along it; Return or Space does
what a click does; Up, k, m or the menu key open its menu, where Up and Down walk the
windows and Escape comes back; n opens a new window and q closes the app. The digits
1–9, or SUPER+ALT+1–9 from anywhere, go straight to that app, counted from the left.

## Spotify devices

The device button on the now-playing card, or D in the control centre, lists the
Spotify devices that are awake, and a click moves playback there, playing or paused as
it was. `scripts/spotify.py` asks the Web API when the list opens, never on a timer, and
a switch counts only once Spotify lists the device as active. It needs Premium.

Sign in once with `quiet-spotify connect`. It takes the Spotify app's client ID from
its argument, the last login, or `[spotify]` in fintrack's config, whose redirect
address it also uses. The login is separate from fintrack's: another grant, kept in
`~/.local/state/quiet-shell/spotify.json` (mode 0600, in no restic backup). Spotify
ends it after 180 days, and the card then asks you to connect again. Spotify's docs do
not say whether a second grant for the same app ends the first; removing the app in
the Spotify account ends both.

## Agents

`AgentStatus.qml` reads every running Claude Code and Codex session from
`scripts/agents.py`: its state (working, idle, or waiting on you, from Claude Code's
own registry), its title, folder, branch and model, how full its context is, its
cost, what it is doing now, the subagents it has running, and the usage limits with
when they reset. They show in:

- the overview's card and the agents panel (SUPER+A, or the face in the bar), both
  with every session, its subagents beneath it, and the limits. A click on a session
  goes to its terminal; in the panel, 1–9 do too. The timer switch on a Claude
  session resumes it once a usage limit that stopped it resets (`scripts/resume.py`);
- the bar, as the face of the session that matters most (one that needs you, else
  one at work), which changes with what it does: reading, editing, running a
  command, waiting on you, out of usage, and so on; and
- a notification when one needs you (it stays up until answered) or has finished
  its turn, with a button that goes to its terminal.

While a view is open it asks for everything every 4 seconds. Otherwise it asks every
10 seconds for the brief version: states, titles, usage-limit stops and what a busy
session is doing, from the end of its transcript, but no whole transcripts or
terminals.
`QUIET_AGENTS` replaces the command, as the smoke test does with made-up sessions. A
session whose turn is over while a background task it started still runs counts as
idle. A background job that finished shows for ten minutes, then goes. A Codex
session shows while it writes to its log or a Codex still runs in its folder.

The notifications do not wait for a poll. Claude Code's Stop and Notification hooks
(`agents/usage/claude-notify-hook.sh`, set up by `home/agents/usage.nix`)
call `quiet-shell-ipc agentEvent` the moment a turn ends or a prompt opens, and say
nothing when you are looking at that kitty window already. Claude Code's own
terminal notifications are turned off, so each thing is said once.

## The caption

While an agent uses your own screen (an Agent Desktop host session), a pill at the
bottom of the focused screen shows what it last said in its chat and what it is
doing, over every desktop. A question it asks stays up until you answer or close it,
and sends no notification as well. The pill goes when the turn ends, which the usual
notification says, or once the agent hands the screen back; until that turn ends it
returns for a question. Stop ends the session.
Shrink leaves one line, and tells the agent to carry on, since any use of the mouse
otherwise makes it wait.

`Caption.qml` learns of the session from the event stream below, whose `client_pids`
lead to the chat, and `scripts/caption.py` follows it (`QUIET_CAPTION` replaces the
command). `CaptionWindow.qml` is a surface of its own that takes clicks only on its
buttons, since the agent's clicks land on your real windows.

The agent sees the pill in its screenshots. Hyprland's `no_screen_share` rule does
not help: it paints a black box there instead (tried on 0.57.2).

## Agent requests

`Agents.qml` follows Agent Desktop's event stream (`agent-desktop events --follow`).
When an agent asks you to take a private session, for example to sign in, an urgent
banner appears with the commands the event carries: Take control, and Paste and
take for a login. The banner shows even in Focus. Nothing is taken without a click,
and the banner goes away once the request is withdrawn or taken elsewhere. Requests
to use your own screen are not shown here: the agent's client asks for those, or
Agent Desktop sends its own notification. The stream needs `agent-desktop` on
`PATH` or a command in `QUIET_AGENT_EVENTS`, which `home/desktop` points at the
checkout in `~/agent-desktop`. Without either, the shell checks again every 30 seconds.
