#!/usr/bin/env bash
# Deterministic dispatch/failure contracts; no GCP, SSH or real builds.
set -euo pipefail
repo_root="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
test_dir=$(mktemp -d)
trap 'rm -rf "$test_dir"' EXIT
mkdir -p "$test_dir/repo/scripts"
cp "$repo_root"/scripts/{ci-builder-checks,ci-closure-report,builder-free-space}.sh "$test_dir/repo/scripts/"
export TEST_EVENTS="$test_dir/events"
cat >"$test_dir/repo/scripts/validate.sh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
[[ $ON_BUILDER == 1 ]]
printf 'start:%s:%s\n' "$1" "$2" >> "$TEST_EVENTS"
sleep "$([[ $1 == "${TEST_SLOW_COMMAND:-}" ]] && echo 2 || echo 0.1)"
printf 'end:%s:%s\n' "$1" "$2" >> "$TEST_EVENTS"
if [[ $1 == "${TEST_FAIL_COMMAND:-}" ]]; then
  echo 'intentional-check-failure'
  exit 42
fi
if [[ ${PRINT_PATHS:-} == 1 ]]; then echo "/nix/store/result-$1-${2:-all}"; fi
STUB
# Stands in for the store: --add-root makes the link.
mkdir -p "$test_dir/store-bin"
printf '#!%s\n' "$(command -v bash)" >"$test_dir/store-bin/nix-store"
cat >>"$test_dir/store-bin/nix-store" <<'STUB'
[[ $1 == --realise && $3 == --add-root && ${TEST_ROOT_FAIL:-} != 1 ]] || exit 1
ln -sfn "$2" "$4"
STUB
# The builder's disk: `nix store gc` frees $TEST_GC_FREES GiB of it.
echo 40 >"$test_dir/free"
export TEST_FREE="$test_dir/free" TEST_GC="$test_dir/gc"
printf '#!%s\n' "$(command -v bash)" | tee "$test_dir/store-bin/df" >"$test_dir/store-bin/nix"
cat >>"$test_dir/store-bin/df" <<'STUB'
printf 'Avail\n%5s\n' "$(<"$TEST_FREE")"
STUB
cat >>"$test_dir/store-bin/nix" <<'STUB'
[[ "$1 $2 $3" == 'store gc --max' ]] || exit 9
echo "$4" >>"$TEST_GC"
echo $(($(<"$TEST_FREE") + ${TEST_GC_FREES:-0})) >"$TEST_FREE"
STUB
chmod +x "$test_dir"/store-bin/*
export PATH="$test_dir/store-bin:$PATH" CI_BUILDER_RESULTS="$test_dir/results"
cd "$test_dir/repo"
export PLAN_LIGHT=true PLAN_PACKAGES=true PLAN_HOSTS=true PLAN_TESTS=true
export PLAN_HOSTS_MATRIX='{"include":[{"name":"main-ci"},{"name":"installer"},{"name":"homeserver-gcp"},{"name":"gcp-builder"}]}'
export PLAN_TESTS_MATRIX='{"include":[{"name":"profile-security","command":"profile-test","target":"profile-security"}]}'
rc=0
TEST_FAIL_COMMAND=light bash scripts/ci-builder-checks.sh >"$test_dir/fail.log" 2>&1 || rc=$?
[[ $rc == 1 ]]
grep -q 'FAIL light (exit 42)' "$test_dir/fail.log"
grep -q 'intentional-check-failure' "$test_dir/fail.log"
grep -q 'PASS profile-security' "$test_dir/fail.log"
[[ $(wc -l <"$TEST_EVENTS") == 14 ]]
# At least two commands started before the first completed.
awk -F: '/^start:/ { n++ } /^end:/ { exit n < 2 }' "$TEST_EVENTS"
: >"$TEST_EVENTS"
bash scripts/ci-builder-checks.sh >"$test_dir/pass.log"
[[ $(wc -l <"$TEST_EVENTS") == 14 ]]
# Results that passed are kept from garbage collection, except host systems. An
# old one goes, and one that cannot be kept fails nothing.
printf 'result-light-all\nresult-package-all\nresult-profile-test-profile-security\n' |
  cmp - <(ls "$CI_BUILDER_RESULTS")
touch -h -d '15 days ago' "$CI_BUILDER_RESULTS/result-light-all"
ln -s /nix/store/old "$CI_BUILDER_RESULTS/old"
touch -h -d '15 days ago' "$CI_BUILDER_RESULTS/old"
bash scripts/ci-builder-checks.sh >/dev/null
[[ -L $CI_BUILDER_RESULTS/result-light-all && ! -L $CI_BUILDER_RESULTS/old ]]
TEST_ROOT_FAIL=1 bash scripts/ci-builder-checks.sh >/dev/null 2>&1
# With 40 GiB free nothing was collected. Short of 25, the builder makes room
# before any check starts; when that is not enough, no check starts at all.
[[ ! -e $TEST_GC ]]
echo 12 >"$TEST_FREE"
TEST_GC_FREES=13 bash scripts/ci-builder-checks.sh >"$test_dir/space.log"
[[ $(<"$TEST_GC") == $((13 * 1024 * 1024 * 1024)) ]]
awk '/^builder disk: 25 GiB free/ { ok = 1 } /^START/ { exit !ok }' "$test_dir/space.log"
echo 3 >"$TEST_FREE"
: >"$TEST_EVENTS"
rc=0
TEST_GC_FREES=2 bash scripts/ci-builder-checks.sh >"$test_dir/space.log" 2>&1 || rc=$?
[[ $rc == 1 && ! -s $TEST_EVENTS ]]
[[ $(bash "$repo_root/scripts/failed-checks.sh" "$test_dir/space.log") == 'disk-space (disk full)' ]]
echo 40 >"$TEST_FREE"
# The failure message names the checks, once each, and nothing else of the log.
[[ $(bash "$repo_root/scripts/failed-checks.sh" "$test_dir/fail.log") == light ]]
# shellcheck disable=SC2016 # not a command to run
printf '%s\n' 'FAIL checks (exit 1)' 'FAIL light (exit 1)' 'FAIL $(id) (exit 1)' \
  'x.sh: echo: write error: No space left on device' 'FAIL light (exit 1)' 'FAIL host (exit 2)' >"$test_dir/names.log"
[[ $(bash "$repo_root/scripts/failed-checks.sh" "$test_dir/names.log") == 'light, host (disk full)' ]]
echo 'FAIL checks (exit 1)' >"$test_dir/names.log"
[[ $(bash "$repo_root/scripts/failed-checks.sh" "$test_dir/names.log") == checks ]]
echo 'connection lost' >"$test_dir/names.log"
[[ -z $(bash "$repo_root/scripts/failed-checks.sh" "$test_dir/names.log") ]]
# The slowest checks start first, whatever order the plan lists them in.
grep '^START' "$test_dir/pass.log" | head -n 2 | cut -d: -f1 >"$test_dir/first"
printf 'START host-main-ci\nSTART light\n' | cmp - "$test_dir/first"
# One slow check holds one slot; the others run on past it.
: >"$TEST_EVENTS"
CI_BUILDER_JOBS=2 TEST_SLOW_COMMAND=light bash scripts/ci-builder-checks.sh >/dev/null
[[ $(tail -n 1 "$TEST_EVENTS") == end:light: ]]
# Never more at once than allowed.
awk -F: '/^start:/ { if (++n > 2) exit 1 } /^end:/ { n-- }' "$TEST_EVENTS"

# Closure report: every built host is diffed against BASE_REV, between markers.
mkdir -p "$test_dir/bin"
# The Nix sandbox has no /usr/bin/env: name bash by its path.
printf '#!%s\n' "$(command -v bash)" >"$test_dir/bin/nix"
cat >>"$test_dir/bin/nix" <<'STUB'
case "$1 $2" in
"build --no-link")
  target=${*: -1}
  [[ $target =~ \#nixosConfigurations\.(main-ci|homeserver-gcp|gcp-builder)\.config\.system\.build\.toplevel$ ]] || exit 9
  [[ ${TEST_BASE_FAIL:-} == 1 && $target == github:* ]] && exit 1
  printf '/nix/store/%s\n' "$(sha1sum <<<"$target" | cut -c1-8)"
  ;;
"store diff-closures") echo 'hello: 1.0 → 1.1, +4.0 KiB' ;;
"path-info --closure-size") printf '%s 1048576\n' "$3" ;;
*) exit 9 ;;
esac
STUB
chmod +x "$test_dir/bin/nix"
base=0123456789abcdef0123456789abcdef01234567
PATH="$test_dir/bin:$PATH" BASE_REV=$base REPO=owner/repo \
  bash scripts/ci-closure-report.sh >"$test_dir/report.log"
report=$(sed -n '/^----- closure report begin -----$/,/^----- closure report end -----$/p' "$test_dir/report.log")
for host in main-ci homeserver-gcp gcp-builder; do
  grep -qx "### $host" <<<"$report"
done
# The installer is an ISO package: built, never diffed.
if grep -qx '### installer' <<<"$report"; then exit 1; fi
grep -q 'hello: 1.0 → 1.1' <<<"$report"
grep -q 'Closure size: 1.0MiB → 1.0MiB' <<<"$report"
# A base closure that does not build still ends the report and passes.
PATH="$test_dir/bin:$PATH" BASE_REV=$base REPO=owner/repo TEST_BASE_FAIL=1 \
  bash scripts/ci-closure-report.sh >"$test_dir/report-base.log"
grep -qx -- '----- closure report end -----' "$test_dir/report-base.log"
[[ $(grep -c '^No diff: ' "$test_dir/report-base.log") == 3 ]]
# A plan with nothing to diff gives an empty report; a malformed base fails.
PATH="$test_dir/bin:$PATH" BASE_REV=$base REPO=owner/repo \
  PLAN_HOSTS_MATRIX='{"include":[{"name":"main-update"}]}' \
  bash scripts/ci-closure-report.sh >"$test_dir/report-none.log"
[[ $(wc -l <"$test_dir/report-none.log") == 2 ]]
rc=0
PATH="$test_dir/bin:$PATH" BASE_REV='main;rm' REPO=owner/repo \
  bash scripts/ci-closure-report.sh >/dev/null 2>&1 || rc=$?
[[ $rc == 2 ]]

# Docs-only: the same planned selectors launch no remote work.
: >"$TEST_EVENTS"
PLAN_LIGHT=false PLAN_PACKAGES=false PLAN_HOSTS=false PLAN_TESTS=false bash scripts/ci-builder-checks.sh >"$test_dir/docs.log"
[[ ! -s $TEST_EVENTS ]]
# Bad matrices cannot silently turn a planned family into an empty success.
rc=0
PLAN_HOSTS_MATRIX='broken JSON' bash scripts/ci-builder-checks.sh >/dev/null 2>&1 || rc=$?
[[ $rc != 0 ]]

# Gate truth table, including fail-closed behavior after successful readiness.
export RESULT_PUSH_POLICY=success POLICY_SHOULD_RUN=true POLICY_REASON=test RESULT_CHANGES=success
export PLAN_EVAL=true PLAN_LINT=true RESULT_EVAL=success RESULT_LINT=success
export RESULT_BUILDER=success BUILDER_AVAILABLE=true BUILDER_COMPLETED=true
export RESULT_CHECKS_LIGHT=skipped RESULT_PACKAGES=skipped RESULT_HOSTS=skipped RESULT_TESTS=skipped
bash "$repo_root/scripts/ci-merge-gate.sh"
expect_gate_failure() {
  local rc=0
  "$@" bash "$repo_root/scripts/ci-merge-gate.sh" >"$test_dir/gate.log" 2>&1 || rc=$?
  [[ $rc == 1 ]] || {
    echo 'Gate unexpectedly accepted invalid results'
    exit 1
  }
}
expect_gate_failure env RESULT_BUILDER=failure BUILDER_COMPLETED=false
expect_gate_failure env RESULT_BUILDER=cancelled
expect_gate_failure env BUILDER_COMPLETED=false
expect_gate_failure env RESULT_EVAL=failure
expect_gate_failure env RESULT_LINT=skipped
# Unreachable and fork/label skips require all planned fallback jobs to pass.
export BUILDER_AVAILABLE=false BUILDER_COMPLETED=false
expect_gate_failure env RESULT_BUILDER=success
export RESULT_CHECKS_LIGHT=success RESULT_PACKAGES=success RESULT_HOSTS=success RESULT_TESTS=success
bash "$repo_root/scripts/ci-merge-gate.sh"
RESULT_BUILDER=skipped bash "$repo_root/scripts/ci-merge-gate.sh"
expect_gate_failure env RESULT_BUILDER=failure
expect_gate_failure env RESULT_TESTS=failure
expect_gate_failure env RESULT_PUSH_POLICY=failure POLICY_SHOULD_RUN=false
# Docs-only runs only lint; an unexpected builder run is rejected.
PLAN_LIGHT=false PLAN_PACKAGES=false PLAN_HOSTS=false PLAN_TESTS=false PLAN_EVAL=false \
  RESULT_CHECKS_LIGHT=skipped RESULT_PACKAGES=skipped RESULT_HOSTS=skipped RESULT_TESTS=skipped RESULT_EVAL=skipped \
  RESULT_BUILDER=skipped bash "$repo_root/scripts/ci-merge-gate.sh"

cd "$repo_root"
# Assert the workflow boundaries as well as exercising the scripts they call.
workflow=.github/workflows/nix.yml
grep -q "github.event.pull_request.head.repo.full_name == github.repository" "$workflow"
grep -q "!contains(github.event.pull_request.labels.\*.name, 'skip-builder')" "$workflow"
grep -q 'args: --accept-dns=false' .github/actions/connect-builder/action.yml
# The closure report must not hold up a merge.
if sed -n '/^  merge-gate:/,/^    if:/p' "$workflow" | grep -q closure; then exit 1; fi
[[ $(grep -c 'needs: \[push-policy, changes, builder\]' "$workflow") == 4 ]]
# test-ci-plan.sh runs as its own step in the plan job (and in doctor.sh), so
# it isn't repeated here.
bash scripts/test-on-builder.sh
echo 'CI builder and merge-gate contract tests passed'
