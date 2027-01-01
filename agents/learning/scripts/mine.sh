#!/usr/bin/env bash
# runtime.sh (sourced below) sets the shared paths: repo, state, inbox, ...
# shellcheck disable=SC1091,SC2154
# Mining: digest the sessions since the last pass, ask the miner for
# candidates, file them in the inbox. Runs daily; see ../README.md.
#
# usage: mine.sh [--replay RUN_DIR] [--no-review] | --self-test
#   --replay RUN_DIR  run the miner again on RUN_DIR's saved prompt and print
#                     its candidates without filing them, to compare a prompt
#                     or model change on the same input
#   --no-review       do not start the review gate afterwards
#
# Exits 75, without an alert, when the miners failed and the last one was out of
# usage: `last-mined` stays, and the unit tries again in an hour. Once nothing
# has been mined for 3 days it fails like any other error.
#
# 1. digest.py condenses the sessions in every project since `last-mined`
#    (bounded; see its size caps).
# 2. The miner (Codex by default, Claude Sonnet as fallback; no tools, a short
#    system prompt instead of the agent harness's) turns the digest into
#    candidates, deduplicated against the inbox and archive. Lessons for one
#    other repo are kept as notes for the next PR.
# 3. The candidates are validated, then filed together; one line goes to
#    metrics.jsonl.
# 4. The review gate (review.sh) decides whether a review is due.
#
# Environment: see runtime.sh, plus
#   AGENT_LEARNING_MINER  codex|claude (default codex)
#   AGENT_LEARNING_MINER_MODEL (Codex), AGENT_LEARNING_CLAUDE_MINER_MODEL (fallback)
set -euo pipefail

script_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
prompts=$script_dir/../prompts

