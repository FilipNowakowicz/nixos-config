# The built-in panel's own description (EDID), saying 8 bits per colour instead
# of 10. The splash uses the panel's depth and Hyprland uses 8, and a change of
# depth switches the panel off and on: 1.1 seconds of black before the login
# screen. Byte 20 (b5 -> a5) and the block's checksum, byte 127, are changed.
#
# For the BOE NV156FHM-N52. After replacing the panel, remove this file or make
# it again from /sys/class/drm/card*-eDP-1/edid.
{ pkgs, ... }:
{
  hardware.display = {
    edid.packages = [
      (pkgs.runCommandLocal "panel-edid" { nativeBuildInputs = [ pkgs.unixtools.xxd ]; } ''
        mkdir -p $out/lib/firmware/edid
        xxd -r -p > $out/lib/firmware/edid/panel-8bpc.bin <<'EOF'
        00ffffffffffff0009e56a09000000002d1c0104a522137806b335a5544f9c27
        0f505400000001010101010101010101010101010101423780cc70381e403020
        360058c21000001a000000000000000000000000000000000000000000fe0042
        4f452043510a202020202020000000fe004e5631353646484d2d4e35320a015c
        02030f00e3058000e60605016060280000000000000000000000000000000000
        0000000000000000000000000000000000000000000000000000000000000000
        0000000000000000000000000000000000000000000000000000000000000000
        00000000000000000000000000000000000000000000000000000000000000aa
        EOF
        [ "$(stat -c %s $out/lib/firmware/edid/panel-8bpc.bin)" = 256 ]
      '')
    ];
    outputs."eDP-1".edid = "panel-8bpc.bin";
  };
}
