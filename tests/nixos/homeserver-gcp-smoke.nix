# Smoke test for the homeserver-gcp reverse-proxy routing and auth boundaries.
# Boots a stripped-down node that imports the real nginx module so location-block
# changes are caught automatically, but replaces sops-backed secrets with
# in-store test files and generates a throwaway self-signed TLS cert.
{
  nixpkgs,
  system,
  ...
}:
let
  pkgs = import nixpkgs { inherit system; };

  testFqdn = "homeserver-gcp.test";

  # SHA1 htpasswd entry for admin:test.
  testHtpasswd = pkgs.writeText "test-htpasswd" "admin:{SHA}qUqP5cyxm6YcTAhz05Hph5gvu9M=";
  # SHA1 htpasswd entry for triage:query, fleet triage's read-only queries.
  testQueryHtpasswd = pkgs.writeText "test-query-htpasswd" "triage:{SHA}fNkUjsWlUtv2jeWm3rz45Nl023I=";

  testGrafanaPassword = pkgs.writeText "grafana-admin-pw" "test";
  # Grafana requires a secret key of at least 32 characters.
  testGrafanaSecretKey = pkgs.writeText "grafana-secret-key" "smoke-test-secret-key-padding!!!";

  ntfy = import ../../lib/ntfy.nix { };
  ntfyUrl = "https://${testFqdn}:${toString ntfy.port}";
  # ntfy tokens are tk_ plus 29 characters.
  ntfyToken = name: builtins.substring 0 32 "tk_smoke${name}00000000000000000000000000000000";
  ntfyTokenFiles = pkgs.lib.genAttrs [
    "main"
    "builder"
    "homeserver"
  ] (name: pkgs.writeText "ntfy-token-${name}" (ntfyToken name));
  ntfyPhonePassword = pkgs.writeText "ntfy-phone-password" "smoke-phone-password";

  # ntfy answers through nginx on its own TLS port, refuses anonymous access,
  # and gives each credential only its own grant on the fleet topic.
  ntfyChecks = ''
    def ntfy_status(args, path="/${ntfy.topic}/json?poll=1"):
        return server.succeed(
            f"curl -sk -o /dev/null -w '%{{http_code}}' {args} '${ntfyUrl}{path}'"
        ).strip()

    poll_main = "curl -fsSk -u :${ntfyToken "main"} '${ntfyUrl}/${ntfy.topic}/json?poll=1'"

    server.wait_until_succeeds(
        "curl -fsSk ${ntfyUrl}/v1/health | jq -e .healthy", timeout=60
    )
    for status in (ntfy_status(""), ntfy_status("-X POST -d anonymous", "/${ntfy.topic}")):
        assert status in ("401", "403"), f"anonymous access answered {status}"
    assert ntfy_status("-u :tk_unknown00000000000000000000000") in ("401", "403")

    # The builder token only publishes, the phone only reads, main does both.
    assert ntfy_status(
        "-X POST -H 'Title: smoke builder' -d built -u :${ntfyToken "builder"}", "/${ntfy.topic}"
    ) == "200"
    assert ntfy_status("-u :${ntfyToken "builder"}") == "403"
    assert ntfy_status("-u phone:smoke-phone-password") == "200"
    assert ntfy_status("-X POST -d phone -u phone:smoke-phone-password", "/${ntfy.topic}") == "403"
    assert ntfy_status("-u phone:wrong-password") == "401"
    assert ntfy_status("-X POST -d main -u :${ntfyToken "main"}", "/${ntfy.topic}") == "200"
    server.succeed(f"{poll_main} | jq -se 'any(.[]; .title == \"smoke builder\")'")

    # A failed unit posts a titled, tagged, high-priority message.
    server.fail("systemctl start smoke-fails.service")
    server.wait_until_succeeds(
        f"{poll_main} | jq -se 'any(.[]; .title == \"smoke-fails failed on server\""
        " and .priority == 4 and (.tags | index(\"source-homeserver\")))'",
        timeout=60,
    )
  '';

  # fintrack's side of the Spotify poller: the commands its push_token and pull
  # run over SSH. The VM can't reach Spotify, so the run ends as a long outage,
  # after the reconnect reminder has gone through the sandbox to ntfy.
  spotifyChecks = ''
    spotify = "/var/lib/spotify-poller"
    server.succeed("systemctl start spotify-poller.service")  # no token yet: skipped
    server.succeed(
        "jq -n --arg at \"$(date -u -d '171 days ago' +%Y-%m-%dT%H:%M:%S+00:00)\""
        " '{client_id: \"id\", refresh_token: \"secret\", connected_at: $at}'"
        " | su user -c 'sudo install -m 600 -o spotify-poller -g spotify-poller"
        f" /dev/stdin {spotify}/token.json'"
    )
    server.fail("systemctl start spotify-poller.service")
    server.succeed(
        f"{poll_main} | jq -se 'any(.[]; .title == \"Reconnect Spotify soon\""
        " and (.tags | index(\"source-homeserver\")))'"
    )

    server.succeed(
        f"systemd-run --wait -p User=spotify-poller -p UMask=0027 ${pkgs.coreutils}/bin/touch {spotify}/raw/smoke.json"
    )
    server.succeed(
        f"su user -c 'rsync -a --ignore-existing --exclude=.* --chmod=D700,F600 {spotify}/raw/ /tmp/pulled/'"
    )
    server.succeed("test -f /tmp/pulled/smoke.json")
    server.fail(f"su user -c 'cat {spotify}/token.json'")
  '';

  # fintrack's upload as it runs it (rsync as the primary user), what may read
  # the page, the vhost refusing local clients (a single VM has no tailnet
  # address to be admitted from), and the stale alert.
  fintrackChecks = ''
    overview = "/var/lib/fintrack-overview/overview.html"
    server.succeed("systemctl start fintrack-overview-stale-check.service")  # just started: quiet
    server.succeed("echo '<p>smoke</p>' > /tmp/overview.html && chmod 600 /tmp/overview.html && chown user /tmp/overview.html")
    server.succeed(f"su user -c 'rsync -t --perms --chmod=F640 /tmp/overview.html {overview}'")
    assert server.succeed(f"stat -c '%a %U %G' {overview}").strip() == "640 user fintrack-overview"
    server.succeed(f"su -s /bin/sh nginx -c 'cat {overview}' | grep -q smoke")
    server.fail(f"su -s /bin/sh spotify-poller -c 'cat {overview}'")
    for path in ("/", "/overview.html", "/missing"):
        status = server.succeed(
            f"curl -sk -o /dev/null -w '%{{http_code}}' https://${testFqdn}:8444{path}"
        )
        assert status == "403", f"{path}: {status}"

    server.succeed(f"touch -d '3 days ago' {overview}")
    server.succeed("systemctl start fintrack-overview-stale-check.service")
    server.succeed(
        f"{poll_main} | jq -se 'any(.[]; .title == \"fintrack overview is stale\""
        " and (.tags | index(\"source-homeserver\")))'"
    )
  '';

  # Phone usage uploads. A network namespace plays the tailnet's other end, on an
  # interface named tailscale0 so the host's own firewall rule admits it: the
  # phone has a tailnet address, the stranger has not.
  phoneUsageChecks = ''
    server.succeed(
        "ip netns add phone",
        # With a fixed address: udev gives the link a new one otherwise, and when
        # that lands after the ping below the phone keeps sending to the old one.
        "ip link add tailscale0 address 02:00:00:00:00:01 type veth peer name eth0 netns phone",
        "ip addr add 100.64.0.1/24 dev tailscale0",
        "ip addr add 192.0.2.1/24 dev tailscale0",
        "ip link set tailscale0 up",
        "ip -n phone addr add 100.64.0.2/24 dev eth0",
        "ip -n phone addr add 192.0.2.2/24 dev eth0",
        "ip -n phone link set eth0 up",
        "head -c 2000000 /dev/urandom > /tmp/usage",
    )
    usage = "/var/lib/phone-usage"
    first, second = "usage-1700000000000.ndjson.gz", "usage-1700000000001.ndjson.gz"

    def phone(path, args="", host="100.64.0.1"):
        return server.succeed(
            f"ip netns exec phone curl -sk -o /tmp/answer -w '%{{http_code}}' {args}"
            f" --resolve ${testFqdn}:8444:{host} https://${testFqdn}:8444{path}"
        ).strip()

    put = "-T /tmp/usage"
    server.wait_until_succeeds("ip netns exec phone ping -c 1 100.64.0.1", timeout=30)
    server.succeed("systemctl start phone-usage-stale-check.service")  # no file yet: quiet
    assert phone(f"/phone-usage/{first}", put) == "201"
    assert phone(f"/phone-usage/{first}", put) == "204"
    server.succeed(f"cmp /tmp/usage {usage}/{first}")

    # Nothing but an upload under the agreed name.
    for args in ("", "-I", "-X DELETE", "-X POST -d x", "-X MKCOL"):
        status = phone(f"/phone-usage/{first}", args)
        assert status == "403", f"{args}: {status}"
    for other in ("usage-1.ndjson.gz", "usage-1700000000000.ndjson.gz.sh", "x/" + first, "other", ""):
        for args in (put if other else "-X PUT -d x", ""):
            status = phone(f"/phone-usage/{other}", args)
            assert status == "404", f"{other} {args}: {status}"
    assert phone(f"/phone-usage/../fintrack-overview/{first}", f"--path-as-is {put}") == "404"
    assert server.succeed(f"ls -A {usage}").split() == [first]

    # The same virtual host still serves the overview page, and only to the tailnet.
    assert phone("/") == "200"
    server.succeed("grep -q smoke /tmp/answer")
    assert phone(f"/phone-usage/{second}", put, host="192.0.2.1") == "403"
    for host in ("127.0.0.1", "100.64.0.1"):
        status = server.succeed(
            f"curl -sk -o /dev/null -w '%{{http_code}}' {put} --resolve ${testFqdn}:8444:{host}"
            f" https://${testFqdn}:8444/phone-usage/{second}"
        )
        assert status == "403", f"{host}: {status}"
    server.fail(f"test -e {usage}/{second}")

    # fintrack's collection, and who else can read the files.
    assert server.succeed(f"stat -c '%a %U %G' {usage}/{first}").strip() == "640 nginx phone-usage"
    server.succeed(
        "su user -c \"rsync -a --ignore-existing --include='usage-*.ndjson.gz' --exclude='*'"
        f" {usage}/ /tmp/collected/\""
    )
    server.succeed(f"cmp /tmp/usage /tmp/collected/{first}")
    server.fail(f"su -s /bin/sh spotify-poller -c 'ls {usage}'")
    server.succeed(
        f"systemd-run --wait -p DynamicUser=yes -p SupplementaryGroups=phone-usage-check ${pkgs.coreutils}/bin/ls {usage}"
    )
    server.fail(
        f"systemd-run --wait -p DynamicUser=yes -p SupplementaryGroups=phone-usage-check ${pkgs.coreutils}/bin/cat {usage}/{first}"
    )

    stale = f"{poll_main} | jq -se 'any(.[]; .title == \"phone usage records are stale\")'"
    server.succeed(f"touch -d '6 days ago' {usage}/{first}")
    server.succeed("systemctl start phone-usage-stale-check.service")
    server.fail(stale)
    server.succeed(f"touch -d '8 days ago' {usage}/{first}")
    server.succeed("systemctl start phone-usage-stale-check.service")
    server.succeed(stale)
  '';

  # Throwaway attic cache keypair; the JWT key is generated at boot.
  smokeCacheKeypair = pkgs.writeText "smoke-cache-keypair" "smoke-cache-1:BydnatGgj4Kg6gYoCgb7XziABuW7pma+ZP/khOQMpXq6MfcvA/fJjognckEw6vZ2J0War9KY9BIAK9FnaLN6jA==";
  smokeCachePublicKey = "smoke-cache-1:ujH3LwP3yY6IJ3JBMOr2didFmq/SmPQSACvRZ2izeow=";
  atticLoopback = "127.0.0.1:18180";
