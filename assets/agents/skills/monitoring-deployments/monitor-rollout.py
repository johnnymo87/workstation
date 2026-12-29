#!/usr/bin/env python3
"""
Rollout monitoring primitive for the monitoring-deployments skill.

Companion to the shepherding-pull-requests skill, one lifecycle phase later:
while lgtm-shepherd watches an open PR through merge, this script watches a
*merged* commit roll out to one or more Kubernetes environments until the
new image is live and healthy. "Merged" is not "deployed" -- a change can
merge green and still fail to reach prod (image build fails, the GitOps
trigger never fires, the new pods crashloop). This script checks the rollout
state after merge.

Each invocation is ONE PASS: it polls for up to --budget-seconds (default
60), then returns. Do not wrap it in a loop. lgtm-shepherd's rollout sweep
already runs this script every few minutes for the repos in its rollout
config and wakes the PR's author on an outcome; the skill says when an
agent may wait instead, and caps it (SKILL.md, "Exit 3: who is watching?").
The 60s cap is deliberate: Anthropic prompt-cache TTL is 5 min, so a single
bash call that blocks the model longer than that expires warm cache and
costs full prompt input on the next turn. Do NOT raise the budget to "just
wait it out".

This script is intentionally topology-agnostic: it takes every cluster
context, namespace, and deployment as arguments and hardcodes nothing about
any particular environment. The real values live in the skill's Confluence
INTERNAL.md companion (see SKILL.md), not in this file or this repo.

Exit codes:
  0  All targets rolled out and healthy -- every target deployment's spec
     image is on the merged commit's tag AND all its pods are Running+Ready
     on that tag (no old-revision pods lingering).
  1  Action needed. A new-revision pod is wedged (CrashLoopBackOff, an
     image-pull error, or a restart spike) -- the rollout will not finish on
     its own. Stdout names the pod and reason; investigate (kubectl logs /
     describe) and fix forward or roll back.
  2  Unrecoverable error (gh/kubectl query failed, unknown context, missing
     deployment, bad args, malformed JSON). Surface to the user; do not
     silently retry.
  3  Still rolling -- PR not merged yet, deployment spec not yet bumped to the
     new tag, or pods mid-update. Not a cue to run again: see SKILL.md,
     "Exit 3: who is watching?".
  4  Rolled out AS AN ANCESTOR of a later commit, and healthy. The deployed
     tag is not your commit's tag, but the commit it names provably CONTAINS
     your commit, so your change IS live. This is the merge-queue batching
     case: the queue landed your commit and one or more others in a single
     batch, and the deploy pipeline ran only on the batch head. Terminal and
     successful -- treat like 0, but the distinct code exists so "deployed"
     and "deployed under someone else's tag" are never conflated. It also
     covers a target caught mid-rollout from one such head to a later one:
     every pod on the older head is Running+Ready, so your change is serving;
     the message says the later head's rollout was not judged.

Merge-queue batching (why exit 4 exists):
  On a repo with GitHub's merge queue enabled, the queue batches several PRs
  into one push to the trunk. Your PR merges as commit A; another merges on
  top as commit B minutes later; the deploy pipeline attaches to the BATCH
  HEAD (B) only. Commit A ends up with a full set of CI check-runs and zero
  deploy checks, permanently. Without the detection below, this script would
  print "deploy spec not yet bumped" forever against A while the rollout had
  in fact already succeeded.

  The detection is deliberately conservative and CANNOT produce a false pass:
  we take the tag actually deployed, resolve it to a real commit via the
  GitHub API, and then require `compare/<yours>...<deployed>` to report
  "ahead" or "identical" -- i.e. the deployed commit genuinely contains your
  commit. A newer-looking tag is never assumed to contain you. Anything we
  cannot resolve or cannot prove containment for stays "still rolling"
  (exit 3), which is the safe direction to be wrong in.

Usage (one pass; the exit code decides what happens next, per SKILL.md):
    python monitor-rollout.py --merge-sha <sha> --repo <owner>/<repo> \
      --target UAT:my-uat-ctx:uat-ns:my-service \
      --target PROD:my-prod-ctx:prod-ns:my-service
"""
import argparse
import hashlib
import json
import os
import re
import subprocess
import sys
import tempfile
import time

# --- Constants (justified, not voodoo) -------------------------------------
# Total wall-clock budget per invocation. Capped at the Anthropic prompt-cache
# TTL (5 min) -- a single bash call that blocks the model longer than that
# expires warm cache and costs full prompt input on the next turn. 60s gives
# enough headroom to catch a fast state change without holding the model
# captive.
DEFAULT_BUDGET_SEC = 60

# Time between polls within a single invocation. 15s yields ~4 samples per 60s
# budget (catches a fast pod flip) without hammering the cluster API.
DEFAULT_INTERVAL_SEC = 15

# Pod label selector template. Defaults to the common "app=<deployment>"
# convention; override with --pod-selector when a deployment labels its pods
# differently (e.g. "app.kubernetes.io/name={deployment}").
DEFAULT_SELECTOR = "app={deployment}"

# Container-status waiting reasons that mean a pod is wedged and the rollout
# will not self-heal. These are surfaced as "action needed" (exit 1) rather
# than "still rolling" (exit 3) so the agent stops idle-polling a dead rollout.
WEDGED_WAITING_REASONS = {
    "CrashLoopBackOff",
    "ImagePullBackOff",
    "ErrImagePull",
    "CreateContainerError",
    "CreateContainerConfigError",
    "InvalidImageName",
}

# Restart count on a NEW-revision pod above which we treat the rollout as
# wedged rather than progressing -- but ONLY while the pod is still unready.
# A crash that backoff hasn't yet labeled CrashLoopBackOff leaves the pod
# unready with the count climbing; a pod that is Ready NOW has finished
# whatever it was doing, and restartCount is cumulative and never decreases,
# so without the readiness gate that history is reported as a live wedge
# forever.
#
# MEASURED, monorepo#4613 (2026-09-16): eleven JVM services rolled at once
# in one UAT namespace, starved each other past the startup-probe budget
# (`failed startup probe, will be restarted` -> SIGKILL, exitCode 137, not
# OOMKilled), then came up clean. PROD ran the identical tag with restarts=0.
# The script printed `<-- WEDGED (4 restarts...)` and `rolled out & healthy`
# on adjacent lines about the same pod, and exited 1 for a rollout that had
# entirely succeeded.
RESTART_SPIKE_THRESHOLD = 3

