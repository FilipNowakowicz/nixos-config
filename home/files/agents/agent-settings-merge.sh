# shellcheck shell=bash
# Merge nix-managed hooks into an agent CLI's own JSON settings file
# (~/.claude/settings.json, ~/.codex/hooks.json).
# Usage: agent-settings-merge SETTINGS_JSON GUARD FILTER
#
# The CLIs write these files themselves, so Home Manager cannot own them; this
# edits them in place with a jq FILTER that gets the guard's path as $guard.
# Each filter replaces its own earlier entries, so activation is idempotent. An
# unreadable file is left untouched with a warning.

settings=$1
guard=$2
filter=$3

mkdir -p "$(dirname "$settings")"
[ -s "$settings" ] || printf '{}\n' >"$settings"

tmp=$(mktemp "$settings.XXXXXX")
trap 'rm -f "$tmp"' EXIT
if ! jq --arg guard "$guard" -f "$filter" "$settings" >"$tmp"; then
  echo "agent-settings-merge: $settings is not valid JSON; $(basename "$filter") not applied" >&2
  exit 0
fi
chmod --reference="$settings" "$tmp"
mv "$tmp" "$settings"
