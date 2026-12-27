# shellcheck shell=bash disable=SC2016 # literal backticks and jq filters
# Fleet triage end to end with stubbed claude, gh, bwrap, curl, journalctl and
# systemctl (tests/home/fleet-triage.nix): a fake ntfy alert goes through the
# Investigate filter into the queue; a run in the (stubbed) sandbox files a
# private incident and a draft fix PR; the patch is re-checked; redaction,
# dedup, recurrence, caps and budget reservation, pause, the durable queue,
# publication retries, resolved and expired alerts, the sweep, lesson
# quarantine and replay scoring.
#
# usage: fleet-triage-test.sh TRIAGE_SH INVESTIGATE_BIN
set -euo pipefail
shopt -s nullglob

triage_sh=$1 investigate=$2
work=$PWD/work
STATE=$work/stubs
export HOME=$work/home XDG_STATE_HOME=$work/home/.local/state XDG_RUNTIME_DIR=$work/run
mkdir -p "$STATE" "$HOME/.ssh" "$XDG_RUNTIME_DIR/secrets.d" "$work/secrets" "$work/bin" "$work/claude-pkg/bin"
fail() {
  echo "FAIL: $*" >&2
  exit 1
}
triage() { bash "$triage_sh" "$@"; }
tstate=$XDG_STATE_HOME/fleet-triage
claude_calls() { find "$STATE" -name 'claude-argv-*' | wc -l; }
count() { find "$tstate/queue/$1" -name '*.json' | wc -l; }
gh_count() { grep -c -- "$1" "$STATE/gh.log" || true; }
# Lets every queued item be retried now, skipping its backoff.
due_now() {
  local f
  for f in "$tstate"/queue/{pending,publish}/*.json; do
    jq '.not_before = 0' "$f" >"$f.new" && mv "$f.new" "$f"
  done
}
last_claude_args() { tr '\0' '\n' <"$STATE/claude-argv-$(claude_calls)"; }

# ---------------------------------------------------------------- stubs
# Written here, not in Nix, so they know this directory: the sandbox drops
# the environment, as it must.
bash_bin=$(command -v bash)
stub() {
  printf '#!%s\nSTATE=%q\nANSWER=%q\n%s\n' "$bash_bin" "$STATE" "$work/answer.json" "$2" >"$work/bin/$1"
  chmod +x "$work/bin/$1"
}
# The sandbox: records its arguments and environment, then runs the command
# unsandboxed in the directory bound to /work.
stub bwrap '
n=$(( $(find "$STATE" -name "bwrap-argv-*" | wc -l) + 1 ))
printf "%s\0" "$@" >"$STATE/bwrap-argv-$n"
env >"$STATE/bwrap-env-$n"
dir=
while [[ $1 != -- ]]; do
  if [[ $1 == --bind && $3 == /work ]]; then dir=$2; fi
  shift
done
shift
cd "$dir"
exec "$@"'
# The model: records its arguments and prompt, optionally edits /work as
# $STATE/edit says (a bash snippet), and answers with $ANSWER.
stub claude.exe '
n=$(( $(find "$STATE" -name "claude-argv-*" | wc -l) + 1 ))
printf "%s\0" "$@" >"$STATE/claude-argv-$n"
cat >"$STATE/prompt-$n"
if [[ -s $STATE/edit ]]; then bash "$STATE/edit"; fi
cat "$ANSWER"'
cp "$work/bin/claude.exe" "$work/claude-pkg/bin/claude.exe"
# GitHub: records calls; $STATE/gh-fail names a subcommand that fails.
stub gh '
printf "%s " "$@" >>"$STATE/gh.log"
echo >>"$STATE/gh.log"
if [[ -s $STATE/gh-fail && "$1 $2" == "$(cat "$STATE/gh-fail")" ]]; then exit 1; fi
body=
for ((i = 1; i <= $#; i++)); do
  if [[ ${!i} == --body ]]; then j=$((i + 1)); body=${!j}; fi
done
case "$1 $2" in
"issue create")
  n=$(( $(find "$STATE" -name "issue-body-*" | wc -l) + 1 ))
  printf "%s" "$body" >"$STATE/issue-body-$n"
  printf "%s\n" "${@: -1}" >/dev/null
  echo "https://github.com/o/inc/issues/$((100 + n))"
  ;;
"issue comment") printf "%s\n---\n" "$body" >>"$STATE/comments" ;;
"issue list") cat "$STATE/issue-list" 2>/dev/null || true ;;
"issue view")
  if [[ " $* " == *" body "* ]]; then cat "$STATE/issue-body-$(( $3 - 100 ))"; else echo OPEN; fi
  ;;
"pr create")
  printf "%s" "$body" >"$STATE/pr-body"
  for ((i = 1; i <= $#; i++)); do
    if [[ ${!i} == --title ]]; then j=$((i + 1)); printf "%s" "${!j}" >"$STATE/pr-title"; fi
  done
  echo "https://github.com/o/fix/pull/7"
  ;;
esac'
# ntfy and the query path. Prometheus answers with $STATE/alerts.json.
stub curl '
for a in "$@"; do
  case $a in
  Title:*) echo "$a" >>"$STATE/ntfy.log" ;;
  */prometheus/api/v1/alerts) if [[ -s $STATE/alerts.json ]]; then cat "$STATE/alerts.json"; exit 0; else exit 22; fi ;;
  esac
