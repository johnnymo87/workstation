# lgtm-mono

Host tooling and daemon scripts for the `lgtm-mono` container review service on cloudbox.

## Subcommands

- `lgtm-mono deploy [--sha <40-hex>] [--no-restart] [--store <dir>] [--port-test-script <path>] [--stage-only]`
  Builds and deploys a merged mono commit to `lgtm-mono:<sha12>`.
  - **Trust anchor**: Fetches strictly into `<serviceDir>/mono.git` (bare repo, mounted nowhere) with `GIT_NO_REPLACE_OBJECTS=1` and `core.hooksPath=/dev/null`. Never reads `~/projects/mono` (which the container mounts read-write).
  - Target sha must be merged into mono's `main` (`status` is `identical` or `ahead` via GitHub compare API).
  - Builds and tests `wonder/ai/lgtm` in the offline port-test container (`lgtm-port-test:26.12.1-git`).
  - Requires `container/Dockerfile` in the exported tree (food-truck/mono#6375). Pre-#6375 commits cannot be built by `deploy`.
  - Builds `lgtm-mono:<sha12>` image, pins it via `lgtm-pin-mono-<sha12>`, records to `deployed.json` and `history.jsonl`, saves ceiling to `<serviceDir>/ceilings/<sha12>.json`, copies ceiling to `deployed-ceiling.json` on real deploy (not `--stage-only`), and prunes old images and ceilings (retains current and previous).
  - Restarts `lgtm-mono.service` (unless `--no-restart`) and verifies container health within 120s (container must be running with new image and unchanged StartedAt for 30s).

- `lgtm-mono owned [--write] [--restart] --request-orgs <csv|none> [--only <owner/repo,...>]`
  Derives owned repos from `<serviceDir>/deployed-ceiling.json`.
  - `--request-orgs` is required (`none` for no request orgs, or comma-separated GitHub orgs).
  - Validates that non-empty `requestOrgs` is supported by `deployed.json` capabilities.
  - With `--write`, atomically writes `<serviceDir>/config/owned-repos.json` (0600).
  - With `--restart`, restarts `lgtm-mono.service` if content changed.

- `lgtm-mono rollback [--allow-drop-request-orgs]`
  Rolls back to the retained previous deployment from `deployed.json`.
  - Requires target image `lgtm-mono:<prev12>` to exist locally.
  - Reconstructs capabilities from `history.jsonl`.
  - Restores `<serviceDir>/deployed-ceiling.json` from `<serviceDir>/ceilings/<prev12>.json` if present.
  - If target lacks `requestOrgs` capability and `owned-repos.json` has `requestOrgs`, refuses unless `--allow-drop-request-orgs`. If dropped, prints the exact `lgtm-mono owned --write --request-orgs ...` command to re-arm after rolling forward.
  - Swaps `previous` in `deployed.json`, appends history with `rollback: true`, and restarts the service. Does not prune images.
  - **Limits**: Pre-#6375 mono commits cannot be built by `deploy`; rollback to a pre-#6375 commit is possible only while its image remains retained locally.

- `lgtm-mono restart`
  Restarts `lgtm-mono.service` via sudo when installed and armed.

- `lgtm-mono status`
  Prints JSON status of deployed image, owned repos, service status, container status, ceiling repo count, and lock holder.

- `lgtm-mono port-test-image`
  Builds `lgtm-port-test:26.12.1-git` from `share/lgtm-mono/port-test.Dockerfile` and creates the pin container `lgtm-pin-port-test-26.12.1-git`.

- `lgtm-mono-kill-switch stop [--reason TEXT] | resume | probe | status | revoke-github | revoke-slack`
  P2c kill switch. Staged under `<serviceDir>/kill-switch.json`. Stops the service, kills containers, and halts minting.

- `lgtm-mono-egress-watch`
  5-minute probe curl from inside the container namespace to GitHub (`/zen`). Alerts via pigeon if egress fails for >=20 min.

- `lgtm-mono-feed-watch`
  6-hour probe of Azure DevOps package-feed PATs and expiry reminder check against `expiry.json`.

## Exclusive Deploy Lock

Mutating subcommands (`deploy`, `owned --write`, `rollback`, `port-test-image`) acquire an exclusive lock `<serviceDir>/deploy.lock`. Stale locks from dead processes are automatically cleaned up.

## One-time Operator Cutover Steps

Before the first `home-manager switch` on cloudbox:
1. Stop and disable any existing hand-installed user timers/services:
   `systemctl --user stop lgtm-mono-egress-watch.timer lgtm-mono-feed-watch.timer`
2. Remove the hand-installed unit files in `~/.config/systemd/user`:
   `rm -f ~/.config/systemd/user/lgtm-mono-egress-watch.* ~/.config/systemd/user/lgtm-mono-feed-watch.*`
3. Reload systemd user daemon:
   `systemctl --user daemon-reload`
