# shellcheck shell=bash disable=SC2016,SC2029,SC2154
# (SC2154: builder_* and gcloud_cmd come from scripts/lib/builder.sh, which
# home/profiles/on-worker.nix places above this text.)
# on-worker: run long CPU-heavy jobs from any Git checkout on the on-demand
# gcp-builder VM, which runs them as its `jobs` user next to its builds
# (modules/nixos/profiles/batch-jobs). Installed by home/profiles/on-worker.nix,
# which puts scripts/lib/builder.sh (VM start/stop, zone moves), the registry's
# builder address and NOTIFY_TOKEN_FILE above this text.
#
# Each checkout gets a persistent workspace on the worker, so .venv and caches
# survive between runs. Jobs run detached under the worker's `jobs` user and
# keep the VM up until they finish; it powers itself off 20 minutes after.

usage() {
  cat <<'EOF'
usage: on-worker <command> [args]

  run [options] [--] CMD...  Sync this checkout to the worker and start CMD there
      -n, --name NAME          job name (default: <repo>-<timestamp>)
      -i, --include PATH       also sync PATH (repeatable; e.g. gitignored data)
      -t, --max-runtime DUR    stop the job after DUR (systemd time, default 24h)
      -w, --wait               follow the log and exit with the job's status
  status                     List jobs and their state (never starts the VM)
  logs [-f] [NAME]           Show a job's log (default: the newest job)
  wait [NAME]                Follow a job until it ends; exit with its status
  stop NAME                  Stop a running job
  pull PATH...               Copy PATHs from this checkout's workspace back here
  sync [-i PATH]...          Only sync this checkout to its workspace
  ssh [CMD...]               Shell (or CMD) in this checkout's workspace
  start                      Start the VM and wait for SSH
  down [-f]                  Power the VM off (refuses while a job runs or the VM
                             can't be asked, unless -f)

CMD runs in a login shell from the checkout root, e.g.
  on-worker run -n calib -- uv run python scripts/calibrate.py --workers 14
A single quoted CMD is shell code, as with ssh; several words are one command:
  on-worker ssh 'nproc; free -g | head -2'
Files synced: everything Git tracks plus untracked files that are not ignored.
Symlinks that point outside the checkout are copied as their targets.
EOF
}

die() {
  echo "on-worker: $*" >&2
  exit 1
}

control_dir="${XDG_RUNTIME_DIR:-/tmp}/on-worker"
mkdir -p "$control_dir"
chmod 700 "$control_dir"
ssh_opts=(
  -o BatchMode=yes
  -o ConnectTimeout=5
  -o ServerAliveInterval=30
  -o StrictHostKeyChecking=accept-new
  -o ControlMaster=auto
  -o "ControlPath=$control_dir/%C"
  -o ControlPersist=120
)
target="jobs@$builder_fqdn"

remote() {
  ssh "${ssh_opts[@]}" "$target" "$@"
}

# Run a bash script on the worker with positional args.
remote_script() {
  local script=$1
  shift
  local args
  printf -v args '%q ' "$@"
  ssh "${ssh_opts[@]}" "$target" "bash -s -- $args" <<<"$script"
}

# The shell code for a CMD given as arguments. One argument is code already, as
# with plain ssh ('a; b | c'); several are one command's words, kept as given.
shell_code() {
  if (($# == 1)); then
    printf '%s' "$1"
  else
    printf '%q ' "$@"
  fi
}

reachable() {
  ssh "${ssh_opts[@]}" -o ConnectTimeout=5 "$target" true 2>/dev/null
}

# Prints the VM's GCE status (RUNNING, TERMINATED, ...), or nothing.
vm_status() {
  resolve_gcloud_cmd || return 0
  "${gcloud_cmd[@]}" compute instances list --filter="name=$builder_name" \
    --format='value(status)' 2>/dev/null || true
}

# True when the VM is powered off. Jobs keep it up, so off means none is
# running, and status/stop can answer without booting it. Leaves what it found
# in vm_state: "reachable", or the GCE status of a VM that does not answer.
vm_state=""
vm_is_off() {
  if reachable; then
    vm_state=reachable
    return 1
  fi
  vm_state=$(vm_status)
  case $vm_state in
  TERMINATED | STOPPED | SUSPENDED) return 0 ;;
  *) return 1 ;;
  esac
}

off_notice() {
  echo "on-worker: $builder_name is powered off, so no job is running." >&2
  echo "  Past jobs' logs and results stay on its disk: 'on-worker logs NAME' or 'on-worker pull PATH' boots it." >&2
}

# The library's start_builder finds the VM, retries a CPU quota refusal, moves
# it out of a full zone (or resumes an interrupted move) and waits for SSH as
# builder_user, which on-worker.nix sets to jobs. A job can wait out another
# VM's hold on the quota for longer than an interactive build would.
start_vm() {
  # BUILDER_PROVISIONING=STANDARD must check the model even on a running VM.
  [[ ${BUILDER_PROVISIONING:-SPOT} == STANDARD ]] || ! reachable || return 0
  BUILDER_QUOTA_WAIT=${ON_WORKER_QUOTA_WAIT:-1800} start_builder ||
    die "could not start $builder_name"
}

toplevel=""
workspace=""
resolve_checkout() {
  toplevel=$(git rev-parse --show-toplevel 2>/dev/null) || die "not inside a Git checkout"
  local base hash
  base=$(basename "$toplevel" | tr -c 'A-Za-z0-9_.\n-' '-')
  hash=$(printf '%s' "$toplevel" | sha256sum | cut -c1-8)
  workspace="work/$base-$hash"
}

seed_notify_token() {
  [[ -n ${NOTIFY_TOKEN_FILE:-} && -r $NOTIFY_TOKEN_FILE ]] || return 0
  # The URL file held the public topic before #630; jobs now post to the
  # self-hosted server with this publish-only token. Moved into place, so a full
  # disk leaves the earlier token instead of an empty file.
  remote 'umask 077; mkdir -p ~/.config/worker; rm -f ~/.config/worker/notify-url; cat > ~/.config/worker/ntfy-token.new && mv ~/.config/worker/ntfy-token.new ~/.config/worker/ntfy-token' <"$NOTIFY_TOKEN_FILE" ||
    echo "on-worker: could not seed the ntfy token; jobs will finish silently" >&2
}

sync_checkout() {
  local includes=("$@")
  remote "mkdir -p '$workspace'"
  (
    cd "$toplevel" || exit
    # A symlink pointing outside the checkout (a worktree's link to the main
    # checkout's data cache, say) would dangle on the worker, so copy what it
    # points to instead. -r makes a linked directory arrive with its contents;
    # git lists files only, so nothing else recurses. Links inside the
    # checkout stay links.
    git ls-files -z --cached --others --exclude-standard |
      rsync -a -r --copy-unsafe-links --from0 --files-from=- --ignore-missing-args \
        -e "ssh ${ssh_opts[*]}" ./ "$target:$workspace/"
    if ((${#includes[@]} > 0)); then
      rsync -a --relative --copy-unsafe-links -e "ssh ${ssh_opts[*]}" -- "${includes[@]}" "$target:$workspace/"
    fi
  )
}

# Remote side of `status`: one line per job, newest first.
status_script='
cd ~/jobs 2>/dev/null || { echo "no jobs yet"; exit 0; }
printf "%-36s %-12s %-17s %s\n" JOB STATE STARTED COMMAND
for dir in $(ls -1t); do
  [[ -d $dir ]] || continue
  if systemctl --user is-active -q "worker-job-$dir" 2>/dev/null; then
    state=running
  elif [[ -f $dir/exit ]]; then
    rc=$(<"$dir/exit")
    if [[ $rc == 0 ]]; then state=done; else state="failed($rc)"; fi
  else
    state=lost
  fi
  started=$(date -d "@$(cat "$dir/started" 2>/dev/null || echo 0)" "+%Y-%m-%d %H:%M")
  printf "%-36s %-12s %-17s %s\n" "$dir" "$state" "$started" "$(head -c 80 "$dir/command" 2>/dev/null)"
done
'

# Remote side of `wait`: follow the log until the unit ends, then exit with
# the recorded status.
wait_script='
name=$1
dir=~/jobs/$name
[[ -d $dir ]] || { echo "on-worker: no job $name" >&2; exit 2; }
touch "$dir/log"
tail -n +1 -F "$dir/log" 2>/dev/null &
tail_pid=$!
while systemctl --user is-active -q "worker-job-$name" 2>/dev/null; do sleep 5; done
sleep 1
kill "$tail_pid" 2>/dev/null
rc=$(cat "$dir/exit" 2>/dev/null || echo 255)
echo "on-worker: job $name exited with status $rc" >&2
exit "$rc"
'

newest_job() {
  remote 'ls -1t ~/jobs 2>/dev/null | head -n1'
}

cmd_run() {
  local name="" max_runtime=24h wait=0 includes=()
  while (($# > 0)); do
    case $1 in
    -n | --name)
      name=$2
      shift 2
      ;;
    -i | --include)
      includes+=("$2")
      shift 2
      ;;
    -t | --max-runtime)
      max_runtime=$2
      shift 2
      ;;
    -w | --wait)
      wait=1
      shift
      ;;
    --)
      shift
      break
      ;;
    -*) die "unknown run option: $1" ;;
    *) break ;;
    esac
  done
  (($# > 0)) || die "run needs a command (on-worker run -- CMD...)"
  resolve_checkout
  [[ -n $name ]] || name="$(basename "$workspace" | sed 's/-[0-9a-f]\{8\}$//')-$(date +%Y%m%d-%H%M%S)"
  [[ $name =~ ^[A-Za-z0-9_.-]+$ ]] || die "job name may only contain letters, digits, _ . -"

  start_vm
  seed_notify_token
  echo "on-worker: syncing $toplevel" >&2
  sync_checkout "${includes[@]}"

  local command
  command=$(shell_code "$@")
  remote_script '
name=$1 workspace=$2 max_runtime=$3 command=$4
if systemctl --user is-active -q "worker-job-$name" 2>/dev/null; then
  echo "on-worker: job $name is already running" >&2
  exit 1
fi
others=$(systemctl --user list-units --state=active --no-legend --plain "worker-job-*" 2>/dev/null |
  sed -n "s/^worker-job-\(.*\)\.service.*/\1/p" | tr "\n" " ")
if [[ -n $others ]]; then
  echo "on-worker: also running: $others(they share the $(nproc) vCPUs; size worker counts accordingly)" >&2
fi
rm -rf ~/jobs/"$name"
# Created here, not only by worker-job, so a --wait that starts at once finds it.
mkdir -p ~/jobs/"$name"
systemd-run --user --quiet --collect --unit "worker-job-$name" \
  --working-directory "$HOME/$workspace" \
  -p RuntimeMaxSec="$max_runtime" -p KillMode=control-group -p TimeoutStopSec=30s \
  "$(command -v worker-job)" "$name" "$command"
' "$name" "$workspace" "$max_runtime" "$command"

  echo "on-worker: started job $name (max runtime $max_runtime)" >&2
  echo "  follow:  on-worker logs -f $name"
  echo "  results: on-worker pull <path>"
  if ((wait)); then
    remote_script "$wait_script" "$name"
  fi
}

cmd_logs() {
  local follow=0 name
  if [[ ${1:-} == -f ]]; then
    follow=1
    shift
  fi
  name=${1:-$(newest_job)}
  [[ -n $name ]] || die "no jobs yet"
  if ((follow)); then
    remote_script "$wait_script" "$name"
  else
    remote "cat ~/jobs/'$name'/log"
  fi
}

cmd_pull() {
  (($# > 0)) || die "pull needs at least one path"
  resolve_checkout
  local sources=() path
  for path in "$@"; do
    sources+=("$target:$workspace/./${path#./}")
  done
  (cd "$toplevel" && rsync -a --relative -e "ssh ${ssh_opts[*]}" -- "${sources[@]}" ./)
}

cmd_down() {
  local force=0 busy
  [[ ${1:-} != -f ]] || force=1
  # Only an answer from the VM itself shows that it is idle. Without one (this
  # laptop off the tailnet, a dropped connection) a job may still be running.
  if ((! force)) && ! vm_is_off; then
    # The VM also builds for main and CI; build users own running builds.
    busy=$(remote '
      if systemctl --user list-units --state=active --no-legend "worker-job-*" | grep -q .; then
        echo job
      elif ps -eo user= | grep -q "^nixbld"; then
        echo build
      else
        echo idle
      fi') || die "could not ask $builder_name whether a job is running; use down -f to power off anyway"
    case $busy in
    idle) ;;
    job) die "a job is still running (on-worker status); use down -f to power off anyway" ;;
    build) die "a Nix build is running on $builder_name; use down -f to power off anyway" ;;
    *) die "unexpected answer from $builder_name; use down -f to power off anyway" ;;
    esac
  fi
  stop_builder || die "could not power off $builder_name"
}

