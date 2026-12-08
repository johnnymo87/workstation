# shellcheck shell=bash
# em-ci-cloudbox: toggle whether cloudbox takes eternal-machinery CI
# (eternal-machinery beads evos1, stue2). lib.sh is prepended by the package.
#
# The switch is the repo variable CLOUDBOX_CI in johnnymo87/eternal-machinery;
# cloudbox's em-ci-schedule timer reads it every minute. So this works from any
# machine with `gh` logged in as johnnymo87 (or from the GitHub web UI:
# Settings > Secrets and variables > Actions > Variables; there, write an
# `until` as ISO 8601 with an offset, e.g. off until 2026-12-08T18:00:00-05:00 --
# anything relative such as "tomorrow" is refused and means auto).

repo=${EMCI_REPO:-johnnymo87/eternal-machinery}
var=${EMCI_VARIABLE:-CLOUDBOX_CI}

usage() {
  cat <<EOF
usage: em-ci-cloudbox [status]
       em-ci-cloudbox on|off [today | for WHEN | --until WHEN | --forever]
       em-ci-cloudbox auto

By default ('auto') cloudbox takes eternal-machinery CI while the rest of the
box leaves room, and stops taking new jobs while Jonathan's sessions, builds
or anything else on it need the CPU or memory (decided on cloudbox, every
minute).

  on            take CI now whatever the load, until midnight tonight (then auto)
  off           take no new CI now, until midnight tonight (running jobs finish)
  on|off --until WHEN   until WHEN, any GNU date string in $(emci_tz):
                        "tomorrow 08:00", "fri 18:00", "2026-12-24"
  on|off for DURATION   e.g. for "3 hours"
  on|off --forever      until you run 'em-ci-cloudbox auto'
  auto          back to yielding on pressure
  status        what applies now and why, and what the runners carry

Takes effect within a minute. Examples:
  em-ci-cloudbox on                      # CI gets cloudbox today, busy or not
  em-ci-cloudbox off                     # cloudbox stays yours until midnight, idle or not
  em-ci-cloudbox off --until "tomorrow 08:00"
  em-ci-cloudbox off --until "mon 08:00" # a weekend with cloudbox to yourself
EOF
}

set_var() { # $1 value
  gh variable set "$var" --repo "$repo" --body "$1" >/dev/null
  echo "em-ci-cloudbox: $var = '$1'"
  status
}

status() {
  local value now
  value=$(gh variable get "$var" --repo "$repo" 2>/dev/null || true)
  now=$(date +%s)
  echo "variable:  $var = ${value:-<unset, i.e. auto>}"
  read -r st _ reason < <(emci_sched_eval "$value" "$now")
  if [ "$st" = auto ]; then
    echo "now:       $reason; cloudbox's controller decides (the labels below show what it chose;"
    echo "           why: journalctl -u em-ci-schedule -n 1 on cloudbox)"
  else
    echo "now:       $st -- $reason"
  fi
  echo "runners (labels change within a minute of a toggle):"
  gh api "repos/$repo/actions/runners?per_page=100" --jq \
    '.runners[] | select(.name | startswith("cloudbox-em-ci-"))
     | "  \(.name)  \(.status)\(if .busy then " busy" else "" end)  \([.labels[] | select(.type == "custom") | .name] | join(","))"'
}

until_iso() { # $1 date string in EMCI_TZ -> ISO 8601 with offset, in the future
  local t
  t=$(TZ=$(emci_tz) date -d "$1" +%s 2>/dev/null) || { echo "em-ci-cloudbox: cannot read time '$1'" >&2; exit 2; }
  [ "$t" -gt "$(date +%s)" ] || { echo "em-ci-cloudbox: '$1' is in the past" >&2; exit 2; }
  TZ=$(emci_tz) date -d "@$t" --iso-8601=seconds
}

emci_check_tz
cmd=${1:-status}; shift || true
case "$cmd" in
  status) status ;;
  auto) set_var auto ;;
  on|off)
    case "${1:-today}" in
      today) set_var "$cmd until $(until_iso 'tomorrow 00:00')" ;;
      --forever) set_var "$cmd" ;;
      --until|for)
        [ -n "${2:-}" ] || { usage >&2; exit 2; }
        if [ "$1" = for ]; then set_var "$cmd until $(until_iso "now + $2")"
        else set_var "$cmd until $(until_iso "$2")"; fi ;;
      *) usage >&2; exit 2 ;;
    esac ;;
  -h|--help|help) usage ;;
  *) usage >&2; exit 2 ;;
esac
