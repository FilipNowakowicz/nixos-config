# The status line, the notification hooks, and no terminal notifications, merged
# into ~/.claude/settings.json (home/profiles/agent-usage.nix).
#
# $command: the status line command. $hook: the notification hook command.

def ours: any((.hooks // [])[]; (.command // "") | contains("claude-notify-hook"));
def add($event): .hooks[$event] = ([(.hooks[$event] // [])[] | select(ours | not)] + [{hooks: [{type: "command", command: $hook}]}]);

.statusLine = {type: "command", command: $command}
| .preferredNotifChannel = "notifications_disabled"
| .hooks = (.hooks // {})
| add("Stop")
| add("Notification")