# Usage limits against stub CLIs; nothing is sent anywhere.
# shellcheck disable=SC2016 # the stubs expand their own variables
if [[ ${1:-} == --self-test ]]; then
  tmp=$(mktemp -d)
  trap 'rm -rf "$tmp"' EXIT
  mkdir -p "$tmp/bin" "$tmp/state/agent-learning"
  export HOME=$tmp XDG_STATE_HOME=$tmp/state PATH=$tmp/bin:$PATH STUB=$tmp
  unset AGENT_LEARNING_MINER AGENT_LEARNING_INBOX AGENT_NTFY_URL AGENT_LEARNING_NTFY_URL
  export LEARNING_ARCHIVE=$tmp/archive
  mkdir -p "$LEARNING_ARCHIVE"
  # The digest needs sessions; stand in for it, and pass other python3 calls on.
  python=$(command -v python3)
  printf '#!%s\ncase "$*" in *digest.py*) printf "# Digest\\n2 sessions (stub)\\n" ;; *) exec %s "$@" ;; esac\n' "$BASH" "$python" >"$tmp/bin/python3"
  printf '#!%s\ncat >/dev/null; cat "$STUB/codex.jsonl"; exit 1\n' "$BASH" >"$tmp/bin/codex"
  printf '#!%s\ncat >/dev/null; cat "$STUB/claude.json"; exit "$(cat "$STUB/claude.rc")"\n' "$BASH" >"$tmp/bin/claude"
  chmod +x "$tmp"/bin/*
  # expect NAME WANT_EXIT HOURS_SINCE_MINED CLAUDE_EXIT CLAUDE_JSON
  expect() {
    local rc=0 mined
    mined=$(($(date +%s) - $3 * 3600))
    echo "$mined" >"$tmp/state/agent-learning/last-mined"
    echo "$4" >"$tmp/claude.rc"
    echo "$5" >"$tmp/claude.json"
    bash "$0" --no-review >"$tmp/out" 2>&1 || rc=$?
    [[ $rc == "$2" ]] || {
      echo "mine.sh self-test: $1: exit $rc, want $2" >&2
      cat "$tmp/out" >&2
      exit 1
    }
    [[ $rc == 0 || $(<"$tmp/state/agent-learning/last-mined") == "$mined" ]] || {
      echo "mine.sh self-test: $1: last-mined moved" >&2
      exit 1
    }
  }
  limit='{"is_error":true,"api_error_status":429,"result":"You have hit your 5-hour limit"}'
  printf '%s\n' '{"type":"turn.started"}' '{"type":"turn.failed","error":{"message":"You have hit your usage limit."}}' >"$tmp/codex.jsonl"
  expect "both out of usage" 75 30 1 "$limit"
  grep -q 'codex: You have hit your usage limit' "$tmp/out" || {
    echo "mine.sh self-test: no reason logged" >&2; exit 1
  }
  expect "out of usage for too long" 1 80 1 "$limit"
  expect "offline" 75 30 1 '{"is_error":true,"api_error_status":null,"result":"API Error: Can'"'"'t reach the API server (EAI_AGAIN)"}'
  expect "out of time" 75 30 124 ''
  expect "another error" 1 30 1 '{"is_error":true,"api_error_status":401,"result":"Invalid token"}'
  expect "no output" 1 30 1 ''
  # last-mined is when the pass began, so what a session writes while the miner
  # runs (here for over a second) is in the next digest.
  printf '#!%s\ncat >/dev/null; sleep 1.1; date +%%s >"$STUB/written"; cat "$STUB/claude.json"\n' "$BASH" >"$tmp/bin/claude"
  expect "the fallback works" 0 30 0 '{"structured_output":{"candidates":[]},"usage":{}}'
  (($(<"$tmp/state/agent-learning/last-mined") < $(<"$tmp/written"))) || {
    echo "mine.sh self-test: a session written while mining is skipped" >&2
    exit 1
  }
  printf '#!%s\ncat >/dev/null; cat "$STUB/claude.json"; exit "$(cat "$STUB/claude.rc")"\n' "$BASH" >"$tmp/bin/claude"
  AGENT_LEARNING_MINER=claude expect "claude only" 75 30 1 "$limit"

  # Every write to the inbox can start the review gate, so a pass moves its
  # candidates there in one step, without the invalid ones. `mv` logs its target.
  printf '#!%s\nprintf "%%s\\n" "${@: -1}" >>"$STUB/moves"; exec %s "$@"\n' "$BASH" "$(command -v mv)" >"$tmp/bin/mv"
  chmod +x "$tmp/bin/mv"
  expect "candidates are filed" 0 30 0 "$(jq -cn '{usage: {}, structured_output: {candidates: [
    ("one", "two", "three", "bad") | {slug: ., scope: "repo", type: "repo-fix", best_form: "test",
      route: (if . == "bad" then "nowhere" else "implement-fix" end),
      observation: "x", proposed_upgrade: "x", evidence: ["x"], targets: ["scripts"]}]}}')"
  inbox=$tmp/state/agent-learning/inbox
  names=$(find "$inbox" -type f -printf '%f\n' | cut -d- -f4- | sort | tr '\n' ' ')
  [[ $names == "one.yml three.yml two.yml " ]] || {
    echo "mine.sh self-test: filed: $names" >&2
    cat "$tmp/out" >&2
    exit 1
  }
  [[ $(grep -c "^$inbox" "$tmp/moves") == 1 ]] || {
    echo "mine.sh self-test: the inbox was not filled in one step" >&2
    exit 1
  }
  echo "mine.sh self-test: ok"
  exit 0
fi

# shellcheck source-path=SCRIPTDIR source=runtime.sh
. "$script_dir/runtime.sh"

replay="" review=1
while [[ $# -gt 0 ]]; do
  case $1 in
  --replay)
    replay=${2:?--replay takes a run directory}
    shift 2
    ;;
  --no-review)
    review=0
    shift
    ;;
  *)
    echo "usage: $0 [--replay RUN_DIR] [--no-review]" >&2
    exit 2
    ;;
  esac
done

miner=${AGENT_LEARNING_MINER:-codex}
miner_model=${AGENT_LEARNING_MINER_MODEL:-}
# Held while mining, so the review gate waits for the whole pass (review.sh).
exec 8>"$state/mine.lock"
if ! flock -n 8; then
  log "a mining pass is already running"
  exit 0
fi
run=$(new_run mine)
started=$(date +%s)
on_exit() {
  local rc=$?
  [[ $rc -eq 0 ]] || notify "Learning miner failed" "Exit $rc. Run dir $run" high
}
trap on_exit EXIT

# ---------------------------------------------------------------- 1. digest
if [[ -n $replay ]]; then
  cp "$replay/miner-prompt.md" "$run/miner-prompt.md"
  sessions=null
else
  since=$(cat "$state/last-mined" 2>/dev/null || echo $(($(date +%s) - 7 * 86400)))
  python3 -I "$script_dir/digest.py" --repo "$repo" --worktrees "$worktrees" \
    --since "$since" >"$run/digest.md"
  # "N sessions (...)" on the digest's second line.
  sessions=$(sed -n '2s/^\([0-9]*\) session.*/\1/p' "$run/digest.md")
  sessions=${sessions:-0}
  log "digest: $(sed -n 2p "$run/digest.md")"
  if [[ $sessions -eq 0 ]]; then
    echo "$started" >"$state/last-mined"
    metric kind '"mine"' sessions 0 digest_bytes "$(wc -c <"$run/digest.md")" seconds "$(($(date +%s) - started))" filed 0
    log "no sessions since the last pass; nothing to mine"
    trap - EXIT
    [[ $review -eq 0 ]] || exec bash "$script_dir/review.sh"
    exit 0
  fi
  {
    cat "$prompts/miner.md"
    printf '\n## KNOWN (open inbox and archive; do not re-propose)\n\n'
    bash "$script_dir/index-candidates.sh" "$inbox" "$(learning_archive)" "$state/processed" |
      tail -n +2 | cut -f2,8 | sort -u | tail -n 300
    printf '\n## OTHER REPOS (already noted; do not repeat)\n\n'
    { cat "$other_pending" "$other_listed" 2>/dev/null || true; } | jq -r '"- \(.repo): \(.lesson | gsub("\n"; " "))"' | tail -n 100
    printf '\n## DIGEST\n\n'
    cat "$run/digest.md"
  } >"$run/miner-prompt.md"
