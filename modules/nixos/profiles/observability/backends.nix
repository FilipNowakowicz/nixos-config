{
  config,
  lib,
  ...
}:
let
  cfg = config.profiles.observability;
  # Every Loki path hangs off dataDir, so moving it moves the sandbox exception too.
  lokiDir = config.services.loki.dataDir;
in
{
  options.profiles.observability = {
    loki.enable = lib.mkEnableOption "Loki log aggregation backend (stores logs shipped by Alloy)";
  };

  config = lib.mkIf cfg.enable {
    services = {
      loki = lib.mkIf cfg.loki.enable {
        enable = true;
        configuration = {
          analytics.reporting_enabled = false;
          auth_enabled = false;
          server = {
            http_listen_address = "127.0.0.1";
            http_listen_port = 3100;
            grpc_listen_address = "127.0.0.1";
            grpc_listen_port = 9096;
          };
          common = {
            path_prefix = lokiDir;
            replication_factor = 1;
            # gRPC listens on loopback only, so the ring must advertise loopback
            # too. Otherwise Loki registers the first interface's address and
            # every push and query between its own components is refused.
            instance_addr = "127.0.0.1";
            ring.kvstore.store = "inmemory";
          };
          schema_config.configs = [
            {
              from = "2024-01-01";
              index = {
                prefix = "index_";
                period = "24h";
              };
              object_store = "filesystem";
              schema = "v13";
              store = "tsdb";
            }
          ];
          storage_config.filesystem.directory = "${lokiDir}/chunks";
          # 30-day retention to keep the local disk bounded on small VMs.
          limits_config.retention_period = "720h";
          compactor = {
            working_directory = "${lokiDir}/compactor";
            retention_enabled = true;
            delete_request_store = "filesystem";
          };
        };
      };

    };

    # nixpkgs' unit sets ProtectSystem=full at normal priority, which beats the
    # baseline's mkDefault "strict", so it is forced on the unit below
    # (extraConfig's type would merge mkForce away). Loki writes nothing outside
    # its data directory and serves loopback only. ProcSubset=pid costs only
    # Loki's own process_start_time_seconds (it needs /proc/stat), which
    # nothing reads.
    services.hardened.loki = lib.mkIf cfg.loki.enable {
      extraConfig.ReadWritePaths = [ lokiDir ];
    };

    systemd = lib.mkIf cfg.loki.enable {
      # Only alongside the hardened entry, which grants the data directory.
      services.loki.serviceConfig.ProtectSystem = lib.mkIf config.services.hardened.loki.enable (
        lib.mkForce "strict"
      );
      tmpfiles.rules = [
        "d ${lokiDir} 0750 loki loki -"
        "d ${lokiDir}/chunks 0750 loki loki -"
      ];
    };
  };
}
