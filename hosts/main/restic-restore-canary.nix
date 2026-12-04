{ pkgs }:
# Each run downloads about 25 MB from B2, mostly index data (--no-cache).
pkgs.writeShellScript "restic-restore-canary" ''
  set -eu
  repositoryFile=$1
  machineId=$2
  ankiLocal=$3
  snapshotDir="$ankiLocal/restic-snapshot"
  restic() {
    ${pkgs.restic}/bin/restic --repository-file="$repositoryFile" --no-cache --retry-lock 30m "$@"
  }
  # The unit's private /tmp, removed with the unit.
  workdir=$(${pkgs.coreutils}/bin/mktemp -d /tmp/restic-restore-canary.XXXXXX)

  restic dump latest "$machineId" > "$workdir/machine-id"
  ${pkgs.diffutils}/bin/cmp "$workdir/machine-id" "$machineId"

  # A workspace with a live database must have a restorable copy, even when
  # snapshot preparation failed. Before first use there may be neither file.
  if [ ! -e "$ankiLocal/workspace/state.sqlite3" ]; then
    restic ls latest "$snapshotDir" > "$workdir/anki-ls"
    if ! ${pkgs.gnugrep}/bin/grep -Fxq "$snapshotDir/state.sqlite3" "$workdir/anki-ls"; then
      exit 0
    fi
  fi

  restic dump latest "$snapshotDir/state.sqlite3" > "$workdir/anki.sqlite3"
  # SQLite accepts a zero-byte file as a new empty database.
  if [ ! -s "$workdir/anki.sqlite3" ]; then
    echo "Restored Anki database is empty" >&2
    exit 1
  fi
  [ "$(${pkgs.sqlite}/bin/sqlite3 -readonly "$workdir/anki.sqlite3" 'PRAGMA integrity_check;')" = ok ]
''
