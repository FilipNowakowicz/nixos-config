#!/usr/bin/env bash
# Static wiring plus a stubbed no-op: never contacts a host or activates anything.
set -euo pipefail
repo_root=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
cd "$repo_root"
workflow=.github/workflows/deploy-homeserver.yml
grep -qF 'branches: [main]' "$workflow"
grep -qF 'workflow_dispatch:' "$workflow"
# A newer push may cancel a build, never an activation.
grep -A1 -F 'group: deploy-homeserver-gcp-build' "$workflow" | grep -qF 'cancel-in-progress: true'
grep -A1 -F 'group: deploy-homeserver-gcp-activate' "$workflow" | grep -qF 'cancel-in-progress: false'
[[ $(grep -c 'cancel-in-progress: true' "$workflow") == 1 ]]
[[ $(grep -c 'runs-on: ubuntu-latest' "$workflow") == 4 ]]
if grep -q 'self-hosted\|validation_scope\|continue-on-error' "$workflow"; then
  echo "Unsafe deployment runner or bypass found" >&2
  exit 1
fi
[[ $(grep -c "require('./scripts/check-deploy-merge-gate.cjs')" "$workflow") == 3 ]]
grep -qF 'needs: builder' "$workflow"
# A superseded commit skips rather than fails, so activation must stay gated on
# the last check's `current` output, and the deploy job on the builder's.
grep -qF "if: needs.gate.outputs.current == 'true'" "$workflow"
grep -qF "if: needs.builder.outputs.current == 'true'" "$workflow"
grep -A1 -F -- '- name: Deploy changed closure and verify health' "$workflow" |
  grep -qF "if: steps.gate.outputs.current == 'true'"
grep -qF 'tags: tag:ci' "$workflow"
grep -qF 'scripts/on-builder.sh' "$workflow"
grep -qF -- '--max-jobs 0 --builders' scripts/deploy-homeserver.sh
grep -qF '.remoteBuild = false' scripts/deploy-homeserver-build.sh
grep -qF '.profiles.system.drvPath =' scripts/deploy-homeserver-build.sh
grep -q 'nix-store -qR .*derivation' scripts/deploy-homeserver-build.sh
grep -qF 'path = builtins.appendContext profile.path' scripts/deploy-homeserver.sh
# The build's parallel parts must all be joined before a bundle is made.
[[ $(grep -c '^start ' scripts/deploy-homeserver-build.sh) == 4 ]]
grep -qxF 'for name in flake-eval checks host node; do' scripts/deploy-homeserver-build.sh
# The last merge-gate check comes after the slow import, right before activation.
grep -A7 -F -- '- name: Require PR merge-gate and current main again before activation' "$workflow" |
  grep -qF -- '- name: Deploy changed closure and verify health'
grep -A1 -F -- '- name: Fetch public paths and import the prebuilt closure' "$workflow" |
  grep -qF "if: steps.compare.outputs.changed == 'true'"
node scripts/test-deploy-merge-gate.cjs

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/bundle"
export TEST_SYSTEM=/nix/store/00000000000000000000000000000000-system
export TEST_SSH_CALLS="$tmp/ssh-calls"
printf '#!%s\n' "$(command -v bash)" >"$tmp/bin/ssh"
cat >>"$tmp/bin/ssh" <<'STUB'
set -euo pipefail
[[ ${*: -1} == 'readlink -f /run/current-system' ]]
echo readlink >> "$TEST_SSH_CALLS"
echo "$TEST_SYSTEM"
STUB
chmod +x "$tmp/bin/ssh"
jq -n --arg system "$TEST_SYSTEM" '{system: $system,
  client: "/nix/store/00000000000000000000000000000000-must-not-run", deploy: {nodes: {"homeserver-gcp": {
    hostname: "test.invalid", sshUser: "user", remoteBuild: false, magicRollback: true, autoRollback: true
  }}}}' >"$tmp/bundle/bundle.json"
PATH="$tmp/bin:$PATH" bash scripts/deploy-homeserver.sh "$tmp/bundle" >"$tmp/result"
grep -q 'no activation required' "$tmp/result"
[[ $(wc -l <"$TEST_SSH_CALLS") == 1 ]]
[[ ! -f $tmp/bundle/flake.nix ]]
# --compare reports a difference and activates nothing.
[[ $(PATH="$tmp/bin:$PATH" bash scripts/deploy-homeserver.sh --compare "$tmp/bundle") == changed=false ]]
other=/nix/store/11111111111111111111111111111111-system
[[ $(PATH="$tmp/bin:$PATH" TEST_SYSTEM=$other bash scripts/deploy-homeserver.sh --compare "$tmp/bundle") == changed=true ]]
if PATH="$tmp/bin:$PATH" TEST_SYSTEM='' bash scripts/deploy-homeserver.sh --compare "$tmp/bundle"; then
  echo '--compare accepted an unreadable system path' >&2
  exit 1
