# Observability Stack

`nixosModules.observability-stack` exposes the reusable monitoring profile from this
repo. It keeps the existing `profiles.observability` option tree so hosts that
already import the profile do not need a migration.

## Importing from your own flake

Add this flake as an input and import the module(s) you need. The client
imports the stack module it configures, so a shipping-only host needs just
`observability-client`; importing both is also fine.

```nix
# flake.nix
{
  inputs.nixos-fleet.url = "github:FilipNowakowicz/nixos-config";

  outputs =
    {
      nixpkgs,
      nixos-fleet,
      ...
    }:
    {
      nixosConfigurations.example = nixpkgs.lib.nixosSystem {
        system = "x86_64-linux";
        modules = [
          nixos-fleet.nixosModules.observability-stack
          nixos-fleet.nixosModules.observability-client
          ./configuration.nix
        ];
      };
    };
}
```

Or, inside a module that already receives `inputs`:

```nix
{
  imports = [
    inputs.nixos-fleet.nixosModules.observability-stack
    inputs.nixos-fleet.nixosModules.observability-client
  ];
}
```

## Local single-node stack

Use this mode when Grafana, Loki, Prometheus, Alertmanager and Alloy all run on one host.

```nix
{
  imports = [
    inputs.nixos-fleet.nixosModules.observability-stack
  ];

  profiles.observability = {
    enable = true;
    grafana = {
      enable = true;
      adminPasswordFile = config.sops.secrets.grafana_admin_password.path;
      secretKeyFile = config.sops.secrets.grafana_secret_key.path;
    };
    loki.enable = true;
    alerts.enable = true;
    collectors = {
      metrics.enable = true;
      logs.enable = true;
    };
  };
}
```

Dashboards are declared under `profiles.observability.dashboards`. Built-in
dashboards default to disabled and can be enabled or replaced by host-level
configuration.

## Remote client mode

`nixosModules.observability-client` configures a host to ship metrics and logs to a central stack. The domain, URL paths, username, group, and secret
backend are explicit options.

```nix
{
  imports = [
    inputs.nixos-fleet.nixosModules.observability-client
  ];

  profiles.observability-client = {
    enable = true;
    remoteEndpoint = {
      host = "observability.example.ts.net";
      metricsPath = "/obs/prometheus/api/v1/write";
      logsPath = "/obs/loki/loki/api/v1/push";
    };
    ingestAuth = {
      username = "telemetry";
      group = "telemetry-ingest";
      passwordFile = config.age.secrets.observability-ingest-password.path;
    };
  };
}
```

The client module does not create secrets itself. Declare the password secret with sops-nix, agenix, or another backend
at the host boundary, then pass that path into `ingestAuth`.

## Decision: minimal personal-server stack

Issue [#474](https://github.com/FilipNowakowicz/nixos-config/issues/474),
following the homeserver design review (#459), removes **Mimir, Tempo and the
OpenTelemetry collector**, including the OTLP trace pipeline. Keep **Prometheus
as the single metrics store, Loki, Grafana, Alloy for logs, node and blackbox
exporters, AdGuard, and NixOS rather than containers**. (The GitHub recovery
runner kept by #474 was removed later, in #627.)
The tailnet DNS policy is unchanged.

This is a small personal server. Only Grafana and AdGuard application data are
backed up independently; multiple telemetry backends add failure modes and
upkeep without corresponding value. There are no applications producing useful
traces, and one server does not need horizontally scalable metrics storage.
Mimir's ring configuration caused a boot crash loop during the GCP project move.
Revisit only with a new reason: several hosts needing shared long-term metrics
beyond one Prometheus, or a self-written service requiring distributed tracing.
The `observabilityStaysMinimal` invariant checks every registry host and rejects
`services.mimir`, `services.tempo` or `services.opentelemetry-collector` enablement.
Their names remain only here and in that guard and its regression tests.

### Migration (done)

The cutover finished in November 2026: Prometheus keeps 30 days, accepts
remote write on the authenticated `/obs/prometheus/api/v1/write` route,
evaluates the shared rules and alerts through the loopback Alertmanager (ntfy
since #630). Old Mimir/Tempo state is gone from the homeserver; only an empty
`/var/lib/private/opentelemetry-collector` directory remains. Never remove
`/var/lib/prometheus2`, `/var/lib/alertmanager`, `/var/lib/loki`,
`/var/lib/grafana` or AdGuard state. Learning records about the old stack in
`.agents/learning/candidates/archive/` are superseded by this decision (#475).
