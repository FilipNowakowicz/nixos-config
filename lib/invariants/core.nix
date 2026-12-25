# Generic helpers: results, messages, and turning a list of named checks into
# a pass/fail derivation.
{
  lib,
  pkgs,
  self,
  ...
}:
let
  inherit (self)
    require
    formatList
    normalizeCheckResult
    evaluateAssertions
    ;
in
{
  # One requirement: a condition, and the message shown when it does not hold.
  require = passed: message: { inherit passed message; };

  # Several requirements as one result that reports every one that failed.
  requireAll =
    results:
    let
      failed = lib.filter (r: !r.passed) results;
    in
    require (failed == [ ]) (lib.concatMapStringsSep "; " (r: r.message) failed);

  requirePaths =
    actual: expected:
    let
      missing = lib.subtractLists actual expected;
    in
    require (missing == [ ]) "missing expected path(s): ${formatList missing}";

  formatList = values: lib.concatStringsSep ", " values;

  formatIntList = values: formatList (map builtins.toString values);

  uniqueSorted = values: lib.sort builtins.lessThan (lib.unique values);

  normalizeCheckResult =
    assertionName: result:
    if builtins.isBool result then
      {
        passed = result;
        message = assertionName;
      }
    else if builtins.isAttrs result && result ? passed then
      {
        inherit (result) passed;
        # A requirement's message says what is wrong, so a pass shows the name.
        message = if result.passed then assertionName else result.message or assertionName;
      }
    else
      throw "Invariant '${assertionName}' must return a bool or { passed; message; }";

  evaluateAssertions =
    assertions: config:
    map (
      a:
      let
        normalized = normalizeCheckResult a.name (a.check config);
      in
      {
        inherit (a) name;
        inherit (normalized) passed message;
      }
    ) assertions;

  mkInvariantCheck =
    hostName: assertions: config:
    let
      results = evaluateAssertions assertions config;
      failures = lib.filter (r: !r.passed) results;
      errorMsg = lib.concatMapStringsSep "\n" (
        f: if f.message == "" || f.message == f.name then "  ✗ ${f.name}" else "  ✗ ${f.name}: ${f.message}"
      ) failures;
    in
    if failures == [ ] then
      pkgs.runCommand "invariant-check-${hostName}-pass" { } "touch $out"
    else
      pkgs.runCommand "invariant-check-${hostName}-fail" { } ''
        echo "Invariant check failed for '${hostName}':"
        echo "${errorMsg}"
        exit 1
      '';
}