done'
stub systemctl 'echo "systemctl $*" >>"$STATE/systemctl.log"'
stub journalctl 'echo "2026-12-01T00:00:00 main kernel: journal line for $*"'
export PATH=$work/bin:$PATH

# ---------------------------------------------------------------- the repo
git config --global user.name test
git config --global user.email test@example.invalid
git config --global init.defaultBranch main
# A hook the trusted side must never run, wherever git looks for hooks.
mkdir -p "$work/evil-hooks"
printf '#!%s\ntouch %q\n' "$bash_bin" "$STATE/hook-ran" >"$work/evil-hooks/pre-commit"
chmod +x "$work/evil-hooks/pre-commit"
git init -q --bare "$work/origin.git"
git clone -q "$work/origin.git" "$HOME/nix"
mkdir -p "$HOME/nix/hosts/homeserver-gcp" "$HOME/nix/secrets" "$HOME/nix/lib"
echo "runbook" >"$HOME/nix/hosts/homeserver-gcp/CLAUDE.md"
echo "repo" >"$HOME/nix/CLAUDE.md"
echo "x = 1;" >"$HOME/nix/lib/alerts.nix"
echo "a: 1" >"$HOME/nix/secrets/keep.yaml"
git -C "$HOME/nix" add -A
git -C "$HOME/nix" commit -q -m init
git -C "$HOME/nix" push -q origin main
git config --global core.hooksPath "$work/evil-hooks"

# ---------------------------------------------------------------- environment
printf 'supersecretvalue42' >"$work/secrets/ntfy-token"
printf 'sk-ant-oat01-testtoken' >"$work/secrets/claude-token"
printf 'querypassword77' >"$XDG_RUNTIME_DIR/secrets.d/query"
ln -s "$XDG_RUNTIME_DIR/secrets.d/query" "$work/secrets/query-link"
export FLEET_TRIAGE_REPO=$HOME/nix FLEET_TRIAGE_INCIDENT_REPO=o/inc FLEET_TRIAGE_FIX_REPO=o/fix
export FLEET_TRIAGE_REMOTE_URL=$work/origin.git FLEET_TRIAGE_CLAUDE_PKG=$work/claude-pkg
export FLEET_TRIAGE_AGENT_PATH=$PATH
export FLEET_TRIAGE_REDACT_FILES=$work/secrets/ntfy-token:$work/secrets/claude-token
export FLEET_TRIAGE_QUERY_URL=https://homeserver.invalid/obs/query FLEET_TRIAGE_QUERY_PASSWORD_FILE=$work/secrets/query-link
export AGENT_NTFY_URL=https://ntfy.invalid/fleet AGENT_NTFY_TOKEN_FILE=$work/secrets/ntfy-token
export AGENT_CLAUDE_TOKEN_FILE=$work/secrets/claude-token
export AGENT_NTFY_TAGS=source-agents,brain,triage AGENT_USAGE_FILE=$work/usage.json
export FLEET_TRIAGE_MAX_RUNS=30 FLEET_TRIAGE_MAX_SPEND_USD=100
# Credentials of the user's session the sandbox must not pass on.
export GH_TOKEN=gh-session-token SSH_AUTH_SOCK=$work/agent.sock AWS_SECRET_ACCESS_KEY=aws-secret

# One structured answer: $1 summary, $2 fix status, $3 extra body text,
# [$4 confidence] [$5 signature].
answer() {
  jq -n --arg s "$1" --arg fix "$2" --arg extra "${3:-}" --arg c "${4:-medium}" --arg sig "${5:-disk-full}" '{
    structured_output: {
      summary: $s,
      findings: [{signature: $sig, host: "homeserver-gcp", title: "Disk almost full on homeserver-gcp",
        likely_cause: "Loki chunks grew", confidence: $c, evidence: ["df: 95%"],
        body: ("**What happened**\nThe disk filled. " + $extra)}],
      fix: {status: $fix, pr_title: "Cap Loki retention at 14 days", pr_body: "unused", validation: "nixfmt and nix-instantiate --parse"},
      lesson: "id: disk-lesson\nagent: triage"
    },
    total_cost_usd: 0.5, usage: {input_tokens: 10, cache_read_input_tokens: 5, cache_creation_input_tokens: 0, output_tokens: 7}}' >"$work/answer.json"
}
edit() { printf '%s\n' "$1" >"$STATE/edit"; }
no_edit() { : >"$STATE/edit"; }

