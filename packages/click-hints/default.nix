# Label the focused window's own controls and click one by typing its label
# (SUPER+G in home/files/hypr/hyprland.lua). See click-hints.py.
{
  lib,
  hyprland,
  libnotify,
  makeWrapper,
  python3Packages,
  symlinkJoin,
  wl-kbptr,
  writers,
}:
let
  script = writers.writePython3Bin "click-hints" {
    libraries = [ python3Packages.jeepney ];
    flakeIgnore = [
      "E203"
      "E501"
    ];
  } (builtins.readFile ./click-hints.py);
in
symlinkJoin {
  name = "click-hints";
  paths = [ script ];
  nativeBuildInputs = [ makeWrapper ];
  # The running compositor's hyprctl first, so the two always match.
  postBuild = ''
    wrapProgram $out/bin/click-hints \
      --prefix PATH : /run/current-system/sw/bin \
      --suffix PATH : ${
        lib.makeBinPath [
          hyprland
          libnotify
          wl-kbptr
        ]
      }
  '';
  meta.mainProgram = "click-hints";
}
