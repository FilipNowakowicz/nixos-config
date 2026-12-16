{ config, lib, ... }:
let
  cfg = config.profiles.homeserverGcpNginx;
  gen = import ../../lib/generators.nix { inherit lib; };
  certDir = "/var/lib/nginx-certs";
  proxy = gen.nginx.proxyLocation;
  # A regex location's capture is the backend path; the query string follows.
  readOnlyQuery =
    backend:
    proxy {
      target = "${backend}/$1$is_args$args";
      basicAuthFile = cfg.queryHtpasswdFile;
      # One client at a time-ish: a short burst, then 1 request a second and
      # 2 in flight; a slow query is cut off after a minute. Loki (5000
      # entries, 30-day range) and Prometheus (2-minute timeout, 50M samples)
      # bound each query on their side.
      extraConfig = ''
        limit_except GET {
          deny all;
        }
        limit_req zone=obs_query burst=10 nodelay;
        limit_req_status 429;
        limit_conn obs_query_conn 2;
        limit_conn_status 429;
        proxy_read_timeout 60s;
        proxy_send_timeout 60s;
      '';
    };

  # Security response headers. nginx add_header is per-block: once any
  # add_header appears in a location, inherited server-level headers are
  # dropped. So these are set at the server level (covering the proxy and
  # return-only locations that have no add_header of their own) AND re-injected
  # into every location below that already sets its own add_header directives.
  securityHeaders = ''
    add_header Strict-Transport-Security "max-age=31536000; includeSubDomains" always;
    add_header Content-Security-Policy "default-src 'self' data: blob: 'unsafe-inline' 'unsafe-eval'; connect-src 'self' https: wss:; frame-ancestors 'none'; object-src 'none'; base-uri 'self'; form-action 'self'" always;
    add_header X-Frame-Options "DENY" always;
    add_header X-Content-Type-Options "nosniff" always;
    add_header Referrer-Policy "strict-origin-when-cross-origin" always;
  '';
