#!/usr/bin/env bash
# A fake cloud: no network, and nothing real is created or deleted.
set -euo pipefail
script_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
test_dir=$(mktemp -d)
trap 'rm -rf "$test_dir"' EXIT
mkdir -p "$test_dir/bin"
export CLOUD="$test_dir/cloud"
cat >"$test_dir/bin/gcloud" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$CLOUD.log"
zone="" args=("$@")
for ((i = 0; i < $#; i++)); do [[ ${args[i]} != --zone ]] || zone=${args[i + 1]}; done
full() { [[ " ${FULL:-} " == *" $zone "* ]]; }
model() { cat "$CLOUD.model" 2>/dev/null || echo STANDARD; }
case "$2 $3" in
  "instances describe")
    [[ $4 == gcp-builder && $zone == "$(cat "$CLOUD.vm" 2>/dev/null)" ]] || exit 1
    echo "${STATUS:-TERMINATED} $(model)"
    ;;
  "instances set-scheduling")
    [[ ${SCHED_RC:-0} == 0 ]] || exit 1
    for ((i = 0; i < $#; i++)); do
      [[ ${args[i]} != --provisioning-model ]] || printf '%s' "${args[i + 1]}" >"$CLOUD.model"
    done
    ;;
  "instances start")
    if [[ -s $CLOUD.quota ]]; then
      left=$(cat "$CLOUD.quota")
      ((left > 0)) && {
        printf '%s' $((left - 1)) >"$CLOUD.quota"
        echo "Quota 'CPUS_ALL_REGIONS' exceeded. Limit: 16.0 globally."
        exit 1
      }
    fi
    if [[ $(model) == SPOT && " ${SPOT_FULL:-} " == *" $zone "* && -n ${SPOT_MSG:-} ]]; then
      echo "$SPOT_MSG"
      exit 1
    fi
    if full || { [[ $(model) == SPOT && " ${SPOT_FULL:-} " == *" $zone "* ]]; }; then
      echo ZONE_RESOURCE_POOL_EXHAUSTED
      exit 1
    fi
    [[ ${START_RC:-0} == 0 ]]
    ;;
  "instances create")
    ! full || exit 1
    [[ $4 != gcp-builder ]] || printf '%s' "$zone" >"$CLOUD.vm"
    ;;
  "instances delete") [[ $4 != gcp-builder ]] || rm -f "$CLOUD.vm" ;;
  "disks snapshot")
    [[ ! -e $CLOUD.snap ]] || exit 1
    touch "$CLOUD.snap"
    ;;
  "disks create") : ;;
  "snapshots describe")
    [[ -e $CLOUD.snap ]] || exit 1
    echo "$SNAP_TIME"
    ;;
  "snapshots delete") rm -f "$CLOUD.snap" ;;
  *) exit 99 ;;
esac
STUB
cat >"$test_dir/bin/ssh" <<'STUB'
#!/usr/bin/env bash
[[ ${SSH_RC:-0} == 0 ]]
STUB
printf '#!/usr/bin/env bash\n' >"$test_dir/bin/sleep"
sed -i "1c#!$(command -v bash)" "$test_dir/bin/"*
chmod +x "$test_dir/bin/"*
export PATH="$test_dir/bin:$PATH"
export BUILDER_FQDN=builder.example BUILDER_USER=builduser SNAP_TIME=2020-01-01T00:00:00Z
unset BUILDER_ZONE

run_start() (
  # shellcheck source=scripts/lib/builder.sh disable=SC1091
  source "$script_dir/lib/builder.sh"
  start_builder 2>/dev/null || return 1
  # shellcheck disable=SC2154 # builder_zone is set by the sourced lib/builder.sh
  [[ -z ${1:-} || $1 == "$builder_zone" ]]
)
reset_cloud() {
  rm -f "$CLOUD".*
  printf '%s' "$1" >"$CLOUD.vm"
}
line_of() { grep -n -m1 -- "$1" "$CLOUD.log" | cut -d: -f1; }

# A running zone needs no move, and the VM is found wherever it is.
reset_cloud europe-west2-c
run_start europe-west2-c
if grep -q 'snapshot' "$CLOUD.log"; then
  echo 'moved without a capacity failure' >&2
  exit 1
fi

# A stopped standard VM is switched to Spot before it starts.
reset_cloud europe-west2-a
run_start europe-west2-a
[[ $(cat "$CLOUD.model") == SPOT ]]
sched=$(line_of 'instances set-scheduling gcp-builder --zone europe-west2-a --provisioning-model SPOT')
start=$(line_of 'instances start')
((sched < start))
grep -q -- '--instance-termination-action STOP' "$CLOUD.log"

# No Spot capacity: it starts at the standard price in place, without a move.
reset_cloud europe-west2-a
SPOT_FULL=europe-west2-a run_start europe-west2-a
[[ $(cat "$CLOUD.model") == STANDARD && $(grep -c 'instances start' "$CLOUD.log") == 2 ]]
if grep -q 'snapshot' "$CLOUD.log"; then
  echo 'moved when only Spot capacity was missing' >&2
  exit 1
