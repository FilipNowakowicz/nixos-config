#!/usr/bin/env bash
# on-worker drives the VM through scripts/lib/builder.sh. Assemble it the way
# home/profiles/on-worker.nix does and run it against a fake cloud and SSH.
set -euo pipefail
script_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
repo_root=$(dirname -- "$script_dir")
test_dir=$(mktemp -d)
trap 'rm -rf "$test_dir"' EXIT
mkdir -p "$test_dir/bin"
export CLOUD="$test_dir/cloud"

{
  printf '#!%s\nset -euo pipefail\n' "$(command -v bash)"
  cat "$repo_root/scripts/lib/builder.sh"
  printf '%s\n' 'builder_fqdn=builder.example' 'builder_user="jobs"' 'builder_ssh_tries=60' 'NOTIFY_TOKEN_FILE='
  cat "$repo_root/home/files/scripts/on-worker.sh"
} >"$test_dir/bin/on-worker"

cat >"$test_dir/bin/gcloud" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$CLOUD.log"
zone="" args=("$@")
for ((i = 0; i < $#; i++)); do [[ ${args[i]} != --zone ]] || zone=${args[i + 1]}; done
case "$2 $3" in
  "instances describe") [[ $4 == gcp-builder && $zone == "$(cat "$CLOUD.vm" 2>/dev/null)" ]] ;;
  "instances list") [[ -e $CLOUD.running ]] && echo RUNNING || echo TERMINATED ;;
  "instances start")
    if [[ -s $CLOUD.quota ]]; then
      left=$(cat "$CLOUD.quota")
      ((left > 0)) && {
        printf '%s' $((left - 1)) >"$CLOUD.quota"
        echo "Quota 'CPUS_ALL_REGIONS' exceeded. Limit: 16.0 globally."
        exit 1
      }
    fi
    touch "$CLOUD.running"
    ;;
  "instances stop") rm -f "$CLOUD.running" ;;
  "instances create")
    [[ $4 != gcp-builder ]] || {
      printf '%s' "$zone" >"$CLOUD.vm"
      touch "$CLOUD.running"
    }
    ;;
  "instances delete") : ;;
  "disks create") : ;;
  "snapshots describe")
    [[ -e $CLOUD.snap ]] || exit 1
    echo 2020-01-01T00:00:00Z
    ;;
  "snapshots delete") rm -f "$CLOUD.snap" ;;
  *) exit 99 ;;
esac
STUB
# Records each login and answers only while the VM runs.
cat >"$test_dir/bin/ssh" <<'STUB'
#!/usr/bin/env bash
user=""
while [[ $1 == -o || $1 == -i || $1 == -t || $1 == -l ]]; do
  [[ $1 != -l ]] || user=$2@ # how rsync passes user@host
  [[ $1 == -t ]] && shift || shift 2
