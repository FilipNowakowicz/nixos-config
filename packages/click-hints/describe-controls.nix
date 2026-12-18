# Wrap a Chromium-based app so that it describes its controls to the click hints.
# Without this flag it keeps them to itself, and the hints have to guess.
#
# A wrapper rather than the packages' own commandLineArgs: Spotify has none, and
# Discord's does nothing on Linux.
{
  makeWrapper,
  symlinkJoin,
}:
app:
symlinkJoin {
  inherit (app) name meta;
  paths = [ app ];
  nativeBuildInputs = [ makeWrapper ];
  postBuild = ''
    for program in $out/bin/*; do
      wrapProgram "$program" --add-flags --force-renderer-accessibility
    done
  '';
}
