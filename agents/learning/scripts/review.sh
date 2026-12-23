#!/usr/bin/env bash
# runtime.sh (sourced below) sets the shared paths: repo, state, inbox, ...
# shellcheck disable=SC1091,SC2154
# Review gate and reviewers. Decides whether a review is due, splits the
# reviewable candidates into batches, and runs a reviewer per batch, each in its
# own worktree of its repo's default branch with its own PR: the primary repo
# (~/nix) or the one the candidates name in `repo:`. See ../README.md.
#
# usage: review.sh [--force] [--plan]
#   --force  review whatever is reviewable, even below the threshold
#   --plan   print the decision and the batches, change nothing
#
# A review is due when at least AGENT_LEARNING_REVIEW_AT (5) candidates are
# reviewable, or at least one is and the last review was
# AGENT_LEARNING_REVIEW_DAYS (7) or more days ago. Reviewable: open, or deferred
# with deferred_until passed. Batches hold up to 8 candidates of one repo,
# grouped by the area they target so two PRs rarely touch the same files; at most
# AGENT_LEARNING_MAX_REVIEWERS (2) run at once, one when Claude's 5-hour usage
# is at 70% or more, none at 90%. The rest wait for the next run.
#
# Environment: see runtime.sh, plus
#   AGENT_LEARNING_REVIEWER_MODEL (default opus), AGENT_LEARNING_AUTO_MERGE 1|0
#   AGENT_LEARNING_USAGE_FILE  Claude rate-limit snapshot (default ~/.local/state/agent-usage/claude.json)
set -euo pipefail

script_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
prompts=$script_dir/../prompts

# The gate and the batching against fake inboxes, then publication with a
# stand-in reviewer; no model runs.
if [[ ${1:-} == --self-test ]]; then
  tmp=$(mktemp -d)
  trap 'rm -rf "$tmp"' EXIT
  export XDG_STATE_HOME=$tmp/state AGENT_LEARNING_INBOX=$tmp/inbox AGENT_LEARNING_USAGE_FILE=$tmp/usage.json
  fail() {
    echo "review.sh self-test: $*" >&2
    exit 1
  }
  candidate() { # id status target [deferred_until] [repo]
    printf 'id: %s\nstatus: %s\ntargets: [%s]\n%s%s' "$1" "$2" "$3" "${4:+deferred_until: $4$'\n'}" "${5:+repo: $5$'\n'}" >"$tmp/inbox/$1.yml"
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

  # A batch holds one repo's candidates; the primary's carry no label.
  reset
  for i in 1 2 3; do candidate "n$i" open scripts; done
  candidate t1 open research "" trading
  candidate t2 open research "" trading
  out=$(plan)
  [[ $(wc -l <<<"$out") == 2 && $out == *"batch 1: n1 n2 n3"* && $out == *"[trading]: t1 t2"* ]] ||
    fail "repos mixed or unlabelled: $out"
  candidate n4 open scripts "" nix
  [[ $(plan) == *"batch 1: n1 n2 n3 n4"* ]] || fail "repo: nix is the primary: $(plan)"

  # While a mining pass holds its lock, the gate waits for it.
  flock "$tmp/state/agent-learning/mine.lock" bash -c "[[ -z \$(bash '$0' --plan 2>/dev/null) ]]" ||
    fail "the gate ran while mining held its lock"

  printf '{"at": %s, "rate_limits": {"five_hour": {"used_percentage": 75}}}' "$(date +%s)" >"$tmp/usage.json"
  [[ $(plan | wc -l) == 1 ]] || fail "75% usage: expected one reviewer"
  printf '{"at": %s, "rate_limits": {"five_hour": {"used_percentage": 95}}}' "$(date +%s)" >"$tmp/usage.json"
  [[ -z $(plan) ]] || fail "95% usage: expected to wait"
  printf '{"at": %s, "rate_limits": {"five_hour": {"used_percentage": 95}}}' "$(($(date +%s) - 7200))" >"$tmp/usage.json"
  [[ $(plan | wc -l) == 2 ]] || fail "stale usage snapshot should be ignored"

  # A whole review with a stand-in reviewer and GitHub: `claude` promotes the
  # batch and edits a file, `gh` answers unless $tmp/offline exists, and git
  # pushes to a local repository instead of github.com.
  mkdir -p "$tmp/bin" "$tmp/home"
  cat >"$tmp/bin/claude" <<'STUB'
cat >/dev/null
echo run >>"$STUBS/claude-runs"
[[ ! -e $STUBS/crash ]] || exit 1
[[ ! -e $STUBS/hang ]] || { echo $$ >"$STUBS/hanging"; exec sleep 20; }
echo lesson >>docs.md
printf '%s' '{"usage":{"input_tokens":1,"output_tokens":1,"cache_read_input_tokens":0,"cache_creation_input_tokens":0},"total_cost_usd":1,
  "structured_output":{"decisions":[{"id":"c1","decision":"promoted","reason":"good"}],"pr_title":"Add the lesson","pr_summary":"One lesson."}}'
