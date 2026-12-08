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
# OVERFLOW (eternal-machinery bead kdubj.102): while every online primary runner
# is busy for EM_CI_OVERFLOW_TICKS passes, devbox's runners carry the label too
# (as many as devbox's memory allows: OVERFLOW MEMORY GATE below), so a backlog
# drains on up to five runners instead of three. It ends once gamebox has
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
# EM_CI_PRIMARY_PREFIX is a space-separated list (gamebox- cloudbox-, bead
# eternal-machinery-9zwwd): every runner whose name starts with one of them is a
# primary runner. ISP is prepended to each jq program that needs it.
# shellcheck disable=SC2016  # jq program, not shell
ISP='def isp($p): .name as $n | any($p | split(" ")[] | select(. != ""); . as $q | $n | startswith($q));'
if jq -e --arg p "$EM_CI_PRIMARY_PREFIX" --arg l "$EM_CI_LABEL" \
     "$ISP"'any(.runners[]; isp($p) and .status == "online" and ([.labels[].name] | index($l) != null))' >/dev/null <<<"$runners"; then
  on=$((on + 1)); off=0
else
  off=$((off + 1)); on=0
fi

# Saturated = at least one primary runner is capacity (online, labelled) and
# every such runner is busy.
if jq -e --arg p "$EM_CI_PRIMARY_PREFIX" --arg l "$EM_CI_LABEL" \
     "$ISP"'[.runners[] | select(isp($p) and .status == "online" and ([.labels[].name] | index($l) != null))]
      | length > 0 and all(.busy == true)' >/dev/null <<<"$runners"; then
  sat=$((sat + 1)); unsat=0
else
  unsat=$((unsat + 1)); sat=0
fi
if [ "$overflow" = 0 ] && [ "$sat" -ge "$EM_CI_OVERFLOW_TICKS" ]; then
  overflow=1; echo "em-ci overflow: every primary (gamebox/cloudbox) runner busy for $sat passes; devbox runners take overflow jobs too, as memory allows."
elif [ "$overflow" = 1 ] && [ "$unsat" -ge "$EM_CI_TICKS" ]; then
  overflow=0; echo "em-ci overflow: over; a primary runner has been free for $unsat passes."
fi

if [ "$desired" = present ] && [ "$on" -ge "$EM_CI_TICKS" ]; then
  desired=absent
  send "em-ci failover: primary runners (gamebox/cloudbox) online; devbox runners stop taking em-ci jobs (label removed, in-flight jobs finish)." || true
elif [ "$desired" = absent ] && [ "$off" -ge "$EM_CI_TICKS" ]; then
  desired=present
  send "em-ci failover: every primary runner (gamebox/cloudbox) offline; devbox runners now take em-ci jobs." || true
fi

