# Runbook: eternal-machinery CI runners (gamebox, cloudbox, devbox)

Self-hosted GitHub Actions runners for `johnnymo87/eternal-machinery`, defined
in this repo. The eternal-machinery side (which job asks for which label, the
hosted fallback, "runner dirty") is that repo's
`docs/runbooks/ci-self-hosted.md`.

| Host | Runners | Role | Config |
|---|---|---|---|
| gamebox (x86_64) | `gamebox-em-ci-1..3`, 3 CPU / 5 GiB | primary, always | `hosts/gamebox/em-ci.nix` |
| cloudbox (aarch64) | `cloudbox-em-ci-1..4`, 4 CPU / 6 GiB, 8 CPUs / 24 GiB together | primary **outside working hours** (schedule below) | `hosts/cloudbox/em-ci.nix` |
| devbox (aarch64) | `devbox-em-ci-1/2` (+ control-only `-3`) | failover when every primary is offline; overflow (light jobs) when every primary is busy and devbox has memory | `hosts/devbox/em-ci.nix`, `hosts/devbox/em-ci-failover.*` |

Shared module: `modules/em-ci-runners.nix` (containers, egress fence, builder
fence, disk watchdog, schedule).

## Is cloudbox taking CI? (the toggle)

By default cloudbox takes **no new jobs Mon-Fri 08:00-18:00 America/New_York**
(Jonathan's agents get the CPU) and takes them at every other time, weekends
included. A job already running when it switches off finishes. Changes take
effect within a minute.

From any host with `gh` logged in as johnnymo87 (`em-ci-cloudbox` is in
home-manager on devbox, cloudbox and the Mac):

```bash
em-ci-cloudbox status                         # what applies now and why, and each runner's labels
em-ci-cloudbox on                             # take CI now, until midnight tonight (then back to the schedule)
em-ci-cloudbox off                            # no new CI now, until midnight tonight
em-ci-cloudbox off --until "tomorrow 08:00"   # any GNU date expression, in New York time
em-ci-cloudbox on --until "fri 18:00"
em-ci-cloudbox on for "3 hours"
em-ci-cloudbox on --forever                   # no end (off --forever likewise) ...
em-ci-cloudbox auto                           # ... until this: back to the schedule
```

Typical uses: **working late** -> `em-ci-cloudbox off` (cloudbox stays yours
until midnight); **a day off** -> `em-ci-cloudbox on` (CI gets cloudbox today).

**Holidays are not in the schedule.** On a US holiday (or any weekday off),
run `em-ci-cloudbox on` in the morning; it lapses at midnight.

### Without the command (phone, browser)

The switch is the repo variable **`CLOUDBOX_CI`** in eternal-machinery
(Settings > Secrets and variables > Actions > Variables, or
`gh variable set CLOUDBOX_CI -R johnnymo87/eternal-machinery --body '...'`):

| Value | Meaning |
|---|---|
| unset, or `auto` | the schedule |
| `on` / `off` | forced, no end |
| `on until 2026-12-09T23:59:00-05:00` | forced on until then, then the schedule |
| `off until 2026-12-09T08:00:00-05:00` | forced off until then, then the schedule |

An `until` must be ISO 8601 **with an offset** (or `Z`, or `@<epoch>`).
Anything relative or zone-less (`tomorrow`, `17:00`) is ignored and the
schedule applies, because it would be re-read every minute and never lapse.

### How it works

`em-ci-schedule.timer` on cloudbox (every minute; `pkgs/em-ci-schedule`) reads
`CLOUDBOX_CI` and sets each cloudbox runner's custom labels:

- on: `em-ci`, `em-ci-light`, `em-ci-control`, plus `em-ci-on-until-<epoch>`
  (when the schedule next turns it off);
- off: a lone `em-ci-off-until-<epoch|never>`, which no job asks for.

The containers keep running either way. devbox's `em-ci-failover` reads the
markers: a scheduled-off cloudbox is neither capacity nor an outage, and a
marker more than 15 minutes past its epoch means the controller stopped (alert).

Checks: `journalctl -u em-ci-schedule -n 5` (cloudbox),
`em-ci-cloudbox status` (anywhere).

Known gap: a cloudbox container restart re-registers its runner with the work
labels, so during working hours it can take a job for up to a minute before the
controller turns it off again.

## Alerts (Slack #em-alerts, from devbox's em-ci-failover)

- cloudbox runners down (offline, online without labels, or schedule controller
  stopped) for **30 min**; a scheduled off does not count;
- gamebox runners down for **9 h** (its runners stop during game streaming);
- GitHub API or label writes failing for 10 passes.

## Deploying

A system switch on a host restarts its em-ci containers when their unit
changes, which kills running jobs. Drain first: remove the runners' work labels
with the API, wait until they are idle, switch, then restore the labels on
gamebox (cloudbox's controller and devbox's failover restore their own). Order
for changes to the failover or schedule: devbox before cloudbox. gamebox builds
itself: `ssh gamebox`, then `sudo nixos-rebuild switch --flake .#gamebox` from
a checkout there.
