#!/usr/bin/env python3
"""
PR monitoring primitive for the shepherding-pull-requests skill.

By default each invocation makes ONE evaluation pass and returns; it never
sleeps. Waiting is not this script's job: lgtm-shepherd sweeps open PRs every
4-6 minutes and wakes the authoring session on ci_red, needs_reply,
conflicted and base_merged, so an agent that polls CI is paying for a watch
that already exists (and spending the GitHub API quota every session shares).

--loop polls instead, for the one case the skill allows: right after your own
push, when your next step needs the result. It is capped twice:
  - per call, at --budget-seconds (default 60, max MAX_LOOP_BUDGET_SEC), so a
    single bash call returns inside the 5-minute prompt-cache TTL;
  - per PR head, at MAX_LOOP_PER_HEAD_SEC in total across calls, recorded in
    $XDG_STATE_HOME/monitor-pr/loop-ledger.json. Once that is spent the
    script makes one pass and tells you to end the turn.
--budget-seconds N on its own implies --loop. --once is accepted and is the
default.

Exit codes:
  0  All exit conditions met -- PR is landable (CI green, all inline threads
     resolved, and -- if lgtm-bound -- latest non-bot review is APPROVED),
     or PR is already merged.
  1  Action needed by Claude. CI failed, unresolved threads, or the latest
     non-bot review is CHANGES_REQUESTED/COMMENTED on a commit older than
     HEAD (re-request needed). Stdout explains the specific action.
  2  Unrecoverable error (could not query GitHub, malformed responses,
     or PR closed without merging).
  3  Idle with CI green (e.g. lgtm-bound waiting on non-bot APPROVAL, or
     waiting on a reviewer's post-HEAD review). End the turn.
  4  Idle with CI still moving (pending/queued/in-progress checks). End the
     turn: a red CI wakes you. --loop only if your next step needs the result.

Do not wrap this script in a loop of your own; see SKILL.md.
"""
import argparse
from datetime import datetime, timezone
import json
import os
import re
import subprocess
import sys
import time
from pathlib import Path

# --- Constants (justified, not voodoo) -------------------------------------
# Wall-clock budget of one --loop call. 60s catches a fast CI flip without
# holding the model captive.
DEFAULT_BUDGET_SEC = 60

# Hard ceiling on one --loop call. A bash call that blocks the model past the
# 5-minute prompt-cache TTL expires the warm cache and the next turn pays full
# prompt input; 240s leaves a minute of headroom for the turn around it.
MAX_LOOP_BUDGET_SEC = 240

# Total --loop time allowed per PR head, across calls. The skill permits a
# loop only right after your own push when the next step needs the result;
# past ten minutes the shepherd's ci_red wake (typically 10-20 min after the
# failure, at no cost while nothing happens) is the cheaper instrument, and re-invoking --loop is the 60-second CI poll this
# script stopped doing by default. Keyed by head SHA, so a new push gets a
# fresh allowance.
MAX_LOOP_PER_HEAD_SEC = 600

# Time between polls within a single invocation. 15s is short enough that a
# 60s budget yields ~4 samples (catches fast state changes) and long enough
# that we're not hammering the GitHub API.
DEFAULT_INTERVAL_SEC = 15

# Floor on --interval. The ledger caps loop TIME, not API calls; each pass is
# four or five GitHub calls from an identity every session shares, so a
# 240s call at a 10s floor is at most ~24 passes.
MIN_INTERVAL_SEC = 10

# GitHub GraphQL caps page size at 100 for these connections. We page through
# explicitly via endCursor to avoid silently dropping threads on PRs with >100.
PAGE_SIZE = 100

# Path where lgtm-mono writes its per-cycle effective review scope (schema v1,
# mono#6379, consumer contract in eng-agent-platform-0q1b.77). Overridable via
# LGTM_MONO_EFFECTIVE_SCOPE_FILE (matching shepherd/src/reviewSource.ts).
# Absent on devbox/macOS where lgtm-mono does not run; when lgtm-mono IS
# installed on this host (~/.local/state/lgtm/mono or
# ~/.local/state/lgtm-mono-service exists, or the env override is set), a
# missing or unreadable artifact fails loud instead of silently answering
# "not bound".
LGTM_EFFECTIVE_SCOPE_PATH = (
    Path.home() / ".local" / "state" / "lgtm" / "mono" / "effective-review-scope.json"
)
LGTM_EFFECTIVE_SCOPE_LAST_GOOD_PATH = (
    Path.home() / ".local" / "state" / "lgtm" / "shepherd" / "effective-review-scope-last-good.json"
)
LGTM_MONO_SERVICE_DIR = Path.home() / ".local" / "state" / "lgtm-mono-service"

# Exit codes -- documented so callers (and SKILL.md) can branch on them.
EXIT_ALL_MET = 0
EXIT_ACTION_NEEDED = 1
EXIT_ERROR = 2
EXIT_STILL_WAITING = 3
EXIT_CI_MOVING = 4


# --- gh wrappers -----------------------------------------------------------

def run_cmd(cmd):
    """Run a command, returning stdout. On failure, prints to stderr and
    raises CalledProcessError so the caller can decide whether to fall back
    or bail."""
    res = subprocess.run(cmd, capture_output=True, text=True)
    if res.returncode != 0:
        raise subprocess.CalledProcessError(
            res.returncode, cmd, output=res.stdout, stderr=res.stderr
        )
    return res.stdout.strip()


def get_pr_info(pr_num=None):
    """Top-level PR metadata via `gh pr view`. Note: `reviews` here is a
    *summary* that does NOT include user.type. We re-fetch reviews via the
    REST API (get_reviews) when we need bot/human disambiguation.

    `reviewRequests` and `latestReviews` are fetched for one narrow purpose:
    deciding whether an lgtm pool reviewer is engaged, which is what admits an
    `onRequestAuthors` author (see pool_reviewer_engaged). `latestReviews` is
    the summary form and is NOT used for verdicts anywhere -- it carries no
    `user.type`, so it cannot tell a bot from a human.

    `author.login` is used by latest_non_bot_review to exclude self-reviews
    -- GitHub auto-creates an empty `state=COMMENTED` review wrapper every
    time the PR author posts an inline reply to a comment thread, and those
    must not be treated as reviewer verdicts."""
    cmd = ["gh", "pr", "view"]
    if pr_num:
        cmd.append(str(pr_num))
    cmd.extend([
        "--json",
        "number,url,state,reviewDecision,headRefName,baseRefName,headRefOid,author,"
        "reviewRequests,latestReviews",
    ])
    out = run_cmd(cmd)
    return json.loads(out)