# Offline alert, per primary prefix (gamebox-, cloudbox-): one host's runners
# not up for longer than that prefix's threshold, whether or not the other
# host is carrying CI. State: offline_since.<prefix>, offline_alerted.<prefix>.
# Latch only on a successful send: a lost one-shot alert is the only signal of
# a dead host (e.g. its runners deleted by GitHub after 14 days).
#
# "Up" = online AND (carrying EM_CI_LABEL OR scheduled off). Scheduled off
# (bead eternal-machinery-evos1) is a custom label em-ci-off-until-<epoch|never>
# that cloudbox's em-ci-schedule controller puts on its runners instead of
# their work labels while the rest of cloudbox is under pressure (stue2) or
# Jonathan has turned it off; <epoch> is the earliest it turns them on again.
# While on, the controller also sets em-ci-on-until-<epoch|never>: a lease it
# renews every half hour (or a forced on's end). A marker of either kind more
# than EM_CI_SCHEDULE_GRACE_S past its epoch means the controller has stopped
# -- off and stuck, or on and no longer yielding -- and counts as down. So a
# scheduled-off cloudbox is neither capacity (no em-ci label: the checks
# above) nor an outage (this one).
#
# Thresholds (bead eternal-machinery-cdufi): EM_CI_OFFLINE_ALERT_MIN maps
# prefix:minutes ("gamebox-:540 cloudbox-:30"); a prefix not listed uses
# EM_CI_PRIMARY_OFFLINE_ALERT_H. gamebox's is above its 8 h streaming pause;
# cloudbox has no pause, so half an hour down is news.
# shellcheck disable=SC2016  # jq program, not shell
UP='def live($now; $grace): ([.labels[].name][] | select(test("^em-ci-(on|off)-until-"))
      | sub("^em-ci-(on|off)-until-"; "")) as $u | $u == "never" or ((($u | tonumber?) // 0) + $grace > $now);
  def stale($now; $grace): [.labels[].name | select(test("^em-ci-(on|off)-until-"))] as $m
      | ($m | length) > 0 and ([live($now; $grace)] | all | not);
  def up($p; $l; $now; $grace): (.name | startswith($p)) and .status == "online" and (stale($now; $grace) | not) and
    ([.labels[].name] | (index($l) != null) or any(.[]; startswith("em-ci-off-until-")));'
alert_min() { # $1 prefix -> minutes
  local kv
  for kv in ${EM_CI_OFFLINE_ALERT_MIN:-}; do
    [ "${kv%%:*}" != "$1" ] || { echo "${kv##*:}"; return; }
  done
  echo $((EM_CI_PRIMARY_OFFLINE_ALERT_H * 60))
}
for p in $EM_CI_PRIMARY_PREFIX; do
  since=$(get "offline_since.$p" ""); alerted=$(get "offline_alerted.$p" 0)
  # Migration (9zwwd): before per-prefix state, the first prefix (gamebox-)
  # used offline_since / offline_alerted; carry them over once.
  if [ "$p" = "${EM_CI_PRIMARY_PREFIX%% *}" ] && [ -e "$S/offline_since" ]; then
    since=$(get offline_since ""); alerted=$(get offline_alerted 0)
    rm -f "$S/offline_since" "$S/offline_alerted"
  fi
  if jq -e --arg p "$p" --arg l "$EM_CI_LABEL" --argjson now "$now" --argjson grace "${EM_CI_SCHEDULE_GRACE_S:-900}" \
       "$UP"'any(.runners[]; up($p; $l; $now; $grace))' >/dev/null <<<"$runners"; then
    since=""; alerted=0
  else
    [ -n "$since" ] || since=$now
    lim=$(alert_min "$p")
    if [ "$alerted" = 0 ] && [ $((now - since)) -ge $((lim * 60)) ]; then
      d=$((now - since)); if [ "$d" -ge 7200 ]; then d="$((d / 3600)) h"; else d="$((d / 60)) min"; fi
      send "em-ci failover: ${p%-} runners offline for $d, or online without work labels, or their schedule controller has stopped (alert at $lim min; a scheduled off does not count)." &&
        alerted=1
    fi
  fi
  put "offline_since.$p" "$since"; put "offline_alerted.$p" "$alerted"
done

# SWITCH POSTS (bead eternal-machinery-stue2): when a scheduled primary
# (cloudbox) turns its CI off -- its controller yielding to pressure from the
# rest of the box, or Jonathan's toggle -- and on again, say so in #em-alerts,
# once per switch, as devbox's own failover switches are. Read from the
# markers its controller publishes (em-ci-schedule): off if any of its online
# runners carries a live em-ci-off-until-*, on if one carries a live
# em-ci-on-until-*, otherwise no say (a host without a controller, or one that
# is down: the offline alert above covers that; a runner re-registered with
# its configured labels carries no marker, so it has no say either).
# A new state must hold EM_CI_SWITCH_TICKS passes (a toggle undone within a
# minute is not a switch). A pressure off must hold EM_CI_SWITCH_OFF_TICKS
# passes: the controller's own minimum off is its 15-min cooldown and busy
# hours can cross a high mark often, so only an off that lasts is news; an
# off never posted makes the on after it no switch either. A toggle off posts
# after EM_CI_SWITCH_TICKS.
# The first pass with no remembered state records it silently.
# State: switch.<prefix> (on|off),
# switch_cand.<prefix> ("<state> <passes> <first seen>"), switch_since.<prefix>
# (when the state last posted was first seen).
dur() { if [ "$1" -ge 7200 ]; then echo "$(($1 / 3600)) h"; else echo "$(($1 / 60)) min"; fi; }
switch_why() { # $1: the em-ci-off-why-* suffix -> words
  case "$1" in
    cores) echo "CPU use on the rest of the host is high" ;;
    mem) echo "memory use on the rest of the host is high" ;;
    cpu-psi) echo "the agents are waiting for CPU" ;;
    mem-psi) echo "the host is stalling for memory" ;;
    toggle) echo "turned off by toggle (em-ci-cloudbox)" ;;
    *) echo "pressure on the rest of the host" ;;
  esac
}
for p in $EM_CI_PRIMARY_PREFIX; do
  sw=$(jq -r --arg p "$p" --argjson now "$now" --argjson grace "${EM_CI_SCHEDULE_GRACE_S:-900}" \
    "$UP"'[.runners[] | select((.name | startswith($p)) and .status == "online") | [.labels[].name] as $n
       | {off: ($n | map(select(startswith("em-ci-off-until-")))), on: ($n | map(select(startswith("em-ci-on-until-")))),
          why: ($n | map(select(startswith("em-ci-off-why-")) | sub("^em-ci-off-why-"; ""))), live: live($now; $grace)}
       | select(.live)] as $r
     | if ($r | any(.off | length > 0)) then
         "off \([$r[] | .off[] | sub("^em-ci-off-until-"; "")] | sort | last) \([$r[] | .why[]] | first // "-")"
       elif ($r | any(.on | length > 0)) then "on - -" else "- - -" end' <<<"$runners" 2>/dev/null || echo "- - -")
  read -r st until why <<<"$sw"
  [ "$st" != - ] || { put "switch_cand.$p" ""; continue; }
  cur=$(get "switch.$p" "")
  if [ -z "$cur" ]; then put "switch.$p" "$st"; put "switch_since.$p" ""; continue; fi
  if [ "$st" = "$cur" ]; then put "switch_cand.$p" ""; continue; fi
  read -r cst cn first <<<"$(get "switch_cand.$p" "- 0 0")"
  if [ "$cst" = "$st" ]; then cn=$((cn + 1)); else cn=1; first=$now; fi
  need=${EM_CI_SWITCH_TICKS:-2}
  [ "$st" != off ] || [ "$why" = toggle ] || need=${EM_CI_SWITCH_OFF_TICKS:-$need}
  if [ "$cn" -lt "$need" ]; then put "switch_cand.$p" "$st $cn $first"; continue; fi
  # Durations from when each state was first seen, not when it was posted.
  since=$(get "switch_since.$p" "")
  if [ "$st" = off ]; then
    if [ "$until" = never ]; then back="until it is turned back on"
    elif [[ $until =~ ^[0-9]+$ ]]; then back="back on no earlier than $(date -d "@$until" '+%H:%M %Z')"
    else back="back on when the pressure eases"; fi
    lead="is off"; [ "$why" = toggle ] || lead="has been off for $(dur $((now - first)))"
    prior=""; [ -z "$since" ] || prior=" (on for $(dur $((first - since))) before that)"
    msg="em-ci: ${p%-} CI $lead$prior: $(switch_why "$why"); $back. Running jobs finish; it takes no new ones. Why, in numbers: journalctl -u em-ci-schedule -n 5 on ${p%-}."
  else
    msg="em-ci: ${p%-} CI is back on${since:+ after $(dur $((first - since))) off}."
  fi
  # Latch only on a successful send, so a lost post is retried next pass.
  if send "$msg"; then
    put "switch.$p" "$st"; put "switch_since.$p" "$first"; put "switch_cand.$p" ""
  else
    put "switch_cand.$p" "$st $cn $first"
  fi
