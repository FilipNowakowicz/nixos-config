# The registry's remote-builder spec, in the form `nix --builders` takes:
# nixos-switch-main --remote and nixos-auto-update's large builds use it.
{
  config,
  lib,
  hostRegistry,
}:
let
  builder = hostRegistry.gcp-builder;
  inherit (builder.remoteBuilder) maxJobs speedFactor supportedFeatures;
in
lib.concatStringsSep " " [
  "ssh-ng://${builder.deploy.sshUser}@${builder.tailnetFQDN}"
  builder.system
  config.sops.secrets.gcp_builder_build_key.path
  (toString maxJobs)
  (toString speedFactor)
  (lib.concatStringsSep "," supportedFeatures)
]