def get_reviews(owner, repo, pr_num):
    """Fetch reviews via the REST API. Unlike `gh pr view --json reviews`,
    this exposes `user.type` ("Bot" vs "User"), which is the ONLY reliable
    way to distinguish bots from humans -- substring matching on login
    misclassifies humans whose name contains 'bot' (e.g. 'abbott') and
    misses bots whose login doesn't ('renovate'). See SKILL.md "Two reviews,
    two roles"."""
    cmd = [
        "gh", "api",
        f"repos/{owner}/{repo}/pulls/{pr_num}/reviews",
        "--paginate",
    ]
    out = run_cmd(cmd)
    # --paginate concatenates multiple JSON arrays. gh emits them as a single
    # array when using --paginate on list endpoints, so a plain json.loads
    # works. Defensive fallback: if it fails, try line-delimited.
    try:
        return json.loads(out)
    except json.JSONDecodeError:
        merged = []
        for line in out.splitlines():
            line = line.strip()
            if line:
                merged.extend(json.loads(line))
        return merged


def parse_repo_from_url(url):
    m = re.match(r"https://github\.com/([^/]+)/([^/]+)/pull/\d+", url)
    if not m:
        raise ValueError(f"Could not parse repo from PR URL: {url}")
    return m.group(1), m.group(2)


# --- Status checks ---------------------------------------------------------

def check_ci(pr_num):
    """Returns (status, message) where status is one of:
      "pass"    -- all checks completed and succeeded (or none configured)
      "pending" -- at least one check still running, none failed yet
      "fail"    -- at least one check failed
    """
    cmd = ["gh", "pr", "checks", str(pr_num), "--json", "name,state,bucket"]
    res = subprocess.run(cmd, capture_output=True, text=True)
    if res.returncode != 0:
        # "no checks reported" is a normal "no CI configured" state, not a
        # failure -- treat as pass.
        if "no checks reported" in res.stderr.lower():
            return "pass", "No checks configured"
        # Any other error is a genuine failure to query; surface it.
        return "fail", f"`gh pr checks` errored: {res.stderr.strip()}"

    try:
        checks = json.loads(res.stdout) if res.stdout.strip() else []
    except json.JSONDecodeError as e:
        return "fail", f"Could not parse `gh pr checks` output: {e}"

    if not checks:
        return "pass", "No checks reported"

    pending = []
    failed = []
    for check in checks:
        # `gh pr checks --json` returns state values like "SUCCESS", "FAILURE",
        # "PENDING", "SKIPPED", and bucket values like "pass", "fail", "pending",
        # "skipping", "cancel". Bucket is the post-normalized signal; prefer it.
        bucket = (check.get("bucket") or "").lower()
        state = (check.get("state") or "").upper()
        if bucket == "pending" or state in ("PENDING", "QUEUED", "IN_PROGRESS"):
            pending.append(check["name"])
        elif bucket == "fail" or state in ("FAILURE", "ERROR", "CANCELLED", "TIMED_OUT"):
            failed.append(check["name"])
        # bucket in ("pass", "skipping") and state SUCCESS/SKIPPED/NEUTRAL => OK

    if failed:
        return "fail", f"Failed: {', '.join(failed)}"
    if pending:
        return "pending", f"Pending: {', '.join(pending)}"
    return "pass", f"All {len(checks)} checks passed"


def fetch_review_threads(owner, repo, pr_num):
    """Fetch every reviewThread on the PR, paginating past PAGE_SIZE. Returns
    a list of thread dicts {id, isResolved, first_author, first_author_type,
    first_snippet}. Raises on GraphQL failure -- the skill explicitly relies
    on thread resolution state, so we MUST NOT silently report all-clear."""
    query = """
    query($owner: String!, $name: String!, $number: Int!, $after: String) {
      repository(owner: $owner, name: $name) {
        pullRequest(number: $number) {
          reviewThreads(first: %d, after: $after) {
            pageInfo { hasNextPage endCursor }
            nodes {
              id
              isResolved
              comments(first: 1) {
                nodes {
                  author { login __typename }
                  body
                }
              }
            }
          }
        }
      }
    }
    """ % PAGE_SIZE

    threads = []
    after = None
    while True:
        cmd = [
            "gh", "api", "graphql",
            "-F", f"owner={owner}",
            "-F", f"name={repo}",
            "-F", f"number={pr_num}",
            "-f", f"query={query}",
        ]
        if after is not None:
            cmd.extend(["-F", f"after={after}"])
        else:
            # GraphQL requires `null` for the cursor on first page; gh's -F
            # doesn't have a clean "null" syntax. Omitting the variable means
            # GraphQL uses its declared default ($after: String defaults to
            # null), which is what we want.
            pass

        out = run_cmd(cmd)
        data = json.loads(out)
        if "errors" in data:
            raise RuntimeError(f"GraphQL errors: {data['errors']}")

        page = data["data"]["repository"]["pullRequest"]["reviewThreads"]
        for node in page["nodes"]:
            comments = node["comments"]["nodes"]
            first = comments[0] if comments else None
            author_obj = (first or {}).get("author") or {}
            threads.append({
                "id": node["id"],
                "isResolved": node["isResolved"],
                "first_author": author_obj.get("login", "unknown"),
                # __typename is "Bot" for bot accounts, "User" for humans.
                # GitHub's Bot type covers GitHub Apps (gemini-code-assist,
                # dependabot, etc.); humans are User even if they happen to
                # have "bot" in their login.
                "first_author_type": author_obj.get("__typename", "User"),
                "first_snippet": ((first or {}).get("body") or "")[:120],
            })

        if not page["pageInfo"]["hasNextPage"]:
            break
        after = page["pageInfo"]["endCursor"]

    return threads


