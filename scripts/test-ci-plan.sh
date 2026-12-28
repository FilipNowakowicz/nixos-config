#!/usr/bin/env bash
set -euo pipefail

repo_root="$(
  git rev-parse --show-toplevel 2>/dev/null || pwd
)"
cd "$repo_root"

run_plan() {
  local changed_files=$1
  local output_file
  output_file="$(mktemp)"

  GITHUB_EVENT_NAME=pull_request \
    CI_CHANGED_FILES="$changed_files" \
    GITHUB_OUTPUT="$output_file" \
    bash scripts/ci-plan.sh >/dev/null

  cat "$output_file"
  rm -f "$output_file"
}

assert_contains() {
  local haystack=$1
  local needle=$2

  if ! grep -qF "$needle" <<<"$haystack"; then
    echo "Expected planner output to contain: $needle" >&2
    exit 1
  fi
}

assert_not_contains() {
  local haystack=$1
  local needle=$2

  if grep -qF "$needle" <<<"$haystack"; then
    echo "Expected planner output to exclude: $needle" >&2
    exit 1
  fi
}

docs_output="$(run_plan $'README.md\ndocs/operations.md')"
assert_contains "$docs_output" "docs_only=true"
assert_contains "$docs_output" "run_eval=false"
assert_contains "$docs_output" "run_lint=true"
assert_contains "$docs_output" "run_light=false"
assert_contains "$docs_output" "hosts=false"
assert_contains "$docs_output" "tests=false"

desktop_output="$(run_plan $'home/profiles/desktop.nix')"
assert_contains "$desktop_output" "docs_only=false"
assert_contains "$desktop_output" "run_eval=true"
assert_contains "$desktop_output" "run_lint=true"
assert_contains "$desktop_output" "run_light=true"
assert_contains "$desktop_output" "hosts=true"
assert_contains "$desktop_output" '{"name":"main-ci"}'
assert_contains "$desktop_output" "run_packages=false"
assert_not_contains "$desktop_output" '{"name":"homeserver-gcp"}'

main_output="$(run_plan $'hosts/main/default.nix')"
assert_contains "$main_output" '{"name":"main-ci"}'

server_output="$(run_plan $'modules/nixos/profiles/observability/backends.nix')"
assert_contains "$server_output" "tests=true"
assert_contains "$server_output" '{"name":"profile-security","command":"profile-test","target":"profile-security"}'
assert_contains "$server_output" '{"name":"homeserver-gcp-smoke","command":"smoke-homeserver-gcp","target":""}'
assert_contains "$server_output" "hosts=true"
assert_contains "$server_output" '{"name":"main-ci"}'

homeserver_output="$(run_plan $'hosts/homeserver-gcp/default.nix')"
assert_contains "$homeserver_output" "tests=true"
assert_contains "$homeserver_output" '{"name":"homeserver-gcp-smoke","command":"smoke-homeserver-gcp","target":""}'
# The smoke VM imports only part of the host, so the real closure must build
# before merge: homeserver-gcp deploys automatically afterwards.
assert_contains "$homeserver_output" "hosts=true"
assert_contains "$homeserver_output" '{"name":"homeserver-gcp"}'
assert_not_contains "$homeserver_output" '{"name":"main-ci"}'
assert_not_contains "$homeserver_output" '{"name":"gcp-builder"}'

server_home_output="$(run_plan $'home/users/user/server.nix')"
assert_contains "$server_home_output" '{"name":"homeserver-gcp"}'
assert_not_contains "$server_home_output" '{"name":"main-ci"}'

builder_output="$(run_plan $'hosts/gcp-builder/default.nix')"
assert_contains "$builder_output" "hosts=true"
assert_contains "$builder_output" '{"name":"gcp-builder"}'
assert_not_contains "$builder_output" '{"name":"homeserver-gcp"}'
assert_not_contains "$builder_output" '{"name":"main-ci"}'

all_hosts_output="$(run_plan $'modules/nixos/profiles/observability/backends.nix')"
for host in main-ci installer homeserver-gcp gcp-builder; do
  assert_contains "$all_hosts_output" '{"name":"'"$host"'"}'
done

# Neovim runs for every Home Manager user, the homeserver's included.
neovim_output="$(run_plan $'home/neovim/packs/nix.nix')"
assert_contains "$neovim_output" '{"name":"main-ci"}'
assert_contains "$neovim_output" '{"name":"homeserver-gcp"}'

builder_output="$(run_plan $'hosts/gcp-builder/default.nix')"
assert_contains "$builder_output" '{"name":"gcp-builder"}'

# Markdown under agents/ is deployed (agent instructions), not documentation,
# and only main's user imports it.
agents_md_output="$(run_plan $'agents/instructions.md')"
assert_contains "$agents_md_output" "docs_only=false"
assert_contains "$agents_md_output" '{"name":"main-ci"}'
assert_not_contains "$agents_md_output" '{"name":"homeserver-gcp"}'
loop_output="$(run_plan $'agents/learning/scripts/review.sh')"
assert_contains "$loop_output" "run_light=true"
assert_contains "$loop_output" '{"name":"main-ci"}'
home_agents_output="$(run_plan $'home/agents/guards.nix')"
assert_contains "$home_agents_output" '{"name":"main-ci"}'
assert_not_contains "$home_agents_output" '{"name":"homeserver-gcp"}'

# A host runbook is documentation: no host build.
runbook_output="$(run_plan $'hosts/gcp-builder/CLAUDE.md')"
assert_contains "$runbook_output" "docs_only=true"
assert_contains "$runbook_output" "hosts=false"