fi
# ... and the next start tries Spot again.
run_start europe-west2-a
[[ $(cat "$CLOUD.model") == SPOT ]]

# BUILDER_PROVISIONING=STANDARD keeps (or puts) it on the standard price.
reset_cloud europe-west2-a
printf SPOT >"$CLOUD.model"
BUILDER_PROVISIONING=STANDARD run_start europe-west2-a
[[ $(cat "$CLOUD.model") == STANDARD ]]

# A stockout reported only as a message still falls back in place.
reset_cloud europe-west2-a
SPOT_FULL=europe-west2-a SPOT_MSG="The zone 'europe-west2-a' does not have enough resources available to fulfill the request." \
  run_start europe-west2-a
[[ $(cat "$CLOUD.model") == STANDARD ]] && ! grep -q 'snapshot' "$CLOUD.log"

# STANDARD asked for while the VM runs on Spot fails instead of running on Spot.
reset_cloud europe-west2-a
printf SPOT >"$CLOUD.model"
if STATUS=RUNNING BUILDER_PROVISIONING=STANDARD run_start; then
  echo 'ran on Spot after STANDARD was asked for' >&2
  exit 1
fi
if grep -q 'instances start' "$CLOUD.log"; then exit 1; fi
# ... and refused scheduling with STANDARD asked for does not start either.
reset_cloud europe-west2-a
printf SPOT >"$CLOUD.model"
if SCHED_RC=1 BUILDER_PROVISIONING=STANDARD run_start; then
  echo 'started on Spot after the switch to STANDARD failed' >&2
  exit 1
fi
if grep -q 'instances start' "$CLOUD.log"; then exit 1; fi

# A refused scheduling change (CI's account) still starts the VM as it is.
reset_cloud europe-west2-a
SCHED_RC=1 run_start europe-west2-a
# ... but a Spot stockout it cannot fall back from fails without a move.
reset_cloud europe-west2-a
printf SPOT >"$CLOUD.model"
if SCHED_RC=1 SPOT_FULL=europe-west2-a run_start; then
  echo 'succeeded without Spot capacity or a fallback' >&2
  exit 1
fi
[[ $(cat "$CLOUD.vm") == europe-west2-a && ! -e $CLOUD.snap ]]

# A full zone moves to the next one with room, in the safe order.
reset_cloud europe-west2-a
FULL=europe-west2-a run_start europe-west2-b
[[ $(cat "$CLOUD.vm") == europe-west2-b ]]
[[ ! -e $CLOUD.snap ]]
probe=$(line_of 'instances create gcp-builder-probe --zone europe-west2-b')
snap=$(line_of 'disks snapshot')
del=$(line_of 'instances delete gcp-builder --zone europe-west2-a')
new=$(line_of 'instances create gcp-builder --zone europe-west2-b')
((probe < snap && snap < del && del < new))

# It skips a second full zone.
reset_cloud europe-west2-a
FULL='europe-west2-a europe-west2-b' run_start europe-west2-c

# With nowhere to go, the VM is left exactly as it was.
reset_cloud europe-west2-a
if FULL='europe-west2-a europe-west2-b europe-west2-c' run_start; then
  echo 'succeeded with every zone full' >&2
  exit 1
fi
[[ $(cat "$CLOUD.vm") == europe-west2-a && ! -e $CLOUD.snap ]]

# Other start failures must not trigger a move.
reset_cloud europe-west2-a
if START_RC=1 run_start; then
  echo 'succeeded after a start failure' >&2
  exit 1
fi
[[ $(cat "$CLOUD.vm") == europe-west2-a && ! -e $CLOUD.snap ]]

# A CPU quota refusal is retried while BUILDER_QUOTA_WAIT allows, never moved.
reset_cloud europe-west2-a
printf 2 >"$CLOUD.quota"
BUILDER_QUOTA_WAIT=1800 run_start europe-west2-a
[[ $(grep -c 'instances start' "$CLOUD.log") == 3 && ! -e $CLOUD.snap ]]
# Without a wait it fails at once, still without a move.
reset_cloud europe-west2-a
printf 2 >"$CLOUD.quota"
if run_start; then
  echo 'succeeded while the CPU quota was taken' >&2
  exit 1
fi
[[ $(grep -c 'instances start' "$CLOUD.log") == 1 && ! -e $CLOUD.snap ]]

# The snapshot stays if the new VM never answers.
reset_cloud europe-west2-a
if FULL=europe-west2-a SSH_RC=1 run_start; then
  echo 'succeeded without SSH' >&2
  exit 1
fi
[[ -e $CLOUD.snap ]]

# An interrupted move resumes from an old snapshot, but not a recent one.
rm -f "$CLOUD".*
touch "$CLOUD.snap"
run_start europe-west2-a
[[ $(cat "$CLOUD.vm") == europe-west2-a && ! -e $CLOUD.snap ]]
rm -f "$CLOUD".*
touch "$CLOUD.snap"
if SNAP_TIME=$(date -u +%Y-%m-%dT%H:%M:%SZ) run_start; then
  echo 'touched a move that may still be running' >&2
  exit 1
fi
[[ ! -e $CLOUD.vm ]]
echo 'builder zone-move tests passed'
