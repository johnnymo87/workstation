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
import collections
import json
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

# Path the lgtm daemon's config lives at on machines that run lgtm. Absent on
# devbox/personal hosts; absence means "not lgtm-bound" (consistent with
# SKILL.md "Once, before the loop: determine if this PR is lgtm-bound").
LGTM_CONFIG_PATH = Path.home() / "projects" / "lgtm" / "lgtm.yml"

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


AUTHOR_LIST_KEYS = ("authors", "reviewers", "onRequestAuthors")

# What one read of lgtm.yml tells us about one repo. A namedtuple rather than a
# widening tuple: `on_request_authors` and `reviewer_pool` are answers to a
# different question than `allowed_authors` (see detect_lgtm_bound), and
# positional unpacking of five values is how they get silently transposed.
LgtmScope = collections.namedtuple(
    "LgtmScope",
    "repo_listed allowed_authors repo_all_authors on_request_authors reviewer_pool",
)

# Mirrors isBotAuthor in lgtm/src/bots.ts. Login-shaped only, exactly as there:
# it is what `allAuthors: true` uses to admit humans and exclude bots.
_BOT_LOGIN_RE = re.compile(r"(\[bot\]$)|(^(dependabot|renovate|snyk-bot)$)", re.I)


def _is_bot_login(login):
    return bool(_BOT_LOGIN_RE.search(login or ""))


def _split_flow(body):
    """Split a flow collection body on top-level commas, ignoring commas nested
    inside `[]`/`{}`."""
    parts, depth, cur = [], 0, ""
    for ch in body:
        if ch in "[{":
            depth += 1
        elif ch in "]}":
            depth -= 1
        if ch == "," and depth == 0:
            parts.append(cur)
            cur = ""
        else:
            cur += ch
    parts.append(cur)
    return [p.strip() for p in parts if p.strip()]


def _flow_list(value):
    """Parse a YAML flow sequence (`[a, b]`) into a list of scalars. Returns []
    for anything that is not a complete flow sequence, including `{}`, plain
    scalars, and a sequence continued on the next line (`[a,`) -- which this
    line-based reader cannot see the rest of, and must not half-read.

    lgtm.yml already writes flow style for `ownerReviewers`, so an author list
    can plausibly be written that way too; reading only block style would drop
    those logins silently."""
    if not value or not value.startswith("[") or not value.endswith("]"):
        return []
    return [item.strip("'\"") for item in _split_flow(value[1:-1])]


def _inline_map(value):
    """Parse a YAML flow mapping (`{allAuthors: true}`) into {key: value}.
    Returns {} for anything else, including `{}` itself.

    This exists because the `{}` shape that motivated this whole fix is the
    empty case of a form that can carry settings. A parser that reads `{}` but
    silently drops `{allAuthors: true}` has fixed one instance of the bug and
    left the next one armed."""
    if not value or not value.startswith("{") or not value.endswith("}"):
        return {}
    out = {}
    for part in _split_flow(value[1:-1]):
        key, sep, val = part.partition(":")
        if sep:
            out[key.strip().strip("'\"")] = val.strip()
    return out


