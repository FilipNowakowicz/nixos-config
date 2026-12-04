# Merge the global agent guard (agent-guard.sh) into ~/.claude/settings.json,
# and turn off Claude Code's own commit and PR attribution, which the guard
# would otherwise block. Earlier copies of the hook (any command naming
# /bin/agent-guard) are replaced; everything else is kept.
#
# $guard: absolute path of the guard.

def ours: any((.hooks // [])[]; (.command // "") | contains("/bin/agent-guard"));

.attribution = {commit: "", pr: ""}
| .hooks = (.hooks // {})
| .hooks.PreToolUse = (
    [(.hooks.PreToolUse // [])[] | select(ours | not)]
    + [{matcher: "Bash|Read|Grep|NotebookRead", hooks: [{type: "command", command: $guard}]}]
  )
