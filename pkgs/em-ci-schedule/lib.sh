# shellcheck shell=bash
# em-ci cloudbox switch (eternal-machinery beads evos1, stue2). Sourced by the
# cloudbox controller (controller.sh) and the toggle CLI (em-ci-cloudbox.sh);
# tested by test.sh. GNU date required.
#
# Two layers:
#   1. the repo variable CLOUDBOX_CI, Jonathan's override (emci_sched_eval):
#        auto | on | off | on until <time> | off until <time>
#   2. under auto, PRESSURE from everything on cloudbox that is not this CI
#      (emci_pressure_decide, fed by emci_measure on cloudbox): cloudbox takes
#      CI while the rest of the box leaves room for it, and stops taking new
#      jobs when the rest of the box needs the CPU or memory. Not the clock.
#
# Markers (the controller publishes them as runner labels; devbox's failover
# reads them, hosts/devbox/em-ci-failover.sh):
#   off: em-ci-off-until-<epoch|never>  the earliest this off turns on again
#   on:  em-ci-on-until-<epoch|never>   a lease: the controller renews it while
#        it runs, so a marker well past its epoch means it has stopped.

emci_tz() { echo "${EMCI_TZ:-America/New_York}"; }

# Fail loudly when the zone is unknown: glibc silently falls back to UTC.
emci_check_tz() {
  [ -e "${TZDIR:-/usr/share/zoneinfo}/$(emci_tz)" ] || {
    echo "em-ci schedule: time zone $(emci_tz) not found under ${TZDIR:-/usr/share/zoneinfo}" >&2; return 1; }
}

# OUTPUT of emci_sched_eval (one line): <on|off|auto> <marker|-> <reason...>
#   on/off: forced by the variable; marker = its `until`, or never.
#   auto:   pressure decides (marker -); also for an unset, lapsed or
#           unreadable value, and the reason says which.
emci_auto() { echo "auto - ${1}cloudbox yields to pressure"; }

emci_sched_eval() { # $1 value, $2 now
  local v mode rest t
  v=$(tr -s ' \t\n' ' ' <<<"${1:-}"); v=${v# }; v=${v% }
  mode=${v%% *}; rest=""
  [ "$mode" = "$v" ] || rest=${v#* }
  case "$mode" in
    ""|auto)
      [ -z "$rest" ] || { emci_auto "unrecognised value '$v', auto: "; return; }
      emci_auto "auto: "; return ;;
    on|off) ;;
    *) emci_auto "unrecognised value '$v', auto: "; return ;;
  esac
  if [ -z "$rest" ]; then
    echo "$mode never forced $mode (no end)"
    return
  fi
  case "$rest" in
    "until "*) ;;
    *) emci_auto "unrecognised value '$v', auto: "; return ;;
  esac
  t=${rest#until }
  if [[ $t =~ ^@[0-9]+$ ]]; then t=${t#@}
  elif [[ $t =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}(:[0-9]{2})?(Z|[+-][0-9]{2}:?[0-9]{2})$ ]] &&
       t=$(date -d "$t" +%s 2>/dev/null); then :
  else
    emci_auto "until needs ISO 8601 with an offset or @epoch in '$v', auto: "; return
  fi
  if [ "$2" -ge "$t" ]; then
    emci_auto "'$v' has lapsed, auto: "; return
  fi
  echo "$mode $t forced $mode until $(TZ=$(emci_tz) date -d "@$t" '+%a %F %H:%M %Z')"
}

