{ lib, ... }:
{
  imports = [
    # The packs read `fleet.skipHeavyPackages`.
    ../fleet.nix
    ./latex.nix
  ];

  # A pack is worth an option when it configures something, not when it only
  # installs one package: single apps go in the host's home.packages.
  options.workflowPacks = {
    latex.enable = lib.mkEnableOption "LaTeX workflow pack (TeX Live, latexmk, PDF viewer)";
  };
}