in
(import "${nixpkgs}/nixos/lib/testing-python.nix" {
  inherit system pkgs;
}).runTest
  {
    name = "homeserver-gcp-smoke";

    # python3 would bring its manual, which nixpkgs does not always have built.
    defaults.documentation.doc.enable = false;

    nodes.server =
      { pkgs, lib, ... }:
      {
        imports = [
          ../../hosts/homeserver-gcp/nginx.nix
          ../../hosts/homeserver-gcp/ntfy.nix
          ../../hosts/homeserver-gcp/spotify-poller.nix
          ../../hosts/homeserver-gcp/fintrack-overview.nix
          ../../hosts/homeserver-gcp/phone-usage.nix
          ../../modules/nixos/profiles/meta.nix
          ../../modules/nixos/profiles/observability
          ../../modules/nixos/services/systemd-failure-notify.nix
          ../../hosts/homeserver-gcp/attic.nix
          # The real attic module with local storage instead of GCS.
          {
            profiles.homeserverAttic = {
              enable = true;
              fqdn = testFqdn;
              publicKey = smokeCachePublicKey;
              environmentFile = "/run/attic-smoke.env";
              signingKeyFile = smokeCacheKeypair;
              storage = {
                type = "local";
                path = "/var/lib/atticd/storage";
              };
            };
            # The attic client (rustls) rejects the throwaway self-signed
            # cert, and it follows the server's advertised api-endpoint, so
            # the push goes to atticd over loopback; Nix's reads go through
            # nginx.
            services.atticd.settings = {
              allowed-hosts = lib.mkForce [
                testFqdn
                atticLoopback
              ];
              api-endpoint = lib.mkForce "http://${atticLoopback}/";
            };
          }
        ];

        profiles = {
          homeserverGcpNginx = {
            enable = true;
            fqdn = testFqdn;
            ingestHtpasswdFile = testHtpasswd;
            queryHtpasswdFile = testQueryHtpasswd;
            grafanaAuthRequestUrl = "http://127.0.0.1:3180/auth";
          };

          # The real ntfy server, with throwaway credentials.
          homeserverGcpNtfy = {
            enable = true;
            fqdn = testFqdn;
            phonePasswordFile = ntfyPhonePassword;
            tokenFiles = ntfyTokenFiles;
            tokenAccess = {
              main = "rw";
              builder = "wo";
              homeserver = "wo";
            };
          };

          homeserverSpotifyPoller = {
            enable = true;
            ntfyTokenFile = ntfyTokenFiles.homeserver;
          };

          homeserverFintrackOverview = {
            enable = true;
            fqdn = testFqdn;
            sslCertificate = "/var/lib/nginx-certs/homeserver-gcp.crt";
            sslCertificateKey = "/var/lib/nginx-certs/homeserver-gcp.key";
            ntfyTokenFile = ntfyTokenFiles.homeserver;
          };

          homeserverPhoneUsage = {
            enable = true;
            ntfyTokenFile = ntfyTokenFiles.homeserver;
          };

          observability = {
            enable = true;
            grafana = {
              enable = true;
              adminPasswordFile = testGrafanaPassword;
              secretKeyFile = testGrafanaSecretKey;
            };
            loki.enable = true;
            alerts.enable = true;
            # As on the host: alerts reach the local ntfy server and its template.
            alertWebhookUrl = "${ntfy.localTopicUrl}?template=fleet-alert&tags=${ntfy.tags "homeserver"}";
            alertWebhookBearerTokenFile = ntfyTokenFiles.homeserver;
            watchdogUrlFile = "/run/smoke-watchdog-url";
            collectors = {
              metrics.enable = true;
              blackbox = {
                enable = true;
                probes = {
                  grafana-auth-boundary = {
                    url = "https://${testFqdn}/grafana/";
                    expectedStatusCodes = [ 200 ];
                    skipTLSVerify = true;
                  };
                };
                # A local dnsmasq stands in for AdGuard: the probe resolves a
                # name it serves, which also proves the dns module config loads.
                dnsProbes.adguard = {
                  target = "127.0.0.1:53";
                  queryName = "probe.smoke.test";
                };
              };
            };
          };
        };

        # The login fintrack uses, with the host's passwordless sudo.
        users.users.user = {
          isNormalUser = true;
          extraGroups = [ "wheel" ];
        };
        security.sudo.wheelNeedsPassword = false;

        users.groups.alertmanager-webhook = { };
        systemd.services = {
          smoke-fails = {
            serviceConfig = {
              Type = "oneshot";
              ExecStart = "${pkgs.coreutils}/bin/false";
            };
          };
          alertmanager = {
            requires = [ "smoke-webhook.service" ];
            after = [ "smoke-webhook.service" ];
            serviceConfig.SupplementaryGroups = [ "alertmanager-webhook" ];
          };
          smoke-webhook = {
            wantedBy = [ "multi-user.target" ];
            preStart = ''
              echo http://127.0.0.1:19093/watchdog > /run/smoke-watchdog-url
              chown root:alertmanager-webhook /run/smoke-watchdog-url
              chmod 0440 /run/smoke-watchdog-url
            '';
            script = ''
              exec ${pkgs.python3}/bin/python3 - <<'PYTHON'
              from http.server import BaseHTTPRequestHandler, HTTPServer
              class Handler(BaseHTTPRequestHandler):
                  def do_POST(self):
                      body = self.rfile.read(int(self.headers['Content-Length']))
                      with open('/tmp/webhook-received', 'ab') as output:
                          output.write(self.path.encode() + b' ' + body + b'\n')
                      self.send_response(200)
                      self.end_headers()
              HTTPServer(('127.0.0.1', 19093), Handler).serve_forever()
              PYTHON
            '';
          };
          attic-smoke-env = {
            before = [ "atticd.service" ];
            requiredBy = [ "atticd.service" ];
            serviceConfig = {
              Type = "oneshot";
              RemainAfterExit = true;
            };
            script = ''
              umask 077
              key=$(${pkgs.openssl}/bin/openssl genrsa -traditional 2048 | ${pkgs.coreutils}/bin/base64 -w0)
              printf 'ATTIC_SERVER_TOKEN_RS256_SECRET_BASE64=%s\n' "$key" > /run/attic-smoke.env
            '';
          };
          smoke-test-tls-cert = {
            description = "Generate self-signed TLS cert for smoke test";
            before = [ "nginx.service" ];
            wantedBy = [ "nginx.service" ];
            serviceConfig = {
              Type = "oneshot";
              RemainAfterExit = true;
              ExecStart = pkgs.writeShellScript "gen-smoke-cert" ''
                mkdir -p /var/lib/nginx-certs
                ${pkgs.openssl}/bin/openssl req -x509 -newkey rsa:2048 \
                  -keyout /var/lib/nginx-certs/homeserver-gcp.key \
                  -out /var/lib/nginx-certs/homeserver-gcp.crt \
                  -days 1 -nodes -subj '/CN=${testFqdn}' \
                  -addext 'subjectAltName=DNS:${testFqdn}'
                chmod 640 /var/lib/nginx-certs/homeserver-gcp.key
                chown root:nginx /var/lib/nginx-certs/homeserver-gcp.key
              '';
            };
          };
          smoke-test-grafana-auth = {
            description = "Stub Grafana auth_request helper";
            wantedBy = [ "multi-user.target" ];
            before = [ "nginx.service" ];
            serviceConfig = {
              ExecStart = pkgs.writeShellScript "smoke-test-grafana-auth" ''
                exec ${pkgs.python3}/bin/python - <<'PY'
                from http.server import BaseHTTPRequestHandler, HTTPServer

                class Handler(BaseHTTPRequestHandler):
                    def do_GET(self):
                        self.send_response(204)
                        self.send_header("X-Auth-Request-User", "viewer@example.com")
                        self.send_header("X-Auth-Request-Email", "viewer@example.com")
                        self.send_header("X-Auth-Request-Name", "Smoke Viewer")
                        self.send_header("X-Auth-Request-Role", "Viewer")
                        self.end_headers()

                    def log_message(self, fmt, *args):
                        pass

                HTTPServer(("127.0.0.1", 3180), Handler).serve_forever()
                PY
              '';
              Restart = "always";
            };
          };
        };

        services = {
          # A failed unit posts to ntfy as the homeserver does.
          systemd-failure-notify = {
            enable = true;
            source = "homeserver";
            ntfy = {
              url = ntfy.localTopicUrl;
              tokenFile = ntfyTokenFiles.homeserver;
            };
            services = [ "smoke-fails" ];
          };

          dnsmasq = {
            enable = true;
            resolveLocalQueries = false;
            settings = {
              no-resolv = true;
              listen-address = "127.0.0.1";
              bind-interfaces = true;
              address = "/probe.smoke.test/192.0.2.53";
            };
          };
          prometheus = {
            retentionTime = "30d";
            globalConfig.evaluation_interval = "1s";
            rules = [
              (builtins.toJSON {
                groups = [
                  {
                    name = "smoke";
                    rules = [
                      {
                        alert = "SmokeNotification";
                        expr = "vector(1)";
                        labels = {
                          severity = "critical";
                          host = "smoke-host";
                        };
                        annotations.summary = "Smoke alert summary";
                      }
                      {
                        alert = "SmokeTitled";
                        expr = "vector(1)";
                        labels = {
                          severity = "critical";
                          host = "smoke-host";
                        };
                        annotations = {
                          title = "smoke.service failed";
                          summary = "Smoke titled summary";
                        };
                      }
                    ];
                  }
                ];
              })
            ];
            extraFlags = [ "--web.enable-remote-write-receiver" ];
          };
          grafana.settings."auth.proxy" = {
            enabled = true;
            header_name = "X-WEBAUTH-USER";
            header_property = "email";
            auto_sign_up = true;
            sync_ttl = 0;
            whitelist = "127.0.0.1";
            headers = "Name:X-WEBAUTH-NAME Role:X-WEBAUTH-ROLE Email:X-WEBAUTH-EMAIL";
          };
          grafana.settings.server = {
            domain = lib.mkForce testFqdn;
            root_url = "https://%(domain)s/grafana/";
            serve_from_sub_path = true;
          };

        };

        # Generate a throwaway self-signed cert before nginx starts.

        environment.etc = {
          "remote-write-http.yaml".text = builtins.toJSON {
            basic_auth = {
              username = "admin";
              password = "test";
            };
            tls_config.insecure_skip_verify = true;
          };
          "remote-write-marker.prom".text = "ingress_smoke_marker{source=\"nginx\"} 474\n";
        };

        networking.hosts."127.0.0.1" = [ testFqdn ];

        environment.systemPackages = [
          pkgs.curl
          pkgs.python3
          pkgs.jq
          pkgs.rsync
          pkgs.prometheus.cli
          pkgs.attic-client
          pkgs.attic-server
          pkgs.sqlite
        ];
      };

    testScript = builtins.concatStringsSep "\n" [
      "import os"
      ""
      "if not os.path.exists('/dev/kvm'):"
      "  raise Exception('/dev/kvm missing: refusing to pass without booting the VM')"
      ""
      "start_all()"
      ""
      "server.wait_for_unit(\"grafana.service\")"
      "server.wait_for_unit(\"prometheus.service\")"
      "server.wait_for_unit(\"alertmanager.service\")"
      "server.wait_for_unit(\"prometheus-blackbox-exporter.service\")"
      "server.wait_for_unit(\"dnsmasq.service\")"
      "server.wait_for_unit(\"smoke-test-grafana-auth.service\")"
      "server.wait_for_unit(\"nginx.service\")"
      "server.wait_for_unit(\"ntfy-sh.service\")"
      ''
        # attic: atticd-init creates the cache with the trusted key, twice
        # without harm, and nginx serves it on the cache port.
        server.wait_for_unit("atticd.service")
        # Each uploaded chunk is looked up by hash, not by scanning all of them.
        plan = server.succeed("sqlite3 /var/lib/atticd/server.db \"EXPLAIN QUERY PLAN SELECT id FROM chunk WHERE chunk_hash='x' AND state='V' AND compression='zstd' LIMIT 1;\"")
        assert "fleet-chunk-hash-state (chunk_hash=? AND state=?)" in plan, plan
        server.succeed("sqlite3 /var/lib/atticd/server.db .indexes | grep -q fleet-object-nar-id")
        server.succeed("systemctl start atticd-init.service")
        server.succeed("systemctl start atticd-init.service")
        server.succeed("journalctl -u atticd-init.service | grep -q 'configured; public key ${smokeCachePublicKey}'")

        # A write lock on attic's database that outlasts atticd-init's old
        # retry budget (about 80 s), as after a switch on 2026-12-18: the
        # cache-config PATCH gets 500s until it lifts, and the unit still
        # succeeds. The wait runs behind the other checks, in a unit that keeps
        # the result; it is read below.
        server.succeed("(echo 'BEGIN IMMEDIATE;'; sleep 100; echo 'COMMIT;') | sqlite3 /var/lib/atticd/server.db >/dev/null 2>&1 &")
        server.wait_until_fails("sqlite3 /var/lib/atticd/server.db 'BEGIN IMMEDIATE; COMMIT;'")
        server.succeed("systemd-run --no-block --unit=locked-atticd-init -p Type=oneshot -p RemainAfterExit=yes systemctl start atticd-init.service")
      ''
      ntfyChecks
      spotifyChecks
      fintrackChecks
      phoneUsageChecks
      ""
      "# / -> redirects to Grafana"
      "server.wait_until_succeeds("
      "  \"curl -sk https://${testFqdn}/ -o /dev/null -w '%{http_code} %{redirect_url}'\""
      "  \" | grep -qE '^302 https://[^/]+/grafana/$'\","
      "  timeout=30,"
      ")"
      ""
      "# /grafana/ -> Grafana sub-path routing works"
      "# A fresh Grafana database runs ~800 migrations before Grafana listens:"
      "# 82s alone on a laptop, longer on the builder running checks in parallel."
      "server.wait_until_succeeds("
      "  \"curl -sk https://${testFqdn}/grafana/ -o /dev/null -w '%{http_code}'\""
      "  \" | grep -q '^200'\","
      "  timeout=300,"
      ")"
      ""
      "# Exact ingest routes require credentials."
      "ingest_paths = ["
      "    \"/obs/loki/loki/api/v1/push\","
      "    \"/obs/prometheus/api/v1/write\","
      "]"
      "for path in ingest_paths:"
      "    server.succeed("
      "      f\"curl -sk https://${testFqdn}{path} -o /dev/null -w '%{{http_code}}'\""
      "      f\" | grep -q '^401'\""
      "    )"
      ""
      "# Authenticated ingest reaches a backend instead of nginx's auth or deny fallback."
      "for path in ingest_paths:"
      "    server.succeed("
      "      f\"curl -sk -X POST -u admin:test https://${testFqdn}{path} -o /dev/null -w '%{{http_code}}'\""
      "      f\" | grep -qE '^(200|204|400|405|415)$'\""
      "    )"
      ""
      "# Broader observability APIs are denied even with ingest credentials."
      "for path in ["
      "    \"/obs/loki/\","
      "    \"/obs/loki/loki/api/v1/query\","
      "    \"/obs/prometheus/\","
      "    \"/obs/prometheus/api/v1/query\","
      "]:"
      "    server.succeed("
      "      f\"curl -sk -u admin:test https://${testFqdn}{path} -o /dev/null -w '%{{http_code}}'\""
      "      f\" | grep -q '^404'\""
      "    )"
      ""
      "# Read-only queries (fleet triage): their own credential, GET only, an"
      "# allowlist of read APIs, nothing else under /obs/query/."
      "query = \"/obs/query/prometheus/api/v1/query?query=up\""
      "loki_labels = \"/obs/query/loki/loki/api/v1/labels\""
      "for creds, want in ((\"\", \"401\"), (\"-u admin:test\", \"401\"), (\"-u triage:query\", \"200\")):"
      "    for path in (query, loki_labels):"
      "        server.wait_until_succeeds("
      "          f\"curl -sk {creds} 'https://${testFqdn}{path}' -o /dev/null -w '%{{http_code}}'\""
      "          f\" | grep -q '^{want}$'\","
      "          timeout=90,"
      "        )"
      "server.succeed(f\"curl -fsSk -u triage:query 'https://${testFqdn}{query}' | jq -e '.status == \\\"success\\\"'\")"
      "server.succeed(f\"curl -sk -u triage:query -X POST 'https://${testFqdn}{query}' -o /dev/null -w '%{{http_code}}' | grep -q '^403$'\")"
      "for path in ("
      "    \"/obs/query/prometheus/api/v1/admin/tsdb/delete_series\","
      "    \"/obs/query/prometheus/api/v1/write\","
      "    \"/obs/query/prometheus/-/quit\","
      "    \"/obs/query/loki/loki/api/v1/push\","
      "    \"/obs/query/loki/loki/api/v1/delete\","
      "):"
      "    server.succeed("
      "      f\"curl -sk -u triage:query https://${testFqdn}{path} -o /dev/null -w '%{{http_code}}'\""
      "      f\" | grep -q '^404'\""
      "    )"
      "# Rate and concurrency limits: a burst of 40 is partly refused with 429."
      "codes = server.succeed("
      "  f\"seq 40 | xargs -P 20 -I{{}} curl -sk -u triage:query 'https://${testFqdn}{query}' -o /dev/null -w '%{{http_code}}\\\\n'\""
      ")"
      "assert '429' in codes.split(), codes"
      "assert '200' in codes.split(), codes"
      ""
      "server.wait_until_succeeds("
      "  '''python3 - <<\\'PY\\'"
      "import json"
      "import urllib.request"
      ""
      "for probe in (\"grafana-auth-boundary\", \"adguard\"):"
      "    with urllib.request.urlopen("
      "        \"http://127.0.0.1:9090/api/v1/query?query=probe_success%7Bprobe%3D%22\""
      "        + probe"
      "        + \"%22%7D\""
      "    ) as response:"
      "        payload = json.load(response)"
      "    result = payload[\"data\"][\"result\"]"
      "    assert result, probe"
      "    assert result[0][\"value\"][1] == \"1\", (probe, result)"
      "PY''',"
      "  timeout=90,"
      ")"
      ""
      "server.succeed('promtool push metrics --http.config.file=/etc/remote-write-http.yaml --remote-write.path=/obs/prometheus/api/v1/write https://homeserver-gcp.test /etc/remote-write-marker.prom')"
      "server.wait_until_succeeds('curl -fsS \\'http://127.0.0.1:9090/api/v1/query?query=ingress_smoke_marker\\' | jq -e \\'.data.result[0].value[1] == \"474\"\\'', timeout=90)"
      "server.wait_until_succeeds('curl -fsS \\'http://127.0.0.1:9090/api/v1/query?query=up%7Bjob%3D%22node%22%2Chost%3D%22server%22%7D\\' | jq -e \\'.data.result[0].value[1] == \"1\"\\'', timeout=90)"
      "server.succeed('curl -fsS http://127.0.0.1:9090/api/v1/rules | jq -e \\'[.data.groups[].rules[].name] | index(\"SystemdUnitFailed\") != null\\'')"
      "server.wait_until_succeeds('curl -fsS http://127.0.0.1:9090/api/v1/alertmanagers | jq -e \\'.data.activeAlertmanagers | any(.url == \"http://127.0.0.1:9093/api/v2/alerts\")\\'', timeout=90)"
      ""
      "# Alerts arrive in ntfy formatted by the fleet-alert template, with the"
      "# priority taken from the severity and the source tags from the URL."
      "server.wait_until_succeeds(f\"{poll_main} | jq -se 'any(.[]; .title == \\\"[FIRING] SmokeNotification on smoke-host\\\" and .message == \\\"Smoke alert summary\\\" and .priority == 5 and (.tags | index(\\\"source-homeserver\\\")))'\", timeout=120)"
      "server.wait_until_succeeds(f\"{poll_main} | jq -se 'any(.[]; .title == \\\"[FIRING] smoke.service failed on smoke-host\\\" and .message == \\\"Smoke titled summary\\\" and .priority == 5 and (.tags | index(\\\"source-homeserver\\\")))'\", timeout=120)"
      ""
      "# The stack scrapes its own components (Grafana under its sub-path)."
      "for job in (\"alertmanager\", \"grafana\", \"loki\", \"exporter-blackbox\"):"
      "    server.wait_until_succeeds("
      "      f\"curl -fsS 'http://127.0.0.1:9090/api/v1/query?query=up%7Bjob%3D%22{job}%22%7D'\""
      "      f\" | jq -e '.data.result[0].value[1] == \\\"1\\\"'\","
      "      timeout=90,"
      "    )"
      ""
      "server.wait_until_succeeds('curl -fsS http://127.0.0.1:9090/api/v1/rules | jq -e \\'[.data.groups[].rules[] | select(.health == \"ok\") | .name] | contains([\"DnsProbeFailed\", \"ScrapeTargetDown\", \"GcpBuilderLeftRunning\", \"Watchdog\"])\\'', timeout=120)"
      ""
      "# Watchdog reaches only its own dead-man's-switch receiver."
      "server.wait_until_succeeds('grep -q \\'^/watchdog .*\"alertname\":\"Watchdog\"\\' /tmp/webhook-received', timeout=150)"
      "server.fail(f\"{poll_main} | grep -q Watchdog\")"
      "server.fail('grep -q \\'^/alerts .*\"alertname\":\"Watchdog\"\\' /tmp/webhook-received')"
      ''

        # The attic database lock from above: the start waited it out.
        server.wait_for_unit("locked-atticd-init.service")
        server.succeed("sqlite3 /var/lib/atticd/server.db 'BEGIN IMMEDIATE; COMMIT;'")
        server.succeed("journalctl -u atticd -g 'database is locked' -q | grep -q .")
        cache = "https://${testFqdn}:8443/fleet"
        tls = "NIX_SSL_CERT_FILE=/var/lib/nginx-certs/homeserver-gcp.crt"
        nix = "nix --extra-experimental-features nix-command"
        server.succeed(f"curl -fsS --cacert /var/lib/nginx-certs/homeserver-gcp.crt {cache}/nix-cache-info | grep -qx 'Priority: 41'")

        # Push a small and a chunked path, as the builder's watch-store does.
        server.succeed(
          "set -a; . /run/attic-smoke.env; atticadm -f /etc/atticd/admin.toml make-token"
          " --sub smoke --validity '1 hour' --push fleet --pull fleet > /tmp/push-token"
        )
        small = server.succeed("readlink -f /etc/atticd/admin.toml").strip()
        big = "${pkgs.jq}"
        server.succeed(f"attic login smoke http://${atticLoopback} \"$(cat /tmp/push-token)\" && attic push smoke:fleet {small} {big}")

        # Substitution through nginx: signed by the cache key, byte-exact NARs.
        for path in (small, big):
          server.succeed(f"{tls} {nix} store verify --no-contents --store {cache} --trusted-public-keys '${smokeCachePublicKey}' {path}")
          server.succeed(f"test \"$({tls} {nix} store dump-path --store {cache} {path} | sha256sum)\" = \"$(nix-store --dump {path} | sha256sum)\"")

        # nginx streams uploads of any size to atticd (its default limit is 1 MiB).
        server.succeed("head -c 3000000 /dev/zero > /tmp/big-body")
        code = server.succeed("curl -sk -o /dev/null -w '%{http_code}' -X PUT --data-binary @/tmp/big-body ${"https://${testFqdn}:8443"}/_api/v1/upload-path").strip()
        assert code != "413", code
      ''
    ];
  }