def _parse_lgtm_config(owner, repo):
    """Minimal indentation-based reader for the three things lgtm-boundness
    needs from lgtm.yml: whether owner/repo is listed under `repos:`, the set
    of logins allowed to AUTHOR a dispatched PR for it, and whether that repo
    sets `allAuthors: true`.

    Deliberately stdlib-only and line-based, matching the rest of this file's
    no-yq/no-PyYAML posture -- the interpreter this script runs under has no
    PyYAML, and home-manager deploys the file as-is rather than as a packaged
    derivation that could carry a dependency. Structure it understands:

        authors:                 # col 0  -> global author allowlist
          - login                # col 2
        onRequestAuthors:        # col 0  -> reviewed only when the daemon's
          - login                #          reviewer is explicitly requested
        repos:                   # col 0
          owner/repo:            # col 2
            authors:             # col 4  -> repo-scoped author allowlist
              - login            # col 6
            allAuthors: true     # col 4  -> admit every HUMAN author, this repo only
          owner/repo: {}         # col 2  -> listed with no settings

    THE INLINE FORMS ARE NOT DECORATION. `owner/repo: {}` is how two live repos
    are configured,
    and a key pattern that required the line to end after the colon classified
    them as *not listed at all*. `detect_lgtm_bound` then returned False, the
    loop dropped the lgtm APPROVAL from its exit conditions, and the session
    declared a PR landable that lgtm was still going to review -- the wrong
    verdict, arrived at silently, on the half of the config nobody had tested.
    (On the cost model in detect_lgtm_bound's docstring this is the *cheaper*
    of the two mistakes -- an early exit the user can correct, rather than a
    wait for an approval that cannot arrive. Cheaper is not correct.)

    That is why this reader now treats "key with an inline value" and "key with
    children below it" as the same thing: a key that is present.

    `onRequestAuthors` is kept OUT of `allowed_authors` and returned separately:
    lgtm admits those logins only in its two review-requested lanes, so they are
    a conditional admission, not a member of the union (see detect_lgtm_bound).

    Returns an LgtmScope. `allowed_authors is None` means no author filtering is
    configured at all.
    """
    repo_listed = False
    allowed = set()
    on_request = set()
    reviewer_pool = set()
    global_authors = set()  # only `authors:`; needed for the back-compat rule below
    per_repo_any = False
    any_all_authors = False  # any repo at all, for the back-compat rule
    repo_all_authors = False  # the repo we were asked about

    section = None          # current col-0 key
    in_repos = False
    cur_repo = None         # current "owner/repo" under repos:
    repo_sub = None         # current col-4 key inside a repo block

    # A block sequence entry, with an optional trailing comment. YAML ends a
    # plain scalar at ` #`, so `- login  # note` is the login `login` -- but
    # `- foo#bar` is the whole token, because a `#` not preceded by whitespace
    # starts no comment. Requiring the item to be the last thing on the line
    # (the old `(\S+)\s*$`) dropped the login entirely, and a dropped login is
    # a `lgtm-bound: False` on a PR lgtm reviews. The `authors:` block is
    # exactly where a `- foo  # temporary` gets written.
    #
    # Quoted scalars are matched as a whole rather than left to `\S+`, and the
    # plain form is forbidden from starting with a quote. Otherwise
    # `- "word # rest"` would capture `"word`, treat ` # rest"` as a comment,
    # and admit the login `word` -- inventing an author out of a config line
    # that names nobody. That is the expensive direction: an invented author
    # who matches the PR's makes the loop wait for an approval that cannot
    # arrive, where merely dropping the line only ends the wait early.
    item_re = re.compile(
        r"""^(\s*)-[ \t]+(?:'([^']*)'|"([^"]*)"|([^\s'"]\S*))(?:[ \t]+\#.*)?[ \t]*$""")
    # A mapping key, with or without an inline value. The `(?![#-])` keeps list
    # items out: `- foo: bar` is a sequence entry, not a key at this indent.
    key_re = re.compile(r"^(\s*)(?![#-])([^\s#][^:]*?):(?:[ \t]+(\S.*?))?[ \t]*$")
    comment_re = re.compile(r"\s+#.*$")
    target = f"{owner}/{repo}"

    def add_global(section_key, login):
        """File one entry from a top-level author list. `reviewers` joins the
        allowlist because lgtm treats its reviewer pool as implicitly-trusted
        AUTHORS -- see filterByAuthors in lgtm/src/discover.ts:
        `new Set([...authors, ...reviewers])` -- and is ALSO remembered as the
        pool, which is what an on-request admission is keyed on."""
        if section_key == "onRequestAuthors":
            on_request.add(login)
            return
        allowed.add(login)
        if section_key == "authors":
            global_authors.add(login)
        elif section_key == "reviewers":
            reviewer_pool.add(login)

    def repo_setting(key, value, repo_name):
        """Apply one repo-scoped setting, from either the block form
        (`allAuthors: true` at col 4) or the inline form
        (`owner/repo: {allAuthors: true}`). Returns nothing; updates the
        closed-over accumulators."""
        nonlocal per_repo_any, any_all_authors, repo_all_authors
        if key == "authors":
            for login in _flow_list(value):
                per_repo_any = True
                if repo_name == target:
                    allowed.add(login)
        # js-yaml's core schema accepts True/TRUE as booleans, so an exact
        # "true" compare would silently drop a spelling lgtm honours.
        elif key == "allAuthors" and (value or "").lower() == "true":
            any_all_authors = True
            if repo_name == target:
                repo_all_authors = True

    with open(LGTM_CONFIG_PATH) as f:
        for raw in f:
            # \r too: a CRLF file would otherwise leave "true\r" as a value and
            # strand the trailing-whitespace anchor in key_re.
            line = raw.rstrip("\r\n")
            if not line.strip() or line.lstrip().startswith("#"):
                continue

            m = key_re.match(line)
            if m:
                indent, key = len(m.group(1)), m.group(2).strip()
                value = m.group(3)
                if value is not None and not value.startswith(("'", '"')):
                    value = comment_re.sub("", value).strip()
                if indent == 0:
                    section, in_repos, cur_repo, repo_sub = key, key == "repos", None, None
                    if section in AUTHOR_LIST_KEYS:
                        for login in _flow_list(value):
                            add_global(section, login)
                elif in_repos and indent == 2:
                    # Present at this indent == listed, whatever the value. `{}`,
                    # `null`, and "children on the following lines" are all the
                    # same fact for our purposes -- and for lgtm's, which pushes
                    # a scope entry per key of `repos` (lgtm/src/config.ts:121).
                    cur_repo, repo_sub = key, None
                    if key == target:
                        repo_listed = True
                    for sub_key, sub_value in _inline_map(value).items():
                        repo_setting(sub_key, sub_value, key)
                elif in_repos and indent == 4:
                    repo_sub = key
                    repo_setting(key, value, cur_repo)
                continue

            m = item_re.match(line)
            if not m:
                continue
            # Exactly one of the three scalar alternatives matched; quotes are
            # consumed by the pattern rather than stripped afterwards, so
            # `- login"` stays `login"` (which is what YAML says it is, and
            # which no GitHub login can be) instead of becoming `login`.
            indent = len(m.group(1))
            value = m.group(2) if m.group(2) is not None else (
                m.group(3) if m.group(3) is not None else m.group(4))

            # Global lists; add_global decides which bucket each one lands in.
            if not in_repos and indent == 2 and section in AUTHOR_LIST_KEYS:
                add_global(section, value)
            # Repo-scoped authors. Track presence for the back-compat rule, but only
            # admit the ones belonging to the repo we are asked about.
            elif in_repos and indent == 6 and repo_sub == "authors":
                per_repo_any = True
                if cur_repo == target:
                    allowed.add(value)

    # Back-compat, mirroring filterByAuthors: with NO author config at all
    # (`authors` empty AND every per-repo list empty AND no repo setting
    # allAuthors) there is no author filtering and every PR passes.
    if not global_authors and not per_repo_any and not any_all_authors:
        # repo_all_authors is necessarily False here (it implies any_all_authors);
        # returned for shape, not because it can carry information.
        return LgtmScope(repo_listed, None, repo_all_authors, on_request, reviewer_pool)

    return LgtmScope(repo_listed, allowed, repo_all_authors, on_request, reviewer_pool)


