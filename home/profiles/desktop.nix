{
  lib,
  pkgs,
  config,
  ...
}:
let
  inherit (config.fleet) skipHeavyPackages;
  # Theme-reloaded Wayland UI tools (kitty); shared with
  # theme-switch's runtimeInputs in home/theme/module.nix.
  themedRuntime = import ./desktop-runtime.nix { inherit pkgs; };
  describeControls = pkgs.callPackage ../../packages/click-hints/describe-controls.nix { };
in
{
  # Declares the `fleet.*` options read above, so the module works when
  # imported on its own (`homeModules.profiles-desktop`).
  imports = [ ./fleet.nix ];

  home.packages =
    themedRuntime
    ++ (
      with pkgs;
      [
        # ── Wayland utilities ──────────────────────────────────────────────────
        wl-clipboard
        hyprlock
        brightnessctl
        cliphist
        wlsunset

        # ── Desktop UX ─────────────────────────────────────────────────────────
        pavucontrol
        blueman
        thunar
        # Adwaita-dark for GTK 3, which has no colour-scheme of its own.
        gnome-themes-extra
        tumbler

        # ── Browsers / Apps ────────────────────────────────────────────────────
        (describeControls discord)
        mpv
        imv
        blanket
      ]
      ++ lib.optional (!skipHeavyPackages) (describeControls spotify)
      ++ [
        # ── Visuals / Toys ─────────────────────────────────────────────────────
        cava
        fastfetch
        pipes-rs
        tty-clock
        cbonsai
        cmatrix
      ]
    );

  programs = {
    yazi = {
      enable = true;
      shellWrapperName = "y";
      enableZshIntegration = true;
    };

    # GnuPG with a graphical pinentry (see services.gpg-agent below).
    gpg.enable = true;
  };

  # Firefox with VA-API hardware video decoding (Intel iGPU on Wayland)
  programs.firefox = {
    enable = true;
    # Mozilla's official build, because it carries Google's Safe Browsing API key.
    # The nixpkgs source build has none, so its phishing and malware blocklists
    # never download. Same Home Manager wrapper, so the profile, prefs and
    # VA-API setup are unchanged.
    package = pkgs.firefox-bin;
    configPath = "${config.xdg.configHome}/mozilla/firefox";
    # Lets Tridactyl read its config file (below) and open $EDITOR on text boxes.
    nativeMessagingHosts = [ pkgs.tridactyl-native ];
    profiles."default" = {
      id = 0;
      isDefault = true;
      settings = {
        # Hardware acceleration (video decoding)
        "media.ffmpeg.vaapi.enabled" = true;
        "media.hardware-video-decoding.force-enabled" = true;
        "widget.wayland-dmabuf-vaapi.enabled" = true;
        # Comet Lake exposes VA-API decode for VP9/H.264/HEVC but not AV1;
        # avoid Firefox falling back to CPU-bound AV1 playback.
        "media.av1.enabled" = false;

        # Keep memory pressure behavior explicit; avoid legacy CPU/rendering tweaks.
        "browser.tabs.unloadOnLowMemory" = true;
        "browser.sessionstore.unload_tabs_on_low_memory" = true;
        "privacy.resistFingerprinting" = false;

        # Resolve through the system (MagicDNS, AdGuard, Mullvad's DNS), never
        # Firefox's own DNS over HTTPS, which would bypass both the filtering
        # and the VPN's resolver. 5: off by choice, not offered again.
        "network.trr.mode" = 5;
        # WebRTC offers only the default route's address (the tunnel), not
        # the Wi-Fi or tailnet addresses; calls still work.
        "media.peerconnection.ice.default_address_only" = true;
        "media.peerconnection.ice.no_host" = true;
      };
    };
  };

  # Tridactyl keeps its own default keys; only what differs is here. The hint
  # labels are Dvorak's home row, the same ones SUPER+G uses in other apps.
  xdg.configFile."tridactyl/tridactylrc".text = ''
    set hintchars aoeuidhtns
    set editorcmd kitty nvim
  '';

  # GTK theming. Dark or light follows the running theme live: the theme
  # module writes the gtk-theme and color-scheme dconf keys on every switch and
  # activation (home/theme/module.nix), so nothing here pins either.
  gtk = {
    enable = true;
    iconTheme = {
      name = "Adwaita";
      package = pkgs.adwaita-icon-theme;
    };
  };

  # Cursor
  home.pointerCursor = {
    enable = true;
    gtk.enable = true;
    name = "Bibata-Modern-Classic";
    package = pkgs.bibata-cursors;
    size = 24;
  };

  xdg.mimeApps = {
    enable = true;
    defaultApplications = {
      # Browser
      "text/html" = "firefox.desktop";
      "x-scheme-handler/http" = "firefox.desktop";
      "x-scheme-handler/https" = "firefox.desktop";
      "x-scheme-handler/about" = "firefox.desktop";

      # PDF: Zathura, so a document opened from Spotlight or a file manager
      # lands in the reader. PDFs from the web still open in Firefox's viewer.
      "application/pdf" = "org.pwmt.zathura-pdf-mupdf.desktop";

      # Images
      "image/jpeg" = "imv.desktop";
      "image/png" = "imv.desktop";
      "image/gif" = "imv.desktop";
      "image/webp" = "imv.desktop";
      "image/avif" = "imv.desktop";
      "image/tiff" = "imv.desktop";
      "image/bmp" = "imv.desktop";
      "image/svg+xml" = "imv.desktop";

      # Video
      "video/mp4" = "mpv.desktop";
      "video/webm" = "mpv.desktop";
      "video/x-matroska" = "mpv.desktop";
      "video/avi" = "mpv.desktop";
      "video/quicktime" = "mpv.desktop";
      "video/x-msvideo" = "mpv.desktop";

      # Audio
      "audio/mpeg" = "mpv.desktop";
      "audio/ogg" = "mpv.desktop";
      "audio/flac" = "mpv.desktop";
      "audio/x-wav" = "mpv.desktop";
      "audio/wav" = "mpv.desktop";
      "audio/opus" = "mpv.desktop";

      # File manager
      "inode/directory" = "thunar.desktop";
    };
  };

  # Per-user default font families. The fonts themselves are installed at the
  # system level (modules/nixos/profiles/desktop.nix); this only sets which
  # family resolves for each generic alias.
  fonts.fontconfig = {
    enable = true;
    defaultFonts = {
      monospace = [ "JetBrainsMono Nerd Font" ];
      sansSerif = [ "Inter" ];
      serif = [ "Noto Serif" ];
      emoji = [ "Noto Color Emoji" ];
    };
  };

  # gpg-agent with a graphical pinentry. Secret-service is provided system-wide
  # by gnome-keyring; this covers GPG key operations only (no SSH agent).
  services.gpg-agent = {
    enable = true;
    pinentry.package = pkgs.pinentry-gnome3;
    enableSshSupport = false;
    defaultCacheTtl = 1800;
    maxCacheTtl = 7200;
  };

}
