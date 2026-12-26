{ lib, pkgs, ... }:
let
  project = "%h/academic/anki-generator";
  review = pkgs.writeShellApplication {
    name = "anki-review";
    runtimeInputs = [
      pkgs.tailscale
      pkgs.jq
      pkgs.uv
    ];
    text = ''
      # Use one snapshot for both values.
      read_identity() {
        state=$(tailscale status --json) &&
          name=$(jq -er '.Self.DNSName | strings | rtrimstr(".") | select(length > 0)' <<< "$state") &&
          login=$(jq -er '.User[.Self.UserID | tostring].LoginName | strings | select(length > 0)' <<< "$state")
      }

      # At boot the user manager starts before tailscaled, which then needs the
      # network to learn the machine and its owner, and a user unit cannot be
      # ordered after either. So wait here until Tailscale is connected.
      if ! read_identity 2>/dev/null; then
        echo "Waiting for Tailscale to connect"
        tailscale wait
        read_identity
      fi

      exec uv run anki-generator serve --anki-config local/anki-client.json \
        --public-origin "https://$name" --allow-login "$login"
    '';
  };
in
{
  systemd.user.services.anki-review = {
    Unit = {
      Description = "Anki phone review behind Tailscale Serve";
      ConditionPathIsDirectory = project;
    };
    Service = {
      WorkingDirectory = project;
      ExecStart = lib.getExe review;
      Restart = "on-failure";
      RestartSec = 30;
      # uv exits 143 when systemd stops the server, which is not a failure.
      SuccessExitStatus = 143;
    };
    Install.WantedBy = [ "default.target" ];
  };
}
