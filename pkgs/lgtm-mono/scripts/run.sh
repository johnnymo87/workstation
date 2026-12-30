#!/usr/bin/env bash
# Run the lgtm-mono container in the foreground (lgtm-oqw2.20). The `lgtm-mono` systemd unit
# (workstation) runs this as dev; an operator runs it by hand only for a
# dry run (`run.sh --dry-run`), which uses its own container name and scratch space.
#
# Everything the container gets is decided here:
#   - image: the one `lgtm-mono deploy` recorded in deployed.json;
#   - repos: owned-repos.json, managed by `lgtm-mono owned --write`;
#     a writable projects directory is mounted at /home/dev/projects (backed by $SERVICE_DIR/projects,
#     or scratch on dry run, so out-of-ceiling clones can be created there), and each owned repo
#     (plus mono) is bind-mounted on top;
#   - network: lgtm-mono only, whose host firewall rules must be in place (the unit orders after
#     lgtm-mono-network.service; this re-checks, because a start without them would expose the
#     host's own services to PR code);
#   - credentials: the reviewer PATs (read-only), a copy of the #lgtm Slack bot token, and the
#     directory holding the host-minted one-hour Vertex token. No refresh token, no /run/secrets.
#     Plus, read-only, the netrc with a Packaging-Read Azure DevOps PAT: mono's bazel fetches
#     private Maven artifacts from that feed, and BuildBuddy's remote downloader
#     does not pass credentials, so without it every mono impact query is partial (exit 3).
#     Gradle dependency resolution (`lgtm-gradlew`) reads the same netrc for private Maven feeds.
set -euo pipefail

SERVICE_DIR="${LGTM_MONO_SERVICE_DIR:-$HOME/.local/state/lgtm-mono-service}"
STATE_DIR="$HOME/.local/state/lgtm"
TOKENS_DIR="$HOME/.config/lgtm/tokens"
PROJECTS_DIR="$HOME/projects"
LANES_DIR="$HOME/projects/eng-agent-platform/lanes"
LANE_STATE_DIR="$HOME/.local/state/lane-maven-renovate"
FEED_DIR="${LGTM_MONO_FEED_DIR:-$HOME/.config/lgtm/mono-feed}"
SLACK_SECRET="${LGTM_MONO_SLACK_SECRET:-/run/secrets/lgtm_slack_bot_token}"
# The org config secret (JSON) supplies the Slack channel and the mono repo; read below, after the
# kill-switch check, so that a stop never needs it.
ORG_CONFIG="${WORKSTATION_ORG_CONFIG:-/run/secrets/org_config}"
GCP_PROJECT_SECRET="${LGTM_MONO_GCP_PROJECT_SECRET:-/run/secrets/google_cloud_project}"
GOOSE_LINK="${LGTM_MONO_GOOSE_LINK:-/var/lib/goose/current}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"

die() { echo "lgtm-mono run: $*" >&2; exit 1; }

dry_run=0
for a in "$@"; do [[ "$a" == "--dry-run" ]] && dry_run=1; done

# --- the kill switch (lgtm-mono-kill-switch stop) wins over every start: the unit's Restart=, a docker
# restart, a switch, a reboot, a deploy's restart. Exit 0 so systemd does not retry or page.
if [[ -e "$SERVICE_DIR/kill-switch.json" ]]; then
  echo "lgtm-mono run: the kill switch is on ($SERVICE_DIR/kill-switch.json); not starting. Undo with lgtm-mono-kill-switch resume." >&2
  exit 0
fi

# --- network: must be lgtm-mono with its rules applied ---------------------------------------
if [[ "${LGTM_MONO_SKIP_NETWORK_UNIT_CHECK:-0}" != 1 ]]; then
  systemctl is-active --quiet lgtm-mono-network.service || die "lgtm-mono-network.service is not active; refusing to start without its firewall rules"
