# Merge the global agent guard (agent-guard.sh) into ~/.codex/hooks.json.
# Codex reads files through its shell tool, so the Bash matcher covers both
# secret reads and commit or PR texts. Earlier copies (any command naming
# /bin/agent-guard) are replaced; everything else is kept.
#
# $guard: absolute path of the guard.

def ours: any((.hooks // [])[]; (.command // "") | contains("/bin/agent-guard"));

.hooks = (.hooks // {})
| .hooks.PreToolUse = (
    [(.hooks.PreToolUse // [])[] | select(ours | not)]
    + [{matcher: "Bash", hooks: [{type: "command", command: $guard, statusMessage: "Checking for secret reads and attribution"}]}]
  )