# Length of the short SHA we match image tags against. GitHub/most CI tag
# images with the 7-char abbreviated commit SHA, often with a build-attempt
# suffix (e.g. "<sha>_0"). We prefix-match to tolerate that suffix.
SHORT_SHA_LEN = 7

# A deployed tag only *might* be a commit SHA. We take its leading hex run
# (so "<sha>_0" and "<sha>-rc1" both yield "<sha>") and require at least
# SHORT_SHA_LEN chars before asking GitHub to resolve it. Anything shorter is
# far too ambiguous to be worth a lookup, and a non-hex tag (a semver release,
# a channel name) is not a commit at all.
HEX_PREFIX_RE = re.compile(r"^[0-9a-f]+")

# `gh api .../compare/<base>...<head>` statuses that prove <head> contains
# <base>. "ahead" is the merge-queue batch-head case; "identical" means the
# same commit. "behind" and "diverged" prove the OPPOSITE and must never be
# accepted -- that is the false-pass this whole mechanism has to avoid.
CONTAINING_COMPARE_STATUSES = {"ahead", "identical"}

# Every status GitHub's compare endpoint returns. Only these are cached: an
# empty or unexpected answer is not a fact worth remembering.
DEFINITE_COMPARE_STATUSES = {"ahead", "identical", "behind", "diverged"}

FULL_SHA_RE = re.compile(r"^[0-9a-f]{40}$")

# Persistent cache for the two GitHub lookups above, keyed by full SHAs only
# (see resolve_commit / compare_status). lgtm-shepherd's rollout sweep runs
# this script ~135 times a sweep every 4-6 minutes; a per-process memo left it
# re-asking the same immutable questions ~480 times a sweep, which emptied the
# owner's 5000/hour GitHub REST quota in ~47 minutes (cloudbox, 2026-12-01).
CACHE_DIR_ENV = "MONITOR_ROLLOUT_CACHE_DIR"
CACHE_KINDS = ("commit", "compare")
# Entries are immutable facts; the age limit only bounds disk use. A pruned
# entry costs one API call to relearn.
CACHE_MAX_AGE_DAYS = 30

# When set to "stdin", read a pre-fetched Deployment + Pods snapshot JSON
# object from stdin instead of invoking kubectl (keyed by
# ENV:CONTEXT:NAMESPACE:DEPLOYMENT). Lets a sweep that checks many merges
# across shared namespaces read each namespace once and keep this script as
# the single judge.
SNAPSHOT_ENV = "MONITOR_ROLLOUT_SNAPSHOT"

# Exit codes -- documented so callers (and SKILL.md) can branch on them.
EXIT_ALL_MET = 0
EXIT_ACTION_NEEDED = 1
EXIT_ERROR = 2
EXIT_STILL_WAITING = 3
EXIT_DEPLOYED_AS_ANCESTOR = 4


class RolloutError(Exception):
    """A target could not be queried (missing deployment, unknown context,
    kubectl failure). Unrecoverable for this run -> EXIT_ERROR."""


# --- Subprocess helper -----------------------------------------------------

def run_cmd(cmd):
    """Run a command (arg list, never shell=True) and return stdout. Raises
    CalledProcessError on non-zero exit -- and also when the binary is missing
    (FileNotFoundError -> CalledProcessError(127, ...)) so callers' existing
    CalledProcessError handling covers a missing gh/kubectl too."""
    try:
        res = subprocess.run(cmd, capture_output=True, text=True)
    except FileNotFoundError as e:
        raise subprocess.CalledProcessError(
            127, cmd, output="", stderr=f"command not found: {cmd[0]} ({e})"
        )
    if res.returncode != 0:
        raise subprocess.CalledProcessError(
            res.returncode, cmd, output=res.stdout, stderr=res.stderr
        )
    return res.stdout.strip()


# --- Parsing helpers -------------------------------------------------------

def parse_target(spec):
    """Parse ENV:CONTEXT:NAMESPACE:DEPLOYMENT into a dict. k8s context names,
    namespaces, and resource names never contain ':', so a plain split is
    unambiguous."""
    parts = spec.split(":")
    if len(parts) != 4 or not all(p.strip() for p in parts):
        raise ValueError(
            f"--target must be ENV:CONTEXT:NAMESPACE:DEPLOYMENT (4 non-empty "
            f"colon-separated fields); got {spec!r}"
        )
    env, context, namespace, deployment = (p.strip() for p in parts)
    return {
        "env": env,
        "context": context,
        "namespace": namespace,
        "deployment": deployment,
    }


def image_tag(image):
    """Extract the tag from a container image reference. Handles a registry
    host:port prefix (host:port/path:tag) by isolating the final path segment
    before splitting on ':', and digest pins (name@sha256:...) by returning
    None -- a digest has no SHA-based tag to prefix-match.

    Examples:
      registry.example.com/team/svc:abc1234_0 -> "abc1234_0"
      localhost:5000/svc:abc1234              -> "abc1234"
      registry/svc@sha256:deadbeef            -> None
    """
    if not image:
        return None
    last = image.rsplit("/", 1)[-1]  # drop registry host[:port]/path/...
    if "@" in last:                  # digest pin
        last = last.split("@", 1)[0]
    if ":" not in last:
        return None
    return last.split(":", 1)[1]


# --- gh (PR merge) ---------------------------------------------------------

