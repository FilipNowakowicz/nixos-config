# Rules that read the host registry (lib/hosts.nix) and .sops.yaml: recipients,
# deploy targets, tailnet DNS grants, and the per-host registry assertions.
{
  lib,
  pkgs,
  self,
  ...
}:
let
  inherit (self)
    mkResult
    require
    formatList
    uniqueSorted
    activeSopsHostNames
    sopsHostNamesFromYaml
    checkSopsRecipientParity
    checkDeployTargetsHaveTailnetAddresses
    adguardDnsPort
    tailscale0FirewallPortsMatchAcceptFrom
    tailscaleExitNodeMatchesRegistry
    deployTargetBaseAccessAssertions
    deployTargetSopsAssertions
    ;
  hostRegistryLib = import ../host-registry.nix;

  hasResticBackup =
    backupName: cfg:
    builtins.hasAttr backupName cfg.services.restic.backups
    && (
      let
        backup = cfg.services.restic.backups.${backupName};
      in
      (backup.paths or [ ]) != [ ]
      && (
        (backup ? repository && backup.repository != null)
        || (backup ? repositoryFile && backup.repositoryFile != null)
      )
    );
in
{
  activeSopsHostNames =
    hostRegistry:
    uniqueSorted (
      lib.attrNames (
        lib.filterAttrs (
          _: hostMeta: (hostMeta.status or null) == "active" && (hostMeta.sops or true)
        ) hostRegistry
      )
    );

  sopsHostNamesFromYaml =
    yaml:
    let
      lines = lib.splitString "\n" yaml;
      hostRuleForLine =
        line:
        let
          match = builtins.match ".*path_regex: \\^?hosts/([^/]+)/secrets/.*" line;
        in
        if match == null then [ ] else match;
      hostKeyForLine =
        line:
        let
          match = builtins.match ".*&([A-Za-z0-9_-]+)_host .*" line;
        in
        if match == null then [ ] else map (lib.replaceStrings [ "_" ] [ "-" ]) match;
      hostRefForLine =
        line:
        let
          match = builtins.match "[[:space:]]*-[[:space:]]*\\*([A-Za-z0-9_-]+)_host[[:space:]]*" line;
        in
        if match == null then [ ] else map (lib.replaceStrings [ "_" ] [ "-" ]) match;
    in
    {
      rules = uniqueSorted (lib.concatMap hostRuleForLine lines);
      keys = uniqueSorted (lib.concatMap hostKeyForLine lines);
      # Hosts whose key anchor is actually listed as a recipient (`- *name_host`).
      refs = uniqueSorted (lib.concatMap hostRefForLine lines);
    };

  checkSopsRecipientParity =
    hostRegistry: sopsYaml:
    let
      expectedHosts = activeSopsHostNames hostRegistry;
      sopsHosts = sopsHostNamesFromYaml sopsYaml;
      missingRules = lib.filter (host: !(builtins.elem host sopsHosts.rules)) expectedHosts;
      staleRules = lib.filter (host: !(builtins.elem host expectedHosts)) sopsHosts.rules;
      missingKeys = lib.filter (host: !(builtins.elem host sopsHosts.keys)) expectedHosts;
      staleKeys = lib.filter (host: !(builtins.elem host expectedHosts)) sopsHosts.keys;
      unreferencedKeys = lib.filter (
        host: builtins.elem host sopsHosts.keys && !(builtins.elem host sopsHosts.refs)
      ) expectedHosts;
      violations = lib.filter (msg: msg != "") [
        (lib.optionalString (
          missingRules != [ ]
        ) ".sops.yaml missing host secret rule(s): ${formatList missingRules}")
        (lib.optionalString (
          staleRules != [ ]
        ) ".sops.yaml has stale host secret rule(s): ${formatList staleRules}")
        (lib.optionalString (
          missingKeys != [ ]
        ) ".sops.yaml missing host recipient key(s): ${formatList missingKeys}")
        (lib.optionalString (
          staleKeys != [ ]
        ) ".sops.yaml has stale host recipient key(s): ${formatList staleKeys}")
        (lib.optionalString (
          unreferencedKeys != [ ]
        ) ".sops.yaml defines but never lists host recipient key(s): ${formatList unreferencedKeys}")
      ];
    in
    mkResult (violations == [ ]) (
      if violations == [ ] then
        "SOPS host recipients match active host registry"
      else
        lib.concatStringsSep "; " violations
    );

  checkDeployTargetsHaveTailnetAddresses =
    hostRegistry:
    let
      offenders = lib.attrNames (
        lib.filterAttrs (
          _: hostMeta: (hostMeta ? deploy) && !(hostMeta ? tailnetFQDN || hostMeta ? tailscale)
        ) hostRegistry
      );
    in
    mkResult (offenders == [ ]) (
      if offenders == [ ] then
        "deploy targets have tailnet metadata"
      else
        "deploy target(s) missing tailnetFQDN or tailscale metadata: ${formatList offenders}"
    );

  # AdGuard on the registry's `dnsServer` host is the tailnet-wide global DNS
  # nameserver, so any tailnet host whose tag is not admitted to it on port 53
  # has NO working external resolver — name resolution times out silently. This
  # recurred twice (gcp-agent, then gcp-builder, whose offloaded builds stalled
  # on cache.nixos.org). Guard against a third recurrence: every tag declared by
  # an active host in the registry must appear in the DNS server's
  # tailscale.acceptFrom with port 53, except the DNS server's own tag: that
  # host *is* the AdGuard host and resolves locally, so it neither needs nor
  # grants itself a :53 inbound rule.
  adguardDnsPort = 53;

  checkTailnetTagsHaveAdguardDnsGrant =
    hostRegistry:
    let
      dnsServerName = hostRegistryLib.dnsServerName hostRegistry;
      dnsServer = hostRegistry.${dnsServerName};
      adguardDnsGrantExemptTags = [ dnsServer.tailscale.tag ];
      acceptFrom = dnsServer.tailscale.acceptFrom or { };
      tagGranted = tag: builtins.elem adguardDnsPort (acceptFrom.${tag} or [ ]);
      declaredTags = uniqueSorted (
        lib.concatMap (
          hostMeta:
          lib.optional (
            (hostMeta.status or null) == "active" && (hostMeta.tailscale.tag or null) != null
          ) hostMeta.tailscale.tag
        ) (builtins.attrValues hostRegistry)
      );
      missing = lib.filter (
        tag: !(builtins.elem tag adguardDnsGrantExemptTags) && !(tagGranted tag)
      ) declaredTags;
    in
    mkResult (missing == [ ]) (
      if missing == [ ] then
        "every active tailnet tag is admitted to AdGuard DNS (port ${toString adguardDnsPort}) or explicitly exempt"
      else
        "tailnet tag(s) missing AdGuard DNS (port ${toString adguardDnsPort}) grant in ${dnsServerName}.tailscale.acceptFrom: ${formatList missing}"
    );

  # Fleet-wide registry policy, checked once by `invariants-registry-security`
  # rather than per host.
  registrySecurityAssertions =
    {
      hostRegistry,
      sopsYaml,
      tailnetAcl,
    }:
    [
      {
        name = "SOPS recipients match active host registry";
        check = _: checkSopsRecipientParity hostRegistry sopsYaml;
      }
      {
        # Their checks share one daily B2 download cap (lib/backup-check.nix).
        name = "backup hosts check their repositories on different days";
        check =
          _:
          let
            backupCheck = import ../backup-check.nix;
            backedUp = lib.filterAttrs (_: m: (m.status or null) == "active" && m ? backup) hostRegistry;
            byDay = lib.groupBy (name: backupCheck.dayFor backedUp.${name}) (builtins.attrNames backedUp);
            shared = lib.filterAttrs (_: names: builtins.length names > 1) byDay;
          in
          mkResult (shared == { }) "hosts share a restic check day: ${builtins.toJSON shared}";
      }
      {
        name = "deploy targets have tailnet addresses";
        check = _: checkDeployTargetsHaveTailnetAddresses hostRegistry;
      }
      {
        name = "deploy-rs never connects as root";
        check =
          _:
          let
            rootTargets = builtins.attrNames (
              lib.filterAttrs (_: m: (m.deploy.sshUser or null) == "root") hostRegistry
            );
          in
          mkResult (rootTargets == [ ]) "deploy.sshUser must not be root: ${builtins.toJSON rootTargets}";
      }
      {
        # Reviewed tailnet grants (srcTag->dstTag:port), plus who may use an
        # exit node (src->autogroup:internet) and which tags auto-approve as
        # exit nodes (the rendered ACL). Any widening or removal of an
        # acceptFrom entry or exit-node grant changes the ACL; update this
        # list deliberately.
        name = "tailnet grants match the reviewed set";
        check =
          _:
          let
            internetRules = lib.filter (rule: builtins.elem "autogroup:internet:*" rule.dst) tailnetAcl.acls;
            actual = lib.sort builtins.lessThan (
              lib.unique (
                lib.concatLists (
                  lib.mapAttrsToList (
                    _: m:
                    lib.concatLists (
                      lib.mapAttrsToList (src: ports: map (p: "${src}->${m.tailscale.tag}:${toString p}") ports) (
                        m.tailscale.acceptFrom or { }
                      )
                    )
                  ) (lib.filterAttrs (_: m: m ? tailscale) hostRegistry)
                )
                ++ lib.concatMap (rule: map (src: "${src}->autogroup:internet") rule.src) internetRules
                ++ map (tag: "exit-node-approver:${tag}") (tailnetAcl.autoApprovers.exitNode or [ ])
              )
            );
            # KDE Connect: link port 1716 plus the 1739-1764 transfer range.
            phoneKdeConnect = map (p: "phone->workstation:${toString p}") (
              [ 1716 ] ++ builtins.genList (i: 1739 + i) 26
            );
            reviewed = lib.sort builtins.lessThan (
              phoneKdeConnect
              ++ [
                # Opt-in exit node on homeserver-gcp (#629), usable only by
                # the owner's devices (the phone first of all); CI and the
                # builder get none.
                "autogroup:admin->autogroup:internet"
                "exit-node-approver:tag:server"
                "tag:phone->autogroup:internet"
                "tag:workstation->autogroup:internet"
                "builder->server:53"
                # Self-hosted ntfy (#630): the owner's workstation and phone
                # subscribe, and the builder publishes.
                "builder->server:2586"
                "phone->server:2586"
                "workstation->server:2586"
                # fintrack's overview page (personal finances) and the phone's
                # usage record uploads: the owner's workstation and phone only.
                "phone->server:8444"
                "workstation->server:8444"
                "ci->server:22"
                "ci-builder->builder:22"
                "workstation->builder:22"
                "workstation->server:22"
                "workstation->server:3001"
                "workstation->server:443"
                "workstation->server:53"
                # Fleet attic binary cache on homeserver-gcp (#631): the builder
                # pushes and substitutes, main substitutes. CI has no grant.
                "builder->server:8443"
                "workstation->server:8443"
                "workstation->workstation:22"
              ]
              # Moonlight on the tablet streaming main's desktop from Sunshine.
              ++ map (p: "tablet->workstation:${toString p}") [
                47984
                47989
                47998
                47999
                48000
                48002
                48010
              ]
            );
          in
          mkResult (
            actual == reviewed
          ) "tailnet grants differ from the reviewed set: ${builtins.toJSON actual}";
      }
      {
        # An exit node is something a device picks in its own client. No host
        # selects one declaratively (main also runs Mullvad, whose routing an
        # exit node would fight).
        name = "no host selects an exit node by default";
        check =
          _:
          let
            selecting = builtins.attrNames (
              lib.filterAttrs (_: m: (m.tailscale or { }) ? exitNodeUse) hostRegistry
            );
          in
          mkResult (
            selecting == [ ]
          ) "tailscale.exitNodeUse is set on ${builtins.toJSON selecting}; exit nodes stay opt-in per device";
      }
    ];

  deployTargetBaseAccessAssertions = [
    {
      name = "passwordless sudo enabled";
      check =
        cfg:
        require (!cfg.security.sudo.wheelNeedsPassword)
          "security.sudo.wheelNeedsPassword must be false (deploy-rs needs passwordless sudo; access is SSH-key-only over Tailscale)";
    }
    {
      name = "firewall enabled";
      check = cfg: require cfg.networking.firewall.enable "networking.firewall.enable must be true";
    }
  ];

  deployTargetSopsAssertions = [
    {
      name = "sops uses SSH host key for decryption";
      check =
        cfg:
        require (
          cfg.sops.age.sshKeyPaths != [ ]
        ) "sops.age.sshKeyPaths must contain at least one SSH host key path";
    }
  ];

  deployTargetAccessAssertions = deployTargetBaseAccessAssertions ++ deployTargetSopsAssertions;

  mkSopsBootstrapCheck =
    hostName: secretsDir:
    let
      hasKey = builtins.pathExists (secretsDir + "/ssh_host_ed25519_key.enc");
      hasPub = builtins.pathExists (secretsDir + "/ssh_host_ed25519_key.pub.enc");
    in
    if hasKey && hasPub then
      # An empty or truncated file (a failed `sops -e > out.enc`) exists but is
      # useless; require non-empty sops-encrypted content. No key material needed.
      pkgs.runCommand "${hostName}-sops-bootstrap-check" { } ''
        for f in ${secretsDir + "/ssh_host_ed25519_key.enc"} ${
          secretsDir + "/ssh_host_ed25519_key.pub.enc"
        }; do
          if [ ! -s "$f" ] || ! grep -q 'ENC\[' "$f"; then
            echo "${hostName} sops bootstrap: empty or non-sops file: $f" >&2
            exit 1
          fi
        done
        touch $out
      ''
    else
      pkgs.runCommand "${hostName}-sops-bootstrap-check" { } ''
        echo "${hostName} sops bootstrap incomplete — missing pre-baked host key files:"
        ${lib.optionalString (!hasKey) ''echo "  hosts/${hostName}/secrets/ssh_host_ed25519_key.enc"''}
        ${lib.optionalString (!hasPub) ''echo "  hosts/${hostName}/secrets/ssh_host_ed25519_key.pub.enc"''}
        exit 1
      '';

  # deploy-rs logs in as deploy.sshUser, and gce-server makes the primary user
  # the deploy account (wheel, trusted, key-only), so a rename of either alone
  # would only fail at deploy time. Kept out of mkRegistryAssertions, which the
  # public inventory also runs on hosts without profiles.primaryUser.
  deployUserIsPrimaryUser = hostMeta: {
    name = "deploy.sshUser is the primary user";
    check =
      cfg:
      require (cfg.profiles.primaryUser == hostMeta.deploy.sshUser)
        "registry deploy.sshUser (${hostMeta.deploy.sshUser}) must equal profiles.primaryUser (${cfg.profiles.primaryUser})";
  };

  mkRegistryAssertions =
    hostName: hostMeta:
    [
      {
        name = "networking.hostName matches registry key";
        check = cfg: cfg.networking.hostName == hostName;
      }
    ]
    ++ lib.optionals (hostMeta ? deploy) [
      {
        name = "deployable hosts enable OpenSSH";
        check = cfg: cfg.services.openssh.enable;
      }
    ]
    ++ lib.optionals (hostMeta ? backup) [
      {
        name = "backup metadata configures Restic backup target";
        check = hasResticBackup (hostMeta.backup.name or "local");
      }
      {
        # See retryLock in lib/backup-check.nix (2026-12-03 lock race on main).
        name = "restic check runs after the backup and both wait for the lock";
        check =
          cfg:
          let
            backupName = hostMeta.backup.name or "local";
            backupUnit = "restic-backups-${backupName}";
            checkSvc = cfg.systemd.services."restic-check-${backupName}" or { };
            backupArgs = cfg.services.restic.backups.${backupName}.extraBackupArgs or [ ];
          in
          # Only a host with a check job can race; a bare restic.backups job has
          # nothing to collide with.
          checkSvc == { }
          ||
            lib.elem "${backupUnit}.service" (checkSvc.after or [ ])
            && lib.hasInfix "--retry-lock" (toString (checkSvc.serviceConfig.ExecStart or ""))
            && lib.any (lib.hasPrefix "--retry-lock") backupArgs;
      }
    ]
    ++ lib.optionals ((hostMeta ? tailscale) || (hostMeta ? tailnetFQDN)) [
      {
        name = "tailnet metadata enables Tailscale";
        check = cfg: cfg.services.tailscale.enable;
      }
      {
        name = "tailscale exit-node flags match registry";
        check = tailscaleExitNodeMatchesRegistry hostMeta;
      }
    ]
    ++ lib.optionals (hostMeta.tailscale.acceptFrom or null != null) [
      {
        name = "tailscale0 firewall ports match registry acceptFrom";
        check = tailscale0FirewallPortsMatchAcceptFrom hostMeta;
      }
    ];
}