sub=${1:-}
[[ -n $sub ]] || {
  usage
  exit 2
}
shift
case $sub in
run) cmd_run "$@" ;;
status)
  if vm_is_off; then
    off_notice
    exit 0
  fi
  # Only asks: a VM that is up but silent (booting, overloaded, or this laptop
  # off the tailnet) is reported, not started and waited for.
  [[ $vm_state == reachable ]] ||
    die "$builder_name does not answer over SSH (GCE status: ${vm_state:-unknown}), so its jobs can't be listed; it may be booting, stopping or overloaded, or this machine is off the tailnet"
  remote_script "$status_script"
  ;;
logs)
  start_vm
  cmd_logs "$@"
  ;;
wait)
  start_vm
  name=${1:-$(newest_job)}
  remote_script "$wait_script" "$name"
  ;;
stop)
  [[ -n ${1:-} ]] || die "stop needs a job name"
  if vm_is_off; then
    off_notice
    exit 0
  fi
  start_vm
  remote "systemctl --user stop 'worker-job-$1'"
  ;;
pull)
  start_vm
  cmd_pull "$@"
  ;;
sync)
  includes=()
  while [[ ${1:-} == -i || ${1:-} == --include ]]; do
    includes+=("$2")
    shift 2
  done
  resolve_checkout
  start_vm
  sync_checkout "${includes[@]}"
  ;;
ssh)
  resolve_checkout
  start_vm
  if (($# > 0)); then
    cmd=$(shell_code "$@")
    # A checkout that was never synced has no workspace yet: say so instead
    # of failing with a bare cd error.
    ssh "${ssh_opts[@]}" "$target" "cd '$workspace' 2>/dev/null || { echo \"on-worker: this checkout is not on the worker yet; run 'on-worker sync' first\" >&2; exit 2; }; bash -lc $(printf '%q' "$cmd")"
  else
    ssh "${ssh_opts[@]}" -t "$target" "cd '$workspace' 2>/dev/null; exec bash -l"
  fi
  ;;
start) start_vm ;;
down) cmd_down "$@" ;;
-h | --help | help) usage ;;
*)
  usage >&2
  exit 2
  ;;
esac