fi

# ---------------------------------------------------------------- 2. miner
# Neither CLI's agent instructions are needed for a tool-free reading task, and
# they cost more than a day's digest: Codex's are ~26k tokens (~21k with this
# file), Claude Code's ~86k (~2k with --system-prompt and no skills or MCP).
system="You read a digest of coding-agent sessions and file learning candidates as JSON matching the given schema. Use only the digest; you have no tools."
printf '%s\n' "$system" >"$run/miner-system.md"
tokens_in=null tokens_out=null cost=null
mine_codex() {
  timeout 10m codex exec ${miner_model:+-m "$miner_model"} -s read-only --ephemeral \
    --skip-git-repo-check -C "$run" --json \
    -c "model_instructions_file=\"$run/miner-system.md\"" \
    --output-schema "$prompts/miner-schema.json" -o "$run/miner.json" - \
    <"$run/miner-prompt.md" >"$run/miner-codex.jsonl" 2>"$run/miner-codex.log" || return 1
  local usage
  usage=$(jq -c 'select(.type == "turn.completed") | .usage' "$run/miner-codex.jsonl" | tail -1)
  tokens_in=$(jq '.input_tokens // null' <<<"${usage:-null}")
  tokens_out=$(jq '.output_tokens // null' <<<"${usage:-null}")
}
# Returns the CLI's status: 124 when it ran out of time. A pass takes about a
# minute, but offline Claude Code keeps trying for 24 before it gives up.
mine_claude() {
  use_claude_token
  timeout 10m claude -p --model "${AGENT_LEARNING_CLAUDE_MINER_MODEL:-sonnet}" --tools "" \
    --disable-slash-commands --strict-mcp-config --system-prompt "$system" \
    --no-session-persistence --output-format json --json-schema "$(cat "$prompts/miner-schema.json")" \
    <"$run/miner-prompt.md" 2>"$run/miner-claude.log" >"$run/miner-claude.json" || return
  claude_structured <"$run/miner-claude.json" >"$run/miner.json" || return 1
  tokens_in=$(jq '.usage | (.input_tokens + .cache_read_input_tokens + .cache_creation_input_tokens)' "$run/miner-claude.json")
  tokens_out=$(jq '.usage.output_tokens' "$run/miner-claude.json")
  cost=$(jq '.total_cost_usd // null' "$run/miner-claude.json")
}
# The CLI's own error, on one line, for the journal.
codex_error() {
  jq -r 'select(.type == "turn.failed") | .error.message' "$run/miner-codex.jsonl" 2>/dev/null |
    tail -1 | cut -c1-200
}
claude_error() {
  jq -r 'select(.is_error) | .result | strings | gsub("\n"; " ")' "$run/miner-claude.json" 2>/dev/null |
    cut -c1-200
}
if [[ $miner == codex ]] && command -v codex >/dev/null && mine_codex; then
  agent=codex
