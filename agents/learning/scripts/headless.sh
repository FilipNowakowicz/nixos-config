# shellcheck shell=bash disable=SC2154 # state and metrics are set by the caller
# What every unattended `claude -p`/`codex exec` loop shares: logging, run
# directories, the metrics log, the Claude token, ntfy, the structured-output
# envelope and Claude's 5-hour usage. Sourced by runtime.sh (the learning loop)
# and by the fleet triage runner (home/files/fleet-triage/triage.sh).
#
# The caller sets, before sourcing:
#   state     the loop's state directory (runs/ and metrics live here)
#   metrics   its metrics log, one JSON object per run
#   log_tag   prefix of its log lines
#   keep_runs run directories to keep (default 30)
#
# Environment, the AGENT_* name first, then the learning loop's older name:
#   AGENT_CLAUDE_TOKEN_FILE / AGENT_LEARNING_CLAUDE_TOKEN_FILE  `claude setup-token` token
#   AGENT_NTFY_URL / AGENT_LEARNING_NTFY_URL, AGENT_NTFY_TOKEN_FILE / AGENT_LEARNING_NTFY_TOKEN_FILE,
#   AGENT_NTFY_TAGS / AGENT_LEARNING_NTFY_TAGS

log() { printf '%s: %s\n' "${log_tag:-agent}" "$*" >&2; }

# A run directory per invocation; the last $keep_runs are kept.
new_run() { # $1=kind
  local dir
  dir=$state/runs/$(date -u +%Y%m%dT%H%M%SZ)-$1
  mkdir -p "$dir"
  find "$state/runs" -mindepth 1 -maxdepth 1 -type d | sort | head -n -"${keep_runs:-30}" | xargs -r rm -rf
  printf '%s\n' "$dir"
}

# Appends one metrics line. Arguments are jq --argjson pairs: name value.
metric() {
  local args=() filter='{at: now | floor}'
  while [[ $# -ge 2 ]]; do
    args+=(--argjson "$1" "$2")
    filter+=" + {$1: \$$1}"
    shift 2
  done
  jq -cn "${args[@]}" "$filter" >>"$metrics"
}

# Interactive Claude sign-ins expire; an unattended run uses a setup-token.
# Anything that is not one (the placeholder the secret starts with) is ignored,
# so the interactive sign-in is used instead.
use_claude_token() {
  local file=${AGENT_CLAUDE_TOKEN_FILE:-${AGENT_LEARNING_CLAUDE_TOKEN_FILE:-/nonexistent}}
  [[ -r $file ]] || return 0
  local token
  token=$(tr -d '[:space:]' <"$file")
  if [[ $token == sk-ant-* ]]; then
    export CLAUDE_CODE_OAUTH_TOKEN=$token
  else
    log "no setup-token in $file; using the interactive sign-in"
  fi
}

# Status 1 when ntfy could not take the message.
post() { # $1=title $2=body [$3=priority]
  local url=${AGENT_NTFY_URL:-${AGENT_LEARNING_NTFY_URL:-}}
  local token_file=${AGENT_NTFY_TOKEN_FILE:-${AGENT_LEARNING_NTFY_TOKEN_FILE:-/nonexistent}}
  [[ -n $url && -r $token_file ]] || return 0
  curl -fsS --retry 3 \
    --config <(printf 'header = "Authorization: Bearer %s"\n' "$(<"$token_file")") \
    -H "Title: $1" -H "Priority: ${3:-default}" \
    -H "Tags: ${AGENT_NTFY_TAGS:-${AGENT_LEARNING_NTFY_TAGS:-}}" \
    -d "$2" "$url" >/dev/null || {
      log "ntfy post failed"
      return 1
    }
}
notify() { post "$@" || true; }

# Claude's JSON envelope -> the structured part.
claude_structured() { jq -e '.structured_output // (.result | fromjson)'; }

# Claude's 5-hour usage in percent, from the status line's snapshot if it is
# under an hour old; fails when there is no fresh snapshot.
claude_five_hour_used() { # $1=snapshot file
  [[ -r $1 ]] || return 1
  jq -er --argjson now "$(date +%s)" \
    'select($now - .at < 3600) | .rate_limits.five_hour.used_percentage | floor' "$1" 2>/dev/null
}