installer_output="$(run_plan $'hosts/installer/default.nix')"
assert_contains "$installer_output" "hosts=true"
assert_contains "$installer_output" '{"name":"installer"}'
assert_not_contains "$installer_output" '{"name":"main-ci"}'

package_output="$(run_plan $'packages/inventory-data.nix')"
assert_contains "$package_output" "run_packages=true"
assert_contains "$package_output" "hosts=false"
assert_contains "$package_output" "tests=false"

unknown_home_output="$(run_plan $'home/files/misc/unclassified.txt')"
assert_contains "$unknown_home_output" "run_packages=true"
assert_contains "$unknown_home_output" '{"name":"main-ci"}'

unknown_module_output="$(run_plan $'modules/nixos/profiles/unknown.nix')"
assert_contains "$unknown_module_output" "run_packages=true"
assert_contains "$unknown_module_output" "tests=true"
assert_contains "$unknown_module_output" '{"name":"main-ci"}'

for path in flake/hosts.nix flake/checks.nix; do
  flake_dir_output="$(run_plan "$path")"
  assert_contains "$flake_dir_output" "tests=true"
  for host in main-ci installer homeserver-gcp gcp-builder; do
    assert_contains "$flake_dir_output" '{"name":"'"$host"'"}'
  done
done

flake_lock_output="$(run_plan $'flake.lock')"
assert_contains "$flake_lock_output" "run_packages=true"
assert_contains "$flake_lock_output" "tests=true"
# main builds a lock update itself: CI builds only what main would compile.
assert_contains "$flake_lock_output" '{"name":"main-update"}'
assert_not_contains "$flake_lock_output" '{"name":"main-ci"}'
assert_contains "$flake_lock_output" '{"name":"homeserver-gcp"}'
# A lock update pushed with fixes (as #812 was) needs both: main-ci leaves out
# packages that only main compiles.
for path in flake.nix hosts/homeserver-gcp/nginx.nix; do
  lock_and_more_output="$(run_plan $'flake.lock\n'"$path")"
  assert_contains "$lock_and_more_output" '{"name":"main-ci"}'
  assert_contains "$lock_and_more_output" '{"name":"main-update"}'
done
assert_not_contains "$(run_plan $'flake.nix')" '{"name":"main-update"}'

assert_contains "$flake_lock_output" '{"name":"quiet-shell-smoke","command":"smoke-quiet-shell","target":""}'

quiet_shell_smoke='{"name":"quiet-shell-smoke","command":"smoke-quiet-shell","target":""}'
for path in packages/quiet-shell/shell/Spotlight.qml home/desktop/default.nix home/files/hypr/hyprland.lua home/theme/module.nix tests/quiet-shell/acceptance.py modules/nixos/profiles/login-screen/default.nix modules/nixos/profiles/boot-splash.nix; do
  quiet_output="$(run_plan "$path")"
  assert_contains "$quiet_output" "tests=true"
  assert_contains "$quiet_output" "$quiet_shell_smoke"
done
assert_not_contains "$main_output" "$quiet_shell_smoke"
assert_not_contains "$(run_plan $'home/neovim/packs/nix.nix')" "$quiet_shell_smoke"

freeze_sampler_output="$(run_plan $'modules/nixos/profiles/freeze-sampler.nix')"
assert_contains "$freeze_sampler_output" '{"name":"main-ci"}'
assert_contains "$freeze_sampler_output" '{"name":"profile-freeze-sampler","command":"profile-test","target":"profile-freeze-sampler"}'

boot_assessment_output="$(run_plan $'modules/nixos/profiles/boot-assessment.nix')"
for host in main-ci homeserver-gcp gcp-builder; do
  assert_contains "$boot_assessment_output" '{"name":"'"$host"'"}'
done
for test in profile-boot-assessment profile-boot-assessment-lanzaboote; do
  assert_contains "$boot_assessment_output" '{"name":"'"$test"'","command":"profile-test","target":"'"$test"'"}'
done

auto_update_output="$(run_plan $'modules/nixos/profiles/auto-update/auto-update.sh')"
assert_contains "$auto_update_output" '{"name":"main-ci"}'
assert_contains "$auto_update_output" '{"name":"profile-auto-update","command":"profile-test","target":"profile-auto-update"}'

meta_output="$(run_plan $'.agents/scripts/check-agent-sync.sh')"
assert_contains "$meta_output" "run_lint=true"
assert_contains "$meta_output" "run_eval=false"
assert_contains "$meta_output" "run_light=false"
assert_contains "$meta_output" "run_packages=false"
assert_contains "$meta_output" "hosts=false"
assert_contains "$meta_output" "tests=false"

meta_docs_output="$(run_plan $'.claude/hooks/guard-bash.sh\nREADME.md')"
assert_contains "$meta_docs_output" "run_lint=true"
assert_contains "$meta_docs_output" "run_eval=false"
assert_contains "$meta_docs_output" "run_light=false"
assert_contains "$meta_docs_output" "hosts=false"

meta_plus_host_output="$(run_plan $'.agents/scripts/check-agent-sync.sh\nhosts/main/default.nix')"
assert_contains "$meta_plus_host_output" "run_light=true"
assert_contains "$meta_plus_host_output" '{"name":"main-ci"}'

for path in .github/actions/connect-builder/action.yml scripts/builder-free-space.sh scripts/ci-builder-checks.sh scripts/ci-closure-report.sh scripts/ci-merge-gate.sh scripts/test-ci-builder.sh scripts/lib/builder.sh scripts/on-builder.sh; do
  builder_output="$(run_plan "$path")"
  assert_contains "$builder_output" "run_packages=true"
  assert_contains "$builder_output" "hosts=true"
  assert_contains "$builder_output" "tests=true"
done

echo "ci-plan tests passed"