# Mirrors isBotAuthor / canonicalLogin in eng-agent-platform/shepherd/src/bots.ts.
_BOT_LOGIN_RE = re.compile(r"(\[bot\]$)|(^(dependabot|renovate|snyk-bot)$)", re.I)
_VALID_SWEEP_MODES = frozenset({"none", "allowlist", "allHumans", "all"})
_VALID_STATES = frozenset({"active", "paused"})
_VALID_APPROVE = frozenset({"allowed", "comment-only"})
_FAIL_CLOSED_PAUSE_CAUSES = frozenset({"team-file-invalid", "source-unavailable"})


class LgtmScopeError(Exception):
    """Raised when lgtm-mono is expected on this host, but its effective review
    scope artifact is missing, unreadable, malformed, or an unsupported schema
    version. Callers must fail loud instead of silently answering "not bound"."""


def _canonical_login(login):
    """Canonicalize GitHub App logins (`app/<slug>` -> `<slug>[bot]`),
    matching canonicalLogin in eng-agent-platform/shepherd/src/bots.ts."""
    if not login:
        return login
    if login.startswith("app/"):
        stem = re.sub(r"\[bot\]$", "", login[len("app/"):], flags=re.I)
        return f"{stem}[bot]"
    return login


def _is_bot_login(login):
    return bool(_BOT_LOGIN_RE.search(_canonical_login(login) or ""))


def _parse_iso_timestamp(value, field_name, label):
    if not isinstance(value, str) or not value:
        raise LgtmScopeError(f"{label}: missing valid ISO timestamp '{field_name}'")
    iso = value[:-1] + "+00:00" if value.endswith("Z") else value
    try:
        dt = datetime.fromisoformat(iso)
    except ValueError as e:
        raise LgtmScopeError(
            f"{label}: invalid ISO timestamp '{field_name}' ({value!r}): {e}"
        ) from e
    if dt.tzinfo is None:
        raise LgtmScopeError(
            f"{label}: timestamp '{field_name}' ({value!r}) must include timezone"
        )
    return dt.astimezone(timezone.utc)


def _validate_str_list(value, field_name, label):
    if not isinstance(value, list) or not all(isinstance(x, str) for x in value):
        raise LgtmScopeError(f"{label}: '{field_name}' must be a list of strings")
    return value


def _validate_effective_scope(doc, label):
    """Validate schema v1 of lgtm-mono's effective-review-scope.json
    (mono#6379, consumer contract eng-agent-platform-0q1b.77)."""
    if not isinstance(doc, dict):
        raise LgtmScopeError(f"{label}: top-level JSON value must be an object")
    version = doc.get("version")
    if type(version) is not int or version != 1:
        raise LgtmScopeError(
            f"{label}: unsupported effective-review-scope version {version!r} (expected 1)"
        )
    _parse_iso_timestamp(doc.get("generatedAt"), "generatedAt", label)
    stale_after_dt = _parse_iso_timestamp(doc.get("staleAfter"), "staleAfter", label)
    if not isinstance(doc.get("teamConfigSourceOk"), bool):
        raise LgtmScopeError(f"{label}: 'teamConfigSourceOk' must be a boolean")
    reviewers = _validate_str_list(doc.get("reviewers"), "reviewers", label)
    on_request_authors = _validate_str_list(
        doc.get("onRequestAuthors"), "onRequestAuthors", label
    )
    raw_repos = doc.get("repos")
    if not isinstance(raw_repos, dict):
        raise LgtmScopeError(f"{label}: 'repos' must be an object")

    repos_lower = {}
    for repo_key, policy in raw_repos.items():
        if not isinstance(repo_key, str) or not isinstance(policy, dict):
            raise LgtmScopeError(f"{label}: invalid repo entry {repo_key!r}")
        state = policy.get("state")
        if state not in _VALID_STATES:
            raise LgtmScopeError(
                f"{label}: repo {repo_key!r} has invalid state {state!r}"
            )
        approve = policy.get("approve")
        if approve not in _VALID_APPROVE:
            raise LgtmScopeError(
                f"{label}: repo {repo_key!r} has invalid approve {approve!r}"
            )
        if not isinstance(policy.get("onRequestOnly"), bool):
            raise LgtmScopeError(
                f"{label}: repo {repo_key!r} 'onRequestOnly' must be a boolean"
            )
        exclude_authors = _validate_str_list(
            policy.get("excludeAuthors"), f"repos[{repo_key}].excludeAuthors", label
        )
        sweep = policy.get("sweep")
        if not isinstance(sweep, dict):
            raise LgtmScopeError(f"{label}: repo {repo_key!r} 'sweep' must be an object")
        mode = sweep.get("mode")
        if mode not in _VALID_SWEEP_MODES:
            raise LgtmScopeError(
                f"{label}: repo {repo_key!r} has invalid sweep.mode {mode!r}"
            )
        admits = _validate_str_list(
            sweep.get("admits"), f"repos[{repo_key}].sweep.admits", label
        )
        repos_lower[repo_key.lower()] = {
            "state": state,
            "pauseCause": policy.get("pauseCause"),
            "approve": approve,
            "onRequestOnly": policy["onRequestOnly"],
            "excludeAuthors": {a.lower() for a in exclude_authors},
            "sweep_mode": mode,
            "sweep_admits": {a.lower() for a in admits},
        }

    return {
        "generated_at": doc["generatedAt"],
        "stale_after": doc["staleAfter"],
        "stale_after_dt": stale_after_dt,
        "ceiling_sha256": doc.get("ceilingSha256") if isinstance(doc.get("ceilingSha256"), str) else None,
        "team_config_source_ok": doc["teamConfigSourceOk"],
        "team_config_source_error": doc.get("teamConfigSourceError"),
        "reviewers": set(reviewers),
        "reviewers_lower": {r.lower() for r in reviewers},
        "on_request_authors_lower": {a.lower() for a in on_request_authors},
        "repos": repos_lower,
    }


def _resolve_scope_path():
    env_override = os.environ.get("LGTM_MONO_EFFECTIVE_SCOPE_FILE", "").strip()
    if env_override:
        return Path(env_override), True
    return LGTM_EFFECTIVE_SCOPE_PATH, False


