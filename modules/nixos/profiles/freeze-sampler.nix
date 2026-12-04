# Leaves evidence of what was running before a freeze or forced reboot.
#
# Every 30 seconds it writes three journal lines tagged `freeze-sampler`:
# the commands using the most CPU over a 2-second window, those holding the
# most resident memory (both summed per command name), and pressure, load,
# available memory and swap. Command names only, never arguments, which can
# hold secrets. The journal records the boot ID, so after a hard reboot
# `journalctl -b -1 -t freeze-sampler` shows the run-up to the freeze.
#
# Each sample is synced to disk, since journald otherwise flushes only every
# five minutes and a forced power-off would lose exactly the minutes that
# matter. It is attribution evidence, not proof of cause: a process using the
# most memory may be the victim of pressure rather than its source.
{ pkgs, ... }:
let
  sample = pkgs.writeShellApplication {
    name = "freeze-sample";
    runtimeInputs = with pkgs; [
      coreutils
      gawk
      procps
    ];
    text = ''
      export LC_ALL=C

      # Joins "value<TAB>command" rows, largest first, into one line. Each
      # journal line is written whole: journald splits a line written in parts.
      top_rows() {
        sort -rn | head -n 8 | awk -F'\t' '{ printf "%s%s %s", (NR > 1 ? ", " : ""), $2, $1 }'
      }

      # top's first frame averages since each process started; the second
      # covers the 2-second delay. COMMAND (field 12 on) is the name only.
      cpu=$(top -b -n 2 -d 2 -w 512 | awk '
        /^ *PID +USER/ { frame++; next }
        frame == 2 && NF >= 12 {
          cmd = $12
          for (i = 13; i <= NF; i++) cmd = cmd " " $i
          cpu[cmd] += $9
        }
        END { for (c in cpu) if (cpu[c] >= 0.5) printf "%.1f\t%s\n", cpu[c], c }
      ' | top_rows)
      echo "cpu%: $cpu"

      rss=$(ps -eo rss=,comm= | awk '
        { rss = $1; sub(/^ *[0-9]+ /, ""); mem[$0] += rss }
        END { for (c in mem) if (mem[c] >= 10240) printf "%d\t%s\n", mem[c] / 1024, c }
      ' | top_rows)
      echo "rss MiB: $rss"

      avg10() { awk -v kind="$2" '$1 == kind { sub(/avg10=/, "", $2); print $2 }' "/proc/pressure/$1"; }
      read -r load1 load5 load15 _ < /proc/loadavg
      awk -v loadavg="$load1 $load5 $load15" \
        -v cpu="$(avg10 cpu some)" \
        -v mem="$(avg10 memory some)/$(avg10 memory full)" \
        -v io="$(avg10 io some)/$(avg10 io full)" '
        { kb[$1] = $2 }
        END {
          printf "pressure avg10 some/full: cpu %s mem %s io %s; load %s; available %d MiB; swap used %d MiB\n",
            cpu, mem, io, loadavg, kb["MemAvailable:"] / 1024, (kb["SwapTotal:"] - kb["SwapFree:"]) / 1024
        }
      ' /proc/meminfo
    '';
  };
in
{
  systemd = {
    services.freeze-sampler = {
      description = "Log the top CPU and memory users for freeze attribution";
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${sample}/bin/freeze-sample";
        # Push this sample (and everything before it) to disk now.
        ExecStartPost = "+${pkgs.systemd}/bin/journalctl --sync";
        SyslogIdentifier = "freeze-sampler";
        DynamicUser = true;
        # Keep sampling when the machine is struggling, which is the point.
        Nice = -5;
        IOSchedulingClass = "best-effort";
        IOSchedulingPriority = 0;
        # It has to see every process, so no ProtectProc/ProcSubset.
        CapabilityBoundingSet = "";
        NoNewPrivileges = true;
        PrivateTmp = true;
        PrivateDevices = true;
        PrivateNetwork = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectKernelLogs = true;
        ProtectControlGroups = true;
        ProtectClock = true;
        ProtectHostname = true;
        RestrictAddressFamilies = [ "AF_UNIX" ];
        RestrictNamespaces = true;
        RestrictRealtime = true;
        LockPersonality = true;
        MemoryDenyWriteExecute = true;
        SystemCallArchitectures = "native";
        SystemCallFilter = [ "@system-service" ];
      };
    };

    timers.freeze-sampler = {
      description = "Sample the top CPU and memory users every 30 seconds";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "30s";
        OnUnitActiveSec = "30s";
        AccuracySec = "1s";
      };
    };
  };
}
