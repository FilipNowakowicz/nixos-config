# Boot counting on lanzaboote (main): a specialisation sorted first, whose
# boot health check fails, is booted `tries` times; then the base system boots
# and is blessed. Built on lanzaboote's own test image and keys
# (nix/tests/lanzaboote/boot-counting.nix upstream), with this repo's
# boot-assessment module deciding what a good boot is.
{
  nixpkgs,
  system,
  lanzaboote,
}:
let
  pkgs = import nixpkgs { inherit system; };
in
pkgs.testers.runNixOSTest {
  name = "profile-boot-assessment-lanzaboote";
  globalTimeout = 10 * 60;

  nodes.machine = {
    imports = [
      lanzaboote.nixosModules.lanzaboote
      "${lanzaboote}/nix/tests/lanzaboote/common/lanzaboote.nix"
      ../../modules/nixos/profiles/boot-assessment.nix
    ];

    boot.lanzaboote.sortKey = "lanza";
    profiles.bootAssessment = {
      enable = true;
      tries = 2;
      units = [ "systemd-journald.service" ];
    };

    specialisation.bad.configuration =
      { lib, ... }:
      {
        # Sorts before the base entry, so it is the default until it is bad.
        boot.lanzaboote.sortKey = lib.mkForce "aaa-bad";
        systemd.services.broken = {
          wantedBy = [ "multi-user.target" ];
          script = "exit 1";
          serviceConfig.Type = "oneshot";
        };
        profiles.bootAssessment.units = [ "broken.service" ];
      };
  };

  testScript =
    { nodes, ... }:
    let
      orig = nodes.machine.system.build.toplevel;
      bad = nodes.machine.specialisation.bad.configuration.system.build.toplevel;
    in
    (import "${lanzaboote}/nix/tests/lanzaboote/common/image-helper.nix" { inherit (nodes) machine; })
    + ''
      import re

      orig = "${orig}"
      bad = "${bad}"

      def check_current_system(path):
          machine.succeed(f'test "$(readlink -f /run/current-system)" = "{path}"')

      def check_entry(specialisation, tries_left=0, tries_done=0):
          name = "nixos-generation-1"
          if specialisation:
              name += f"-specialisation-{specialisation}"
          name += "-[0-9a-z]{52}"
          if tries_left or tries_done:
              name += rf"\+{tries_left}"
              if tries_done:
                  name += f"-{tries_done}"
          name += r"\.efi"
          files = machine.succeed("ls /boot/EFI/Linux").split()
          assert any(re.fullmatch(name, f) for f in files), f"no {name} in {files}"

      machine.start()
      machine.wait_for_unit("multi-user.target")

      with subtest("the bad specialisation boots first and is not blessed"):
          machine.succeed(
              "test -e /sys/firmware/efi/efivars/LoaderBootCountPath-4a67b082-0a4c-41cf-b6c7-440b29bb8c4f"
          )
          check_current_system(bad)
          machine.wait_until_succeeds("systemctl is-failed boot-health-check.service")
          machine.fail("systemctl is-active boot-complete.target")
          print(machine.succeed("bootctl list"))
          check_entry(None, 2)
          check_entry("bad", 1, 1)
          machine.shutdown()

          machine.start()
          machine.wait_for_unit("multi-user.target")
          check_current_system(bad)
          check_entry("bad", 0, 2)
          machine.shutdown()

      with subtest("once its tries are spent the base system boots and is blessed"):
          machine.start()
          machine.wait_for_unit("multi-user.target")
          check_current_system(orig)
          machine.wait_for_unit("boot-health-check.service")
          machine.wait_for_unit("systemd-bless-boot.service")
          print(machine.succeed("bootctl list"))
          check_entry(None)
          check_entry("bad", 0, 2)
          machine.shutdown()
    '';
}
