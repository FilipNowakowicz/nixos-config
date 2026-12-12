# shellcheck shell=bash disable=SC2034
# Shared helpers for reaching the on-demand gcp-builder VM. Sourced by
# scripts/validate.sh, scripts/on-builder.sh and scripts/rebuild-remote.sh, and
# included in on-worker (home/profiles/on-worker.nix), which runs from any repo.

builder_name="gcp-builder"
# Set BUILDER_ZONE to skip the lookup; start_builder otherwise finds the VM.
builder_zone="${BUILDER_ZONE:-}"
builder_zones=(europe-west2-a europe-west2-b europe-west2-c)
# 14 vCPU leaves 1 of the 16-vCPU CPUS_ALL_REGIONS cap for the homeserver; it
# also runs on-worker jobs (#592). 32 GB, as the n2-standard-8 it replaced had.
builder_machine_type="n2-custom-14-32768"
# Pricing the VM starts at: SPOT (default, 60-90% cheaper, but Google may stop
# it with 30 s warning) or STANDARD (BUILDER_PROVISIONING=STANDARD, for a long
# job that must not be cut short). A Spot start that finds no capacity falls
# back to STANDARD; the next start tries Spot again. See hosts/gcp-builder.
builder_provisioning="${BUILDER_PROVISIONING:-SPOT}"
builder_probe="gcp-builder-probe"
# Doubles as a lock: snapshot names are unique, so only one move can begin.
builder_snapshot="gcp-builder-move"
builder_fqdn="${BUILDER_FQDN:-}"
builder_user="${BUILDER_USER:-}"
builder_key="${BUILDER_SSH_KEY:-/run/secrets/gcp_builder_build_key}" # root-owned on main; daemon reads it
# maxjobs, speed factor and features for --builders; resolve_builder_fqdn reads
# them from the registry (lib/hosts.nix gcp-builder.remoteBuilder).
builder_maxjobs="${BUILDER_MAXJOBS:-}"
builder_system=""
builder_speed=""
builder_features=""
builder_registry="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." 2>/dev/null && pwd)/lib/hosts.nix"
# SSH readiness probes, 3 s apart, after the VM starts.
builder_ssh_tries=40
gcloud_cmd=()

# Only hosts with the build key deployed use the builder, so CI and fresh clones
# keep working locally.
builder_enabled() {
  [[ ${USE_BUILDER:-1} != 0 ]] || return 1
  [[ -e $builder_key ]] || return 1
}