def detect_lgtm_bound(owner, repo, author_login=None, pool_engaged=False):
    """Whether the lgtm daemon will actually dispatch a review for THIS PR.

    Two conditions, and the second one is the whole point of this function
    having grown past a grep:

      1. owner/repo is listed under `repos:` in ~/projects/lgtm/lgtm.yml, and
      2. the PR's AUTHOR appears in the effective allowlist, which is
         `authors: U reviewers: U repos[R].authors:`. `reviewers:` IS in that
         union -- see `filterByAuthors` in lgtm/src/discover.ts:
         `new Set([...authors, ...reviewers])`.

    `onRequestAuthors:` is NOT in that union unconditionally. Those logins are
    admitted only when a pool reviewer is engaged on the PR -- pass
    `pool_engaged=pool_reviewer_engaged(pr, lgtm_reviewer_pool(owner, repo))`.
    Treating them as unconditional members is the unbounded mistake: lgtm's
    proactive sweep will never dispatch for them, so the loop waits for an
    approval that cannot arrive.

    Returns False if the config is absent (devbox/personal hosts treat all PRs
    as not lgtm-bound), and False if the author is unknown to the caller, which
    fails toward the cheaper mistake -- see below.

    WHY THE AUTHOR CHECK IS LOAD-BEARING AND NOT A REFINEMENT. This used to test
    repo-presence alone, and SKILL.md justified the looseness by observing that
    lgtm's `paths:` sub-filter might make us over-wait, which is "fine, the user
    can short-circuit". That argument is true for `paths:` and FALSE here, and
    the difference is bounded versus unbounded:

      * paths over-waiting  -> the gate opens for some PRs; you wait too long.
      * AUTHOR over-waiting -> the gate NEVER opens for this author. The loop
        waits for an approval that cannot arrive, so it either polls forever or
        the agent invents a reason to stop -- which is worse than either.

    DO NOT RE-DERIVE THIS ANSWER BY EYE FROM lgtm.yml. This reasoning is wrong
    and recurs:

        "my login appears only under `reviewers:`/`ownerReviewers:`, never in an
         author list, and lgtm is my own daemon so it will not review my own PRs
         -- therefore no approval can arrive and polling is futile."

    `reviewers` is unioned into the author allowlist one function call away in
    discover.ts, and the daemon does review PRs authored by members of its own
    reviewer pool -- measured at under four minutes from PR creation. Call this
    function or read `filterByAuthors`; a config file tells you what is
    configured, not what the program does with it.

    What survives, and is why the author check exists at all: for an author in
    NONE of those lists, repo-presence alone is genuinely wrong, and the failure
    is unbounded rather than bounded.

    Fails toward NOT-lgtm-bound when the author is unavailable: a false negative
    costs an early exit the user can correct, a false positive costs an
    unbounded wait nobody notices.

    KNOWN REMAINING FALSE POSITIVES, so the next reader does not re-derive them.
    All three make this return True on a PR lgtm cannot actually dispatch for,
    and all three are about lanes rather than authors:

      * A repo-scoped author whose repo carries a
        deliberately unmatchable `paths` sentinel, so the proactive sweep can
        never fire and only the request lanes remain (lgtm-68r).
      * A per-repo author, on files outside `paths`: per-repo
        authors get no path bypass (discover.ts:577), so that PR too is
        reachable only by request.
      * Staleness: tiers 1 and 2 drop PRs idle beyond MAX_PR_AGE_HOURS, which
        is what SKILL.md's 20-hour re-request refresh exists to beat.

    Closing these needs the `paths`/staleness state this function does not
    fetch. They are listed, not fixed.
    """
    if not LGTM_CONFIG_PATH.is_file():
        return False
    scope = _parse_lgtm_config(owner, repo)
    if not scope.repo_listed:
        return False
    if scope.allowed_authors is None:
        return True          # no author filtering configured; every author passes
    if not author_login:
        return False
    if author_login in scope.allowed_authors:
        return True
    # `allAuthors: true` admits every remaining HUMAN author, in that one repo.
    # Same ordering as filterByAuthors: the allowlist wins first, so a bot a
    # repo deliberately names is still admitted above.
    #
    # This is checked BEFORE the on-request gate, and the order is load-bearing
    # rather than stylistic: `allAuthors` lives inside `filterByAuthors`, so it
    # admits in EVERY lane including the proactive sweep. An on-request author
    # who also happens to write in an allAuthors repo is swept like anyone else
    # and needs no request. Gating him would be a false negative on a PR lgtm
    # really does review -- caught by a differential run against the real
    # config, not by reading, because ratnikov is exactly that case.
    if scope.repo_all_authors and not _is_bot_login(author_login):
        return True
    # `onRequestAuthors` are otherwise admitted ONLY in lgtm's two
    # review-requested lanes (tier 0 re-review and tier 1 first-review, both
    # keyed on `user-review-requested:`); the proactive tier-2 sweep passes
    # `config.authors` without them (discover.ts:238). On a PR where nobody has
    # requested a pool reviewer, no lane can fire, so calling it lgtm-bound
    # makes the loop wait for an approval that cannot arrive.
    # Bots never reach the author filter in those lanes -- `filterOutBots` runs
    # first (discover.ts:115, :1762) -- so an engaged request cannot dispatch
    # for one. Config-absurd today; one condition beats reasoning about it
    # again later.
    if author_login in scope.on_request_authors and not _is_bot_login(author_login):
        return bool(pool_engaged)
    return False


