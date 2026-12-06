{
  description = "NixOS and Home Manager configuration";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

    flake-parts = {
      url = "github:hercules-ci/flake-parts";
      inputs.nixpkgs-lib.follows = "nixpkgs";
    };

    home-manager = {
      # Pair with the nixpkgs channel: nixos-unstable tracks Home Manager
      # `master`, a stable nixpkgs release branch tracks the matching
      # `release-XX.YY`. Mismatching them triggers HM release-version warnings.
      url = "github:nix-community/home-manager/master";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    nix-index-database = {
      url = "github:nix-community/nix-index-database";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    deploy-rs = {
      url = "github:serokell/deploy-rs";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    disko = {
      url = "github:nix-community/disko";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    sops-nix = {
      url = "github:Mic92/sops-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Without these it locks its own nixpkgs and Home Manager, which only
    # lengthen evaluation and lag ours by months.
    impermanence = {
      url = "github:nix-community/impermanence";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.home-manager.follows = "home-manager";
    };

    lanzaboote = {
      url = "github:nix-community/lanzaboote";
      inputs.nixpkgs.follows = "nixpkgs";
      # One git-hooks.nix in the lock: lanzaboote's dev hooks reuse ours.
      inputs.pre-commit.follows = "git-hooks";
    };

    git-hooks = {
      url = "github:cachix/git-hooks.nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    treefmt-nix = {
      url = "github:numtide/treefmt-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    inputs@{
      self,
      nixpkgs,
      flake-parts,
      deploy-rs,
      git-hooks,
      treefmt-nix,
      ...
    }:
    let
      defaultSystem = "x86_64-linux";

      hostRegistry = import ./lib/hosts.nix;

      inherit (nixpkgs) lib;

      pkgsHelper = import ./flake/pkgs.nix { inherit nixpkgs; };
      inherit (pkgsHelper) mkPkgs overlays;

      pkgs = mkPkgs { system = defaultSystem; };

      invariants = import ./lib/invariants.nix { inherit lib pkgs; };
      aclGen = import ./lib/acl.nix { inherit lib; };

      # This fleet's tailnet policy, rendered by `packages.tailscale-acl` and
      # checked by `invariants-registry-security`.
      tailnetAcl = aclGen.mkAcl {
        inherit hostRegistry;
        # CI runners are external to the NixOS host registry, but use a
        # pre-approved Tailscale tag to reach the homeserver over SSH;
        # `ci-builder` reaches only gcp-builder. A phone tagged `phone` reaches
        # only KDE Connect on main and ntfy on homeserver-gcp, plus the exit
        # node below.
        externalTags = [
          "ci"
          "ci-builder"
          # The phone, which pairs with main over KDE Connect.
          "phone"
          # The tablet, which streams main's desktop with Moonlight.
          "tablet"
        ];
        # Only the owner's own devices may route through an exit node: devices
        # logged in as an admin user, the workstation, and the phone (the main
        # user of the homeserver exit node). CI and the builder get no internet
        # access over the tailnet.
        exitNodeUsers = [
          "autogroup:admin"
          "tag:phone"
          "tag:workstation"
        ];
      };

      hostOutputs = import ./flake/hosts.nix {
        inherit
          inputs
          self
          nixpkgs
          lib
          hostRegistry
          overlays
          ;
        inherit (inputs)
          home-manager
          sops-nix
          ;
      };

      inherit (hostOutputs)
        allNixosConfigs
        ciNixosConfigs
        ;

      deployOutputs = import ./flake/deploy.nix {
        inherit
          deploy-rs
          lib
          hostRegistry
          allNixosConfigs
          ciNixosConfigs
          ;
      };

      inherit (deployOutputs)
        allDeployNodes
        ciDeployNodes
        ;

      checkOutputs = import ./flake/checks.nix {
        inherit
          lib
          pkgs
          nixpkgs
          inputs
          hostRegistry
          allNixosConfigs
          ciNixosConfigs
          invariants
          tailnetAcl
          self
          ;
      };

      inherit (checkOutputs)
        ciTestsFor
        invariantChecks
        inventoryHostAssertions
        samples
        ;
    in
    flake-parts.lib.mkFlake { inherit inputs; } {
      systems = [ defaultSystem ];

      perSystem =
        { system, self', ... }:
        let
          pkgs = mkPkgs { inherit system; };
        in
        import ./flake/dev.nix {
          inherit
            lib
            pkgs
            system
            nixpkgs
            git-hooks
            treefmt-nix
            hostRegistry
            allNixosConfigs
            tailnetAcl
            deploy-rs
            ciDeployNodes
            invariantChecks
            inventoryHostAssertions
            self'
            ;
          flakeInputs = inputs;
        };

      flake = {
        # ── NixOS Configurations ────────────────────────────────────────────
        nixosConfigurations = ciNixosConfigs;

        # ── Deploy-RS ───────────────────────────────────────────────────────
        deploy.nodes = allDeployNodes;

        # ── CI-only derivations ─────────────────────────────────────────────
        # Keep these out of `packages` and `checks`: `nix flake check` inspects
        # both outputs, which defeats path-gating and can trip VM-test eval.
        legacyPackages.${defaultSystem} = {
          ciTests = ciTestsFor defaultSystem;
          # `nix build .#samples.inventory` regenerates docs/samples/inventory.sample.json.
          inherit samples;
        };

        # ── Reusable pure-function libraries ────────────────────────────────
        # Identifier-free helper libraries that evaluate with stock
        # `nixpkgs.lib` and no fleet context, so they can be imported into a
        # separate flake. Boundary tests (`lib-dashboards`, `lib-generators`)
        # prove they build outside the personal host assembly. See
        # `docs/modules/lib-helpers.md`.
        lib = {
          acl = aclGen;
          dashboards = import ./lib/dashboards.nix;
          generators = import ./lib/generators.nix { inherit lib; };
        };

        # ── Modules ─────────────────────────────────────────────────────────
        # One list for both namespaces; see flake/public-modules.nix for the
        # self-containment rule and the support tiers.
        inherit (import ./flake/public-modules.nix) nixosModules homeModules;
      };
    };
}
