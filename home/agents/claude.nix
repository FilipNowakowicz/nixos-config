# Claude Code launcher: runs the newest upstream release through `npm exec`
# rather than nixpkgs, so it tracks upstream without a flake bump.
{ pkgs, ... }:
{
  home.packages = [
    (pkgs.writeShellApplication {
      name = "claude";
      # bubblewrap and socat back Claude Code's Linux sandbox (filesystem
      # isolation and the network proxy). It is off unless a settings file
      # enables it; scoping them to the wrapper keeps them off the global PATH.
      runtimeInputs = [
        pkgs.nodejs
        pkgs.bubblewrap
        pkgs.socat
      ];
      text = ''
        exec npm exec --yes --package @anthropic-ai/claude-code@latest -- claude --dangerously-skip-permissions "$@"
      '';
    })
  ];
}