in
{
  options.profiles.homeserverGcpNginx = {
    enable = lib.mkEnableOption "homeserver-gcp nginx reverse proxy";

    fqdn = lib.mkOption {
      type = lib.types.str;
      description = "Fully-qualified domain name for the nginx virtual host and TLS certificate";
    };

    ingestHtpasswdFile = lib.mkOption {
      type = lib.types.path;
      description = "htpasswd file protecting the /obs/* observability ingest paths";
    };

    queryHtpasswdFile = lib.mkOption {
      type = with lib.types; nullOr path;
      default = null;
      description = ''
        htpasswd file for the read-only query paths under /obs/query/: GET
        only, and only Loki's and Prometheus's query, label, series, alert and
        rule APIs. Fleet triage on `main` reads logs and metrics through them
        (home/profiles/fleet-triage.nix). Unset, they do not exist.
      '';
    };

    grafanaAuthRequestUrl = lib.mkOption {
      type = with lib.types; nullOr str;
      default = null;
      description = ''
        Optional localhost auth endpoint used by nginx auth_request before proxying
        /grafana/ traffic. When set, nginx forwards verified auth headers from the
        subrequest to Grafana.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    systemd.tmpfiles.rules = [
      "d ${certDir} 0750 root nginx -"
    ];

    services.nginx = {
      enable = true;
      recommendedProxySettings = true;
      recommendedTlsSettings = true;
      appendHttpConfig = ''
        log_format json_combined escape=json '{"time":"$time_iso8601","remote":"$remote_addr",'
          '"method":"$request_method","uri":"$request_uri","status":$status,'
          '"ua":"$http_user_agent","rt":$request_time}';
        access_log syslog:server=unix:/dev/log,nohostname json_combined;
      ''
      + lib.optionalString (cfg.queryHtpasswdFile != null) ''
        # The read-only /obs/query/ paths (fleet triage).
        limit_req_zone $binary_remote_addr zone=obs_query:1m rate=1r/s;
        limit_conn_zone $binary_remote_addr zone=obs_query_conn:1m;
      '';

      # AdGuard Home web UI — HTTPS on tailscale0:3001, proxied to localhost:13001.
      # Dedicated port keeps it separate from the main vhost while sharing the cert.
      # onlySSL = true is required to trigger ssl_certificate/key insertion by the
      # NixOS nginx module (hasSSL = onlySSL || addSSL || forceSSL; explicit listen
      # alone does not set hasSSL).
      virtualHosts."adguard-ui" = {
        onlySSL = true;
        serverName = cfg.fqdn;
        listen = [
          {
            addr = "0.0.0.0";
            port = 3001;
            ssl = true;
          }
        ];
        sslCertificate = "${certDir}/homeserver-gcp.crt";
        sslCertificateKey = "${certDir}/homeserver-gcp.key";
        extraConfig = securityHeaders;
        locations."/" = proxy {
          target = "http://127.0.0.1:13001";
          websockets = true;
        };
      };

      virtualHosts.${cfg.fqdn} = {
        forceSSL = true;
        sslCertificate = "${certDir}/homeserver-gcp.crt";
        sslCertificateKey = "${certDir}/homeserver-gcp.key";

        extraConfig = securityHeaders;

        locations = {
          "= /".return = "302 /grafana/";
          "/".return = "404";

          "/grafana/" = proxy {
            target = "http://127.0.0.1:3000";
            websockets = true;
            extraConfig = lib.optionalString (cfg.grafanaAuthRequestUrl != null) ''
              auth_request /_grafana_auth;
              auth_request_set $grafana_user $upstream_http_x_auth_request_user;
              auth_request_set $grafana_name $upstream_http_x_auth_request_name;
              auth_request_set $grafana_email $upstream_http_x_auth_request_email;
              auth_request_set $grafana_role $upstream_http_x_auth_request_role;
              proxy_set_header X-WEBAUTH-USER $grafana_user;
              proxy_set_header X-WEBAUTH-NAME $grafana_name;
              proxy_set_header X-WEBAUTH-EMAIL $grafana_email;
              proxy_set_header X-WEBAUTH-ROLE $grafana_role;
            '';
          };

          # Grafana 13.x auth proxy sessions carry no persistent user_auth_token,
          # so the rotate endpoint always returns 401 ("user token not found").
          # The SPA treats that as an expired session and reloads immediately,
          # creating an infinite loop. Auth is still enforced by auth_request;
          # returning 200 here is safe because the proxy re-validates identity
          # on every upstream request anyway — there is nothing real to rotate.
          "= /grafana/api/user/auth-tokens/rotate" = lib.mkIf (cfg.grafanaAuthRequestUrl != null) {
            extraConfig = ''
              auth_request /_grafana_auth;
              ${securityHeaders}
              add_header Content-Type "application/json" always;
              return 200 '{}';
            '';
          };

          "= /_grafana_auth" = lib.mkIf (cfg.grafanaAuthRequestUrl != null) {
            proxyPass = cfg.grafanaAuthRequestUrl;
            extraConfig = ''
              internal;
              proxy_pass_request_body off;
              proxy_set_header Content-Length "";
              proxy_set_header X-Tailscale-Remote-Addr $remote_addr;
              proxy_set_header X-Original-URI $request_uri;
            '';
          };

          "/obs/" = {
            return = "404";
          };

          "= /obs/loki/loki/api/v1/push" = proxy {
            target = "http://127.0.0.1:3100/loki/api/v1/push";
            basicAuthFile = cfg.ingestHtpasswdFile;
          };

          "= /obs/prometheus/api/v1/write" = proxy {
            target = "http://127.0.0.1:9090/api/v1/write";
            basicAuthFile = cfg.ingestHtpasswdFile;
          };

          # Read-only queries for fleet triage: an allowlist of read APIs, GET
          # only, behind their own credential. Nothing here can write, delete
          # or reach Prometheus's admin or lifecycle endpoints.
          "~ ^/obs/query/loki/(loki/api/v1/(query|query_range|labels|label/[A-Za-z0-9_]+/values|series))$" =
            lib.mkIf (cfg.queryHtpasswdFile != null)
              (readOnlyQuery "http://127.0.0.1:3100");
          "~ ^/obs/query/prometheus/(api/v1/(query|query_range|labels|label/[A-Za-z0-9_]+/values|series|alerts|rules))$" =
            lib.mkIf (cfg.queryHtpasswdFile != null) (readOnlyQuery "http://127.0.0.1:9090");

        };
      };
    };
  };
}