def get_merge_state(pr, repo):
    """Return (state, merge_sha) for a PR via `gh pr view`. merge_sha is None
    until the PR is MERGED. Exits EXIT_ERROR on query failure -- a broken gh
    call must not be mistaken for 'not merged yet'."""
    cmd = ["gh", "pr", "view", str(pr), "--json", "state,mergeCommit"]
    if repo:
        cmd += ["--repo", repo]
    try:
        out = run_cmd(cmd)
    except subprocess.CalledProcessError as e:
        print(f"gh pr view failed: {(e.stderr or '').strip()}", file=sys.stderr)
        sys.exit(EXIT_ERROR)
    try:
        data = json.loads(out)
    except json.JSONDecodeError as e:
        print(f"Could not parse `gh pr view` output: {e}", file=sys.stderr)
        sys.exit(EXIT_ERROR)
    commit = data.get("mergeCommit") or {}
    return data.get("state"), commit.get("oid")


# --- gh (merge-queue batch-head containment) -------------------------------

def resolve_repo(repo_arg):
    """Return "owner/repo" for the API calls below. Uses --repo when given,
    else asks gh to infer it from the cwd. Returns None (rather than exiting)
    when neither works: containment detection is an ENHANCEMENT, and losing it
    must degrade to plain "still rolling", never to a hard failure."""
    if repo_arg:
        return repo_arg
    try:
        out = run_cmd(["gh", "repo", "view", "--json", "nameWithOwner"])
        return json.loads(out).get("nameWithOwner")
    except (subprocess.CalledProcessError, json.JSONDecodeError):
        return None


def tag_sha_candidate(tag):
    """Leading hex run of a tag, if it is long enough to be a commit SHA.
    "abc1234f_0" -> "abc1234f"; "v1.2.3" -> None; "12345" -> None (too short)."""
    if not tag:
        return None
    m = HEX_PREFIX_RE.match(tag.lower())
    if not m or len(m.group(0)) < SHORT_SHA_LEN:
        return None
    return m.group(0)


def _cache_root():
    """Directory for the persistent lookup cache, or None when disabled.

    MONITOR_ROLLOUT_CACHE_DIR overrides; set it to "" to turn the cache off.
    Default: $XDG_CACHE_HOME/monitor-rollout, else ~/.cache/monitor-rollout."""
    if CACHE_DIR_ENV in os.environ:
        return os.environ[CACHE_DIR_ENV] or None
    base = os.environ.get("XDG_CACHE_HOME") or os.path.join(
        os.path.expanduser("~"), ".cache")
    return os.path.join(base, "monitor-rollout")


def _cache_path(kind, *parts):
    root = _cache_root()
    if root is None:
        return None
    key = hashlib.sha256("\0".join(parts).encode()).hexdigest()
    return os.path.join(root, kind, key)


def _cache_get(kind, *parts):
    path = _cache_path(kind, *parts)
    if path is None:
        return None
    try:
        with open(path, encoding="utf-8") as f:
            return f.read().strip() or None
    except OSError:
        return None


def _cache_put(kind, value, *parts):
    """Best effort: an unwritable cache only costs the API call next time."""
    path = _cache_path(kind, *parts)
    if path is None:
        return
    try:
        os.makedirs(os.path.dirname(path), exist_ok=True)
        fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), prefix=".tmp-")
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as f:
                f.write(value)
            os.replace(tmp, path)
        except OSError:
            try:
                os.unlink(tmp)
            except OSError:
                pass
            raise
    except OSError:
        pass


def prune_cache(max_age_days=None):
    """Delete cache entries older than max_age_days (default
    CACHE_MAX_AGE_DAYS). Best effort; never raises."""
    root = _cache_root()
    if root is None:
        return
    limit = time.time() - (max_age_days or CACHE_MAX_AGE_DAYS) * 86400
    for kind in CACHE_KINDS:
        try:
            entries = list(os.scandir(os.path.join(root, kind)))
        except OSError:
            continue
        for e in entries:
            try:
                if e.is_file() and e.stat().st_mtime < limit:
                    os.unlink(e.path)
            except OSError:
                pass


def resolve_commit(repo, rev):
    """Full SHA for a rev (short SHA) in repo, or None if GitHub cannot
    resolve it -- unknown, ambiguous prefix, or simply not a commit. None
    means "we learned nothing", which keeps the caller in the safe branch.

    Only a FULL 40-hex rev is answered from (and stored in) the persistent
    cache: a full SHA names one immutable commit, while a short prefix can be
    shared by a later commit. Failures are never stored."""
    full = FULL_SHA_RE.match(rev.lower()) is not None
    if full:
        hit = _cache_get("commit", repo, rev.lower())
        if hit is not None:
            return hit
    try:
        out = run_cmd(["gh", "api", f"repos/{repo}/commits/{rev}", "--jq", ".sha"])
    except subprocess.CalledProcessError:
        return None
    out = out.strip()
    if full and out.lower() == rev.lower():
        _cache_put("commit", out, repo, rev.lower())
    return out or None


def compare_status(repo, base, head):
    """`gh api repos/<repo>/compare/<base>...<head> --jq .status`, or None on
    failure. "ahead" means head is ahead of base, i.e. head CONTAINS base.

    Between two FULL SHAs the answer is a fact about two immutable commits'
    ancestry, so a definite status is cached on disk across invocations.
    lgtm-shepherd calls this script ~135 times per sweep; without the
    persistent cache those repeated lookups spent the owner's entire GitHub
    REST quota every hour (measured 2026-12-01)."""
    cacheable = (FULL_SHA_RE.match(base.lower()) is not None
                 and FULL_SHA_RE.match(head.lower()) is not None)
    if cacheable:
        hit = _cache_get("compare", repo, base.lower(), head.lower())
        if hit in DEFINITE_COMPARE_STATUSES:
            return hit
    try:
        out = run_cmd([
            "gh", "api", f"repos/{repo}/compare/{base}...{head}", "--jq", ".status",
        ])
    except subprocess.CalledProcessError:
        return None
    out = out.strip()
    if cacheable and out in DEFINITE_COMPARE_STATUSES:
        _cache_put("compare", out, repo, base.lower(), head.lower())
    return out or None


