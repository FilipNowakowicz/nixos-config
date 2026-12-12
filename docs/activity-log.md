# Activity log

`home/profiles/activity-log.nix` runs `activity-log`
(`home/files/scripts/activity-log.py`) as a user service with the Hyprland
session on `main`. It appends one JSON object per line to
`~/.local/state/activity/events-YYYY-MM.jsonl` (local month; directory 0700,
files 0600). Files are never rotated or deleted. restic backs up the
directory, and fintrack imports new lines into its `archive.sqlite` on each
sync.

This page is the format contract. Fields are only ever added. A field that
changes meaning gets a new name, and `start.schema` goes up.

## Common rules

- Every line has `t` (unix seconds, a float to the millisecond) and `kind`.
- Each line is written with a single `O_APPEND` write, so a reader never sees
  half a line from a crash. Readers should still skip a last line with no
  newline, because they can catch a write in progress.
- `initial: true` marks the state found when the logger starts, not a change.
  Each stateful source writes one such line after `start`.
- Unknown values are `null`.

## Kinds

| kind                               | fields                                                                                                                                                                          | when                                                                                                                                                                                                                       |
| ---------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `start`                            | `schema` (int, now 1), `pid`, `host`                                                                                                                                            | service start                                                                                                                                                                                                              |
| `stop`                             | `signal`                                                                                                                                                                        | SIGTERM or SIGINT (missing after a crash)                                                                                                                                                                                  |
| `error`                            | `source`, `message`                                                                                                                                                             | a source failed; repeated only once the message changes. Sources: `hyprland`, `kitty`, `lock`, `dbus`, `bluetooth`, `power`, `network`, `mullvad`, `audio`, `brightness`, `processes`                                      |
| `snapshot`                         | `monitors` [{`id`, `name`, `description`, `focused`, `workspace`}], `clients` [window]                                                                                          | each connection to Hyprland (start, and after a Hyprland restart)                                                                                                                                                          |
| `focus`                            | `reason`, then the window fields                                                                                                                                                | the focused window changed (`focus`), its title changed (`title`), its fullscreen state changed (`fullscreen`), or a `snapshot` was taken. A line identical to the previous one is not written                             |
| `window_open`                      | `address`, `workspace`, `class`, `title`                                                                                                                                        | any window opens                                                                                                                                                                                                           |
| `window_close`                     | `address`                                                                                                                                                                       | any window closes                                                                                                                                                                                                          |
| `workspace`                        | `id`, `name`                                                                                                                                                                    | active workspace switch                                                                                                                                                                                                    |
| `monitor_focus`                    | `monitor`, `workspace_id`                                                                                                                                                       | focus moves to another monitor                                                                                                                                                                                             |
| `monitor_added`, `monitor_removed` | `id`, `name`, `description`                                                                                                                                                     | monitor plugged or unplugged                                                                                                                                                                                               |
| `terminal`                         | `kitty_pid`, `window_id`, `cwd`, `foreground` [{`pid`, `cmdline` (list), `cwd`}], `last_cmd_exit_status`, `at_prompt`                                                           | while a kitty window has focus: on focus and every 30 s                                                                                                                                                                    |
| `presence`                         | `state`: `idle`, `active`, `locked`, `unlocked`, `suspend`, `resume`, `lid_close`, `lid_open`; `locked` and `unlocked` lines also carry `initial`, and one is written at start  | idle means 120 s without input (from hypridle, even while a video or Keep awake inhibits idling), locked means hyprlock is running (checked every 5 s), and suspend, resume and the lid states come from logind and UPower |
| `charger`                          | `connected` (bool), `initial`                                                                                                                                                   | charger plugged or unplugged (checked every 5 s)                                                                                                                                                                           |
| `power`                            | `on_ac`, `percent`, `status` (`Charging`, `Discharging`, `Full`, `Not charging`), `watts` (battery draw; 0 when full)                                                           | every 60 s                                                                                                                                                                                                                 |
| `wifi`                             | `ssid` (`null` when not on Wi-Fi), `initial`                                                                                                                                    | SSID change (read on each NetworkManager signal, and every 5 min)                                                                                                                                                          |
| `vpn`                              | `name`, `type` (`vpn`, `wireguard`, `tun` or `mullvad`), `up`, `initial`; Mullvad adds `state` (Mullvad's own word, e.g. `Connected`, `Disconnected`, `Connecting`) and `relay` | NetworkManager VPN, WireGuard and tun connections up or down (Tailscale is `tailscale0`, type `tun`). Mullvad's state comes from its own event stream, `mullvad status -j listen`                                          |
| `bluetooth`                        | `connected`, `name`, `address`, `initial`                                                                                                                                       | device connects or disconnects; devices already connected at start                                                                                                                                                         |
| `audio`                            | `device` (description), `device_id` (node name), `volume` (1.0 = 100 %), `muted`, `initial`                                                                                     | default output, volume or mute change (checked every 5 s)                                                                                                                                                                  |
| `brightness`                       | `percent`, `initial`                                                                                                                                                            | backlight change (checked every 2 s)                                                                                                                                                                                       |
| `system`                           | `cpu_percent` (all cores), `mem_used_mb`, `mem_total_mb`, `temp_c`, `top` [{`pid`, `name`, `cmdline` (list), `rss_mb`, `cpu_percent` (of one core, over the last 60 s)}]        | every 60 s, top 5 by CPU                                                                                                                                                                                                   |

Window fields (in `focus` and `snapshot.clients`): `address` (`0x…`),
`class`, `title`, `workspace` (name), `monitor` (name), `fullscreen` (0 none,
1 maximized, 2 fullscreen), `pid`. When no window has focus they are all
`null`.

## What is not recorded

- Firefox private-window titles: a title that ends in `Private Browsing` is
  `null`, and the class is kept.
- The environment from `kitty @ ls`, window contents, clipboard, keystrokes,
  clicks and screenshots.

Command lines are recorded in full: the foreground processes in `terminal`
and the processes in `system.top`. A secret passed as an argument ends up in
this log. Unlike the shell log (`home/profiles/shell-log.nix`), this log does
not strip arguments.
