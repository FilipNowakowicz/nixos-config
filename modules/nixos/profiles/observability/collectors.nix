{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.profiles.observability;
  gen = import ../../../../lib/generators.nix { inherit lib; };
  mkYaml = name: data: (pkgs.formats.yaml { }).generate name data;

  shouldUseIngestAuth = cfg.ingestAuth.username != null && cfg.ingestAuth.passwordFile != null;

  nodeExporterTextfileDir = "/var/lib/node-exporter-textfiles";
  # The durable directory equals the default unless a host moves it.
  textfileDirs = lib.unique [
    nodeExporterTextfileDir
    cfg.collectors.metrics.durableTextfileDir
  ];
  prometheusPort = 9090;
  nodeExporterPort = 9100;
  mkPromScript =
    {
      name,
      lines,
      dir ? nodeExporterTextfileDir,
    }:
    let
      filename = if lib.hasSuffix ".prom" name then name else "${name}.prom";
      scriptName = "write-${lib.removeSuffix ".prom" filename}";
      content = lib.concatStringsSep "\n" lines;
    in
    pkgs.writeShellScript scriptName ''
      set -eu

      ${pkgs.coreutils}/bin/install -d -m 0755 ${dir}
      tmp="$(${pkgs.coreutils}/bin/mktemp "${dir}/${filename}.tmp.XXXXXX")"
      cleanup() {
        ${pkgs.coreutils}/bin/rm -f "$tmp"
      }
      trap cleanup EXIT

      cat >"$tmp" <<EOF
      ${content}
      EOF
      ${pkgs.coreutils}/bin/chmod 0644 "$tmp"
      ${pkgs.coreutils}/bin/mv -f "$tmp" "${dir}/${filename}"
      trap - EXIT
    '';
  ingestAuthGroups = lib.optionals (shouldUseIngestAuth && cfg.ingestAuth.group != null) [
    cfg.ingestAuth.group
  ];
  metricsRemoteWriteAuth = lib.optionalAttrs shouldUseIngestAuth {
    basic_auth = {
      inherit (cfg.ingestAuth) username;
      password_file = toString cfg.ingestAuth.passwordFile;
    };
  };

  auditSources = cfg.collectors.audit.sources // cfg.collectors.audit.extraSources;
  # Built-in and host-specific audit streams share one shape.
  auditSourcesType =
    with lib.types;
    attrsOf (
      submodule (_: {
        options = {
          enable = lib.mkOption {
            type = bool;
            default = true;
            description = "Whether to emit this audit stream.";
          };

          matches = lib.mkOption {
            type = str;
            description = "systemd journal match string used by Alloy for this audit stream.";
            example = "SYSLOG_IDENTIFIER=sudo";
          };

          eventType = lib.mkOption {
            type = str;
            description = "Stable audit event type label for this stream.";
            example = "sudo";
          };

          scope = lib.mkOption {
            type = str;
            description = "Operational scope label attached to this audit stream.";
            example = "operator-actions";
          };

          labels = lib.mkOption {
            type = attrsOf str;
            default = { };
            description = "Additional static labels attached to this audit stream.";
          };

          formatAsJson = lib.mkOption {
            type = bool;
            default = false;
            description = "Whether to forward full journal entries as JSON for this audit stream.";
          };
        };
      })
    );

  mkRelabelRule =
    {
      sourceLabels,
      targetLabel,
      action ? null,
      regex ? null,
      replacement ? null,
    }:
    gen.nestedBlock (
      {
        source_labels = sourceLabels;
        target_label = targetLabel;
      }
      // lib.optionalAttrs (action != null) {
        inherit action;
      }
      // lib.optionalAttrs (regex != null) {
        inherit regex;
      }
      // lib.optionalAttrs (replacement != null) {
        inherit replacement;
      }
    );

  journalRelabelComponent = {
    type = "loki.relabel";
    label = "journal_labels";
    body = {
      forward_to = [ (gen.ref "loki.write.target.receiver") ];
      rule = [
        (mkRelabelRule {
          sourceLabels = [ "__journal__systemd_unit" ];
          targetLabel = "unit";
        })
        (mkRelabelRule {
          sourceLabels = [ "__journal_syslog_identifier" ];
          targetLabel = "syslog_identifier";
        })
        (mkRelabelRule {
          sourceLabels = [ "__journal_priority_keyword" ];
          targetLabel = "priority";
        })
        (mkRelabelRule {
          sourceLabels = [ "__journal__comm" ];
          targetLabel = "comm";
        })
      ];
    };
  };

  defaultJournalSource = {
    type = "loki.source.journal";
    label = "systemd";
    body = {
      forward_to = [ (gen.ref "loki.write.target.receiver") ];
      labels = {
        host = config.networking.hostName;
        job = "systemd-journal";
      };
      relabel_rules = gen.ref "loki.relabel.journal_labels.rules";
      max_age = "12h";
    };
  };

  auditJournalSources = lib.mapAttrsToList (name: source: {
    type = "loki.source.journal";
    label = "audit_${lib.replaceStrings [ "-" ] [ "_" ] name}";
    body = {
      forward_to = [ (gen.ref "loki.write.target.receiver") ];
      inherit (source) matches;
      labels = {
        host = config.networking.hostName;
        job = "audit-journal";
        audit_event_type = source.eventType;
        audit_scope = source.scope;
        audit_source = name;
      }
      // source.labels;
      relabel_rules = gen.ref "loki.relabel.journal_labels.rules";
      format_as_json = source.formatAsJson;
      max_age = "12h";
    };
  }) (lib.filterAttrs (_: source: source.enable) auditSources);

  alloyConfig = gen.toAlloyHCL (
    [
      {
        type = "loki.write";
        label = "target";
        body = {
          endpoint = gen.nestedBlock (
            {
              url = cfg.collectors.logs.pushURL;
              # Retry without end. The default of 10 tries lasts about 8 minutes, after
              # which lines are dropped: main lost two hours of logs while offline.
              # Meanwhile reading stops, and the journal keeps the backlog.
              max_backoff_retries = 0;
            }
            // lib.optionalAttrs shouldUseIngestAuth {
              basic_auth = gen.nestedBlock {
                password_file = toString cfg.ingestAuth.passwordFile;
                inherit (cfg.ingestAuth) username;
              };
            }
          );
        };
      }
      journalRelabelComponent
      defaultJournalSource
    ]
    ++ lib.optionals cfg.collectors.audit.enable auditJournalSources
  );

  sanitizeProbeName =
    name:
    lib.replaceStrings
      [
        "."
        "/"
        ":"
        " "
      ]
      [
        "_"
        "_"
        "_"
        "_"
      ]
      name;

  blackboxProbes = lib.mapAttrsToList (
    name: probe:
    probe
    // {
      inherit name;
      moduleName = "http_${sanitizeProbeName name}";
    }
  ) cfg.collectors.blackbox.probes;

  dnsProbes = lib.mapAttrsToList (
    name: probe:
    probe
    // {
      inherit name;
      moduleName = "dns_${sanitizeProbeName name}";
    }
  ) cfg.collectors.blackbox.dnsProbes;

  blackboxConfig = mkYaml "blackbox-exporter.yaml" {
    modules = lib.listToAttrs (
      map (probe: {
        name = probe.moduleName;
        value = {
          prober = "http";
          inherit (probe) timeout;
          http = {
            method = "GET";
            valid_status_codes = probe.expectedStatusCodes;
          }
          // lib.optionalAttrs (probe.headers != { }) {
            inherit (probe) headers;
          }
          // lib.optionalAttrs probe.skipTLSVerify {
            tls_config.insecure_skip_verify = true;
          };
        };
      }) blackboxProbes
      ++ map (probe: {
        name = probe.moduleName;
        value = {
          prober = "dns";
          inherit (probe) timeout;
          dns = {
            query_name = probe.queryName;
            query_type = probe.queryType;
            transport_protocol = probe.transport;
            preferred_ip_protocol = "ip4";
            ip_protocol_fallback = false;
            valid_rcodes = [ "NOERROR" ];
            # NOERROR with an empty answer (NODATA) has not resolved the name:
            # require at least one answer record of the queried type.
            validate_answer_rrs.fail_if_none_matches_regexp = [
              ".*\\tIN\\t${probe.queryType}\\t.*"
            ];
          };
        };
      }) dnsProbes
    );
  };

  probeRelabelConfigs = [
    {
      source_labels = [ "__address__" ];
      target_label = "__param_target";
    }
    {
      source_labels = [ "__param_target" ];
      target_label = "instance";
    }
    {
      target_label = "__address__";
      replacement = "127.0.0.1:${toString config.services.prometheus.exporters.blackbox.port}";
    }
  ];

  # `dns-` rather than `blackbox-` jobs: a DNS failure raises DnsProbeFailed,
  # not the HTTP-oriented BlackboxProbeFailed.
  dnsScrapeConfigs = map (probe: {
    job_name = "dns-${probe.name}";
    metrics_path = "/probe";
    params.module = [ probe.moduleName ];
    static_configs = [
      {
        targets = [ probe.target ];
        labels = {
          probe = probe.name;
          inherit (probe) target;
        };
      }
    ];
    relabel_configs = probeRelabelConfigs;
  }) dnsProbes;

  blackboxScrapeConfigs = map (probe: {
    job_name = "blackbox-${probe.name}";
    metrics_path = "/probe";
    params.module = [ probe.moduleName ];
    static_configs = [
      {
        targets = [ probe.url ];
        labels = {
          probe = probe.name;
          target = probe.url;
        };
      }
    ];
    relabel_configs = probeRelabelConfigs;
  }) blackboxProbes;
