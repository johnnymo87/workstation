# shellcheck shell=bash
# em-ci failover: one reconcile pass. Wrapped by writeShellApplication in
# em-ci-failover.nix (PATH + set -euo pipefail). Design:
# docs/plans/2026-10-11-em-ci-gamebox-design.md, "Failover reconciler".
#
# Keeps the em-ci label on devbox's runners ABSENT while gamebox's runners are
# online and PRESENT while they are offline, with EM_CI_TICKS of hysteresis.
# Labels gate assignment only, so removing one never touches an in-flight job.
# Writes only on drift: a re-registration resets labels to the configured set,
# so desired state is compared every pass, but DELETE of an absent label 404s.
#
# OVERFLOW (eternal-machinery bead kdubj.102): while every online gamebox runner
# is busy for EM_CI_OVERFLOW_TICKS passes, devbox's runners carry the label too,
# so a backlog drains on five runners instead of three. It ends once gamebox has
# not been saturated for EM_CI_TICKS passes. A busy gamebox with nothing queued
# costs nothing: a label only lets an idle runner take a job that is waiting.
# Overflow never changes the failover state (`desired`) and sends no Slack message.
#
# LIGHT LABEL (eternal-machinery bead bq50q): with EM_CI_LIGHT_LABEL set, ci.yml's
# light jobs (lint, conformance, agno, frontend) ask for that label and the
# Elixir job for EM_CI_LABEL; every runner is registered with both. Failover
# gives devbox's runners both; overflow gives them the light label ONLY, since
# on aarch64 the light jobs lose under 3 min and the Elixir job 13 (38 vs 25), so
# an Elixir job does better waiting for gamebox. Unset, overflow adds
# EM_CI_LABEL as before.
#
# CONTROL LABEL (eternal-machinery bead bq50q): with EM_CI_CONTROL_LABEL set
# (em-ci-control; unset = off), ci.yml's tiny control jobs (Detect changes, Docs
# guard, CI Passed: 5-30 s) ask for that label so they never queue behind 25-min
# Elixir jobs. On EVERY pass, in every mode, both EM_CI_FALLBACK_RUNNERS and every
# ONLINE EM_CI_PRIMARY_PREFIX runner must carry it. It is only ever added, never
# removed, and only where the runners JSON of this pass shows it missing (one POST
# each, no extra GET). The gamebox half is the fallback for a dead devbox: an
# API-added label persists on the runner once this timer stops, and a
# re-registered gamebox runner gets it back within one pass.
#
# CONTROL-ONLY RUNNERS (EM_CI_CONTROL_ONLY_RUNNERS, e.g. devbox-em-ci-3): runners
# that exist only to carry the control label, so control jobs never queue behind
# a 12-min Linters run on em-ci-1/2 in overflow. They are registered with
# EM_CI_CONTROL_LABEL alone. In every mode (normal, overflow, failover) they get
# the control label (add-only, like the rest) and are held ABSENT from
# EM_CI_LABEL and EM_CI_LIGHT_LABEL: never added, and stripped if a stray one
# shows up. They are not in EM_CI_FALLBACK_RUNNERS, so the want/want_light logic
# above never touches them.

cred() { cat "${CREDENTIALS_DIRECTORY:?}/$1"; }
now=${EM_CI_NOW:-$(date +%s)}
S=${STATE_DIRECTORY:?}

gh_api() { # $1 method, $2 path, [$3 json body]
  if [ -n "${EM_CI_GH_API_STUB:-}" ]; then "$EM_CI_GH_API_STUB" "$@"; return; fi
  local body=()
  [ -z "${3:-}" ] || body=(-H "Content-Type: application/json" --data-raw "$3")
  printf 'header = "Authorization: Bearer %s"\n' "$(cred gh_token)" |
    curl -fsS -m 30 --retry 2 -X "$1" \
      -H "Accept: application/vnd.github+json" -H "X-GitHub-Api-Version: 2022-11-28" \
      "${body[@]}" -K - "https://api.github.com$2"
}
send() { # $1: text. slack_send: em-slack.sh, prepended by em-ci-failover.nix.
  if [ -n "${EM_CI_SLACK_STUB:-}" ]; then "$EM_CI_SLACK_STUB" "$1"; return; fi
  slack_send "$1"
}
# An empty file (crash mid-write before put became atomic, or a manual
# truncate) reads as the default, never as "" -- "" would wedge desired.
get() { local v; v=$(cat "$S/$1" 2>/dev/null || true); echo "${v:-$2}"; }
put() { printf '%s\n' "$2" >"$S/$1.tmp" && mv -f "$S/$1.tmp" "$S/$1"; }

