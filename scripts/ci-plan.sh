#!/usr/bin/env bash
set -euo pipefail

repo_root="$(
  git rev-parse --show-toplevel 2>/dev/null || pwd
)"
cd "$repo_root"

event_name="${GITHUB_EVENT_NAME:-}"
base_sha="${BASE_SHA:-}"

ci_core_change='^(\.github/workflows/nix\.yml|\.github/actions/(setup-nix|connect-builder)/|scripts/(ci-plan|ci-builder-checks|ci-closure-report|ci-merge-gate|builder-free-space|test-ci-builder|lib/builder|on-builder|validate|check-doc-links|doctor)\.sh)'
# flake/ holds the host assembly and check wiring that flake.nix imports.
flake_or_lib_change='^(flake\.nix|flake\.lock|flake/|lib/)'
tests_change='^tests/nixos/'
docs_change='^(README\.md|docs/|.*\.md$|.*/CLAUDE\.md$|AGENTS\.md$)'
# Agent/editor tooling: standalone scripts and config that are never an input
# to a Nix derivation, so they need lint but not eval/build (like docs).
meta_change='^(\.agents/|\.claude/|\.codex/|\.gemini/)'
package_change='^packages/'
main_change='^hosts/main/'
homeserver_change='^hosts/homeserver-gcp/'
builder_change='^hosts/gcp-builder/'
installer_change='^hosts/installer/'
module_all_hosts='^modules/nixos/(default\.nix|services/|profiles/(base|backup|boot-assessment|security|sops-base|user)\.nix|profiles/observability/)'
module_desktop_hosts='^modules/nixos/(profiles/(desktop|boot-splash|freeze-sampler|observability-client)\.nix|profiles/auto-update/|profiles/login-screen/|hardware/nvidia-prime\.nix)'
module_machine_hosts='^modules/nixos/profiles/impermanence-base\.nix'
home_all_hosts='^home/(profiles/base\.nix|users/user/common\.nix)'
home_desktop_hosts='^home/(desktop/|profiles/desktop\.nix|profiles/workflow-packs/|users/user/desktop\.nix|theme/|files/(firefox|hypr|kitty|scripts/theme-switch\.sh))'
home_server_hosts='^home/users/user/server\.nix'
# The agent setup for every repo (agents/) and its wiring are imported by
# main's user only (home/users/user/main.nix).
home_main_hosts='^(agents/|home/agents/|home/profiles/python-development\.nix$)'
# common.nix enables Neovim for every Home Manager user: main and homeserver-gcp.
home_neovim_hosts='^home/(neovim/|files/nvim/)'
# Everything the booted desktop tests load: the shell, the Lua config, the
# generated theme files they both read, and the module that wires them up.
quiet_shell_change='^(packages/quiet-shell/|tests/quiet-shell/|home/desktop/|home/files/hypr/|home/theme/|modules/nixos/profiles/(login-screen/|boot-splash\.nix$))'

docs_only=false
run_eval=false
run_lint=false
run_light=false
run_packages=false
main_ci=false
main_update=false
installer_build=false
homeserver_build=false
builder_build=false
profile_tests=false
homeserver_gcp_smoke=false
quiet_shell_smoke=false

select_all_hosts() {
  main_ci=true
  installer_build=true
  homeserver_build=true
  builder_build=true
}

select_all_tests() {
  profile_tests=true
  homeserver_gcp_smoke=true
  quiet_shell_smoke=true
}

select_desktop_hosts() {
  main_ci=true
}

# Markdown under home/ and agents/ is deployed (agent instructions, skills),
# not docs.
is_docs_path() {
  [[ ! $1 =~ ^(home|agents)/ ]] && grep -qE "${docs_change}" <<<"$1"
}

changed_files="${CI_CHANGED_FILES:-}"
if [[ $event_name == "pull_request" ]]; then
  docs_only=true
  if [[ -z $changed_files ]]; then
    if [[ -z $base_sha ]] || ! git cat-file -e "$base_sha^{commit}" 2>/dev/null; then
      base_sha="$(git rev-list --max-parents=0 HEAD | tail -n 1)"
    fi
    changed_files="$(git diff --name-only "$base_sha" HEAD)"
  fi
else
  docs_only=false
  run_eval=true
  run_lint=true
  run_light=true
  run_packages=true
  select_all_hosts
  select_all_tests
fi