def classify_deployed_tag(repo, merge_sha, deployed_tag, cache):
    """Decide whether a deployed tag that does NOT match our commit is
    nonetheless a commit that CONTAINS our commit (the merge-queue batch-head
    case). Returns a dict:

      {"kind": "contained",  "sha": <full sha>, "status": <compare status>}
      {"kind": "unrelated",  "sha": <full sha>, "status": <compare status>}
      {"kind": "unknown",    "reason": <why we could not tell>}

    Only "contained" may be treated as a successful rollout, and only because
    containment was PROVEN by the compare endpoint -- never inferred from a
    tag looking newer. Results are memoised per deployed tag so a polling loop
    costs at most two API calls per distinct tag it sees."""
    if deployed_tag in cache:
        return cache[deployed_tag]

    result = None
    if not repo:
        result = {"kind": "unknown",
                  "reason": "could not determine owner/repo (pass --repo)"}
    else:
        candidate = tag_sha_candidate(deployed_tag)
        if candidate is None:
            result = {"kind": "unknown",
                      "reason": f"deployed tag {deployed_tag!r} is not a commit SHA"}
        else:
            deployed_sha = resolve_commit(repo, candidate)
            if deployed_sha is None:
                result = {"kind": "unknown",
                          "reason": f"{candidate} does not resolve to a commit "
                                    f"in {repo}"}
            else:
                status = compare_status(repo, merge_sha, deployed_sha)
                if status is None:
                    result = {"kind": "unknown",
                              "reason": f"could not compare {merge_sha[:SHORT_SHA_LEN]}"
                                        f"...{deployed_sha[:SHORT_SHA_LEN]}"}
                elif status in CONTAINING_COMPARE_STATUSES:
                    result = {"kind": "contained", "sha": deployed_sha,
                              "status": status}
                else:
                    result = {"kind": "unrelated", "sha": deployed_sha,
                              "status": status}

    cache[deployed_tag] = result
    return result


# --- kubectl (rollout) -----------------------------------------------------

def target_key(target):
    """Canonical ENV:CONTEXT:NAMESPACE:DEPLOYMENT key for snapshot lookups."""
    return (
        f"{target['env']}:{target['context']}:"
        f"{target['namespace']}:{target['deployment']}"
    )


def load_snapshot():
    """Load a pre-fetched cluster snapshot when MONITOR_ROLLOUT_SNAPSHOT is set.

    Returns None when the env var is unset or empty. Raises RolloutError on an
    unsupported mode or malformed JSON (never quoting raw input, which may
    contain pod environment variables)."""
    mode = os.environ.get(SNAPSHOT_ENV, "").strip()
    if not mode:
        return None
    if mode != "stdin":
        raise RolloutError(
            f"unsupported {SNAPSHOT_ENV}={mode!r} (expected 'stdin')"
        )
    if sys.stdin is None:
        raise RolloutError("snapshot stdin is closed")
    try:
        raw = sys.stdin.read()
    except (OSError, UnicodeError):
        raise RolloutError("could not read snapshot JSON from stdin")
    try:
        data = json.loads(raw)
    except json.JSONDecodeError as e:
        raise RolloutError(
            f"invalid snapshot JSON on stdin ({e.msg}, line {e.lineno}, col {e.colno})"
        )
    except (RecursionError, ValueError):
        raise RolloutError("invalid snapshot JSON on stdin")
    if not isinstance(data, dict):
        raise RolloutError("snapshot JSON on stdin must be an object keyed by target")
    return data


def _snapshot_entry(snapshot, target):
    key = target_key(target)
    if key not in snapshot:
        raise RolloutError(f"snapshot missing target {key}")
    entry = snapshot[key]
    if not isinstance(entry, dict):
        raise RolloutError(f"snapshot entry for target {key} must be an object")
    return entry


def get_spec_image_tag(target, snapshot=None):
    """Tag of the deployment's first container image, per its current spec.
    This is the 'has the GitOps controller bumped the deployment yet?' signal.
    Raises RolloutError if the deployment can't be read."""
    if snapshot is not None:
        entry = _snapshot_entry(snapshot, target)
        if "deployment" not in entry:
            raise RolloutError(
                f"snapshot entry for target {target_key(target)} missing 'deployment' key"
            )
        dep = entry["deployment"]
        if dep is None:
            raise RolloutError(
                f"kubectl get deploy {target['deployment']} "
                f"(ctx {target['context']}, ns {target['namespace']}) failed: "
                f'Error from server (NotFound): deployments.apps "{target["deployment"]}" not found'
            )
        if not isinstance(dep, dict):
            raise RolloutError(
                f"snapshot deployment for {target['deployment']} "
                f"(ctx {target['context']}, ns {target['namespace']}) must be an object or null"
            )
        spec = (dep.get("spec") or {}) if isinstance(dep.get("spec"), dict) else {}
        tmpl = (spec.get("template") or {}) if isinstance(spec.get("template"), dict) else {}
        pod_spec = (tmpl.get("spec") or {}) if isinstance(tmpl.get("spec"), dict) else {}
        containers = pod_spec.get("containers") or []
        first = containers[0] if isinstance(containers, list) and containers and isinstance(containers[0], dict) else {}
        out = first.get("image") or ""
        if not out:
            raise RolloutError(
                f"deployment {target['deployment']} (ctx {target['context']}, "
                f"ns {target['namespace']}) has no container image in its spec"
            )
        return image_tag(out)

    cmd = [
        "kubectl", "--context", target["context"], "-n", target["namespace"],
        "get", "deploy", target["deployment"],
        "-o", "jsonpath={.spec.template.spec.containers[0].image}",
    ]
    try:
        out = run_cmd(cmd)
    except subprocess.CalledProcessError as e:
        raise RolloutError(
            f"kubectl get deploy {target['deployment']} "
            f"(ctx {target['context']}, ns {target['namespace']}) failed: "
            f"{(e.stderr or '').strip()}"
        )
    if not out:
        raise RolloutError(
            f"deployment {target['deployment']} (ctx {target['context']}, "
            f"ns {target['namespace']}) has no container image in its spec"
        )
    return image_tag(out)


