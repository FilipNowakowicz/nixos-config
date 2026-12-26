{
  config,
  lib,
  pkgs,
  hostRegistry,
  ...
}:
let
  tailscaleBypassRules = pkgs.writeShellScript "tailscale-bypass-rules" ''
    set -euo pipefail

    ip_bin=${pkgs.iproute2}/bin/ip
    sleep_bin=${pkgs.coreutils}/bin/sleep

    # Wait for tailscale0 to appear (up to 5 s after tailscaled starts).
    for _attempt in 1 2 3 4 5; do
      "$ip_bin" link show tailscale0 >/dev/null 2>&1 && break
      "$sleep_bin" 1
    done

    if ! "$ip_bin" link show tailscale0 >/dev/null 2>&1; then
      # Fail loudly: returning success here meant tailnet traffic could silently
      # fall onto the Mullvad tunnel while the unit reported OK and
      # systemd-failure-notify never fired. A non-zero exit surfaces the
      # condition in `systemctl status` and the failure handler.
      echo "tailscale-bypass-routing: tailscale0 interface not present" >&2
      exit 1
    fi

    # Mullvad installs two policy routing rules: a "lookup main suppress_prefixlength 0"
    # rule and a catch-all that routes all unmarked traffic into Mullvad's VPN table.
    # Mullvad's chosen pref numbers vary between versions and reconnects (observed
    # across three restarts: 112/113 → 109/110 → 48/49), so a fixed pref for our
    # destination-based bypass rule can never reliably beat Mullvad's catch-all.
    #
    # Instead, we place Tailscale's CGNAT ranges in the main routing table.
    # Mullvad's own "lookup main suppress_prefixlength 0" rule then finds the
    # tailscale0 route before its own catch-all fires — the bypass is anchored to
    # Mullvad's fixed lookup-main rule, not to beating its catch-all by pref number.
    # The route is tied to the tailscale0 interface: when tailscaled restarts and
    # recreates the TUN, the kernel auto-removes it and this script re-adds it.
    #
    # Clean up any leftover destination-based policy rules from prior approaches.
    for _pref in 120 117 114 111 50; do
      while "$ip_bin" rule del pref "$_pref" to 100.64.0.0/10 2>/dev/null; do :; done
      while "$ip_bin" -6 rule del pref "$_pref" to fd7a:115c:a1e0::/48 2>/dev/null; do :; done
    done

    # Add the tailnet ranges to the main table. `replace` is idempotent so
    # re-running on reconnect doesn't fail with EEXIST.
    "$ip_bin" route replace 100.64.0.0/10 dev tailscale0 table main
    "$ip_bin" -6 route replace fd7a:115c:a1e0::/48 dev tailscale0 table main

    "$ip_bin" route flush cache 2>/dev/null || true
    "$ip_bin" -6 route flush cache 2>/dev/null || true

    # Mullvad numbers its two policy rules just ahead of the rules present when
    # it connects. If it connects before tailscaled has added its bypass rule
    # (pref 5210, for tailscaled's own 0x80000-marked sockets), Mullvad's rules
    # land behind it (seen at boot: 32764/32765). tailscaled's control-plane
    # traffic then matches the bypass rule first, leaves outside the tunnel and
    # is rejected by lockdown, so Tailscale stays logged out until Mullvad next
    # reconnects. A reconnect renumbers the rules ahead of tailscaled's.
    rule_pref() {
      "$ip_bin" rule show | ${pkgs.gawk}/bin/awk -F: -v pattern="$1" \
        'index($0, pattern) { print $1; exit }'
    }
    mullvad_pref=$(rule_pref "lookup 1836018789")
    tailscale_pref=$(rule_pref "fwmark 0x80000/0xff0000 lookup main")
    if [[ -n $mullvad_pref && -n $tailscale_pref ]] && ((mullvad_pref > tailscale_pref)); then
      echo "tailscale-bypass-routing: Mullvad rule $mullvad_pref is behind tailscaled's $tailscale_pref; reconnecting Mullvad" >&2
      ${config.services.mullvad-vpn.package}/bin/mullvad reconnect
    fi
  '';
