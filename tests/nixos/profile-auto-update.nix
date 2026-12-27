# nixos-auto-update (modules/nixos/profiles/auto-update) against a local
# upstream repository. A VM cannot evaluate a whole flake, so each commit
# names one of this machine's specialisations in a `system` file and the
# build step reads it; everything after the build is the real path: holds,
# gating, nixos-activate, the health check and the rollback.
{ nixpkgs, system }:
let
  pkgs = import nixpkgs { inherit system; };
  inherit (pkgs) lib;

  fakeBuild = pkgs.writeShellScript "fake-build" ''
    set -euo pipefail
    path=$(${pkgs.git}/bin/git -C "$1" show "$2:system")
    ${pkgs.coreutils}/bin/readlink -f "$path"
  '';
in
(import "${nixpkgs}/nixos/lib/testing-python.nix" {
  inherit system pkgs;
}).runTest
  {
    name = "profile-auto-update";

    nodes.machine =
      { lib, pkgs, ... }:
      {
        imports = [ ../../modules/nixos/profiles/auto-update ];

        users.users.alice = {
          isNormalUser = true;
          password = "foobar";
        };
        environment.systemPackages = [ pkgs.git ];

        profiles.autoUpdate = {
          enable = true;
          repository = "/var/lib/upstream.git";
          user = "alice";
          activityLogDir = "/var/lib/activity";
          idleMinutes = 1;
          settleSeconds = 2;
          buildCommand = fakeBuild;
          powerSupplyDir = "/run/power";
          healthChecks.marker = "test -e /etc/healthy";
          ntfy = {
            url = "http://127.0.0.1:2586/fleet";
            tokenFile = "/etc/ntfy-token";
          };
        };
        services.ntfy-sh = {
          enable = true;
          settings = {
            base-url = "http://127.0.0.1:2586";
            listen-http = "127.0.0.1:2586";
            auth-file = ""; # no users, so any token may post
          };
        };
        # The test decides when it runs.
        systemd.timers.nixos-auto-update.wantedBy = lib.mkForce [ ];

        environment.etc = {
          healthy.text = "";
          ntfy-token.text = "tk_test";
          version.text = lib.mkDefault "1";
        };
        specialisation = {
          v2.configuration.environment.etc.version.text = "2";
          v3.configuration.environment.etc.version.text = "3";
          v4.configuration.environment.etc.version.text = "4";
          # A new unit that fails as it starts.
          broken.configuration = {
            environment.etc.version.text = "broken";
            systemd.services.breaks = {
              wantedBy = [ "multi-user.target" ];
              serviceConfig = {
                Type = "oneshot";
                ExecStart = "${pkgs.coreutils}/bin/false";
              };
            };
          };
          # Healthy units, but a health check that stops passing.
          unhealthy.configuration = {
            environment.etc.version.text = "unhealthy";
            environment.etc.healthy.enable = false;
          };
          # What `nixos-switch-main` from a dirty checkout produces.
          dirty.configuration = {
            environment.etc.version.text = "dirty";
            system.configurationRevision = "abc1234-dirty";
          };
        };
      };

    testScript =
      { nodes, ... }:
      let
        toplevel = nodes.machine.system.build.toplevel;
        activate = lib.getExe (
          import ../../modules/nixos/profiles/auto-update/activate.nix { inherit pkgs; }
        );
      in
      ''
        def spec(name):
            return machine.succeed(f"readlink -f ${toplevel}/specialisation/{name}").strip()

        def version():
            return machine.succeed("cat /etc/version").strip()

        def staged():
            return machine.succeed("readlink -f /nix/var/nix/profiles/system").strip()

        def publish(name, message):
            path = spec(name) if name != "base" else "${toplevel}"
            machine.succeed(
                f"cd /root/work && echo {path} > system && git add system"
                f" && git commit -qm '{message}' && git push -q origin HEAD:main"
            )

        def run():
            machine.succeed("systemctl start nixos-auto-update.service")

        def journal():
            return machine.succeed("journalctl -u nixos-auto-update --no-pager -o cat")

        def present():
            machine.succeed(
                "echo '{\"t\": '$(date +%s)', \"kind\": \"presence\", \"state\": \"active\"}'"
                " >> /var/lib/activity/events-2026-12.jsonl"
            )

        def away():
            machine.succeed(
                "echo '{\"t\": '$(($(date +%s) - 120))', \"kind\": \"presence\", \"state\": \"idle\"}'"
                " >> /var/lib/activity/events-2026-12.jsonl"
            )

        machine.wait_for_unit("multi-user.target")
        machine.succeed(
            "git config --global user.name test && git config --global user.email test@example.org",
            "git init -q --bare -b main /var/lib/upstream.git",
            "git init -q -b main /root/work && git -C /root/work remote add origin /var/lib/upstream.git",
            "mkdir -p /var/lib/activity /run/power",
        )
        publish("v2", "Second version (#2)")

        with subtest("a system with no known commit is held until released"):
            run()
            assert version() == "1", version()
            assert "no recorded commit" in machine.succeed("nixos-auto-update status")
            machine.succeed("nixos-auto-update release")

        with subtest("an update applies live when no one is logged in, on AC"):
            run()
            assert version() == "2", version()
            assert staged() == spec("v2")
            assert "machine updated" in journal(), journal()

        with subtest("a failed build reaches the journal, and ntfy once it is back"):
            machine.succeed("systemctl stop ntfy-sh.service")
            machine.succeed(
                "cd /root/work && echo /nonexistent/system > system && git add system"
                " && git commit -qm 'Does not build' && git push -q origin HEAD:main"
            )
            run()
            assert "Update for machine failed to build" in journal(), journal()
            machine.succeed("systemctl start ntfy-sh.service")
            machine.wait_for_open_port(2586)
            run()
            assert "failed to build recently" in journal(), journal()
            posted = machine.succeed("curl -fsS 'http://127.0.0.1:2586/fleet/json?poll=1'")
            assert posted.count("failed to build") == 1, posted
            run()
            assert posted == machine.succeed("curl -fsS 'http://127.0.0.1:2586/fleet/json?poll=1'")

        with subtest("fetches that keep failing are posted once, not while offline"):
            def told():
                posted = machine.succeed("curl -fsS 'http://127.0.0.1:2586/fleet/json?poll=1'")
                return posted.count("gets no updates")

            def failures():
                return machine.succeed("cat /var/lib/nixos-auto-update/fetch-failures").strip()

            machine.succeed("mv /var/lib/upstream.git /var/lib/away.git")
            run()
            assert failures() == "1" and told() == 0, failures()
            machine.succeed("echo 23 > /var/lib/nixos-auto-update/fetch-failures")
            machine.succeed("systemctl stop ntfy-sh.service")
            run()
            assert failures() == "24", failures()
            machine.succeed("systemctl start ntfy-sh.service")
            machine.wait_for_open_port(2586)
            run()
            assert failures() == "told" and told() == 1, failures()
            run()
            assert told() == 1
            machine.succeed("mv /var/lib/away.git /var/lib/upstream.git")
            run()
            machine.succeed("test ! -e /var/lib/nixos-auto-update/fetch-failures")

        with subtest("someone at the keys gets it staged for boot instead"):
            machine.wait_until_tty_matches("1", "login: ")
            machine.send_chars("alice\n")
            machine.wait_until_tty_matches("1", "Password: ")
            machine.send_chars("foobar\n")
            machine.wait_until_succeeds("loginctl list-sessions --json=short | grep -q alice")
            present()
            publish("v3", "Third version (#3)")
            run()
            assert version() == "2", version()
            assert staged() == spec("v3"), staged()
            assert "staged for the next boot" in journal()

        with subtest("a staged update counts as not booted only if staged before this boot"):
            out = machine.succeed("nixos-auto-update status 2>&1")
            assert "did not boot" not in out and "unrecognized" not in out, out
            saved = machine.succeed("cat /var/lib/nixos-auto-update/staged")
            machine.succeed(f"echo '{staged()} 1' > /var/lib/nixos-auto-update/staged")
            out = machine.succeed("nixos-auto-update status 2>&1")
            assert "did not boot" in out, out
            machine.succeed(f"printf %s '{saved}' > /var/lib/nixos-auto-update/staged")

        with subtest("a switch by hand after staging replaces the update, going back does not"):
            state = "/var/lib/nixos-auto-update"
            machine.succeed(f"cp -a {state}/staged /root/staged && echo '{spec('v3')} 1' > {state}/staged")
            # v4 was never live through the updater; v2 was.
            machine.succeed(f"${activate} {spec('v4')} switch")
            out = machine.succeed("nixos-auto-update status 2>&1")
            assert "did not boot" not in out, out
            # The running commit decides now. A test system has none.
            assert "no recorded commit" in out, out
            machine.succeed(f"${activate} {spec('v2')} switch")
            out = machine.succeed("nixos-auto-update status 2>&1")
            assert "did not boot" in out, out
            # An older generation the updater never had live, gone back to with
            # the profile: its link is older than the staged update.
            machine.succeed(f"${activate} {spec('v4')} switch")
            link = "/nix/var/nix/profiles/$(readlink /nix/var/nix/profiles/system)"
            machine.succeed(f"touch -h -d @0 {link}")
            out = machine.succeed("nixos-auto-update status 2>&1")
            assert "did not boot" in out, out
            machine.succeed(
                f"${activate} {spec('v2')} switch",
                f"nix-env --profile /nix/var/nix/profiles/system --set {spec('v3')}",
                f"cp -a /root/staged {state}/staged",
            )

        with subtest("on battery it is staged too, even when away"):
            away()
            machine.succeed(
                "mkdir -p /run/power/BAT0 /run/power/AC",
                "echo Battery > /run/power/BAT0/type",
                "echo Mains > /run/power/AC/type && echo 0 > /run/power/AC/online",
            )
            run()
            assert version() == "2", version()

        with subtest("away on AC, the staged update switches live"):
            machine.succeed("echo 1 > /run/power/AC/online")
            run()
            assert version() == "3", version()

        with subtest("status works for a user who does not own the mirror"):
            out = machine.succeed("su alice -c 'nixos-auto-update status'")
            assert "not fetched yet" not in out, out
            assert "held:     no" in out, out

        with subtest("a new failed unit rolls back and holds"):
            publish("broken", "Break a unit (#4)")
            run()
            assert version() == "3", version()
            assert "rolled back" in journal()
            assert "units failed: breaks.service" in machine.succeed("cat /var/lib/nixos-auto-update/hold")

        with subtest("a hold blocks updates until released"):
            publish("v4", "Fix it (#5)")
            run()
            assert version() == "3", version()
            assert "held" in machine.succeed("nixos-auto-update status")
            machine.succeed("nixos-auto-update release")
            run()
            assert version() == "4", version()

        with subtest("a failing health check rolls back too"):
            publish("unhealthy", "Lose the marker (#6)")
            run()
            assert version() == "4", version()
            assert "marker check failed" in machine.succeed("cat /var/lib/nixos-auto-update/hold")
            publish("v2", "Back to two (#7)")
            machine.succeed("nixos-auto-update release")
            run()
            assert version() == "2", version()

        with subtest("a system switched to by hand from uncommitted changes holds"):
            machine.succeed("${toplevel}/specialisation/dirty/bin/switch-to-configuration switch")
            publish("v3", "Three again (#8)")
            run()
            assert version() == "dirty", version()
            assert "uncommitted changes" in machine.succeed("nixos-auto-update status")

        with subtest("a hold is posted again after three days, not before"):
            def held_posts():
                posted = machine.succeed("curl -fsS 'http://127.0.0.1:2586/fleet/json?poll=1'")
                return posted.count("uncommitted changes")

            assert held_posts() == 1
            machine.succeed("touch -d '2 days ago' /var/lib/nixos-auto-update/notified")
            run()
            assert held_posts() == 1
            machine.succeed("touch -d '4 days ago' /var/lib/nixos-auto-update/notified")
            run()
            assert held_posts() == 2
            run()
            assert held_posts() == 2

        with subtest("so does an earlier generation picked by hand"):
            machine.succeed("nixos-auto-update release")
            run()
            assert version() == "3", version()
            machine.succeed("${toplevel}/specialisation/v4/bin/switch-to-configuration switch")
            run()
            assert version() == "4", version()
            assert "earlier generation" in machine.succeed("nixos-auto-update status")
            machine.succeed("nixos-auto-update release")

        with subtest("a branch commit counts as merged once its pull request is squash-merged"):
            machine.succeed(
                "cd /root/work && git checkout -qb feature && echo x > feature && git add feature"
                " && git commit -qm 'Try a feature' && git push -q origin HEAD:refs/pull/9/head"
            )
            commit = machine.succeed("git -C /root/work rev-parse HEAD").strip()
            run()
            machine.fail(f"nixos-auto-update contains {commit[:7]}")
            machine.succeed(
                "cd /root/work && git checkout -q main && git merge -q --squash feature"
                " && git commit -qm 'Add a feature (#9)' && git push -q origin HEAD:main"
            )
            run()
            assert machine.succeed(f"nixos-auto-update contains {commit[:7]}").strip() == "yes"

        # Last, because the test VM always boots its base system: the real thing,
        # an update staged for boot and another generation booted.
        with subtest("a staged update that did not boot holds"):
            machine.succeed("nixos-auto-update release")
            machine.succeed(
                f"${activate} {spec('v4')} boot",
                f"echo {spec('v4')} $(date +%s) > /var/lib/nixos-auto-update/staged",
            )
            machine.shutdown()
            machine.start()
            machine.wait_for_unit("multi-user.target")
            assert version() == "1", version()
            run()
            assert "did not boot" in machine.succeed("nixos-auto-update status")
            assert version() == "1", version()
            assert staged() == spec("v4"), staged()
      '';
  }
