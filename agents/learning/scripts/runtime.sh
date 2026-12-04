# shellcheck shell=bash
# Shared runtime for the unattended loop (mine.sh, review.sh, status.sh):
# state paths, logging, ntfy, the Claude token, and the metrics log.
#
# Environment (the Home Manager module sets these):
#   AGENT_LEARNING_REPO       primary checkout to fetch from (default ~/nix)
#   AGENT_LEARNING_WORKTREES  where its worktrees live (default ~/.local/share/worktrees/nix);
#                             other repos' go to ~/.local/share/worktrees/<name>
#   AGENT_LEARNING_NTFY_URL, AGENT_LEARNING_NTFY_TOKEN_FILE, AGENT_LEARNING_NTFY_TAGS
#   AGENT_LEARNING_CLAUDE_TOKEN_FILE  long-lived `claude setup-token` token
# shellcheck source-path=SCRIPTDIR source=common.sh disable=SC1091
. "$(dirname -- "${BASH_SOURCE[0]}")/common.sh"

# The scripts that source this file use these.
# shellcheck disable=SC2034
repo=${AGENT_LEARNING_REPO:-$HOME/nix}
# shellcheck disable=SC2034
worktrees=${AGENT_LEARNING_WORKTREES:-$HOME/.local/share/worktrees/nix}
state=${XDG_STATE_HOME:-$HOME/.local/state}/agent-learning
inbox=$(learning_inbox)
# One JSON object per run (mine or review): what it read, what it cost, what it
# produced. status.sh summarises it; compare lines to tune the loop.
metrics=$state/metrics.jsonl
# Lessons for one other repo, one JSON object per line, waiting for a PR body;
# once listed there they move to other-repos-listed.jsonl, which the miner
# reads so it does not repeat them.
# shellcheck disable=SC2034
other_pending=$state/other-repos.jsonl
# shellcheck disable=SC2034
other_listed=$state/other-repos-listed.jsonl
mkdir -p "$state/runs" "$state/processed" "$inbox"

# Candidates name their repo the way the digest names a project: a path under
# ~ such as trading or academic/algebra3. None, or this name, means the primary
# repo above.
# shellcheck disable=SC2034
primary=$(basename "$repo")

# A candidate's repo, or the primary's name when it names none.
candidate_repo() { # $1=candidate file
  local r
  r=$(sed -n 's/^repo:[[:space:]]*//p' "$1" | head -1 | tr -d "\"'")
  printf '%s\n' "${r:-$primary}"
}

# A repo name -> its checkout, when it is one the reviewer can open a PR in:
# a git checkout under ~ (or one directory deeper, for a name a worktree gave)
# with a GitHub origin.
repo_path() { # $1=name
  local name=$1 p
  if [[ $name == "$primary" ]]; then
    printf '%s\n' "$repo"
    return 0
  fi
  [[ -n $name && $name != /* && $name != *..* && $name != .* ]] || return 1
  for p in "$HOME/$name" "$HOME"/*/"$name"; do
    [[ -e $p/.git ]] || continue
    git -C "$p" remote get-url origin 2>/dev/null | grep -q 'github\.com' || continue
    printf '%s\n' "$p"
    return 0
  done
  return 1
}

log() { printf 'agent-learning: %s\n' "$*" >&2; }

# A run directory per invocation; the last 30 are kept (a month of daily mining).
new_run() { # $1=kind
  local dir
  dir=$state/runs/$(date -u +%Y%m%dT%H%M%SZ)-$1
  mkdir -p "$dir"
  find "$state/runs" -mindepth 1 -maxdepth 1 -type d | sort | head -n -30 | xargs -r rm -rf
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
  [[ -r ${AGENT_LEARNING_CLAUDE_TOKEN_FILE:-/nonexistent} ]] || return 0
  local token
  token=$(tr -d '[:space:]' <"$AGENT_LEARNING_CLAUDE_TOKEN_FILE")
  if [[ $token == sk-ant-* ]]; then
    export CLAUDE_CODE_OAUTH_TOKEN=$token
  else
    log "no setup-token in $AGENT_LEARNING_CLAUDE_TOKEN_FILE; using the interactive sign-in"
  fi
}

notify() { # $1=title $2=body [$3=priority]
  [[ -n ${AGENT_LEARNING_NTFY_URL:-} && -r ${AGENT_LEARNING_NTFY_TOKEN_FILE:-/nonexistent} ]] || return 0
  curl -fsS --retry 3 \
    --config <(printf 'header = "Authorization: Bearer %s"\n' "$(<"$AGENT_LEARNING_NTFY_TOKEN_FILE")") \
    -H "Title: $1" -H "Priority: ${3:-default}" \
    -H "Tags: ${AGENT_LEARNING_NTFY_TAGS:-}" \
    -d "$2" "$AGENT_LEARNING_NTFY_URL" >/dev/null || log "ntfy post failed"
}

# Claude's JSON envelope -> the structured part.
claude_structured() { jq -e '.structured_output // (.result | fromjson)'; }

# Candidates a reviewer may take today: open ones, and deferred ones whose
# deferred_until has passed. One id per line, oldest first.
reviewable() {
  local today f status until
  today=$(date +%F)
  for f in "$inbox"/*.yml; do
    [[ -e $f ]] || continue
    status=$(sed -n 's/^status:[[:space:]]*//p' "$f" | head -1)
    until=$(sed -n 's/^deferred_until:[[:space:]]*//p' "$f" | head -1 | tr -d "\"'")
    case $status in
    open) ;;
    deferred) [[ -n $until && ! $until > $today ]] || continue ;;
    *) continue ;;
    esac
    basename "$f" .yml
  done | sort
}
