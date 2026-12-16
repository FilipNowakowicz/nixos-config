#!/usr/bin/env bash
set -euo pipefail

# rotate-secret.sh — the newline-safe envelope around sops secret rotation.
#
# This bottles the two traps that have bitten this repo before (see the rotation
# ritual in docs/security.md):
#   1. `sops --set` fed via `$(cat key)` strips the value's trailing newline, so
#      OpenSSH later rejects the key. We set values byte-for-byte via `jq -Rs`.
#   2. treefmt reformats secrets.yaml, turning the lint gate red. We run
#      `nix fmt` on the touched file as part of the rotation.
# Every mutating command re-verifies the stored value round-trips exactly
# (`sops -d --output-type json | jq -j`) before returning.
#
# It deliberately does NOT generate provider-issued secrets (Tailscale auth
# keys, Backblaze B2 keys, GitHub PATs, webhook URLs) or auto-deploy. Those
# steps are inherently manual and are documented in docs/security.md.

repo_root="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
cd "$repo_root"

# Plaintext values, hashes and generated private keys are staged here. One EXIT
# trap removes it however the script ends, including on a failed sops call.
scratch=$(mktemp -d)
# A paired rotation registers its backups here until both files are written,
# so an interrupt between the two writes restores them too.
restore_pending=()
on_exit() {
  local i failed=0
  for ((i = 0; i + 1 < ${#restore_pending[@]}; i += 2)); do
    if ! cp "${restore_pending[i]}" "${restore_pending[i + 1]}"; then
      echo "could not restore ${restore_pending[i + 1]}; its encrypted backup is ${restore_pending[i]}" >&2
      failed=1
    fi
  done
  ((${#restore_pending[@]} == 0)) || echo "rotation interrupted; restored the original files" >&2
  if ((failed)); then
    # Keep the backups; drop only the plaintext staged beside them.
    find "$scratch" -type f ! -name 'bak.*' -delete
  else
    rm -rf "$scratch"
  fi
}
trap on_exit EXIT
trap 'exit 130' INT TERM HUP

usage() {
  cat <<'EOF'
Usage:
  bash scripts/rotate-secret.sh set      <file> <key>            # value from stdin (byte-exact, newline preserved)
  bash scripts/rotate-secret.sh random   <file> <key> [len]      # generate a random alnum secret (default 48)
  bash scripts/rotate-secret.sh password <file> <key> [method]   # prompt + mkpasswd hash (default yescrypt)
  bash scripts/rotate-secret.sh sshkey   <file> <key> [comment]  # generate an ed25519 key, print the public half
  bash scripts/rotate-secret.sh observability                    # rotate the telemetry ingest password across main+homeserver
  bash scripts/rotate-secret.sh triage-query                     # rotate fleet triage's read-only query password across main+homeserver
  bash scripts/rotate-secret.sh ntfy-token <main|builder|homeserver>    # rotate one self-hosted ntfy token in every file holding it
  bash scripts/rotate-secret.sh ntfy-fallback                    # move the public ntfy.sh fallback to a new random topic

Examples:
  printf '%s' "$NEW_URL" | bash scripts/rotate-secret.sh set hosts/homeserver-gcp/secrets/secrets.yaml heartbeat_ping_url
  bash scripts/rotate-secret.sh random   hosts/homeserver-gcp/secrets/secrets.yaml grafana_secret_key
  bash scripts/rotate-secret.sh password hosts/main/secrets/secrets.yaml user_password
  bash scripts/rotate-secret.sh sshkey   hosts/main/secrets/secrets.yaml initrd_ssh_host_ed25519_key

CAUTION — these are NOT a blind swap (see docs/security.md):
  restic_password      rotate against the repo with `restic key add/remove`, or you lose old snapshots.
  grafana_secret_key   re-encrypts Grafana datasource secrets; rotate via Grafana, not just here.
  host SSH/age keys     require `sops updatekeys` + .sops.yaml changes; out of scope for this helper.
EOF
}

die() {
  echo "rotate-secret: $*" >&2
  exit 1
}

require_tools() {
  local t
  for t in "$@"; do
    command -v "$t" >/dev/null 2>&1 || die "missing '$t' on PATH (run inside 'nix develop')"
  done
}

# Set a top-level string key in a sops file to the exact bytes of $src.
# jq -Rs encodes the whole file verbatim (trailing newline included) as a JSON
# string, so no `$(cat)`-style newline stripping can occur.
sops_set_from_file() {
  local file=$1 key=$2 src=$3
  # The value goes through stdin, never argv, so it is not in process listings.
  jq -Rs . <"$src" | sops set --value-stdin "$file" "[\"$key\"]"
}

# Decrypt the stored value to $dst as raw bytes. JSON output + `jq -j` reproduce
# the string exactly with no display newline, so a cmp against the source is
# authoritative.
sops_get_to_file() {
  local file=$1 key=$2 dst=$3
  sops -d --output-type json "$file" | jq -j --arg k "$key" '.[$k]' >"$dst"
}

# Mutate one key: set from $src, format, verify byte-exact round-trip.
rotate_one() {
  local file=$1 key=$2 src=$3
  [[ -f $file ]] || die "no such secrets file: $file"
  sops_set_from_file "$file" "$key" "$src"
  nix fmt "$file" >/dev/null 2>&1 || die "nix fmt failed on $file"
  local got
  got=$(mktemp -p "$scratch")
  sops_get_to_file "$file" "$key" "$got"
  if ! cmp -s "$src" "$got"; then
    rm -f "$got"
    die "round-trip verify FAILED for [$key] in $file (stored value != intended bytes)"
  fi
  rm -f "$got"
  echo "✓ $file [$key] rotated and verified"
}

cmd_set() {
  local file=${1:-} key=${2:-}
  [[ -n $file && -n $key ]] || die "usage: set <file> <key>  (value on stdin)"
  require_tools sops jq nix
  local src
  src=$(mktemp -p "$scratch")
  cat >"$src" # raw stdin, byte-exact (trailing newline preserved if present)
  [[ -s $src ]] || die "empty value on stdin; aborting"
  rotate_one "$file" "$key" "$src"
  rm -f "$src"
  next_steps "$file"
}

cmd_random() {
  local file=${1:-} key=${2:-} len=${3:-48}
  [[ -n $file && -n $key ]] || die "usage: random <file> <key> [len]"
  require_tools sops jq nix base64
  local src
  src=$(mktemp -p "$scratch")
  # alnum-only so the value is safe in env files / URLs; no trailing newline.
  # Read /dev/urandom in finite chunks: `tr </dev/urandom | head -c` kills tr
  # with SIGPIPE, which pipefail turns into a silent exit 141 before anything
  # is written.
  local value=
  while ((${#value} < len)); do
    value+=$(head -c 256 /dev/urandom | LC_ALL=C tr -dc 'A-Za-z0-9')
  done
  printf '%s' "${value:0:len}" >"$src"
  printf '\n  generated %s-char random secret\n' "$len" >&2
  rotate_one "$file" "$key" "$src"
  rm -f "$src"
  next_steps "$file"
}

cmd_password() {
  local file=${1:-} key=${2:-} method=${3:-yescrypt}
  [[ -n $file && -n $key ]] || die "usage: password <file> <key> [method]"
  require_tools sops jq nix mkpasswd
  local pw pw2 hash src
  read -rsp "New password: " pw && echo
  read -rsp "Confirm: " pw2 && echo
  [[ -n $pw ]] || die "empty password; aborting"
  [[ $pw == "$pw2" ]] || die "passwords do not match"
  hash=$(printf '%s' "$pw" | mkpasswd -m "$method" --stdin)
  src=$(mktemp -p "$scratch")
  printf '%s' "$hash" >"$src" # hash only, no trailing newline
  rotate_one "$file" "$key" "$src"
  rm -f "$src"
  next_steps "$file"
}

cmd_sshkey() {
  local file=${1:-} key=${2:-} comment=${3:-rotated-$(date +%Y%m%d)}
  [[ -n $file && -n $key ]] || die "usage: sshkey <file> <key> [comment]"
  require_tools sops jq nix ssh-keygen
  local dir
  dir=$(mktemp -d -p "$scratch")
  ssh-keygen -t ed25519 -N "" -C "$comment" -f "$dir/key" >/dev/null
  # The private key file keeps OpenSSH's trailing newline, which we preserve.
  rotate_one "$file" "$key" "$dir/key"
  echo
  echo "Public half (wire this into the consuming nix config / authorized_keys):"
  cat "$dir/key.pub"
  rm -rf "$dir"
  next_steps "$file"
}

# A basic-auth credential split across hosts: the client's file holds the raw
# password, homeserver-gcp's holds its htpasswd line. Rotating one side without
# the other silently breaks the client, so both change at once.
split_credential() { # $1=user $2=client file:key $3=htpasswd file:key
  require_tools sops jq nix mkpasswd
  local user=$1 client=$2 server=$3 f
  for f in "${client%%:*}" "${server%%:*}"; do [[ -f $f ]] || die "missing $f"; done

  # Finite chunks of /dev/urandom: `tr </dev/urandom | head` dies of SIGPIPE,
  # which pipefail turns into a silent exit 141 (see cmd_random).
  local pw='' hash check src_pw src_ht
  while ((${#pw} < 48)); do
    pw+=$(head -c 256 /dev/urandom | LC_ALL=C tr -dc 'A-Za-z0-9')
  done
  pw=${pw:0:48}

  # The hash on its own, checked before anything is written: a failed
  # mkpasswd must not leave "user:" (no password) in the htpasswd file.
  hash=$(printf '%s' "$pw" | mkpasswd -m bcrypt -R 10 --stdin) || die "mkpasswd failed"
  [[ $hash =~ ^\$2[aby]\$10\$[./A-Za-z0-9]{53}$ ]] || die "mkpasswd returned no bcrypt hash"
  check=$(printf '%s' "$pw" | mkpasswd -m bcrypt -R 10 -S "${hash:7:22}" --stdin) || die "mkpasswd failed"
  [[ $check == "$hash" ]] || die "the bcrypt hash does not verify against the password"

  src_pw=$(mktemp -p "$scratch")
  printf '%s' "$pw" >"$src_pw"
  src_ht=$(mktemp -p "$scratch")
  printf '%s:%s\n' "$user" "$hash" >"$src_ht"
  unset pw check

  # Both files change or neither: the originals come back if either fails.
  local bak_client bak_server
  bak_client=$(mktemp -p "$scratch" bak.XXXXXX)
  bak_server=$(mktemp -p "$scratch" bak.XXXXXX)
  cp "${client%%:*}" "$bak_client"
  cp "${server%%:*}" "$bak_server"
  restore_pending=("$bak_client" "${client%%:*}" "$bak_server" "${server%%:*}")
  if ! (
    rotate_one "${client%%:*}" "${client#*:}" "$src_pw"
    rotate_one "${server%%:*}" "${server#*:}" "$src_ht"
  ); then
    cp "$bak_client" "${client%%:*}"
    cp "$bak_server" "${server%%:*}"
    restore_pending=()
    die "rotation failed; both files restored"
  fi
  restore_pending=()
  rm -f "$src_pw" "$src_ht"
}

# The telemetry ingest credential: main pushes logs and metrics with it.
cmd_observability() {
  split_credential telemetry hosts/main/secrets/secrets.yaml:observability_ingest_password \
    hosts/homeserver-gcp/secrets/secrets.yaml:observability_ingest_htpasswd
  echo
  echo "Both files updated with a new 'telemetry' ingest credential. Next:"
  echo "  - homeserver-gcp: commit + push (auto-deploys via .github/workflows/deploy-homeserver.yml)"
  echo "  - main:           rebuild"
  echo "  Deploy homeserver-gcp BEFORE main so the new htpasswd is live when the client switches."
}

# Fleet triage's read-only query credential (#742). The password is a user
# secret (only the user's age key, which lives on main, opens it); the
# htpasswd line guards homeserver-gcp's /obs/query/ paths.
cmd_triage_query() {
  split_credential triage home/users/user/secrets/agent-learning.yaml:triage_query_password \
    hosts/homeserver-gcp/secrets/secrets.yaml:observability_query_htpasswd
  echo
  echo "Both files updated with a new 'triage' query credential. Next: commit, let"
  echo "homeserver-gcp deploy, then switch main's Home Manager config."
}

# Self-hosted ntfy tokens (#630). homeserver-gcp provisions every token, and
# each client holds its own copy; rotating one copy alone locks that client out.
ntfy_token_files() {
  case $1 in
  main) echo "hosts/homeserver-gcp/secrets/secrets.yaml:ntfy_token_main home/users/user/secrets/ntfy.yaml:token hosts/main/secrets/secrets.yaml:ntfy_token" ;;
  builder) echo "hosts/homeserver-gcp/secrets/secrets.yaml:ntfy_token_builder home/users/user/secrets/ntfy.yaml:builder_token" ;;
  homeserver) echo "hosts/homeserver-gcp/secrets/secrets.yaml:ntfy_token_homeserver" ;;
  *) die "unknown ntfy token '$1' (main, builder or homeserver)" ;;
  esac
}

# Write the bytes of $1 to every file:key pair after it.
rotate_copies() {
  local src=$1 pair
  shift
  for pair in "$@"; do
    rotate_one "${pair%%:*}" "${pair#*:}" "$src"
  done
}

# ntfy tokens are tk_ plus 29 characters from [-_A-Za-z0-9].
cmd_ntfy_token() {
  local name=${1:-}
  [[ -n $name ]] || die "usage: ntfy-token <main|builder|homeserver>"
  require_tools sops jq nix
  local files src value=
  files=$(ntfy_token_files "$name")
  while ((${#value} < 29)); do
    value+=$(head -c 256 /dev/urandom | LC_ALL=C tr -dc 'a-z0-9')
  done
  src=$(mktemp -p "$scratch")
  printf 'tk_%s' "${value:0:29}" >"$src"
  # shellcheck disable=SC2086 # word-split the file:key list
  rotate_copies "$src" $files
  rm -f "$src"
  echo
  echo "Next: commit, let homeserver-gcp deploy, then rebuild the clients holding the token."
  [[ $name != builder ]] || echo "  The builder's copies are seeded by hand and by on-worker; see hosts/gcp-builder/CLAUDE.md."
}

# The public fallback topic is unauthenticated, so its name is the secret.
cmd_ntfy_fallback() {
  require_tools sops jq nix
  local src value=
  while ((${#value} < 32)); do
    value+=$(head -c 256 /dev/urandom | LC_ALL=C tr -dc 'A-Za-z0-9')
  done
  src=$(mktemp -p "$scratch")
  printf 'https://ntfy.sh/%s' "${value:0:32}" >"$src"
  rotate_copies "$src" home/users/user/secrets/ntfy.yaml:topic_url hosts/homeserver-gcp/secrets/secrets.yaml:ntfy_fallback_url
  rm -f "$src"
  echo
  echo "Next, without printing the value:"
  echo "  - GitHub: sops -d --extract '[\"topic_url\"]' home/users/user/secrets/ntfy.yaml | gh secret set NTFY_TOPIC_URL"
  echo "  - healthchecks.io: point the heartbeat check's ntfy integration at the new topic"
  echo "  - commit, let homeserver-gcp deploy, then rebuild main"
}

next_steps() {
  local file=$1
  echo
  echo "Next: review 'git diff -- $file', commit, then deploy the owning host:"
  case $file in
  hosts/homeserver-gcp/*) echo "  homeserver-gcp auto-deploys on push to main (path-filtered)." ;;
  hosts/main/*) echo "  main: rebuild" ;;
  home/*) echo "  user scope: home-manager switch / rebuild as appropriate." ;;
  esac
}

main() {
  local sub=${1:-}
  shift || true
  case $sub in
  set) cmd_set "$@" ;;
  random) cmd_random "$@" ;;
  password) cmd_password "$@" ;;
  sshkey) cmd_sshkey "$@" ;;
  observability) cmd_observability "$@" ;;
  triage-query) cmd_triage_query "$@" ;;
  ntfy-token) cmd_ntfy_token "$@" ;;
  ntfy-fallback) cmd_ntfy_fallback "$@" ;;
  -h | --help | "") usage ;;
  *) die "unknown command '$sub' (try --help)" ;;
  esac
}

main "$@"
