# shellcheck shell=bash
# em-ci schedule evaluator (eternal-machinery bead evos1). Sourced by the
# cloudbox controller (controller.sh) and the toggle CLI (em-ci-cloudbox.sh);
# tested by test.sh. Pure: no network, no state; GNU date required.
#
# INPUT
#   $1  the repo variable's value (CLOUDBOX_CI); empty = unset = auto:
#         auto | on | off | on until <time> | off until <time>
#       <time> is anything GNU `date -d` reads; the CLI writes ISO 8601 with an
#       offset. An `until` in the past means auto. Anything unparseable means
#       auto too, and the reason says so (the CLI refuses to write one).
#   $2  now, epoch seconds
#   EMCI_TZ (America/New_York), EMCI_WORK_DAYS (1-5, ISO weekday, Mon=1),
#   EMCI_WORK_START (08:00), EMCI_WORK_END (18:00): the working hours, during
#   which auto means OFF (Jonathan's agents get the CPU) and outside which it
#   means ON.
#
# OUTPUT (one line on stdout)
#   <on|off> <marker> <reason...>
#   marker (meaningful for off): epoch when this OFF is next re-evaluated to ON
#   at the earliest -- the end of today's working window for auto, the `until`
#   for a timed off, `never` for a plain off. The controller publishes it as the
#   label em-ci-off-until-<marker>, so devbox's failover can tell a scheduled
#   off (online, marker in the future) from a stuck controller (marker past).
#   For on it is the epoch when this ON next turns OFF at the earliest -- the
#   start of the next working window for auto, the `until` for a timed on,
#   `never` for a plain on. The controller publishes it as em-ci-on-until-<x>
#   next to the work labels; a marker of either kind well past its epoch tells
#   devbox's failover that the controller has stopped.

emci_tz() { echo "${EMCI_TZ:-America/New_York}"; }

# Epoch of HH:MM on the local (EMCI_TZ) calendar day containing $1.
emci_at() { # $1 epoch, $2 HH:MM
  local day
  day=$(TZ=$(emci_tz) date -d "@$1" +%F)
  TZ=$(emci_tz) date -d "$day $2" +%s
}

# 0 when $1 (epoch) falls inside the working window.
emci_working() { # $1 epoch
  local dow lo hi d start end
  dow=$(TZ=$(emci_tz) date -d "@$1" +%u)
  d=${EMCI_WORK_DAYS:-1-5}; lo=${d%-*}; hi=${d#*-}
  [ "$dow" -ge "$lo" ] && [ "$dow" -le "$hi" ] || return 1
  start=$(emci_at "$1" "${EMCI_WORK_START:-08:00}")
  end=$(emci_at "$1" "${EMCI_WORK_END:-18:00}")
  [ "$1" -ge "$start" ] && [ "$1" -lt "$end" ]
}

# Epoch of the next working-window start after $1 (within 8 days; days with
# no working window are skipped).
emci_next_start() { # $1 epoch
  local i t d lo hi dow
  d=${EMCI_WORK_DAYS:-1-5}; lo=${d%-*}; hi=${d#*-}
  for i in 0 1 2 3 4 5 6 7 8; do
    t=$(emci_at "$(( $1 + i * 86400 ))" "${EMCI_WORK_START:-08:00}")
    dow=$(TZ=$(emci_tz) date -d "@$t" +%u)
    if [ "$dow" -ge "$lo" ] && [ "$dow" -le "$hi" ] && [ "$t" -gt "$1" ]; then echo "$t"; return; fi
  done
  echo never
}

# Fail loudly when the zone is unknown: glibc silently falls back to UTC.
emci_check_tz() {
  [ -e "${TZDIR:-/usr/share/zoneinfo}/$(emci_tz)" ] || {
    echo "em-ci schedule: time zone $(emci_tz) not found under ${TZDIR:-/usr/share/zoneinfo}" >&2; return 1; }
}

emci_auto() { # $1 now; $2 reason prefix
  if emci_working "$1"; then
    echo "off $(emci_at "$1" "${EMCI_WORK_END:-18:00}") ${2}working hours ($(emci_hours))"
  else
    echo "on $(emci_next_start "$1") ${2}outside working hours ($(emci_hours))"
  fi
}

emci_hours() {
  echo "days ${EMCI_WORK_DAYS:-1-5} ${EMCI_WORK_START:-08:00}-${EMCI_WORK_END:-18:00} $(emci_tz)"
}

emci_sched_eval() { # $1 value, $2 now
  local v mode rest t
  v=$(tr -s ' \t\n' ' ' <<<"${1:-}"); v=${v# }; v=${v% }
  mode=${v%% *}; rest=""
  [ "$mode" = "$v" ] || rest=${v#* }
  case "$mode" in
    ""|auto)
      [ -z "$rest" ] || { emci_auto "$2" "unrecognised value '$v', auto: "; return; }
      emci_auto "$2" "auto: "; return ;;
    on|off) ;;
    *) emci_auto "$2" "unrecognised value '$v', auto: "; return ;;
  esac
  if [ -z "$rest" ]; then
    echo "$mode never forced $mode (no end)"
    return
  fi
  case "$rest" in
    "until "*) ;;
    *) emci_auto "$2" "unrecognised value '$v', auto: "; return ;;
  esac
  t=${rest#until }
  if [[ $t =~ ^@[0-9]+$ ]]; then t=${t#@}
  elif [[ $t =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}(:[0-9]{2})?(Z|[+-][0-9]{2}:?[0-9]{2})$ ]] &&
       t=$(date -d "$t" +%s 2>/dev/null); then :
  else
    emci_auto "$2" "until needs ISO 8601 with an offset or @epoch in '$v', auto: "; return
  fi
  if [ "$2" -ge "$t" ]; then
    emci_auto "$2" "'$v' has lapsed, auto: "; return
  fi
  echo "$mode $t forced $mode until $(TZ=$(emci_tz) date -d "@$t" '+%a %F %H:%M %Z')"
}
