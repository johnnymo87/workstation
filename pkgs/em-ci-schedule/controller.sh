# shellcheck shell=bash
# em-ci cloudbox controller: one pass (eternal-machinery beads evos1, stue2).
# Runs on the host whose runners are switched (cloudbox), every minute, from
# modules/em-ci-runners.nix (`schedule`). lib.sh is prepended by the package;
# writeShellApplication adds set -euo pipefail.
#
# Reads the repo variable EMCI_VARIABLE (CLOUDBOX_CI). Forced on/off applies
# as it says; auto (the default) measures this host (emci_measure) and lets
# emci_pressure_decide choose. Then sets the custom labels of every runner
# named EMCI_RUNNER_PREFIX* (cloudbox-em-ci-) to
#   on:  EMCI_ON_LABELS + em-ci-on-until-<lease|never>
#   off: em-ci-off-until-<marker> + em-ci-off-why-<signal|toggle>
#        (no job asks for either)
# with one PUT per runner whose labels differ. Taking a label away never
# touches a running job: the runner finishes it and then matches nothing.
# A container restart re-registers its runner with the configured (on) labels;
# the next pass, within a minute, puts the decision back.
#
# State (STATE_DIRECTORY, or EMCI_STATE_DIR): `usage` (the CPU counters of
# the last five minutes' passes) and `decision` ("<on|off> <last_loud>", the pressure memory).
# An unreadable variable (not 404) applies auto rather than freezing the last
# override, and fails the unit.

cred() { cat "${CREDENTIALS_DIRECTORY:?}/$1"; }
now=${EMCI_NOW:-$(date +%s)}

gh_api() { # $1 method, $2 path, [$3 json body]; prints body; non-zero on HTTP error
  if [ -n "${EMCI_GH_API_STUB:-}" ]; then "$EMCI_GH_API_STUB" "$@"; return; fi
  local body=()
  [ -z "${3:-}" ] || body=(-H "Content-Type: application/json" --data-raw "$3")
  printf 'header = "Authorization: Bearer %s"\n' "$(cred gh_token)" |
    curl -fsS -m 30 --retry 2 -X "$1" \
      -H "Accept: application/vnd.github+json" -H "X-GitHub-Api-Version: 2022-11-28" \
      "${body[@]}" -K - "https://api.github.com$2"
}

emci_check_tz
# Unset (404) means auto. Any other failure also applies auto, so a broken
# token cannot freeze an override, but the pass exits non-zero so the unit
# shows failed (journalctl -u em-ci-schedule).
value=""; var_failed=0
var_get() { # $1 path -> line 1: HTTP status (000 = no answer), rest: body
  if [ -n "${EMCI_GH_API_STUB:-}" ]; then "$EMCI_GH_API_STUB" GETCODE "$1"; return; fi
  local f; f=$(mktemp)
  printf 'header = "Authorization: Bearer %s"\n' "$(cred gh_token)" |
    curl -sS -m 30 --retry 2 -o "$f" -w '%{http_code}\n' \
      -H "Accept: application/vnd.github+json" -H "X-GitHub-Api-Version: 2022-11-28" \
      -K - "https://api.github.com$1" || echo 000
  cat "$f"; rm -f "$f"
}
resp=$(var_get "/repos/$EMCI_REPO/actions/variables/$EMCI_VARIABLE")
code=$(head -n1 <<<"$resp")
case "$code" in
  200) var=$(tail -n +2 <<<"$resp") ;;
  404) var="" ;;
  *) var=""; var_failed=1 ;;
esac
if [ "$var_failed" = 1 ]; then
  echo "em-ci schedule: cannot read variable $EMCI_VARIABLE (HTTP $code); applying auto" >&2
elif [ -n "${var:-}" ]; then
  value=$(jq -r '.value // ""' <<<"$var")
fi
read -r state marker reason < <(emci_sched_eval "$value" "$now")

