# Boots from an encrypted disk through the splash and logs in on the login
# screen, as on `main`: the passphrase typed into Plymouth and the password typed
# into the greeter both follow Dvorak, a finger and a password work at the same
# time, and a login screen that breaks leaves a text one behind.
{ nixpkgs, system }:
let
  pkgs = import nixpkgs { inherit system; };
  inherit (nixpkgs) lib;
  # Reads the "finger" from a file the test writes.
  fakeFprintd = pkgs.writeShellScriptBin "fprintd-verify" ''
    [ "$*" = "-- user" ] || exit 1
    until [ -s /tmp/finger ]; do sleep 0.1; done
    echo "Verify result: verify-$(cat /tmp/finger) (done)"
    rm /tmp/finger
  '';
  userHyprctl = pkgs.writeShellScript "user-hyprctl" ''
    XDG_RUNTIME_DIR=/run/user/1000 exec ${pkgs.hyprland}/bin/hyprctl -i 0 "$@"
  '';
in
(import "${nixpkgs}/nixos/lib/testing-python.nix" {
  inherit system pkgs;
}).runTest
  {
    name = "graphical-boot";

    nodes.machine =
      { config, ... }:
      {
        imports = [
          "${nixpkgs}/nixos/modules/image/repart.nix"
          ../../modules/nixos/profiles/login-screen
          ../../modules/nixos/profiles/boot-splash.nix
        ];

        virtualisation = {
          memorySize = 2048;
          emptyDiskImages = [ 512 ];
          # The machine starts from a small disk of its own (image.repart below)
          # and mounts the host's store. useBootLoader would copy the whole 5 GB
          # system onto the disk first, and the mounted store then hides it.
          useEFIBoot = true;
          directBoot.enable = false;
          fileSystems."/boot" = {
            device = "/dev/disk/by-partlabel/esp";
            fsType = "vfat";
          };
          qemu.options = [
            "-vga none"
            "-device virtio-gpu-pci"
          ];
        };
        boot = {
          loader.systemd-boot.enable = true;
          consoleLogLevel = lib.mkForce 7;
          # The test driver's serial console would switch the splash to text.
          kernelParams = [ "plymouth.ignore-serial-consoles" ];
        };
        # systemd-boot with one entry for this system, and an empty root. The test
        # then installs the encrypted system with the real boot loader installer.
        image.repart = {
          enable = true;
          name = "graphical-boot";
          sectorSize = 512; # what OVMF reads
          partitions = {
            esp = {
              contents = {
                "/EFI/BOOT/BOOTX64.EFI".source =
                  "${config.systemd.package}/lib/systemd/boot/efi/systemd-bootx64.efi";
                "/EFI/systemd/systemd-bootx64.efi".source =
                  "${config.systemd.package}/lib/systemd/boot/efi/systemd-bootx64.efi";
                "/first/kernel.efi".source =
                  "${config.system.build.kernel}/${config.system.boot.loader.kernelFile}";
                "/first/initrd".source =
                  "${config.system.build.initialRamdisk}/${config.system.boot.loader.initrdFile}";
                "/loader/entries/nixos-first.conf".source = pkgs.writeText "nixos-first.conf" ''
                  title First boot
                  linux /first/kernel.efi
                  initrd /first/initrd
                  options init=${config.system.build.toplevel}/init ${toString config.boot.kernelParams}
                '';
              };
              repartConfig = {
                Type = "esp";
                Format = "vfat";
                Label = "esp";
                SizeMinBytes = "512M";
              };
            };
            root.repartConfig = {
              Type = "root";
              Format = "ext4";
              Label = "root";
              SizeMinBytes = "1G";
            };
          };
        };
        virtualisation.rootDevice = lib.mkDefault "/dev/disk/by-partlabel/root";
        console.keyMap = "dvorak";
        hardware.graphics.enable = true;
        programs.hyprland.enable = true;
        services.gnome.gnome-keyring.enable = true;
        fonts.packages = [ pkgs.inter ];
        environment.systemPackages = [ pkgs.cryptsetup ];

        profiles.primaryUser = "user";
        loginScreen = {
          fingerprint = true;
          fprintd = fakeFprintd;
        };
        users.users.user = {
          isNormalUser = true;
          password = "aoeu";
        };

        specialisation.encrypted.configuration = {
          testing.initrdBackdoor = true;
          boot.initrd.luks.devices = lib.mkVMOverride { cryptroot.device = "/dev/vdb"; };
          virtualisation.rootDevice = "/dev/mapper/cryptroot";
        };
      };

    testScript =
      { nodes, ... }:
      ''
        import os
        import subprocess
        from datetime import timedelta

        # The start script uses this disk instead of making an empty one.
        disk = os.path.abspath("disk.qcow2")
        subprocess.run(
            ["${nodes.machine.virtualisation.qemu.package}/bin/qemu-img", "create", "-f", "qcow2",
             "-b", "${nodes.machine.system.build.image}/${nodes.machine.image.filePath}", "-F", "raw", disk],
            check=True,
        )
        os.environ["NIX_DISK_IMAGE"] = disk

        def keys(sent):
            for key in sent:
                machine.send_key(key)
            machine.send_key("ret")

        def greeter_ready():
            machine.wait_until_succeeds("pgrep -u greeter -f greeter.qml", timeout=timedelta(seconds=120))
            # PAM is at the fingerprint step once the fake reader runs.
            machine.wait_until_succeeds("pgrep -f fprintd-verify", timeout=timedelta(seconds=60))
            machine.sleep(timedelta(seconds=8))

        def logged_in():
            machine.wait_until_succeeds("pgrep -u user -f start-hyprland", timeout=timedelta(seconds=60))
            machine.wait_until_fails("pgrep -u greeter -f greeter.qml", timeout=timedelta(seconds=20))
            # The login screen is killed: nothing of it may stay or start again.
            machine.wait_until_fails("pgrep -u greeter '[Hh]yprland'", timeout=timedelta(seconds=20))
            machine.fail("journalctl -b -t login-screen | grep 'exit not-cleanly'")
            # Else a black frame shows before the desktop's first one.
            machine.succeed("journalctl -b -t login-screen | grep 'keeping the screen: [1-9]'")

        def log_out():
            # As the shell's menu does it, once the desktop answers: a session
            # killed while it starts can survive.
            machine.wait_until_succeeds("su user -c '${userHyprctl} monitors' | grep Monitor", timeout=timedelta(seconds=60))
            machine.succeed("su user -c '${userHyprctl} dispatch \"hl.dsp.exit()\"'")
            machine.wait_until_fails("pgrep -u user -f start-hyprland", timeout=timedelta(seconds=30))

        machine.wait_for_unit("multi-user.target")
        machine.succeed("echo -n aoeu | cryptsetup luksFormat -q --iter-time=1 /dev/vdb -")
        machine.succeed("echo -n aoeu | cryptsetup luksOpen -q /dev/vdb cryptroot")
        machine.succeed("mkfs.ext4 /dev/mapper/cryptroot")
        # The boot loader installer lists the system profile's generations.
        machine.succeed("mkdir -p /nix/var/nix/profiles && ln -s ${nodes.machine.system.build.toplevel} /nix/var/nix/profiles/system-1-link && ln -s system-1-link /nix/var/nix/profiles/system")
        machine.succeed("${nodes.machine.specialisation.encrypted.configuration.system.build.toplevel}/bin/switch-to-configuration boot")
        machine.succeed("sync")
        machine.crash()

        with subtest("the splash takes the disk passphrase in the console's layout"):
            machine.start()
            machine.wait_until_succeeds("ls /run/systemd/ask-password/ask.*", timeout=timedelta(seconds=60))
            machine.succeed("plymouth --ping")
            machine.sleep(timedelta(seconds=3))
            machine.screenshot("splash-passphrase")
            keys("asdf")  # aoeu on Dvorak
            machine.switch_root()

        with subtest("the login screen comes up"):
            greeter_ready()
            machine.screenshot("login")
            # Else the splash flashes up again between the login and the desktop.
            machine.succeed("journalctl -b -u login-screen-console | grep 'Finished Put the wallpaper'")
            machine.succeed("test -z \"$(systemctl --failed --no-legend 'login-screen-*')\"")
            # Nothing that belongs to a desktop runs before anyone logs in.
            machine.succeed("systemctl --user -M greeter@ is-active default.target")
            machine.fail("systemctl --user -M greeter@ is-active graphical-session.target")

        with subtest("a finger that does not match says so and keeps waiting"):
            machine.succeed("echo no-match > /tmp/finger")
            machine.wait_until_fails("test -e /tmp/finger")
            machine.sleep(timedelta(seconds=3))
            machine.screenshot("login-wrong-finger")
            machine.fail("pgrep -u user -f start-hyprland")

        with subtest("a wrong password is refused and can be retried"):
            keys("jkl")
            machine.wait_until_succeeds("journalctl -b | grep 'authentication failure.*user=user'", timeout=timedelta(seconds=30))
            machine.sleep(timedelta(seconds=5))
            machine.screenshot("login-wrong-password")
            machine.fail("pgrep -u user -f start-hyprland")

        with subtest("the password logs in while the reader waits, and opens the keyring"):
            greeter_ready()
            keys("asdf")
            logged_in()
            machine.wait_until_succeeds("journalctl -b -t greetd | grep 'unlocked keyring'", timeout=timedelta(seconds=20))

        with subtest("the screen follows the theme, and a finger logs in"):
            machine.succeed("su user -c 'mkdir -p ~/.local/state/theme && echo nighthawks > ~/.local/state/theme/active'")
            machine.succeed("systemctl start login-theme")
            log_out()
            greeter_ready()
            # Not grep -q: it would close the pipe early, which pipefail reports.
            machine.succeed("tr '\\0' '\\n' < /proc/$(pgrep -u greeter -f greeter.qml | head -n 1)/environ | grep nighthawks")
            machine.screenshot("login-other-theme")
            machine.succeed("echo match > /tmp/finger")
            logged_in()

        with subtest("a broken login screen falls back to text"):
            log_out()
            greeter_ready()
            machine.succeed("pkill -u greeter -f greeter.qml")
            machine.wait_until_succeeds("pgrep -u greeter tuigreet", timeout=timedelta(seconds=30))
            machine.sleep(timedelta(seconds=3))
            machine.screenshot("fallback")
      '';
  }
