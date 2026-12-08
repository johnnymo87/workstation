#!/usr/bin/env bash
# em-ci pressure sampler (eternal-machinery bead stue2). Read-only.
# usage: sample.sh OUT.tsv INTERVAL_S COUNT
# One row per (sample, cgroup): ts cg usage_usec mem_current cpu_some60 mem_some60 io_some60 cpu_full60 mem_full60
# cg "host" = root cgroup; also rows "meminfo" (MemTotal MemAvailable SwapUsed in KiB) and "load".
set -u
out=$1; iv=${2:-30}; n=${3:-60}
C=/sys/fs/cgroup
cgs="host user.slice system.slice machine.slice machine.slice/machine-emci.slice machine.slice/machine-pci.slice system.slice/nix-daemon.service user.slice/user-1000.slice"
psi() { # $1 file, $2 some|full -> avg60
  [ -r "$1" ] || { echo NA; return; }
  awk -v k="$2" '$1==k { for (i=2;i<=NF;i++) if ($i ~ /^avg60=/) { sub("avg60=","",$i); print $i } }' "$1"
}
for ((i = 0; i < n; i++)); do
  ts=$(date +%s)
  for cg in $cgs; do
    if [ "$cg" = host ]; then d=$C; else d=$C/$cg; fi
    [ -d "$d" ] || continue
    u=$(awk '$1=="usage_usec"{print $2}' "$d/cpu.stat" 2>/dev/null)
    if [ "$cg" = host ]; then
      m=NA; cp=/proc/pressure/cpu; mp=/proc/pressure/memory; ip=/proc/pressure/io
    else
      m=$(cat "$d/memory.current" 2>/dev/null || echo NA); cp=$d/cpu.pressure; mp=$d/memory.pressure; ip=$d/io.pressure
    fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$ts" "$cg" "${u:-NA}" "$m" \
      "$(psi "$cp" some)" "$(psi "$mp" some)" "$(psi "$ip" some)" "$(psi "$cp" full)" "$(psi "$mp" full)"
  done >>"$out"
  awk -v ts="$ts" '/^MemTotal:/{t=$2} /^MemAvailable:/{a=$2} /^SwapTotal:/{st=$2} /^SwapFree:/{sf=$2}
    END { printf "%s\tmeminfo\t%s\t%s\t%s\n", ts, t, a, st-sf }' /proc/meminfo >>"$out"
  printf '%s\tload\t%s\n' "$ts" "$(cut -d' ' -f1-3 /proc/loadavg)" >>"$out"
  sleep "$iv"
done
