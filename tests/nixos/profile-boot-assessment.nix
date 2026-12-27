# Boot counting on systemd-boot (gcp-builder, homeserver-gcp): a generation
# whose boot health check fails is booted `tries` times and then skipped for
# the previous one, which is blessed; and the last blessed generation stays
# bootable through a garbage collection that deletes its profile link.
# Modelled on nixpkgs' nixos/tests/systemd-boot.nix boot counting test.
{ nixpkgs, system }:
let
  pkgs = import nixpkgs { inherit system; };
  inherit (nixpkgs) lib;

  base =
    { pkgs, ... }:
    {
      imports = [ ../../modules/nixos/profiles/boot-assessment.nix ];

      virtualisation = {
        useBootLoader = true;
        useEFIBoot = true;
      };
      boot.loader = {
        systemd-boot.enable = true;
        efi.canTouchEfiVariables = true;
        # Four boots, with nobody at the menu.
        timeout = 0;
      };
      system.switch.enable = true;
      nix.enable = true;
      environment.systemPackages = [ pkgs.efibootmgr ];
      # Persist machine-id across reboots (a non-zero one, or dbus-broker
      # refuses to start).
      environment.etc."machine-id".text = "1234567890abcdef1234567890abcdef\n";

      profiles.bootAssessment = {
        enable = true;
        tries = 2;
        units = [ "systemd-journald.service" ];
        checks.store = "test -d /nix/store";
      };
    };
in
(import "${nixpkgs}/nixos/lib/testing-python.nix" {
  inherit system pkgs;
}).runTest
  {
    name = "profile-boot-assessment";

    defaults.nixpkgs.overlays = [ (import ../lib/vm-disk-image-overlay.nix) ];

    # The bad and good generations are variants of the one machine, not nodes of
    # their own: the driver would build an unused 2 GB boot disk for each.
    nodes.machine =
      { config, extendModules, ... }:
      let
        generation =
          module:
          (extendModules {
            modules = [
              module
              { system.extraDependencies = lib.mkForce [ ]; }
            ];
          }).config.system.build.toplevel;
      in
      {
        imports = [ base ];
        system = {
          build = {
            # A unit the health check requires fails, so this boot is never good.
            bad = generation {
              systemd.services.broken = {
                wantedBy = [ "multi-user.target" ];
                script = "exit 1";
                serviceConfig.Type = "oneshot";
              };
              profiles.bootAssessment.units = [ "broken.service" ];
            };
            good = generation { environment.systemPackages = [ pkgs.hello ]; };
          };
          extraDependencies = [
            config.system.build.bad
            config.system.build.good
          ];
        };
      };

    testScript =
      { nodes, ... }:
      ''
        orig = "${nodes.machine.system.build.toplevel}"
        bad = "${nodes.machine.system.build.bad}"
        good = "${nodes.machine.system.build.good}"
        record = "/nix/var/nix/gcroots/boot-assessment"

        def check_current_system(path):
            machine.succeed(f'test "$(readlink -f /run/current-system)" = "{path}"')

        def entry(generation, tries_left=0, tries_done=0):
            """The loader entry of a generation, asserting its boot counter."""
            conf = machine.succeed(
                f"grep -l --line-regexp --fixed-strings 'version {generation}' /boot/loader/entries/nixos-*.conf"
            ).split()
            assert len(conf) == 1, conf
            suffix = ""
            if tries_left or tries_done:
                suffix = f"+{tries_left}"
                if tries_done:
                    suffix += f"-{tries_done}"
            assert conf[0].endswith(f"{suffix}.conf"), f"{conf[0]} should end in {suffix}.conf"
            return conf[0]

        def recorded():
            return machine.succeed(f"ls {record} | grep -- '-link$'").strip()

        machine.start(allow_reboot=True)

        with subtest("a good boot is checked, blessed and recorded"):
            machine.succeed(
                "test -e /sys/firmware/efi/efivars/LoaderBootCountPath-4a67b082-0a4c-41cf-b6c7-440b29bb8c4f"
            )
            machine.wait_for_unit("boot-health-check.service")
            machine.wait_for_unit("systemd-bless-boot.service")
            machine.wait_for_unit("boot-record-blessed.service")
            entry(1)
            check_current_system(orig)
            assert recorded() == "system-1-link", recorded()
            machine.succeed(f'test "$(readlink -f {record}/system)" = "{orig}"')

        with subtest("a new entry gets the configured tries"):
            machine.succeed(f"nix-env -p /nix/var/nix/profiles/system --set {bad}")
            machine.succeed(f"{bad}/bin/switch-to-configuration boot")
            entry(1)
            entry(2, 2)

        with subtest("a failing health check leaves the boot unblessed"):
            machine.reboot()
            machine.wait_for_unit("multi-user.target")
            check_current_system(bad)
            machine.wait_until_succeeds("systemctl is-failed boot-health-check.service")
            out = machine.succeed("journalctl -b -u boot-health-check.service -o cat")
            assert "broken.service is failed" in out, out
            machine.fail("systemctl is-active boot-complete.target")
            entry(2, 1, 1)
            assert recorded() == "system-1-link", recorded()

            machine.reboot()
            machine.wait_for_unit("multi-user.target")
            check_current_system(bad)
            entry(2, 0, 2)

        with subtest("once its tries are spent the previous generation boots"):
            machine.reboot()
            machine.wait_for_unit("multi-user.target")
            check_current_system(orig)
            machine.wait_for_unit("boot-record-blessed.service")
            entry(1)
            entry(2, 0, 2)
            assert recorded() == "system-1-link", recorded()

        with subtest("garbage collection keeps the last good boot bootable"):
            machine.succeed(f"nix-env -p /nix/var/nix/profiles/system --set {good}")
            machine.succeed(f"{good}/bin/switch-to-configuration boot")
            machine.succeed("nix-collect-garbage -d")
            # The path unit puts the deleted link back.
            machine.wait_until_succeeds("test -L /nix/var/nix/profiles/system-1-link")
            machine.succeed(f'test "$(readlink -f /nix/var/nix/profiles/system-1-link)" = "{orig}"')
            machine.succeed(f"nix-store --check-validity {orig}")
            roots = machine.succeed(f"nix-store --gc --print-roots | grep -F -- '{orig}' || true")
            assert f"{record}/system-1-link" in roots, roots
            machine.fail("test -e /nix/var/nix/profiles/system-2-link")
            machine.succeed(f"{good}/bin/switch-to-configuration boot")
            print(machine.succeed("bootctl list"))
            entry(1)
            entry(3, 2)
            machine.fail("grep -l --line-regexp 'version 2' /boot/loader/entries/nixos-*.conf")
      '';
  }
