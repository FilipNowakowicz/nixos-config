# The freeze sampler's samples survive a forced power-off: after a crash with
# no clean shutdown or manual journal sync, the previous boot's samples are
# still queryable, and they carry command names but never arguments.
{ nixpkgs, system }:
let
  pkgs = import nixpkgs { inherit system; };
in
(import "${nixpkgs}/nixos/lib/testing-python.nix" {
  inherit system pkgs;
}).runTest
  {
    name = "profile-freeze-sampler";

    nodes.machine = {
      imports = [ ../../modules/nixos/profiles/freeze-sampler.nix ];
      virtualisation.memorySize = 1024;
    };

    testScript = ''
      import json

      def samples(boot):
          out = machine.succeed(f"journalctl -b {boot} -t freeze-sampler -o json")
          return [json.loads(line)["MESSAGE"] for line in out.splitlines()]

      machine.wait_for_unit("multi-user.target")

      with subtest("a sample names the busy command and nothing it was given"):
          # A recognisable CPU hog, with an argument that must not be logged.
          machine.succeed("systemd-run --unit=hog -p Type=exec sh -c 'while :; do :; done' secret-arg")
          status, out = machine.execute("systemctl start freeze-sampler.service")
          if status != 0:
              print(machine.execute("journalctl -b -u freeze-sampler.service -o cat")[1])
              raise Exception("freeze-sampler.service failed")
          lines = samples(0)
          print("\n".join(lines))
          cpu = [l for l in lines if l.startswith("cpu%: ")]
          rss = [l for l in lines if l.startswith("rss MiB: ")]
          pressure = [l for l in lines if l.startswith("pressure avg10")]
          assert cpu and rss and pressure, lines
          assert " sh " in cpu[-1] + " ", cpu[-1]
          assert "available" in pressure[-1] and "swap used" in pressure[-1], pressure[-1]
          assert not any("secret-arg" in l for l in lines), lines
          boot_id = machine.succeed("cat /proc/sys/kernel/random/boot_id").strip()

      with subtest("the timer keeps sampling"):
          before = len(samples(0))
          machine.wait_until_succeeds(
              f"test $(journalctl -b 0 -t freeze-sampler -o cat | wc -l) -gt {before}", timeout=90
          )

      with subtest("samples survive a forced power-off"):
          machine.wait_until_succeeds("systemctl show -P ActiveState freeze-sampler.service | grep -qx inactive")
          machine.crash()
          machine.start()
          machine.wait_for_unit("multi-user.target")
          previous = machine.succeed("journalctl --list-boots -o json")
          assert boot_id.replace("-", "") in previous.replace("-", ""), previous
          lines = samples(-1)
          assert any(l.startswith("cpu%: ") for l in lines), lines
    '';
  }