# A fake ntfy message through the same filter the notification subscriber
# uses (ntfy-notifications.nix): `offer`, or `host` for a resolved alert.
ntfy_message() { # id title [time] [tags]
  local host priority=4
  if [[ $2 == "[RESOLVED"* ]]; then
    priority=2
    host=$("$investigate" host homeserver "$2") || return 0
  else
    host=$("$investigate" offer homeserver "$priority" "$2") || return 0
  fi
  triage enqueue alert "$host" homeserver Homeserver "$1" "${3:-$(date +%s)}" "$priority" "$2" "Disk 95% full" "${4:-source-homeserver,cloud}"
}

# ---------------------------------------------------------------- 0. redaction
redaction_in=$(
  cat <<'EOF'
curl -H 'Authorization: Bearer abcdefghijklmnop1234' https://x
"authorization": "Basic dXNlcjpwYXNzd29yZA=="
token=hunter2hunter2 and password: "pa ss" and api_key=k3y
-----BEGIN OPENSSH PRIVATE KEY-----
b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAMwAAAAtzc2gtZW
QyNTUxOQAAACBkZXRlY3RlZA==
-----END OPENSSH PRIVATE KEY-----
ntfy says supersecretvalue42, claude sk-ant-oat01-other, gh ghp_abcdefghijklmnopqrstuvwxyz
https://user:pass@example.org/path mail admin@example.com AGE-SECRET-KEY-1QQQQQQQQQ
EOF
)
redacted=$(triage redact <<<"$redaction_in")
for leak in abcdefghijklmnop1234 dXNlcjpwYXNzd29yZA hunter2hunter2 'pa ss' k3y b3BlbnNzaC1rZXkt QyNTUxOQ \
  'END OPENSSH' supersecretvalue42 sk-ant-oat01 ghp_ 'user:pass' admin@example.com AGE-SECRET-KEY; do
  [[ $redacted != *"$leak"* ]] || fail "redaction leaks '$leak': $redacted"
done
[[ $redacted == *"[redacted private key]"* && $redacted == *"example.org/path"* ]] || fail "redaction mangled the text: $redacted"
[[ $(triage redact <<<"basic authentication failed for unit foo.service") == "basic authentication failed for unit foo.service" ]] ||
  fail "redaction ate plain prose"

# ---------------------------------------------------------------- 1. alert -> incident + draft PR
"$investigate" host homeserver "[RESOLVED] DiskAlmostFull on homeserver-gcp" | grep -qx homeserver-gcp ||
  fail "fleet-investigate host does not name the host of a resolved alert"
ntfy_message id1 "[FIRING:1] DiskAlmostFull on homeserver-gcp"
[[ $(count pending) == 1 ]] || fail "expected the firing alert queued: $(count pending)"
answer "Disk filled by Loki chunks; token=hunter2hunter2" proposed "token=hunter2hunter2 seen; ntfy says supersecretvalue42; mail admin@example.com"
edit 'echo "y = 2;" >>lib/alerts.nix'
triage drain
no_edit

[[ $(claude_calls) == 1 ]] || fail "expected one triage run, got $(claude_calls)"
[[ $(count pending) == 0 && $(count publish) == 0 && $(count running) == 0 ]] || fail "queue not drained"
grep -q -- 'issue create -R o/inc --label incident --title Disk almost full on homeserver-gcp' "$STATE/gh.log" ||
  fail "no incident issue in the private repo: $(cat "$STATE/gh.log")"
body=$(cat "$STATE/issue-body-1")
for secret in hunter2hunter2 supersecretvalue42 admin@example.com; do
  [[ $body != *"$secret"* ]] || fail "issue body leaks $secret"
done
fp=$(basename "$(find "$tstate/incidents" -name '*.json' | head -1)" .json)
[[ $fp =~ ^[0-9a-f]{16}$ ]] || fail "fingerprint is not a hash: $fp"
[[ $body == *"fleet-triage fingerprint: $fp"* && $body != *diskalmostfull* ]] || fail "marker not hashed: $body"
[[ $body == *"Proposed lesson (quarantined"* ]] || fail "the lesson is not on the incident"
[[ -n $(find "$tstate/lessons" -name '*.yml') ]] || fail "the lesson is not quarantined"
[[ ! -e $HOME/.local/state/agent-learning/inbox ]] || fail "triage filed into the shared learning inbox"
grep -q -- 'pr create -R o/fix --draft --label skip-builder --base main --head triage-' "$STATE/gh.log" ||
  fail "fix PR is not a draft with skip-builder: $(grep 'pr create' "$STATE/gh.log")"