def lgtm_reviewer_pool(owner, repo):
    """The `reviewers:` pool from lgtm.yml, or an empty set when the config is
    absent. Exposed so callers can compute `pool_engaged` without re-reading
    the file or hardcoding logins."""
    if not LGTM_CONFIG_PATH.is_file():
        return set()
    return _parse_lgtm_config(owner, repo).reviewer_pool


def resolve_daemon_login():
    """lgtm's own GitHub login, the identity its request-only lanes key on.
    Mirrors `resolveDaemonLogin` in lgtm/src/discover.ts, including its
    failure posture: None on any error, and the caller degrades rather than
    guessing."""
    try:
        return run_cmd(["gh", "api", "user", "-q", ".login"]).strip() or None
    except (subprocess.CalledProcessError, OSError):
        return None


def pool_reviewer_engaged(pr, reviewer_pool, daemon_login=None):
    """Whether lgtm's request-only lane can fire on this PR -- the trigger that
    admits an `onRequestAuthors` login.

    TWO SIDES, AND THEY ARE NOT SYMMETRIC.

    Requested side: lgtm keys both request lanes on its OWN login -- tier 1
    searches `user-review-requested:@me`, and tier 0 re-admits an on-request
    author only when `reviewer === daemonLogin`. So when `daemon_login` is
    known, only a request for THAT login counts. Accepting any pool member
    here would call a PR bound that no lane will ever pick up (request goes to
    a pool member who is not the daemon), and waiting for an approval that
    cannot arrive is the unbounded mistake this whole gate exists to prevent.

    Reviewed side: pool-wide, always, and this is not laziness. lgtm dispatches
    under a rotating pool identity, so the review that consumes the request
    lands as whichever member `pickReviewer` chose -- not necessarily the
    daemon's own login. Restricting this side to the daemon would flip a PR
    from bound to not-bound at the exact moment its dispatch happened.

    The reviewed side is also why both sides exist: a request is CONSUMED when
    the review lands, disappearing from `reviewRequests` and appearing in
    `latestReviews`.

    When `daemon_login` is None (the `gh api user` lookup failed) the requested
    side degrades to pool-wide. That degradation errs toward over-waiting, so
    it is announced on stderr rather than made silently.

    Team review requests (`{"name": ...}` with no `login`) are ignored: lgtm
    searches `user-review-requested:`, which team requests do not satisfy.
    """
    if not reviewer_pool:
        return False
    requested = {
        (r or {}).get("login") for r in (pr.get("reviewRequests") or [])
    }
    reviewed = {
        ((r or {}).get("author") or {}).get("login")
        for r in (pr.get("latestReviews") or [])
    }
    request_matches = ({daemon_login} & requested) if daemon_login \
        else (reviewer_pool & requested)
    return bool(request_matches or (reviewer_pool & reviewed))