# ---- pressure ---------------------------------------------------------------
# Thresholds (env, set by modules/em-ci-runners.nix from `schedule.pressure`).
# "Others" is everything on the host except the CI slice: Jonathan's agent
# sessions and their builds, private-ci, the nix-daemon, system services.
#   EMCI_P_CORES_HI/LO   CPU use outside EMCI_CPU_EXCLUDE_CGROUP (machine.slice:
#                        both CI tenants; private-ci is pinned to CPUs em-ci
#                        never uses, so its load is not one em-ci can relieve),
#                        cores, mean over the last EMCI_P_CORES_WINDOW_S
#   EMCI_P_MEM_HI/LO     others' memory in use, GiB (MemTotal - MemAvailable,
#                        less the CI slice's anon+shmem)
#   EMCI_P_CPU_PSI_HI/LO EMCI_AGENTS_CGROUP's cpu.pressure some avg60, %
#                        (user.slice: the agents' tool commands and builds)
#   EMCI_P_MEM_PSI_HI/LO the host's memory pressure some avg60, %
#   EMCI_P_CORES_WINDOW_S  what the cores are averaged over. Not one pass: a
#                        one-minute burst (a session's test run, a build) then
#                        cost CI 15+ min each time. 12-25..12-29: 38 of the 43
#                        bursts at 8+ cores lasted 1-2 min, and others used
#                        under 6 cores in 74% of the minutes CI was off
#                        (bead eternal-machinery-nca33). Sustained load
#                        still turns CI off, in 3-5 min; one that stalls the
#                        agents to CPU_PSI_HI does within a minute or two.
#   EMCI_P_COOLDOWN_S    how long every signal must stay under its LO before
#                        CI is taken again
# Off as soon as any signal reaches its HI. On again only after all of them
# have been under their LO for the cooldown; between LO and HI the state holds
# (on stays on; off restarts its cooldown).
emci_p() { # $1 name -> threshold (env or default)
  local v="EMCI_P_$1"
  case "$1" in
    CORES_HI) echo "${!v:-8}" ;;    CORES_LO) echo "${!v:-6}" ;;
    MEM_HI) echo "${!v:-30}" ;;     MEM_LO) echo "${!v:-26}" ;;
    CPU_PSI_HI) echo "${!v:-20}" ;; CPU_PSI_LO) echo "${!v:-10}" ;;
    MEM_PSI_HI) echo "${!v:-10}" ;; MEM_PSI_LO) echo "${!v:-5}" ;;
    COOLDOWN_S) echo "${!v:-900}" ;;
    CORES_WINDOW_S) echo "${!v:-300}" ;;
  esac
}

emci_ceil() { echo $(( ($1 + $2 - 1) / $2 * $2 )); } # $1 up to a multiple of $2