done
printf '%s\n' "$user$1" >>"$CLOUD.ssh"
[[ -e $CLOUD.running && ! -e $CLOUD.unreachable ]] || exit 255
shift
# With $CLOUD.home, run commands there as the worker would.
if [[ -d $CLOUD.home && $# -gt 0 && $* != true ]]; then
  cd "$CLOUD.home" && exec bash -c "$*"
fi
[[ $# == 0 || $* == true ]]
STUB
printf '#!/usr/bin/env bash\n' >"$test_dir/bin/sleep"
sed -i "1c#!$(command -v bash)" "$test_dir/bin/gcloud" "$test_dir/bin/ssh" "$test_dir/bin/sleep"
chmod +x "$test_dir/bin/"*
export PATH="$test_dir/bin:$PATH"
export XDG_RUNTIME_DIR="$test_dir/run"
unset BUILDER_ZONE BUILDER_FQDN BUILDER_USER ON_WORKER_QUOTA_WAIT

reset_cloud() {
  rm -f "$CLOUD".*
  [[ -z ${1:-} ]] || printf '%s' "$1" >"$CLOUD.vm"
}

# status on a powered-off VM answers without starting it.
reset_cloud europe-west2-b
on-worker status 2>/dev/null
if grep -q 'instances start' "$CLOUD.log"; then
  echo 'status started a powered-off VM' >&2
  exit 1
fi

# status on a VM that is up but silent says so at once; it does not start it.
reset_cloud europe-west2-b
touch "$CLOUD.running" "$CLOUD.unreachable"
if on-worker status 2>"$test_dir/err"; then
  echo 'status succeeded without an answer from the VM' >&2
  exit 1
fi
grep -q 'GCE status: RUNNING' "$test_dir/err"
if grep -q 'instances start' "$CLOUD.log"; then
  echo 'status started a VM that does not answer' >&2
  exit 1
fi

# start finds the VM's zone, starts it there and logs in as jobs only.
reset_cloud europe-west2-b
on-worker start 2>/dev/null
grep -qx 'compute instances start gcp-builder --zone europe-west2-b --quiet' "$CLOUD.log"
[[ $(sort -u "$CLOUD.ssh") == jobs@builder.example ]]

# A CPU quota refusal is waited out by default (1800 s), not fatal.
reset_cloud europe-west2-a
printf 2 >"$CLOUD.quota"
on-worker start 2>/dev/null
[[ $(grep -c 'instances start' "$CLOUD.log") == 3 ]]

# A move that died partway (no VM, old snapshot) is resumed, not "cannot find".
reset_cloud
touch "$CLOUD.snap"
on-worker start 2>/dev/null
[[ $(cat "$CLOUD.vm") == europe-west2-a && ! -e $CLOUD.snap ]]

# down powers the VM off in whatever zone it is in.
reset_cloud europe-west2-c
touch "$CLOUD.running"
on-worker down -f
grep -qx 'compute instances stop gcp-builder --zone europe-west2-c --quiet' "$CLOUD.log"
[[ ! -e $CLOUD.running ]]

# down without -f asks the VM first. A running job, or no answer at all (here
# SSH is down while GCE says RUNNING), keeps it on; an idle VM powers off.
worker_tool() {
  printf '#!%s\n%s\n' "$(command -v bash)" "$2" >"$test_dir/bin/$1"
  chmod +x "$test_dir/bin/$1"
}
stays_on() { # $1=expected message
  if on-worker down 2>"$test_dir/err"; then
    echo "down powered the VM off, expected: $1" >&2
    exit 1
  fi
  grep -q "$1" "$test_dir/err"
  [[ -e $CLOUD.running ]]
}
reset_cloud europe-west2-c
touch "$CLOUD.running"
mkdir -p "$CLOUD.home"
worker_tool ps 'echo root'
worker_tool systemctl 'echo worker-job-x.service'
stays_on 'a job is still running'
worker_tool systemctl ''
worker_tool ps 'echo nixbld1'
stays_on 'a Nix build is running'
touch "$CLOUD.unreachable"
stays_on 'could not ask gcp-builder'
rm "$CLOUD.unreachable"
worker_tool ps 'echo root'
on-worker down
[[ ! -e $CLOUD.running ]]
rm -r "$CLOUD.home" "$test_dir/bin/ps" "$test_dir/bin/systemctl"

# ssh CMD from a checkout that was never synced names the fix, not a cd error.
reset_cloud europe-west2-b
touch "$CLOUD.running"
mkdir -p "$CLOUD.home" "$test_dir/repo"
git -C "$test_dir/repo" init -q
if (cd "$test_dir/repo" && on-worker ssh echo hi) 2>"$test_dir/err"; then
  echo 'ssh into an unsynced checkout succeeded' >&2
  exit 1
fi
grep -q "run 'on-worker sync' first" "$test_dir/err"
toplevel=$(git -C "$test_dir/repo" rev-parse --show-toplevel)
mkdir -p "$CLOUD.home/work/repo-$(printf '%s' "$toplevel" | sha256sum | cut -c1-8)"
[[ $(cd "$test_dir/repo" && on-worker ssh echo hi) == hi ]]

# One quoted CMD is shell code, as with plain ssh; several words stay one
# command, so their metacharacters are data. The same holds for run.
[[ $(cd "$test_dir/repo" && on-worker ssh 'echo a; echo b | tr b c') == $'a\nc' ]]
# shellcheck disable=SC2016 # literal on purpose
[[ $(cd "$test_dir/repo" && on-worker ssh echo 'a; echo b' '$HOME') == 'a; echo b $HOME' ]]
worker_tool systemctl 'exit 1'
worker_tool worker-job ''
# shellcheck disable=SC2016 # expanded by the stub
worker_tool systemd-run 'printf "%s\n" "${@: -1}" >"$CLOUD.command"'
run_job() { (cd "$test_dir/repo" && HOME="$CLOUD.home" on-worker run -n t -- "$@") >/dev/null 2>&1; }
run_job 'echo a; echo b | tr b c'
[[ $(bash -c "$(cat "$CLOUD.command")") == $'a\nc' ]]
run_job echo 'a; echo b'
[[ $(bash -c "$(cat "$CLOUD.command")") == 'a; echo b' ]]
echo 'on-worker builder tests passed'
