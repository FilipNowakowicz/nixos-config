# nixpkgs up to 2026-12-24 builds VM disk images in an initrd that has kmod but
# not the libz it now links to, so no module loads there. Fixed upstream in
# NixOS/nixpkgs@252b151d94. Remove this once flake.lock is past that commit.
_final: prev: {
  vmTools = prev.vmTools.override {
    kmod = prev.kmod.overrideAttrs (old: {
      buildInputs = builtins.filter (input: input != prev.zlib) old.buildInputs;
      mesonFlags = old.mesonFlags ++ [ (prev.lib.mesonEnable "zlib" false) ];
    });
  };
}
