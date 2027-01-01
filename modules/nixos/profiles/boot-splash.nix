# A quiet boot and shutdown: a dark splash with a small spinner instead of the
# boot menu, kernel messages and unit status lines. Escape shows the messages.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  # Plymouth's own spinner theme (its password dialog and shutdown modes
  # included) with the snowflake above it.
  theme = pkgs.runCommandLocal "plymouth-theme-quiet" { } ''
    dir=$out/share/plymouth/themes/quiet
    mkdir -p "$dir"
    cp ${pkgs.plymouth}/share/plymouth/themes/spinner/*.png "$dir"
    cp ${pkgs.nixos-icons}/share/icons/hicolor/128x128/apps/nix-snowflake-white.png "$dir/watermark.png"
    sed \
      -e 's|^Name=.*|Name=Quiet|' \
      -e "s|^ImageDir=.*|ImageDir=$dir|" \
      -e 's|^Font=.*|Font=DejaVu Sans 11|' \
      -e 's|^TitleFont=.*|TitleFont=DejaVu Sans 20|' \
      -e 's|^VerticalAlignment=.*|VerticalAlignment=.64|' \
      -e 's|^DialogVerticalAlignment=.*|DialogVerticalAlignment=.66|' \
      -e 's|^WatermarkVerticalAlignment=.*|WatermarkVerticalAlignment=.44|' \
      ${pkgs.plymouth}/share/plymouth/themes/spinner/spinner.plymouth > "$dir/quiet.plymouth"
  '';

  # The splash without its spinner, as raw pixels for a 1920x1080 console.
  # Plymouth puts an image at a share of the space left around it.
  still =
    let
      at = share: size: toString (builtins.floor (share * (size - 128)));
    in
    pkgs.runCommandLocal "splash-still" { nativeBuildInputs = [ pkgs.imagemagick ]; } ''
      magick -size 1920x1080 xc:black \
        ${theme}/share/plymouth/themes/quiet/watermark.png \
        -geometry +${at 0.5 1920}+${at 0.44 1080} -composite -depth 8 BGRA:$out
    '';
  showStill = pkgs.writeShellScript "show-splash-still" ''
    fb=/sys/class/graphics/fb0
    [[ $(<$fb/virtual_size) == 1920,1080 && $(<$fb/stride) == 7680 ]] || exit 0
    ${pkgs.coreutils}/bin/cat ${still} >/dev/fb0
  '';
in
{
  boot = {
    plymouth = {
      enable = true;
      # Every switch of the panel off and on is a second of black. The patch leaves
      # one, when the GPU driver takes over from the firmware. Without it there are
      # two in a row there, or one more when the login screen takes over.
      package =
        (pkgs.plymouth.override { systemd = config.boot.initrd.systemd.package; }).overrideAttrs
          (old: {
            patches = old.patches ++ [ ./plymouth-color-depth.patch ];
          });
      theme = "quiet";
      themePackages = [ theme ];
    };

    # Hold Space while the machine starts to get the boot menu.
    loader.timeout = 0;

    consoleLogLevel = 3;
    kernelParams = [
      "quiet"
      "udev.log_level=3"
      "rd.udev.log_level=3"
      "vt.global_cursor_default=0"
      # Read the disk passphrase through the console, so it follows
      # console.keyMap as it did without a splash. Plymouth's own input code
      # knows only XKB settings, which vconsole.conf lacks, and would type QWERTY.
      "plymouth.use-legacy-input"
    ];
  };

  systemd.services = {
    # Between the splash and the login screen nothing draws for about a second, and
    # the kernel shows its console again, whatever it holds. Put the splash there.
    plymouth-quit.serviceConfig = {
      ExecStartPre = "-${showStill}";
      ExecStart = [
        ""
        "-${lib.getExe' config.boot.plymouth.package "plymouth"} quit --retain-splash"
      ];
    };
    # Started by a path unit for every password question, however many there are.
    systemd-ask-password-plymouth.unitConfig.StartLimitIntervalSec = 0;
  };
}
