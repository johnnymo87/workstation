# shellcheck shell=bash
# em-ci schedule controller: one pass (eternal-machinery bead evos1). Runs on the
# host whose runners are scheduled (cloudbox), every minute, from
# modules/em-ci-runners.nix (`schedule`). lib.sh is prepended by the package;
# writeShellApplication adds set -euo pipefail.
#
# Reads the repo variable EMCI_VARIABLE (CLOUDBOX_CI), evaluates it with
# emci_sched_eval, and sets the custom labels of every runner named
# EMCI_RUNNER_PREFIX* (cloudbox-em-ci-) to
#   on:  EMCI_ON_LABELS                  (em-ci em-ci-light em-ci-control)
#   off: em-ci-off-until-<marker>        (no job asks for it)
# with one PUT per runner whose labels differ. Taking a label away never
# touches a running job: the runner finishes it and then matches nothing.
# A container restart re-registers its runner with the configured (on) labels;
# the next pass, within a minute, puts the schedule back.
#
# Fails safe towards OFF only for a reason it can see: if the variable cannot
# be read (API down) it evaluates as unset, i.e. auto -- the working-hours
# default -- rather than freezing whatever the last override was.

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

value=""
if var=$(gh_api GET "/repos/$EMCI_REPO/actions/variables/$EMCI_VARIABLE" 2>/dev/null); then
  value=$(jq -r '.value // ""' <<<"$var")
fi
read -r state marker reason < <(emci_sched_eval "$value" "$now")

if [ "$state" = on ]; then
  want=$(jq -cn --arg l "$EMCI_ON_LABELS" '$l | split(" ") | map(select(. != "")) | sort')
else
  want=$(jq -cn --arg m "em-ci-off-until-$marker" '[$m]')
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

if [ -n "$changed" ]; then
  echo "em-ci schedule: $state ($reason); labels set to $want on:$changed"
else
  echo "em-ci schedule: $state ($reason); no change"
fi
exit "$failed"
