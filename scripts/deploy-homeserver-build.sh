#!/usr/bin/env bash
# Runs only inside on-builder.sh's snapshot. Emit a complete prebuilt bundle.
set -euo pipefail
[[ ${ON_BUILDER:-0} == 1 ]]
git init -q
git add .
bash scripts/builder-free-space.sh

# Evaluation, the checks and the build do not depend on each other, so they run
# side by side. Every one must pass: each is joined, and a failure prints its log.
logs=$(mktemp -d)
trap 'rm -rf "$logs"' EXIT
declare -A running=()
start() {
  local name=$1
  shift
  echo "START $name"
  (
    trap - EXIT
    "$@"
  ) >"$logs/$name.out" 2>"$logs/$name.err" &
  running[$name]=$!
}
flake_eval() { bash scripts/validate.sh flake-eval; }
checks() {
  BUILDER_SPACE_CHECKED=1 PLAN_LIGHT=true PLAN_TESTS=true \
    PLAN_TESTS_MATRIX='{"include":[{"name":"homeserver-gcp-smoke","command":"smoke-homeserver-gcp","target":""}]}' \
    bash scripts/ci-builder-checks.sh
}
host() { bash scripts/validate.sh host homeserver-gcp; }
# One evaluation for everything the bundle needs, then build it. Store paths
# become plain strings in the JSON.
node() {
  # Nix, not the shell, interpolates the ${...} below.
  # shellcheck disable=SC2016
  nix eval --json --impure --expr '
    let
      f = builtins.getFlake (toString ./.);
      node = f.deploy.nodes.homeserver-gcp;
      inherit (node.profiles.system) path;
      client = f.inputs.deploy-rs.packages.x86_64-linux.deploy-rs;
    in
    {
      inherit node;
      activation = path.outPath;
      derivation = path.drvPath;
      system = f.nixosConfigurations.homeserver-gcp.config.system.build.toplevel.outPath;
      client = client.outPath;
      clientDrv = client.drvPath;
    }' >"$logs/node.json"
  nix build --no-link "$(jq -er .derivation "$logs/node.json")^out" "$(jq -er .clientDrv "$logs/node.json")^out"
}
start flake-eval flake_eval
start checks checks
start host host
start node node
failed=0
for name in flake-eval checks host node; do
  rc=0
  wait "${running[$name]}" || rc=$?
  if [[ $rc == 0 ]]; then
    echo "PASS $name (${SECONDS}s since start)"
  else
    echo "FAIL $name (exit $rc)"
    cat "$logs/$name.out" "$logs/$name.err"
    failed=1
  fi
done
[[ $failed == 0 ]] || exit 1

activation=$(jq -er .activation "$logs/node.json")
derivation=$(jq -er .derivation "$logs/node.json")
client=$(jq -er .client "$logs/node.json")
# deploy-rs always runs `nix build <drvPath>^out`, so the runner needs the
# derivation, but its output is already valid there.
jq '{system, client, deploy: {nodes: {"homeserver-gcp":
    (.activation as $activation | .derivation as $derivation | .node
      | .remoteBuild = false | .profiles.system.path = $activation | .profiles.system.drvPath = $derivation)}}}' \
  "$logs/node.json" >bundle.json
# A GC root outlives this disposable checkout until the runner fetches the export.
# No credentials are copied to the builder. Stale bundles expire after one day.
mkdir -p "$HOME/deploy-bundles"
find "$HOME/deploy-bundles" -mindepth 1 -maxdepth 1 -type d -mmin +1440 -exec rm -rf {} +
bundle=$(mktemp -d "$HOME/deploy-bundles/bundle.XXXXXXXX")
nix-store --add-root "$bundle/activation" --indirect -r "$activation" >/dev/null
nix-store --add-root "$bundle/client" --indirect -r "$client" >/dev/null
cp bundle.json "$bundle/bundle.json"
# Most of the closure (5 of 5.2 GB) is unchanged nixpkgs output. Paths signed by
# cache.nixos.org are only listed, and the runner downloads them from there;
# the export carries the rest. Each path is in exactly one of the two.
nix-store -qR "$activation" "$derivation" "$client" | sort -u >"$logs/paths"
nix path-info --json --json-format 1 --stdin <"$logs/paths" |
  jq -r 'to_entries[] | [(if any(.value.signatures[]?; startswith("cache.nixos.org-1:")) then "upstream" else "export" end), .key] | @tsv' >"$logs/split"
awk -F'\t' '$1 == "upstream" { print $2 }' "$logs/split" >"$bundle/upstream-paths"
awk -F'\t' '$1 == "export" { print $2 }' "$logs/split" >"$logs/export"
[[ $(sort "$bundle/upstream-paths" "$logs/export") == "$(<"$logs/paths")" ]] || {
  echo 'The bundle does not cover the whole closure.' >&2
  exit 1
}
mapfile -t paths <"$logs/export"
nix-store --export "${paths[@]}" | zstd -T0 -3 >"$bundle/closure.nar.zst"
# Only this final line on stdout is consumed by the caller.
printf 'DEPLOY_BUNDLE=%s\n' "$bundle"
