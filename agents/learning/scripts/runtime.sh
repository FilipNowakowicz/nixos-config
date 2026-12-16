# shellcheck shell=bash
# Shared runtime for the unattended loop (mine.sh, review.sh, status.sh):
# its state paths, plus headless.sh's logging, ntfy, Claude token and metrics.
#
# Environment (the Home Manager module sets these):
#   AGENT_LEARNING_REPO       primary checkout to fetch from (default ~/nix)
#   AGENT_LEARNING_WORKTREES  where its worktrees live (default ~/.local/share/worktrees/nix);
#                             other repos' go to ~/.local/share/worktrees/<name>
#   AGENT_LEARNING_NTFY_URL, AGENT_LEARNING_NTFY_TOKEN_FILE, AGENT_LEARNING_NTFY_TAGS
#   AGENT_LEARNING_CLAUDE_TOKEN_FILE  long-lived `claude setup-token` token
# shellcheck source-path=SCRIPTDIR source=common.sh disable=SC1091
. "$(dirname -- "${BASH_SOURCE[0]}")/common.sh"
# shellcheck source-path=SCRIPTDIR source=headless.sh disable=SC1091
. "$(dirname -- "${BASH_SOURCE[0]}")/headless.sh"

# The scripts that source this file use these.
# shellcheck disable=SC2034
repo=${AGENT_LEARNING_REPO:-$HOME/nix}
# shellcheck disable=SC2034
worktrees=${AGENT_LEARNING_WORKTREES:-$HOME/.local/share/worktrees/nix}
state=${XDG_STATE_HOME:-$HOME/.local/state}/agent-learning
# shellcheck disable=SC2034 # read by headless.sh
log_tag=agent-learning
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
