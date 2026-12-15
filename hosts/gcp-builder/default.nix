{
  config,
  hostMeta,
  inputs,
  pkgs,
  ...
}:
{
  imports = [
    inputs.disko.nixosModules.disko
    ./prebuilt.nix
    ./attic-push.nix
    ./disko.nix
    ../../modules/nixos/profiles/gce-server.nix
    ../../modules/nixos/profiles/gce-on-demand.nix
    ../../modules/nixos/profiles/batch-jobs
  ];

  system = {
    stateVersion = "24.11";
  };

  # gce-server.nix grants broad passwordless sudo and trusts `user` for remote
  # builds, so SSH/build access here is root-equivalent. This is a disposable,
  # on-demand build box, not a service host. It also runs `on-worker` batch
  # jobs as the unprivileged `jobs` user (profiles.batchJobs), so builds and
  # jobs share one VM instead of competing for the project CPU quota (#592).

  networking = {
    hostName = "gcp-builder";
    firewall.interfaces.tailscale0.allowedTCPPorts = [ 22 ];
  };

  nix = {
    settings = {
      # This box exists to build; let it use the whole VM.
      max-jobs = "auto";
      cores = 0;
      # A Spot reclaim powers the VM off 30 s after the shutdown signal, whether
      # or not the guest has finished; without this, an output registered as
      # valid could still be unwritten and be reused or served damaged.
      fsync-store-paths = true;
      # The VM is off most of the time, so a GC timer would rarely fire. Free
      # space during builds instead (10 and 30 GiB).
      min-free = 10737418240;
      max-free = 32212254720;
      # Advertise build capabilities so `main` can offload the KVM-backed nixos
      # test suite here. The registry's remoteBuilder spec is what callers
      # advertise in --builders too, so the two cannot drift.
      system-features = hostMeta.remoteBuilder.supportedFeatures;
    };
  };

  profiles = {
    # A builder whose store cannot be read is no builder: boot counting falls
    # back from a generation that boots without a working daemon or database.
    bootAssessment = {
      units = [ "nix-daemon.socket" ];
      checks.nix-store = "nix-store --verify-path /run/current-system";
      path = [ config.nix.package ];
    };

    # Its busy check (a running job keeps the VM up) merges with the one below.
    batchJobs.enable = true;

    gceOnDemand = {
      enable = true;
      name = "builder";
      tag = "builder";
      # A boot prebuild has no SSH connection. Its systemd start timeout bounds
      # this inhibition to three hours (plus termination grace).
      busyCheck = ''
        case "$(${pkgs.systemd}/bin/systemctl show builder-prebuild.service --property=ActiveState --value)" in
          activating|active|deactivating)
            mark_active
            exit 0
            ;;
        esac
      '';
    };
  };

  # Key-only login. No sops on this host, so no console/recovery password is
  # provisioned; recover a wedged builder by reprovisioning rather than console.
  # The main build key authorizes root@main's nix-daemon to drive distributed
  # builds as this (trusted) user; these merge with the personal keys from
  # sops-base.
  users.users.${config.profiles.primaryUser} = {
    openssh.authorizedKeys.keys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIC+J1RPvpFJ6zpeeio5N6xWIcSIdBfgmjOexo27FGLLw github-ci-gcp-builder"
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIESg3U6QT7ur+a/rRDksMKWOrOVS1uHr7u+LfhmgLl9U nix-remote-build-main-to-gcp-builder"
    ];
  };
}