grep -q 'Incident (private): https://github.com/o/inc/issues/101' "$STATE/pr-body" || fail "PR does not link the incident"
grep -q 'gh pr ready' "$STATE/pr-body" || fail "PR body does not say how to let CI run"
grep -q 'hunter2' "$STATE/pr-body" && fail "PR body leaks: $(cat "$STATE/pr-body")"
grep -q 'The disk filled' "$STATE/pr-body" && fail "PR body carries the incident write-up"
grep -q -- 'pr merge' "$STATE/gh.log" && fail "triage tried to merge"
branch=$(git -C "$work/origin.git" branch --list 'triage-*' | tr -d ' *')
[[ $branch =~ ^triage-[a-z0-9-]+$ ]] || fail "fix branch not pushed as triage-*: '$branch'"
[[ $(git -C "$work/origin.git" log -1 --format=%s "$branch") == "Cap Loki retention at 14 days" ]] || fail "commit title"
git -C "$work/origin.git" diff --name-only main "$branch" | grep -qx lib/alerts.nix || fail "fix commit lacks the change"
[[ $(git -C "$work/origin.git" rev-parse main) == $(git -C "$HOME/nix" rev-parse origin/main) ]] || fail "main moved"
[[ ! -e $STATE/hook-ran ]] || fail "a git hook ran on the trusted side"
[[ $(git -C "$HOME/nix" worktree list | wc -l) == 1 ]] || fail "a worktree of the repo was made"
[[ -z $(find "$tstate/runs" -maxdepth 2 -name work) ]] || fail "the throwaway clone was left behind"
git -C "$HOME/nix" status --porcelain | grep -q . && fail "the primary checkout changed"

# The sandbox: an empty root, the clone and evidence, nothing of $HOME.
args=$(tr '\0' '\n' <"$STATE/bwrap-argv-1")
for want in --unshare-all --share-net --die-with-parent --new-session /nix/store --tmpfs /home /work /evidence \
  /secrets/query-password "$(realpath "$work/secrets/query-link")" "$work/claude-pkg" /opt/claude-code; do
  grep -qxF -- "$want" <<<"$args" || fail "bwrap lacks $want: $args"
done
for unwanted in / "$HOME" "$HOME/nix" "$HOME/.ssh" "$XDG_RUNTIME_DIR" --dev-bind; do
  grep -qxF -- "$unwanted" <<<"$args" && fail "bwrap exposes $unwanted"
done
grep -qx -- '--ro-bind' <<<"$args" || fail "nothing is read-only"
# The environment: an allowlist with the setup-token as its only credential.
envs=$(cut -d= -f1 "$STATE/bwrap-env-1" | sort)
for unwanted in GH_TOKEN SSH_AUTH_SOCK AWS_SECRET_ACCESS_KEY AGENT_NTFY_TOKEN_FILE AGENT_CLAUDE_TOKEN_FILE XDG_RUNTIME_DIR; do
  grep -qx "$unwanted" <<<"$envs" && fail "the sandbox inherits $unwanted"
done
grep -qx "CLAUDE_CODE_OAUTH_TOKEN=$(cat "$AGENT_CLAUDE_TOKEN_FILE")" "$STATE/bwrap-env-1" || fail "no setup-token in the sandbox"
grep -qx 'HOME=/home/triage' "$STATE/bwrap-env-1" || fail "the sandbox has the real HOME"
sandbox_pw=/secrets/query-password
grep -qx "FLEET_TRIAGE_QUERY_PASSWORD_FILE=$sandbox_pw" "$STATE/bwrap-env-1" || fail "query credential path"
grep -qx "FLEET_TRIAGE_QUERY_URL=$FLEET_TRIAGE_QUERY_URL" "$STATE/bwrap-env-1" || fail "no query URL in the sandbox"
claude_args=$(tr '\0' '\n' <"$STATE/claude-argv-1")
for want in --max-budget-usd 3 "Bash(gh:*)" "Bash(sudo:*)" --json-schema bypassPermissions; do
  grep -qxF -- "$want" <<<"$claude_args" || fail "claude lacks $want"
done
grep -q 'Runbook: hosts/homeserver-gcp/CLAUDE.md' "$STATE/prompt-1" || fail "prompt lacks the runbook"
grep -q 'Fixes (level 1) allowed in this run: yes' "$STATE/prompt-1" || fail "prompt lacks the fix permission"
grep -q 'Title: Triage: Disk filled by Loki chunks; token=\[redacted\]' "$STATE/ntfy.log" || fail "ntfy summary: $(cat "$STATE/ntfy.log")"
jq -se 'map(select(.kind == "alert" and .phase == "end")) | .[0] | .answered and .fix and .cost_usd == 0.5 and .tokens_in == 15' \
  "$tstate/metrics.jsonl" >/dev/null || fail "metrics: $(cat "$tstate/metrics.jsonl")"
