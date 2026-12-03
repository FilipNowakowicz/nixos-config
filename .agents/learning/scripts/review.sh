#!/usr/bin/env bash
# runtime.sh (sourced below) sets the shared paths: repo, state, inbox, ...
# shellcheck disable=SC1091,SC2154
# Review gate and reviewers. Decides whether a review is due, splits the
# reviewable candidates into batches, and runs a reviewer per batch, each in its
# own worktree of origin/main with its own PR. See ../README.md.
#
# usage: review.sh [--force] [--plan]
#   --force  review whatever is reviewable, even below the threshold
#   --plan   print the decision and the batches, change nothing
#
# A review is due when at least AGENT_LEARNING_REVIEW_AT (5) candidates are
# reviewable, or at least one is and the last review was
# AGENT_LEARNING_REVIEW_DAYS (7) or more days ago. Reviewable: open, or deferred
# with deferred_until passed. Batches hold up to 8 candidates, grouped by the
# area they target so two PRs rarely touch the same files; at most
# AGENT_LEARNING_MAX_REVIEWERS (2) run at once, one when Claude's 5-hour usage
# is at 70% or more, none at 90%. The rest wait for the next run.
#
# Environment: see runtime.sh, plus
#   AGENT_LEARNING_REVIEWER_MODEL (default opus), AGENT_LEARNING_AUTO_MERGE 1|0
#   AGENT_LEARNING_USAGE_FILE  Claude rate-limit snapshot (default ~/.local/state/agent-usage/claude.json)
set -euo pipefail

script_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
prompts=$script_dir/../prompts

# The gate and the batching against fake inboxes; no reviewer runs.
if [[ ${1:-} == --self-test ]]; then
  tmp=$(mktemp -d)
  trap 'rm -rf "$tmp"' EXIT
  export XDG_STATE_HOME=$tmp/state AGENT_LEARNING_INBOX=$tmp/inbox AGENT_LEARNING_USAGE_FILE=$tmp/usage.json
  fail() {
    echo "review.sh self-test: $*" >&2
    exit 1
  }
  candidate() { # id status target [deferred_until]
    printf 'id: %s\nstatus: %s\ntargets: [%s]\n%s' "$1" "$2" "$3" "${4:+deferred_until: $4$'\n'}" >"$tmp/inbox/$1.yml"
  }
  plan() { bash "$0" --plan 2>"$tmp/err"; }
  reset() {
    rm -rf "$tmp/inbox" "$tmp/state" "$tmp/usage.json"
    mkdir -p "$tmp/inbox" "$tmp/state/agent-learning"
    date +%s >"$tmp/state/agent-learning/last-reviewed"
  }

  reset
  for i in 1 2 3 4; do candidate "c$i" open scripts; done
  [[ -z $(plan) ]] || fail "4 candidates, reviewed today: expected no review"
  candidate c5 open docs
  [[ $(plan | wc -l) == 1 ]] || fail "5 candidates: expected one batch"

  reset
  candidate c1 open scripts
  [[ -z $(plan) ]] || fail "1 candidate, reviewed today: expected no review"
  echo $(($(date +%s) - 8 * 86400)) >"$tmp/state/agent-learning/last-reviewed"
  [[ $(plan) == "batch 1: c1" ]] || fail "1 candidate, 8 days since: expected a review"

  reset
  for i in 1 2 3 4 5; do candidate "o$i" open scripts; done
  candidate later deferred hosts/main/x.nix 2999-01-01
  candidate due deferred hosts/main/x.nix 2000-01-01
  candidate decided promoted docs/x.md
  out=$(plan)
  [[ $out == *due* && $out != *later* && $out != *decided* ]] || fail "deferral: $out"

  reset
  for i in $(seq 1 7); do candidate "s$i" open scripts; done
  for i in $(seq 1 6); do candidate "h$i" open "hosts/main/x.nix"; done
  out=$(plan)
  [[ $(wc -l <<<"$out") == 2 ]] || fail "13 candidates: expected two batches: $out"
  while IFS= read -r line; do
    [[ $(wc -w <<<"${line#*: }") -le 8 ]] || fail "batch over 8: $line"
  done <<<"$out"
  [[ $(tr ' ' '\n' <<<"$out" | grep -c '^[sh][0-9]') == 13 ]] || fail "13 candidates not all batched: $out"
  [[ $(grep '^batch 1' <<<"$out") == *s1* && $(grep '^batch 1' <<<"$out") != *h1* ]] || fail "areas mixed: $out"

  # While a mining pass holds its lock, the gate waits for it.
  flock "$tmp/state/agent-learning/mine.lock" bash -c "[[ -z \$(bash '$0' --plan 2>/dev/null) ]]" ||
    fail "the gate ran while mining held its lock"

  printf '{"at": %s, "rate_limits": {"five_hour": {"used_percentage": 75}}}' "$(date +%s)" >"$tmp/usage.json"
  [[ $(plan | wc -l) == 1 ]] || fail "75% usage: expected one reviewer"
  printf '{"at": %s, "rate_limits": {"five_hour": {"used_percentage": 95}}}' "$(date +%s)" >"$tmp/usage.json"
  [[ -z $(plan) ]] || fail "95% usage: expected to wait"
  printf '{"at": %s, "rate_limits": {"five_hour": {"used_percentage": 95}}}' "$(($(date +%s) - 7200))" >"$tmp/usage.json"
  [[ $(plan | wc -l) == 2 ]] || fail "stale usage snapshot should be ignored"

  echo "review.sh self-test passed"
  exit 0
