# Fails unless the file is an intact Grafana database with data in it. An
# empty file passes SQLite's integrity check, so that check alone accepted
# backups without a single table. Every Grafana database has at least the
# organisation it creates on its first start.
{ pkgs }:
pkgs.writeShellScript "grafana-snapshot-check" ''
  set -eu
  db=$1
  sqlite="${pkgs.sqlite}/bin/sqlite3 -readonly"
  [ "$($sqlite "$db" 'PRAGMA integrity_check;')" = ok ] || {
    echo "Grafana's database copy is corrupt" >&2
    exit 1
  }
  orgs=$($sqlite "$db" 'SELECT count(*) FROM org;') || orgs=0
  [ "$orgs" -ge 1 ] || {
    echo "Grafana's database copy has no data" >&2
    exit 1
  }
''