desired=$(get desired present)
on=$(get on 0); off=$(get off 0); errors=$(get errors 0)
offline_since=$(get offline_since ""); offline_alerted=$(get offline_alerted 0)
write_errors=$(get write_errors 0)
overflow=$(get overflow 0); sat=$(get sat 0); unsat=$(get unsat 0)

if ! runners=$(gh_api GET "/repos/$EM_CI_REPO/actions/runners?per_page=100") ||
   ! jq -e '.runners | type == "array"' >/dev/null <<<"$runners"; then
  errors=$((errors + 1)); put errors "$errors"
  [ "$errors" -ne "$EM_CI_ERROR_ALERT" ] ||
    send "em-ci failover (devbox): cannot reach the GitHub API for $errors passes; devbox runner labels frozen at '$desired'." || true
  exit 0
fi
put errors 0

# Primary capacity = a primary runner that is online AND carries the label; an
# online gamebox stripped of em-ci (e.g. a future demote-on-failures) takes no
# jobs, so it must not keep devbox stripped too.
if jq -e --arg p "$EM_CI_PRIMARY_PREFIX" --arg l "$EM_CI_LABEL" \
     'any(.runners[]; (.name | startswith($p)) and .status == "online" and ([.labels[].name] | index($l) != null))' >/dev/null <<<"$runners"; then
  on=$((on + 1)); off=0; offline_since=""; offline_alerted=0
else
  off=$((off + 1)); on=0; [ -n "$offline_since" ] || offline_since=$now
fi

# Saturated = at least one primary runner is capacity (online, labelled) and
# every such runner is busy.
if jq -e --arg p "$EM_CI_PRIMARY_PREFIX" --arg l "$EM_CI_LABEL" \
     '[.runners[] | select((.name | startswith($p)) and .status == "online" and ([.labels[].name] | index($l) != null))]
      | length > 0 and all(.busy == true)' >/dev/null <<<"$runners"; then
  sat=$((sat + 1)); unsat=0
else
  unsat=$((unsat + 1)); sat=0
fi
if [ "$overflow" = 0 ] && [ "$sat" -ge "$EM_CI_OVERFLOW_TICKS" ]; then
  overflow=1; echo "em-ci overflow: every gamebox runner busy for $sat passes; devbox runners take em-ci jobs too."
elif [ "$overflow" = 1 ] && [ "$unsat" -ge "$EM_CI_TICKS" ]; then
  overflow=0; echo "em-ci overflow: over; gamebox has had a free runner for $unsat passes."
fi

if [ "$desired" = present ] && [ "$on" -ge "$EM_CI_TICKS" ]; then
  desired=absent
  send "em-ci failover: gamebox runners online; devbox runners stop taking em-ci jobs (label removed, in-flight jobs finish)." || true
elif [ "$desired" = absent ] && [ "$off" -ge "$EM_CI_TICKS" ]; then
  desired=present
  send "em-ci failover: gamebox runners offline; devbox runners now take em-ci jobs." || true
fi

if [ -n "$offline_since" ] && [ "$offline_alerted" = 0 ] &&
   [ $((now - offline_since)) -ge $((EM_CI_PRIMARY_OFFLINE_ALERT_H * 3600)) ]; then
  # Latch only on a successful send: a lost one-shot alert is the only signal
  # of a dead gamebox (e.g. its runners deleted by GitHub after 14 days).
  send "em-ci failover: gamebox runners offline for $(( (now - offline_since) / 3600 )) h (longer than a streaming pause can last). devbox is carrying CI." &&
    offline_alerted=1
fi

