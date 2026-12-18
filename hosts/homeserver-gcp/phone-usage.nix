# Phone usage records: a phone app uploads small files over the tailnet, and
# fintrack on the laptop rsyncs them back as the primary user. This host only
# keeps them in between.
#
# - Upload: PUT /phone-usage/usage-<13 digits>.ndjson.gz on the fintrack
#   overview's virtual host (fintrack-overview.nix), so it shares that port,
#   certificate and tailnet grant. Every other method and name is refused, so
#   nothing can be read back or deleted over HTTPS.
# - Reading: nginx owns the directory, which is setgid to its own group. The
#   primary user is the group's only member, so no other account can read it.
# - Personal data that the laptop already backs up after collecting it, so it is
#   kept out of restic (checks.nix). Nothing is pruned: it grows by about 100 KB
#   a day.
# - A daily check alerts through ntfy when the newest file is older than
#   `staleAfterDays`. It stays quiet until the first file has arrived.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.profiles.homeserverPhoneUsage;
  gen = import ../../lib/generators.nix { inherit lib; };
  ntfy = import ../../lib/ntfy.nix { };
  name = "phone-usage";
  # nginx appends the request path, /phone-usage/<file>, to its root.
  root = "/var/lib";
  checkName = "${name}-stale-check";
  checkGroup = "${name}-check";

  staleCheck = pkgs.writeShellApplication {
    name = checkName;
    runtimeInputs = with pkgs; [
      coreutils
      curl
      findutils
    ];
    text = ''
      newest=$(find ${cfg.dir} -maxdepth 1 -name 'usage-*.ndjson.gz' -printf '%Ts\n' | sort -n | tail -n 1)
      [[ -n $newest ]] || exit 0
      age_days=$((($(date +%s) - newest) / 86400))
      ((age_days >= ${toString cfg.staleAfterDays})) || exit 0

      curl -fsS --retry 3 \
        --config <(printf 'header = "Authorization: Bearer %s"\n' "$(<"$CREDENTIALS_DIRECTORY/ntfy_token")") \
        -H "Title: phone usage records are stale" \
        -H "Priority: default" \
        -H "Tags: ${ntfy.tags "homeserver"}" \
        -d "The phone last uploaded usage records $age_days days ago. Check that it is on the tailnet and the app is running." \
        ${lib.escapeShellArg ntfy.localTopicUrl} >/dev/null
    '';
  };
in
{
  options.profiles.homeserverPhoneUsage = {
    enable = lib.mkEnableOption "receiving phone usage records on the tailnet";

    dir = lib.mkOption {
      type = lib.types.str;
      default = "${root}/${name}";
      readOnly = true;
      description = "Directory the uploaded files land in; its last component is also the URL path.";
    };

    staleAfterDays = lib.mkOption {
      type = lib.types.ints.positive;
      default = 7;
      description = "Alert when the newest file is this many days old. The phone may be off the tailnet for days.";
    };

    ntfyTokenFile = lib.mkOption {
      type = lib.types.path;
      description = "Runtime file with an ntfy access token that may publish to the fleet topic.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = config.profiles.homeserverFintrackOverview.enable;
        message = "profiles.homeserverPhoneUsage adds a location to the fintrack overview's virtual host, so it needs profiles.homeserverFintrackOverview.";
      }
    ];

    users = {
      groups.${name} = { };
      groups.${checkGroup} = { };
      users.${config.profiles.primaryUser}.extraGroups = [ name ];
    };

    services.nginx.virtualHosts.fintrack-overview.locations.${''~ "^/${name}/usage-[0-9]{13}\.ndjson\.gz$"''}.extraConfig =
      ''
        root ${root};
        dav_methods PUT;
        dav_access user:rw group:r;
        client_max_body_size 32m;
        # Applies to other methods only. A PUT keeps the virtual host's rules
        # (tailnet clients only), which a location inherits as long as it has
        # no allow or deny of its own: do not add one here.
        limit_except PUT {
          deny all;
        }
      '';

    systemd = {
      # setgid: an upload takes the directory's group rather than nginx's. The
      # check may list the directory (tmpfiles ACL), not read the files.
      tmpfiles.rules = [
        "d ${cfg.dir} 2750 ${config.services.nginx.user} ${name} -"
        "a+ ${cfg.dir} - - - - group:${checkGroup}:r-x"
      ];

      services = {
        nginx.serviceConfig.ReadWritePaths = [ cfg.dir ];

        ${checkName} = {
          description = "Alert when no phone usage records have arrived for a while";
          after = [ "ntfy-sh.service" ];
          serviceConfig = {
            Type = "oneshot";
            DynamicUser = true;
            SupplementaryGroups = [ checkGroup ];
            LoadCredential = [ "ntfy_token:${toString cfg.ntfyTokenFile}" ];
            ExecStart = lib.getExe staleCheck;
          };
        };
      };
      timers.${checkName} = gen.systemd.timer { schedule = "daily"; };
    };

    services.hardened.${checkName} = { };
  };
}
