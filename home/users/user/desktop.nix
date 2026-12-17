{
  config,
  lib,
  pkgs,
  self,
  ...
}:
let
  inherit (config.fleet) skipHeavyPackages;
  nixRepo = "${config.home.homeDirectory}/nix";
in
{
  home.packages = [
    # This repo's operator scripts (packages/fleet); `rebuild` below calls it.
    pkgs.fleet
    pkgs.lazyactions
  ]
  ++ lib.optionals (!skipHeavyPackages) (
    with pkgs;
    [
      # Workstation-only packages; keep shared base lean for servers and CI.
      nodejs
      clang-tools
      gnumake
      gcc
      yt-dlp
      ffmpeg
      antigravity-cli
      gh
    ]
  );

  imports = [
    ./common.nix
    ./secrets.nix
    self.homeModules.profiles-desktop
    self.homeModules.profiles-workflow-packs
    ../../desktop
  ];

  userSecrets.enable = lib.mkDefault true;

  # The active theme defaults to home/theme/active.nix inside the theme module,
  # so no explicit themes.active wiring is needed here.

  my.neovim.languages.tex = {
    enable = lib.mkDefault config.workflowPacks.latex.enable;
    grammar = lib.mkDefault config.workflowPacks.latex.enable;
  };
  my.neovim.languages.c.enable = lib.mkDefault (!skipHeavyPackages);

  gtk.gtk4.theme = null;

  programs = {
    # Home Manager owns ~/.ssh/config; VM aliases are injected via runtime
    # fragments under ~/.local/state/nixos-vms/ssh/.
    ssh = {
      enable = true;
      enableDefaultConfig = false;
      includes = [
        "${config.home.homeDirectory}/.local/state/nixos-vms/ssh/*.conf"
      ];
    };

    # ── Direnv ─────────────────────────────────────────────────────────────
    direnv = {
      enable = true;
      enableZshIntegration = true;
      nix-direnv.enable = true;
    };

    # ── Zsh ────────────────────────────────────────────────────────────────
    # Base options, plugins, and vi-mode are set in home/profiles/base.nix
    # Shared aliases and shell functions are in common.nix
    zsh = {
      shellAliases = {
        theme = "theme-switch";
        # `rebuild --remote` builds on gcp-builder, `rebuild --prebuilt`
        # activates its weekly closure (packages/fleet/fleet.sh).
        rebuild = "fleet rebuild";
      };

      initContent = ''
        _theme_switch_completion() {
          local themes
          themes=($(ls ${nixRepo}/home/theme/themes | sed 's/\.nix//'))
          _describe 'themes' themes
        }
        compdef _theme_switch_completion theme-switch
      '';
    };
  };

}