STUB
  cat >"$tmp/bin/gh" <<'STUB'
[[ "$1 $2" != "pr create" || ! -e $STUBS/slow ]] || { echo $$ >"$STUBS/hanging"; exec sleep 20; }
[[ ! -e $STUBS/offline ]] || { echo "error connecting to api.github.com" >&2; exit 1; }
case "$1 $2" in
"repo view") echo owner/repo ;;
"pr create") echo https://github.com/owner/repo/pull/1 ;;
esac
STUB
  for stub in claude gh; do
    sed -i "1i #!$(command -v bash)" "$tmp/bin/$stub"
    chmod +x "$tmp/bin/$stub"
  done
  fake_git() { git -c user.name=t -c user.email=t@example.org "$@"; }
  git init -q --bare -b main "$tmp/remotes/owner/repo"
  git init -q -b main "$tmp/home/nix"
  fake_git -C "$tmp/home/nix" commit -q --allow-empty -m start
  git -C "$tmp/home/nix" remote add origin "$tmp/remotes/owner/repo"
  git -C "$tmp/home/nix" push -q origin main
  review() {
    env -u AGENT_LEARNING_WORKTREES -u AGENT_LEARNING_NTFY_URL -u AGENT_NTFY_URL \
      HOME="$tmp/home" STUBS="$tmp" PATH="$tmp/bin:$PATH" \
      AGENT_LEARNING_REPO="$tmp/home/nix" AGENT_LEARNING_RETRY_SECONDS=0 \
      GIT_CONFIG_COUNT=3 GIT_CONFIG_KEY_0=user.name GIT_CONFIG_VALUE_0=t \
      GIT_CONFIG_KEY_1=user.email GIT_CONFIG_VALUE_1=t@example.org \
      GIT_CONFIG_KEY_2="url.$tmp/remotes/.insteadOf" GIT_CONFIG_VALUE_2=https://github.com/ \
      bash "$0" --force 2>"$tmp/err"
  }
  branches() { git -C "$1" for-each-ref --format='%(refname:short)' 'refs/heads/learning-review-*'; }

  # Offline when the reviewer finishes: its commit stays on a local branch and
  # the batch is parked rather than reviewed again.
  reset
  candidate c1 open scripts
  touch "$tmp/offline"
  ! review || fail "a review that could not be published succeeded"
  kept=$(branches "$tmp/home/nix")
  [[ -n $kept ]] || fail "offline: the reviewer's work is gone: $(cat "$tmp/err")"
  [[ $(git -C "$tmp/home/nix" show "$kept:docs.md") == lesson ]] || fail "offline: the branch lacks the work"
  for want in '^status: deferred' "$kept"; do
    grep -q "$want" "$tmp/inbox/c1.yml" || fail "offline: the batch is not parked: $(cat "$tmp/inbox/c1.yml")"
  done
  git -C "$tmp/home/nix" branch -qD "$kept"

  # Online: pushed, retired from the inbox, nothing left behind.
  reset
  candidate c1 open scripts
  rm "$tmp/offline"
  review || fail "online review failed: $(cat "$tmp/err")"
  [[ -n $(branches "$tmp/remotes/owner/repo") ]] || fail "online: nothing was pushed"
  [[ ! -e $tmp/inbox/c1.yml && -z $(branches "$tmp/home/nix") ]] || fail "online: the batch was not retired"

  # A repo without a checkout here: its batch is parked without a reviewer, and
  # the review succeeds, but not when another batch in it fails.
  rm -f "$tmp/claude-runs"
  reset
  candidate g1 open research "" gone
  review || fail "no checkout: the review failed: $(cat "$tmp/err")"
  [[ ! -e $tmp/claude-runs ]] || fail "no checkout: a reviewer ran"
  grep -q '^deferred_reason: "no checkout of gone' "$tmp/inbox/g1.yml" || fail "no checkout: the batch is not parked"
  reset
  candidate g1 open research "" gone
  candidate c1 open scripts
  touch "$tmp/crash"
  ! review || fail "a crashed review succeeded next to a parked batch"
  rm "$tmp/crash"

  # A reviewer that crashes, or is stopped, is not started again by the next
  # hourly gate, however many candidates wait; it is after two days.
  parked() { # $1=what happened
    [[ $(wc -l <"$tmp/claude-runs") == 1 ]] || fail "$1: expected one run"
    grep -q '^status: deferred' "$tmp/inbox/c1.yml" || fail "$1: the batch is not parked: $(cat "$tmp/err")"
    [[ -z $(plan) ]] || fail "$1: the next gate would pay for it again"
    grep -q 'no review due' "$tmp/err" || fail "$1: the next gate did not decide: $(cat "$tmp/err")"
    [[ -z $(branches "$tmp/home/nix") ]] || fail "$1: left a branch"
    sed -i 's/^deferred_until:.*/deferred_until: 2000-01-01/' "$tmp"/inbox/*.yml
    [[ -n $(plan) ]] || fail "$1: never reviewed again"
    rm "$tmp/claude-runs"
  }
  rm -f "$tmp/claude-runs"
  reset
  for i in 1 2 3 4 5; do candidate "c$i" open scripts; done
  touch "$tmp/crash"
  ! review || fail "a crashed review succeeded"
  rm "$tmp/crash"
  parked "crash"

  reset
  for i in 1 2 3 4 5; do candidate "c$i" open scripts; done
  touch "$tmp/hang"
  # All of it gets the signal, as in a unit: its process group, and the
  # reviewer, which `timeout` puts in another.
  stop_while_hanging() {
    rm -f "$tmp/hanging"
    set -m
    review &
    job=$!
    set +m
    for _ in $(seq 100); do
      [[ ! -s $tmp/hanging ]] || break
      sleep 0.1
    done
    kill -TERM -- "-$job" "$(<"$tmp/hanging")"
    ! wait "$job" || fail "a stopped review succeeded"
  }
  stop_while_hanging
  # The batch's own clean-up can end after the script.
  for _ in $(seq 50); do
    [[ -n $(branches "$tmp/home/nix") ]] || break
    sleep 0.1
  done
  rm "$tmp/hang"
  parked "stopped"

  # Stopped once the work is committed, but before its PR is open: the branch
  # stays, and the parked batch names it.
  reset
  candidate c1 open scripts
  touch "$tmp/slow"
  stop_while_hanging
  for _ in $(seq 50); do
    ! grep -q '^status: deferred' "$tmp/inbox/c1.yml" || break
    sleep 0.1
  done
  rm "$tmp/slow"
  kept=$(branches "$tmp/home/nix")
  [[ -n $kept ]] || fail "stopped while publishing: the reviewer's work is gone"
  [[ $(git -C "$tmp/home/nix" show "$kept:docs.md") == lesson ]] || fail "stopped while publishing: the branch lacks the work"
  grep -q "$kept" "$tmp/inbox/c1.yml" || fail "stopped while publishing: the batch does not name the branch: $(cat "$tmp/inbox/c1.yml")"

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
if used=$(claude_five_hour_used "$usage_file"); then
  if ((used >= 90)); then
    log "review due ($why) but Claude's 5-hour usage is at $used%; waiting"
    exit 0
  elif ((used >= 70)); then
    reviewers=1
  fi
fi

# ---------------------------------------------------------------- 2. batches
# A batch never mixes repos: each gets one worktree and one PR. Within a repo,
# area: the top directory of a candidate's first target ("hosts/main/x" ->
# "hosts"), or "misc".
# Targets are a one-line list, JSON or bare YAML: ["scripts", "x"] or [hosts/main/y].
area() {
  local first
  first=$(sed -n 's/^targets:[[:space:]]*\[[[:space:]]*["'"'"']\{0,1\}\([^]/,"'"'"']*\).*/\1/p' "$inbox/$1.yml" | head -1)
  first=${first%%[[:space:]]*}
  printf '%s\n' "${first:-misc}" | tr '[:upper:]' '[:lower:]'
}
declare -A by_group=() by_repo=()
for id in "${ids[@]}"; do
  r=$(candidate_repo "$inbox/$id.yml")
  by_group["$r $(area "$id")"]+="$id "
  by_repo[$r]+="$id "
