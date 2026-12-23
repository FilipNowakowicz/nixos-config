# Copies of live SQLite databases for the restic backup, made through SQLite's
# backup API, never by copying the file. Each runs as the user so no root-owned
# journal appears beside the database, writes mode 0600 into a 0700 directory,
# and swaps the copy in only once integrity_check passes.
#
# A failed copy leaves the previous one in place and does not fail the whole
# workstation backup, so the backup's own alert and age never show it. It is
# posted instead: once per database, until that one works again.
{
  lib,
  pkgs,
  # Prefix that runs a command as the databases' owner.
  asUser,
  # Remembers what has been posted; must survive a reboot.
  stateDir,
  ntfyUrl,
  ntfyTags,
  tokenFile,
  # { name, db, dir }: copy `db` into `dir`.
  databases,
  curl ? lib.getExe pkgs.curl,
}:
let
  copy =
    {
      name,
      db,
      dir,
    }:
    pkgs.writeShellScript "${name}-snapshot-user" ''
      set -eu
      umask 077
      sqlite=${pkgs.sqlite}/bin/sqlite3
      ${pkgs.coreutils}/bin/install -d -m 0700 ${dir}
      tmp=${dir}/${baseNameOf db}.tmp
      ${pkgs.coreutils}/bin/rm -f "$tmp"
      "$sqlite" -readonly ${db} ".backup '$tmp'"
      [ "$("$sqlite" -readonly "$tmp" 'PRAGMA integrity_check;')" = ok ]
      ${pkgs.coreutils}/bin/mv -f "$tmp" ${dir}/${baseNameOf db}
    '';
in
pkgs.writeShellScript "sqlite-snapshots" ''
  # No `set -e`: nothing here may fail the backup.
  export PATH=${lib.makeBinPath [ pkgs.coreutils ]}:$PATH
  mkdir -p ${stateDir}
  new=()

  snapshot() { # $1=name $2=database $3=copy script $4=its copy
    if [ ! -e "$2" ]; then
      # Never used here, or gone since it was last copied.
      [ -e "$4" ] || return 0
      echo "$1-snapshot: $2 is missing" >&2
    elif ${asUser} "$3"; then
      rm -f ${stateDir}/"$1".failed
      return 0
    fi
    echo "$1-snapshot: snapshot failed; backing up the previous one" >&2
    [ -e ${stateDir}/"$1".failed ] || new+=("$1")
  }

  post() {
    local token
    token=$(cat ${tokenFile}) || return 1
    ${curl} --fail --silent --show-error --max-time 10 --retry 2 --retry-delay 2 \
      --config <(printf 'header = "Authorization: Bearer %s"\n' "$token") \
      -H "Title: Database copy for the backup failed on main" \
      -H "Priority: high" -H ${lib.escapeShellArg "Tags: ${ntfyTags}"} \
      --data-binary "$1" ${lib.escapeShellArg ntfyUrl} >/dev/null
  }

  ${lib.concatMapStrings (d: ''
    snapshot ${d.name} ${d.db} ${copy d} ${d.dir}/${baseNameOf d.db}
  '') databases}
  # Marked only once posted, so one that could not go out is tried tomorrow.
  if [ "''${#new[@]}" -gt 0 ]; then
    if post "Not copied: ''${new[*]}. The backup keeps the previous copy, which gets older. Check: journalctl -u restic-backups-local. Said once until it works again."; then
      for name in "''${new[@]}"; do touch ${stateDir}/"$name".failed; done
    else
      echo "sqlite-snapshots: could not post to ntfy; trying again next backup" >&2
    fi
  fi
  exit 0
''
