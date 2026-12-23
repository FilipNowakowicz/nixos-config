#!/usr/bin/env bash
# worker-job (modules/nixos/profiles/batch-jobs) against a stub ntfy: every job
# ends in one finish message, also when its record cannot be written. A job
# directory without write permission stands in for a full disk.
set -euo pipefail
script_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
worker_job=$script_dir/../modules/nixos/profiles/batch-jobs/worker-job.sh
test_dir=$(mktemp -d)
trap 'chmod -R u+w "$test_dir"; rm -rf "$test_dir"' EXIT
mkdir -p "$test_dir/bin" "$test_dir/home/.config/worker"
echo token >"$test_dir/home/.config/worker/ntfy-token"
export HOME=$test_dir/home NOTIFY_URL=https://ntfy.invalid/fleet NOTIFY_TAGS=t POSTS=$test_dir/posts
# shellcheck disable=SC2016 # the stub expands them
printf '#!%s\nprintf "%%s " "$@" >>"$POSTS"\necho >>"$POSTS"\n' "$(command -v bash)" >"$test_dir/bin/curl"
chmod +x "$test_dir/bin/curl"
export PATH=$test_dir/bin:$PATH

# job NAME COMMAND WANT_EXIT WANT_IN_MESSAGE
job() {
  local rc=0
  : >"$POSTS"
  bash -euo pipefail "$worker_job" "$1" "$2" 2>/dev/null || rc=$?
  if [[ $rc != "$3" || $(wc -l <"$POSTS") != 1 ]] || ! grep -q "$4" "$POSTS"; then
    echo "test-worker-job: $1: exit $rc (want $3), posts: $(cat "$POSTS")" >&2
    exit 1
  fi
}
job ok 'echo hi' 0 'finished in 0m '
[[ $(<"$HOME/jobs/ok/exit") == 0 && $(<"$HOME/jobs/ok/log") == hi ]]
job bad 'exit 3' 3 'failed with exit 3 after 0m '
[[ $(<"$HOME/jobs/bad/exit") == 3 ]]

[[ $(id -u) != 0 ]] || {
  echo "test-worker-job: run it as a normal user" >&2; exit 1
}
# The disk fills while the job runs.
# shellcheck disable=SC2016 # the job expands it
job fills 'chmod a-w "$HOME/jobs/fills"' 0 'finished in 0m; its record .* is incomplete'
# It was full before the job started: nothing can be logged, so it cannot run.
chmod a-w "$HOME/jobs"
job full 'echo hi' 1 'failed with exit 1 after 0m; its record .* is incomplete'
echo "test-worker-job: ok"
