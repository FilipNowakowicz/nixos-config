# main updates itself from origin/main (#741). The module
# (modules/nixos/profiles/auto-update) has the behaviour; this file has main's
# facts: where the code is, how to tell the user is away, and what a healthy
# main looks like after a live switch. Runbook: hosts/main/CLAUDE.md.
{
  config,
  lib,
  pkgs,
  hostRegistry,
  ...
}:
let
  ntfy = import ../../lib/ntfy.nix { };
  user = config.profiles.primaryUser;
  inherit (config.users.users.${user}) home;
  tailscale = lib.getExe config.services.tailscale.package;
in
{
  imports = [ ../../modules/nixos/profiles/auto-update ];

  profiles.autoUpdate = {
    enable = true;
    # Branch protection requires merge-gate here, so every commit on main
    # has passed CI. Public, so root fetches it without credentials.
    repository = "https://github.com/FilipNowakowicz/nixos-config";
    activityLogDir = "${home}/.local/state/activity";
    remoteBuilders = import ./builder-spec.nix { inherit config lib hostRegistry; };
    healthChecks = {
      network = "${pkgs.networkmanager}/bin/nm-online --quiet --timeout 30";
      tailnet = "${tailscale} status --json --peers=false | ${lib.getExe pkgs.jq} -e '.BackendState == \"Running\"' >/dev/null";
    };
    # The session pieces a bad switch would show first.
    userUnits = [
      "quiet-shell.service"
      "hypridle.service"
      "pipewire.service"
      "wireplumber.service"
      "ntfy-notifications.service"
    ];
    ntfy = {
      url = ntfy.topicUrl;
      tokenFile = config.sops.secrets.ntfy_token.path;
    };
  };

  # The mirror, holds and history must outlive the rolled-back root: a hold
  # forgotten at boot would let the next run overwrite a branch under test.
  environment.persistence."/persist".directories = [ "/var/lib/nixos-auto-update" ];
}
