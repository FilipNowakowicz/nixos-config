#!/usr/bin/env bash
# Runs inside the disposable builder checkout. No cloud credentials are needed.
set -euo pipefail

# The transfer intentionally omits .git and untracked files. Give Git-dependent
# light checks an index over exactly this snapshot, without copying credentials.
if ! git rev-parse --show-toplevel >/dev/null 2>&1; then
  git init -q
  git add .
fi

printf 'Executing PR checks on remote host: %s\n' "$(uname -n)"

for selector in PLAN_LIGHT PLAN_PACKAGES PLAN_HOSTS PLAN_TESTS; do
  case ${!selector:-false} in
  true | false) ;;
  *)
    echo "Invalid selector: $selector" >&2
    exit 2
    ;;
  esac
done

parallel=${CI_BUILDER_JOBS:-4}
[[ $parallel =~ ^[1-9][0-9]*$ && $parallel -le 16 ]] || {
  echo 'Invalid CI_BUILDER_JOBS' >&2
  exit 2
}
log_dir=$(mktemp -d "${TMPDIR:-/tmp}/ci-builder-logs.XXXXXX")
trap 'rm -rf "$log_dir"' EXIT
names=()
commands=()
targets=()
add_check() {
  names+=("$1")
  commands+=("$2")
  targets+=("${3:-}")
}

[[ ${PLAN_LIGHT:-false} != true ]] || add_check light light
[[ ${PLAN_PACKAGES:-false} != true ]] || add_check packages package all
if [[ ${PLAN_HOSTS:-false} == true ]]; then
  # Command substitutions propagate jq's status; process substitution would not.
  rows=$(jq -er '.include[] | .name' <<<"$PLAN_HOSTS_MATRIX")
  while IFS= read -r host; do
    case $host in
    main-ci | main-update | installer | homeserver-gcp | gcp-builder)
      add_check "host-$host" host "$host"
      ;;
    *)
      echo "Unexpected CI host: $host" >&2
      exit 2
      ;;
    esac
  done <<<"$rows"
fi
if [[ ${PLAN_TESTS:-false} == true ]]; then
  rows=$(jq -er '.include[] | [.name, .command, .target] | @tsv' <<<"$PLAN_TESTS_MATRIX")
  while IFS=$'\t' read -r name command target; do
    case "$name:$command:$target" in
    profile-security:profile-test:profile-security | profile-observability:profile-test:profile-observability | profile-hardening:profile-test:profile-hardening | profile-runtime-timezone:profile-test:profile-runtime-timezone | profile-freeze-sampler:profile-test:profile-freeze-sampler | profile-boot-assessment:profile-test:profile-boot-assessment | profile-boot-assessment-lanzaboote:profile-test:profile-boot-assessment-lanzaboote | profile-auto-update:profile-test:profile-auto-update | homeserver-gcp-smoke:smoke-homeserver-gcp: | quiet-shell-smoke:smoke-quiet-shell:)
      add_check "$name" "$command" "$target"
      ;;
    *)
      echo "Unexpected CI test: $name/$command/$target" >&2
      exit 2
      ;;
    esac
  done <<<"$rows"
fi

# Rough seconds a check takes when it has to run (2026-12). The first two are for
# a nixpkgs update; they take far less otherwise. Only the order matters: a slow
# check started last would run on alone.
expected_seconds() {
  case $1 in
  host-main-ci | host-main-update) echo 480 ;;
  light) echo 410 ;;
  quiet-shell-smoke) echo 320 ;;
  profile-boot-assessment) echo 240 ;;
  homeserver-gcp-smoke | profile-auto-update | packages) echo 175 ;;
  profile-boot-assessment-lanzaboote) echo 125 ;;
  profile-observability) echo 100 ;;
  profile-freeze-sampler | host-installer) echo 70 ;;
  *) echo 30 ;;
  esac
}
order=()
if [[ ${#names[@]} -gt 0 ]]; then
  mapfile -t order < <(for index in "${!names[@]}"; do
    printf '%s %s\n' "$(expected_seconds "${names[index]}")" "$index"
  done | sort -k1,1nr -k2,2n | cut -d' ' -f2)
fi

# Results are built with --no-link, so the builder's next garbage collection
# (nix.settings.min-free, several times on a busy day) drops them, and the next
# pull request repeats every VM test and image although nothing in them changed.
# Keep the results themselves as GC roots: about 1 MB a test, and 1.5 GB for the
# installer image, far less than what they are built from. Host systems are large
# and mostly downloaded, so those are left out.
results=${CI_BUILDER_RESULTS:-${XDG_STATE_HOME:-$HOME/.local/state}/ci-results}
keep_results() {
  local path
  mkdir -p "$results"
  while IFS= read -r path; do
    [[ $path == /nix/store/* ]] || continue
    nix-store --realise "$path" --add-root "$results/${path##*/}" >/dev/null
  done <"$1"
}

# The deploy build has already made room when it runs this.
if [[ ${#names[@]} -gt 0 && ${BUILDER_SPACE_CHECKED:-0} != 1 ]]; then
  bash scripts/builder-free-space.sh
fi

declare -A running=()
failed=0
# Wait for whichever check finishes first, so its slot is reused at once.
wait_any() {
  local pid='' index rc=0
  wait -n -p pid "${!running[@]}" || rc=$?
  index=${running[$pid]}
  unset "running[$pid]"
  if [[ $rc == 0 ]]; then
    echo "PASS ${names[index]} ($(cat "$log_dir/$index.seconds")s)"
    # Only a cache: failing to keep a result does not fail the check.
    [[ ${names[index]} == host-* ]] || keep_results "$log_dir/$index.paths" ||
      echo "could not keep the results of ${names[index]}" >&2
  else
    echo "FAIL ${names[index]} (exit $rc)"
    echo "::group::${names[index]} failure log"
    cat "$log_dir/$index.log" "$log_dir/$index.paths"
    echo '::endgroup::'
    failed=1
  fi
}

for index in "${order[@]}"; do
  if ((${#running[@]} >= parallel)); then
    wait_any
  fi
  echo "START ${names[index]}: bash scripts/validate.sh ${commands[index]} ${targets[index]}"
  (
    trap - EXIT
    started=$SECONDS
    rc=0
    # Capture the command itself, not tee/cat's status. Every child is joined.
    # With PRINT_PATHS, stdout has the store paths of what was built.
    ON_BUILDER=1 PRINT_PATHS=1 bash scripts/validate.sh "${commands[index]}" "${targets[index]}" \
      >"$log_dir/$index.paths" 2>"$log_dir/$index.log" || rc=$?
    echo "$((SECONDS - started))" >"$log_dir/$index.seconds"
    exit "$rc"
  ) &
  running[$!]=$index
done
while ((${#running[@]} > 0)); do
  wait_any
done
# Results that no run has used for two weeks may go.
[[ ! -d $results ]] || find "$results" -type l -mtime +14 -delete
printf 'Builder finished %d planned checks; failed=%d\n' "${#names[@]}" "$failed"
exit "$failed"