def _resolve_service_dir():
    env_override = os.environ.get("LGTM_MONO_SERVICE_DIR", "").strip()
    if env_override:
        return Path(env_override)
    return LGTM_MONO_SERVICE_DIR


def _lgtm_mono_expected(scope_path, env_override):
    """Whether this host is expected to have a live lgtm-mono scope artifact.

    On devbox and macOS, neither ~/.local/state/lgtm/mono nor
    ~/.local/state/lgtm-mono-service exists (and LGTM_MONO_EFFECTIVE_SCOPE_FILE
    is unset), so absence of effective-review-scope.json means "no lgtm-mono
    on this host -> not lgtm-bound".

    On cloudbox (where lgtm-mono runs), those directories exist -- so a missing
    or broken effective-review-scope.json fails loud instead of silently
    answering "not bound".
    """
    return bool(
        env_override
        or scope_path.exists()
        or scope_path.parent.is_dir()
        or _resolve_service_dir().is_dir()
    )


def _read_scope_file(path):
    try:
        raw = path.read_text(encoding="utf-8")
    except (OSError, UnicodeDecodeError) as e:
        raise LgtmScopeError(f"could not read effective review scope at {path}: {e}") from e
    try:
        doc = json.loads(raw)
    except json.JSONDecodeError as e:
        raise LgtmScopeError(f"malformed JSON in effective review scope {path}: {e}") from e
    return _validate_effective_scope(doc, str(path))


def _read_effective_last_good_cache(path):
    """Read shepherd's EffectiveLastGoodCache wrapper
    (`{version: 1, savedAt, deployedSha12, artifact}` from reviewSource.ts)."""
    try:
        raw = path.read_text(encoding="utf-8")
    except (OSError, UnicodeDecodeError) as e:
        raise LgtmScopeError(f"could not read last-good scope cache at {path}: {e}") from e
    try:
        doc = json.loads(raw)
    except json.JSONDecodeError as e:
        raise LgtmScopeError(f"malformed JSON in last-good scope cache {path}: {e}") from e
    if not isinstance(doc, dict) or type(doc.get("version")) is not int or doc.get("version") != 1:
        raise LgtmScopeError(
            f"{path}: unsupported last-good cache version {doc.get('version') if isinstance(doc, dict) else type(doc).__name__!r}"
        )
    artifact = doc.get("artifact")
    if not isinstance(artifact, dict):
        raise LgtmScopeError(f"{path}: missing 'artifact' object in last-good cache")
    return _validate_effective_scope(artifact, f"{path}#artifact")


def _load_effective_scope(now=None):
    """Load lgtm-mono's effective-review-scope.json (v1), returning
    `(scope, warnings)`. Returns `(None, [])` only when lgtm-mono is not
    installed on this host (devbox/macOS). Raises LgtmScopeError when lgtm-mono
    is expected but the artifact is missing, unreadable, malformed, or
    unsupported."""
    scope_path, env_override = _resolve_scope_path()
    if not _lgtm_mono_expected(scope_path, env_override):
        return None, []
    if not scope_path.is_file():
        raise LgtmScopeError(
            f"lgtm-mono effective review scope missing at {scope_path}; "
            "check `lgtm-mono status` or pass --lgtm-bound yes|no"
        )

    scope = _read_scope_file(scope_path)
    warnings = []
    now_dt = now if now is not None else datetime.now(timezone.utc)
    if now_dt > scope["stale_after_dt"]:
        warnings.append(
            f"lgtm-mono effective-review-scope.json is stale "
            f"(generatedAt {scope['generated_at']}, staleAfter {scope['stale_after']}); "
            "lgtm-mono may be stopped or stuck -- using last recorded scope"
        )

    if not scope["team_config_source_ok"]:
        err_detail = scope["team_config_source_error"] or "unknown error"
        if LGTM_EFFECTIVE_SCOPE_LAST_GOOD_PATH.is_file():
            try:
                last_good = _read_effective_last_good_cache(LGTM_EFFECTIVE_SCOPE_LAST_GOOD_PATH)
                cur_sha = scope.get("ceiling_sha256")
                cached_sha = last_good.get("ceiling_sha256")
                if not last_good["team_config_source_ok"]:
                    warnings.append(
                        f"shepherd last-good cache at {LGTM_EFFECTIVE_SCOPE_LAST_GOOD_PATH} "
                        "has teamConfigSourceOk=false; ignoring cache"
                    )
                elif cur_sha and cached_sha and cur_sha.lower() != cached_sha.lower():
                    warnings.append(
                        f"shepherd last-good cache at {LGTM_EFFECTIVE_SCOPE_LAST_GOOD_PATH} "
                        f"ceilingSha256 ({cached_sha[:12]}) != current ({cur_sha[:12]}); "
                        "ignoring stale-deploy cache"
                    )
                else:
                    warnings.append(
                        f"effective-review-scope.json reports teamConfigSourceOk=false "
                        f"({err_detail}); using shepherd last-good cache at "
                        f"{LGTM_EFFECTIVE_SCOPE_LAST_GOOD_PATH}"
                    )
                    return last_good, warnings
            except LgtmScopeError as e:
                warnings.append(
                    f"shepherd last-good cache unusable ({e}); falling back to degraded artifact"
                )
        warnings.append(
            f"effective-review-scope.json reports teamConfigSourceOk=false "
            f"({err_detail}); failing closed on in-ceiling repos"
        )

    return scope, warnings


