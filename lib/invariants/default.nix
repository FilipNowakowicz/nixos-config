# Fleet-wide invariants: rules every host is held to, and the helpers that turn
# a list of named checks into a pass/fail derivation (`invariants-<host>`).
# A rule that guards one host lives in hosts/<name>/checks.nix instead.
#
# The files are one attribute set split by topic, so a rule in one file may use
# any name from another through `self`; a name defined twice is an error.
{ lib, pkgs }:
lib.fix (
  self:
  let
    parts = map (file: import file { inherit lib pkgs self; }) [
      ./core.nix
      ./registry.nix
      ./network.nix
      ./system.nix
    ];
  in
  lib.foldl' (
    acc: part:
    let
      dup = builtins.attrNames (builtins.intersectAttrs acc part);
    in
    if dup == [ ] then acc // part else throw "lib/invariants: defined twice: ${toString dup}"
  ) { } parts
)
