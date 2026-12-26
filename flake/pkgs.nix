{ nixpkgs }:
let
  # Local packages nixpkgs does not ship, available as `pkgs.<name>` on every
  # host and in `packages.<system>`.
  overlays = [
    (_: prev: {
      fleet = prev.callPackage ../packages/fleet { };
      lazyactions = prev.callPackage ../packages/lazyactions { };
    })
    # anki 26.11 does not build in the pinned nixpkgs: one wheel is missing from
    # its offline set. Remove once flake.lock is past NixOS/nixpkgs@aef1842d94.
    (_: prev: {
      anki = prev.anki.overrideAttrs (old: {
        env = old.env // {
          UV_FIND_LINKS = "${old.env.UV_FIND_LINKS},${prev.python3.pkgs.meteorjson.dist}";
        };
      });
    })
  ];
in
{
  inherit overlays;

  mkPkgs =
    {
      system,
      config ? {
        allowUnfree = true;
      },
    }:
    import nixpkgs {
      inherit
        config
        overlays
        system
        ;
    };
}