fi
[[ ! -f $tmp/bundle/flake.nix ]]
# Any failing part of the parallel build stops it before a bundle exists.
mkdir -p "$tmp/build/scripts" "$tmp/build-bin" "$tmp/build-home"
cp scripts/deploy-homeserver-build.sh "$tmp/build/scripts/"
echo 'echo "made room"' >"$tmp/build/scripts/builder-free-space.sh"
# shellcheck disable=SC2016 # the stub expands these
printf 'echo "ran validate $*"; [[ $FAIL_PART != "$1" ]]\n' >"$tmp/build/scripts/validate.sh"
# shellcheck disable=SC2016 # the stub expands these
printf 'echo "ran checks"; [[ $FAIL_PART != checks ]]\n' >"$tmp/build/scripts/ci-builder-checks.sh"
printf '#!%s\n' "$(command -v bash)" | tee "$tmp/build-bin/git" "$tmp/build-bin/nix-store" >"$tmp/build-bin/nix"
cat >>"$tmp/build-bin/nix" <<'STUB'
[[ $FAIL_PART != node ]] || exit 1
[[ $1 != eval ]] || echo '{"derivation": "/nix/store/a.drv", "clientDrv": "/nix/store/b.drv"}'
STUB
chmod +x "$tmp"/build-bin/*
for part in flake-eval checks host node; do
  if (cd "$tmp/build" && HOME="$tmp/build-home" PATH="$tmp/build-bin:$PATH" ON_BUILDER=1 FAIL_PART=$part \
    bash scripts/deploy-homeserver-build.sh) >"$tmp/build-result" 2>&1; then
    echo "The build went on after $part failed" >&2
    exit 1
  fi
  [[ $(head -n 1 "$tmp/build-result") == 'made room' ]]
  grep -qF "FAIL $part (exit 1)" "$tmp/build-result"
  [[ $(grep -c '^PASS ' "$tmp/build-result") == 3 ]]
  [[ ! -e $tmp/build-home/deploy-bundles ]]
done
# ss prints link-scoped listeners as addr%interface. tailscaled's random ports use
# that form, while a real extra listener must still be reported as drift.
mkdir "$tmp/drift-bin"
jq -n '{hosts: [{name: "drift-test", deployable: true, deployUser: "user", drift: {
  tailnetFQDN: "drift.invalid", strictTCPPortSet: true, tcpPorts: [22], expectedExtraTCPPorts: []
}}]}' >"$tmp/inventory.json"
printf '#!%s\n' "$(command -v bash)" >"$tmp/drift-bin/sleep"
printf '#!%s\n' "$(command -v bash)" >"$tmp/drift-bin/ssh"
cat >>"$tmp/drift-bin/ssh" <<'STUB'
section() { printf '__HOST_DRIFT_SECTION__ %s %s\n' "$1" "$(base64 -w0 <<<"$2")"; }
section tailscale '{"Self":{"DNSName":"drift.invalid.","Tags":[],"TailscaleIPs":["100.64.0.1","fd7a::1"]}}'
section ports "$TEST_LISTENERS"
section units ''
STUB
chmod +x "$tmp/drift-bin/sleep" "$tmp/drift-bin/ssh"
zoned='LISTEN 0 4096 0.0.0.0:22 0.0.0.0:*
LISTEN 0 4096 100.64.0.1%tailscale0:65282 0.0.0.0:*
LISTEN 0 4096 [fd7a::1]%tailscale0:56257 [::]:*'
drift() {
  PATH="$tmp/drift-bin:$PATH" TEST_LISTENERS="$1" HOST_DRIFT_INVENTORY_JSON="$tmp/inventory.json" \
    bash scripts/check-host-drift.sh drift-test >"$tmp/drift-result" 2>&1
}
drift "$zoned" || {
  cat "$tmp/drift-result" >&2
  exit 1
}
if drift "$zoned
LISTEN 0 4096 0.0.0.0:9999 0.0.0.0:*"; then
  echo 'Drift check missed a public listener' >&2
  exit 1
fi
grep -qF 'listening TCP ports: 9999;' "$tmp/drift-result"
echo 'Deployment workflow and unchanged-closure contracts passed'