# Hosts do not carry the Google Cloud SDK as a base package.
resolve_gcloud_cmd() {
  if command -v gcloud >/dev/null 2>&1; then
    gcloud_cmd=(gcloud)
  elif command -v nix >/dev/null 2>&1; then
    gcloud_cmd=(nix shell nixpkgs#google-cloud-sdk -c gcloud)
  else
    return 1
  fi
}

# The registry's FQDN, login (deploy.sshUser) and remoteBuilder spec, read from
# lib/hosts.nix in one evaluation without evaluating the flake. Values already
# set (BUILDER_FQDN, BUILDER_USER, BUILDER_MAXJOBS, or on-worker's) are kept.
# CI has no Nix and sets the first two; invariants-gcp-builder keeps the
# workflows equal to the registry.
read_builder_registry() {
  local spec fqdn user system maxjobs speed features
  # Nix, not the shell, interpolates the ${...} below.
  # shellcheck disable=SC2016
  spec="$(nix eval --raw --file "$builder_registry" gcp-builder --apply 'h: with h.remoteBuilder; "${h.tailnetFQDN} ${h.deploy.sshUser} ${h.system} ${toString maxJobs} ${toString speedFactor} ${builtins.concatStringsSep "," supportedFeatures}"' 2>/dev/null || true)"
  read -r fqdn user system maxjobs speed features <<<"$spec" || true
  [[ -n $builder_fqdn ]] || builder_fqdn="$fqdn"
  [[ -n $builder_user ]] || builder_user="$user"
  [[ -n $builder_system ]] || builder_system="$system"
  [[ -n $builder_maxjobs ]] || builder_maxjobs="$maxjobs"
  [[ -n $builder_speed ]] || builder_speed="$speed"
  [[ -n $builder_features ]] || builder_features="$features"
}

# The address and login to reach the builder.
resolve_builder_fqdn() {
  [[ -n $builder_fqdn && -n $builder_user ]] || read_builder_registry
  [[ -n $builder_fqdn && -n $builder_user ]] || {
    echo "remote builder: could not read gcp-builder from $builder_registry (set BUILDER_FQDN and BUILDER_USER)" >&2
    return 1
  }
}

# The --builders entry for nix; fails if the registry could not be read.
builder_spec() {
  [[ -n $builder_system && -n $builder_maxjobs && -n $builder_speed && -n $builder_features ]] ||
    read_builder_registry
  resolve_builder_fqdn || return 1
  [[ -n $builder_system && -n $builder_maxjobs && -n $builder_speed && -n $builder_features ]] || {
    echo "remote builder: could not read gcp-builder.remoteBuilder from $builder_registry" >&2
    return 1
  }
  printf 'ssh-ng://%s@%s %s %s %s %s %s\n' "$builder_user" "$builder_fqdn" "$builder_system" \
    "$builder_key" "$builder_maxjobs" "$builder_speed" "$builder_features"
}

builder_ssh_opts() {
  # On main the build key is root-only, so ssh skips the unreadable file and
  # uses the caller's own key.
  printf '%s\n' -o BatchMode=yes -o ConnectTimeout=5 -o ServerAliveInterval=30 \
    -o StrictHostKeyChecking=accept-new -o IdentitiesOnly=no -i "$builder_key"
}

find_builder_zone() {
  local zone
  [[ -z $builder_zone ]] || return 0
  for zone in "${builder_zones[@]}"; do
    if "${gcloud_cmd[@]}" compute instances describe "$builder_name" --zone "$zone" \
      --format='value(name)' >/dev/null 2>&1; then
      builder_zone=$zone
      return 0
    fi
  done
  return 1
}

# Settings shared by the real VM and the capacity probe, so a successful probe
# also shows that CI's account may create this VM.
builder_instance_args() {
  printf '%s\n' --machine-type "$builder_machine_type" --enable-nested-virtualization \
    --network-interface network=default,subnet=default,network-tier=PREMIUM \
    --tags gcp-builder --metadata serial-port-enable=TRUE \
    --shielded-vtpm --shielded-integrity-monitoring --no-shielded-secure-boot \
    --resource-policies gcp-builder-weekly-prebuild \
    --no-service-account --no-scopes --maintenance-policy MIGRATE --restart-on-failure --quiet
}

# Google offers no capacity query, so create a throwaway VM and delete it.
zone_has_capacity() {
  local zone=$1 args rc=0
  mapfile -t args < <(builder_instance_args)
  "${gcloud_cmd[@]}" compute instances create "$builder_probe" --zone "$zone" "${args[@]}" \
    --image-family debian-12 --image-project debian-cloud \
    --boot-disk-size 10GB --boot-disk-type pd-standard >/dev/null 2>&1 || rc=$?
  "${gcloud_cmd[@]}" compute instances delete "$builder_probe" --zone "$zone" --quiet >/dev/null 2>&1 || true
  return "$rc"
}

first_zone_with_capacity() {
  local zone
  for zone in "${builder_zones[@]}"; do
    [[ $zone != "${1:-}" ]] || continue
    if zone_has_capacity "$zone"; then
      printf '%s\n' "$zone"
      return 0
    fi
  done
  return 1
}

place_builder() {
  local zone=$1 args
  mapfile -t args < <(builder_instance_args)
  "${gcloud_cmd[@]}" compute disks create "$builder_name" --zone "$zone" \
    --source-snapshot "$builder_snapshot" --type pd-balanced --size 100GB --quiet >/dev/null 2>&1 || return 1
  "${gcloud_cmd[@]}" compute instances create "$builder_name" --zone "$zone" "${args[@]}" \
    --disk "name=$builder_name,boot=yes,auto-delete=yes,device-name=persistent-disk-0,mode=rw" >/dev/null 2>&1 || return 1
  builder_zone=$zone
}

# The regional SSD quota cannot hold two copies of the disk, so the old VM goes
# before the new one exists. Capacity is checked first, and the snapshot is kept
# until the new VM answers, so a failure here can be resumed.
move_builder() {
  local target
  target=$(first_zone_with_capacity "$builder_zone") || {
    echo "remote builder: every zone is out of capacity" >&2
    return 1
  }
  echo "remote builder: $builder_zone is full, moving to $target (about 10 minutes) ..." >&2
  "${gcloud_cmd[@]}" compute disks snapshot "$builder_name" --zone "$builder_zone" \
    --snapshot-names "$builder_snapshot" --quiet >/dev/null 2>&1 || {
      echo "remote builder: could not snapshot the disk, or another move is running" >&2
      return 1
    }
  "${gcloud_cmd[@]}" compute instances delete "$builder_name" --zone "$builder_zone" \
    --delete-disks=all --quiet >/dev/null 2>&1 || return 1
  place_builder "$target"
}

# A VM that exists nowhere with an old snapshot means a move died partway. A
# recent snapshot may belong to a move still running, so leave that one alone.
resume_builder_move() {
  local created target
  created=$("${gcloud_cmd[@]}" compute snapshots describe "$builder_snapshot" \
    --format='value(creationTimestamp)' 2>/dev/null) || return 1
  (($(date +%s) - $(date -d "$created" +%s) > 1800)) || return 1
  target=$(first_zone_with_capacity) || return 1
  echo "remote builder: resuming an interrupted move to $target ..." >&2
  place_builder "$target"
}

# Google reports a stockout in several forms; one test for all starts.
capacity_exhausted() {
  [[ $1 == *ZONE_RESOURCE_POOL_EXHAUSTED* || $1 == *POOL_CAPACITY_INSUFFICIENT* ||
    $1 == *"does not have enough resources"* ]]
}

# Switch the VM to a pricing model. Scheduling can only change while it is
# stopped: a VM still stopping (as after a Spot reclaim) is waited for, and a
# running or booting one keeps its model, which fails only if STANDARD was
# asked for and it is on Spot.
set_builder_provisioning() {
  local want=$1 state status model tries=40
  while :; do
    state=$("${gcloud_cmd[@]}" compute instances describe "$builder_name" --zone "$builder_zone" \
      --format='value(status,scheduling.provisioningModel)' 2>/dev/null) || return 1
    read -r status model <<<"$state" || true
    if [[ $status != STOPPING ]] || ((--tries <= 0)); then break; fi
    sleep 3
  done
  model=${model:-STANDARD}
  [[ $model != "$want" ]] || return 0
  if [[ $status != TERMINATED ]]; then
    [[ $want == SPOT || -z $status ]] && return 0
    echo "remote builder: $builder_name is $status on Spot; stop it first to run at the standard price" >&2
    return 1
  fi
  if [[ $want == SPOT ]]; then
    # Spot VMs cannot live-migrate; STOP keeps the disk when Google reclaims one.
    "${gcloud_cmd[@]}" compute instances set-scheduling "$builder_name" --zone "$builder_zone" \
      --provisioning-model SPOT --preemptible --instance-termination-action STOP \
      --maintenance-policy TERMINATE --no-restart-on-failure --quiet >/dev/null 2>&1
  else
    "${gcloud_cmd[@]}" compute instances set-scheduling "$builder_name" --zone "$builder_zone" \
      --provisioning-model STANDARD --no-preemptible --clear-instance-termination-action \
      --maintenance-policy MIGRATE --restart-on-failure --quiet >/dev/null 2>&1
  fi
}

# Start at the wanted price; if Spot has no capacity in the zone, retry at the
# standard price before anything moves the VM. An explicit STANDARD request
# never starts on Spot: failing to switch is then an error.
start_builder_priced() {
  if ! set_builder_provisioning "$builder_provisioning"; then
    if [[ $builder_provisioning == STANDARD ]]; then
      start_output="could not switch to standard pricing"
      return 1
    fi
    echo "remote builder: could not switch to Spot pricing; starting as it is" >&2
  fi
  start_builder_instance && return 0
  [[ $builder_provisioning == SPOT ]] && capacity_exhausted "$start_output" || return 1
  echo "remote builder: no Spot capacity in $builder_zone; starting at the standard price" >&2
  if ! set_builder_provisioning STANDARD; then
    start_output="could not switch to standard pricing"
    return 1
  fi
  start_builder_instance
}

# Start the VM in its zone, leaving gcloud's output in start_output. The
# project-wide 16-vCPU cap holds this VM (14) and the homeserver (1); another VM
# (a leftover zone-move probe, or something started by hand) can still take it,
# so a quota refusal is retried for up to BUILDER_QUOTA_WAIT seconds. The default 0 suits validate.sh, which builds
# locally instead; on-builder.sh and rebuild-remote.sh wait.
start_output=""
start_builder_instance() {
  local deadline=$(($(date +%s) + ${BUILDER_QUOTA_WAIT:-0}))
  until start_output=$("${gcloud_cmd[@]}" compute instances start "$builder_name" \
    --zone "$builder_zone" --quiet 2>&1); do
    [[ $start_output == *CPUS_ALL_REGIONS* ]] && (($(date +%s) < deadline)) || return 1
    echo "remote builder: no CPU quota free yet (another VM holds it: gcloud compute instances list); retrying in 60s" >&2
    sleep 60
  done
}

# Start the VM (a no-op if it is running) and wait until it accepts SSH. If its
# zone has no capacity, move it to one that does.
start_builder() {
  local opts ready=0 moved=0
  mapfile -t opts < <(builder_ssh_opts)
  resolve_gcloud_cmd || {
    echo "remote builder: gcloud is not available" >&2
    return 1
  }
  resolve_builder_fqdn || return 1
  echo "remote builder: starting $builder_name ..." >&2
  if find_builder_zone; then
    if ! start_builder_priced; then
      if [[ $start_output == *CPUS_ALL_REGIONS* ]]; then
        echo "remote builder: no CPU quota free (another VM holds it: gcloud compute instances list)" >&2
        return 1
      fi
      if ! capacity_exhausted "$start_output"; then
        echo "remote builder: could not start the VM (check gcloud project and login)" >&2
        return 1
      fi
      move_builder || return 1
      moved=1
    fi
  else
    if ! resume_builder_move; then
      echo "remote builder: could not find the VM (check gcloud project and login)" >&2
      return 1
    fi
    moved=1
  fi
  for _ in $(seq 1 "$builder_ssh_tries"); do
    if ssh "${opts[@]}" "$builder_user@$builder_fqdn" true 2>/dev/null; then
      ready=1
      break
    fi
    sleep 3
  done
  if [[ $ready != 1 ]]; then
    echo "remote builder: not reachable over SSH" >&2
    return 1
  fi
  if [[ $moved == 1 ]]; then
    "${gcloud_cmd[@]}" compute snapshots delete "$builder_snapshot" --quiet >/dev/null 2>&1 ||
      echo "remote builder: could not delete snapshot $builder_snapshot" >&2
  fi
  echo "remote builder: $builder_name ready" >&2
}

# Power the VM off wherever it is. The idle timer normally does this.
stop_builder() {
  resolve_gcloud_cmd || {
    echo "remote builder: gcloud is not available" >&2
    return 1
  }
  find_builder_zone || {
    echo "remote builder: could not find the VM (check gcloud project and login)" >&2
    return 1
  }
  "${gcloud_cmd[@]}" compute instances stop "$builder_name" --zone "$builder_zone" --quiet
}