fi
# shellcheck source-path=SCRIPTDIR source=runtime.sh
. "$script_dir/runtime.sh"

force=0 plan=0
for arg in "$@"; do
  case $arg in
  --force) force=1 ;;
  --plan) plan=1 ;;
  *)
    echo "usage: $0 [--force] [--plan]" >&2
    exit 2
    ;;
  esac
done

review_at=${AGENT_LEARNING_REVIEW_AT:-5}
review_days=${AGENT_LEARNING_REVIEW_DAYS:-7}
max_reviewers=${AGENT_LEARNING_MAX_REVIEWERS:-2}
batch_size=8
reviewer_model=${AGENT_LEARNING_REVIEWER_MODEL:-opus}
auto_merge=${AGENT_LEARNING_AUTO_MERGE:-1}
usage_file=${AGENT_LEARNING_USAGE_FILE:-${XDG_STATE_HOME:-$HOME/.local/state}/agent-usage/claude.json}

# systemd stops the unit with SIGTERM; exiting on it runs the EXIT traps, so
# each batch removes its worktree and branch.
trap 'exit 143' TERM INT

# One review at a time; a second trigger while one runs has nothing to add.
exec 9>"$state/review.lock"
if ! flock -n 9; then
  log "a review is already running"
  exit 0
fi

# ---------------------------------------------------------------- 1. gate
# The inbox watcher fires as soon as the miner files its first candidate; wait
# for the whole pass instead. Its end starts the gate again (agent-learning-mine).
if ! flock -n "$state/mine.lock" true; then
  log "mining in progress; its end starts the gate"
  exit 0