def _evaluate_scope(scope, owner, repo, author_login=None, pool_engaged=False):
    """Evaluate lgtm-boundness against a validated v1 effective-review-scope
    artifact.

    Mirrors `isLgtmBound` in eng-agent-platform/shepherd/src/shepherdFetch.ts
    for the proactive sweep path (`pool_engaged=False`), so monitor-pr.py and
    lgtm-shepherd cannot disagree. Extends it with `pool_engaged=True` for
    PRs where a review request for lgtm's daemon login (or an existing review
    from a pool member) activates the request-only lane (`onRequestAuthors`
    and `onRequestOnly` repos).
    """
    policy = scope["repos"].get(f"{owner}/{repo}".lower())
    if not policy:
        return False
    # Mirrors shepherdFetch.ts: onRequestOnly repos are skipped in proactive
    # tier-2 sweeps. Only consider them when a pool reviewer is engaged.
    if policy["onRequestOnly"] and not pool_engaged:
        return False
    if policy["state"] == "paused":
        # Order is load-bearing (matches shepherdFetch.ts): checked BEFORE
        # approve == "comment-only" and sweep.mode == "none" because lgtm-mono
        # sets both on invalid/unreadable team files.
        return policy.get("pauseCause") in _FAIL_CLOSED_PAUSE_CAUSES
    # For in-ceiling repos, lgtm-gh blocks APPROVE under comment-only even for
    # approveAnywhereAuthors (which only applies to out-of-ceiling repos).
    if policy["approve"] == "comment-only":
        return False

    canon = _canonical_login(author_login) if author_login else None
    login_lower = canon.lower() if canon else None
    if login_lower and login_lower in policy["excludeAuthors"]:
        return False

    mode = policy["sweep_mode"]
    admits = policy["sweep_admits"]

    if not policy["onRequestOnly"]:
        if mode == "all":
            return True if login_lower else (len(policy["excludeAuthors"]) == 0)
        if mode == "allowlist":
            if login_lower and login_lower in admits:
                return True
        elif mode == "allHumans":
            if login_lower and (login_lower in admits or not _is_bot_login(canon)):
                return True

    # Request-only lanes (tier 0 / tier 1): non-bot authors only (`filterOutBots`
    # runs before author admission).
    if login_lower and not _is_bot_login(canon):
        if policy["onRequestOnly"]:
            if login_lower in (scope["reviewers_lower"] | scope["on_request_authors_lower"]):
                return bool(pool_engaged)
        elif login_lower in scope["on_request_authors_lower"]:
            return bool(pool_engaged)

    return False


def detect_lgtm_bound(owner, repo, author_login=None, pool_engaged=False, now=None):
    """Whether lgtm-mono will actually dispatch an approving review for THIS PR.

    Reads lgtm-mono's per-cycle `~/.local/state/lgtm/mono/effective-review-scope.json`
    (the same source lgtm-shepherd consumes) and mirrors `isLgtmBound` in
    `eng-agent-platform/shepherd/src/shepherdFetch.ts`.

    Returns False on hosts without lgtm-mono (devbox/macOS). Raises
    LgtmScopeError on hosts where lgtm-mono is expected but the artifact is
    missing, unreadable, malformed, or an unsupported version.
    """
    scope, warnings = _load_effective_scope(now=now)
    for w in warnings:
        print(f"  WARNING: {w}", file=sys.stderr)
    if scope is None:
        return False
    return _evaluate_scope(scope, owner, repo, author_login, pool_engaged=pool_engaged)


def lgtm_reviewer_pool(owner=None, repo=None, now=None):
    """The `reviewers` pool from effective-review-scope.json, or an empty set
    on hosts without lgtm-mono."""
    scope, _ = _load_effective_scope(now=now)
    if scope is None:
        return set()
    return set(scope["reviewers"])


def resolve_daemon_login():
    """lgtm's own GitHub login, the identity its request-only lanes key on.
    Returns None on any error, and the caller degrades rather than guessing."""
    try:
        return run_cmd(["gh", "api", "user", "-q", ".login"]).strip() or None
    except (subprocess.CalledProcessError, OSError):
        return None


def pool_reviewer_engaged(pr, reviewer_pool, daemon_login=None):
    """Whether lgtm's request-only lane can fire on this PR -- the trigger that
    admits an `onRequestAuthors` login or an `onRequestOnly` repo.

    Requested side: keyed on `daemon_login` when known, EXCEPT when the PR
    author IS `daemon_login` (GitHub forbids requesting review from the PR's
    own author, so lgtm-mono's `requestCountsForFirstReview` counts a request
    to any pool member in that case). Degrades to pool-wide if `gh api user`
    failed. Reviewed side: pool-wide, always, because lgtm dispatches under a
    rotating pool identity. Team review requests (no `login`) are ignored.
    Logins are compared case-insensitively.
    """
    pool_lower = {r.lower() for r in reviewer_pool if r}
    if not pool_lower:
        return False
    requested = {
        (r or {}).get("login", "").lower()
        for r in (pr.get("reviewRequests") or [])
        if (r or {}).get("login")
    }
    reviewed = {
        ((r or {}).get("author") or {}).get("login", "").lower()
        for r in (pr.get("latestReviews") or [])
        if ((r or {}).get("author") or {}).get("login")
    }
    author_lower = ((pr.get("author") or {}).get("login") or "").lower()
    daemon_lower = daemon_login.lower() if daemon_login else None
    if daemon_lower and author_lower != daemon_lower:
        request_matches = {daemon_lower} & requested
    else:
        request_matches = pool_lower & requested
    return bool(request_matches or (pool_lower & reviewed))


def lgtm_bound_for_pr(owner, repo, pr, now=None):
    """`detect_lgtm_bound` for a PR payload from `get_pr_info`, resolving the
    on-request trigger only when it can actually change the verdict."""
    scope, warnings = _load_effective_scope(now=now)
    for w in warnings:
        print(f"  WARNING: {w}", file=sys.stderr)
    if scope is None:
        return False
    author_login = (pr.get("author") or {}).get("login")
    if _evaluate_scope(scope, owner, repo, author_login, pool_engaged=False):
        return True
    # Only pay for `gh api user` when an engaged pool reviewer could flip the
    # verdict from False to True (onRequestAuthors / onRequestOnly).
    if _evaluate_scope(scope, owner, repo, author_login, pool_engaged=True):
        daemon_login = resolve_daemon_login()
        if daemon_login is None:
            print("  note: could not resolve lgtm's login (`gh api user`); "
                  "treating a request for any pool reviewer as the trigger, "
                  "which errs toward waiting", file=sys.stderr)
        return pool_reviewer_engaged(pr, scope["reviewers"], daemon_login)
    return False


# --- Review classification -------------------------------------------------