else
  [[ $miner != codex ]] || log "codex miner failed (see $run); falling back to claude. codex: $(codex_error)"
  rc=0
  mine_claude || rc=$?
  if ((rc)); then
    log "claude miner failed (see $run). claude: $(claude_error)"
    if [[ -z $replay ]] && (($(date +%s) - since < 3 * 86400)) &&
      { ((rc == 124)) || jq -e '.api_error_status == 429 or ((.result | strings) | test("reach the API server"))' \
        "$run/miner-claude.json" >/dev/null 2>&1; }; then
      log "out of usage or offline; the same sessions are mined on the next try"
      # The reason is logged; hourly tries must not push out the kept runs.
      rm -rf "$run"
      trap - EXIT
      exit 75
    fi
    exit 1
  fi
  agent=claude
fi

if [[ -n $replay ]]; then
  jq . "$run/miner.json"
  metric kind '"replay"' agent "\"$agent\"" prompt_bytes "$(wc -c <"$run/miner-prompt.md")" \
    tokens_in "$tokens_in" tokens_out "$tokens_out" cost_usd "$cost" seconds "$(($(date +%s) - started))" \
    proposed "$(jq '.candidates | length' "$run/miner.json")"
  trap - EXIT
  exit 0
fi

# ---------------------------------------------------------------- 3. file
today=$(date +%F)
expires=$(date -d '+90 days' +%F)
filed=0 noted=0
# Validated here first, then moved to the inbox together: the inbox's path unit
# starts the review gate, and with it sops-nix.service, for each file that
# arrives on its own. On 2026-12-23 seven in a row ran sops-nix.service into its
# start limit and left it failed.
mkdir "$run/filed"
while IFS= read -r c; do
  q() { jq -r "$1" <<<"$c"; }
  id="$today-$(q .slug)"
  # A lesson for another project goes to that repo's reviewer when it is a
  # GitHub checkout under ~; anything else (a deleted repo, a folder that is
  # not one) stays a note for the user, as before.
  for_repo=$(q '.repo // empty')
  [[ $(q .scope) != global && -n $for_repo && $for_repo != "$primary" ]] || for_repo=
  if [[ -n $for_repo ]] && ! repo_path "$for_repo" >/dev/null; then
    jq -c --arg d "$today" '{repo, lesson: "\(.observation) \(.proposed_upgrade)", evidence, date: $d}' <<<"$c" >>"$other_pending"
    noted=$((noted + 1))
    continue
  fi
  {
    printf 'schema: learning-candidate/v2\n'
    printf 'id: %s\ndate: %s\nexpires: %s\nstatus: open\n' "$id" "$today" "$expires"
    printf 'agent: miner-%s\n' "$agent"
    [[ -z $for_repo ]] || printf 'repo: %s\n' "$for_repo"
    for f in scope type route best_form dedupe_key cost observation proposed_upgrade; do
      v=$(q ".$f")
      [[ -z $v ]] || printf '%s: %s\n' "$f" "$(jq -Rn --arg v "$v" '$v')"
    done
    printf 'evidence: %s\n' "$(q '.evidence | tojson')"
    printf 'targets: %s\n' "$(q '.targets | tojson')"
  } >"$run/candidate.yml"
  if AGENT_LEARNING_INBOX=$run/filed bash "$script_dir/file-candidate.sh" "$run/candidate.yml" >/dev/null; then
    filed=$((filed + 1))
  else
    log "miner candidate $id failed validation; kept in $run"
    cp "$run/candidate.yml" "$run/invalid-$id.yml"
  fi
done < <(jq -c '.candidates[]' "$run/miner.json")
[[ $filed -eq 0 ]] || mv -- "$run"/filed/*.yml "$inbox/"
# When this pass began, not now: a session last written to while the miner ran
# is not in the digest, and would be older than the next pass looks.
echo "$started" >"$state/last-mined"

metric kind '"mine"' agent "\"$agent\"" sessions "$sessions" \
  digest_bytes "$(wc -c <"$run/digest.md")" prompt_bytes "$(wc -c <"$run/miner-prompt.md")" \
  tokens_in "$tokens_in" tokens_out "$tokens_out" cost_usd "$cost" seconds "$(($(date +%s) - started))" \
  proposed "$(jq '.candidates | length' "$run/miner.json")" filed "$filed" \
  other_repos "$noted"
log "miner ($agent) filed $filed candidates from $sessions sessions"
trap - EXIT

# ---------------------------------------------------------------- 4. gate
[[ $review -eq 0 ]] || exec bash "$script_dir/review.sh"