sd=${EMCI_STATE_DIR:-${STATE_DIRECTORY:?}}
prev=on; last=0; pwhy=""
read -r prev last pwhy 2>/dev/null <"$sd/decision" || true
had_usage=0; [ ! -s "$sd/usage" ] || had_usage=1
read -r cores mem cpsi mpsi cores_last < <(emci_measure "$sd/usage") || true
cores=${cores:-NA}; mem=${mem:-NA}; cpsi=${cpsi:-NA}; mpsi=${mpsi:-NA}; cores_last=${cores_last:-NA}
# A signal that cannot be read has no say in the decision (it fails open to
# on); the unit fails so it is seen. Cores are NA on a first pass by design.
measure_fault=""
[ -d "${EMCI_CGROOT:-/sys/fs/cgroup}/${EMCI_CI_CGROUP:-machine.slice/machine-emci.slice}" ] ||
  measure_fault="$measure_fault no CI cgroup ${EMCI_CI_CGROUP:-machine.slice/machine-emci.slice};"
{ [ "$cores" != NA ] || [ "$had_usage" = 0 ]; } || measure_fault="$measure_fault cores;"
for v in mem:"$mem" cpu_psi:"$cpsi" mem_psi:"$mpsi"; do
  [ "${v#*:}" != NA ] || measure_fault="$measure_fault ${v%%:*};"
done
if [ "$state" = auto ]; then
  read -r state marker last preason < <(emci_pressure_decide "$now" "$prev" "${last:-0}" "$cores" "$mem" "$cpsi" "$mpsi")
  reason="$reason: $preason"
  # why: the signal that turned CI off, kept while it stays off (so the label
  # does not churn as signals cross), for devbox's #em-alerts post.
  why=""
  if [ "$state" = off ]; then
    # (not toggle: a lapsed toggle that pressure now holds off is pressure)
    if [ "$prev" = off ] && [ -n "${pwhy:-}" ] && [ "$pwhy" != toggle ]; then why=$pwhy
    elif [[ $preason == "pressure: "* ]]; then why=${preason#pressure: }; why=${why%%>=*}; why=${why//_/-}
    else why=pressure; fi
  fi
else
  # Forced: the pressure memory restarts from now, so auto after a forced on
  # does not inherit an old high, and after a forced off waits a cooldown
  # only if the box is busy then.
  last=0; why=""; [ "$state" != off ] || why=toggle
  reason="$reason (others ${cores} cores, ${mem} GiB; agents cpu psi ${cpsi}%, host mem psi ${mpsi}%)"
fi
echo "$state $last${why:+ $why}" >"$sd/decision"

if [ "$state" = on ]; then
  want=$(jq -cn --arg l "$EMCI_ON_LABELS em-ci-on-until-$marker" '$l | split(" ") | map(select(. != "")) | sort')
else
  # em-ci-off-why-<cores|mem|cpu-psi|mem-psi|toggle>: what turned CI off;
  # devbox's failover names it when it posts the switch to #em-alerts.
  want=$(jq -cn --arg m "em-ci-off-until-$marker" --arg w "em-ci-off-why-$why" '[$m, $w] | sort')
fi

runners=$(gh_api GET "/repos/$EMCI_REPO/actions/runners?per_page=100")
changed=""; failed=0
while IFS=$'\t' read -r id name have; do
  [ -n "$id" ] || continue
  [ "$have" != "$want" ] || continue
  if gh_api PUT "/repos/$EMCI_REPO/actions/runners/$id/labels" "{\"labels\":$want}" >/dev/null; then
    changed="$changed $name"
  else
    failed=1; echo "em-ci schedule: setting labels on $name failed" >&2
  fi
done < <(jq -r --arg p "$EMCI_RUNNER_PREFIX" '.runners[] | select(.name | startswith($p))
  | [.id, .name, ([.labels[] | select(.type == "custom") | .name] | sort | tojson)] | @tsv' <<<"$runners")

reason="$reason; last pass $cores_last cores"
if [ -n "$changed" ]; then
  echo "em-ci schedule: $state ($reason); labels set to $want on:$changed"
else
  echo "em-ci schedule: $state ($reason); no change"
fi
[ "$var_failed" = 0 ] || failed=1
if [ -n "$measure_fault" ]; then
  echo "em-ci schedule: cannot measure:$measure_fault those signals had no say" >&2; failed=1
fi
exit "$failed"