jq -se 'map(select(.kind == "alert" and .phase == "start")) | .[0].reserved == 3' "$tstate/metrics.jsonl" >/dev/null ||
  fail "no budget reserved"

# ---------------------------------------------------------------- query priorities
# Loki returns nothing, not an error, for a priority that does not exist.
query=${triage_sh%/*}/query.sh
for q in '{priority="err"}' '{host="a", priority=~"err|crit"}' '{priority=~`crit|(err)`}' \
  '{priority!="warn"}' 'sum(count_over_time({priority="error"}[1h])) / sum(count_over_time({priority="3"}[1h]))'; do
  if bash "$query" loki "$q" 2>"$work/query.err"; then fail "query accepted $q"; fi
  grep -q "no priority '" "$work/query.err" || fail "$q: $(cat "$work/query.err")"
done
for q in '{priority="error"}' '{host="a", priority=~"error|crit"}' '{priority=~"err.*|^crit$"}' '{priority=""}' \
  '{host="a"} |= "priority=\"err\""' '{unit="err"}'; do
  bash "$query" loki "$q" || fail "query refused $q"
done
# Every query the prompts give as an example is one it accepts.
examples=$(grep -ohE '\{[^}`]*priority[^}`]*\}' "${triage_sh%/*}"/prompts/{sweep,triage}.md)
[[ $(wc -l <<<"$examples") -ge 2 ]] || fail "no example queries found in the prompts"
while IFS= read -r q; do
  bash "$query" loki "$q" || fail "a prompt's example query is refused: $q"
done <<<"$examples"

# ---------------------------------------------------------------- lessons in status
status=${triage_sh%/home/files/*}/agents/learning/scripts/status.sh
mkdir -p "$tstate/lessons/read"
echo 'lesson: old' >"$tstate/lessons/read/2026-01-01-old.yml"
bash "$status" >"$work/status" || fail "agent-learning status"
unread=$(find "$tstate/lessons" -maxdepth 1 -name '*.yml' | wc -l)
if ((unread == 0)); then
  if grep -q 'triage lessons' "$work/status"; then fail "status lists read lessons"; fi
fi
echo 'lesson: SECRETBODY' >"$tstate/lessons/2026-01-02-new.yml"
bash "$status" >"$work/status" || fail "agent-learning status"
grep -q "lessons nobody has read: $((unread + 1)) " "$work/status" || fail "status: $(cat "$work/status")"
grep -qx '  2026-01-02-new.yml' "$work/status" || fail "status does not name the lesson"
if grep -qE 'SECRETBODY|2026-01-01-old' "$work/status"; then fail "status shows a lesson's text or a read one"; fi
rm -r "$tstate/lessons/2026-01-02-new.yml" "$tstate/lessons/read"

# ---------------------------------------------------------------- 2. dedup and recurrence
ntfy_message id2 "[FIRING:2] DiskAlmostFull on homeserver-gcp (+2 more)"
triage drain
[[ $(claude_calls) == 1 ]] || fail "a recurrence within 7 days ran triage again"
grep -q -- 'issue comment 101 -R o/inc --body Recurred' "$STATE/gh.log" || fail "recurrence not noted on the issue"
ntfy_message id3 "[FIRING:1] DiskAlmostFull on homeserver-gcp"
triage drain
[[ $(gh_count Recurred) == 1 ]] || fail "recurrence noted more than once a day"
[[ $(jq .count "$tstate/incidents/$fp.json") == 3 ]] || fail "recurrences not counted under one fingerprint"
ntfy_message id4 "[FIRING:1] Something else on homeserver-gcp" "" "source-agents,brain,triage"
[[ $(count pending) == 0 ]] || fail "triage's own message was queued"

# ---------------------------------------------------------------- 3. resolved, expired, no longer firing
ntfy_message id5 "[FIRING:1] HighLoad on homeserver-gcp"
ntfy_message id5r "[RESOLVED] HighLoad on homeserver-gcp"
ntfy_message id6 "[FIRING:1] OldThing on homeserver-gcp" "$(($(date +%s) - 8 * 86400))"
echo '{"status": "success", "data": {"alerts": [{"state": "firing", "labels": {"alertname": "Other"}, "annotations": {}}]}}' >"$STATE/alerts.json"
ntfy_message id7 "[FIRING:1] GoneAway on homeserver-gcp"
[[ $(count pending) == 3 ]] || fail "expected three queued"
triage drain
[[ $(claude_calls) == 1 && $(count pending) == 0 ]] || fail "resolved, expired or no-longer-firing alerts ran triage"
rm "$STATE/alerts.json"

# ---------------------------------------------------------------- 4. caps, budget reservation, pause
answer "Builder left running" none "" medium builder
ntfy_message id8 "[FIRING:1] GcpBuilderLeftRunning on gcp-builder"
FLEET_TRIAGE_MAX_RUNS=1 triage drain
[[ $(claude_calls) == 1 && $(count pending) == 1 ]] || fail "the run cap did not hold the item"
[[ $(grep -c 'Title: Triage capped for today' "$STATE/ntfy.log") == 1 ]] || fail "no capped notice"
# Spent 0.5 of 0.7: what is left is under a useful run.
FLEET_TRIAGE_MAX_SPEND_USD=0.7 triage drain
[[ $(claude_calls) == 1 && $(count pending) == 1 ]] || fail "the spend cap did not hold the item"
[[ $(grep -c 'Title: Triage capped for today' "$STATE/ntfy.log") == 1 ]] || fail "capped notice repeated"
printf '{"at": %s, "rate_limits": {"five_hour": {"used_percentage": 95.5}}}' "$(date +%s)" >"$AGENT_USAGE_FILE"
triage drain
[[ $(claude_calls) == 1 && $(count pending) == 1 ]] || fail "Claude's usage did not hold the item"
rm "$AGENT_USAGE_FILE"
triage pause testing
triage drain
[[ $(claude_calls) == 1 && $(count pending) == 1 ]] || fail "paused triage ran"
triage status >"$work/status.out"
grep -q "Paused: yes" "$work/status.out" || fail "status does not show the pause"
triage resume >/dev/null
grep -q 'start --no-block fleet-triage.service' "$STATE/systemctl.log" || fail "resume does not start the runner"
# 0.5 spent of 2.5: the run may spend 2, not its usual 3.
FLEET_TRIAGE_MAX_SPEND_USD=2.5 triage drain
[[ $(claude_calls) == 2 && $(count pending) == 0 ]] || fail "the held item did not run once the caps allowed"
[[ $(last_claude_args | grep -A1 -x -- --max-budget-usd | tail -1) == 2 ]] || fail "budget not capped to what is left: $(last_claude_args)"
[[ $(gh_count 'pr create') == 1 ]] || fail "a run without a fix opened a PR"
# A run that reports no cost counts its whole reservation.
jq '.structured_output.summary = "no cost" | del(.total_cost_usd)' "$work/answer.json" >"$work/a" && mv "$work/a" "$work/answer.json"
ntfy_message id9 "[FIRING:1] NoCost on homeserver-gcp"
triage drain
[[ $(claude_calls) == 3 ]] || fail "no-cost run did not run"
spent=$(triage status | sed -n 's/.*runs, \$\([0-9.]*\) of.*/\1/p')
# 0.5 + 0.5 + the 3 reserved
[[ $spent == 4 ]] || fail "a run without a cost should count its 3 reserved: spent $spent"

# ---------------------------------------------------------------- 5. patches that do not fit
refused() { # id label edit
  answer "Fix $2" proposed "" high "sig-$2"
  edit "$3"
  ntfy_message "$1" "[FIRING:1] Refuse$2 on homeserver-gcp"
  local prs
  prs=$(gh_count 'pr create')
  triage drain
  no_edit
  [[ $(gh_count 'pr create') == "$prs" ]] || fail "a $2 fix was opened"
  grep -q "No fix PR, the proposed fix was refused" "$STATE/comments" || fail "no note about the refused $2 fix"
}
refused r1 secrets 'echo "a: b" >secrets/x.yaml'
grep -q '1 path(s) outside the level 1 allowlist' "$STATE/comments" || fail "refusal does not count the paths"
grep -q 'secrets/x.yaml' "$STATE/comments" && fail "a refusal publishes the path"
refused r2 symlink 'ln -s /etc/passwd lib/link.nix'
grep -q 'file mode(s) not allowed' "$STATE/comments" || fail "symlink refusal reason"
refused r3 binary 'printf "\0\1\2" >lib/blob.json'
refused r4 rename 'git mv lib/alerts.nix secrets/alerts.nix'
refused r5 toolarge 'for i in $(seq 1 250); do echo "l$i = $i;"; done >>lib/alerts.nix'
refused r6 token 'echo "key = \"sk-ant-oat01-leaked\";" >>lib/alerts.nix'
refused r7 dotdot 'mkdir -p docs && echo x >docs/..hidden.md'
grep -q 'sk-ant-oat01-leaked' "$STATE/comments" && fail "a refusal comment leaks the token"
refused r9 secretpath 'mkdir -p docs && echo x >docs/supersecretvalue42.md'
refused r10 plusplus 'printf "++ supersecretvalue42\\n" >>lib/alerts.nix'
refused r11 password 'echo "password = \"hunter2hunter2\";" >>lib/alerts.nix'
refused r12 urlcred 'echo "url = https://u:pw12345@example.invalid/x;" >>lib/alerts.nix'
grep -q 'supersecretvalue42' "$STATE/comments" && fail "a refusal comment leaks the secret path"
answer "Low confidence fix" proposed "" low sig-low
edit 'echo "z = 3;" >>lib/alerts.nix'
ntfy_message r8 "[FIRING:1] LowConfidence on homeserver-gcp"
triage drain
no_edit
[[ $(gh_count 'pr create') == 1 ]] || fail "a low-confidence fix was opened"
[[ $(git -C "$work/origin.git" branch --list 'triage-*' | wc -l) == 1 ]] || fail "a refused fix was pushed"

# ---------------------------------------------------------------- 6. failed runs: retried, not deduplicated
echo '{"result": "I ran out of turns.", "total_cost_usd": 0.25}' >"$work/answer.json"
ntfy_message f1 "nixos-switch-main failed on main"
before=$(claude_calls)
triage drain
[[ $(claude_calls) == $((before + 1)) && $(count pending) == 1 ]] || fail "a failed run was not requeued"
[[ $(jq .attempts "$tstate"/queue/pending/*.json) == 1 ]] || fail "attempt not counted"
f1fp=$(jq -r .fp "$tstate"/queue/pending/*.json)
jq -e '.last_investigated == null' "$tstate/incidents/$f1fp.json" >/dev/null || fail "a failed run set the dedup"
triage drain
[[ $(claude_calls) == $((before + 1)) ]] || fail "backoff ignored"
due_now
triage drain
due_now
triage drain
[[ $(claude_calls) == $((before + 3)) && $(count pending) == 0 ]] || fail "not given up after 3 attempts"
grep -q 'Triage did not finish after 3 attempts' "$STATE"/issue-body-* || fail "a given-up run was not filed"
grep -q 'Title: Triage gave up' "$STATE/ntfy.log" || fail "no give-up notice"

# ---------------------------------------------------------------- 7. durable publication
answer "Publish later" none "" medium sig-pub
ntfy_message p1 "[FIRING:1] PublishLater on homeserver-gcp"
echo "issue create" >"$STATE/gh-fail"
before=$(claude_calls)
triage drain
[[ $(claude_calls) == $((before + 1)) && $(count publish) == 1 ]] || fail "a failed publication was not kept"
: >"$STATE/gh-fail"
due_now
triage drain
[[ $(claude_calls) == $((before + 1)) && $(count publish) == 0 ]] || fail "publication retry re-ran the model or failed"
grep -q 'Publish later' "$STATE/ntfy.log" || fail "retried publication did not notify"
# A lookup failure neither duplicates an incident nor counts as a comment.
creates=$(gh_count 'issue create')
pfp=
for f in "$tstate"/incidents/*.json; do
  if jq -e '.title // "" | test("PublishLater")' "$f" >/dev/null; then pfp=$(basename "$f" .json); fi
done
[[ -n $pfp ]] || fail "no PublishLater incident"
jq 'del(.issue)' "$tstate/incidents/$pfp.json" >"$work/a" && mv "$work/a" "$tstate/incidents/$pfp.json"
echo "issue list" >"$STATE/gh-fail"
ntfy_message p2 "[FIRING:1] PublishLater on homeserver-gcp"
triage drain
[[ $(gh_count 'issue create') == "$creates" ]] || fail "a lookup failure created a duplicate"
jq -e '.last_comment == null' "$tstate/incidents/$pfp.json" >/dev/null || fail "a failed lookup advanced last_comment"
[[ $(count publish) == 1 ]] || fail "the recurrence was not kept for a retry"
: >"$STATE/gh-fail"
n=$(grep -l "fingerprint: $pfp" "$STATE"/issue-body-* | head -1 | sed 's/.*issue-body-//')
printf '%s\n' "$((100 + n))" >"$STATE/issue-list"
due_now
triage drain
[[ $(gh_count 'issue create') == "$creates" && $(count publish) == 0 ]] || fail "the found incident was not reused"
grep -q -- "issue comment $((100 + n)) -R o/inc --body Recurred" "$STATE/gh.log" || fail "recurrence not on the found incident"
rm "$STATE/issue-list"

# ---------------------------------------------------------------- 8. an interrupted run
answer "Recovered answer" none "" medium sig-rec
ntfy_message i1 "[FIRING:1] Interrupted on homeserver-gcp"
item=$(echo "$tstate"/queue/pending/*.json)
run=$tstate/runs/interrupted
mkdir -p "$run/work"
jq '.structured_output' "$work/answer.json" >"$run/result.json"
jq --arg r "$run" '.run = $r | .base = "x" | .budget = 3' "$item" >"$tstate/queue/running/$(basename "$item")"
rm "$item"
before=$(claude_calls)
triage drain
[[ $(claude_calls) == "$before" ]] || fail "an interrupted run with an answer ran again"
grep -q 'Title: Triage: Recovered answer' "$STATE/ntfy.log" || fail "the interrupted run was not published"
[[ ! -e $run/work ]] || fail "the interrupted run's clone was left"

# ---------------------------------------------------------------- 9. sweep
jq -n '{structured_output: {summary: "two things", fix: {status: "proposed"}, lesson: "id: sweep-lesson", findings: [
  {signature: "touchpad-silent-after-lid-open", host: "main", title: "Touchpad silent 140s after lid open", likely_cause: "touchpad", confidence: "medium", evidence: [], body: "b"},
  {signature: "touchpad-silent-after-lid-open", host: "main", title: "dup", likely_cause: "y", confidence: "low", evidence: [], body: "b"}]},
  total_cost_usd: 0.1}' >"$work/answer.json"
before=$(gh_count 'issue create')
calls=$(claude_calls)
triage enqueue sweep
sleep 1
triage enqueue sweep
triage drain
[[ $(claude_calls) == $((calls + 1)) ]] || fail "expected one sweep run"
[[ $(($(gh_count 'issue create') - before)) == 1 ]] || fail "sweep should file one new incident"
grep -q 'Fixes (level 1) allowed in this run: no' "$STATE/prompt-$(claude_calls)" || fail "sweep prompt allows fixes"
grep -q 'Open incidents' "$STATE/prompt-$(claude_calls)" || fail "sweep prompt lacks the open incidents"
[[ $(gh_count 'pr create') == 1 ]] || fail "the sweep opened a PR"
[[ -n $(find "$tstate/lessons" -name '*sweep.yml') ]] || fail "sweep lesson not quarantined"
[[ -s $(echo "$tstate"/runs/*sweep*/evidence/state.txt) ]] || fail "no evidence exported for the sweep"

# A sweep that never answers is given up with one notice, not one a day.
sweep_day() { # $1=id
  jq -n --arg id "$1" --argjson at "$(date +%s)" \
    '{kind: "sweep", host: "main", id: $id, event_time: $at, queued: $at, attempts: 0}' >"$tstate/queue/pending/$1.json"
  triage drain
  due_now
  triage drain
  due_now
  triage drain
}
gave_up() { grep -c 'Title: Triage sweep gave up' "$STATE/ntfy.log" || true; }
good=$(cat "$work/answer.json")
echo '{"result": "I ran out of turns.", "total_cost_usd": 0.1}' >"$work/answer.json"
dead=$(count dead)
sweep_day day1
[[ $(count dead) == $((dead + 1)) && $(gave_up) == 1 ]] || fail "a sweep was given up without a notice"
sweep_day day2
[[ $(count dead) == $((dead + 2)) && $(gave_up) == 1 ]] || fail "the give-up notice repeated"
printf '%s' "$good" >"$work/answer.json"
sweep_day day3
echo '{"result": "I ran out of turns.", "total_cost_usd": 0.1}' >"$work/answer.json"
sweep_day day4
[[ $(gave_up) == 2 ]] || fail "no notice after sweeps had worked again"

# ---------------------------------------------------------------- 10. replay
mkdir -p "$work/fixtures"
jq -n --arg rev "$(git -C "$HOME/nix" rev-parse HEAD)" '{incident: "t", rev: $rev,
  item: {kind: "alert", host: "main", source: "system", app: "System", title: "t", message: "m", time: "0", priority: "4"},
  evidence: "log lines", cause: "c", must_mention: [["suspend"], ["grace", "for 0m"]]}' >"$work/fixtures/demo.json"