def parse_pods(items):
    """Parse raw k8s Pod objects into the normalized pod dicts used by
    evaluate_rollout. Shared by live kubectl reads and snapshot mode so the two
    paths cannot drift. Raises RolloutError on malformed pod objects so input
    faults exit 2 (tooling error) rather than crashing with exit 1 (wedged)."""
    if not isinstance(items, list):
        raise RolloutError("pod list must be a JSON array")
    pods = []
    for item in items:
        if not isinstance(item, dict):
            raise RolloutError("pod entry must be a JSON object")
        metadata = item.get("metadata")
        if metadata is not None and not isinstance(metadata, dict):
            raise RolloutError("pod metadata must be a JSON object")
        status = item.get("status")
        if status is not None and not isinstance(status, dict):
            raise RolloutError("pod status must be a JSON object")
        status = status or {}
        spec = item.get("spec")
        if spec is not None and not isinstance(spec, dict):
            raise RolloutError("pod spec must be a JSON object")
        spec = spec or {}
        cstatuses = status.get("containerStatuses")
        if cstatuses is not None and not isinstance(cstatuses, list):
            raise RolloutError("pod containerStatuses must be a JSON array")
        cstatuses = cstatuses or []
        if any(not isinstance(c, dict) for c in cstatuses):
            raise RolloutError("pod containerStatus must be a JSON object")
        containers = spec.get("containers")
        if containers is not None and not isinstance(containers, list):
            raise RolloutError("pod spec.containers must be a JSON array")
        containers = containers or []
        if containers and not isinstance(containers[0], dict):
            raise RolloutError("pod container spec must be a JSON object")
        conditions = status.get("conditions")
        if conditions is not None and (
            not isinstance(conditions, list)
            or any(not isinstance(c, dict) for c in conditions)
        ):
            raise RolloutError("pod status.conditions must be an array of JSON objects")

        # The pod's own spec container -- the revision it was CREATED for.
        spec_container = containers[0] if containers else {}
        spec_image = spec_container.get("image", "")
        if spec_image is not None and not isinstance(spec_image, str):
            raise RolloutError("pod container image must be a string")
        tag = image_tag(spec_image or "")

        # Its status, matched by name. A pod that has a spec container but no
        # matching status yet (still being created, image still pulling) is on
        # the new revision and not ready -- which is "still rolling", the
        # correct answer. When the spec names no container at all we fall back
        # to cstatuses[0] so the pod still reports SOMETHING; note that such a
        # pod can never be judged on-target (no spec tag), so the fallback is
        # diagnostic output only and cannot raise a wedge.
        name = spec_container.get("name")
        cstatus = next((c for c in cstatuses if c.get("name") == name), None)
        if cstatus is None and name is None and cstatuses:
            cstatus = cstatuses[0]
        cstatus = cstatus or {}

        state = cstatus.get("state")
        if state is not None and not isinstance(state, dict):
            raise RolloutError("pod containerStatus.state must be a JSON object")
        waiting = (state or {}).get("waiting")
        if waiting is not None and not isinstance(waiting, dict):
            raise RolloutError("pod containerStatus.state.waiting must be a JSON object")
        # POD-level readiness, computed once and shared: the restart-spike arm
        # of wedge_reason asks "has this pod recovered", which is a fact about
        # the pod a Service routes on, not about any one container.
        ready = pod_ready(status, cstatus)
        try:
            wedge = wedge_reason(cstatuses, ready)
        except (AttributeError, TypeError):
            raise RolloutError("pod containerStatus has malformed fields")
        status_image = cstatus.get("image", "")
        if status_image is not None and not isinstance(status_image, str):
            raise RolloutError("pod containerStatus.image must be a string")
        pods.append({
            "name": (metadata or {}).get("name", "<unknown>"),
            "phase": status.get("phase"),
            "ready": ready,
            "restarts": cstatus.get("restartCount", 0),
            "tag": tag,
            "status_tag": image_tag(status_image or ""),
            "image_id": cstatus.get("imageID") or None,
            "waiting_reason": waiting.get("reason") if waiting else None,
            "wedge_reason": wedge,
        })
    return pods


def get_pods(target, selector, snapshot=None):
    """Return a list of pod dicts {name, phase, ready, restarts, tag,
    status_tag, image_id, waiting_reason} for the deployment's pods. Raises
    RolloutError on query failure. Uses the first container per pod (matches
    the single-container app-deployment assumption).

    `tag` -- the field the revision judgement uses -- comes from the pod's own
    SPEC, not from its container status. See the on_target docstring: the
    status image is a fact about the kubelet's image cache, not about the pod.
    `status_tag` and `image_id` are kept for the human reading the output, so
    a disagreement is visible rather than merely resolved.

    The container's STATUS is located by NAME, not by position.
    `status.containerStatuses` is not ordered like `spec.containers` (the
    kubelet sorts it), so taking [0] from each can pair the app container's
    image with a sidecar's readiness and restart count."""
    if snapshot is not None:
        entry = _snapshot_entry(snapshot, target)
        items = entry.get("pods")
        if not isinstance(items, list):
            raise RolloutError(
                f"snapshot pods for {target['deployment']} "
                f"(ctx {target['context']}, ns {target['namespace']}) must be a list"
            )
        return parse_pods(items)

    cmd = [
        "kubectl", "--context", target["context"], "-n", target["namespace"],
        "get", "pods", "-l", selector, "-o", "json",
    ]
    try:
        out = run_cmd(cmd)
    except subprocess.CalledProcessError as e:
        raise RolloutError(
            f"kubectl get pods -l {selector} (ctx {target['context']}, "
            f"ns {target['namespace']}) failed: {(e.stderr or '').strip()}"
        )
    try:
        data = json.loads(out) if out else {"items": []}
    except json.JSONDecodeError as e:
        raise RolloutError(f"could not parse `kubectl get pods` JSON: {e}")

    return parse_pods(data.get("items", []))


