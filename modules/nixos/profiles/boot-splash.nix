# A quiet boot and shutdown: a dark splash with a small spinner instead of the
# boot menu, kernel messages and unit status lines. Escape shows the messages.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  plymouth = lib.getExe' config.boot.plymouth.package "plymouth";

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
in
{
  boot = {
    plymouth = {
      enable = true;
      theme = "quiet";
      themePackages = [ theme ];
      # Draw on the firmware's framebuffer straight away. The default waits up
      # to eight seconds for the real GPU driver, which only loads in stage 2.
      extraConfig = "UseSimpledrm=1";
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
    # Close the splash while the rest of the boot is still starting. Upstream
    # only does it once logins are allowed, and it can take half a second there
    # because the sound driver is using the GPU: the login screen would wait for
    # that. The last frame stays up until the login screen draws over it.
    plymouth-release = {
      description = "Close the boot splash and leave its last frame up";
      wantedBy = [ "multi-user.target" ];
      after = [
        "plymouth-start.service"
        "plymouth-read-write.service"
      ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = "-${plymouth} quit --retain-splash";
        TimeoutStartSec = 20;
      };
    };
    # Upstream's own unit, for a boot where the one above did not run.
    plymouth-quit.serviceConfig.ExecStart = [
      ""
      "-${plymouth} quit --retain-splash"
    ];
    # Started by a path unit for every password question, however many there are.
    systemd-ask-password-plymouth.unitConfig.StartLimitIntervalSec = 0;
  };
}