fi
net="$(docker network inspect lgtm-mono --format '{{index .Options "com.docker.network.bridge.name"}} {{.EnableIPv6}} {{index .Options "com.docker.network.bridge.enable_icc"}}' 2>/dev/null)" \
  || die "docker network lgtm-mono does not exist"
[[ "$net" == "br-lgtm-mono false false" ]] || die "docker network lgtm-mono is not the expected bridge (got: $net; want: br-lgtm-mono false false)"

# --- what to run ------------------------------------------------------------------------------
deployed="$SERVICE_DIR/deployed.json"
[[ -r "$deployed" ]] || die "$deployed missing: run 'lgtm-mono deploy' first"
image="$(jq -er .image "$deployed")" || die "$deployed has no image"
docker image inspect "$image" >/dev/null 2>&1 || die "deployed image $image is not present"

owned_dir="$SERVICE_DIR/config"
owned="$owned_dir/owned-repos.json"
[[ -r "$owned" ]] || die "$owned missing: run 'lgtm-mono owned --write ...' first"
jq -e '.version == 1 and (.repos | type == "array") and all(.repos[]; type == "string" and test("^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$")) and ((has("requestOrgs") | not) or ((.requestOrgs | type == "array") and all(.requestOrgs[]; type == "string" and test("^[A-Za-z0-9_.-]+$"))))' "$owned" >/dev/null \
  || die "$owned is not {version:1, repos:[\"owner/repo\", ...], optional requestOrgs:[\"org\", ...]}"

if jq -e '(.requestOrgs // []) | length > 0' "$owned" >/dev/null 2>&1; then
  jq -e '(.capabilities // []) | index("requestOrgs")' "$deployed" >/dev/null 2>&1 \
    || die "$owned has requestOrgs but deployed image capabilities in $deployed lacks 'requestOrgs'"
fi

mapfile -t repos < <(jq -r '.repos[]' "$owned")