fi
mapfile -t ids < <(reviewable)
last=$(cat "$state/last-reviewed" 2>/dev/null || echo 0)
age=$((($(date +%s) - last) / 86400))
if [[ $force -eq 1 && ${#ids[@]} -gt 0 ]]; then
  why="forced"
elif [[ ${#ids[@]} -ge $review_at ]]; then
  why="${#ids[@]} reviewable (threshold $review_at)"
elif [[ ${#ids[@]} -ge 1 && $age -ge $review_days ]]; then
  why="${#ids[@]} reviewable and $age days since the last review"
else
  log "no review due: ${#ids[@]} reviewable, last review $age days ago"
  exit 0
fi

# Claude's 5-hour window, from the status line's snapshot if it is under an hour old.
reviewers=$max_reviewers
if [[ -r $usage_file ]] && used=$(jq -er --argjson now "$(date +%s)" \
  'select($now - .at < 3600) | .rate_limits.five_hour.used_percentage' "$usage_file" 2>/dev/null); then
  if ((used >= 90)); then
    log "review due ($why) but Claude's 5-hour usage is at $used%; waiting"
    exit 0
  elif ((used >= 70)); then
    reviewers=1
  fi
fi

# ---------------------------------------------------------------- 2. batches
# Area: the top directory of a candidate's first target ("hosts/main/x" ->
# "hosts"), or "misc".
# Targets are a one-line list, JSON or bare YAML: ["scripts", "x"] or [hosts/main/y].
area() {
  local first
  first=$(sed -n 's/^targets:[[:space:]]*\[[[:space:]]*["'"'"']\{0,1\}\([^]/,"'"'"']*\).*/\1/p' "$inbox/$1.yml" | head -1)
  first=${first%%[[:space:]]*}
  printf '%s\n' "${first:-misc}" | tr '[:upper:]' '[:lower:]'
}
declare -A by_area=()
for id in "${ids[@]}"; do
  a=$(area "$id")
  by_area[$a]+="$id "
done
batches=() current=()
flush() {
  [[ ${#current[@]} -eq 0 ]] || batches+=("${current[*]}")
  current=()
}
# Largest areas first, so related candidates stay together.
while IFS= read -r a; do
  read -ra members <<<"${by_area[$a]}"
  for id in "${members[@]}"; do
    [[ ${#current[@]} -lt $batch_size ]] || flush
    current+=("$id")
  done
  # Start the next area in a fresh batch when this one is half full or more.
  [[ ${#current[@]} -lt $((batch_size / 2)) ]] || flush
done < <(for a in "${!by_area[@]}"; do printf '%s %s\n' "$(wc -w <<<"${by_area[$a]}")" "$a"; done | sort -rn | cut -d' ' -f2)
flush
# A second reviewer is a second Opus session: only split what one cannot take.
[[ ${#ids[@]} -gt $batch_size ]] || batches=("${ids[*]}")
batches=("${batches[@]:0:$reviewers}")

log "review due: $why; ${#batches[@]} reviewer(s)"
if [[ $plan -eq 1 ]]; then
  for i in "${!batches[@]}"; do printf 'batch %d: %s\n' "$((i + 1))" "${batches[$i]}"; done
  exit 0
fi
use_claude_token

# ---------------------------------------------------------------- 3. reviewers
# The reviewer finished without its structured answer (on 2026-12-03 one ended on
# a background task's wake-up turn with prose only, and its validated work went
# with the worktree). Keep the work: commit whatever it changed to its branch and
# open a draft PR with its last message, never auto-merged, and park the batch
# for 7 days pointing at it, so the same candidates are not paid for twice.
# Uses review_batch's locals.
salvage() {
  local note body
  note="the reviewer did not return its decisions"
  jq -r '.result // ""' "$run/reviewer-raw.json" >"$run/reviewer-result.md" 2>/dev/null || true
  git -C "$wt" add -A
  if ! git -C "$wt" diff --cached --quiet; then
    git -C "$wt" commit -q --no-verify -m "Learning review batch $n (unfinished): decisions missing" \
      -m "The reviewer's work, kept because its structured output was missing. Review before merging."
    git -C "$wt" -c credential.helper='!gh auth git-credential' \
      push -q "https://github.com/$(cd "$wt" && gh repo view --json nameWithOwner -q .nameWithOwner)" "$branch"
    body=$(printf 'The learning reviewer for batch %s finished without its structured decisions, so nothing was archived. Its changes are on this branch; its last message is below. Candidates: %s\n\n---\n\n%s\n\nOpened by the learning review (agent-learning-review), refs #673.\n' \
      "$n" "$batch_ids" "$(cat "$run/reviewer-result.md")")
    url=$(cd "$wt" && gh pr create --draft --base main --head "$branch" \
      --title "Learning review batch $n needs a look: decisions missing" --body "$body")
    note="$note; its work is in $url"
  fi
  local id
  for id in $batch_ids; do
    [[ -f $inbox/$id.yml ]] || continue
    sed -i '/^deferred_until:/d; /^deferred_reason:/d; s/^status:.*/status: deferred/' "$inbox/$id.yml"
    printf 'deferred_until: %s\ndeferred_reason: %s\n' "$(date -d '+7 days' +%F)" "$(jq -Rn --arg v "$note" '$v')" >>"$inbox/$id.yml"
  done
  metric kind '"review"' batch "$n" candidates "$(wc -w <<<"$batch_ids")" decisions '{"unparsed":1}' \
    tokens_in "$(jq '.usage | (.input_tokens + .cache_read_input_tokens + .cache_creation_input_tokens)' "$run/reviewer-raw.json" 2>/dev/null || echo null)" \
    tokens_out "$(jq '.usage.output_tokens // null' "$run/reviewer-raw.json" 2>/dev/null || echo null)" \
    cost_usd "$(jq '.total_cost_usd // null' "$run/reviewer-raw.json" 2>/dev/null || echo null)" \
    seconds "$(($(date +%s) - started))" pr "$([[ -n ${url:-} ]] && printf '"%s"' "$url" || echo null)"
  log "reviewer $n: $note"
  notify "Learning reviewer needs a look" "Batch $n: $note" high
}

review_batch() { # $1=batch number, $2=space-separated ids
  local n=$1 batch_ids=$2 run started branch wt archive url title summary verdict outside
  local -a decided=()
  run=$(new_run "review$n")
  started=$(date +%s)
  branch=learning-review-$(basename "$run")
  wt=$worktrees/$branch
  git -C "$repo" worktree add -q -b "$branch" "$wt" origin/main
  # Each batch runs in its own background subshell, so its exit cleans up.
  trap 'exit 143' TERM INT
  # shellcheck disable=SC2064 # expand now: each batch has its own worktree
  trap "git -C '$repo' worktree remove --force '$wt' 2>/dev/null; git -C '$repo' branch -D '$branch' >/dev/null 2>&1" EXIT

  {
    cat "$prompts/reviewer.md"
    printf '\nInbox: %s\nToday: %s\nBatch (review exactly these, no others): %s\n' "$inbox" "$(date +%F)" "$batch_ids"
    [[ $n -eq 1 ]] || printf 'Another reviewer handles other candidates in parallel; leave "other_repos" empty.\n'
  } >"$run/reviewer-prompt.md"

  # The reviewer edits and validates unattended, so it runs without prompts;
  # the deny rules below still apply, and the repo guard hooks still run.
  (cd "$wt" && timeout 3h claude -p --model "$reviewer_model" --no-session-persistence \
    --permission-mode bypassPermissions \
    --add-dir "$inbox" \
    --disallowedTools "Bash(git push:*)" "Bash(git commit:*)" "Bash(gh pr:*)" "Bash(gh issue:*)" \
    --output-format json --json-schema "$(cat "$prompts/reviewer-schema.json")" \
    <"$run/reviewer-prompt.md" 2>"$run/reviewer.log") >"$run/reviewer-raw.json" || {
    log "reviewer $n failed; see $run"
    notify "Learning reviewer failed" "Batch $n. Run dir $run" high
    return 1
  }
  if ! claude_structured <"$run/reviewer-raw.json" >"$run/reviewer.json"; then
    salvage
    return 1
  fi
  [[ $n -ne 1 ]] || jq -c --arg d "$(date +%F)" '.other_repos[]? | . + {date: $d}' "$run/reviewer.json" >>"$other_pending"

  # Archive what was decided; a deferred candidate stays in the inbox, marked,
  # and is not reviewable again for 30 days.
  archive=$wt/.agents/learning/candidates/archive
  mkdir -p "$archive"
  local id decision reason src
  while IFS=$'\t' read -r id decision reason; do
    src=$inbox/$id.yml
    [[ -f $src && " $batch_ids " == *" $id "* ]] || {
      log "reviewer $n decided on $id, which is not in its batch; ignored"
      continue
    }
    if [[ $decision == deferred ]]; then
      sed -i '/^deferred_until:/d; /^deferred_reason:/d; s/^status:.*/status: deferred/' "$src"
      printf 'deferred_until: %s\ndeferred_reason: %s\n' "$(date -d '+30 days' +%F)" "$(jq -Rn --arg v "$reason" '$v')" >>"$src"
      continue
    fi
    sed "s/^status:.*/status: $decision/; /^deferred_until:/d; /^deferred_reason:/d" "$src" >"$archive/$id.yml"
    printf 'resolved: %s\nresolution: %s\n' "$(date +%F)" "$(jq -Rn --arg v "$reason" '$v')" >>"$archive/$id.yml"
    decided+=("$id")
  done < <(jq -r '.decisions[] | [.id, .decision, (.reason | gsub("[\t\n]"; " "))] | @tsv' "$run/reviewer.json")

  summary=$(jq -r '.decisions | group_by(.decision) | map("\(length) \(.[0].decision)") | join(", ")' "$run/reviewer.json")
  record() { # $1=pr url or null
    metric kind '"review"' batch "$n" candidates "$(wc -w <<<"$batch_ids")" \
      decisions "$(jq -c '.decisions | group_by(.decision) | map({(.[0].decision): length}) | add // {}' "$run/reviewer.json")" \
      tokens_in "$(jq '.usage | (.input_tokens + .cache_read_input_tokens + .cache_creation_input_tokens)' "$run/reviewer-raw.json")" \
      tokens_out "$(jq '.usage.output_tokens' "$run/reviewer-raw.json")" \
      cost_usd "$(jq '.total_cost_usd // null' "$run/reviewer-raw.json")" \
      seconds "$(($(date +%s) - started))" pr "$1"
  }
  git -C "$wt" add -A
  if git -C "$wt" diff --cached --quiet; then
    record null
    log "reviewer $n: ${summary:-no decisions}; nothing to commit"
    return 0
  fi

  title=$(jq -r .pr_title "$run/reviewer.json")
  {
    jq -r .pr_summary "$run/reviewer.json"
    printf '\n## Decisions\n\n| Candidate | Decision | Why |\n|---|---|---|\n'
    jq -r '.decisions[] | "| `\(.id)` | \(.decision) | \(.reason | gsub("[|\n]"; " ")) |"' "$run/reviewer.json"
    if [[ $n -eq 1 && -s $other_pending ]]; then
      printf '\n## For other repos\n\nLessons that apply to one other repo only. This PR changes nothing for them; carry them over by hand.\n\n'
      jq -r '"- **\(.repo)**: \(.lesson | gsub("\n"; " ")) (\(.evidence | join("; ")))"' "$other_pending"
    fi
    printf '\nOpened by the learning review (agent-learning-review), refs #673.\n'
  } >"$run/pr-body.md"

  # A worktree never entered through `nix develop` has no pre-commit config;
  # merge-gate runs the hooks.
  git -C "$wt" commit -q --no-verify -m "$title" -m "Learning review: $summary."
  # Push over HTTPS with gh's token: a user service has no SSH agent.
  git -C "$wt" -c credential.helper='!gh auth git-credential' \
    push -q "https://github.com/$(cd "$wt" && gh repo view --json nameWithOwner -q .nameWithOwner)" "$branch"
  url=$(cd "$wt" && gh pr create --base main --head "$branch" --title "$title" --body-file "$run/pr-body.md")

  local agent_surface='^(\.agents/|\.claude/|\.codex/|CLAUDE\.md$|hosts/[^/]+/CLAUDE\.md$|docs/|tests/)'
  outside=$(git -C "$wt" diff --name-only HEAD~1 | grep -Ev "$agent_surface" || true)
  if [[ $auto_merge == 1 && -z $outside ]]; then
    (cd "$wt" && gh pr merge "$url" --auto --squash --delete-branch)
    verdict="auto-merges when merge-gate passes"
  else
    verdict="waiting for you${outside:+ (touches $(tr '\n' ' ' <<<"$outside"))}"
  fi

  # The PR now carries the decided candidates (and batch 1 the notes); drop
  # them from the queues.
  for id in "${decided[@]}"; do mv "$inbox/$id.yml" "$state/processed/"; done
  if [[ $n -eq 1 && -s $other_pending ]]; then
    cat "$other_pending" >>"$other_listed"
    tail -n 200 "$other_listed" >"$run/other-listed" && mv "$run/other-listed" "$other_listed"
    : >"$other_pending"
  fi
  record "\"$url\""
  notify "Learning review: $summary" "$title. $verdict. $url"
  log "reviewer $n opened $url ($verdict)"
}

git -C "$repo" fetch -q origin main
pids=()
for i in "${!batches[@]}"; do
  review_batch "$((i + 1))" "${batches[$i]}" &
  pids+=($!)
done
failed=0
for pid in "${pids[@]}"; do wait "$pid" || failed=$((failed + 1)); done
date +%s >"$state/last-reviewed"
[[ $failed -eq 0 ]] || exit 1
