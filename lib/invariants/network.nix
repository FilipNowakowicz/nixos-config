# Exposure rules: firewall ports per interface, Tailscale flags and state,
# and fail2ban on SSH hosts.
{ lib, self, ... }:
let
  inherit (self)
    require
    requireAll
    formatList
    formatIntList
    uniqueSorted
    firewallPorts
    checkHardenedFail2ban
    ;
in
{
  firewallPorts =
    protocol: rules:
    (rules."allowed${protocol}Ports" or [ ])
    ++ lib.concatMap (r: lib.range r.from r.to) (rules."allowed${protocol}PortRanges" or [ ]);

  checkTCPPortsRestrictedToInterface =
    {
      interface,
      ports,
    }:
    cfg:
    let
      globalPorts = firewallPorts "TCP" cfg.networking.firewall;
      interfaces = cfg.networking.firewall.interfaces or { };
      targetPorts = firewallPorts "TCP" (interfaces.${interface} or { });
      globallyOpen = lib.filter (port: builtins.elem port globalPorts) ports;
      missingOnTarget = lib.filter (port: !(builtins.elem port targetPorts)) ports;
      exposedElsewhere = lib.filterAttrs (
        name: value:
        name != interface && lib.any (port: builtins.elem port (firewallPorts "TCP" value)) ports
      ) interfaces;
      elsewhereMessages = lib.mapAttrsToList (
        name: value:
        let
          offending = lib.filter (port: builtins.elem port (firewallPorts "TCP" value)) ports;
        in
        "${name} (${formatIntList offending})"
      ) exposedElsewhere;
    in
    requireAll [
      (require (globallyOpen == [ ]) "ports must not be globally open: ${formatIntList globallyOpen}")
      (require (missingOnTarget == [ ])
        "networking.firewall.interfaces.${interface}.allowedTCPPorts must include: ${formatIntList missingOnTarget}"
      )
      (require (
        elsewhereMessages == [ ]
      ) "ports must not be exposed on non-${interface} interfaces: ${formatList elsewhereMessages}")
    ];

  # The tailnet ACL (lib/acl.nix) is generated from each host's
  # tailscale.acceptFrom registry entry; the host's own tailscale0 firewall
  # is hand-maintained separately. Keep the two in sync: every port a host
  # actually opens on tailscale0 must be one the ACL admits, and the ACL
  # should not admit ports the host firewall never opens (a port the ACL
  # allows but the firewall drops is dead policy).
  tailscale0FirewallPortsMatchAcceptFrom =
    hostMeta: cfg:
    let
      acceptFrom = hostMeta.tailscale.acceptFrom or { };
      acceptFromPorts = uniqueSorted (builtins.concatLists (builtins.attrValues acceptFrom));
      tsInterface = cfg.networking.firewall.interfaces.tailscale0 or { };
      openedPorts = uniqueSorted ((firewallPorts "TCP" tsInterface) ++ (firewallPorts "UDP" tsInterface));
      missingFromFirewall = lib.filter (p: !(builtins.elem p openedPorts)) acceptFromPorts;
      missingFromAcceptFrom = lib.filter (p: !(builtins.elem p acceptFromPorts)) openedPorts;
    in
    requireAll [
      (require (missingFromFirewall == [ ])
        "tailscale.acceptFrom admits port(s) not opened on tailscale0: ${formatIntList missingFromFirewall}"
      )
      (require (missingFromAcceptFrom == [ ])
        "tailscale0 opens port(s) not admitted by tailscale.acceptFrom: ${formatIntList missingFromAcceptFrom}"
      )
    ];

  # The ACL auto-approves `exitNodeCanProvide` hosts as exit nodes, so the
  # host side must match: an exit-node host advertises and forwards, every
  # other host advertises nothing, and no host picks an exit node itself
  # (`--exit-node=`), which would route that host's traffic by default. Exit
  # traffic is forwarded, never delivered to the host, so the tailscale0 INPUT
  # ports checked above stay tied to acceptFrom alone.
  tailscaleExitNodeMatchesRegistry =
    hostMeta: cfg:
    let
      ts = cfg.services.tailscale;
      flags = (ts.extraUpFlags or [ ]) ++ (ts.extraSetFlags or [ ]);
      provides = hostMeta.tailscale.exitNodeCanProvide or false;
      advertises = builtins.elem "--advertise-exit-node" flags;
      selectsExitNode = lib.any (flag: flag == "--exit-node" || lib.hasPrefix "--exit-node=" flag) flags;
      forwards = builtins.elem ts.useRoutingFeatures [
        "server"
        "both"
      ];
    in
    requireAll [
      (require (
        provides -> advertises
      ) "exitNodeCanProvide needs --advertise-exit-node in services.tailscale.extraSetFlags")
      (require (
        provides -> forwards
      ) "exitNodeCanProvide needs services.tailscale.useRoutingFeatures = \"server\" (IP forwarding)")
      (require (
        provides -> !(cfg.networking.firewall.filterForward or false)
      ) "exitNodeCanProvide needs networking.firewall.filterForward off, or exit traffic is dropped")
      (require (
        advertises -> provides
      ) "--advertise-exit-node needs tailscale.exitNodeCanProvide in lib/hosts.nix")
      (require (!selectsExitNode) "--exit-node must not be set: devices opt in from their client")
    ];

  checkHardenedFail2ban =
    cfg:
    let
      fail2ban = cfg.services.fail2ban or { };
      bantimeIncrement = fail2ban."bantime-increment" or { };
    in
    requireAll [
      (require (fail2ban.enable or false) "services.fail2ban.enable must be true")
      (require ((fail2ban.maxretry or 0) <= 3) "services.fail2ban.maxretry must be <= 3")
      (require ((fail2ban.bantime or null) == "30m") "services.fail2ban.bantime must be \"30m\"")
      (require (bantimeIncrement.enable or false
      ) "services.fail2ban.bantime-increment.enable must be true")
      (require (
        (bantimeIncrement.maxtime or null) != null
      ) "services.fail2ban.bantime-increment.maxtime must be set")
    ];

  # A host that joins the tailnet headlessly via an auth key runs `tailscale up`
  # at every boot through tailscaled-autoconnect. Without --reset, drifted
  # persisted prefs make that `up` abort ("changing settings via 'tailscale up'
  # requires mentioning all non-default flags"), so the node never joins and a
  # tailnet-only-SSH/DNS host goes dark (2026-06-21 homeserver-gcp outage; the
  # same wedge latent on gcp-builder/gcp-agent until they too set --reset).
  # Interactive hosts (no authKeyFile) never autoconnect and are exempt.
  tailscaleAutoconnectNormalizesPrefs = {
    name = "tailscale auth-key autoconnect normalizes prefs with --reset";
    check =
      cfg:
      let
        ts = cfg.services.tailscale;
        autoconnect = (ts.enable or false) && (ts.authKeyFile or null) != null;
        hasReset = builtins.elem "--reset" (ts.extraUpFlags or [ ]);
      in
      require (!autoconnect || hasReset)
        "services.tailscale.extraUpFlags must contain \"--reset\" on auth-key autoconnect hosts so boot-time `tailscale up` normalizes prefs and cannot self-wedge on pref drift";
  };

  sshHostsEnforceHardenedFail2ban = {
    name = "SSH hosts enforce hardened fail2ban";
    check = cfg: if !cfg.services.openssh.enable then true else checkHardenedFail2ban cfg;
  };

  # An impermanent host that loses /var/lib/tailscale re-registers a new node
  # identity on every boot (new IP, orphaned device, ACL tags lost).
  tailscaleStateIsPersisted = {
    name = "impermanent tailscale hosts persist /var/lib/tailscale";
    check =
      cfg:
      let
        dirs = map (d: if builtins.isAttrs d then d.directory else d) (
          lib.concatMap (p: p.directories or [ ]) (lib.attrValues (cfg.environment.persistence or { }))
        );
      in
      require (
        !(cfg.profiles.impermanence.rollbackRoot.enable or false)
        || !cfg.services.tailscale.enable
        || builtins.elem "/var/lib/tailscale" dirs
      ) "/var/lib/tailscale must be persisted on impermanent hosts that run Tailscale";
  };
}
