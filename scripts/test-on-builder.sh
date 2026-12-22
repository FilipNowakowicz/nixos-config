#!/usr/bin/env bash
# Exercise transfer contents and remote-shell semantics without a cloud account.
set -euo pipefail
repo_root="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
test_dir="$(mktemp -d)"
trap 'rm -rf "$test_dir"' EXIT
REAL_RSYNC="$(command -v rsync)"
export REAL_RSYNC
export TEST_REMOTE_HOME="$test_dir/remote"
export TEST_EVENTS="$test_dir/events"
mkdir -p "$test_dir/repo/scripts/lib" "$test_dir/repo/infra" "$test_dir/bin" "$TEST_REMOTE_HOME"
cp "$repo_root/scripts/on-builder.sh" "$repo_root/scripts/validate.sh" "$test_dir/repo/scripts/"
cp "$repo_root/scripts/lib/builder.sh" "$test_dir/repo/scripts/lib/builder.sh"
export BUILDER_SSH_KEY="$test_dir/build-key"
touch "$test_dir/build-key"
cat >"$test_dir/bin/gcloud" <<'STUB'
#!/usr/bin/env bash
printf 'gcloud\n' >> "$TEST_EVENTS"
exit "${TEST_GCLOUD_RC:-0}"
STUB
cat >"$test_dir/bin/ssh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
while [[ ${1:-} == -o || ${1:-} == -i ]]; do shift 2; done
[[ $1 == builduser@builder.example ]]
shift
cd "$TEST_REMOTE_HOME"
HOME="$TEST_REMOTE_HOME" bash -c "$*"
STUB
cat >"$test_dir/bin/rsync" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
# Preserve the real options and file-list stdin. Only replace the SSH destination
# with a local fake remote; real rsync decides which files actually get copied.
args=("$@")
last=$((${#args[@]} - 1))
[[ ${args[last]} == builduser@builder.example:* ]]
args[last]="$TEST_REMOTE_HOME/${args[last]#*:}"
"$REAL_RSYNC" "${args[@]}"
STUB
cat >"$test_dir/bin/nix" <<'STUB'
#!/usr/bin/env bash
# The preflight's name lookups: quiet-shell-smoke is a VM test, not a check.
if [[ ${1:-} == eval && ${TEST_NIX_EVAL:-0} == 1 ]]; then
  case "$2 $3 $5" in
    *'set: true') echo true ;;
    *'.#legacyPackages.x86_64-linux.ciTests '*'"quiet-shell-smoke"'*) echo true ;;
    *) echo false ;;
  esac
  exit 0
fi
printf 'local nix invoked\n' >&2
exit 37
STUB
chmod +x "$test_dir/bin/"*
# Nix sandboxes have no /usr/bin/env; use the Bash supplied by the check.
sed -i "1c#!$(command -v bash)" "$test_dir/bin/"*
export PATH="$test_dir/bin:$PATH"
export BUILDER_FQDN=builder.example BUILDER_USER=builduser
unset BUILDER_READY ON_BUILDER USE_BUILDER
cd "$test_dir/repo"
git init -q
git config user.name Test
git config user.email test@example.invalid
printf 'infra/terraform.tfvars\n' >.gitignore
printf 'do not transfer\n' >infra/terraform.tfvars
printf 'tracked before edit\n' >'tracked file'
cat >verify.sh <<'REMOTE'
#!/usr/bin/env bash
set -euo pipefail
[[ ${ON_BUILDER:-0} == 1 ]]
[[ ! -e infra/terraform.tfvars ]]
[[ $(cat 'tracked file') == 'tracked dirty contents' ]]
[[ $# == 3 && $1 == 'argument with spaces' && $2 == "quote's and \"quotes\"" && $3 == '$(must not execute)' ]]
printf 'remote verified\n' >> "$TEST_EVENTS"
exit 23
REMOTE
git add .
printf 'tracked dirty contents\n' >'tracked file'
rc=0
bash scripts/on-builder.sh bash verify.sh 'argument with spaces' "quote's and \"quotes\"" '$(must not execute)' || rc=$?
[[ $rc == 23 ]]
grep -Fxq 'gcloud' "$TEST_EVENTS"
grep -Fxq 'remote verified' "$TEST_EVENTS"
[[ -z $(find "$TEST_REMOTE_HOME/work" -mindepth 1 -maxdepth 1 -name 'run-*' -print) ]]

# A flake output that does not exist stops before the builder starts, and
# the miss names where the output is.
: >"$TEST_EVENTS"
rc=0
TEST_NIX_EVAL=1 bash scripts/on-builder.sh nix build .#checks.x86_64-linux.quiet-shell-smoke -L \
  2>"$test_dir/missing.log" || rc=$?
[[ $rc == 1 ]]
[[ ! -s $TEST_EVENTS ]]
grep -Fq 'did you mean .#legacyPackages.x86_64-linux.ciTests.quiet-shell-smoke?' "$test_dir/missing.log"
# An existing one goes ahead to the builder.
rc=0
TEST_NIX_EVAL=1 bash scripts/on-builder.sh nix build .#legacyPackages.x86_64-linux.ciTests.quiet-shell-smoke \
  >/dev/null 2>&1 || rc=$?
grep -Fxq 'gcloud' "$TEST_EVENTS"

# Fail startup, then prove the warning occurs before validate invokes local nix.
# Nix is stubbed, so a regression cannot accidentally start a local build.
rc=0
TEST_GCLOUD_RC=1 bash scripts/validate.sh flake-eval >"$test_dir/fallback.log" 2>&1 || rc=$?
[[ $rc == 37 ]]
awk '
  /remote builder: UNAVAILABLE, running on this machine instead/ { warned = 1 }
  /local nix invoked/ { if (!warned) exit 1; invoked = 1 }
  END { if (!warned || !invoked) exit 1 }
' "$test_dir/fallback.log"

# A build stopped for silence is tried once more; any other failure is not.
cat >"$test_dir/bin/nix" <<'STUB'
#!/usr/bin/env bash
[[ " $* " == *" --max-silent-time 7 "* ]] || exit 9
printf 'build\n' >>"$TEST_EVENTS"
if (($(wc -l <"$TEST_EVENTS") <= TEST_NIX_FAILURES)); then
  printf '%s\n' "$TEST_NIX_ERROR" >&2
  exit 1
fi
echo /nix/store/built
STUB
sed -i "1c#!$(command -v bash)" "$test_dir/bin/nix"
expect_builds() {
  local want_rc=$1 want_builds=$2 failures=$3 error=$4 rc=0
  : >"$TEST_EVENTS"
  ON_BUILDER=1 PRINT_PATHS=1 NIX_MAX_SILENT=7 TEST_NIX_FAILURES=$failures TEST_NIX_ERROR=$error \
    bash scripts/validate.sh host main-ci >"$test_dir/build.out" 2>"$test_dir/build.err" || rc=$?
  [[ $rc == "$want_rc" && $(wc -l <"$TEST_EVENTS") == "$want_builds" ]]
  [[ $rc != 0 || $(cat "$test_dir/build.out") == /nix/store/built ]]
  ((failures == 0)) || grep -Fq "$error" "$test_dir/build.err"
}
expect_builds 0 1 0 ''
expect_builds 0 2 1 'error: timed out after 7 seconds'
expect_builds 1 2 2 'error: timed out after 7 seconds'
expect_builds 1 1 1 'error: builder failed with exit code 1'
echo 'on-builder contract tests passed'