if [[ -n $changed_files ]]; then
  unknown_module_changed=false
  unknown_home_changed=false
  build_files=""

  # Any change runs lint; only build-affecting paths add eval/light below.
  run_lint=true

  while IFS= read -r path; do
    [[ -z $path ]] && continue

    if ! is_docs_path "$path"; then
      docs_only=false
    fi

    # Docs and agent tooling never select hosts or tests, even under hosts/.
    if is_docs_path "$path" || grep -qE "${meta_change}" <<<"$path"; then
      continue
    fi
    run_eval=true
    run_light=true
    build_files+="$path"$'\n'

    if
      [[ $path =~ ^modules/nixos/ ]] &&
        ! grep -qE "${module_all_hosts}|${module_desktop_hosts}|${module_machine_hosts}" <<<"$path"
    then
      unknown_module_changed=true
    fi

    if
      [[ $path =~ ^home/ ]] &&
        ! grep -qE "${home_all_hosts}|${home_desktop_hosts}|${home_server_hosts}|${home_neovim_hosts}|${home_main_hosts}" <<<"$path"
    then
      unknown_home_changed=true
    fi
  done <<<"$changed_files"

  if grep -qE "${ci_core_change}|${flake_or_lib_change}" <<<"$build_files"; then
    run_packages=true
    select_all_hosts
    select_all_tests
  fi

  # The weekly update. main downloads and builds it itself (nixos-auto-update),
  # so CI builds the parts main would have to compile, some of which main-ci
  # leaves out. When nothing else changed, that is enough without main-ci.
  if grep -qx 'flake\.lock' <<<"$build_files"; then
    main_update=true
    [[ $build_files != $'flake.lock\n' ]] || main_ci=false
  fi

  if grep -qE "${package_change}" <<<"$build_files"; then
    run_packages=true
  fi

  if grep -qE "${tests_change}" <<<"$build_files"; then
    select_all_tests
  fi

  if grep -qE "${quiet_shell_change}" <<<"$build_files"; then
    quiet_shell_smoke=true
  fi

  if grep -qE "${main_change}" <<<"$build_files"; then
    main_ci=true
  fi

  if grep -qE "${homeserver_change}" <<<"$build_files"; then
    homeserver_gcp_smoke=true
    homeserver_build=true
  fi

  if grep -qE "${builder_change}" <<<"$build_files"; then
    builder_build=true
  fi

  if grep -qE "${installer_change}" <<<"$build_files"; then
    installer_build=true
  fi

  if grep -qE "${module_all_hosts}" <<<"$build_files"; then
    select_all_hosts
    select_all_tests
  fi

  if grep -qE "${module_desktop_hosts}" <<<"$build_files"; then
    select_desktop_hosts
    profile_tests=true
  fi

  if grep -qE "${module_machine_hosts}" <<<"$build_files"; then
    select_all_hosts
  fi

  if [[ $unknown_module_changed == "true" ]]; then
    run_packages=true
    select_all_hosts
    select_all_tests
  fi

  if grep -qE "${home_all_hosts}" <<<"$build_files"; then
    select_all_hosts
  fi

  if grep -qE "${home_desktop_hosts}" <<<"$build_files"; then
    select_desktop_hosts
  fi

  if grep -qE "${home_neovim_hosts}" <<<"$build_files"; then
    select_desktop_hosts
    homeserver_build=true
  fi

  if grep -qE "${home_main_hosts}" <<<"$build_files"; then
    main_ci=true
  fi

  # The server Home Manager role is only used by homeserver-gcp.
  if grep -qE "${home_server_hosts}" <<<"$build_files"; then
    homeserver_build=true
  fi

  if [[ $unknown_home_changed == "true" ]]; then
    run_packages=true
    select_all_hosts
  fi
fi

emit_bool() {
  local name=$1
  local value=$2
  echo "$name=$value" >>"$GITHUB_OUTPUT"
}

if [[ $docs_only == "true" ]]; then
  run_eval=false
  run_lint=true
  run_light=false
  run_packages=false
fi

hosts_matrix='{"include":['
sep=""
if [[ $main_ci == "true" ]]; then
  hosts_matrix+="${sep}"'{"name":"main-ci"}'
  sep=","
fi
if [[ $main_update == "true" ]]; then
  hosts_matrix+="${sep}"'{"name":"main-update"}'
  sep=","
fi
if [[ $installer_build == "true" ]]; then
  hosts_matrix+="${sep}"'{"name":"installer"}'
  sep=","
fi
if [[ $homeserver_build == "true" ]]; then
  hosts_matrix+="${sep}"'{"name":"homeserver-gcp"}'
  sep=","
fi
if [[ $builder_build == "true" ]]; then
  hosts_matrix+="${sep}"'{"name":"gcp-builder"}'
  sep=","
fi
hosts_matrix+=']}'

tests_matrix='{"include":['
sep=""
if [[ $homeserver_gcp_smoke == "true" ]]; then
  tests_matrix+="${sep}"'{"name":"homeserver-gcp-smoke","command":"smoke-homeserver-gcp","target":""}'
  sep=","
fi
if [[ $profile_tests == "true" ]]; then
  for profile in profile-security profile-observability profile-hardening profile-runtime-timezone profile-freeze-sampler profile-boot-assessment profile-boot-assessment-lanzaboote profile-auto-update; do
    tests_matrix+="${sep}"'{"name":"'"$profile"'","command":"profile-test","target":"'"$profile"'"}'
    sep=","
  done
fi
if [[ $quiet_shell_smoke == "true" ]]; then
  tests_matrix+="${sep}"'{"name":"quiet-shell-smoke","command":"smoke-quiet-shell","target":""}'
  sep=","
fi
tests_matrix+=']}'

if [[ $main_ci == "true" || $installer_build == "true" || $homeserver_build == "true" || $builder_build == "true" ]]; then
  emit_bool hosts true
else
  emit_bool hosts false
fi

if [[ $homeserver_gcp_smoke == "true" || $profile_tests == "true" || $quiet_shell_smoke == "true" ]]; then
  emit_bool tests true
else
  emit_bool tests false
fi

emit_bool docs_only "$docs_only"
emit_bool run_eval "$run_eval"
emit_bool run_lint "$run_lint"
emit_bool run_light "$run_light"
emit_bool run_packages "$run_packages"

{
  echo "hosts_matrix<<EOF"
  echo "$hosts_matrix"
  echo "EOF"
  echo "tests_matrix<<EOF"
  echo "$tests_matrix"
  echo "EOF"
} >>"$GITHUB_OUTPUT"

echo "Selected hosts: $hosts_matrix"
echo "Selected tests: $tests_matrix"
echo "Job selectors: docs_only=$docs_only eval=$run_eval lint=$run_lint light=$run_light packages=$run_packages"
