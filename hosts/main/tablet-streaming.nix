# Use main from the Galaxy Tab S8+ over the tailnet. Sunshine streams the
# desktop as hardware-encoded video; Moonlight on the tablet shows it and sends
# touch, pen, keyboard and mouse back. Moonlight lists two apps:
#
#   Laptop screen the laptop screen as it is
#   Tablet screen a display sized to the tablet (TABLET), which the laptop
#                 screen mirrors, so everything is laid out for the tablet
#
# Quit the app in Moonlight to give the laptop its screen back; just leaving
# the stream keeps it running so it can be resumed, for 5 minutes or until
# the laptop wakes or its lid opens; then the laptop gets its screen back by
# itself, since a laptop screen still mirroring TABLET came back black after
# a sleep or a shut lid. Resuming after that streams the laptop screen; quit
# and reopen Tablet screen for the tablet layout. `tablet-screen off` undoes
# it from the laptop.
#
# Capture and encode stay on the Intel iGPU that drives the display: wlr
# screencopy from Hyprland, VA-API on the iGPU's render node. That keeps the
# NVIDIA offload GPU (and NVENC, which once crashed main under Sunshine) out of
# the path, and the dGPU asleep.
#
# One-time setup: open https://localhost:47990 on main to set the web UI
# login; in Moonlight on the tablet add main by its tailnet name or
# ${hostRegistry.main.tailscale.ip4}, and enter the PIN it shows in that web
# UI.
{
  config,
  lib,
  pkgs,
  hostRegistry,
  ...
}:
let
  cfg = config.services.sunshine;
  port = cfg.settings.port;

  # Offsets from the base port, as the upstream module's openFirewall uses
  # them; the web UI (port + 1) stays local. The host registry's
  # acceptFrom.tablet must admit exactly these (checked below).
  tcpPorts = map (offset: port + offset) [
    (-5) # HTTPS pairing
    0 # HTTP
    21 # RTSP
  ];
  udpPorts = map (offset: port + offset) [
    9 # video
    10 # control
    11 # audio
    13 # mic
    21 # RTSP
  ];

  tabletScreen = pkgs.writeShellApplication {
    name = "tablet-screen";
    runtimeInputs = [
      config.programs.hyprland.package
      pkgs.coreutils
      pkgs.glib
      pkgs.jq
      pkgs.systemd
      pkgs.util-linux
    ];
    text = builtins.readFile ./tablet-screen.sh;
  };

  # Moonlight shows each app as box art with the name only on a long press,
  # so the two apps get pictures that tell them apart: a laptop and a tablet.
  boxArt =
    pkgs.runCommand "sunshine-box-art"
      {
        nativeBuildInputs = [ pkgs.imagemagick ];
        font = "${pkgs.dejavu_fonts}/share/fonts/truetype/DejaVuSans-Bold.ttf";
      }
      ''
        mkdir $out
        art() {
          local out=$1 title=$2
          shift 2
          magick -size 600x800 xc:'#1e1e2e' \
            -fill none -stroke '#cdd6f4' -strokewidth 14 -draw "stroke-linejoin round" "$@" \
            -stroke none -font "$font" -gravity north \
            -fill '#cdd6f4' -pointsize 64 -annotate +0+560 "$title" \
            "$out"
        }
        art $out/laptop.png Laptop \
          -draw "roundrectangle 130,230 470,450 14,14" \
          -draw "polyline 130,450 80,490 520,490 470,450"
        art $out/tablet.png Tablet \
          -draw "roundrectangle 90,220 510,490 30,30" \
          -draw "fill #cdd6f4 stroke none circle 300,240 300,246"
      '';