# Overflow must not starve devbox's own work (the opencode pool, test VMs, a live
# stack): two runners can take 12 GB, so it holds back while MemAvailable is
# under EM_CI_OVERFLOW_MIN_MEM_GB. Dropping the label never touches a running job.
mem_kb=$(awk '/^MemAvailable:/ {print $2}' "${EM_CI_MEMINFO:-/proc/meminfo}" 2>/dev/null || true)
mem_ok=0
[ -n "$mem_kb" ] && [ "$mem_kb" -ge $((EM_CI_OVERFLOW_MIN_MEM_GB * 1024 * 1024)) ] && mem_ok=1

light=${EM_CI_LIGHT_LABEL:-}
want=$desired          # EM_CI_LABEL
want_light=$desired    # EM_CI_LIGHT_LABEL, when set
if [ "$overflow" = 1 ]; then
  if [ "$mem_ok" = 1 ]; then
    if [ -n "$light" ]; then want_light=present; else want=present; fi
  else
    echo "em-ci overflow: held back, devbox MemAvailable ${mem_kb:-unknown} kB is under $EM_CI_OVERFLOW_MIN_MEM_GB GB."
  fi
fi

write_failed=0
reconcile() { # $1 runner name, $2 label, $3 present|absent
  local row id has
  row=$(jq -c --arg n "$1" --arg l "$2" \
    '[.runners[] | select(.name == $n) | {id, has: ([.labels[].name] | index($l) != null)}][0] // empty' <<<"$runners")
  [ -n "$row" ] || return 0   # missing runner: em-ci-monitor reports it
  id=$(jq -r .id <<<"$row"); has=$(jq -r .has <<<"$row")
  if [ "$3" = present ] && [ "$has" = false ]; then
    gh_api POST "/repos/$EM_CI_REPO/actions/runners/$id/labels" "{\"labels\":[\"$2\"]}" >/dev/null || write_failed=1
  elif [ "$3" = absent ] && [ "$has" = true ]; then
    gh_api DELETE "/repos/$EM_CI_REPO/actions/runners/$id/labels/$2" >/dev/null || write_failed=1
  fi
}
for name in $EM_CI_FALLBACK_RUNNERS; do
  reconcile "$name" "$EM_CI_LABEL" "$want"
  [ -z "$light" ] || reconcile "$name" "$light" "$want_light"
done
# Control-only runners never carry the heavy or light label, whatever the mode.
for name in ${EM_CI_CONTROL_ONLY_RUNNERS:-}; do
  reconcile "$name" "$EM_CI_LABEL" absent
  [ -z "$light" ] || reconcile "$name" "$light" absent
done

# Control label: add-only, on devbox's runners and every online gamebox runner,
# whatever the mode. Names come from this pass's GET, so no extra read.
control=${EM_CI_CONTROL_LABEL:-}
if [ -n "$control" ]; then
  for name in $EM_CI_FALLBACK_RUNNERS; do
    reconcile "$name" "$control" present
  done
  for name in ${EM_CI_CONTROL_ONLY_RUNNERS:-}; do
    reconcile "$name" "$control" present
  done
  while IFS= read -r name; do
    [ -z "$name" ] || reconcile "$name" "$control" present
  done < <(jq -r --arg p "$EM_CI_PRIMARY_PREFIX" \
    '.runners[] | select((.name | startswith($p)) and .status == "online") | .name' <<<"$runners")
fi

# A failed write is retried next pass (drift is recomputed from the GET), but a
# persistent one would leave devbox's label wrong forever, so count passes.
if [ "$write_failed" = 1 ]; then
  want_desc="$EM_CI_LABEL $want"
  [ -z "$light" ] || want_desc="$want_desc, $light $want_light"
  [ -z "$control" ] || want_desc="$want_desc, $control present"
  write_errors=$((write_errors + 1))
  [ "$write_errors" -ne "$EM_CI_ERROR_ALERT" ] ||
    send "em-ci failover (devbox): label writes on devbox runners have failed for $write_errors passes; devbox labels do not match '$want_desc'." || true
else
  write_errors=0
fi

put desired "$desired"; put on "$on"; put off "$off"; put write_errors "$write_errors"
put offline_since "$offline_since"; put offline_alerted "$offline_alerted"
put overflow "$overflow"; put sat "$sat"; put unsat "$unsat"