def latest_non_bot_review(reviews, author_login=None):
    """From the REST /reviews payload, return the most recent review per
    non-bot, non-author reviewer. Bots are identified by `user.type == "Bot"`
    (the only correct test; see get_reviews docstring). Returns a dict
    {login: {state, submitted_at}} containing only third-party humans (or
    lgtm-dispatched sessions, which run under real human PATs and look
    identical to humans here -- that's intentional per SKILL.md "Two
    reviews, two roles").

    Only non-PENDING review states are considered: a reviewer hitting
    "Approve" or "Request changes" generates a non-PENDING review. PENDING
    states are drafts the reviewer hasn't submitted yet -- ignore them.

    Self-reviews (login == author_login) are skipped: GitHub auto-creates
    an empty `state=COMMENTED` review wrapper every time the PR author
    posts a threaded inline reply, and the API surfaces those as
    indistinguishable from a real review verdict. The author cannot
    meaningfully gate their own PR (GitHub refuses APPROVE/REQUEST_CHANGES
    from the author outright), so dropping every self-review here is safe
    and prevents false-positive blocked-on-review states. Pass
    `author_login=None` to disable filtering (e.g. for unit tests)."""
    latest = {}  # login -> review dict
    for r in reviews:
        user = r.get("user") or {}
        if user.get("type") == "Bot":
            continue
        if r.get("state") == "PENDING":
            continue
        login = user.get("login")
        if not login:
            continue
        # Skip self-reviews -- see docstring above.
        if author_login is not None and login == author_login:
            continue
        # Reviews are returned in chronological order; keep the latest.
        prev = latest.get(login)
        if prev is None or r["submitted_at"] > prev["submitted_at"]:
            latest[login] = {
                "state": r["state"],
                "submitted_at": r["submitted_at"],
                "commit_id": r.get("commit_id"),
            }
    return latest


# --- Loop ledger -----------------------------------------------------------

def effective_budget(requested, used):
    """Seconds this --loop call may poll: the request, clamped to the per-call
    ceiling and to what is left of the per-head allowance."""
    left = max(0, MAX_LOOP_PER_HEAD_SEC - max(0, used))
    return max(0, min(requested, MAX_LOOP_BUDGET_SEC, left))


def loop_ledger_path():
    import os
    base = os.environ.get("XDG_STATE_HOME") or str(Path.home() / ".local" / "state")
    return Path(base) / "monitor-pr" / "loop-ledger.json"


def read_loop_ledger():
    """{key: seconds granted}. Unreadable -> empty (fail open: the cap is a
    brake on habit, not a security boundary, and a broken ledger must not
    stop the one pass from running)."""
    try:
        data = json.loads(loop_ledger_path().read_text())
        return data if isinstance(data, dict) else {}
    except (OSError, ValueError):
        return {}


def charge_loop_ledger(key, seconds):
    """Record a grant BEFORE polling, so a call killed mid-loop still counts."""
    ledger = read_loop_ledger()
    ledger[key] = int(ledger.get(key, 0)) + int(seconds)
    path = loop_ledger_path()
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        tmp = path.with_suffix(".tmp")
        tmp.write_text(json.dumps(ledger))
        tmp.replace(path)
    except OSError as e:
        print(f"  WARNING: could not write loop ledger {path}: {e}", file=sys.stderr)


IDLE_ADVICE = {
    EXIT_CI_MOVING: (
        "CI is still running. END THE TURN: report the state in plain text. "
        "lgtm-shepherd wakes this session if CI goes red. Do not re-run this "
        "script to watch CI; only if your very next step needs this result, "
        "run it once with --loop."
    ),
    EXIT_STILL_WAITING: (
        "Waiting on a reviewer. END THE TURN: report the state in plain text. "
        "Review threads wake this session; an approval or a quiet PR goes to "
        "the human."
    ),
}


# --- Main loop -------------------------------------------------------------

