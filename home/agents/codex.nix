# Codex CLI launcher for the desktop role (desktop.nix). Runs the newest upstream
# release through `npm exec` rather than
# nixpkgs, so it tracks upstream without a flake bump.
#
# A bare `@openai/codex@latest` is not enough: the npm package is a JS shim whose
# native binary ships as a per-platform optional dependency
# (`@openai/codex@<version>-<platform>`). Upstream has published a `latest`
# without one platform's binary (0.157.1 had no linux-x64); npm silently skips
# the missing optional dependency and the shim then dies with "Missing optional
# dependency @openai/codex-linux-x64". Upstream also maintains a per-platform
# dist-tag (`linux-x64`, `darwin-arm64`, ...) pointing at the newest release
# that has that binary, so fall back to it when `latest` lacks ours, and purge
# any cached npx install that was left without the binary.
{ lib, pkgs, ... }:
let
  codex = pkgs.writeShellApplication {
    name = "codex";
    # bubblewrap backs Codex's Linux sandbox (`-s`, and the app-server daemon,
    # which logs an error at every start when it is not on PATH and falls back
    # to a bundled copy). Scoped to the wrapper, as for claude in desktop.nix.
    runtimeInputs = [
      pkgs.nodejs
      pkgs.jq
      pkgs.bubblewrap
    ];
    text = ''
      pkg=@openai/codex
      platform=$(node -p 'process.platform + "-" + process.arch')
      version=latest

      # Offline or registry errors fall through to plain @latest.
      if tags=$(npm view "$pkg" dist-tags --json 2>/dev/null); then
        latest=$(jq -r '.latest // empty' <<<"$tags")
        platform_tag=$(jq -r --arg p "$platform" '.[$p] // empty' <<<"$tags")

        if [[ -n $latest && $platform_tag != "$latest-$platform" ]] &&
          ! npm view "$pkg@$latest-$platform" version >/dev/null 2>&1 &&
          [[ -n $platform_tag ]]; then
          version=''${platform_tag%-"$platform"}
          echo "codex: $latest has no $platform binary on npm; using $version" >&2
        fi
      fi

      # An npx install made while our binary was missing stays cached, and
      # npm exec keeps reusing it even after upstream publishes the binary.
      # Drop such installs so the next run reinstalls cleanly.
      for shim in "''${npm_config_cache:-$HOME/.npm}"/_npx/*/node_modules/@openai/codex; do
        if [[ -d $shim && ! -d $shim-$platform ]]; then
          rm -rf "''${shim%/node_modules/*}"
        fi
      done

      # Interactive use skips approvals and the sandbox, as Claude Code does here.
      # A caller that asks for a sandbox (`-s`/`--sandbox`, e.g. the learning
      # miner or the second-opinion skill) gets it: the bypass flag overrides -s.
      bypass=(--dangerously-bypass-approvals-and-sandbox)
      for arg in "$@"; do
        case $arg in
        -s | --sandbox | --sandbox=*)
          bypass=()
          break
          ;;
        esac
      done

      exec npm exec --yes --package "$pkg@$version" -- codex "''${bypass[@]}" "$@"
    '';
  };
in
{
  home.packages = [ codex ];

  # Codex's app-server daemon is the only live source of the account's usage
  # limits (the quiet shell's agents widget asks it, scripts/agents.py). Only
  # the interactive CLI starts it, and a reboot ends it, so after a reboot the
  # `codex exec --ephemeral` runs that Claude makes (second opinions, research)
  # spent the limits with nothing to report them: they leave no session log.
  # Start it at login instead. `daemon start` forks the daemon and exits, and
  # is a no-op when one already runs; KillMode=process lets a restart of this
  # unit (a Home Manager switch) leave the daemon, and any work in it, alone.
  systemd.user.services.codex-app-server = {
    Unit.Description = "Start Codex's app-server daemon";
    Service = {
      # Not oneshot: the wrapper asks npm first, and a Home Manager switch waits
      # for a oneshot to finish. On a network the same switch was restarting,
      # that took over two minutes and failed the switch (2026-12-19).
      Type = "exec";
      RemainAfterExit = true;
      KillMode = "process";
      ExecStart = "${lib.getExe codex} app-server daemon start";
      # npm may not reach the registry this early after login.
      Restart = "on-failure";
      RestartSec = 30;
    };
    Install.WantedBy = [ "default.target" ];
  };
}
