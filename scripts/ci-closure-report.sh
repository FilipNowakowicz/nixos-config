#!/usr/bin/env bash
# Runs inside the disposable builder checkout, after ci-builder-checks.sh passed.
# Prints the closure diff of every planned host against the PR's base commit,
# between markers for the workflow to post as a PR comment. The head closures
# are already in the store; a base one may have to be built, which can take ten
# minutes, so this runs outside merge-gate. A diff that cannot be made is
# reported, never an error.
set -euo pipefail

[[ ${BASE_REV:-} =~ ^[0-9a-f]{40}$ && ${REPO:-} =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || {
  echo 'Invalid BASE_REV or REPO' >&2
  exit 2
}

# The same Git snapshot the checks built, so the head closures are the same.
if ! git rev-parse --show-toplevel >/dev/null 2>&1; then
  git init -q
  git add .
fi

# The installer builds an ISO package, not a nixosConfiguration, and main-update
# builds only parts of one.
rows=$(jq -er '.include[] | .name | select(. != "installer" and . != "main-update")' \
  <<<"$PLAN_HOSTS_MATRIX") || [[ $? == 4 ]]

log_dir=$(mktemp -d "${TMPDIR:-/tmp}/ci-closure-report.XXXXXX")
trap 'rm -rf "$log_dir"' EXIT

closure_size() {
  nix path-info --closure-size "$1" | awk '{ print $2 }' | numfmt --to=iec-i --suffix=B
}

echo '----- closure report begin -----'
for host in $rows; do
  attr="nixosConfigurations.$host.config.system.build.toplevel"
  echo "### $host"
  if base_path=$(nix build --no-link --print-out-paths "github:$REPO/$BASE_REV#$attr" 2>"$log_dir/base-$host.log") &&
    head_path=$(nix build --no-link --print-out-paths ".#$attr" 2>"$log_dir/head-$host.log") &&
    changes=$(nix store diff-closures "$base_path" "$head_path" 2>&1); then
    echo "Closure size: $(closure_size "$base_path") → $(closure_size "$head_path")"
    echo
    echo '```'
    echo "${changes:-No package changes.}"
    echo '```'
  else
    echo 'No diff: building or comparing the closures failed.'
    # The head build never ran if the base one failed: no head log.
    { cat "$log_dir/base-$host.log" "$log_dir/head-$host.log" 2>/dev/null || true; } |
      tail -n 3 | sed 's/^/    /'
  fi
  echo
done
echo '----- closure report end -----'
