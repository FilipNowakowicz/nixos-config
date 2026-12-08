# fintrack's overview page: one self-contained HTML file that fintrack
# (FilipNowakowicz/finance-tracking) builds on the laptop and uploads here
# after each sync. This host only receives and serves it.
#
# - Upload: the primary user rsyncs the file into `dir` over SSH, as fintrack
#   already does for the Spotify data. The directory is setgid to its own
#   group, whose only member is nginx, so a new file is readable by its owner
#   and the web server and by no other account. The stale check gets only
#   traverse (x) on the directory, through an ACL, to stat the file.
# - Serving: nginx, with the Tailscale certificate, on its own port that the
#   firewall opens on tailscale0 only. A separate port lets the tailnet ACL
#   admit exactly the workstation and the phone (lib/hosts.nix), without also
#   admitting the phone to Grafana on 443.
# - Personal financial data that fintrack can always rebuild, so it is kept out
#   of restic (checks.nix), and is served with no-store so browsers keep no copy.
# - An hourly check alerts through ntfy when the page is older than
#   `staleAfterHours`, or has never arrived, and repeats once a day.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.profiles.homeserverFintrackOverview;
  gen = import ../../lib/generators.nix { inherit lib; };
  ntfy = import ../../lib/ntfy.nix { };
  name = "fintrack-overview";
  file = "${cfg.dir}/overview.html";
  checkName = "${name}-stale-check";
  checkGroup = "${name}-check";

  staleCheck = pkgs.writeShellApplication {
    name = checkName;
    runtimeInputs = with pkgs; [
      coreutils
      curl
    ];
    text = ''
      state=$STATE_DIRECTORY
      now=$(date +%s)
      # A first-seen stamp makes "never uploaded" alert too, instead of
      # staying silent forever.
      [[ -s $state/first-seen ]] || echo "$now" >"$state/first-seen"

      if [[ -e ${file} ]]; then
        updated=$(stat -c %Y ${file})
        what="The fintrack overview was last uploaded"
      else
        updated=$(<"$state/first-seen")
        what="No fintrack overview has been uploaded since this check started"
      fi
      age_hours=$(((now - updated) / 3600))

      if ((age_hours < ${toString cfg.staleAfterHours})); then
        rm -f "$state/last-alert"
        exit 0
      fi
      # One alert a day while it stays stale.
      if [[ -s $state/last-alert ]] && ((now - $(<"$state/last-alert") < 86400)); then
        exit 0
      fi

      curl -fsS --retry 3 \
        --config <(printf 'header = "Authorization: Bearer %s"\n' "$(<"$CREDENTIALS_DIRECTORY/ntfy_token")") \
        -H "Title: fintrack overview is stale" \
        -H "Priority: default" \
        -H "Tags: ${ntfy.tags "homeserver"}" \
        -d "$what $age_hours hours ago. Run a fintrack sync on the laptop, or check its upload." \
        ${lib.escapeShellArg ntfy.localTopicUrl} >/dev/null
      echo "$now" >"$state/last-alert"
    '';
  };
in
{
  options.profiles.homeserverFintrackOverview = {
    enable = lib.mkEnableOption "serving fintrack's overview page on the tailnet";

    fqdn = lib.mkOption {
      type = lib.types.str;
      description = "Tailnet name the page is served under, matching the Tailscale certificate.";
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 8444;
      description = "HTTPS port on tailscale0; lib/hosts.nix grants it to the workstation and phone.";
    };

    dir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/${name}";
      description = "Directory fintrack uploads overview.html into.";
    };

    staleAfterHours = lib.mkOption {
      type = lib.types.ints.positive;
      default = 48;
      description = "Alert when the page has not been uploaded for this many hours.";
    };

    sslCertificate = lib.mkOption { type = lib.types.str; };
    sslCertificateKey = lib.mkOption { type = lib.types.str; };

    ntfyTokenFile = lib.mkOption {
      type = lib.types.path;
      description = "Runtime file with an ntfy access token that may publish to the fleet topic.";
    };
  };

  config = lib.mkIf cfg.enable {
    users = {
      groups.${name} = { };
      groups.${checkGroup} = { };
      users.nginx.extraGroups = [ name ];
    };

    # setgid: rsync's temporary file, and so the renamed page, takes the
    # directory's group rather than the uploader's.
    systemd.tmpfiles.rules = [
      "d ${cfg.dir} 2750 ${config.profiles.primaryUser} ${name} -"
      "a+ ${cfg.dir} - - - - group:${checkGroup}:--x"
    ];

    services.nginx.virtualHosts.${name} = {
      onlySSL = true;
      serverName = cfg.fqdn;
      listen = [
        {
          addr = "0.0.0.0";
          inherit (cfg) port;
          ssl = true;
        }
      ];
      inherit (cfg) sslCertificate sslCertificateKey;
      root = cfg.dir;
      # The page is self-contained: inline styles and scripts, data: images,
      # no requests anywhere. The policy keeps it that way.
      #
      # The firewall admits 8444 on tailscale0 only, but nginx binds every
      # address, so the access rules also refuse this host's own processes
      # (loopback, or a connection to its own tailnet address) and anything
      # from outside the tailnet ranges.
      extraConfig = ''
        if ($remote_addr = $server_addr) { return 403; }
        allow 100.64.0.0/10;
        allow fd7a:115c:a1e0::/48;
        deny all;
        add_header Strict-Transport-Security "max-age=31536000; includeSubDomains" always;
        add_header Content-Security-Policy "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data:; font-src data:; frame-ancestors 'none'; base-uri 'none'; form-action 'none'" always;
        add_header X-Frame-Options "DENY" always;
        add_header X-Content-Type-Options "nosniff" always;
        add_header Referrer-Policy "no-referrer" always;
        add_header Cache-Control "no-store" always;
      '';
      locations = {
        "= /".extraConfig = "try_files /overview.html =404;";
        "/".return = "404";
      };
    };

    networking.firewall.interfaces.tailscale0.allowedTCPPorts = [ cfg.port ];

    systemd = {
      services.${checkName} = {
        description = "Alert when the fintrack overview page has not been uploaded";
        after = [ "ntfy-sh.service" ];
        serviceConfig = {
          Type = "oneshot";
          DynamicUser = true;
          # Traverse-only on the directory (tmpfiles ACL): it can stat the
          # page but not read it.
          SupplementaryGroups = [ checkGroup ];
          StateDirectory = checkName;
          LoadCredential = [ "ntfy_token:${toString cfg.ntfyTokenFile}" ];
          ExecStart = lib.getExe staleCheck;
        };
      };
      timers.${checkName} = gen.systemd.timer { schedule = "hourly"; };
    };

    services.hardened.${checkName} = { };
  };
}