in
{
  options.profiles.observability.collectors = {
    metrics = {
      enable = lib.mkEnableOption "Prometheus metrics collection";
      scrapeInterval = lib.mkOption {
        type = lib.types.str;
        default = "15s";
        description = "Default Prometheus scrape interval for local metric collection.";
      };
      remoteWriteURL = lib.mkOption {
        type = with lib.types; nullOr str;
        default = null;
        description = "Prometheus remote write endpoint. When null, metrics stay in the local store.";
        example = "https://homeserver-gcp.example.ts.net/obs/prometheus/api/v1/write";
      };
      durableTextfileDir = lib.mkOption {
        type = lib.types.str;
        default = nodeExporterTextfileDir;
        description = ''
          Textfile directory for last-success evidence (backup and check
          timestamps). It must survive a reboot, or the matching staleness
          alert has no series to age. A host that rolls back its root sets a
          persisted path here. Per-boot metrics such as system_metadata.prom
          stay in the default directory, because activation writes them before
          stage-2 bind mounts exist.
        '';
        example = "/var/lib/node-exporter-durable";
      };
      extraScrapeConfigs = lib.mkOption {
        type = with lib.types; listOf attrs;
        default = [ ];
        description = ''
          Additional Prometheus scrape configs. They get the same local `host`
          label as the built-in jobs, so `up` and its alerts keep fleet scope.
        '';
      };
    };

    logs = {
      enable = lib.mkEnableOption "Loki log shipping";
      pushURL = lib.mkOption {
        type = lib.types.str;
        default = "http://127.0.0.1:3100/loki/api/v1/push";
        description = "Loki push URL used by Alloy";
      };
    };

    blackbox = {
      enable = lib.mkEnableOption "Prometheus blackbox HTTP probes";

      probes = lib.mkOption {
        type =
          with lib.types;
          attrsOf (
            submodule (_: {
              options = {
                url = lib.mkOption {
                  type = str;
                  description = "Absolute URL to probe from this host.";
                  example = "https://homeserver-gcp.example.ts.net/grafana/";
                };

                expectedStatusCodes = lib.mkOption {
                  type = listOf int;
                  default = [ 200 ];
                  description = "HTTP status codes treated as success for this probe.";
                };

                timeout = lib.mkOption {
                  type = str;
                  default = "10s";
                  description = "Probe timeout passed to blackbox exporter.";
                };

                headers = lib.mkOption {
                  type = attrsOf str;
                  default = { };
                  description = "Optional HTTP headers sent with the probe request.";
                };

                skipTLSVerify = lib.mkOption {
                  type = bool;
                  default = false;
                  description = "Whether to skip TLS certificate verification for this probe.";
                };
              };
            })
          );
        default = { };
        description = "Named HTTP probes scraped through the local blackbox exporter.";
      };

      dnsProbes = lib.mkOption {
        type =
          with lib.types;
          attrsOf (
            submodule (_: {
              options = {
                target = lib.mkOption {
                  type = str;
                  description = "DNS server to query, as host:port.";
                  example = "100.64.0.1:53";
                };

                queryName = lib.mkOption {
                  type = str;
                  description = "Name to resolve. Use a real external name so upstream failures surface too.";
                  example = "example.com";
                };

                queryType = lib.mkOption {
                  type = str;
                  default = "A";
                  description = "Record type to query; the probe fails without an answer of this type.";
                };

                transport = lib.mkOption {
                  type = enum [
                    "udp"
                    "tcp"
                  ];
                  default = "udp";
                  description = "DNS transport protocol.";
                };

                timeout = lib.mkOption {
                  type = str;
                  default = "5s";
                  description = "Probe timeout passed to blackbox exporter.";
                };
              };
            })
          );
        default = { };
        description = "Named DNS probes scraped through the local blackbox exporter as `dns-<name>` jobs.";
      };
    };

    audit = {
      enable = lib.mkEnableOption "narrow audit-focused journald streams for Loki";

      sources = lib.mkOption {
        type = auditSourcesType;
        default = {
          sudo = {
            matches = "SYSLOG_IDENTIFIER=sudo";
            eventType = "sudo";
            scope = "operator-actions";
          };
          ssh = {
            matches = "_SYSTEMD_UNIT=sshd.service";
            eventType = "ssh";
            scope = "remote-access";
          };
          service-failures = {
            matches = "SYSLOG_IDENTIFIER=systemd PRIORITY=3";
            eventType = "service_failure";
            scope = "service-health";
          };
        };
        description = ''
          Built-in audit journald streams. These are intentionally narrow and
          focus on events that are likely to matter during incident review.
        '';
      };

      extraSources = lib.mkOption {
        type = auditSourcesType;
        default = { };
        description = ''
          Host-specific audit journald streams merged on top of the built-in
          sources. Use this for additional narrow selectors such as a stable
          secret materialization unit if a host exposes one.
        '';
      };
    };
  };

  config = lib.mkMerge [
    {
      lib.profiles.observability = {
        inherit mkPromScript nodeExporterTextfileDir;
      };
    }
    (lib.mkIf cfg.enable {
      assertions = [
        {
          assertion =
            !(
              cfg.collectors.metrics.enable
              && shouldUseIngestAuth
              && cfg.collectors.metrics.remoteWriteURL == null
            );
          message = ''
            profiles.observability.ingestAuth credentials are set but collectors.metrics.remoteWriteURL
            is null; the auth will not be applied to any metrics remote-write
            destination. Set remoteWriteURL.
          '';
        }
        {
          assertion = !cfg.collectors.blackbox.enable || cfg.collectors.metrics.enable;
          message = "profiles.observability.collectors.blackbox.enable requires profiles.observability.collectors.metrics.enable";
        }
        {
          assertion =
            !cfg.collectors.blackbox.enable
            || cfg.collectors.blackbox.probes != { }
            || cfg.collectors.blackbox.dnsProbes != { };
          message = "profiles.observability.collectors.blackbox.enable requires at least one probe definition";
        }
      ];

      services = {
        prometheus = lib.mkIf cfg.collectors.metrics.enable {
          enable = true;
          listenAddress = "127.0.0.1";
          port = prometheusPort;
          retentionTime = lib.mkDefault "24h";
          # Give up on unsent samples quickly at shutdown (default 1m).
          extraFlags = [ "--storage.remote.flush-deadline=2s" ];
          globalConfig = {
            scrape_interval = cfg.collectors.metrics.scrapeInterval;
            external_labels.host = config.networking.hostName;
          };

          exporters.node = {
            enable = true;
            listenAddress = "127.0.0.1";
            port = nodeExporterPort;
            enabledCollectors = [
              "cpu"
              "filesystem"
              "loadavg"
              "meminfo"
              "netdev"
              "systemd"
              "textfile"
              "thermal_zone"
            ];
            extraFlags = map (dir: "--collector.textfile.directory=${dir}") textfileDirs;
          };

          # External labels apply only when sending out samples. Store the host
          # label locally too, so dashboards and alerts retain their fleet scope.
          scrapeConfigs =
            map
              (
                scrape:
                scrape
                // {
                  relabel_configs = (scrape.relabel_configs or [ ]) ++ [
                    {
                      target_label = "host";
                      replacement = config.networking.hostName;
                    }
                  ];
                }
              )
              (
                [
                  {
                    job_name = "prometheus";
                    static_configs = [ { targets = [ "127.0.0.1:${toString prometheusPort}" ]; } ];
                  }
                  {
                    job_name = "node";
                    static_configs = [ { targets = [ "127.0.0.1:${toString nodeExporterPort}" ]; } ];
                  }
                ]
                ++ lib.optionals cfg.collectors.blackbox.enable (blackboxScrapeConfigs ++ dnsScrapeConfigs)
                ++ cfg.collectors.metrics.extraScrapeConfigs
              );

          remoteWrite =
            if cfg.collectors.metrics.remoteWriteURL != null then
              [
                (
                  {
                    url = cfg.collectors.metrics.remoteWriteURL;
                  }
                  // metricsRemoteWriteAuth
                )
              ]
            else
              [ ];

          exporters.blackbox = lib.mkIf cfg.collectors.blackbox.enable {
            enable = true;
            listenAddress = "127.0.0.1";
            configFile = blackboxConfig;
          };
        };

        alloy = lib.mkIf cfg.collectors.logs.enable {
          enable = true;
          configPath = "/etc/alloy/config.alloy";
        };

      };

      environment.etc = lib.mkIf cfg.collectors.logs.enable {
        "alloy/config.alloy".text = alloyConfig;
      };

      # Alloy only reads the journal and pushes it to Loki; its writable state
      # is the unit's own StateDirectory, which ProtectSystem=strict allows.
      # Its self-monitoring reads host-wide /proc/net/dev every 15 s and logs
      # an error when ProcSubset=pid hides it, so keep the full /proc layout;
      # ProtectProc=invisible still hides other processes.
      services.hardened.alloy = lib.mkIf cfg.collectors.logs.enable {
        relaxBase = [ "ProcSubset" ];
      };

      # mkIf sits on the attribute, not on the required `text` leaf: guarding
      # the leaf still registers an empty submodule instance, and any later read
      # of `text` throws "accessed but has no value defined" (fixed in #334).
      # tests/nixos/profile-observability.nix's `obs` node, which leaves
      # collectors.metrics off, catches a regression.
      system.activationScripts.exportSystemMetadata = lib.mkIf cfg.collectors.metrics.enable {
        text = "${mkPromScript {
          name = "system_metadata.prom";
          lines = [
            "nixos_system_activated_at_seconds $(${pkgs.coreutils}/bin/date +%s)"
          ]
          ++ lib.optionals (config.system.configurationRevision != null) [
            ''nixos_system_revision_info{revision="${config.system.configurationRevision}"} 1''
          ];
        }}";
      };

      systemd = {
        tmpfiles.rules = lib.mkIf cfg.collectors.metrics.enable (
          [ "d /var/lib/prometheus2 0750 prometheus prometheus -" ]
          ++ map (dir: "d ${dir} 0755 root root -") textfileDirs
        );

        services = {
          # Both units flush to their remote targets on SIGTERM and retry for
          # 15 seconds or more if the network is gone. Starting after tailscaled
          # makes shutdown stop them before it (and the VPN and NetworkManager
          # under it), while the flush can still get out. The short limits cover
          # a machine that is offline anyway. See the shutdown diagnostics in
          # docs/operations.md.
          prometheus = lib.mkIf cfg.collectors.metrics.enable {
            after = [ "tailscaled.service" ];
            serviceConfig = {
              SupplementaryGroups = ingestAuthGroups;
              TimeoutStopSec = "10s";
            };
          };

          prometheus-node-exporter = lib.mkIf cfg.collectors.metrics.enable {
            after = [ "systemd-tmpfiles-setup.service" ];
            wants = [ "systemd-tmpfiles-setup.service" ];
          };

          alloy = lib.mkIf cfg.collectors.logs.enable {
            after = [ "tailscaled.service" ] ++ lib.optionals cfg.loki.enable [ "loki.service" ];
            requires = lib.optionals cfg.loki.enable [ "loki.service" ];
            serviceConfig = {
              SupplementaryGroups = [ "systemd-journal" ] ++ ingestAuthGroups;
              TimeoutStopSec = "3s";
            };
          };

        };
      };
    })
  ];
}