def lgtm_bound_for_pr(owner, repo, pr):
    """`detect_lgtm_bound` for a PR payload from `get_pr_info`, resolving the
    on-request trigger for it. Exists so the wiring -- which fields are read,
    when the daemon login is looked up -- is one testable function instead of
    inline code in main() that only a live `gh` can exercise."""
    author_login = (pr.get("author") or {}).get("login")
    scope = _parse_lgtm_config(owner, repo) if LGTM_CONFIG_PATH.is_file() else None
    pool_engaged = False
    # The `gh api user` round-trip is only worth paying when the answer can
    # change the verdict: the author is admitted by nothing except the
    # on-request list.
    if scope and author_login and author_login in scope.on_request_authors \
            and author_login not in (scope.allowed_authors or set()):
        daemon_login = resolve_daemon_login()
        if daemon_login is None:
            print("  note: could not resolve lgtm's login (`gh api user`); "
                  "treating a request for any pool reviewer as the trigger, "
                  "which errs toward waiting", file=sys.stderr)
        pool_engaged = pool_reviewer_engaged(pr, scope.reviewer_pool, daemon_login)
    return detect_lgtm_bound(owner, repo, author_login, pool_engaged=pool_engaged)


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
             "~/projects/lgtm/lgtm.yml.",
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
    try:
        detected = lgtm_bound_for_pr(owner, repo, pr)
    except OSError:
        detected = None

    if args.lgtm_bound == "yes":
        lgtm_bound, overridden = True, True
    elif args.lgtm_bound == "no":
        lgtm_bound, overridden = False, True
    else:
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
              f"a confirmation. Re-read lgtm/src/discover.ts before trusting the "
              f"override -- `reviewers:` is unioned into the author allowlist.",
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