done
batches=() batch_repos=() current=() current_repo=
flush() {
  if [[ ${#current[@]} -gt 0 ]]; then
    batches+=("${current[*]}")
    batch_repos+=("$current_repo")
  fi
  current=()
}
# Repos with the most candidates first, then their largest areas, so related
# candidates stay together.
while read -r r a; do
  [[ $r == "$current_repo" ]] || flush
  current_repo=$r
  read -ra members <<<"${by_group["$r $a"]}"
  # A second reviewer is a second Opus session: only split what one cannot take.
  for id in "${members[@]}"; do
    [[ ${#current[@]} -lt $batch_size ]] || flush
    current+=("$id")
  done
  # Start the next area in a fresh batch when this one is half full or more,
  # unless the whole repo fits one batch.
  [[ ${#current[@]} -lt $((batch_size / 2)) || $(wc -w <<<"${by_repo[$r]}") -le $batch_size ]] || flush
done < <(for g in "${!by_group[@]}"; do
  r=${g% *}
  printf '%s %s %s %s\n' "$(wc -w <<<"${by_repo[$r]}")" "$(wc -w <<<"${by_group[$g]}")" "$r" "${g#* }"
done | sort -k1,1rn -k3,3 -k2,2rn | cut -d' ' -f3-)
flush
batches=("${batches[@]:0:$reviewers}")
batch_repos=("${batch_repos[@]:0:$reviewers}")

log "review due: $why; ${#batches[@]} reviewer(s)"
if [[ $plan -eq 1 ]]; then
  for i in "${!batches[@]}"; do
    label=
    [[ ${batch_repos[$i]} == "$primary" ]] || label=" [${batch_repos[$i]}]"
    printf 'batch %d%s: %s\n' "$((i + 1))" "$label" "${batches[$i]}"
  done
  exit 0
fi
use_claude_token

# ---------------------------------------------------------------- 3. reviewers
# Runs a command until it succeeds, for two minutes: a laptop that slept during
# the review resumes it before the network is back.
retry() {
  local try
  for try in 1 2 3 4 5; do
    "$@" && return 0
    [[ $try -eq 5 ]] || sleep "${AGENT_LEARNING_RETRY_SECONDS:-30}"
  done
  return 1
}

# Pushes the batch's branch and opens its PR; sets url. Uses review_batch's
# locals. Every step is chained: errexit does not apply under `retry`.
push_branch() {
  local slug
  # Push over HTTPS with gh's token: a user service has no SSH agent.
  slug=$(cd "$wt" && gh repo view --json nameWithOwner -q .nameWithOwner) && [[ -n $slug ]] &&
    git -C "$wt" -c credential.helper='!gh auth git-credential' push -q "https://github.com/$slug" "$branch"
}
open_pr() { # gh pr create arguments
  url=$(cd "$wt" && gh pr create --base "$base" --head "$branch" "$@") && [[ -n $url ]] && return 0
  # An earlier try may have opened it and lost the answer.
  url=$(cd "$wt" && gh pr view "$branch" --json url -q .url 2>/dev/null) && [[ -n $url ]]
}
publish() { # gh pr create arguments
  retry push_branch && retry open_pr "$@"
}

# GitHub could not be reached. The reviewer's work is committed: keep its
# branch, and park the batch so that it is not reviewed, and paid for, again
# within the hour.
keep_branch() {
  local note="reviewed, but the PR could not be opened; the work is on the local branch $branch in $rp"
  # shellcheck disable=SC2086 # ids are words
  park "$note" $batch_ids
  log "reviewer $n: $note"
  notify "Learning review could not be published" "Batch $n: $note. Decisions: $run/reviewer.json" high
}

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
    touch "$run/keep-branch" # until the PR has it: a stop would delete the branch
    git -C "$wt" commit -q --no-verify -m "Learning review batch $n (unfinished): decisions missing" \
      -m "The reviewer's work, kept because its structured output was missing. Review before merging."
    body=$(printf 'The learning reviewer for batch %s finished without its structured decisions, so nothing was archived. Its changes are on this branch; its last message is below. Candidates: %s\n\n---\n\n%s\n\nOpened by the learning review (agent-learning-review), refs #673.\n' \
      "$n" "$batch_ids" "$(cat "$run/reviewer-result.md")")
    if publish --draft --title "Learning review batch $n needs a look: decisions missing" --body "$body"; then
      note="$note; its work is in $url"
      rm -f "$run/keep-branch"
    else
      url=
      note="$note; the PR could not be opened, its work is on the local branch $branch in $rp"
    fi
  fi
  # shellcheck disable=SC2086 # ids are words
  park "$note" $batch_ids
  metric kind '"review"' batch "$n" candidates "$(wc -w <<<"$batch_ids")" decisions '{"unparsed":1}' \
    tokens_in "$(jq '.usage | (.input_tokens + .cache_read_input_tokens + .cache_creation_input_tokens)' "$run/reviewer-raw.json" 2>/dev/null || echo null)" \
    tokens_out "$(jq '.usage.output_tokens // null' "$run/reviewer-raw.json" 2>/dev/null || echo null)" \
    cost_usd "$(jq '.total_cost_usd // null' "$run/reviewer-raw.json" 2>/dev/null || echo null)" \
    seconds "$(($(date +%s) - started))" pr "$([[ -n ${url:-} ]] && printf '"%s"' "$url" || echo null)"
  log "reviewer $n: $note"
  notify "Learning reviewer needs a look" "Batch $n: $note" high
}

# The reviewer crashed or was stopped (a reboot, the time limit). It may have
# been paid for, and the hourly gate would start it again at once, so the batch
# waits: until the day after tomorrow, as "tomorrow" can be minutes away.
# Uses review_batch's locals.
park_crashed() { # $1=what happened
  local note=$1
  [[ ! -e $run/keep-branch ]] || note="$note; its work is on the local branch $branch in $rp"
  # shellcheck disable=SC2086 # ids are words
  park_days=2 park "$note; see $run" $batch_ids
}

# Parks a batch that cannot be reviewed now for $park_days days, with the reason.
park_days=7
park() { # $1=reason, then ids
  local note=$1 id
  shift
  for id in "$@"; do
    [[ -f $inbox/$id.yml ]] || continue
    sed -i '/^deferred_until:/d; /^deferred_reason:/d; s/^status:.*/status: deferred/' "$inbox/$id.yml"
    printf 'deferred_until: %s\ndeferred_reason: %s\n' "$(date -d "+$park_days days" +%F)" "$(jq -Rn --arg v "$note" '$v')" >>"$inbox/$id.yml"
  done
}

review_batch() { # $1=batch number, $2=space-separated ids, $3=repo name, $4=1 if it lists the other-repo notes
  local n=$1 batch_ids=$2 name=$3 lists_notes=$4 run started branch wt archive url title summary verdict outside
  local rp base tree is_primary=0
  local -a decided=()
  [[ $name != "$primary" ]] || is_primary=1
  if ! rp=$(repo_path "$name"); then
    # shellcheck disable=SC2086 # ids are words
    park "no checkout of $name with a GitHub origin under ~" $batch_ids
    log "reviewer $n: no checkout of $name; batch parked for 7 days"
    # Handled, and the reason is in the candidates: not a failed review.
    return 0
  fi
  run=$(new_run "review$n")
  started=$(date +%s)
  branch=learning-review-$(basename "$run")
  if [[ $is_primary -eq 1 ]]; then tree=$worktrees; else tree=$HOME/.local/share/worktrees/$(basename "$rp"); fi
  wt=$tree/$branch
  base=$(git -C "$rp" symbolic-ref --short refs/remotes/origin/HEAD 2>/dev/null || echo origin/main)
  base=${base#origin/}
  git -C "$rp" fetch -q origin "$base"
  git -C "$rp" worktree add -q -b "$branch" "$wt" "origin/$base"
  # Each batch runs in its own background subshell, so its exit cleans up.
  trap 'exit 143' TERM INT
  # shellcheck disable=SC2064 # expand now: each batch has its own worktree
  trap "[[ \$? -ne 143 ]] || park_crashed 'the reviewer was stopped'; git -C '$rp' worktree remove --force '$wt' 2>/dev/null; [[ -e '$run/keep-branch' ]] || git -C '$rp' branch -D '$branch' >/dev/null 2>&1" EXIT

  {
    cat "$prompts/reviewer.md"
    [[ $is_primary -eq 1 ]] || sed "s|<REPO>|$name|g" "$prompts/reviewer-other-repo.md"
    printf '\nRepo: %s\nScripts: %s\nLoop docs: %s\nInbox: %s\nToday: %s\nBatch (review exactly these, no others): %s\n' \
      "$name" "$script_dir" "$repo/agents/learning/README.md" "$inbox" "$(date +%F)" "$batch_ids"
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
      park_crashed "the reviewer crashed"
      notify "Learning reviewer failed" "Batch $n, tried again in 2 days. Run dir $run" high
      return 1
    }
  if ! claude_structured <"$run/reviewer-raw.json" >"$run/reviewer.json"; then
    salvage
    return 1
  fi
  jq -c --arg d "$(date +%F)" '.other_repos[]? | . + {date: $d}' "$run/reviewer.json" >>"$other_pending"

  # Archive what was decided: in the primary repo, committed by its PR; for
  # another repo, only in the state directory (the PR body has the decisions),
  # so coursework and similar repos do not collect learning files. The miner
  # dedupes against both. A deferred candidate stays in the inbox, marked, and
  # is not reviewable again for 30 days.
  if [[ $is_primary -eq 1 ]]; then archive=$wt/.agents/learning/candidates/archive; else archive=$run/decided; fi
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
  # Decided candidates leave the inbox once their record is safe: in the PR
  # for the primary repo, in processed/ for another.
  retire() {
    local id
    for id in "${decided[@]}"; do
      if [[ $is_primary -eq 1 ]]; then mv "$inbox/$id.yml" "$state/processed/"; else mv "$archive/$id.yml" "$state/processed/" && rm -f "$inbox/$id.yml"; fi
    done
  }
  git -C "$wt" add -A
  if git -C "$wt" diff --cached --quiet; then
    record null
    retire
    log "reviewer $n ($name): ${summary:-no decisions}; nothing to commit"
    [[ $is_primary -eq 1 || ${#decided[@]} -eq 0 ]] ||
      notify "Learning review ($name): $summary" "No changes. Reasons in $state/processed/ and $run/reviewer.json."
    return 0
  fi

  title=$(jq -r .pr_title "$run/reviewer.json")
  {
    jq -r .pr_summary "$run/reviewer.json"
    printf '\n## Decisions\n\n| Candidate | Decision | Why |\n|---|---|---|\n'
    jq -r '.decisions[] | "| `\(.id)` | \(.decision) | \(.reason | gsub("[|\n]"; " ")) |"' "$run/reviewer.json"
    if [[ $lists_notes -eq 1 && -s $other_pending ]]; then
      printf '\n## For other repos\n\nLessons that apply to one other repo only. This PR changes nothing for them; carry them over by hand.\n\n'
      jq -r '"- **\(.repo)**: \(.lesson | gsub("\n"; " ")) (\(.evidence | join("; ")))"' "$other_pending"
    fi
    printf '\nOpened by the learning review (agent-learning-review), refs #673.\n'
  } >"$run/pr-body.md"

  # A worktree never entered through `nix develop` has no pre-commit config;
  # merge-gate runs the hooks.
  touch "$run/keep-branch" # until the PR has it: a stop would delete the branch
  git -C "$wt" commit -q --no-verify -m "$title" -m "Learning review: $summary."
  if ! publish --title "$title" --body-file "$run/pr-body.md"; then
    record null
    keep_branch
    return 1
  fi
  rm -f "$run/keep-branch"

  # Only the primary repo has merge-gate behind its agent surface; every other
  # repo's PR waits for the user.
  local agent_surface='^(\.agents/|\.claude/|\.codex/|agents/learning/|CLAUDE\.md$|hosts/[^/]+/(CLAUDE\.md$|runbooks/)|docs/|tests/)'
  outside=$(git -C "$wt" diff --name-only HEAD~1 | grep -Ev "$agent_surface" || true)
  if [[ $is_primary -eq 0 ]]; then
    verdict="waiting for you ($name)"
  elif [[ $auto_merge == 1 && -z $outside ]]; then
    # The PR is open either way, so a failure here must not leave the batch in
    # the inbox to be reviewed again.
    if (cd "$wt" && gh pr merge "$url" --auto --squash --delete-branch); then
      verdict="auto-merges when merge-gate passes"
    else
      verdict="waiting for you (auto-merge could not be enabled)"
    fi
  else
    verdict="waiting for you${outside:+ (touches $(tr '\n' ' ' <<<"$outside"))}"
  fi

  # The PR now carries the decided candidates (and the lister the notes); drop
  # them from the queues.
  retire
  if [[ $lists_notes -eq 1 && -s $other_pending ]]; then
    cat "$other_pending" >>"$other_listed"
    tail -n 200 "$other_listed" >"$run/other-listed" && mv "$run/other-listed" "$other_listed"
    : >"$other_pending"
  fi
  record "\"$url\""
  notify "Learning review${name:+ ($name)}: $summary" "$title. $verdict. $url"
  log "reviewer $n opened $url ($verdict)"
}

# The first batch for the primary repo lists the notes for repos the loop
# cannot open PRs in.
lister=-1
for i in "${!batches[@]}"; do
  if [[ ${batch_repos[$i]} == "$primary" ]]; then
    lister=$i
    break
  fi
done
pids=()
for i in "${!batches[@]}"; do
  review_batch "$((i + 1))" "${batches[$i]}" "${batch_repos[$i]}" "$([[ $i -eq $lister ]] && echo 1 || echo 0)" &
  pids+=($!)
done
failed=0
for pid in "${pids[@]}"; do wait "$pid" || failed=$((failed + 1)); done
date +%s >"$state/last-reviewed"
[[ $failed -eq 0 ]] || exit 1
