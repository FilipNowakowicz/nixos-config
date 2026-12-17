# Host hygiene: disko and impermanence, trusted users, stateVersion, the
# observability footprint, systemd unit and timer behaviour, the nixpkgs pin.
{ lib, self, ... }:
let
  inherit (self)
    mkResult
    require
    formatList
    uniqueSorted
    collectDiskoMountpoints
    ;
in
{
  collectDiskoMountpoints =
    value:
    if builtins.isAttrs value then
      let
        here = lib.optional (builtins.isString (value.mountpoint or null)) value.mountpoint;
        childNames = lib.filter (name: !(lib.hasPrefix "_" name)) (builtins.attrNames value);
      in
      here ++ lib.concatMap (name: collectDiskoMountpoints value.${name}) childNames
    else
      [ ];

  checkImpermanentHostHasDiskoConfig =
    cfg:
    let
      persistence = cfg.environment.persistence or { };
      persistenceRoots = builtins.attrNames persistence;
      activeRoots = lib.filter (
        root:
        let
          rootCfg = persistence.${root};
        in
        (rootCfg.directories or [ ]) != [ ] || (rootCfg.files or [ ]) != [ ]
      ) persistenceRoots;
      diskoMountpoints = uniqueSorted (collectDiskoMountpoints (cfg.disko.devices or { }));
      missingRoots = lib.filter (root: !(builtins.elem root diskoMountpoints)) activeRoots;
    in
    mkResult (missingRoots == [ ]) (
      if missingRoots == [ ] then
        "impermanent host persistence roots have matching disko mountpoints"
      else
        "environment.persistence root(s) missing matching disko mountpoint: ${formatList missingRoots}"
    );

  checkExpectedTrustedUsers =
    expectedUsers: cfg:
    let
      actualUsers = cfg.nix.settings.trusted-users or [ ];
      missingUsers = lib.filter (user: !(builtins.elem user actualUsers)) expectedUsers;
      unexpectedUsers = lib.filter (user: !(builtins.elem user expectedUsers)) actualUsers;
      violations = lib.filter (msg: msg != "") [
        (lib.optionalString (missingUsers != [ ]) "missing trusted users: ${formatList missingUsers}")
        (lib.optionalString (
          unexpectedUsers != [ ]
        ) "unexpected trusted users: ${formatList unexpectedUsers}")
      ];
    in
    {
      passed = violations == [ ];
      message =
        if violations == [ ] then
          "trusted users match expected set"
        else
          lib.concatStringsSep "; " violations;
    };

  # NixOS supplies a non-null release even when no module sets this option.
  stateVersionExplicitlySet = options: {
    name = "system.stateVersion is set explicitly";
    check =
      _:
      let
        explicit = options.system.stateVersion.highestPrio < (lib.mkOptionDefault { }).priority;
      in
      mkResult explicit (
        if explicit then
          "system.stateVersion has an explicit definition"
        else
          "system.stateVersion falls back to the nixpkgs default; set it in the host config"
      );
  };

  observabilityStaysMinimal = {
    name = "registry hosts keep the minimal observability stack";
    check =
      cfg:
      let
        removed = [
          "mimir"
          "tempo"
          "opentelemetry-collector"
        ];
        enabled = lib.filter (name: cfg.services.${name}.enable or false) removed;
      in
      mkResult (enabled == [ ])
        "Removed observability services enabled: ${formatList enabled}. See docs/observability-stack.md#decision-minimal-personal-server-stack; revisiting requires a new reason.";
  };

  obsClientUsesCanonicalUsername = {
    name = "observability client uses canonical ingest username";
    check =
      cfg:
      let
        clientEnabled = cfg.profiles.observability-client.enable or false;
        usernameRaw = lib.attrByPath [
          "profiles"
          "observability"
          "ingestAuth"
          "username"
        ] "telemetry" cfg;
        username = if usernameRaw == null then "telemetry" else usernameRaw;
      in
      require (
        !clientEnabled || username == "telemetry"
      ) "profiles.observability.ingestAuth.username must be 'telemetry', got '${username}'";
  };

  # On a host with both wait-online providers disabled (main),
  # network-online.target never blocks. A Persistent=true timer then fires its
  # missed run the instant the machine resumes, before Wi-Fi/VPN/DNS are back,
  # and a network unit with no probe or retry fails once and stays stale until
  # the next slot (2026-11-14: restic-backups-local, ResticBackupStale).
  # Network units = ordered after/wanting network-online.target, or restic-*.
  # Each must start with a "*-wait-*" ExecStartPre probe or set Restart=on-failure.
  persistentNetworkTimersSurviveResume = {
    name = "persistent network timers wait for connectivity after resume";
    check =
      cfg:
      let
        services = cfg.systemd.services or { };
        waitOnlineDisabled =
          !(services.systemd-networkd-wait-online.enable or true)
          && !(services.NetworkManager-wait-online.enable or true);
        persistentTimers = lib.filterAttrs (
          _: t: (t.enable or true) && (t.timerConfig.Persistent or false)
        ) (cfg.systemd.timers or { });
        unitFor = name: timer: lib.removeSuffix ".service" (timer.timerConfig.Unit or "${name}.service");
        isNetworkUnit =
          name: svc:
          lib.hasPrefix "restic-" name
          || lib.any (t: t == "network-online.target") (
            (svc.after or [ ]) ++ (svc.wants or [ ]) ++ (svc.requires or [ ])
          );
        hasProbe =
          svc:
          let
            pre = lib.toList (svc.serviceConfig.ExecStartPre or [ ]);
          in
          pre != [ ] && lib.hasInfix "-wait-" (baseNameOf (toString (lib.head pre)));
        unprotected = lib.filter (
          unit:
          let
            svc = services.${unit} or { };
          in
          isNetworkUnit unit svc && !(hasProbe svc) && (svc.serviceConfig.Restart or "no") != "on-failure"
        ) (lib.mapAttrsToList unitFor persistentTimers);
      in
      mkResult (!waitOnlineDisabled || unprotected == [ ]) (
        "Persistent-timer network unit(s) with no leading *-wait-* ExecStartPre or Restart=on-failure "
        + "(network-online.target is a no-op here): ${formatList unprotected}"
      );
  };

  # `nixpkgs` is the flake input every host must resolve `nixpkgs` to.
  nixpkgsRegistryPinnedTo = nixpkgs: {
    name = "nixpkgs registry is pinned to the flake input";
    check =
      cfg:
      let
        expected = builtins.toString nixpkgs;
        registry = cfg.nix.registry.nixpkgs or { };
        actual = builtins.toString (registry.flake or "");
        actualTarget = builtins.toString (registry.to.path or "");
        violations = lib.filter (msg: msg != "") [
          (lib.optionalString (
            actual != expected
          ) "nix.registry.nixpkgs.flake must point at the flake input (${expected}), got ${actual}")
          (lib.optionalString (
            actualTarget != expected
          ) "nix.registry.nixpkgs.to.path must resolve to the flake input (${expected}), got ${actualTarget}")
          (lib.optionalString (
            (cfg.nix.nixPath or [ ]) != [ "nixpkgs=flake:nixpkgs" ]
          ) "nix.nixPath must be [ \"nixpkgs=flake:nixpkgs\" ]")
        ];
      in
      mkResult (violations == [ ]) (lib.concatStringsSep "; " violations);
  };

  rollbackRootInitrdToolsAvailable = {
    name = "rollback-root initrd tools are available";
    check =
      cfg:
      let
        rollbackEnabled = cfg.profiles.impermanence.rollbackRoot.enable or false;
        initrdBinNames = map lib.getName (cfg.boot.initrd.systemd.initrdBin or [ ]);
        requiredTools = [
          "btrfs-progs"
          "findutils"
          "gnused"
        ];
        missingTools = lib.filter (tool: !(builtins.elem tool initrdBinNames)) requiredTools;
      in
      mkResult (
        !rollbackEnabled || missingTools == [ ]
      ) "rollback-root.service needs initrdBin package(s): ${lib.concatStringsSep ", " missingTools}";
  };

  # systemd re-owns a unit's StateDirectory/CacheDirectory/LogsDirectory to that
  # unit's user (mode 0700 for nginx since nixpkgs 0bb8272), so another unit
  # writing inside it fails once it lacks CAP_DAC_OVERRIDE: a hardened root
  # tailscale-cert could no longer copy into /var/lib/nginx/certs and the
  # 2026-11-23 homeserver-gcp deploy rolled back with nginx stopped (#585).
  noUnitWritesIntoForeignStateDirectory = {
    name = "no unit lists a writable path inside another unit's StateDirectory";
    check =
      cfg:
      let
        words = v: lib.filter (w: w != "") (lib.concatMap (lib.splitString " ") (lib.toList v));
        managedDirs =
          sc:
          lib.concatLists (
            lib.mapAttrsToList
              (key: base: map (d: "${base}/${builtins.head (lib.splitString ":" d)}") (words (sc.${key} or [ ])))
              {
                StateDirectory = "/var/lib";
                CacheDirectory = "/var/cache";
                LogsDirectory = "/var/log";
              }
          );
        writable =
          sc: map (lib.removePrefix "-") (map (lib.removePrefix "+") (words (sc.ReadWritePaths or [ ])));
        services = lib.mapAttrs (_: svc: svc.serviceConfig or { }) cfg.systemd.services;
        owners = lib.concatLists (
          lib.mapAttrsToList (
            name: sc:
            map (dir: {
              inherit name dir;
            }) (managedDirs sc)
          ) services
        );
        violations = lib.concatLists (
          lib.mapAttrsToList (
            name: sc:
            lib.concatMap (
              path:
              map (o: "${name} writes ${path} inside ${o.name}'s ${o.dir}") (
                lib.filter (o: o.name != name && (path == o.dir || lib.hasPrefix "${o.dir}/" path)) owners
              )
            ) (writable sc)
          ) services
        );
      in
      mkResult (
        violations == [ ]
      ) "Give the writer its own directory outside the owner's managed one: ${formatList violations}";
  };

  # A path unit fails for good once the unit it starts hits its start limit
  # (default: five starts in ten seconds), and nothing starts it again until a
  # reset-failed or reboot. A burst of writes does that to a quick oneshot: on
  # 2026-12-05 the learning miner filed seven candidates in a second, and both
  # agent-learning-review units stayed failed. Every path-triggered unit, system
  # and Home Manager, needs StartLimitIntervalSec = 0; the path unit's own
  # TriggerLimit* still guards against a runaway loop.
  pathTriggeredUnitsHaveNoStartLimit = {
    name = "path-triggered units have no start limit";
    check =
      cfg:
      let
        unlimited = unitConfig: toString (unitConfig.StartLimitIntervalSec or "") == "0";
        # A path unit starts Unit=, or the service of its own name.
        serviceOf = name: unit: lib.removeSuffix ".service" (if unit == null then name else unit);
        system = lib.mapAttrsToList (
          name: path:
          let
            svc = serviceOf name (path.pathConfig.Unit or null);
          in
          lib.optional (
            (path.enable or true) && !unlimited (cfg.systemd.services.${svc}.unitConfig or { })
          ) "${svc}.service"
        ) (cfg.systemd.paths or { });
        user = lib.mapAttrsToList (
          userName: hm:
          lib.mapAttrsToList (
            name: path:
            let
              svc = serviceOf name (path.Path.Unit or null);
            in
            lib.optional (
              !unlimited (hm.systemd.user.services.${svc}.Unit or { })
            ) "${userName}: ${svc}.service"
          ) (hm.systemd.user.paths or { })
        ) (cfg.home-manager.users or { });
        violations = lib.flatten (system ++ user);
      in
      mkResult (violations == [ ])
        "Set StartLimitIntervalSec = 0 on these path-triggered units, or a burst of path events leaves them and their path unit failed: ${formatList violations}";
  };
}