def pod_ready(status, cstatus):
    """Is the POD ready -- the fact a Service routes on?

    Not "is the app container ready". A pod with a failing sidecar (istio,
    a log shipper) has a ready app container and is out of the Service's
    endpoints; reporting that rollout as healthy would be an all-clear over a
    pod receiving no traffic.

    Falls back to the judged container's own readiness when the pod carries no
    Ready condition, so a truncated or projected pod object still yields an
    answer instead of a silent False."""
    for cond in status.get("conditions") or []:
        if cond.get("type") == "Ready":
            return cond.get("status") == "True"
    return bool(cstatus.get("ready", False))


def wedge_reason(cstatuses, pod_is_ready):
    """Why this pod will not become ready on its own, or None.

    Scans EVERY container, not just the one whose image identifies the
    revision. A crashlooping sidecar keeps the pod unready forever, and
    reporting that as "pods updating" is the failure this script exists to
    delete: the caller idles until its horizon and then reports a timeout
    instead of the reason. The container is named, because "CrashLoopBackOff"
    without it sends the reader to the wrong logs.

    `pod_is_ready` gates the RESTART-SPIKE arm only. The waiting-reason arm
    stays unconditional: those states (CrashLoopBackOff, ImagePullBackOff,
    ...) are why a pod cannot become ready, so a pod in one of them is not
    ready by construction, and consulting readiness there would only add a way
    to get it wrong. The restart arm is different in kind -- it infers a live
    crash from a CUMULATIVE counter, which is only sound while the pod has not
    yet recovered."""
    for c in cstatuses:
        reason = ((c.get("state", {}) or {}).get("waiting") or {}).get("reason")
        if reason in WEDGED_WAITING_REASONS:
            return f"{reason} in container {c.get('name', '<unnamed>')}"
    if pod_is_ready:
        return None
    for c in cstatuses:
        restarts = c.get("restartCount", 0)
        if restarts >= RESTART_SPIKE_THRESHOLD:
            return f"{restarts} restarts in container {c.get('name', '<unnamed>')}"
    return None


# --- Evaluation ------------------------------------------------------------

def on_target(pod, short_sha):
    """Is this pod on the target revision?

    Judged by the pod's OWN SPEC image tag (`pod["tag"]`), NEVER by the tag in
    its container status.

    `status.containerStatuses[].image` is not a fact about the pod: it is the
    name the KUBELET has cached for the image's DIGEST, which is whichever tag
    it first pulled that digest under. With reproducible builds (bazel), a
    merge that does not touch a given service produces a byte-identical image,
    so consecutive commits share one digest -- and a pod created for commit C
    reports the tag of commit A, forever.

    Measured on the monorepo 2026-09-12: all three example-service
    pods of ReplicaSet 846f965849 had spec image `:c092993` and imageID
    `sha256:d68597cae56b...`; one reported status image `:adf1a60`. The
    watcher read that as "pods updating" for 30 hours, then reported a merge
    that HAD deployed as "still on the old tag".

    The pod spec is set by the ReplicaSet from the Deployment's template and
    never mutates, so it IS ReplicaSet membership for the purpose of "which
    image was this pod asked to run" -- the same answer a pod-template-hash
    lookup gives, without a third kubectl call per target. The digest stays in
    the output (`image_id`) as the evidence, not as the judge: resolving the
    spec TAG to a digest would need a registry credential this script does not
    have and must not require."""
    return bool(pod["tag"]) and pod["tag"].lower().startswith(short_sha)


