{
  config,
  lib,
  ...
}:
let
  cfg = config.profiles.observability;
  mkFileDirective = path: "$__file{${toString path}}";
in
{
  imports = [
    # The stack's own daemons use the services.hardened baseline; importing it
    # here keeps the exported module standalone.
    ../../services/hardened.nix
    ./alerts.nix
    ./backends.nix
    ./collectors.nix
    ./dashboards.nix
  ];

  options.profiles.observability = {
    enable = lib.mkEnableOption "Prometheus, Loki and Grafana observability profile";

    alertWebhookUrlFile = lib.mkOption {
      type = with lib.types; nullOr path;
      default = null;
      description = ''
        Path to a file containing the webhook URL for Alertmanager notifications
        (e.g. an ntfy.sh topic URL). Use a runtime secret path such as a sops
        secret; the URL is read by Alertmanager and is not rendered into the Nix
        store. When null (the default), alerts route to a null receiver so
        deployments without a configured URL keep working.
      '';
      example = lib.literalExpression "config.sops.secrets.ntfy_fallback_url.path";
    };

    alertWebhookUrl = lib.mkOption {
      type = with lib.types; nullOr str;
      default = null;
      description = ''
        Webhook URL for Alertmanager notifications when the URL itself is not
        secret, such as a topic on an access-controlled ntfy server. Use
        instead of `alertWebhookUrlFile`, with `alertWebhookBearerTokenFile`
        for the credential.
      '';
      example = "http://127.0.0.1:2586/alerts?template=alertmanager";
    };

    alertWebhookBearerTokenFile = lib.mkOption {
      type = with lib.types; nullOr path;
      default = null;
      description = ''
        Runtime file with a bearer token Alertmanager sends with each webhook
        notification (`http_config.authorization.credentials_file`).
      '';
      example = lib.literalExpression "config.sops.secrets.ntfy_token.path";
    };

    watchdogUrlFile = lib.mkOption {
      type = with lib.types; nullOr path;
      default = null;
      description = ''
        Path to a file containing the URL Alertmanager posts the always-firing
        Watchdog alert to, about once a minute: an external dead-man's-switch
        (e.g. a healthchecks.io check) that alerts when the posts stop, so a
        broken evaluator, Alertmanager or notification path is noticed. Read at
        send time, so a placeholder value only produces failed sends. When null,
        Watchdog routes to the null receiver.
      '';
      example = lib.literalExpression "config.sops.secrets.alertmanager_watchdog_url.path";
    };

    grafana = {
      enable = lib.mkEnableOption "Grafana";
      adminUser = lib.mkOption {
        type = lib.types.str;
        default = "admin";
        description = "Grafana admin username";
      };
      adminPasswordFile = lib.mkOption {
        type = with lib.types; nullOr path;
        default = null;
        description = "Path to a file containing the Grafana admin password. Loaded via the Grafana \$__file{} directive.";
        example = lib.literalExpression "config.sops.secrets.grafana_admin_password.path";
      };
      secretKeyFile = lib.mkOption {
        type = with lib.types; nullOr path;
        default = null;
        description = "Path to a file containing the Grafana secret key used for signing cookies and session tokens.";
        example = lib.literalExpression "config.sops.secrets.grafana_secret_key.path";
      };
    };

    ingestAuth = {
      username = lib.mkOption {
        type = with lib.types; nullOr str;
        default = null;
        description = "Username for HTTP Basic Auth when pushing metrics or logs to a remote ingest endpoint.";
        example = "telemetry";
      };
      passwordFile = lib.mkOption {
        type = with lib.types; nullOr path;
        default = null;
        description = "Path to a file containing the ingest password. Read directly by Prometheus for remote write; mounted as a group-readable secret for Alloy.";
        example = lib.literalExpression "config.sops.secrets.ingest_password.path";
      };
      group = lib.mkOption {
        type = with lib.types; nullOr str;
        default = null;
        description = "Supplementary group granted read access to the ingest password secret. Prometheus and Alloy services are added to this group automatically.";
        example = "telemetry-ingest";
      };
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = !cfg.grafana.enable || cfg.grafana.adminPasswordFile != null;
        message = "profiles.observability.grafana.enable is true but grafana.adminPasswordFile is not set; Grafana will start without a configured admin credential.";
      }
    ];

    services.grafana = lib.mkIf cfg.grafana.enable {
      enable = true;
      settings = {
        server = {
          http_addr = "127.0.0.1";
          http_port = 3000;
        };
        security = {
          admin_user = cfg.grafana.adminUser;
        }
        // lib.optionalAttrs (cfg.grafana.secretKeyFile != null) {
          secret_key = mkFileDirective cfg.grafana.secretKeyFile;
        }
        // lib.optionalAttrs (cfg.grafana.adminPasswordFile != null) {
          admin_password = mkFileDirective cfg.grafana.adminPasswordFile;
        };
      };
      provision = {
        enable = true;
        datasources.settings = {
          apiVersion = 1;
          prune = true;
          datasources = [
            {
              name = "Prometheus";
              type = "prometheus";
              access = "proxy";
              url = "http://127.0.0.1:9090";
              uid = "prometheus";
              isDefault = true;
            }
            {
              name = "Loki";
              type = "loki";
              access = "proxy";
              url = "http://127.0.0.1:3100";
              uid = "loki";
              # Loki runs no ruler here (logs only), so stop Grafana's alerting
              # UI from trying to fetch rules from it and erroring. All alert
              jsonData.manageAlerts = false;
            }
          ];
        };
        dashboards.settings = {
          apiVersion = 1;
          providers = [
            {
              name = "default";
              orgId = 1;
              folder = "Overview";
              type = "file";
              # Dashboards are provisioned declaratively from the Nix store.
              # editable = false keeps the UI read-only so manual edits don't
              # diverge from source. disableDeletion stays false so a dashboard
              # removed from source is also removed from Grafana on the next
              # provisioning sync, instead of lingering as an orphan in the DB.
              disableDeletion = false;
              editable = false;
              options.path = "/etc/grafana-dashboards";
            }
          ];
        };
      };
    };

    systemd.tmpfiles.rules = lib.mkIf cfg.grafana.enable [
      "d /var/lib/grafana 0750 grafana grafana -"
    ];
  };
}