# emci_pressure_decide now prev_state last_loud cores mem_gib cpu_psi mem_psi
#   prev_state: on|off as last applied (anything else: on); last_loud: epoch
#   of the last pass that kept CI off (0 = never). A signal may be NA (not
#   measured): it has no say, so a signal that cannot be read fails open to
#   on rather than holding CI off for good; the controller fails the unit.
# OUTPUT: <on|off> <marker> <last_loud> <reason...>
#   off marker: when the cooldown would end, rounded up to 5 min (so the
#   label changes at most every 5 min while pressure lasts);
#   on marker: a lease to the next half hour boundary at least 30 min away.
emci_pressure_decide() {
  local now=$1 prev=$2 last=$3 cores=$4 mem=$5 cpsi=$6 mpsi=$7
  local hi="" lo=1 name val h l state marker cool
  cool=$(emci_p COOLDOWN_S)
  for name in CORES:"$cores" MEM:"$mem" CPU_PSI:"$cpsi" MEM_PSI:"$mpsi"; do
    val=${name#*:}; name=${name%%:*}
    [ "$val" != NA ] || continue   # unmeasured: no say (the controller flags it)
    h=$(emci_p "${name}_HI"); l=$(emci_p "${name}_LO")
    if awk -v v="$val" -v h="$h" 'BEGIN { exit !(v >= h) }'; then hi="$hi ${name,,}>=$h"; fi
    awk -v v="$val" -v l="$l" 'BEGIN { exit !(v < l) }' || lo=0
  done
  local sig="others ${cores} cores, ${mem} GiB; agents cpu psi ${cpsi}%, host mem psi ${mpsi}%"
  if [ -n "$hi" ]; then
    last=$now; state=off; sig="pressure:${hi} ($sig)"
  elif [ "$prev" = off ] && [ "$lo" = 0 ]; then
    last=$now; state=off; sig="easing, not yet under every low mark ($sig)"
  elif [ "$prev" = off ] && [ $((now - last)) -lt "$cool" ]; then
    state=off; sig="quiet for $(( (now - last) / 60 )) of $((cool / 60)) min ($sig)"
  else
    state=on; sig="room ($sig)"
  fi
  if [ "$state" = off ]; then marker=$(emci_ceil $((last + cool)) 300)
  else marker=$(emci_ceil $((now + 1800)) 1800); fi
  echo "$state $marker $last $sig"
}

# emci_measure <state-file>: one line "cores mem_gib cpu_psi mem_psi cores_last"
# for the host as seen at EMCI_CGROOT (/sys/fs/cgroup) and EMCI_PROC (/proc).
# Cores: the root's CPU time less EMCI_CPU_EXCLUDE_CGROUP's (machine.slice), mean
# over EMCI_P_CORES_WINDOW_S (cores_last: since the last pass, for the log);
# memory: in use less EMCI_CI_CGROUP's anon+shmem (machine.slice/machine-emci.slice);
# CPU stall: EMCI_AGENTS_CGROUP's (user.slice). Paths are relative to the
# root. Cores need earlier passes' counters, kept in <state-file> (one line per
# pass, the window's worth): the base is the oldest pass inside the window, or
# the newest there is when all are older (after a gap). NA on the first pass or
# after a counter reset, and when the excluded cgroup is there but cannot be
# read (that pass is not kept: counted as 0, it would hide the others' load for
# a whole window). Any other NA, or a missing EMCI_CI_CGROUP, is a
# measurement fault: the controller fails the unit for it. Fails when the
# root's counters cannot be read.
emci_measure() {
  local sf=$1 cg=${EMCI_CGROOT:-/sys/fs/cgroup} pr=${EMCI_PROC:-/proc}
  local ci=$cg/${EMCI_CI_CGROUP:-machine.slice/machine-emci.slice} ag=$cg/${EMCI_AGENTS_CGROUP:-user.slice}
  local ex=$cg/${EMCI_CPU_EXCLUDE_CGROUP:-machine.slice}
  local now root exu keep="" cores=NA cores_last=NA mem cpsi mpsi ci_mem
  now=${EMCI_NOW:-$(date +%s)}
  root=$(awk '$1 == "usage_usec" { print $2 }' "$cg/cpu.stat" 2>/dev/null || true)
  [[ $root =~ ^[0-9]+$ ]] || { echo "em-ci schedule: cannot read $cg/cpu.stat" >&2; return 1; }
  exu=$(awk '$1 == "usage_usec" { print $2 }' "$ex/cpu.stat" 2>/dev/null || true)
  [[ $exu =~ ^[0-9]+$ ]] || { if [ -d "$ex" ]; then exu=""; else exu=0; fi; }
  # Line 1: the two means. Then the samples to keep. The 30 s of slack: passes
  # run a little over a minute apart, so five of them span a little over 300 s.
  if [ -n "$exu" ] && [ -s "$sf" ]; then
    keep=$(awk -v now="$now" -v root="$root" -v ex="$exu" -v w="$(emci_p CORES_WINDOW_S)" '
      function mean(i,   v) {
        v = ((root - r[i]) - (ex - x[i])) / ((now - t[i]) * 1e6)
        return sprintf("%.1f", v < 0 ? 0 : v)
      }
      $1 == "usage" && NF == 4 && $2 < now && $3 <= root && $4 <= ex {
        n++; t[n] = $2 + 0; r[n] = $3 + 0; x[n] = $4 + 0; line[n] = $0
      }
      END {
        if (!n) { print "NA NA"; exit }
        b = n
        for (i = n; i >= 1 && t[i] >= now - w - 30; i--) b = i
        print mean(b), mean(n)
        for (i = b; i <= n; i++) print line[i]
      }' "$sf")
    read -r cores cores_last <<<"$keep"
    if [[ $keep == *$'\n'* ]]; then keep=${keep#*$'\n'}; else keep=""; fi
  fi
  ci_mem=$(awk '$1 == "anon" || $1 == "shmem" { s += $2 } END { print s + 0 }' "$ci/memory.stat" 2>/dev/null || echo 0)
  mem=$(awk -v ci="${ci_mem:-0}" '/^MemTotal:/ { t = $2 } /^MemAvailable:/ { a = $2 }
    END { if (t == "" || a == "") { print "NA"; exit }
          v = (t - a) / 1048576 - ci / 1073741824; if (v < 0) v = 0; printf "%.1f", v }' "$pr/meminfo" 2>/dev/null || true)
  mem=${mem:-NA}
  cpsi=$(awk '$1 == "some" { sub("avg60=", "", $3); print $3 }' "$ag/cpu.pressure" 2>/dev/null || true); cpsi=${cpsi:-NA}
  mpsi=$(awk '$1 == "some" { sub("avg60=", "", $3); print $3 }' "$pr/pressure/memory" 2>/dev/null || true); mpsi=${mpsi:-NA}
  [ -z "$exu" ] || { [ -z "$keep" ] || printf '%s\n' "$keep"; printf 'usage %s %s %s\n' "$now" "$root" "$exu"; } >"$sf"
  echo "$cores $mem $cpsi $mpsi $cores_last"
}