def evaluate_rollout(targets, short_sha, selector_tmpl,
                     merge_sha=None, repo=None, containment_cache=None,
                     snapshot=None):
    """One rollout-status pass over all targets. Returns (exit_code, message)
    where exit_code is None to mean 'still rolling, keep polling'.

    When a target's deployed tag is not ours, we ask whether it names a commit
    that CONTAINS ours (merge-queue batch head) before concluding anything --
    see classify_deployed_tag. Only proven containment counts; everything else
    keeps the target in the 'still rolling' bucket."""
    if containment_cache is None:
        containment_cache = {}
    all_done = True
    wedged = []
    waiting = []
    batched = []

    for t in targets:
        label, dep = t["env"], t["deployment"]
        try:
            spec_tag = get_spec_image_tag(t, snapshot=snapshot)
            selector = selector_tmpl.format(deployment=dep)
            pods = get_pods(t, selector, snapshot=snapshot)
        except RolloutError as e:
            return EXIT_ERROR, str(e)

        # The SHA prefix this target's pods are judged against. Normally ours;
        # it becomes the batch head's only after containment is proven.
        effective_sha = short_sha
        spec_ok = bool(spec_tag) and spec_tag.lower().startswith(short_sha)
        is_batched = False

        if not spec_ok and spec_tag and merge_sha:
            cls = classify_deployed_tag(repo, merge_sha, spec_tag,
                                        containment_cache)
            if cls["kind"] == "contained":
                effective_sha = cls["sha"][:SHORT_SHA_LEN]
                spec_ok = True
                is_batched = True
                batched.append(
                    f"[{label}] {dep}: deployed as {cls['sha'][:SHORT_SHA_LEN]}, "
                    f"which contains {short_sha} (compare status "
                    f"{cls['status']})"
                )
                print(f"  [{label}] {dep}: deployed tag {spec_tag} resolves to "
                      f"{cls['sha'][:SHORT_SHA_LEN]}, which CONTAINS our commit "
                      f"{short_sha} -- merge-queue batch head; judging pods "
                      f"against {effective_sha}")
            elif cls["kind"] == "unrelated":
                print(f"  [{label}] {dep}: deployed tag {spec_tag} resolves to "
                      f"{cls['sha'][:SHORT_SHA_LEN]}, which does NOT contain "
                      f"our commit (compare status {cls['status']})")
            else:
                print(f"  [{label}] {dep}: deployed tag {spec_tag} not proven "
                      f"to contain our commit ({cls['reason']})")

        print(f"  [{label}] {dep}: spec tag={spec_tag} "
              f"({'on target' if spec_ok else 'NOT on target'})")

        # Wedged detection, scoped to new-revision pods so a pre-existing
        # crashloop on the OLD revision doesn't masquerade as this rollout's
        # failure. An image-pull failure still sets the pod's image to the
        # requested (target) tag, so it is correctly counted as on-target.
        for p in pods:
            is_wedged = on_target(p, effective_sha) and p["wedge_reason"] is not None
            mark = ""
            if is_wedged:
                reason = p["wedge_reason"]
                wedged.append(f"[{label}] {p['name']}: {reason} (tag={p['tag']})")
                mark = f"   <-- WEDGED ({reason})"
            # Report the kubelet's disagreement rather than hiding it: a
            # reader who sees a pod counted as on-target while `kubectl get
            # pod -o wide` shows another tag needs to be told which field was
            # judged and why the other one lies (see on_target).
            alias = ""
            if p["status_tag"] and p["status_tag"] != p["tag"]:
                alias = (f" (kubelet reports {p['status_tag'][:SHORT_SHA_LEN]}"
                         f" for digest {(p['image_id'] or '?')[-12:]};"
                         f" cached tag, not the pod's revision)")
            print(f"      pod {p['name']}: phase={p['phase']} "
                  f"ready={p['ready']} restarts={p['restarts']} "
                  f"tag={p['tag']}{alias}{mark}")

        if not spec_ok:
            all_done = False
            waiting.append(f"[{label}] {dep}: deploy spec not yet bumped")
            continue
        if not pods:
            all_done = False
            waiting.append(f"[{label}] {dep}: no pods yet")
            continue

        if not is_batched:
            # Fully rolled out only when EVERY pod under the selector is on the
            # target tag and Running+Ready -- old-revision pods still terminating
            # keep this False, which is correct (rollout isn't done until they go).
            healthy = all(
                on_target(p, effective_sha) and p["phase"] == "Running" and p["ready"]
                for p in pods
            )
            if healthy:
                print(f"      => {label}/{dep} rolled out & healthy")
            else:
                all_done = False
                waiting.append(f"[{label}] {dep}: pods updating")
        else:
            # Batched case. Every pod must be on a commit PROVEN to contain our
            # merge: the batch head itself (effective_sha), or an intermediate
            # head that GitHub says is ahead of/identical to the merge. A tag
            # that cannot be resolved or proven keeps "pods updating".
            # Then either every pod is Running+Ready (the ordinary rolled-out
            # case, as strict as the non-batched path), or the pods on the
            # OLDER proven heads all are -- the merge is already serving from
            # them while a later head rolls over them. That later head's own
            # health is not this merge's question and is not judged here.
            def serving(p):
                return p["phase"] == "Running" and p["ready"]

            all_tags_proven = True
            older_pods = []
            for p in pods:
                if on_target(p, effective_sha):
                    continue
                p_cls = (classify_deployed_tag(repo, merge_sha, p["tag"],
                                               containment_cache)
                         if p["tag"] and merge_sha else {"kind": "unknown"})
                if p_cls["kind"] == "contained":
                    older_pods.append(p)
                else:
                    all_tags_proven = False

            all_serving = all(serving(p) for p in pods)
            older_serving = bool(older_pods) and all(serving(p) for p in older_pods)
            healthy = all_tags_proven and (all_serving or older_serving)
            if healthy:
                desc_note = ""
                if older_pods and not all_serving:
                    tag_list = ", ".join(sorted({p["tag"][:SHORT_SHA_LEN] for p in older_pods}))
                    desc_note = (f" (live on intermediate descendant {tag_list}; "
                                 f"rollout of {effective_sha} still in progress and NOT judged)")
                    batched[-1] += desc_note
                elif older_pods:
                    tag_list = ", ".join(sorted({p["tag"][:SHORT_SHA_LEN] for p in older_pods}))
                    desc_note = f" (also pods on intermediate descendant {tag_list})"
                    batched[-1] += desc_note
                print(f"      => {label}/{dep} rolled out & healthy{desc_note}")
            else:
                all_done = False
                waiting.append(f"[{label}] {dep}: pods updating")

    # Precedence: a wedged pod is actionable even if other targets are still
    # legitimately rolling -- surface it so the agent stops idle-polling.
    if wedged:
        return EXIT_ACTION_NEEDED, (
            "Wedged pod(s) -- rollout will not self-complete:\n  - "
            + "\n  - ".join(wedged)
        )
    if all_done and batched:
        # Terminal success, but NOT under our own tag: report it distinctly so
        # nobody records "deployed as <our sha>" when the registry and the
        # cluster only ever saw the batch head's tag.
        return EXIT_DEPLOYED_AS_ANCESTOR, (
            "Your commit IS deployed, as an ancestor of a later commit "
            "(merge-queue batch head). Serving on every target:\n  - "
            + "\n  - ".join(batched)
        )
    if all_done:
        return EXIT_ALL_MET, "All targets rolled out and healthy."
    return None, "; ".join(waiting) or "still rolling"


# --- Budget helpers --------------------------------------------------------

def sleep_within_budget(deadline, interval):
    """Sleep one interval if at least that much budget remains. Returns True
    if it slept, False if the budget is spent (caller should return idle)."""
    remaining = deadline - time.monotonic()
    if remaining <= interval:
        return False
    time.sleep(interval)
    return True


# --- Main ------------------------------------------------------------------