done

# OVERFLOW MEMORY GATE (eternal-machinery bead 3tv22). Overflow must not starve
# devbox's own work (the live game stack, the agent pools, test VMs). Each
# overflow job is budgeted at EM_CI_OVERFLOW_JOB_GB GiB, its container's
# MemoryMax (em-ci-failover.nix derives it; em-ci.nix caps the container's swap,
# which on devbox is zram in host RAM), above a floor of EM_CI_OVERFLOW_FLOOR_GB:
#   room    = (MemAvailable - floor) / job    (whole jobs, never negative)
#   allowed = room - busy devbox runners
# and only the first `allowed` IDLE runners of EM_CI_FALLBACK_RUNNERS (in that
# order) get the overflow label. A busy runner is charged a full job for as long
# as it is busy, although MemAvailable already shows part of its use: this is
# conservative on purpose (a job that has just started shows none of it yet),
# and with the game window up devbox never has room for two, so in practice
# overflow is one devbox runner at a time. Busy runners lose the label; that
# never touches a running job, and a runner that finishes is re-judged on the
# next pass. Measured on 12-07 (cgroup anon+shmem, peak per job): Conformance
# 2.8 GiB on devbox, 4.2 on gamebox; Agno 1.4; Linters 1.5 (gamebox); Elixir
# 3.2 (gamebox). Light jobs fit the 6 GiB budget. The old single gate
# (14 GB, for two runners at once) held light overflow back for hours at
# ~13.5 GB with the game window up; at that level this one admits one job.
# Failover ignores the gate (gamebox is down).
mem_kb=$(awk '/^MemAvailable:/ {print $2}' "${EM_CI_MEMINFO:-/proc/meminfo}" 2>/dev/null || true)
grant=" "
if [ "$overflow" = 1 ] && [ "$desired" = absent ]; then
  floor_kb=$((EM_CI_OVERFLOW_FLOOR_GB * 1024 * 1024)); job_kb=$((EM_CI_OVERFLOW_JOB_GB * 1024 * 1024))
  room=0
  if [ -n "$mem_kb" ] && [ "$mem_kb" -gt "$floor_kb" ]; then room=$(( (mem_kb - floor_kb) / job_kb )); fi
  busy_n=$(jq --arg r "$EM_CI_FALLBACK_RUNNERS" \
    '($r | split(" ") | map(select(. != ""))) as $f
     | [.runners[] | select((.name as $n | $f | index($n)) != null and .status == "online" and .busy == true)] | length' <<<"$runners")
  allowed=$((room - busy_n)); [ "$allowed" -gt 0 ] || allowed=0
  for name in $EM_CI_FALLBACK_RUNNERS; do
    [ "$allowed" -gt 0 ] || break
    if jq -e --arg n "$name" 'any(.runners[]; .name == $n and .status == "online" and .busy == false)' >/dev/null <<<"$runners"; then
      grant="$grant$name "; allowed=$((allowed - 1))
    fi
  done
  g=${grant# }; g=${g% }   # trimmed, for the log
  echo "em-ci overflow: devbox MemAvailable ${mem_kb:-unknown} kB = room for $room job(s) of $EM_CI_OVERFLOW_JOB_GB GiB above the $EM_CI_OVERFLOW_FLOOR_GB GiB floor, $busy_n devbox runner(s) busy; overflow label on: ${g:-none}."
fi

light=${EM_CI_LIGHT_LABEL:-}
want=$desired          # EM_CI_LABEL
want_light=$desired    # EM_CI_LIGHT_LABEL, when set
# Overflow is per runner (the gate above): $grant decides, the label is the light
# one when EM_CI_LIGHT_LABEL is set, else EM_CI_LABEL.
runner_wants() { # $1 runner name -> sets w, wl
  w=$want; wl=$want_light
  if [ "$overflow" = 1 ] && [ "$desired" = absent ]; then
    local gw=absent
    case "$grant" in *" $1 "*) gw=present ;; esac
    if [ -n "$light" ]; then wl=$gw; else w=$gw; fi
  fi
}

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
  runner_wants "$name"
  reconcile "$name" "$EM_CI_LABEL" "$w"
  [ -z "$light" ] || reconcile "$name" "$light" "$wl"
done
# Control-only runners never carry the heavy or light label, whatever the mode.
for name in ${EM_CI_CONTROL_ONLY_RUNNERS:-}; do
  reconcile "$name" "$EM_CI_LABEL" absent
  [ -z "$light" ] || reconcile "$name" "$light" absent
done

# Control label: add-only, on devbox's runners and every online primary runner,
# whatever the mode. Names come from this pass's GET, so no extra read.
control=${EM_CI_CONTROL_LABEL:-}
if [ -n "$control" ]; then
  for name in $EM_CI_FALLBACK_RUNNERS; do
    reconcile "$name" "$control" present
  done
  for name in ${EM_CI_CONTROL_ONLY_RUNNERS:-}; do
    reconcile "$name" "$control" present
  done
  # Not on a scheduled-off primary (em-ci-off-until-* marker, evos1): its
  # controller took the label away on purpose.
  while IFS= read -r name; do
    [ -z "$name" ] || reconcile "$name" "$control" present
  done < <(jq -r --arg p "$EM_CI_PRIMARY_PREFIX" \
    "$ISP"'.runners[] | select(isp($p) and .status == "online"
      and ([.labels[].name] | any(.[]; startswith("em-ci-off-until-")) | not)) | .name' <<<"$runners")
fi

# A failed write is retried next pass (drift is recomputed from the GET), but a
# persistent one would leave devbox's label wrong forever, so count passes.
if [ "$write_failed" = 1 ]; then
  want_desc="$EM_CI_LABEL $want"
  [ -z "$light" ] || want_desc="$want_desc, $light $want_light"
  [ "$overflow" = 0 ] || [ "$desired" = present ] || want_desc="$want_desc (overflow label on:$grant)"
  [ -z "$control" ] || want_desc="$want_desc, $control present"
  write_errors=$((write_errors + 1))
  [ "$write_errors" -ne "$EM_CI_ERROR_ALERT" ] ||
    send "em-ci failover (devbox): label writes on devbox runners have failed for $write_errors passes; devbox labels do not match '$want_desc'." || true
else
  write_errors=0
fi

put desired "$desired"; put on "$on"; put off "$off"; put write_errors "$write_errors"
put overflow "$overflow"; put sat "$sat"; put unsat "$unsat"
