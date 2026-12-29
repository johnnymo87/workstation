# Runbook: eternal-machinery CI runners (gamebox, cloudbox, devbox)

Self-hosted GitHub Actions runners for `johnnymo87/eternal-machinery`, defined
in this repo. The eternal-machinery side (which job asks for which label, the
hosted fallback, "runner dirty") is that repo's
`docs/runbooks/ci-self-hosted.md`.

| Host | Runners | Role | Config |
|---|---|---|---|
| gamebox (x86_64) | `gamebox-em-ci-1..3`, 3 CPU / 5 GiB | primary, except **while a Moonlight client is connected** ([below](#is-gamebox-taking-ci-the-game-pause)) | `hosts/gamebox/em-ci.nix` |
| cloudbox (aarch64) | `cloudbox-em-ci-1..4`, 4 CPU / 6 GiB, 8 CPUs / 24 GiB together | primary **while the rest of cloudbox leaves room** (switch below) | `hosts/cloudbox/em-ci.nix` |
| devbox (aarch64) | `devbox-em-ci-1/2` (+ control-only `-3`) | failover when every primary is offline; overflow (light jobs) when every primary is busy and devbox has memory | `hosts/devbox/em-ci.nix`, `hosts/devbox/em-ci-failover.*` |

Shared module: `modules/em-ci-runners.nix` (containers, egress fence, builder
fence, disk watchdog, pressure switch).

## Is cloudbox taking CI? (the toggle)

By default (`auto`) cloudbox **yields to pressure, not the clock**: it takes
jobs while everything else on cloudbox (Jonathan's agent sessions, their
builds, private-ci, the nix-daemon) leaves room, and takes **no new jobs**
once that load needs the CPU or memory. A job already running when it switches
off finishes. A toggle takes effect within a minute; CPU use counts as a
five-minute mean, the other signals at once.

| Signal (measured on cloudbox every minute) | Off at | On again when under, for 15 min |
|---|---|---|
| CPU used outside `machine.slice` (both CI tenants), cores (of 16), mean over 5 min | 8 | 6 |
| memory in use by everything except em-ci, GiB (of 62) | 30 | 26 |
| CPU stall of the agents' tool commands and builds (`user.slice` `cpu.pressure` some avg60), % | 20 | 10 |
| host memory stall (`/proc/pressure/memory` some avg60), % | 10 | 5 |

Off as soon as any one signal reaches its mark; on again only once every
signal has stayed under its low mark for 15 minutes. Marks are calibrated
against a 90-minute sample of cloudbox in working hours with CI forced on
(2026-12-08 16:55-18:25Z, p50 / p90 / max):

- CPU outside both CI slices: 4.6 / 11.0 / 13.8 cores. `user.slice` alone
  used 2.6 / 10.1 / 12.7, and the host was close to saturated
  (14.9 cores at p90, load1 at p50 28). These bursts are what CI yields to.
- `user.slice` CPU stall: 5.7 / 23.8 / 41 %. Some of that stall was
  CI-induced. The quiet median sits well under the low mark.
- Memory outside em-ci: 10.3 / 12.8 / 15.7 GiB, with MemAvailable never below
  45 GiB. Memory never came near its marks; they guard against an outlier.
- Host memory stall: 1.3 / 3.1 / 6.4 %. A low mark of 1 % would have held CI
  off for good, so the marks are 10 and 5.
- The nix-daemon used at most 0.19 cores, so CI's own builds through it do not
  move the CPU signal.

**Audit of 2026-12-29** (bead eternal-machinery-nca33; cloudbox's journal
12-25 to 12-29, all it still held). Until then CPU was judged on single
one-minute samples, and CI was off far more than the box needed:

- 10 offs, 9.4 h in 4.5 days (4.2 h of 12-29 before 13:30), every one
  triggered by `cores`. No memory or stall signal ever triggered one.
- The biggest user on 12-29 (05:30-13:30) was a background job, not a session:
  `lgtm-shepherd.service`, a third of all CPU used on the host (CI included).
  It runs every 5 minutes at 3-4 cores, which kept lifting the rest of the box
  over the 6-core low mark, so the 15 quiet minutes never came.
- 38 of the 43 bursts at 8+ cores lasted one or two minutes. While CI was off,
  the rest of the box used under 6 of 16 cores in 74 % of the minutes. Each
  new one-minute burst restarted the 15-minute wait.
- No sign that CI slowed the agents at low load: with the rest of the box under 4 cores, the
  p90 of their CPU stall was 0.13 % with four CI jobs running and 0.01 % with
  none. The stall reached 10 % only when their own load passed 8 cores.
  How much CI adds above 8 cores is not measured: CI was always off there, bar
  jobs still finishing (28 minutes, no worse).
- No job started on cloudbox while it was off, and no running job was stopped
  by a switch.

Hence the five-minute mean (`coresWindowSec`), with the marks and the
15-minute wait unchanged. Replayed over the same 4.5 days it gives 4 or 5
offs and 2.0-2.4 h (1.3 h on 12-29). Sustained load turns CI off in 3-5 minutes;
a load that stalls the agents by 20 % does so within a minute or two. To see
whether CI now adds stall, compare `agents cpu psi` in the journal.

Marks are
`services.em-ci-runners.schedule.pressure` in `hosts/cloudbox/em-ci.nix`.

From any host with `gh` logged in as johnnymo87. `em-ci-cloudbox` is in
home-manager on devbox, cloudbox and the Mac, so it appears there with the
next home-manager switch (pull-workstation within ~4 h on the NixOS hosts,
`home-switch` on the Mac); until then use the variable below.

```bash
em-ci-cloudbox status                         # what applies now and why, and each runner's labels
em-ci-cloudbox on                             # take CI now whatever the load, until midnight tonight (then auto)
em-ci-cloudbox off                            # no new CI now whatever the load, until midnight tonight
em-ci-cloudbox off --until "tomorrow 08:00"   # any GNU date expression, in New York time
em-ci-cloudbox on --until "fri 18:00"
em-ci-cloudbox on for "3 hours"
em-ci-cloudbox on --forever                   # no end (off --forever likewise) ...
em-ci-cloudbox auto                           # ... until this: back to yielding on pressure
```

Typical uses: **a heavy session needs all of cloudbox** -> `em-ci-cloudbox off`;
**CI is urgent and cloudbox is busy** -> `em-ci-cloudbox on`. Both lapse at
midnight.

### Without the command (phone, browser)

The switch is the repo variable **`CLOUDBOX_CI`** in eternal-machinery
(Settings > Secrets and variables > Actions > Variables, or
`gh variable set CLOUDBOX_CI -R johnnymo87/eternal-machinery --body '...'`):

| Value | Meaning |
|---|---|
| unset, or `auto` | yield to pressure |
| `on` / `off` | forced, no end |
| `on until 2026-12-09T23:59:00-05:00` | forced on until then, then auto |
| `off until 2026-12-09T08:00:00-05:00` | forced off until then, then auto |

**Unlike the command, a bare `on`/`off` written here never lapses** (the
command writes `on until <midnight>`). Values are lowercase; anything else
(`On`, `tomorrow`) means auto. An `until` must be ISO 8601 **with an
offset** (or `Z`, or `@<epoch>`); relative or zone-less times are ignored
because they would be re-read every minute and never lapse. Confirm with
`em-ci-cloudbox status`.

### How it works

`em-ci-schedule.timer` on cloudbox (every minute; `pkgs/em-ci-schedule`) reads
`CLOUDBOX_CI`, under `auto` measures the host, and sets each cloudbox runner's
custom labels:

- on: `em-ci`, `em-ci-light`, `em-ci-control`, plus `em-ci-on-until-<epoch|never>`
  (a lease the controller renews every half hour, or a forced on's end);
- off: `em-ci-off-until-<epoch|never>` and `em-ci-off-why-<signal>`, which no
  job asks for; the epoch is the earliest it can turn on again, and moves on
  (5-minute steps) while the pressure lasts. The why is the signal that turned
  it off (`cores`, `mem`, `cpu-psi`, `mem-psi`) or `toggle`, and stays until it
  is on again.

The journal line of every pass names the signals and the reason, e.g.
`auto: cloudbox yields to pressure: pressure: cores>=8 (others 9.1 cores, ...); last pass 12.3 cores`
(the first number is the five-minute mean the decision uses).
CPU is counted outside `machine.slice`: em-ci's own load never switches em-ci
off, and private-ci (pinned to CPUs 10-15, which em-ci never uses) is load
em-ci yielding could not relieve. Memory is counted outside em-ci's anon+shmem,
private-ci included, since memory is shared. Caveats: builds the nix-daemon
runs *for* a CI job count against CI; the `user.slice` stall includes stall CI
causes, which the CPU weights (machine.slice 20 vs 100) keep small, and at its
mark the agents are waiting whatever the cause; the serves themselves are not
in `user.slice` and count only through the CPU and memory signals.

A signal that cannot be read has no say (cloudbox keeps taking CI rather than
being held off for good) and fails the unit, as does a missing
`machine-emci.slice`: `systemctl status em-ci-schedule` shows
`cannot measure: <signals>`.

The containers keep running either way. devbox's `em-ci-failover` reads the
markers: an off cloudbox is neither capacity (with gamebox down, devbox fails
over) nor an outage, and a marker more than 15 minutes past its epoch means the
controller stopped (alert after 30 min more). With the half-hour lease that
catches a dead controller within about 75 minutes, on or off, except under a
`never` marker (`--forever`, or a bare `on`/`off` variable). A variable the
controller cannot read applies auto and fails the unit
(`systemctl status em-ci-schedule`) but alerts no one.

Checks: `journalctl -u em-ci-schedule -n 5` (cloudbox),
`em-ci-cloudbox status` (anywhere).

Known gap: a cloudbox container restart re-registers its runner with the work
labels, so while cloudbox is off it can take a job for up to a minute before the
controller turns it off again.

## Is gamebox taking CI? (the game pause)

gamebox's runners stop while Jonathan is connected to it with Moonlight, and
come back by themselves once he is not. A job running when he connects is
cancelled and needs a re-run.

| What happens | Runners |
|---|---|
| A client connects, or comes back to an app left running | stop at once (a return is seen within ~5 s) |
| It disconnects or quits, nothing left running (an idle Steam does not count) | back after **3 min** |
| It disconnects with a game left running | back **3 min** after the game exits, and after **15 min** at the latest; the game keeps running, beside CI |
| It returns within those 3 or 15 min (network drop, next game) | stay stopped, nothing flaps |
| Sunshine crashes or restarts | as a disconnect |
| A long stream | stay stopped as long as it lasts |

"Connected" is read from the kernel every 5 s: Sunshine keeps its video port
(UDP 47998) open exactly while it has a client, and drops a silent client after
10 s. A game started with nobody connected does not pause CI. The times are
`EM_CI_GRACE_S` and `EM_CI_GAME_GRACE_S` in `hosts/gamebox/em-ci-pause.nix`;
the logic is `hosts/gamebox/em-ci-pause.sh`.

- `em-ci-pause.service` is the pause: active = runners stopped. Sunshine's do
  command starts it.
- `em-ci-stream-watch.service` starts it for a client that resumes an app, when
  Sunshine runs no command.
- `em-ci-reconcile.timer` (5 min) backs up both.

On gamebox:

```bash
systemctl is-active em-ci-pause                                # active = paused
journalctl -u em-ci-pause -u em-ci-stream-watch -n 20          # why it started or ended
grep -c ':BB7E ' /proc/net/udp                                 # 1 = a client is connected
sudo systemctl stop em-ci-pause                                # end a pause now (it restarts if a client is connected)
```

A pause that ends while the disk watchdog is failed leaves the runners stopped,
as the watchdog wants.

## When gamebox is off too

With gamebox off (a game stream) and cloudbox yielding, devbox carries CI alone
on two runners. On 2026-12-29 the Elixir job took 53-54 min there and two more
were cancelled at its 55-min limit; bead eternal-machinery-kdubj.130 regroups
the tests to shorten it. cloudbox's marks are the same whether gamebox
is on or off: Jonathan's work comes first there either way. If CI is urgent,
he can run `em-ci-cloudbox on`.

## Alerts (Slack #em-alerts, from devbox's em-ci-failover)

- cloudbox runners down (offline, online without labels, or schedule controller
  stopped) for **30 min**; a scheduled off does not count;
- gamebox runners down for **9 h** (its runners stop while a Moonlight client is
  connected, with no upper limit, so a longer stream alerts too);
- GitHub API or label writes failing for 10 passes;
- cloudbox CI off for **30 min** under pressure (with the signal that turned
  it off and the earliest it can come back), or turned off by toggle (within
  ~2 min); then back on (with how long it was off), once per switch. A
  shorter pressure off posts nothing, nor does the on after it. devbox reads
  the switch from cloudbox's markers.

## Deploying

`container@em-ci-N` units set `restartIfChanged = false`, `em-ci-egress-fence`
sets `reloadIfChanged = true` (so a fence change reloads in place without
stopping containers through `Requires=`), and the PAT secret does not set
`restartUnits`, so a `nixos-rebuild switch` (or PAT rotation) no longer
restarts containers immediately or kills running jobs. Removing a container
from `runners` still stops that container immediately on switch
(`X-StopOnRemoval`).

Instead, each container records the `readlink -f` target of its unit file and
the SHA-256 content hash of the PAT file in `/run/em-ci-applied/<name>` on
start, and `em-ci-pending-restart.timer` (every minute, skipping passes while
`/run/nixos/switch-to-configuration.lock` is held) restarts any active
container whose recorded stamp no longer matches once it has no
`Runner.Worker` process. A `sops-nix` generation bump with identical PAT
content does not trigger a restart. To narrow the idle-check-to-restart race,
it freezes `github-runner-em-ci.service` via cgroup v2, re-checks for
`Runner.Worker`, kills the frozen listener PIDs, unfreezes, and runs
`systemctl try-restart`. If a container stays on old config for more than 90
minutes, `em-ci-pending-restart.service` logs a `<3>` warning (with the
reason) and exits non-zero; overdue failures are surfaced via
`systemctl --failed` (not yet wired to `#em-alerts`). It skips when the pause
flag is present or `em-ci-disk-watchdog.service` is failed, defers when the
unit/PAT or payload cgroup cannot be read, and never starts a stopped
container.

For an immediate cutover (or on the first deploy before this change is active),
drain first, per host, wait until its runners are idle, then switch:

- **gamebox:** delete `em-ci` and `em-ci-light` from its runners with the API
  (failover keeps re-adding `em-ci-control`; control jobs take seconds), then
  put them back after the switch:
  `gh api -X PUT repos/johnnymo87/eternal-machinery/actions/runners/<id>/labels --input -` with
  `{"labels":["em-ci","em-ci-light","em-ci-control"]}`. gamebox builds itself:
  `ssh gamebox`, then `sudo nixos-rebuild switch --flake .#gamebox` from a checkout there.
  A switch leaves a game pause in progress on its old code; if `em-ci-pause.*`
  changed, run `sudo systemctl try-restart em-ci-pause` after it.
- **cloudbox:** `em-ci-cloudbox off --until "<an hour from now>"` (its
  controller would put deleted labels back within a minute), then
  `em-ci-cloudbox auto` after the switch.
- **devbox:** stop `em-ci-failover.timer` first (it re-adds labels every pass),
  delete the labels, switch, and start the timer again.

For changes to the failover or the schedule: devbox before cloudbox.