def parse_args(argv=None):
    parser = argparse.ArgumentParser(
        description=__doc__,
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    src = parser.add_argument_group("merged commit source (one required)")
    src.add_argument("--pr", type=int,
                     help="PR number; poll until MERGED, then use its merge "
                          "commit SHA.")
    src.add_argument("--merge-sha",
                     help="Merge commit SHA directly (skip PR polling).")
    parser.add_argument("--repo",
                        help="owner/repo for --pr and for merge-queue "
                             "batch-head containment checks (default: gh "
                             "auto-detects from cwd).")
    parser.add_argument(
        "--no-batch-head-detect", action="store_true",
        help="Disable merge-queue batch-head detection: never accept a "
             "deployed tag other than our own, even when the commit it names "
             "provably contains ours. Exit 4 then becomes unreachable.",
    )
    parser.add_argument(
        "--target", action="append", default=[], metavar="ENV:CTX:NS:DEPLOY",
        help="Rollout target as ENV:CONTEXT:NAMESPACE:DEPLOYMENT. Repeatable "
             "(one per env+deployment pair). Required at least once.",
    )
    parser.add_argument(
        "--pod-selector", default=DEFAULT_SELECTOR,
        help=f"Pod label selector template; '{{deployment}}' is substituted "
             f"(default: {DEFAULT_SELECTOR!r}).",
    )
    parser.add_argument(
        "--budget-seconds", type=int, default=DEFAULT_BUDGET_SEC,
        help=f"Max wall-clock budget per invocation (default: "
             f"{DEFAULT_BUDGET_SEC}). Capped by the Anthropic prompt-cache TTL; "
             f"do not raise it to wait out a rollout.",
    )
    parser.add_argument(
        "--interval", type=int, default=DEFAULT_INTERVAL_SEC,
        help=f"Seconds between polls within one invocation (default: "
             f"{DEFAULT_INTERVAL_SEC}).",
    )
    return parser.parse_args(argv)


# Last line of every exit-3 run. It used to say "Re-invoke.", and agents re-ran
# the script for as long as a deploy took (lgtm-0q1b.53). lgtm-shepherd's sweep
# judges by exit code, but shepherdCli.ts --rollout-check (eng-agent-platform
# shepherd/) forwards the stdout tail to
# eng-agent-platform's rollout lane, whose agent reads it too: so this says
# only what is true for every caller.
STILL_ROLLING_NEXT = (
    "Exit 3 is not a cue to re-run this in a loop; "
    "see monitoring-deployments, \"Exit 3: who is watching?\"."
)


def main(argv=None):
    args = parse_args(argv)

    if not args.pr and not args.merge_sha:
        print("error: one of --pr or --merge-sha is required", file=sys.stderr)
        sys.exit(EXIT_ERROR)
    if not args.target:
        print("error: at least one --target is required", file=sys.stderr)
        sys.exit(EXIT_ERROR)
    try:
        targets = [parse_target(t) for t in args.target]
    except ValueError as e:
        print(f"error: {e}", file=sys.stderr)
        sys.exit(EXIT_ERROR)

    try:
        snapshot = load_snapshot()
    except RolloutError as e:
        print(f"error: {e}", file=sys.stderr)
        sys.exit(EXIT_ERROR)

    if snapshot is not None and args.pod_selector != DEFAULT_SELECTOR:
        print(
            f"error: {SNAPSHOT_ENV} requires the default --pod-selector "
            f"({DEFAULT_SELECTOR!r}), got {args.pod_selector!r}",
            file=sys.stderr,
        )
        sys.exit(EXIT_ERROR)

    if snapshot is not None and args.pr is not None:
        print(
            f"error: {SNAPSHOT_ENV} requires --merge-sha (cannot poll --pr against a static snapshot)",
            file=sys.stderr,
        )
        sys.exit(EXIT_ERROR)

    deadline = time.monotonic() + args.budget_seconds

    # Phase 1: resolve the merged commit SHA.
    merge_sha = args.merge_sha
    if merge_sha is None:
        print(f"Polling PR #{args.pr} for merge...")
        while True:
            state, sha = get_merge_state(args.pr, args.repo)
            if state == "MERGED" and sha:
                merge_sha = sha
                print(f"PR #{args.pr} merged at {sha}")
                break
            print(f"  PR #{args.pr}: state={state}, not merged yet")
            if not sleep_within_budget(deadline, args.interval):
                print("\nBudget elapsed; PR not merged yet.")
                print(STILL_ROLLING_NEXT)
                sys.exit(EXIT_STILL_WAITING)

    if len(merge_sha) < SHORT_SHA_LEN:
        print(f"error: merge SHA {merge_sha!r} shorter than {SHORT_SHA_LEN} "
              f"chars", file=sys.stderr)
        sys.exit(EXIT_ERROR)
    merge_sha = merge_sha.lower()
    short_sha = merge_sha[:SHORT_SHA_LEN]

    # owner/repo for the containment checks. Resolved once per invocation; a
    # failure here only disables batch-head detection (the checks then report
    # "unknown"), it is never fatal.
    repo = None
    if not args.no_batch_head_detect:
        if snapshot is None:
            prune_cache()
        repo = resolve_repo(args.repo)
        if repo is None:
            print("warning: could not determine owner/repo; merge-queue "
                  "batch-head detection disabled (pass --repo to enable)",
                  file=sys.stderr)

    print(f"Target image tag prefix: {short_sha}")
    print(f"Targets ({len(targets)}):")
    for t in targets:
        print(f"  - {t['env']}: {t['deployment']} "
              f"(ctx {t['context']}, ns {t['namespace']})")
    print(f"Budget: {args.budget_seconds}s @ {args.interval}s intervals")

    # Phase 2: watch the rollout. The containment cache lives across iterations
    # of this invocation so a repeated deployed tag costs no extra API calls.
    containment_cache = {}
    iteration = 0
    while True:
        iteration += 1
        print(f"\n--- rollout check {iteration} ---")
        code, msg = evaluate_rollout(
            targets, short_sha, args.pod_selector,
            merge_sha=None if args.no_batch_head_detect else merge_sha,
            repo=repo, containment_cache=containment_cache,
            snapshot=snapshot,
        )
        if code is not None:
            print(f"\n{msg}")
            sys.exit(code)
        if snapshot is not None or not sleep_within_budget(deadline, args.interval):
            print(f"\nBudget elapsed; still rolling ({msg}).")
            print(STILL_ROLLING_NEXT)
            sys.exit(EXIT_STILL_WAITING)
        print(f"  ...sleeping {args.interval}s ({msg})")


if __name__ == "__main__":
    main()