# --- goose: the host's current build, its nix closure mounted read-only ------------------------
goose_out="$(readlink -f "$GOOSE_LINK")"
[[ "$goose_out" == /nix/store/* && -x "$goose_out/bin/goose" ]] || die "$GOOSE_LINK does not resolve to a goose build in the nix store"
mkdir -p "$SERVICE_DIR/gcroots"
# Hold the build against garbage collection while the container uses it, even if goose-link
# moves /var/lib/goose/current meanwhile. A dry run has its own root, so it never un-roots the
# build the live container runs.
gcroot="$SERVICE_DIR/gcroots/goose"; (( dry_run )) && gcroot="$SERVICE_DIR/gcroots/goose-dryrun"
nix-store --add-root "$gcroot" --indirect --realise "$goose_out" >/dev/null
mapfile -t closure < <(nix-store -qR "$goose_out")

# --- secrets the container may hold ---------------------------------------------------------
# A string key of the org config, printed; fails (printing nothing) if the file or the key is bad.
org_key() { jq -er --arg k "$1" '.[$k] | strings | select(length > 0)' "$ORG_CONFIG" 2>/dev/null; }
SLACK_CHANNEL="${LGTM_MONO_SLACK_CHANNEL:-}"
if [[ -z "$SLACK_CHANNEL" ]]; then
  SLACK_CHANNEL="$(org_key lgtm_slack_channel)" \
    || die "org config $ORG_CONFIG is missing, unreadable or invalid, or lacks a string lgtm_slack_channel (or set LGTM_MONO_SLACK_CHANNEL)"
fi
MONO_REPO="$(org_key mono_repo)" \
  || die "org config $ORG_CONFIG is missing, unreadable or invalid, or lacks a string mono_repo"
[[ "$MONO_REPO" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || die "mono_repo in $ORG_CONFIG must look like <owner>/<repo>"
GCP_PROJECT="${LGTM_MONO_GCP_PROJECT:-}"
if [[ -z "$GCP_PROJECT" ]]; then
  [[ -f "$GCP_PROJECT_SECRET" && -r "$GCP_PROJECT_SECRET" ]] \
    || die "GCP project file $GCP_PROJECT_SECRET is not readable (or set LGTM_MONO_GCP_PROJECT)"
  GCP_PROJECT="$(tr -d '[:space:]' <"$GCP_PROJECT_SECRET")"
  [[ -n "$GCP_PROJECT" ]] || die "GCP project file $GCP_PROJECT_SECRET is empty (or set LGTM_MONO_GCP_PROJECT)"
fi
umask 077
mkdir -p "$SERVICE_DIR/run/slack" "$SERVICE_DIR/vertex"
if [[ -r "$SLACK_SECRET" ]]; then
  cp -f "$SLACK_SECRET" "$SERVICE_DIR/run/slack/token.tmp" && mv -f "$SERVICE_DIR/run/slack/token.tmp" "$SERVICE_DIR/run/slack/token"
else
  die "Slack token $SLACK_SECRET is not readable; alerts would be log-only"
fi
# Mint now unless the current token has 40+ minutes left: the timer mints every 20, but a start
# after a pause (or the first arm) would otherwise begin with a dead or dying token.
if ! jq -e --argjson now "$(date +%s)" '.expires_at > $now + 2400' "$SERVICE_DIR/vertex/token.json" >/dev/null 2>&1; then
  "$SCRIPT_DIR/mint-vertex-token.sh" || die "no usable Vertex token and minting failed"
fi

# Opt-in GitHub App installation token pre-check: active only when github-app.json exists.
GITHUB_APP_CONFIG="${LGTM_MONO_GITHUB_APP_CONFIG:-$HOME/.config/lgtm/github-app.json}"
if [[ -e "$GITHUB_APP_CONFIG" ]]; then
  if [[ ! -r "$GITHUB_APP_CONFIG" ]]; then
    if [[ "${LGTM_MONO_REQUIRE_GITHUB_APP_TOKEN:-0}" == 1 ]]; then
      die "$GITHUB_APP_CONFIG exists but is not readable"
    else
      echo "lgtm-mono run: warning: $GITHUB_APP_CONFIG exists but is not readable; continuing (set LGTM_MONO_REQUIRE_GITHUB_APP_TOKEN=1 to fail closed)" >&2
    fi
  else
    gh_app_login="$(jq -er '.login // empty' "$GITHUB_APP_CONFIG" 2>/dev/null)" \
      || die "$GITHUB_APP_CONFIG is missing a valid login"
    [[ "$gh_app_login" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*\[bot\]$ ]] \
      || die "$GITHUB_APP_CONFIG login must be a valid GitHub App bot login ending in [bot]"
    gh_app_tokens_dir="$(jq -r '.tokensDir // empty' "$GITHUB_APP_CONFIG" 2>/dev/null || true)"
    [[ -n "$gh_app_tokens_dir" ]] || gh_app_tokens_dir="$TOKENS_DIR"
    if [[ ! -s "$gh_app_tokens_dir/${gh_app_login}.pat" ]] \
      || ! jq -e --argjson now "$(date +%s)" '.expires_at_epoch_s > $now + 2400' "$gh_app_tokens_dir/${gh_app_login}.meta.json" >/dev/null 2>&1; then
      if ! "$SCRIPT_DIR/mint-github-app-token.sh"; then
        if [[ "${LGTM_MONO_REQUIRE_GITHUB_APP_TOKEN:-0}" == 1 ]]; then
          die "no usable GitHub App token and minting failed"
        else
          echo "lgtm-mono run: warning: GitHub App token pre-mint failed; continuing (set LGTM_MONO_REQUIRE_GITHUB_APP_TOKEN=1 to fail closed)" >&2
        fi
      fi
    fi
  fi
fi

for d in "$STATE_DIR" "$TOKENS_DIR" "$LANES_DIR" "$LANE_STATE_DIR" "$PROJECTS_DIR/mono/.git"; do
  [[ -e "$d" ]] || die "$d does not exist"
done
# The feed credential is needed only for mono's bazel queries: required once mono is owned.
feed=false
if [[ -r "$FEED_DIR/netrc" ]]; then
  feed=true
elif [[ " ${repos[*]:-} " == *" $MONO_REPO "* ]]; then
  die "the mono repo (mono_repo in the org config) is owned but $FEED_DIR/netrc is not readable; mono's bazel impact queries need the package feed"
else
  echo "lgtm-mono run: no $FEED_DIR/netrc; fine while the mono repo is not owned" >&2
fi

# --- docker run ------------------------------------------------------------------------------
if (( dry_run )); then
  # A dry run copies the state dir into TMPDIR (several GB of review roots), so it gets host
  # scratch space instead of a tmpfs, and the real state dir read-only.
  scratch="$SERVICE_DIR/dry-run-scratch"
  rm -rf "$scratch"; mkdir -p "$scratch"
  projects_dir="$scratch/projects"
else
  projects_dir="$SERVICE_DIR/projects"
fi
mkdir -p "$projects_dir"
chmod 0700 "$projects_dir"

args=(
  run --rm --init
  --network lgtm-mono
  --user 1000:1000
  --read-only
  --cap-drop ALL --security-opt no-new-privileges
  --pids-limit 8192
  --cpus "${LGTM_MONO_CPUS:-8}"
  # The runner budgets 4 turns x 1 GiB + a 512 MiB reserve against this cgroup's memory.max, and
  # the bazel server for mono's impact queries (a JVM, whose default heap is a quarter of this
  # limit) shares it: 6g left bazel under 1.5 GiB. The host has 62 GiB.
  --memory "${LGTM_MONO_MEMORY:-16g}" --memory-swap "${LGTM_MONO_MEMORY:-16g}"
  # The service drains running turns on SIGTERM for up to 30 minutes.
  --stop-timeout 2400
  --label lgtm-mono=1
  -e LGTM_OWNED_REPOS=/run/lgtm-mono/config/owned-repos.json
  -e GOOGLE_CLOUD_PROJECT="$GCP_PROJECT"
  -e GOOGLE_CLOUD_LOCATION="${LGTM_MONO_GCP_LOCATION:-global}"
  -e LGTM_GOOSE_MODEL="${LGTM_MONO_MODEL:-claude-opus-5-6}"
  -e LGTM_GOOSE_BIN="$goose_out/bin/goose"
  -e LGTM_SLACK_CHANNEL="$SLACK_CHANNEL"
  -e LGTM_SLACK_TOKEN_FILE=/run/lgtm-mono/slack/token
  -e LGTM_LANE_SCOPE_FILE=/run/lgtm-lane/lanes/scope.json
  -e LGTM_LANE_OWNERSHIP_FILE=/run/lgtm-lane/state/ownership.json
  --mount "type=bind,src=$SERVICE_DIR/vertex,dst=/run/lgtm-mono/vertex,readonly"
  --mount "type=bind,src=$SERVICE_DIR/run/slack,dst=/run/lgtm-mono/slack,readonly"
  --mount "type=bind,src=$owned_dir,dst=/run/lgtm-mono/config,readonly"
  --mount "type=bind,src=$TOKENS_DIR,dst=/home/dev/.config/lgtm/tokens,readonly"
  --mount "type=bind,src=$LANES_DIR,dst=/run/lgtm-lane/lanes,readonly"
  --mount "type=bind,src=$LANE_STATE_DIR,dst=/run/lgtm-lane/state,readonly"
  # Mount writable projects dir before per-repo binds. Docker orders mounts by destination
  # depth, so nested binds (/home/dev/projects/mono, etc.) land on top, allowing the service
  # to clone out-of-ceiling repos into /home/dev/projects/<owner>__<name>.
  # Note: nothing reaps $SERVICE_DIR/projects yet (follow-up).
  --mount "type=bind,src=$projects_dir,dst=/home/dev/projects"
  --mount "type=bind,src=$PROJECTS_DIR/mono,dst=/home/dev/projects/mono"
)
# Bazel startup limits for mono's impact queries. The image's HOME is not the host's, so the
# host ~/.bazelrc (max_idle_secs=300) does not apply, and bazel's defaults (a server idling 3 h
# per worktree, heap a quarter of the cgroup) would let a burst of mono PRs stack JVMs inside the
# 16g limit the goose turns share. Mounted as the system rc, which bazel reads first.
bazelrc_dir="$SERVICE_DIR/run/bazel"
mkdir -p "$bazelrc_dir"
printf 'startup --max_idle_secs=%s\nstartup --host_jvm_args=-Xmx%s\n' \
  "${LGTM_MONO_BAZEL_MAX_IDLE_SECS:-300}" "${LGTM_MONO_BAZEL_XMX:-4g}" >"$bazelrc_dir/bazel.bazelrc.tmp"
mv -f "$bazelrc_dir/bazel.bazelrc.tmp" "$bazelrc_dir/bazel.bazelrc"
args+=(--mount "type=bind,src=$bazelrc_dir/bazel.bazelrc,dst=/etc/bazel.bazelrc,readonly")
if [[ "$feed" == true ]]; then
  args+=(-e NETRC=/run/lgtm-mono/feed/netrc
         --mount "type=bind,src=$FEED_DIR,dst=/run/lgtm-mono/feed,readonly")
fi
for p in "${closure[@]}"; do args+=(--mount "type=bind,src=$p,dst=$p,readonly"); done
for r in "${repos[@]}"; do
  name="${r##*/}"
  [[ "$name" == mono ]] && continue
  [[ -d "$PROJECTS_DIR/$name/.git" ]] || die "clone $PROJECTS_DIR/$name for $r is missing; clone it (HTTPS) before owning the repo"
  args+=(--mount "type=bind,src=$PROJECTS_DIR/$name,dst=/home/dev/projects/$name")
done

if (( dry_run )); then
  # A dry run copies the state dir into TMPDIR (several GB of review roots), so it gets host
  # scratch space instead of a tmpfs, and the real state dir read-only.
  args+=(--name lgtm-mono-dryrun
         --mount "type=bind,src=$scratch,dst=/tmp"
         --mount "type=bind,src=$STATE_DIR,dst=/home/dev/.local/state/lgtm,readonly")
else
  args+=(--name lgtm-mono
         --tmpfs /tmp:rw,exec,nosuid,size=2g
         --mount "type=bind,src=$STATE_DIR,dst=/home/dev/.local/state/lgtm")
fi

echo "lgtm-mono run: image=$image repos=${repos[*]:-<none>} goose=$goose_out dry_run=$dry_run" >&2
# A stop that landed while this start was in flight (nix-store, the mint take seconds).
[[ -e "$SERVICE_DIR/kill-switch.json" ]] && { echo "lgtm-mono run: the kill switch went on while starting; not starting" >&2; exit 0; }
# Not exec: a container the kill switch killed (exit 137) must end the unit cleanly, without a
# retry or the failure page, whose advice is wrong mid-incident.
# The service runs fresh dispatches after each cycle, under their own timeout, so its default
# cycle timeout (19 min) bounds only discovery and upkeep. LGTM_MONO_CYCLE_TIMEOUT_MIN overrides
# it; later service args (from the unit) override both.
service_args=()
[[ -n "${LGTM_MONO_CYCLE_TIMEOUT_MIN:-}" ]] && service_args=(--cycle-timeout-min "$LGTM_MONO_CYCLE_TIMEOUT_MIN")
rc=0
docker "${args[@]}" "$image" "${service_args[@]}" "$@" || rc=$?
if (( rc != 0 )) && [[ -e "$SERVICE_DIR/kill-switch.json" ]]; then
  echo "lgtm-mono run: container exited $rc under the kill switch" >&2
  exit 0
fi
exit "$rc"