in
{
  # KDE Connect listens on its transfer ports (all of the phone's ports but the
  # 1716 link) only while a file is moving, so the drift check must not expect
  # them at rest.
  profiles.drift.onDemandTCPPorts = lib.filter (
    port: port != 1716
  ) hostRegistry.main.tailscale.acceptFrom.phone;

  # Build wpa_supplicant without 802.11r fast roaming (FT). NetworkManager adds
  # FT to every WPA profile when the supplicant supports it and has no setting to
  # turn it off. Some networks advertise FT but their access points refuse it
  # (status 55), and the kernel drops the working link before it asks, so each
  # failed roam cuts the connection for seconds. Without FT a roam does the
  # normal full handshake.
  nixpkgs.overlays = [
    (_final: previous: {
      wpa_supplicant = previous.wpa_supplicant.overrideAttrs (old: {
        # The file is read by make, where only `undefine` turns an option off.
        extraConfig = old.extraConfig + ''
          undefine CONFIG_IEEE80211R
        '';
      });
    })
  ];

  networking = {
    networkmanager.enable = true;
    # Required because Mullvad + Tailscale create asymmetric VPN routing on this host.
    # Strict reverse-path filtering drops legitimate tunneled packets in that setup.
    # "loose" keeps a weaker source-reachability check, but relaxes anti-spoofing
    # protection compared with strict mode.
    firewall.checkReversePath = "loose";
    # KDE Connect (home/profiles/phone.nix) listens here too, for the phone over
    # the tailnet only; its port list lives with the ACL in the host registry.
    firewall.interfaces.tailscale0 = {
      allowedTCPPorts = [ 22 ] ++ hostRegistry.main.tailscale.acceptFrom.phone;
      # Adding the PC by IP on the phone starts with a UDP identity packet to
      # 1716; the TCP link follows only after main answers it.
      allowedUDPPorts = [ 1716 ];
    };
    # Point to systemd-resolved stub for split DNS (Tailscale tailnet hostnames)
    nameservers = [ "127.0.0.53" ];

    # Mullvad's killswitch (both the connected-state firewall and lockdown mode)
    # lives in its own nftables table. Its output chain runs at priority filter (0)
    # with policy drop and accepts traffic via two mechanisms: ct mark 0x00000f41
    # (Mullvad's split-tunnel conntrack mark) or oif "wg0-mullvad" (traffic already
    # going through the Mullvad tunnel). Neither applies to packets going to tailscale0,
    # so we run our own chain at priority filter-1 (before Mullvad) to set both the
    # conntrack mark (0x00000f41, accepted by Mullvad's ct-mark rule) and the packet
    # mark (0x6d6f6c65, accepted by Mullvad's policy routing bypass).
    # Setting the conntrack mark also propagates to return traffic via Mullvad's
    # prerouting chain, so inbound tailscale0 packets are accepted by Mullvad's input
    # chain under the same ct mark 0x00000f41 rule.
    #
    # That covers only replies. A connection a peer opens to main (the phone's
    # KDE Connect identity packet, an SSH login) arrives unmarked and Mullvad's
    # input chain drops it, so the prerouting chain marks new tailscale0
    # connections too. This only gets them past Mullvad: nixos-fw still admits
    # just the ports in firewall.interfaces.tailscale0, and Tailscale's ACL
    # still decides which peers may send at all.
    #
    # tailscaled's own UDP (WireGuard to peers, STUN to find this host's
    # endpoint) leaves outside Mullvad, so peers can reach main directly: a
    # Mullvad exit takes no inbound UDP, which left every peer that cannot be
    # reached first (the tablet streaming from Sunshine) on a DERP relay at
    # 400 ms instead of a direct path at 5 ms. The route chain gives the
    # packets of tailscaled's WireGuard socket (its port; WireGuard, disco and
    # STUN all use it) Mullvad's split-tunnel marks, and the new packet mark
    # reroutes them past Mullvad's table to the real interface. The payload is
    # WireGuard end to end, so peers and the STUN servers see the real address
    # and nothing else. Only that socket: tailscaled's other UDP is its DNS
    # forwarder (MagicDNS sends it every lookup, ~.), and matching on its
    # socket mark instead would send those lookups to the upstream resolvers
    # from the real address. Its TCP (the control plane and DERP) stays in the
    # tunnel too, as does all other traffic. Setting a socket mark takes
    # CAP_NET_ADMIN, so no other program can use the bypass by taking the port.
    #
    # The route chain must run after priority mangle, not before it.
    # tailscaled's own iptables rule (ip/ip6 mangle OUTPUT, at mangle) sets the
    # conntrack mark of every new connection to its packet mark & 0xff0000,
    # which wipes 0x00000f41. Mullvad's output chain then rejects the
    # packets, and for IPv4 its masquerade no longer applies either. Flows
    # that existed before tailscaled added the rule keep working, so a direct
    # path dies only when a peer restarts and opens new ones.
    nftables.tables."tailscale-mullvad-compat" = {
      family = "inet";
      content = ''
        chain output {
          type filter hook output priority filter - 1;
          oifname "tailscale0" ct mark set 0x00000f41 meta mark set 0x6d6f6c65
        }
        chain prerouting {
          type filter hook prerouting priority mangle - 1;
          iifname "tailscale0" ct mark set 0x00000f41
        }
        chain tailscaled-udp {
          type route hook output priority mangle + 1;
          meta mark & 0x00ff0000 == 0x00080000 udp sport ${toString config.services.tailscale.port} ct mark set 0x00000f41 meta mark set 0x6d6f6c65
        }
      '';
    };
  };

  services = {
    resolved = {
      enable = true;
      settings.Resolve = {
        DNSSEC = "false"; # Tailscale manages its own trust chain
        # Do not publish main.local on hostile/shared LANs. Tailscale MagicDNS
        # remains the durable host-discovery path and avoids resolved's
        # conflict-renaming loop when another peer already owns main.local.
        LLMNR = "false";
        MulticastDNS = "false";
        # No built-in public resolvers (Cloudflare, Google) for when no link
        # has DNS: then a lookup should fail, not go out on its own.
        FallbackDNS = "";
      };
    };

    tailscale = {
      enable = true;
      openFirewall = true;
      # Stop the client uploading its logs to Tailscale; they are only for
      # Tailscale's support, and carry endpoints and peers.
      extraDaemonFlags = [ "--no-logs-no-support" ];
    };

    mullvad-vpn = {
      enable = true;
      # Block all traffic from early boot until the daemon takes over, as
      # Mullvad ships it for its own packages; lockdown alone starts only with
      # the daemon, after the network is up.
      enableEarlyBootBlocking = true;
      # mullvad-exclude runs a program outside the tunnel and lockdown. Nothing
      # here uses it, so do not ship the way around the kill switch.
      enableExcludeWrapper = false;
    };
  };

  # NetworkManager manages networking; avoid boot blocking on online targets.
  systemd.services = {
    "systemd-networkd-wait-online".enable = lib.mkForce false;
    "NetworkManager-wait-online".enable = lib.mkForce false;

    tailscale-bypass-routing = {
      description = "Keep tailnet traffic off the Mullvad tunnel";
      after = [
        "tailscaled.service"
        "mullvad-daemon.service"
      ];
      wants = [
        "tailscaled.service"
        "mullvad-daemon.service"
      ];
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = tailscaleBypassRules;
      };
    };

    # Best-effort re-assertion when either daemon (re)starts. Trailing `|| true`
    # keeps a discovery failure here from marking tailscaled/mullvad-daemon
    # itself failed (postStart -> ExecStartPost, whose non-zero exit fails the
    # parent unit) — common on a cold-boot race before tailnet is up. The
    # dedicated tailscale-bypass-routing.service is the surface that fails
    # loudly on discovery failure.
    tailscaled.postStart = lib.mkAfter "${tailscaleBypassRules} || true";
    # No ordering between the two daemons: nixpkgs starts tailscaled after
    # network-online.target and mullvad-daemon before it, so "Mullvad after
    # tailscaled" is a cycle, and systemd broke it by dropping tailscaled's
    # start job. Whichever starts second, the rule-order check above
    # (tailscaled's postStart, or tailscale-bypass-routing) reconnects Mullvad
    # if its rules landed behind tailscaled's.
    #
    # Only with tailscale0 already up, as on a later restart of Mullvad: at
    # boot tailscaled waits for this unit (through network-online.target), so
    # the script's wait for the interface could only run out, holding up
    # tailscaled and everything behind it for 5 s.
    mullvad-daemon.postStart = lib.mkAfter ''
      if ${pkgs.iproute2}/bin/ip link show tailscale0 >/dev/null 2>&1; then
        ${tailscaleBypassRules} || true
      fi
    '';

    # The early-boot blocker puts Mullvad's firewall in its blocking state. At
    # boot the daemon replaces that once it starts; run against a live daemon
    # (a switch that adds the unit, or a daemon restart) it would cut the
    # connected tunnel off until the next reconnect. The daemon's management
    # socket in /run exists only once it has run since boot.
    mullvad-early-boot-blocking.unitConfig.ConditionPathExists = "!/run/mullvad-vpn";

    # Tailscale coexistence is handled at the nftables layer: outgoing
    # tailscale0 packets are marked with Mullvad's split-tunnel exclusion
    # mark (0x6d6f6c65) so Mullvad's chain accepts them regardless of
    # connection or lockdown state. Lockdown can therefore be left on as
    # a kill switch for all non-Tailscale traffic.
    mullvad-lockdown = {
      description = "Enable Mullvad lockdown mode (kill switch)";
      after = [ "mullvad-daemon.service" ];
      bindsTo = [ "mullvad-daemon.service" ];
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        for _ in $(${pkgs.coreutils}/bin/seq 1 30); do
          ${config.services.mullvad-vpn.package}/bin/mullvad status >/dev/null 2>&1 && break
          ${pkgs.coreutils}/bin/sleep 1
        done
        ${config.services.mullvad-vpn.package}/bin/mullvad lockdown-mode set on
      '';
    };
  };
}