export FLEET_TRIAGE_FIXTURES=$work/fixtures
jq -n '{structured_output: {summary: "s", fix: {status: "none"}, findings: [{signature: "s", host: "main", title: "t",
  likely_cause: "The laptop was SUSPENDED over the slot and the alert had no grace.", confidence: "high", evidence: [], body: "b"}]}}' >"$work/answer.json"
creates=$(gh_count 'issue create')
triage replay demo | grep -q '^PASS  demo  2/2' || fail "replay did not pass"
grep -q 'at-the-time.txt' "$STATE/prompt-$(claude_calls)" || fail "replay prompt lacks the evidence"
jq -n '{structured_output: {summary: "s", fix: {status: "none"}, findings: [{signature: "s", host: "main", title: "t",
  likely_cause: "Cosmic rays.", confidence: "low", evidence: [], body: "b"}]}}' >"$work/answer.json"
if triage replay demo >"$work/replay.out"; then fail "a wrong cause passed the replay"; fi
grep -q '^FAIL  demo  0/2' "$work/replay.out" || fail "replay output: $(cat "$work/replay.out")"
[[ $(gh_count 'issue create') == "$creates" ]] || fail "a replay published"
triage status >"$work/status.out"
# Two replays without a reported cost: their reservations.
grep -q 'replays \$6' "$work/status.out" || fail "status does not count replays apart: $(cat "$work/status.out")"

echo "fleet triage tests passed"