def evaluate_iteration(pr_num, owner, repo, lgtm_bound):
    """Run one polling iteration. Returns a dict with the per-iteration
    findings AND a recommended exit code (or None to keep polling)."""
    pr = get_pr_info(pr_num)
    head_sha = pr.get("headRefOid")
    author_login = (pr.get("author") or {}).get("login")
    pr_state = (pr.get("state") or "").strip().upper()

    if pr_state == "MERGED":
        return {
            "exit_code": EXIT_ALL_MET,
            "message": "PR is merged; monitoring complete.",
        }
    if pr_state == "CLOSED":
        return {
            "exit_code": EXIT_ERROR,
            "message": "PR was closed without merging; needs human attention.",
        }

    ci_status, ci_msg = check_ci(pr_num)
    try:
        threads = fetch_review_threads(owner, repo, pr_num)
    except Exception as e:
        # The skill exits on inline-threads-resolved -- we cannot fudge this.
        # If GraphQL is broken, bail with a clear error so Claude knows to
        # check manually rather than thinking all threads are clear.
        return {
            "exit_code": EXIT_ERROR,
            "message": f"GraphQL fetch failed; cannot verify thread state: {e}",
        }
    unresolved = [t for t in threads if not t["isResolved"]]

    reviews = get_reviews(owner, repo, pr_num)
    non_bot_latest = latest_non_bot_review(reviews, author_login=author_login)

    # Print iteration status
    print(f"  CI:        {ci_status:<8} ({ci_msg})")
    print(f"  Threads:   {len(unresolved)} unresolved / {len(threads)} total")
    for t in unresolved[:5]:
        kind = "bot" if t["first_author_type"] == "Bot" else "user"
        print(f"             - {kind} @{t['first_author']}: {t['first_snippet'][:80]!r}")
    if len(unresolved) > 5:
        print(f"             ... and {len(unresolved) - 5} more")

    if non_bot_latest:
        print("  Reviews:   latest non-bot per reviewer:")
        for login, info in non_bot_latest.items():
            marker = "(on HEAD)" if info["commit_id"] == head_sha else "(stale commit)"
            print(f"             - @{login}: {info['state']} {marker}")
    else:
        print("  Reviews:   no non-bot reviews yet")

    # Action-needed conditions: things Claude must address before the loop
    # can continue. Exit and let Claude work.
    if ci_status == "fail":
        return {
            "exit_code": EXIT_ACTION_NEEDED,
            "message": (
                f"CI failed ({ci_msg}). Investigate logs (gh run view / az pipelines) "
                f"and push fixes."
            ),
        }
    if unresolved:
        # Distinguish "your own unaddressed bot/human threads" -- skill says
        # every thread root gets a reply + resolve regardless of bot/human.
        return {
            "exit_code": EXIT_ACTION_NEEDED,
            "message": (
                f"{len(unresolved)} unresolved inline thread(s). "
                f"Address each (reply + resolveReviewThread) per "
                f"shepherding-pull-requests reference/threads.md and the "
                f"receiving-code-review skill."
            ),
        }

    # CI green + threads clean. Now reason about review verdicts.
    #
    # The exit gate has two halves, both of which must be satisfied:
    #
    # (a) NEGATIVE GATE: no non-bot reviewer has an OUTSTANDING request for
    #     changes. "Outstanding" means their latest review is
    #     CHANGES_REQUESTED or COMMENTED. This gate blocks exit regardless
    #     of lgtm-boundness -- if a human asked for changes, you don't ship
    #     over them just because another reviewer approved or because the
    #     repo isn't on lgtm. The flowchart's "Anything to fix?" branch
    #     implicitly covers this; SKILL.md §"Exit condition" line 223 is
    #     loosely worded ("the most recent review from a non-bot reviewer")
    #     but the practical contract is "no outstanding CHANGES_REQUESTED."
    #
    # (b) POSITIVE GATE (lgtm-bound only): at least one non-bot reviewer's
    #     latest review is APPROVED. "Approval is durable" -- a stale
    #     APPROVED on an older commit still counts for inline-only fixes,
    #     per SKILL.md §"Approval is durable".
    #
    # The interaction we have to get right (per the user audit prompt):
    # APPROVED + inline suggestions in the same review. GitHub stores the
    # approval as state=APPROVED and the suggestions as separate review
    # threads. Those threads gate exit via the unresolved-threads check
    # ABOVE, so an "approving review with open suggestions" correctly does
    # not let us out -- the threads do the work.
    outstanding_non_approved = [
        (login, info) for login, info in non_bot_latest.items()
        if info["state"] != "APPROVED"
    ]
    any_approval = any(info["state"] == "APPROVED" for info in non_bot_latest.values())

    if outstanding_non_approved:
        # Split by "have they seen current HEAD?" Reviewers who haven't seen
        # HEAD need a re-request (their non-APPROVED is stale). Reviewers
        # who HAVE seen HEAD and still said non-APPROVED are the
        # authoritative "blocked" signal -- we wait for them to update.
        needs_rerequest = [
            (login, info) for login, info in outstanding_non_approved
            if info["commit_id"] != head_sha
        ]
        blocked_on_head = [
            (login, info) for login, info in outstanding_non_approved
            if info["commit_id"] == head_sha
        ]

        if needs_rerequest:
            # This branch deliberately does NOT exempt lgtm's pool logins.
            # SKILL.md briefly said "never re-request lgtm; tier 0b re-reviews
            # a settled head itself" -- true only where GitHub reports
            # reviewDecision == REVIEW_REQUIRED, which is a property of the
            # base branch's protection rules, not of the PR. On
            # js-repo#208 (2026-09-04) that field was null, tier
            # 0b could never fire, and this message was the correct advice
            # while the prose was wrong. Keying on "has this reviewer seen
            # the current head" is the question that matters; the prose now
            # cites this script as the tiebreaker.
            logins = [login for login, _ in needs_rerequest]
            return {
                "exit_code": EXIT_ACTION_NEEDED,
                "message": (
                    "Stale non-APPROVED review(s) from "
                    f"{', '.join('@' + l for l in logins)} predate current "
                    f"HEAD. Re-request review:\n"
                    + "\n".join(
                        f"  gh api -X POST repos/{owner}/{repo}/pulls/{pr_num}"
                        f"/requested_reviewers -f 'reviewers[]={l}'"
                        for l in logins
                    )
                ),
            }

        # Everyone outstanding has seen HEAD. We're legitimately waiting on
        # them. Idle-poll regardless of lgtm-boundness or other approvals --
        # an open CHANGES_REQUESTED blocks merge.
        states = ", ".join(
            f"@{l}: {i['state']}" for l, i in blocked_on_head
        )
        return {
            "exit_code": None,
            "message": f"waiting on non-bot reviewer(s) post-HEAD review ({states})",
            "ci_status": ci_status,
        }

    # No outstanding non-APPROVED reviews. Check the positive gate for
    # lgtm-bound repos.
    if lgtm_bound and not any_approval:
        # Waiting on lgtm dispatch (typically ~10 min after CI green).
        return {
            "exit_code": None,
            "message": "lgtm-bound: waiting on non-bot APPROVAL",
            "ci_status": ci_status,
        }

    # CI still resolving -- idle-poll.
    if ci_status == "pending":
        return {
            "exit_code": None,
            "message": f"CI still running: {ci_msg}",
            "ci_status": ci_status,
        }

    # All gates pass.
    return {"exit_code": EXIT_ALL_MET, "message": "All exit conditions met"}