in
{
  assertions = [
    {
      assertion =
        lib.sort lib.lessThan (lib.unique (tcpPorts ++ udpPorts))
        == lib.sort lib.lessThan hostRegistry.main.tailscale.acceptFrom.tablet;
      message = "lib/hosts.nix main.tailscale.acceptFrom.tablet must list Sunshine's streaming ports (hosts/main/tablet-streaming.nix)";
    }
  ];

  services.sunshine = {
    enable = true;
    # Always listening, so the tablet can connect without touching the laptop.
    # Idle it captures and encodes nothing; only paired clients can stream.
    autoStart = true;
    # wlr capture needs no CAP_SYS_ADMIN; that is only for KMS capture.
    capSysAdmin = false;
    # Opened on tailscale0 only, below.
    openFirewall = false;

    settings = {
      sunshine_name = "main";
      capture = "wlr";
      encoder = "vaapi";
      # The iGPU's render node by PCI address: renderD* numbering depends on
      # which GPU driver probes first.
      adapter_name = "/dev/dri/by-path/pci-0000:00:02.0-render";
      # H.264 only. This UHD 630 encodes the tablet's 2800x1752 at about 71
      # fps in H.264 but only 30 in HEVC (ffmpeg h264_vaapi vs hevc_vaapi),
      # and Moonlight takes HEVC whenever it is offered. It has no AV1 encoder.
      hevc_mode = 1;
      av1_mode = 1;
      # Sunshine picks the iGPU's low-power encoder, which only does constant
      # QP, so this rather than Moonlight's bitrate sets the picture quality.
      # The default 28 smears text; 20 is sharp, and the extra bits cost
      # bandwidth, not encode time, on the direct tailnet path.
      qp = 20;
      # Stream TABLET when the Tablet screen app made it; without it Sunshine
      # falls back to the first screen, the laptop's.
      output_name = "TABLET";
      # The web UI (pairing PINs, settings) only from main itself.
      origin_web_ui_allowed = "pc";
      # With the tray icon, a fatal startup error (a port already taken) leaves
      # Sunshine running with only the web UI, and systemd never restarts it.
      # Without the tray it exits, and Restart below brings it back.
      system_tray = "disabled";
      # Hold off lid and idle suspend for every stream. The undo also drops
      # TABLET, in case a session ended without its app's own undo.
      global_prep_cmd = builtins.toJSON [
        {
          do = "${lib.getExe tabletScreen} awake";
          undo = "${lib.getExe tabletScreen} off";
        }
      ];
    };

    applications.apps = [
      {
        name = "Laptop screen";
        image-path = "${boxArt}/laptop.png";
      }
      {
        name = "Tablet screen";
        image-path = "${boxArt}/tablet.png";
        prep-cmd = [
          {
            do = "${lib.getExe tabletScreen} on";
            undo = "${lib.getExe tabletScreen} off";
          }
        ];
      }
    ];
  };

  systemd.user.services.sunshine = {
    environment.LIBVA_DRIVER_NAME = "iHD";
    # A crashed or stopped Sunshine runs no undo; give the laptop its screens
    # back anyway.
    # `-`: at logout Hyprland is already gone, and that is not a failure.
    serviceConfig.ExecStopPost = "-${lib.getExe tabletScreen} off";
    # Sunshine exits 0 after a fatal bind error, which the module's
    # Restart=on-failure ignores. An explicit stop or logout still stays down.
    serviceConfig.Restart = lib.mkForce "always";
    # The module allows 5 starts per 500 s; keep retrying every 5 s instead of
    # giving up for good if a port stays taken through a few attempts.
    unitConfig.StartLimitIntervalSec = lib.mkForce "0";
  };

  # Keep the kernel from handing Sunshine's ports to outgoing connections or
  # listeners at boot: 2026-12-05 something took 48010 (inside the ephemeral
  # range) before Sunshine started, and the stream never came up. Binding
  # explicitly is unaffected.
  boot.kernel.sysctl."net.ipv4.ip_local_reserved_ports" =
    "${toString (port - 5)}-${toString (port + 21)}";

  # The upstream module enables Avahi to advertise Sunshine on the LAN. The
  # tablet reaches main over the tailnet, which carries no mDNS, and Moonlight
  # adds it by name, so keep Avahi off rather than announce main on every
  # network the laptop joins.
  services.avahi.enable = false;

  networking.firewall.interfaces.tailscale0 = {
    allowedTCPPorts = tcpPorts;
    allowedUDPPorts = udpPorts;
  };

  environment.systemPackages = [ tabletScreen ];
}