def main():
    parser = argparse.ArgumentParser(
        description=__doc__,
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    parser.add_argument(
        "pr_num", nargs="?", type=int,
        help="PR number. Auto-detected from current branch if omitted.",
    )
    parser.add_argument(
        "--lgtm-bound", choices=["auto", "yes", "no"], default="auto",
        help="Override lgtm-boundness detection. 'auto' (default) reads "
             "~/.local/state/lgtm/mono/effective-review-scope.json.",
    )
    parser.add_argument(
        "--loop", action="store_true",
        help=f"Poll instead of making one pass. Only right after your own push "
             f"when your next step needs the result. Capped at "
             f"{MAX_LOOP_BUDGET_SEC}s per call and {MAX_LOOP_PER_HEAD_SEC}s per "
             f"PR head across calls.",
    )
    parser.add_argument(
        "--budget-seconds", type=int, default=None,
        help=f"--loop budget for this call in seconds (default "
             f"{DEFAULT_BUDGET_SEC}, max {MAX_LOOP_BUDGET_SEC}). Implies --loop.",
    )
    parser.add_argument(
        "--interval", type=int, default=DEFAULT_INTERVAL_SEC,
        help=f"Seconds between polls within a --loop call "
             f"(default: {DEFAULT_INTERVAL_SEC}).",
    )
    parser.add_argument(
        "--once", action="store_true",
        help="One evaluation pass, never sleep. This is the default; the flag "
             "is kept so older instructions still work.",
    )
    args = parser.parse_args()

    if args.interval < MIN_INTERVAL_SEC:
        print(f"  NOTE: --interval {args.interval} raised to {MIN_INTERVAL_SEC}.",
              file=sys.stderr)
        args.interval = MIN_INTERVAL_SEC
    looping = (args.loop or (args.budget_seconds or 0) > 0) and not args.once
    requested = args.budget_seconds if args.budget_seconds is not None else DEFAULT_BUDGET_SEC

    try:
        pr = get_pr_info(args.pr_num)
    except (subprocess.CalledProcessError, ValueError, json.JSONDecodeError) as e:
        print(f"Error fetching PR info: {e}", file=sys.stderr)
        sys.exit(EXIT_ERROR)

    pr_num = pr["number"]
    owner, repo = parse_repo_from_url(pr["url"])

    pr_author = (pr.get("author") or {}).get("login") or "unknown"

    # Always run the detector, even when overridden. An override that silently
    # replaces the detection reads back as though it were the detection: a
    # session that passed `--lgtm-bound no` reported "script independently
    # confirms lgtm-bound: False" and treated its own input as corroboration.
    # A control that cannot disagree with you is not a control, so compute the
    # auto value regardless and SAY where the printed number came from.
    scope_error = None
    try:
        detected = lgtm_bound_for_pr(owner, repo, pr)
    except (OSError, LgtmScopeError) as e:
        detected = None
        scope_error = str(e)

    if args.lgtm_bound == "yes":
        lgtm_bound, overridden = True, True
        if scope_error:
            print(f"  WARNING: {scope_error}", file=sys.stderr)
    elif args.lgtm_bound == "no":
        lgtm_bound, overridden = False, True
        if scope_error:
            print(f"  WARNING: {scope_error}", file=sys.stderr)
    else:
        if scope_error:
            print(f"Error: {scope_error}", file=sys.stderr)
            sys.exit(EXIT_ERROR)
        lgtm_bound, overridden = detected, False

    print(f"Monitoring PR #{pr_num}: {pr['url']}")
    print(f"  {pr['baseRefName']} <- {pr['headRefName']}")
    if not overridden:
        print(f"  lgtm-bound: {lgtm_bound}  (author: {pr_author}, auto-detected)")
    elif detected is None:
        print(f"  lgtm-bound: {lgtm_bound}  (author: {pr_author}, "
              f"OVERRIDE --lgtm-bound {args.lgtm_bound}; auto-detection unavailable)")
    elif detected == lgtm_bound:
        print(f"  lgtm-bound: {lgtm_bound}  (author: {pr_author}, "
              f"OVERRIDE --lgtm-bound {args.lgtm_bound}; auto-detection agrees)")
    else:
        print(f"  lgtm-bound: {lgtm_bound}  (author: {pr_author}, "
              f"OVERRIDE --lgtm-bound {args.lgtm_bound})")
        print(f"  WARNING: auto-detection says {detected} for this author and you "
              f"passed {lgtm_bound}. This output is your own flag echoed back, NOT "
              f"a confirmation. Check ~/.local/state/lgtm/mono/effective-review-scope.json "
              f"(and shepherd/src/shepherdFetch.ts) before trusting the override.",
              file=sys.stderr)
    budget = 0
    cap_spent = False
    if looping:
        key = f"{owner}/{repo}#{pr_num}@{pr.get('headRefOid') or 'unknown'}"
        used = int(read_loop_ledger().get(key, 0) or 0)
        budget = effective_budget(requested, used)
        if requested > MAX_LOOP_BUDGET_SEC:
            print(f"  NOTE: --budget-seconds {requested} clamped to "
                  f"{MAX_LOOP_BUDGET_SEC} (prompt-cache TTL).", file=sys.stderr)
        if budget == 0 and used >= MAX_LOOP_PER_HEAD_SEC:
            cap_spent = True
        elif budget == 0:
            looping = False
        else:
            charge_loop_ledger(key, budget)
        print(f"  mode: --loop, budget {budget}s @ {args.interval}s intervals "
              f"({used}s of the {MAX_LOOP_PER_HEAD_SEC}s per-head allowance already used)")
    else:
        print("  mode: one pass")

    deadline = time.monotonic() + budget
    iteration = 0
    last_message = "no observations yet"
    last_ci_status = None

    while True:
        iteration += 1
        print(f"\n--- iteration {iteration} ---")
        result = evaluate_iteration(pr_num, owner, repo, lgtm_bound)
        last_message = result["message"]
        last_ci_status = result.get("ci_status")

        if result["exit_code"] is not None:
            # Definitive verdict (done, action needed, or error). Return now.
            print(f"\n{result['message']}")
            sys.exit(result["exit_code"])

        # Idle-wait state. Sleep an interval, but only if we have budget left
        # for at least one more meaningful sample (a poll-then-immediately-exit
        # is wasted work).
        remaining = deadline - time.monotonic()
        if remaining <= args.interval:
            exit_code = EXIT_CI_MOVING if last_ci_status == "pending" else EXIT_STILL_WAITING
            print(f"\nStill idle: {last_message}")
            if cap_spent:
                print(f"Loop cap spent: this head has had its "
                      f"{MAX_LOOP_PER_HEAD_SEC}s of --loop. Further --loop calls "
                      f"make one pass.")
            elif looping:
                print(f"--loop budget ({budget}s) elapsed. Do not call --loop "
                      f"again for this head unless your next step still needs "
                      f"the result.")
            if exit_code == EXIT_CI_MOVING and (looping or cap_spent):
                print("END THE TURN: report the state in plain text. "
                      "lgtm-shepherd wakes this session if CI goes red.")
            else:
                print(IDLE_ADVICE[exit_code])
            sys.exit(exit_code)

        print(f"  ...idle; sleeping {args.interval}s ({last_message})")
        time.sleep(args.interval)


if __name__ == "__main__":
    main()
