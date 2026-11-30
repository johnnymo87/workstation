#!/usr/bin/env python3
"""oc-tags: tag opencode and goose sessions and report list-price consumption per tag.

The dollar figure is opencode's own recorded per-message cost. It is LIST
PRICE CONSUMED, not money billed: two $100/day ceilings in
claude-failover-proxy cap real spend near $210/day and everything past them
runs on a flat-rate Max subscription. See
docs/plans/2026-09-08-oc-tags-design.md.
"""

from __future__ import annotations

import argparse
import bisect
import collections
import collections.abc
import contextlib
import datetime
from dataclasses import dataclass, field
import json
import os
import posixpath
import re
import sqlite3
import sys
import time
import zoneinfo

VERSION = "0.1.0"

_WORKTREE_MARKER = "/.worktrees/"


def auto_key(directory: str | None) -> str:
    """Fallback tag for an untagged root session, derived from its directory.

    Worktrees KEEP their slug: `mono/.worktrees/w3-pr2` -> `auto:mono/w3-pr2`.
    The slug is the epic/ticket signal and is the only free attribution this
    tool gets. Collapsing it merges ~$15k of distinct work into one band.
    """
    if not directory:
        return "auto:no-dir"
    d = directory.rstrip("/") or "/"
    if d == "/tmp" or d.startswith("/tmp/"):
        return "auto:tmp"
    if _WORKTREE_MARKER in d:
        head, _, tail = d.partition(_WORKTREE_MARKER)
        project = posixpath.basename(head) or (head.strip("/") or "root")
        slug = tail.strip("/").split("/", 1)[0]
        return f"auto:{project}/{slug}".lower() if slug else f"auto:{project}".lower()
    if d.endswith("/.worktrees"):
        head = d[: -len("/.worktrees")]
        return f"auto:{posixpath.basename(head) or (head.strip('/') or 'root')}".lower()
    base = posixpath.basename(d) or (d.strip("/") or "root")
    return f"auto:{base}".lower()


def slugify(text: str) -> str:
    """Slugify text to lower-case hyphen-separated alphanumeric + ._"""
    s = (text or "").strip().lower()
    s = re.sub(r"[^\w.-]+", "-", s)
    s = re.sub(r"-+", "-", s).strip("-")
    return s


def goose_slug(
    recipe_json: str | None = None,
    name: str | None = None,
    session_type: str | None = None,
    recipe_title: str | None = None,
) -> str:
    """Derive auto tag slug for a goose root session:
    recipe title (slugified) else session name (slugified) else session_type (slugified) else 'session'.
    """
    if recipe_title and isinstance(recipe_title, str):
        s = slugify(recipe_title)
        if s:
            return s
    if recipe_json and isinstance(recipe_json, str):
        s_raw = recipe_json.strip()
        if s_raw.startswith("{"):
            try:
                data = json.loads(s_raw)
                if isinstance(data, dict):
                    title = data.get("title")
                    if title and isinstance(title, str):
                        s = slugify(title)
                        if s:
                            return s
            except (json.JSONDecodeError, TypeError, ValueError):
                pass
    if name:
        s = slugify(name)
        if s:
            return s
    if session_type:
        s = slugify(session_type)
        if s:
            return s
    return "session"


def goose_auto_key(
    recipe_json: str | None = None,
    name: str | None = None,
    session_type: str | None = None,
    recipe_title: str | None = None,
) -> str:
    return f"auto:goose/{goose_slug(recipe_json, name, session_type, recipe_title=recipe_title)}"


def _parse_goose_created_at_ms(val: str | int | float | None) -> int | None:
    if val is None:
        return None
    if isinstance(val, (int, float)):
        return int(val if val > 1e11 else val * 1000)
    if isinstance(val, str):
        val = val.strip()
        if not val:
            return None
        try:
            num = float(val)
            return int(num if num > 1e11 else num * 1000)
        except ValueError:
            pass
        try:
            dt = datetime.datetime.fromisoformat(val.replace("Z", "+00:00"))
            if dt.tzinfo is None:
                dt = dt.replace(tzinfo=datetime.timezone.utc)
            return int(dt.timestamp() * 1000)
        except ValueError:
            pass
    return None



def root_of(session_id: str, parents: dict[str, str | None]) -> str:
    """Topmost EXISTING ancestor of `session_id`.

    `parents` maps session id -> parent id (or None). A parent that is absent
    from the map is a deleted session; we stop at the last id that exists
    rather than dropping the row. Visited-set guards a cycle.
    """
    cur = session_id
    seen: set[str] = set()
    while True:
        if cur in seen:
            return cur
        seen.add(cur)
        parent = parents.get(cur)
        if not parent or parent not in parents:
            return cur
        cur = parent


DEFAULT_TAGS_DB = os.path.expanduser("~/.local/share/oc-tags/tags.db")

_SCHEMA = """
CREATE TABLE IF NOT EXISTS session_tag (
    session_id TEXT PRIMARY KEY,
    tag        TEXT NOT NULL,
    created_at INTEGER NOT NULL
);
-- Retired, no longer read; kept so a rollback loses nothing.
CREATE TABLE IF NOT EXISTS dir_tag (
    pattern    TEXT PRIMARY KEY,
    tag        TEXT NOT NULL,
    created_at INTEGER NOT NULL
);
"""


_warned_retired_dir_tags = False


def warn_retired_dir_tags(conn) -> None:
    """Warn to stderr if the legacy dir_tag table exists and has rows.

    At most once per process: `serve` resolves tags on every request, and one
    line per chart fetch would flood its journal.
    """
    global _warned_retired_dir_tags
    if _warned_retired_dir_tags:
        return
    try:
        cur = conn.execute(
            "SELECT count(*) FROM sqlite_master WHERE type='table' AND name='dir_tag'"
        )
        row = cur.fetchone()
        if not row or row[0] == 0:
            return
        count_row = conn.execute("SELECT count(*) FROM dir_tag").fetchone()
        count = count_row[0] if count_row else 0
        if count > 0:
            _warned_retired_dir_tags = True
            sys.stderr.write(
                f"Warning: tags.db has {count} retired directory rule(s) in dir_tag; "
                f"they are ignored. Convert them to session tags (see pkgs/oc-tags/README.md).\n"
            )
    except sqlite3.OperationalError:
        pass


def normalise_tag(tag: str) -> str:
    t = (tag or "").strip().lower()
    if not t:
        raise ValueError("tag must not be empty")
    if t.startswith("auto:"):
        raise ValueError("tag must not start with 'auto:'")
    # A tag is a field in a tab-separated machine contract (`oc-tags which`),
    # so an interior tab or newline would split one answer into phantom
    # columns or a second line. oc-tags owns the tag namespace, so it owns the
    # invariant here rather than asking every consumer to re-validate. Plain
    # spaces go too: they make the `oc-tags set <tag>` line these tools print
    # back at people unquotable.
    if any(ch.isspace() or ord(ch) < 32 for ch in t):
        raise ValueError("tag must not contain whitespace or control characters")
    return t


@contextlib.contextmanager
def open_store(path: str = DEFAULT_TAGS_DB, readonly: bool = False):
    """Open (creating if needed when writable) the sidecar tag DB.

    Deliberately NOT beside opencode.db: `rm ~/.local/share/opencode/*.db*`
    is a documented remedy and must not take hand-made tags with it.
    """
    if readonly:
        if not os.path.exists(path):
            conn = sqlite3.connect(":memory:")
            conn.executescript(_SCHEMA)
            try:
                yield conn
            finally:
                conn.close()
            return
        conn = sqlite3.connect(f"file:{path}?mode=ro", uri=True)
        conn.execute("PRAGMA busy_timeout=5000")
        try:
            yield conn
        finally:
            conn.close()
        return

    os.makedirs(os.path.dirname(path) or ".", exist_ok=True)
    conn = sqlite3.connect(path)
    conn.execute("PRAGMA journal_mode=WAL")
    conn.execute("PRAGMA busy_timeout=5000")
    try:
        conn.executescript(_SCHEMA)
        yield conn
        conn.commit()
    except Exception:
        conn.rollback()
        raise
    finally:
        conn.close()


def set_session_tag(conn, session_id: str, tag: str) -> None:
    conn.execute(
        "INSERT INTO session_tag(session_id, tag, created_at) VALUES (?,?,?) "
        "ON CONFLICT(session_id) DO UPDATE SET tag=excluded.tag, created_at=excluded.created_at",
        (session_id, normalise_tag(tag), int(time.time() * 1000)),
    )


def session_tags(conn) -> dict[str, str]:
    return dict(conn.execute("SELECT session_id, tag FROM session_tag"))


def tagged_sessions(conn, tag: str) -> list[str]:
    """Session ids carrying exactly `tag`, sorted (deterministic output)."""
    return [
        r[0]
        for r in conn.execute(
            "SELECT session_id FROM session_tag WHERE tag=? ORDER BY session_id", (tag,)
        )
    ]


def rm_session_tag(conn, session_id: str) -> bool:
    return conn.execute("DELETE FROM session_tag WHERE session_id=?", (session_id,)).rowcount > 0


def effective_tag_kind(
    session_id: str,
    directory: str | None,
    session_tag_map: dict[str, str],
) -> tuple[str, str, str]:
    """Resolve a ROOT session's tag. Returns (tag, source, kind).

    source is 'manual' or 'auto' -- the value `effective_tag` has always
    returned, and what `oc-tags which` prints in column 2.
    kind says WHICH rule answered: 'session' (an explicit session tag)
    or 'auto' (the directory-derived fallback).
    """
    tag = session_tag_map.get(session_id)
    if tag:
        return tag, "manual", "session"
    return auto_key(directory), "auto", "auto"


def effective_tag(
    session_id: str,
    directory: str | None,
    session_tag_map: dict[str, str],
) -> tuple[str, str]:
    """Resolve a ROOT session's tag. Returns (tag, source) where source is
    'manual' or 'auto'. `oc-tags top` treats 'auto' as untagged so the
    backlog stays visible rather than hidden behind a plausible label.
    See effective_tag_kind when you need the resolution kind ('session' or 'auto').
    """
    tag, source, _kind = effective_tag_kind(
        session_id, directory, session_tag_map
    )
    return tag, source


ET = zoneinfo.ZoneInfo("America/New_York")


def bucket_key(epoch_ms: int, size: str) -> str:
    # Note on November fall-back (DST transition):
    # Wall-clock hour 01 occurs twice, so both map to the same "...T01" key
    # and that bucket absorbs two hours. Harmless for a <=3-day hourly view.
    dt = datetime.datetime.fromtimestamp(epoch_ms / 1000, ET)
    return dt.strftime("%Y-%m-%dT%H") if size == "hour" else dt.strftime("%Y-%m-%d")


def choose_bucket(days: int) -> str:
    """Hourly only for short windows. 720 hourly bars x 15 series is noise."""
    return "hour" if days <= 3 else "day"


# The chart is 710px wide and bar_w = (710 / M) * 0.78, so a >=3px bar needs
# M <= 184. Past that, stacked segments begin rendering height="0.0", which is
# both invisible AND excluded from hit-testing -- the dollars stop being merely
# small and become unreachable. Measured: M=366 gives 1.5px bars, M=744 gives
# 0.7px in an ~850KB document.
#
def enumerate_buckets(since_ms: int, until_ms: int, size: str, through_ms: int) -> list[str]:
    """Every bucket in the window, including the empty ones.

    Deriving buckets from observed rows instead DELETED empty ones, so a
    48-hour window with sparse traffic drew 19 contiguous bars and an axis
    whose labels jumped 05 -> 08 -> 10. That misleads about WHEN as well as
    HOW MUCH -- a worse lie than the interpolation that motivated bars, since
    it corrupts the axis itself rather than the values on it.

    Runs through `through_ms`, normally now: calculate_window ends at tomorrow
    00:00, so without that clamp every hourly view would trail a dozen empty
    FUTURE hours. Callers pass max(now, newest observed row) so that a row
    timestamped ahead of now still lands inside the enumerated range.

    Extending the RANGE rather than unioning the stray key in is what keeps the
    axis contiguous. A union produced [T07, T08, T09, T15] -- the same gap this
    function exists to remove, reintroduced by the code meant to prevent data
    loss.
    """
    last_ms = min(until_ms - 1, through_ms)
    if last_ms < since_ms:
        return []
    out: list[str] = []
    if size == "hour":
        # Step epoch seconds rather than adding timedelta to an aware datetime:
        # wall-clock arithmetic across a DST boundary is ambiguous. Stepping
        # epoch makes spring-forward skip 02 naturally, and fall-back repeat
        # wall-clock 01 -- which bucket_key already folds into one key, so the
        # dedupe keeps that bucket single while it absorbs two hours.
        dt0 = datetime.datetime.fromtimestamp(since_ms / 1000, ET).replace(
            minute=0, second=0, microsecond=0
        )
        cur_ms = int(dt0.timestamp() * 1000)
        seen: set[str] = set()
        while cur_ms <= last_ms:
            key = bucket_key(cur_ms, "hour")
            if key not in seen:
                seen.add(key)
                out.append(key)
            cur_ms += 3_600_000
    else:
        # Calendar dates have no DST ambiguity, so iterate them directly.
        day = datetime.datetime.fromtimestamp(since_ms / 1000, ET).date()
        end_day = datetime.datetime.fromtimestamp(last_ms / 1000, ET).date()
        while day <= end_day:
            out.append(day.strftime("%Y-%m-%d"))
            day += datetime.timedelta(days=1)
    return out


DEFAULT_OPENCODE_DB = os.path.expanduser("~/.local/share/opencode/opencode.db")
DEFAULT_GOOSE_DB = os.path.expanduser("~/.local/share/goose/sessions/sessions.db")
# lgtm's goose spend ledger (lgtm src/gooseUsageLedger.ts, eng-agent-platform-kz5a.2.11).
# lgtm's goose review turns and goose gather runs each run in a private
# GOOSE_PATH_ROOT that is later deleted, so no sessions.db read above ever sees
# them; this append-only JSONL is their only durable record.
DEFAULT_LGTM_LEDGER = os.path.expanduser("~/.local/state/lgtm/goose-usage.jsonl")
LGTM_LEDGER_TAG = "lgtm-runs"
# eternal-machinery spend ledger (workstation-2wtm.6).
# Appended by Letta proxy (:4318, :4319) and bench codex arms in monthly shards:
# <dir>/spend-YYYY-MM.jsonl.
DEFAULT_EM_LEDGER_DIR = os.environ.get(
    "OC_TAGS_EM_LEDGER_DIR",
    os.path.expanduser("~/.local/state/eternal-machinery/spend"),
)

# Rate table for pricing uncosted goose usage_ledger rows ($ per million tokens).
# Source of truth: pkgs/oc-cost/oc_cost.py RATES.
GEMINI_FLASH_PHASES: list[dict[str, float | str]] = [
    {"from": "0001-01-01", "input": 0.75, "output": 3.75, "cache_read": 0.075, "cache_write": 0.0},
    {"from": "2027-01-01", "input": 1.5, "output": 7.5, "cache_read": 0.15, "cache_write": 0.0},
]
GEMINI_4_ARGON_PHASES: list[dict[str, float | str]] = [
    {"from": "0001-01-01", "input": 2.0, "output": 10.0, "cache_read": 0.10, "cache_write": 0.0},
    {"from": "2026-12-01", "input": 4.0, "output": 20.0, "cache_read": 0.20, "cache_write": 0.0},
]
# Gemini 4 Hydrogen (released 2026-11-12). Flat rate (no promo). Implicit caching
# only; cache-write of $1.875 effective 2027-01-12 is not modelled (bead workstation-2rii).
GEMINI_4_HYDROGEN_PHASES: list[dict[str, float | str]] = [
    {"from": "0001-01-01", "input": 1.5, "output": 7.5, "cache_read": 0.075, "cache_write": 0.0},
]
# Gemini 4 Neon (GA 2026-11-18): global-region list price. Cache write is free
# until 2027-01-12, then $3.75/1M (implicit cache reports none per request).
GEMINI_4_NEON_PHASES: list[dict[str, float | str]] = [
    {"from": "0001-01-01", "input": 3.0, "output": 15.0, "cache_read": 0.15, "cache_write": 0.0},
    {"from": "2027-01-12", "input": 3.0, "output": 15.0, "cache_read": 0.15, "cache_write": 3.75},
]

GOOSE_MODEL_RATES: dict[str, object] = {
    # Anthropic Claude
    "claude-opus-5-5":   {"input": 4.0, "output": 20.0, "cache_read": 0.20, "cache_write": 5.0},
    "claude-opus-5":     {"input": 5.0, "output": 25.0, "cache_read": 0.50, "cache_write": 6.25},
    "claude-opus-4-7":   {"input": 5.0, "output": 25.0, "cache_read": 0.50, "cache_write": 6.25},
    "claude-opus-4-8":   {"input": 5.0, "output": 25.0, "cache_read": 0.50, "cache_write": 6.25},
    "claude-opus-4-6":   {"input": 5.0, "output": 25.0, "cache_read": 0.50, "cache_write": 6.25},
    "claude-sonnet-5-5": {"input": 2.0, "output": 10.0, "cache_read": 0.10, "cache_write": 2.5},
    "claude-sonnet-5":   {"input": 3.0, "output": 15.0, "cache_read": 0.30, "cache_write": 3.75},
    "claude-sonnet-4-6": {"input": 3.0, "output": 15.0, "cache_read": 0.30, "cache_write": 3.75},
    # claude-haiku-5-5: standard Anthropic list price (below 100k context tier: 0.10/0.50, cache 0.01/0.125)
    # matching pkgs/oc-cost/oc_cost.py
    "claude-haiku-5-5":  {"input": 0.10, "output": 0.50, "cache_read": 0.01, "cache_write": 0.125},
    "claude-fable-5":    {"input": 10.0, "output": 50.0, "cache_read": 1.00, "cache_write": 12.5},
    # Google Gemini
    "gemini-3.5-flash":  {"input": 1.5, "output": 9.0, "cache_read": 0.15, "cache_write": 1.5},
    "gemini-3.6-flash":  GEMINI_FLASH_PHASES,
    "gemini-3.7-flash":  GEMINI_FLASH_PHASES,
    "gemini-3.8-flash":  GEMINI_FLASH_PHASES,
    "gemini-4-argon":    GEMINI_4_ARGON_PHASES,
    "gemini-4-hydrogen": GEMINI_4_HYDROGEN_PHASES,
    "gemini-4-neon":     GEMINI_4_NEON_PHASES,
    # OpenAI / codex-lb subscription models (users/dev/opencode-config.nix lines 850-884)
    "gpt-6-astra":       {"input": 10.0, "output": 50.0, "cache_read": 1.00, "cache_write": 12.5},
    "gpt-6.1-sol":       {"input": 2.0, "output": 10.0, "cache_read": 0.10, "cache_write": 2.5},
    "gpt-6-luna":        {"input": 0.10, "output": 0.50, "cache_read": 0.01, "cache_write": 0.125},
    "gpt-5.6-sol":       {"input": 4.0, "output": 20.0, "cache_read": 0.40, "cache_write": 5.0},
    "gpt-5.6-terra":     {"input": 2.0, "output": 12.0, "cache_read": 0.20, "cache_write": 2.5},
    "gpt-5.6-luna":      {"input": 0.20, "output": 1.20, "cache_read": 0.02, "cache_write": 0.25},
}


def goose_rate_for(model: str | None, day: str | None = None) -> dict[str, float] | None:
    if not model:
        return None
    base = model.split("@", 1)[0]
    entry = None
    if base in GOOSE_MODEL_RATES:
        entry = GOOSE_MODEL_RATES[base]
    elif "/" in base and base.split("/", 1)[1] in GOOSE_MODEL_RATES:
        entry = GOOSE_MODEL_RATES[base.split("/", 1)[1]]
    else:
        best: str | None = None
        for key in GOOSE_MODEL_RATES:
            if base.startswith(key):
                if best is None or len(key) > len(best):
                    best = key
            elif "/" in base and base.split("/", 1)[1].startswith(key):
                if best is None or len(key) > len(best):
                    best = key
        if best:
            entry = GOOSE_MODEL_RATES[best]
    if entry is None:
        return None
    if isinstance(entry, list):
        target = day or datetime.date.today().isoformat()
        cur = entry[0]
        for phase in entry:
            if phase.get("from", "") <= target:
                cur = phase
            else:
                break
        return cur
    if isinstance(entry, dict):
        return entry
    return None


def compute_goose_cost(
    model: str | None,
    input_tokens: int | None,
    output_tokens: int | None,
    cache_read_tokens: int | None,
    cache_write_tokens: int | None,
    ledger_cost: float | None,
    day: str | None = None,
) -> tuple[float, bool]:
    """Returns (cost, is_unpriced).

    If ledger_cost is present (not None), it is used directly.
    Otherwise, computes cost using rate table and goose cache semantics:
    goose input_tokens includes cache_read and cache_write, so
    uncached_input = max(0, input_tokens - cache_read - cache_write).
    If model has no known rate, returns (0.0, True).
    """
    if ledger_cost is not None:
        return float(ledger_cost), False
    rate = goose_rate_for(model, day=day)
    if rate is None:
        return 0.0, True
    cread = cache_read_tokens or 0
    cwrite = cache_write_tokens or 0
    inp = input_tokens or 0
    uncached_input = max(0, inp - cread - cwrite)
    out = output_tokens or 0
    cost = (
        uncached_input * rate["input"]
        + out * rate["output"]
        + cread * rate["cache_read"]
        + cwrite * rate["cache_write"]
    ) / 1_000_000.0
    return cost, False


# Providers whose spend cfp actually meters. BOTH of the two cfp oracles --
# the coverage/drift footer and the $195 cap-hit headline -- divide by, or
# threshold against, a cfp figure that covers Claude and nothing else. A dollar
# from any other provider in those numerators is comparing two different
# universes: it inflates coverage and manufactures a drift warning that reads
# as a pricing bug in the chart.
#
# This was unobservable until 2026-09-17, because every non-Claude model
# recorded $0 (opencode-config.nix zeroed the codex-lb catalog). Pricing those
# models made the missing filter reachable, not newly wrong -- the design has
# said "Σ stored cost for Claude providers" since
# docs/plans/2026-09-08-oc-tags-design.md:96; only the code disagreed.
#
# `anthropic` is listed as well as the Vertex flavour so that a host which ever
# puts cfp in front of first-party Claude counts it. No host does today: cfp
# fronts `google-vertex-anthropic` only, and devbox has no cfp at all (it uses
# teamclaude), so on devbox cfp_spend_by_day returns empty and the two oracles
# never render in the first place. Listing it costs nothing and removes a
# silent-undercount trap if that changes.
CLAUDE_PROVIDERS = frozenset({"anthropic", "google-vertex-anthropic"})

# list-price $ (opus-5-5 rates) per Claude Max 20x account-week, calibrated
# 2026-11-23 in docs/research/2026-11-23-claude-max-quota-budget.md; refit by
# workstation-ynoq.2. Divisor for `report --account-weeks`.
ACCOUNT_WEEK_USD = 1520.0

# opus-5-5 list rates, $ per Mtok. The account-week divisor above was fitted
# against TOKENS priced at these rates, so `--account-weeks` prices tokens with
# them rather than reusing each row's own $ (a sonnet row's $ is not
# comparable). Keep in step with GOOSE_MODEL_RATES["claude-opus-5-5"].
OPUS_5_5_LIST_PER_MTOK = {"input": 4.0, "cache_read": 0.20, "cache_write": 5.0, "output": 20.0}


def opus_list_cost(uncached_in, out, cache_read, cache_write) -> float:
    r = OPUS_5_5_LIST_PER_MTOK
    return (
        (uncached_in or 0) * r["input"]
        + (out or 0) * r["output"]
        + (cache_read or 0) * r["cache_read"]
        + (cache_write or 0) * r["cache_write"]
    ) / 1_000_000


def parse_providers(raw: str | None) -> frozenset[str] | None:
    """Parse a `--provider a,b` value. None means "no filter"; an empty list
    is an error rather than a filter that silently matches nothing."""
    if raw is None:
        return None
    out = frozenset(p.strip() for p in raw.split(",") if p.strip())
    if not out:
        raise ValueError("--provider needs at least one provider id")
    return out


@dataclass
class Window:
    since_ms: int
    until_ms: int
    since_dt: datetime.datetime
    until_dt: datetime.datetime
    today_start: datetime.datetime
    since_str: str
    until_str: str
    now_ms: int


@dataclass
class Aggregate:
    series: dict = field(default_factory=lambda: collections.defaultdict(dict))
    totals: dict = field(default_factory=dict)
    buckets: list = field(default_factory=list)
    sources: dict = field(default_factory=dict)   # tag -> 'manual' | 'auto'
    unpriced: dict = field(default_factory=dict)  # model -> {messages, tokens}
    partial_bucket: str | None = None
    root_totals: dict = field(default_factory=dict)   # root_id -> float
    root_meta: dict = field(default_factory=dict)     # root_id -> {title, directory, tag, source}
    window: Window | None = None
    cap_hits: dict[str, str] = field(default_factory=dict)  # day -> "HH:MM"
    # Per-ET-day list price for CLAUDE providers only. Separate from `series`
    # because the two answer different questions: `series` is the chart (every
    # provider), while this is the only thing comparable to cfp's
    # notionalVertexCost, which covers Claude alone. See CLAUDE_PROVIDERS.
    claude_day: dict[str, float] = field(default_factory=dict)
    warnings: list[str] = field(default_factory=list)
    em_proxy_errors: int = 0
    em_freshness: str | None = None
    em_ledger_dir_exists: bool = False
    em_missing_msg: str | None = None
    # tag -> tokens priced at opus-5-5 list (the `--account-weeks` numerator).
    # Filled for opencode, goose and cfp rows; the lgtm/EM ledgers do not feed it.
    acct_usd: dict[str, float] = field(default_factory=dict)
    # Earliest timestamp the source actually has (cfp events retention); None
    # when the source is not retention-limited.
    data_start_ms: int | None = None


def connect_ro(db_path: str) -> sqlite3.Connection:
    """Read-only connection to opencode.db.

    NEVER immutable=1: WAL needs a writable -shm, which exists while any serve
    runs. busy_timeout because ~15 serves write concurrently.
    """
    conn = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True)
    conn.execute("PRAGMA busy_timeout=5000")
    return conn


def aggregate(
    db_path: str,
    since_ms: int,
    until_ms: int,
    bucket: str,
    session_tags: dict[str, str],
    now_ms: int | None = None,
    goose_db_path: str | None = None,
    lgtm_ledger_path: str | None = None,
    em_ledger_path: str | None = None,
    providers: frozenset[str] | None = None,
) -> Aggregate:
    """`providers`, when given, keeps only opencode rows whose message
    `providerID` is in it and goose rows whose session `provider_name` is in
    it. The lgtm and EM ledgers carry no provider field, so they are left out
    entirely rather than guessed at."""
    agg = Aggregate()
    now_epoch_ms = now_ms if now_ms is not None else int(time.time() * 1000)
    rows = []
    parents: dict[str, str | None] = {}
    dirs: dict[str, str | None] = {}
    titles: dict[str, str | None] = {}

    if os.path.exists(db_path):
        conn = connect_ro(db_path)
        conn.execute("BEGIN")
        try:
            s_rows = conn.execute("SELECT id, parent_id, directory, title FROM session").fetchall()
            parents = {r[0]: r[1] for r in s_rows}
            dirs = {r[0]: r[2] for r in s_rows}
            titles = {r[0]: r[3] for r in s_rows}

            rows = conn.execute(
                """
                SELECT session_id,
                       time_created,
                       json_extract(data, '$.cost'),
                       json_extract(data, '$.modelID'),
                       json_extract(data, '$.providerID'),
                       json_extract(data, '$.tokens.total'),
                       json_extract(data, '$.tokens.input'),
                       json_extract(data, '$.tokens.output'),
                       json_extract(data, '$.tokens.cache.read'),
                       json_extract(data, '$.tokens.cache.write')
                  FROM message
                 WHERE time_created >= ? AND time_created < ?
                   AND json_extract(data, '$.role') = 'assistant'
                 ORDER BY time_created ASC
                """,
                (since_ms, until_ms),
            ).fetchall()
        finally:
            try:
                conn.rollback()
            finally:
                conn.close()

    g_s_rows = []
    g_ledger_rows = []
    if goose_db_path and os.path.exists(goose_db_path):
        try:
            g_conn = connect_ro(goose_db_path)
            g_conn.execute("BEGIN")
            try:
                since_s = since_ms // 1000
                until_s = (until_ms + 999) // 1000
                g_ledger_rows = g_conn.execute(
                    """
                    SELECT session_id,
                           created_timestamp,
                           model,
                           input_tokens,
                           output_tokens,
                           total_tokens,
                           cache_read_tokens,
                           cache_write_tokens,
                           cost,
                           cost_source
                      FROM usage_ledger
                     WHERE created_timestamp >= ? AND created_timestamp < ?
                     ORDER BY created_timestamp ASC
                    """,
                    (since_s, until_s),
                ).fetchall()

                if g_ledger_rows:
                    g_s_rows = g_conn.execute(
                        """
                        WITH RECURSIVE needed_sessions(id) AS (
                            SELECT DISTINCT session_id FROM usage_ledger
                             WHERE created_timestamp >= ? AND created_timestamp < ?
                            UNION
                            SELECT s.parent_session_id FROM sessions s
                            JOIN needed_sessions n ON s.id = n.id
                            WHERE s.parent_session_id IS NOT NULL
                        )
                        SELECT s.id, s.parent_session_id, s.working_dir, s.name, s.session_type,
                               json_extract(s.recipe_json, '$.title'), s.provider_name
                          FROM sessions s
                          JOIN needed_sessions n ON s.id = n.id
                        """,
                        (since_s, until_s),
                    ).fetchall()
            finally:
                try:
                    g_conn.rollback()
                finally:
                    g_conn.close()
        except Exception as e:
            agg.warnings.append(f"goose usage not counted: {e}")
            g_s_rows = []
            g_ledger_rows = []

    tag_cache: dict[str, tuple[str, str]] = {}
    per_bucket = collections.defaultdict(lambda: collections.defaultdict(float))
    day_accum: dict[str, float] = collections.defaultdict(float)
    newest_row_ms = 0

    for sid, ts, cost, model, provider, total_tok, tin, tout, cread, cwrite in rows:
        cost = cost or 0.0
        dt = datetime.datetime.fromtimestamp(ts / 1000, ET)
        day_str = dt.strftime("%Y-%m-%d")
        # Claude-only running total: the cap is a cfp BILLING cap, so dollars
        # it cannot bill must not advance the estimated hit time, and the
        # coverage/drift oracles need the same denominator-matching subset.
        if provider in CLAUDE_PROVIDERS:
            day_accum[day_str] += cost
            agg.claude_day[day_str] = agg.claude_day.get(day_str, 0.0) + cost
            if day_accum[day_str] >= 195.0 and day_str not in agg.cap_hits:
                agg.cap_hits[day_str] = dt.strftime("%H:%M")
        # After the claude_day/cap block above, on purpose: those are compared
        # with cfp's all-provider totals (the serve chart's coverage, drift and
        # cap marker), so a provider filter must not shrink them.
        if providers is not None and provider not in providers:
            continue
        root = root_of(sid, parents)
        if root not in tag_cache:
            tag, source = effective_tag(
                root, dirs.get(root), session_tag_map=session_tags
            )
            tag_cache[root] = (tag, source)
            agg.root_meta[root] = {
                "title": titles.get(root),
                "directory": dirs.get(root),
                "tag": tag,
                "source": source,
            }
        tag, source = tag_cache[root]
        agg.sources[tag] = source

        key = bucket_key(ts, bucket)
        newest_row_ms = max(newest_row_ms, ts)
        per_bucket[tag][key] += cost
        agg.root_totals[root] = agg.root_totals.get(root, 0.0) + cost
        agg.acct_usd[tag] = agg.acct_usd.get(tag, 0.0) + opus_list_cost(tin, tout, cread, cwrite)

        if total_tok is not None:
            toks = int(total_tok)
        else:
            toks = int((tin or 0) + (tout or 0) + (cread or 0) + (cwrite or 0))

        # A model with no recorded price must be LOUD. Rendering it as $0
        # would silently under-report on exactly the day a new model ships.
        if cost == 0 and toks > 0:
            model_key = model or "unknown"
            u = agg.unpriced.setdefault(model_key, {"messages": 0, "tokens": 0})
            u["messages"] += 1
            u["tokens"] += toks

    if g_ledger_rows:
        g_parents = {r[0]: r[1] for r in g_s_rows}
        g_dirs = {r[0]: r[2] for r in g_s_rows}
        g_names = {r[0]: r[3] for r in g_s_rows}
        g_types = {r[0]: r[4] for r in g_s_rows}
        g_titles = {r[0]: r[5] for r in g_s_rows}
        g_providers = {r[0]: r[6] for r in g_s_rows}

        for sid, created_ts, model, in_tok, out_tok, total_tok, cread_tok, cwrite_tok, ledger_cost, cost_source in g_ledger_rows:
            ts = created_ts * 1000
            if ts < since_ms or ts >= until_ms:
                continue
            if providers is not None and g_providers.get(sid) not in providers:
                continue

            root_id = root_of(sid, g_parents)
            root = f"goose:{root_id}"

            if root not in tag_cache:
                if root in session_tags:
                    tag = session_tags[root]
                    source = "manual"
                else:
                    r_title = g_titles.get(root_id)
                    r_name = g_names.get(root_id)
                    r_type = g_types.get(root_id)
                    tag = goose_auto_key(recipe_title=r_title, name=r_name, session_type=r_type)
                    source = "auto"
                tag_cache[root] = (tag, source)

                r_title = g_titles.get(root_id) or g_names.get(root_id) or g_types.get(root_id) or ""
                agg.root_meta[root] = {
                    "title": r_title,
                    "directory": g_dirs.get(root_id),
                    "tag": tag,
                    "source": source,
                }

            tag, source = tag_cache[root]
            agg.sources[tag] = source

            dt = datetime.datetime.fromtimestamp(ts / 1000, ET)
            day_str = dt.strftime("%Y-%m-%d")

            cost, is_unpriced = compute_goose_cost(
                model=model,
                input_tokens=in_tok,
                output_tokens=out_tok,
                cache_read_tokens=cread_tok,
                cache_write_tokens=cwrite_tok,
                ledger_cost=ledger_cost,
                day=day_str,
            )

            cread = cread_tok or 0
            cwrite = cwrite_tok or 0
            inp = in_tok or 0
            uncached_in = max(0, inp - cread - cwrite)
            tout = out_tok or 0
            toks = int(uncached_in + tout + cread + cwrite)

            if cost == 0 and toks > 0 and is_unpriced:
                model_key = model or "unknown"
                u = agg.unpriced.setdefault(model_key, {"messages": 0, "tokens": 0})
                u["messages"] += 1
                u["tokens"] += toks

            key = bucket_key(ts, bucket)
            newest_row_ms = max(newest_row_ms, ts)
            per_bucket[tag][key] += cost
            agg.root_totals[root] = agg.root_totals.get(root, 0.0) + cost
            agg.acct_usd[tag] = agg.acct_usd.get(tag, 0.0) + opus_list_cost(uncached_in, tout, cread, cwrite)

    for root, tag, source, title, ts, cost, unpriced_model, toks in (
        () if providers is not None else
        read_lgtm_ledger(lgtm_ledger_path, since_ms, until_ms, session_tags, agg.warnings)
    ):
        if root not in agg.root_meta:
            agg.root_meta[root] = {"title": title, "directory": None, "tag": tag, "source": source}
        agg.sources[tag] = source
        if unpriced_model is not None:
            u = agg.unpriced.setdefault(unpriced_model, {"messages": 0, "tokens": 0})
            u["messages"] += 1
            u["tokens"] += toks
        key = bucket_key(ts, bucket)
        newest_row_ms = max(newest_row_ms, ts)
        per_bucket[tag][key] += cost
        agg.root_totals[root] = agg.root_totals.get(root, 0.0) + cost

    if em_ledger_path is None:
        em_ledger_path = os.environ.get("OC_TAGS_EM_LEDGER_DIR", DEFAULT_EM_LEDGER_DIR)
    if providers is not None:
        pass  # EM rows carry no provider field; see the docstring.
    elif em_ledger_path and os.path.isdir(em_ledger_path):
        agg.em_ledger_dir_exists = True
        agg.em_freshness = format_em_freshness(
            em_ledger_port_freshness(em_ledger_path),
            now_ms=now_epoch_ms,
        )
        for root, tag, source, title, ts, cost, unpriced_model, toks, outcome in read_em_ledger(
            em_ledger_path, since_ms, until_ms, session_tags, agg.warnings
        ):
            if root not in agg.root_meta:
                agg.root_meta[root] = {"title": title, "directory": None, "tag": tag, "source": source}
            agg.sources[tag] = source
            if outcome == "proxy_error":
                agg.em_proxy_errors += 1
            if unpriced_model is not None:
                u = agg.unpriced.setdefault(unpriced_model, {"messages": 0, "tokens": 0})
                u["messages"] += 1
                u["tokens"] += toks
            key = bucket_key(ts, bucket)
            newest_row_ms = max(newest_row_ms, ts)
            per_bucket[tag][key] += cost
            agg.root_totals[root] = agg.root_totals.get(root, 0.0) + cost
    elif os.environ.get("OC_TAGS_EM_LEDGER_EXPECTED") == "1":
        agg.em_missing_msg = f"EM ledger: {em_ledger_path} missing"

    # Enumerate THROUGH the newest observed row, not merely up to now, so a
    # message timestamped ahead of now still has a slot. Unioning its key in
    # instead would leave the intervening buckets missing and punch a gap in
    # the axis -- the very bug this replaces. Extending the range fills them.
    agg.buckets = enumerate_buckets(
        since_ms, until_ms, bucket, max(now_epoch_ms, newest_row_ms)
    )
    agg.series = {t: dict(b) for t, b in per_bucket.items()}
    # Deterministically ordered, descending by dollars; tie-break alphabetically by tag
    agg.totals = dict(
        sorted(
            ((t, sum(b.values())) for t, b in agg.series.items()),
            key=lambda item: (-item[1], item[0]),
        )
    )
    # In-flight turns carry no cost until they complete, so the bucket holding
    # `now` always under-reads and must be labelled while it is in flight.
    #
    # Membership rather than "is the last bucket": buckets are now enumerated
    # from the window, and the union above can append a clock-skewed future
    # bucket past the current one. `current in buckets` is true exactly when
    # now falls inside the window, which is the condition actually meant.
    current_bucket = bucket_key(now_epoch_ms, bucket)
    agg.partial_bucket = current_bucket if current_bucket in agg.buckets else None
    return agg


def _iso_to_ms(val) -> int | None:
    if not isinstance(val, str) or not val:
        return None
    try:
        dt = datetime.datetime.fromisoformat(val.replace("Z", "+00:00"))
    except ValueError:
        return None
    if dt.tzinfo is None:
        return None
    return int(dt.timestamp() * 1000)


def iter_lgtm_ledger(
    path: str | None,
    since_ms: int,
    until_ms: int,
    session_tags: dict[str, str],
    warnings: list[str],
):
    """Yield (root, tag, source, title, ts_ms, cost, unpriced_model|None, tokens,
    model, uncached_in, out_tok, cread, cwrite) for each in-window row of
    lgtm's goose spend ledger.

    Contract (lgtm src/gooseUsageLedger.ts): one JSON object per line, deduped
    on `key` (first wins: two lgtm processes may race to append the same turn,
    and the per-pass mirror backfills old rows late, so file order is NOT time
    order); `at` is when the spend happened; `costUsd` is lgtm's figure.

    Not double-counted with anything else read here: each goose review/gather
    run has its own GOOSE_PATH_ROOT, so none of it is in goose-serve's
    sessions.db, and the opencode-backed review/gather sessions lgtm still
    runs live in opencode.db and never write this ledger.

    Root ids are `lgtm-goose:<session>` (review) and
    `lgtm-goose:gather:<repo>#<pr>` (gather), tagged `lgtm-runs` unless
    tags.db says otherwise.

    None of it enters claude_day, matching goose-serve's spend. That is a
    known undercount, not a rule: goose traffic does go through cfp, so the
    coverage/cap numerators miss it. Fixing it needs goose-serve and this
    ledger together, time-sorted for cap_hits (workstation-9ep3).
    """
    if not path or not os.path.exists(path):
        return
    try:
        # errors="replace": a torn multibyte tail must not raise out of aggregate.
        with open(path, "r", encoding="utf-8", errors="replace") as fh:
            raw_lines = fh.readlines()
    except OSError as e:
        warnings.append(f"lgtm goose ledger not counted: {e}")
        return
    # The ledger is the ONLY record of this spend (lgtm reaps the review roots),
    # so a keyed row this reader cannot use -- an lgtm schema change -- must be
    # loud, the way "goose usage not counted" is. Keyless torn lines stay quiet.
    rejected = 0
    seen: set[str] = set()
    for line in raw_lines:
        line = line.strip()
        if not line:
            continue
        try:
            row = json.loads(line)
        except ValueError:
            continue  # torn or malformed line
        if not isinstance(row, dict):
            continue
        key = row.get("key")
        if not isinstance(key, str) or key in seen:
            continue
        seen.add(key)
        if row.get("v") != 1:
            rejected += 1
            continue
        ts = _iso_to_ms(row.get("at"))
        if ts is None:
            rejected += 1
            continue
        if ts < since_ms or ts >= until_ms:
            continue
        kind = row.get("kind")
        repo = row.get("repo") if isinstance(row.get("repo"), str) else "unknown"
        pr = row.get("pr")
        if kind == "review" and isinstance(row.get("session"), str):
            root = f"lgtm-goose:{row['session']}"
            title = f"{repo}#{pr} (goose review)"
        elif kind == "gather":
            root = f"lgtm-goose:gather:{repo}#{pr}"
            title = f"{repo}#{pr} (goose gather)"
        else:
            rejected += 1
            continue
        if root in session_tags:
            tag, source = session_tags[root], "manual"
        else:
            tag, source = LGTM_LEDGER_TAG, "manual"

        def _num(name):
            v = row.get(name)
            return v if isinstance(v, (int, float)) and not isinstance(v, bool) else None

        cost = _num("costUsd") or 0.0
        in_tok = int(_num("inputTokens") or 0)
        out_tok = int(_num("outputTokens") or 0)
        cread = _num("cacheReadTokens")
        cwrite = _num("cacheWriteTokens")
        model = row.get("model") if isinstance(row.get("model"), str) else None
        # inputTokens includes cache reads/writes (goose semantics).
        toks = in_tok + out_tok
        unpriced_model = None
        if cost <= 0 and toks > 0:
            # Reprice only when the cache split is known; pricing a review
            # turn's cache-inclusive input as uncached would overstate it.
            priced = False
            if model and cread is not None and cwrite is not None:
                day = datetime.datetime.fromtimestamp(ts / 1000, ET).strftime("%Y-%m-%d")
                c, is_unpriced = compute_goose_cost(model, in_tok, out_tok, int(cread), int(cwrite), None, day=day)
                if not is_unpriced:
                    cost, priced = c, True
            if not priced:
                cost = 0.0
                unpriced_model = model or "unknown"
        cread_i = int(cread) if cread is not None else 0
        cwrite_i = int(cwrite) if cwrite is not None else 0
        uncached_in = max(0, in_tok - cread_i - cwrite_i)
        yield root, tag, source, title, ts, float(cost), unpriced_model, toks, model, uncached_in, out_tok, cread_i, cwrite_i
    if rejected:
        warnings.append(
            f"lgtm goose ledger: {rejected} row(s) not counted (unknown schema, kind, or timestamp) in {path}"
        )


def read_lgtm_ledger(
    path: str | None,
    since_ms: int,
    until_ms: int,
    session_tags: dict[str, str],
    warnings: list[str],
):
    """Yield (root, tag, source, title, ts_ms, cost, unpriced_model|None, tokens)
    for each in-window row of lgtm's goose spend ledger."""
    for row in iter_lgtm_ledger(path, since_ms, until_ms, session_tags, warnings):
        yield row[:8]


def em_monthly_shards(directory: str, since_ms: int, until_ms: int) -> list[str]:
    """Return paths of monthly shards in `directory` touched by [since_ms, until_ms)."""
    if not directory or not os.path.isdir(directory):
        return []
    dt_since = datetime.datetime.fromtimestamp(since_ms / 1000, datetime.timezone.utc)
    dt_until = datetime.datetime.fromtimestamp(max(since_ms, until_ms - 1) / 1000, datetime.timezone.utc)
    cur_y = dt_since.year
    cur_m = dt_since.month
    end_y = dt_until.year
    end_m = dt_until.month
    shards = []
    while (cur_y < end_y) or (cur_y == end_y and cur_m <= end_m):
        fname = f"spend-{cur_y:04d}-{cur_m:02d}.jsonl"
        shards.append(os.path.join(directory, fname))
        cur_m += 1
        if cur_m > 12:
            cur_m = 1
            cur_y += 1
    return shards


def iter_em_ledger(
    ledger_dir: str | None,
    since_ms: int,
    until_ms: int,
    session_tags: dict[str, str],
    warnings: list[str],
):
    """Yield (root, tag, source, title, ts, cost, unpriced_model, toks, outcome,
    model, inp, out, cread, cwrite, port) for each in-window row of the
    eternal-machinery spend ledger.

    Streams line by line over only monthly shards the window touches.
    """
    if not ledger_dir or not os.path.isdir(ledger_dir):
        return
    shards = em_monthly_shards(ledger_dir, since_ms, until_ms)
    rejected = 0
    seen: set[str] = set()

    def _num(row, name):
        v = row.get(name)
        return v if isinstance(v, (int, float)) and not isinstance(v, bool) else 0

    for shard_path in shards:
        if not os.path.exists(shard_path):
            continue
        try:
            with open(shard_path, "r", encoding="utf-8", errors="replace") as fh:
                for line in fh:
                    line = line.strip()
                    if not line:
                        continue
                    try:
                        row = json.loads(line)
                    except ValueError:
                        rejected += 1
                        continue
                    if not isinstance(row, dict):
                        rejected += 1
                        continue
                    if row.get("v") != 1:
                        rejected += 1
                        continue
                    at_val = row.get("at")
                    ts = _iso_to_ms(at_val)
                    if ts is None:
                        rejected += 1
                        continue
                    key = row.get("key")
                    if not isinstance(key, str) or not key:
                        rejected += 1
                        continue
                    if key in seen:
                        continue
                    seen.add(key)
                    if ts < since_ms or ts >= until_ms:
                        continue
                    spend = row.get("spend")
                    if not isinstance(spend, str) or not spend:
                        rejected += 1
                        continue
                    root = f"em:{spend}"
                    if spend.startswith("agents/"):
                        name = spend[len("agents/"):]
                        default_tag = f"em-agents:{name}"
                    elif spend.startswith("bench/"):
                        name = spend[len("bench/"):]
                        default_tag = f"em-bench:{name}"
                    else:
                        default_tag = f"em:{spend}"
                    if root in session_tags:
                        tag = session_tags[root]
                    else:
                        tag = default_tag
                    source = "manual"
                    title = f"em:{spend}"

                    inp = int(_num(row, "input"))
                    out = int(_num(row, "output"))
                    cread = int(_num(row, "cache_read"))
                    cwrite = int(_num(row, "cache_write"))
                    toks = inp + out + cread + cwrite
                    outcome = row.get("outcome") if isinstance(row.get("outcome"), str) else None
                    model = row.get("model") if isinstance(row.get("model"), str) else None
                    port_raw = row.get("port")
                    port = int(port_raw) if isinstance(port_raw, int) and not isinstance(port_raw, bool) else None

                    cost = 0.0
                    unpriced_model = None
                    if toks > 0:
                        inclusive_inp = inp + cread + cwrite
                        day = datetime.datetime.fromtimestamp(ts / 1000, ET).strftime("%Y-%m-%d")
                        c, is_unpriced = compute_goose_cost(model, inclusive_inp, out, cread, cwrite, None, day=day)
                        if is_unpriced:
                            cost = 0.0
                            unpriced_model = model or "unknown"
                        else:
                            cost = c
                    else:
                        cost = 0.0
                        unpriced_model = None

                    yield root, tag, source, title, ts, float(cost), unpriced_model, toks, outcome, model, inp, out, cread, cwrite, port
        except OSError as e:
            warnings.append(f"EM spend ledger unreadable: {e}")
    if rejected:
        warnings.append(
            f"EM spend ledger: {rejected} row(s) not counted (invalid JSON, schema, or timestamp) in {ledger_dir}"
        )


def read_em_ledger(
    ledger_dir: str | None,
    since_ms: int,
    until_ms: int,
    session_tags: dict[str, str],
    warnings: list[str],
):
    """Yield (root, tag, source, title, ts, cost, unpriced_model, toks, outcome)
    for each in-window row of the eternal-machinery spend ledger."""
    for row in iter_em_ledger(ledger_dir, since_ms, until_ms, session_tags, warnings):
        yield row[:9]


def em_ledger_port_freshness(ledger_dir: str) -> dict[int, int]:
    """Find the latest timestamp per port across at most 2 newest shards in `ledger_dir`."""
    if not ledger_dir or not os.path.isdir(ledger_dir):
        return {}
    port_latest: dict[int, int] = {}
    try:
        entries = os.listdir(ledger_dir)
    except OSError:
        return {}
    shard_files = sorted(
        [f for f in entries if f.startswith("spend-") and f.endswith(".jsonl")],
        reverse=True,
    )
    for idx, fname in enumerate(shard_files[:2]):
        if idx > 0 and {4318, 4319}.issubset(port_latest.keys()):
            break
        path = os.path.join(ledger_dir, fname)
        try:
            with open(path, "r", encoding="utf-8", errors="replace") as fh:
                for line in fh:
                    line = line.strip()
                    if not line:
                        continue
                    try:
                        row = json.loads(line)
                    except ValueError:
                        continue
                    if not isinstance(row, dict) or row.get("v") != 1:
                        continue
                    port = row.get("port")
                    if not isinstance(port, int):
                        continue
                    if idx > 0 and port in port_latest:
                        continue
                    ts = _iso_to_ms(row.get("at"))
                    if ts is None:
                        continue
                    if port not in port_latest or ts > port_latest[port]:
                        port_latest[port] = ts
        except OSError:
            continue
    return port_latest


def format_em_freshness(port_latest: dict[int, int], now_ms: int) -> str:
    """Format per-port freshness as 'EM ledger: last row 2h ago (:4318), 5d ago (:4319)'."""
    if not port_latest:
        return "EM ledger: no rows"
    parts = []
    for port in sorted(port_latest.keys()):
        diff_s = max(0, int((now_ms - port_latest[port]) / 1000))
        if diff_s < 60:
            ago = f"{diff_s}s ago"
        elif diff_s < 3600:
            ago = f"{diff_s // 60}m ago"
        elif diff_s < 86400:
            ago = f"{diff_s // 3600}h ago"
        else:
            ago = f"{diff_s // 86400}d ago"
        parts.append(f"{ago} (:{port})")
    return f"EM ledger: last row {', '.join(parts)}"


def fold_aggregate(agg: Aggregate, fold_prefixes: list[str] | tuple[str, ...]) -> Aggregate:
    """Fold tags matching <prefix>:<x> into a single band named <prefix> before ranking."""
    if not fold_prefixes:
        return agg
    prefixes = [p.strip() for p in fold_prefixes if p.strip()]
    if not prefixes:
        return agg

    new_totals = dict(agg.totals)
    new_series = {t: dict(s) for t, s in agg.series.items()}
    new_sources = dict(agg.sources)
    new_acct = dict(agg.acct_usd)

    for prefix in prefixes:
        pattern = f"{prefix}:"
        matching_tags = [t for t in new_totals if t.startswith(pattern)]
        if not matching_tags:
            continue
        folded_total = sum(new_totals[t] for t in matching_tags) + new_totals.get(prefix, 0.0)
        folded_bucket_series = {}
        for b in agg.buckets:
            val = sum(new_series[t].get(b, 0.0) for t in matching_tags) + new_series.get(prefix, {}).get(b, 0.0)
            folded_bucket_series[b] = val
        new_acct[prefix] = sum(new_acct.pop(t, 0.0) for t in matching_tags) + new_acct.get(prefix, 0.0)
        folded_source = "manual" if any(new_sources.get(t) == "manual" for t in matching_tags) or new_sources.get(prefix) == "manual" else "auto"

        for t in matching_tags:
            new_totals.pop(t, None)
            new_series.pop(t, None)
            new_sources.pop(t, None)

        new_totals[prefix] = folded_total
        new_series[prefix] = folded_bucket_series
        new_sources[prefix] = folded_source

    sorted_totals = dict(
        sorted(new_totals.items(), key=lambda item: (-item[1], item[0]))
    )

    import copy
    new_agg = copy.copy(agg)
    new_agg.totals = sorted_totals
    new_agg.series = new_series
    new_agg.sources = new_sources
    new_agg.acct_usd = new_acct
    return new_agg


def calculate_window(days: int, now_ms: int | None = None) -> Window:
    if now_ms is None:
        raw_now = os.environ.get("OC_TAGS_NOW_MS")
        now_ms = int(raw_now) if raw_now else int(time.time() * 1000)
    now_dt = datetime.datetime.fromtimestamp(now_ms / 1000, ET)
    today_start = datetime.datetime(now_dt.year, now_dt.month, now_dt.day, tzinfo=ET)
    since_dt = today_start - datetime.timedelta(days=days)
    until_dt = today_start + datetime.timedelta(days=1)
    return Window(
        since_ms=int(since_dt.timestamp() * 1000),
        until_ms=int(until_dt.timestamp() * 1000),
        since_dt=since_dt,
        until_dt=until_dt,
        today_start=today_start,
        since_str=since_dt.strftime("%Y-%m-%d"),
        until_str=today_start.strftime("%Y-%m-%d"),
        now_ms=now_ms,
    )


def load_aggregate(
    db_path: str = DEFAULT_OPENCODE_DB,
    tags_db: str = DEFAULT_TAGS_DB,
    days: int = 14,
    bucket: str | None = None,
    now_ms: int | None = None,
    goose_db: str = DEFAULT_GOOSE_DB,
    lgtm_ledger: str | None = None,
    em_ledger_dir: str | None = None,
    providers: frozenset[str] | None = None,
) -> Aggregate:
    win = calculate_window(days, now_ms=now_ms)
    if lgtm_ledger is None:
        lgtm_ledger = DEFAULT_LGTM_LEDGER
    if em_ledger_dir is None:
        em_ledger_dir = os.environ.get("OC_TAGS_EM_LEDGER_DIR", DEFAULT_EM_LEDGER_DIR)
    s_tags = {}
    if os.path.exists(tags_db):
        with open_store(tags_db, readonly=True) as st:
            warn_retired_dir_tags(st)
            s_tags = session_tags(st)

    b = bucket if bucket is not None else choose_bucket(days)
    has_opencode = os.path.exists(db_path)
    has_goose = bool(goose_db and os.path.exists(goose_db))
    has_ledger = bool(lgtm_ledger and os.path.exists(lgtm_ledger))
    has_em_ledger = bool(em_ledger_dir and os.path.isdir(em_ledger_dir))
    if not has_opencode and not has_goose and not has_ledger and not has_em_ledger:
        agg = Aggregate()
        agg.window = win
        return agg

    agg = aggregate(
        db_path,
        since_ms=win.since_ms,
        until_ms=win.until_ms,
        bucket=b,
        session_tags=s_tags,
        now_ms=win.now_ms,
        goose_db_path=goose_db,
        lgtm_ledger_path=lgtm_ledger,
        em_ledger_path=em_ledger_dir,
        providers=providers,
    )
    agg.window = win
    return agg


CFP_DIR = "/var/lib/claude-failover-proxy"


def cfp_events_path(cfp_dir: str = CFP_DIR) -> str:
    return os.path.join(cfp_dir, "events.jsonl")


# goose session ids look like 20260908_3; opencode's are ses_<...>.
_GOOSE_SESSION_ID = re.compile(r"^\d{8}_\d+$")
CFP_UNROUTED_TAG = "cfp:unrouted"


def _iter_cfp_events(path: str):
    """Stream the JSON objects of a cfp events file, skipping blank and
    malformed lines. Streams because the file is large."""
    with open(path, "r", encoding="utf-8", errors="replace") as fh:
        for line in fh:
            line = line.strip()
            if not line:
                continue
            try:
                ev = json.loads(line)
            except ValueError:
                continue
            if isinstance(ev, dict):
                yield ev


def _is_num(v) -> bool:
    return isinstance(v, (int, float)) and not isinstance(v, bool)


# A goose-shaped cfp session id that goose-serve has no recent activity for may
# be one of lgtm's private-root goose runs, whose ids collide with goose-serve's
# (same YYYYMMDD_N scheme, separate sessions.db). The lgtm ledger records no
# goose session id (its `session` is lgtm's own `lgr-...` name), so the only
# link is time: an lgtm row within a day claims the request. goose-serve keeps
# it only when its own usage_ledger has a row within GOOSE_LEDGER_JOIN_MS.
GOOSE_LEDGER_JOIN_MS = 600_000
LGTM_JOIN_MS = 86_400_000
CFP_GOOSE_UNKNOWN_TAG = "cfp:goose-unknown"


class CfpSessionResolver:
    """Resolves cfp session IDs to (root, tag, source, title, directory) across
    opencode, goose-serve, and lgtm."""

    def __init__(
        self,
        *,
        session_ids: collections.abc.Iterable[str],
        db_path: str = DEFAULT_OPENCODE_DB,
        goose_db: str = DEFAULT_GOOSE_DB,
        session_tags: dict[str, str] | None = None,
        lgtm_ledger: str | None = None,
        since_ms: int = 0,
        until_ms: int = 0,
        warnings: list[str] | None = None,
    ):
        self._session_tags = session_tags if session_tags is not None else {}
        self._warnings = warnings if warnings is not None else []
        if lgtm_ledger is None:
            lgtm_ledger = DEFAULT_LGTM_LEDGER

        sids = set(session_ids)

        self._parents: dict[str, str | None] = {}
        self._dirs: dict[str, str | None] = {}
        self._titles: dict[str, str | None] = {}
        if any(isinstance(x, str) and x.startswith("ses_") for x in sids) and db_path and os.path.exists(db_path):
            conn = connect_ro(db_path)
            try:
                for sid, parent, directory, title in conn.execute(
                    "SELECT id, parent_id, directory, title FROM session"
                ):
                    self._parents[sid], self._dirs[sid], self._titles[sid] = parent, directory, title
            finally:
                conn.close()

        goose_sids = {x for x in sids if isinstance(x, str) and _GOOSE_SESSION_ID.match(x)}
        self._g_parents: dict[str, str | None] = {}
        self._g_meta: dict[str, tuple] = {}
        self._g_active: dict[str, list[int]] = {}  # goose-serve usage_ledger times (ms) per session
        self._lgtm_rows: list[tuple] = []          # (ts, root, tag, source, title), time-sorted
        if goose_sids:
            if goose_db and os.path.exists(goose_db):
                try:
                    g_conn = connect_ro(goose_db)
                    try:
                        for sid, parent, wdir, name, stype, rtitle in g_conn.execute(
                            "SELECT id, parent_session_id, working_dir, name, session_type, "
                            "json_extract(recipe_json, '$.title') FROM sessions"
                        ):
                            self._g_parents[sid] = parent
                            self._g_meta[sid] = (wdir, name, stype, rtitle)
                        for sid, created in g_conn.execute(
                            "SELECT session_id, created_timestamp FROM usage_ledger "
                            "WHERE created_timestamp >= ? AND created_timestamp < ?",
                            ((since_ms - GOOSE_LEDGER_JOIN_MS) // 1000,
                             (until_ms + GOOSE_LEDGER_JOIN_MS) // 1000 + 1),
                        ):
                            if sid in goose_sids:
                                self._g_active.setdefault(sid, []).append(int(created) * 1000)
                    finally:
                        g_conn.close()
                except Exception as e:
                    self._warnings.append(f"goose sessions not read for cfp join: {e}")
            for sid in self._g_active:
                self._g_active[sid].sort()
            self._lgtm_rows = sorted(
                (ts, root, tag, source, title)
                for root, tag, source, title, ts, *_rest in read_lgtm_ledger(
                    lgtm_ledger, since_ms - LGTM_JOIN_MS, until_ms + LGTM_JOIN_MS, self._session_tags, self._warnings
                )
            )

        self._lgtm_times = [r[0] for r in self._lgtm_rows]

    @staticmethod
    def _near(times: list[int], ts: int, tol: int) -> int | None:
        """Nearest element of sorted `times` within tol of ts, else None."""
        i = bisect.bisect_left(times, ts)
        best = None
        for j in (i - 1, i):
            if 0 <= j < len(times) and abs(times[j] - ts) <= tol:
                if best is None or abs(times[j] - ts) < abs(best - ts):
                    best = times[j]
        return best

    def in_goose_serve(self, sid: str | None) -> bool:
        return bool(sid is not None and sid in self._g_meta)

    def in_opencode(self, sid: str | None) -> bool:
        return bool(sid is not None and sid in self._parents)

    def goose_claim(self, sid: str | None, ts: int) -> tuple[str, str, str, str] | None:
        """The lgtm ledger row that claims a goose-shaped request at ts, or None.

        If sid is not goose-shaped, returns None.
        If sid is in goose-serve's sessions AND goose-serve's usage_ledger has a
        row within GOOSE_LEDGER_JOIN_MS of ts, no lgtm claim; else the nearest
        lgtm row within LGTM_JOIN_MS claims it.
        """
        if sid is None or not _GOOSE_SESSION_ID.match(sid):
            return None
        in_serve = self.in_goose_serve(sid)
        if in_serve and self._near(self._g_active.get(sid, []), ts, GOOSE_LEDGER_JOIN_MS) is not None:
            lgtm_ts = None  # goose-serve logged this request itself
        else:
            lgtm_ts = self._near(self._lgtm_times, ts, LGTM_JOIN_MS)
        if lgtm_ts is not None:
            _t, root, tag, source, title = self._lgtm_rows[self._lgtm_times.index(lgtm_ts)]
            return (root, tag, source, title)
        return None

    def resolve(self, sid: str | None, ts: int) -> tuple[str, str, str, str | None, str | None]:
        """Resolve a cfp session id at ts to (root, tag, source, title, directory)."""
        if sid is not None and sid.startswith("ses_"):
            root = root_of(sid, self._parents)
            tag, source = effective_tag(root, self._dirs.get(root), session_tag_map=self._session_tags)
            return (root, tag, source, self._titles.get(root), self._dirs.get(root))
        if sid is not None and _GOOSE_SESSION_ID.match(sid):
            claim = self.goose_claim(sid, ts)
            if claim is not None:
                root, tag, source, title = claim
                return (root, tag, source, title, None)
            if self.in_goose_serve(sid):
                root_id = root_of(sid, self._g_parents)
                root = f"goose:{root_id}"
                wdir, name, stype, rtitle = self._g_meta.get(root_id, (None, None, None, None))
                if root in self._session_tags:
                    tag, source = self._session_tags[root], "manual"
                else:
                    tag, source = goose_auto_key(recipe_title=rtitle, name=name, session_type=stype), "auto"
                return (root, tag, source, rtitle or name or stype or "", wdir)
            return (CFP_GOOSE_UNKNOWN_TAG, CFP_GOOSE_UNKNOWN_TAG, "manual",
                    "goose-shaped cfp session id in no known ledger", None)
        return (CFP_UNROUTED_TAG, CFP_UNROUTED_TAG, "manual",
                "cfp usage with no route/session", None)


def load_cfp_aggregate(
    backend: str,
    events_path: str | None = None,
    db_path: str = DEFAULT_OPENCODE_DB,
    tags_db: str = DEFAULT_TAGS_DB,
    days: int = 14,
    bucket: str | None = None,
    now_ms: int | None = None,
    goose_db: str = DEFAULT_GOOSE_DB,
    lgtm_ledger: str | None = None,
) -> Aggregate:
    """Aggregate built ONLY from claude-failover-proxy events for one backend.

    On cloudbox opencode reports the same providerID for Vertex and for Max, so
    the backend is only knowable from cfp: each `usage` event carries `backend`
    and a notional `cost`, and the `route` event with the same `requestId`
    carries the session and model. The opencode and goose DB rows would double
    count the same requests, so they are read for session -> tag resolution only.

    Usage events with no matching route (or a session id of neither shape) land
    under CFP_UNROUTED_TAG; goose-shaped ids no ledger can place land under
    CFP_GOOSE_UNKNOWN_TAG (see GOOSE_LEDGER_JOIN_MS). Two streaming passes keep
    memory bounded by the in-window usage events rather than by the whole file.
    """
    if events_path is None:
        events_path = cfp_events_path()
    if lgtm_ledger is None:
        lgtm_ledger = DEFAULT_LGTM_LEDGER
    win = calculate_window(days, now_ms=now_ms)
    agg = Aggregate()
    agg.window = win
    b = bucket if bucket is not None else choose_bucket(days)

    s_tags: dict[str, str] = {}
    if os.path.exists(tags_db):
        with open_store(tags_db, readonly=True) as st:
            warn_retired_dir_tags(st)
            s_tags = session_tags(st)

    # (requestId, ts, cost, (input, output, cacheRead, cacheWrite), event model)
    usage: list[tuple] = []
    earliest: int | None = None
    if not os.path.exists(events_path):
        agg.warnings.append(f"cfp events not found: {events_path}")
    else:
        try:
            for ev in _iter_cfp_events(events_path):
                ts = ev.get("ts")
                if not _is_num(ts):
                    continue
                earliest = int(ts) if earliest is None else min(earliest, int(ts))
                if ev.get("type") != "usage" or ev.get("backend") != backend:
                    continue
                if ts < win.since_ms or ts >= win.until_ms:
                    continue
                rid = ev.get("requestId")
                cost = ev.get("cost")
                u = ev.get("usage") if isinstance(ev.get("usage"), dict) else {}
                toks = tuple(
                    int(u[k]) if _is_num(u.get(k)) else 0
                    for k in ("input", "output", "cacheRead", "cacheWrite")
                )
                model = ev.get("model") if isinstance(ev.get("model"), str) else None
                usage.append(
                    (rid if isinstance(rid, str) else None, int(ts),
                     float(cost) if _is_num(cost) else 0.0, toks, model)
                )
        except OSError as e:
            agg.warnings.append(f"cfp events not counted: {e}")
            usage = []
    if earliest is not None and earliest > win.since_ms:
        agg.data_start_ms = earliest
        fmt = lambda ms: datetime.datetime.fromtimestamp(ms / 1000, ET).strftime("%Y-%m-%d %H:%M")
        agg.warnings.append(
            f"cfp events start at {fmt(earliest)} ET, later than the window start "
            f"{fmt(win.since_ms)} ET: the report covers only from then"
        )

    wanted = {rid for rid, *_ in usage if rid is not None}
    route_session: dict[str, str] = {}
    route_model: dict[str, str] = {}
    if wanted:
        try:
            for ev in _iter_cfp_events(events_path):
                rid = ev.get("requestId")
                if ev.get("type") == "route" and rid in wanted and isinstance(ev.get("sessionId"), str):
                    route_session[rid] = ev["sessionId"]
                    if isinstance(ev.get("model"), str):
                        route_model[rid] = ev["model"]
        except OSError as e:
            agg.warnings.append(f"cfp events not counted: {e}")
            usage = []

    sids = set(route_session.values())
    resolver = CfpSessionResolver(
        db_path=db_path,
        goose_db=goose_db,
        session_tags=s_tags,
        lgtm_ledger=lgtm_ledger,
        since_ms=win.since_ms,
        until_ms=win.until_ms,
        session_ids=sids,
        warnings=agg.warnings,
    )

    tag_cache: dict[str, tuple[str, str]] = {}

    def register(root, tag, source, title, directory):
        if root not in tag_cache:
            tag_cache[root] = (tag, source)
            agg.root_meta[root] = {"title": title, "directory": directory, "tag": tag, "source": source}
        return root

    per_bucket = collections.defaultdict(lambda: collections.defaultdict(float))
    newest_row_ms = 0
    for rid, ts, cost, toks, ev_model in usage:
        sid = route_session.get(rid) if rid is not None else None
        root, tag, source, title, directory = resolver.resolve(sid, ts)
        register(root, tag, source, title, directory)
        tag, source = tag_cache[root]
        agg.sources[tag] = source
        per_bucket[tag][bucket_key(ts, b)] += cost
        agg.root_totals[root] = agg.root_totals.get(root, 0.0) + cost
        agg.acct_usd[tag] = agg.acct_usd.get(tag, 0.0) + opus_list_cost(*toks)
        newest_row_ms = max(newest_row_ms, ts)
        # Tokens with no usable cost must be LOUD, as in aggregate(): $0 would
        # silently under-report.
        if cost <= 0 and sum(toks) > 0:
            model = (route_model.get(rid) if rid is not None else None) or ev_model or "unknown"
            u = agg.unpriced.setdefault(model, {"messages": 0, "tokens": 0})
            u["messages"] += 1
            u["tokens"] += sum(toks)

    # Same tail as aggregate(): enumerate through the newest row, rank by dollars.
    now_epoch_ms = win.now_ms
    agg.buckets = enumerate_buckets(win.since_ms, win.until_ms, b, max(now_epoch_ms, newest_row_ms))
    agg.series = {t: dict(v) for t, v in per_bucket.items()}
    agg.totals = dict(
        sorted(
            ((t, sum(v.values())) for t, v in agg.series.items()),
            key=lambda item: (-item[1], item[0]),
        )
    )
    current_bucket = bucket_key(now_epoch_ms, b)
    agg.partial_bucket = current_bucket if current_bucket in agg.buckets else None
    return agg


def _classify_backend(
    source_kind: str,
    provider: str | None,
    model: str | None,
    port: int | None = None,
) -> str:
    """Map an oc-tags source's (provider, model, port) to a ledger backend name."""
    model_l = (model or "").lower()
    prov_l = (provider or "").lower()
    is_codex_model = model_l.startswith(("gpt-", "o1", "o3", "o4"))

    if source_kind == "em":
        if port == 2455 or is_codex_model:
            return "codex"
        if "gemini" in model_l:
            return "vertex-gemini"
        return "max"

    if source_kind == "opencode":
        if prov_l in ("openai", "codex_lb", "codex-lb") or is_codex_model:
            return "codex"
        if prov_l == "google-vertex" or "gemini" in model_l:
            return "vertex-gemini"
        if prov_l in ("anthropic", "google-vertex-anthropic") or model_l.startswith("claude-"):
            return "max"
        return prov_l or "other"

    if source_kind == "goose":
        if prov_l in ("codex_lb", "codex-lb", "openai") or is_codex_model:
            return "codex"
        if "gemini" in model_l:
            return "vertex-gemini"
        if prov_l == "gcp_vertex_ai":
            return "vertex"
        if prov_l == "anthropic" or model_l.startswith("claude-"):
            return "max"
        return prov_l or "other"

    if source_kind == "lgtm":
        if is_codex_model:
            return "codex"
        if "gemini" in model_l:
            return "vertex-gemini"
        return "max"

    return prov_l or "other"


def _hour_utc_str(ts_ms: int) -> str:
    h_ms = (ts_ms // 3_600_000) * 3_600_000
    return datetime.datetime.fromtimestamp(h_ms / 1000.0, tz=datetime.timezone.utc).strftime(
        "%Y-%m-%dT%H:00Z"
    )


def _earliest_em_ts_ms(ledger_dir: str | None) -> int | None:
    if not ledger_dir or not os.path.isdir(ledger_dir):
        return None
    try:
        shards = sorted(
            f for f in os.listdir(ledger_dir) if f.startswith("spend-") and f.endswith(".jsonl")
        )
    except OSError:
        return None
    for fname in shards:
        path = os.path.join(ledger_dir, fname)
        try:
            with open(path, "r", encoding="utf-8", errors="replace") as fh:
                for line in fh:
                    line = line.strip()
                    if not line:
                        continue
                    try:
                        row = json.loads(line)
                    except ValueError:
                        continue
                    if isinstance(row, dict) and row.get("v") == 1:
                        ts = _iso_to_ms(row.get("at"))
                        if ts is not None:
                            return ts
        except OSError:
            continue
    return None


def export_hourly(
    host: str,
    since_ms: int,
    until_ms: int,
    db_path: str = DEFAULT_OPENCODE_DB,
    tags_db: str = DEFAULT_TAGS_DB,
    goose_db: str = DEFAULT_GOOSE_DB,
    lgtm_ledger: str | None = None,
    em_ledger_dir: str | None = None,
    cfp_events: str | None = None,
    warnings: list[str] | None = None,
) -> tuple[list[dict], str | None]:
    """Export hourly per-program spend rows in [since_ms, until_ms).

    Returns (rows, first_hour_utc).
    - Standard mode (cfp_events is None, e.g. devbox): reads opencode.db,
      goose sessions.db, lgtm ledger, and eternal-machinery spend ledger, using
      the exact same pricing and tag resolution as `load_aggregate` / `report`.
    - CFP mode (cfp_events is given, e.g. macOS): reads all non-empty backends
      from cfp events.jsonl (max, vertex, agy, ...) resolved via
      CfpSessionResolver, plus codex rows from opencode/goose and excess
      vertex-gemini rows from goose sessions.db.
    """
    if lgtm_ledger is None:
        lgtm_ledger = DEFAULT_LGTM_LEDGER
    if em_ledger_dir is None:
        em_ledger_dir = os.environ.get("OC_TAGS_EM_LEDGER_DIR", DEFAULT_EM_LEDGER_DIR)
    if warnings is None:
        warnings = []

    s_tags: dict[str, str] = {}
    if tags_db and os.path.exists(tags_db):
        with open_store(tags_db, readonly=True) as st:
            s_tags = session_tags(st)
    session_tag_map = s_tags
    acc: dict[tuple[str, str, str, str], dict] = collections.defaultdict(
        lambda: {
            "requests": 0,
            "input": 0,
            "output": 0,
            "cache_read": 0,
            "cache_write": 0,
            "cost_usd": 0.0,
        }
    )
    source_firsts: list[int] = []

    def _note_source_first(ts_ms: int | None) -> None:
        if ts_ms is not None:
            source_firsts.append(ts_ms)

    def _add(
        ts_ms: int,
        tag: str,
        backend: str,
        model: str | None,
        inp: int,
        out: int,
        cread: int,
        cwrite: int,
        cost: float,
    ) -> None:
        h_str = _hour_utc_str(ts_ms)
        m = model if (isinstance(model, str) and model) else "unknown"
        a = acc[(h_str, tag, backend, m)]
        a["requests"] += 1
        a["input"] += max(0, int(inp or 0))
        a["output"] += max(0, int(out or 0))
        a["cache_read"] += max(0, int(cread or 0))
        a["cache_write"] += max(0, int(cwrite or 0))
        a["cost_usd"] += float(cost or 0.0)

    if cfp_events and os.path.exists(cfp_events):
        # CFP mode (macOS): all cfp backends (max, vertex, agy, ...) resolved to tags.
        routes: dict[str, tuple[str | None, str | None]] = {}
        usages: list[dict] = []
        route_since_ms = since_ms - 3_600_000
        cfp_first_ts: int | None = None
        try:
            with open(cfp_events, "r", encoding="utf-8", errors="replace") as fh:
                for line in fh:
                    line = line.strip()
                    if not line:
                        continue
                    try:
                        ev = json.loads(line)
                    except ValueError:
                        continue
                    if not isinstance(ev, dict):
                        continue
                    ltype = ev.get("type")
                    if ltype in ("keepwarm", "boot"):
                        continue
                    ts = ev.get("ts")
                    if not isinstance(ts, (int, float)) or isinstance(ts, bool):
                        continue
                    ts_i = int(ts)
                    if cfp_first_ts is None or ts_i < cfp_first_ts:
                        cfp_first_ts = ts_i
                    if ltype == "route":
                        if ts_i < route_since_ms or ts_i >= until_ms:
                            continue
                        rid = ev.get("requestId")
                        if isinstance(rid, str) and rid:
                            sid = ev.get("sessionId")
                            mdl = ev.get("model")
                            routes[rid] = (
                                sid if isinstance(sid, str) and sid else None,
                                mdl if isinstance(mdl, str) and mdl else None,
                            )
                    elif ltype == "usage":
                        if ts_i < since_ms or ts_i >= until_ms:
                            continue
                        b = ev.get("backend")
                        if isinstance(b, str) and b:
                            usages.append(ev)
        except OSError as e:
            warnings.append(f"cfp events unreadable: {e}")
        _note_source_first(cfp_first_ts)

        sids_needed: set[str] = set()
        for ev in usages:
            rid = ev.get("requestId")
            sid = ev.get("sessionId")
            if not (isinstance(sid, str) and sid) and isinstance(rid, str) and rid in routes:
                sid = routes[rid][0]
            if isinstance(sid, str) and sid:
                sids_needed.add(sid)

        resolver = CfpSessionResolver(
            session_ids=sids_needed,
            db_path=db_path,
            goose_db=goose_db,
            session_tags=session_tag_map,
            lgtm_ledger=lgtm_ledger,
            since_ms=since_ms,
            until_ms=until_ms,
            warnings=warnings,
        )

        agy_by_hm: dict[tuple[str, str], dict] = collections.defaultdict(
            lambda: {"requests": 0, "input": 0, "output": 0, "cache_read": 0, "cache_write": 0, "cost_usd": 0.0}
        )
        for ev in usages:
            ts_i = int(ev["ts"])
            backend = ev["backend"]
            rid = ev.get("requestId")
            r_sid, r_mdl = routes.get(rid, (None, None)) if isinstance(rid, str) else (None, None)
            sid = ev.get("sessionId") if isinstance(ev.get("sessionId"), str) and ev.get("sessionId") else r_sid
            mdl = ev.get("model") if isinstance(ev.get("model"), str) and ev.get("model") else r_mdl
            _root, tag, _src, _title, _dir = resolver.resolve(sid, ts_i)
            raw_u = ev.get("usage")
            u = raw_u if isinstance(raw_u, dict) else {}
            inp = int(u.get("input") or 0) if not isinstance(u.get("input"), bool) else 0
            out = int(u.get("output") or 0) if not isinstance(u.get("output"), bool) else 0
            cread = int(u.get("cacheRead") or 0) if not isinstance(u.get("cacheRead"), bool) else 0
            cwrite = int(u.get("cacheWrite") or 0) if not isinstance(u.get("cacheWrite"), bool) else 0
            cost_raw = ev.get("cost")
            cost = float(cost_raw) if isinstance(cost_raw, (int, float)) and not isinstance(cost_raw, bool) else 0.0
            _add(ts_i, tag, backend, mdl, inp, out, cread, cwrite, cost)
            if backend == "agy":
                h_str = _hour_utc_str(ts_i)
                m = mdl if (isinstance(mdl, str) and mdl) else "unknown"
                ak = agy_by_hm[(h_str, m)]
                ak["requests"] += 1
                ak["input"] += inp
                ak["output"] += out
                ak["cache_read"] += cread
                ak["cache_write"] += cwrite
                ak["cost_usd"] += cost

        # Also pick up codex rows from opencode.db (never seen by cfp).
        if db_path and os.path.exists(db_path):
            conn = connect_ro(db_path)
            conn.execute("BEGIN")
            try:
                s_rows = conn.execute("SELECT id, parent_id, directory FROM session").fetchall()
                parents = {r[0]: r[1] for r in s_rows}
                dirs = {r[0]: r[2] for r in s_rows}
                tag_cache: dict[str, str] = {}
                for sid, ts, cost, model, provider, tin, tout, cread, cwrite in conn.execute(
                    """
                    SELECT session_id, time_created,
                           json_extract(data, '$.cost'),
                           json_extract(data, '$.modelID'),
                           json_extract(data, '$.providerID'),
                           json_extract(data, '$.tokens.input'),
                           json_extract(data, '$.tokens.output'),
                           json_extract(data, '$.tokens.cache.read'),
                           json_extract(data, '$.tokens.cache.write')
                      FROM message
                     WHERE time_created >= ? AND time_created < ?
                       AND json_extract(data, '$.role') = 'assistant'
                    """,
                    (since_ms, until_ms),
                ).fetchall():
                    if _classify_backend("opencode", provider, model) != "codex":
                        continue
                    root = root_of(sid, parents)
                    if root not in tag_cache:
                        tag_cache[root] = effective_tag(root, dirs.get(root), session_tag_map=session_tag_map)[0]
                    _add(int(ts), tag_cache[root], "codex", model, tin or 0, tout or 0, cread or 0, cwrite or 0, cost or 0.0)
            finally:
                try:
                    conn.rollback()
                finally:
                    conn.close()

        # Also pick up codex rows and vertex-gemini excess (over agy) from goose sessions.db.
        if goose_db and os.path.exists(goose_db):
            try:
                g_conn = connect_ro(goose_db)
                g_conn.execute("BEGIN")
                try:
                    since_s = since_ms // 1000
                    until_s = (until_ms + 999) // 1000
                    g_ledger_rows = g_conn.execute(
                        """
                        SELECT session_id, created_timestamp, model,
                               input_tokens, output_tokens,
                               cache_read_tokens, cache_write_tokens, cost
                          FROM usage_ledger
                         WHERE created_timestamp >= ? AND created_timestamp < ?
                        """,
                        (since_s, until_s),
                    ).fetchall()
                    g_s_rows = []
                    if g_ledger_rows:
                        g_s_rows = g_conn.execute(
                            """
                            WITH RECURSIVE needed_sessions(id) AS (
                                SELECT DISTINCT session_id FROM usage_ledger
                                 WHERE created_timestamp >= ? AND created_timestamp < ?
                                UNION
                                SELECT s.parent_session_id FROM sessions s
                                JOIN needed_sessions n ON s.id = n.id
                                WHERE s.parent_session_id IS NOT NULL
                            )
                            SELECT s.id, s.parent_session_id, s.name, s.session_type,
                                   json_extract(s.recipe_json, '$.title'), s.provider_name
                              FROM sessions s
                              JOIN needed_sessions n ON s.id = n.id
                            """,
                            (since_s, until_s),
                        ).fetchall()
                finally:
                    try:
                        g_conn.rollback()
                    finally:
                        g_conn.close()

                g_parents = {r[0]: r[1] for r in g_s_rows}
                g_names = {r[0]: r[2] for r in g_s_rows}
                g_types = {r[0]: r[3] for r in g_s_rows}
                g_titles = {r[0]: r[4] for r in g_s_rows}
                g_providers = {r[0]: r[5] for r in g_s_rows}
                g_tag_cache: dict[str, str] = {}
                gemini_acc: dict[tuple[str, str, str], dict] = collections.defaultdict(
                    lambda: {"requests": 0, "input": 0, "output": 0, "cache_read": 0, "cache_write": 0, "cost_usd": 0.0}
                )
                for sid, created_ts, model, in_tok, out_tok, cread_tok, cwrite_tok, ledger_cost in g_ledger_rows:
                    ts = int(created_ts) * 1000
                    if ts < since_ms or ts >= until_ms:
                        continue
                    b = _classify_backend("goose", g_providers.get(sid), model)
                    if b not in ("codex", "vertex-gemini"):
                        continue
                    root_id = root_of(sid, g_parents)
                    root = f"goose:{root_id}"
                    if root not in g_tag_cache:
                        if root in session_tag_map:
                            g_tag_cache[root] = session_tag_map[root]
                        else:
                            g_tag_cache[root] = goose_auto_key(
                                recipe_title=g_titles.get(root_id),
                                name=g_names.get(root_id),
                                session_type=g_types.get(root_id),
                            )
                    tag = g_tag_cache[root]
                    day_str = datetime.datetime.fromtimestamp(ts / 1000, ET).strftime("%Y-%m-%d")
                    cost, _ = compute_goose_cost(model, in_tok, out_tok, cread_tok, cwrite_tok, ledger_cost, day=day_str)
                    cread = cread_tok or 0
                    cwrite = cwrite_tok or 0
                    uncached_in = max(0, (in_tok or 0) - cread - cwrite)
                    if b == "codex":
                        _add(ts, tag, "codex", model, uncached_in, out_tok or 0, cread, cwrite, cost)
                    elif b == "vertex-gemini" and cost > 0:
                        h_str = _hour_utc_str(ts)
                        m = model if (isinstance(model, str) and model) else "unknown"
                        ga = gemini_acc[(h_str, tag, m)]
                        ga["requests"] += 1
                        ga["input"] += uncached_in
                        ga["output"] += out_tok or 0
                        ga["cache_read"] += cread
                        ga["cache_write"] += cwrite
                        ga["cost_usd"] += cost

                # Subtract agy per (hour, model) so mismatched/unrouted agy tags
                # never double-count; distribute any positive excess across tags
                # proportionally to each tag's goose gemini spend in that bucket.
                gemini_by_hm: dict[tuple[str, str], list[tuple[str, dict]]] = collections.defaultdict(list)
                for (h_str, tag, m), v in gemini_acc.items():
                    gemini_by_hm[(h_str, m)].append((tag, v))
                for (h_str, m), tag_entries in gemini_by_hm.items():
                    total_cost = sum(v["cost_usd"] for _, v in tag_entries)
                    agy = agy_by_hm.get((h_str, m))
                    agy_cost = agy["cost_usd"] if agy else 0.0
                    delta = total_cost - agy_cost
                    if delta <= 0.001 or total_cost <= 0:
                        continue
                    frac = delta / total_cost
                    for tag, v in tag_entries:
                        share = v["cost_usd"] / total_cost
                        a = acc[(h_str, tag, "vertex-gemini", m)]
                        a["requests"] += max(1, int(round(v["requests"] * frac)))
                        a["input"] += int(round(v["input"] * frac))
                        a["output"] += int(round(v["output"] * frac))
                        a["cache_read"] += int(round(v["cache_read"] * frac))
                        a["cache_write"] += int(round(v["cache_write"] * frac))
                        a["cost_usd"] += delta * share
            except Exception as e:
                warnings.append(f"goose usage not counted: {e}")
    else:
        # Standard mode (devbox): opencode + goose + lgtm + EM ledgers.
        if db_path and os.path.exists(db_path):
            conn = connect_ro(db_path)
            conn.execute("BEGIN")
            try:
                # Omit json_extract role filter so SQLite uses the index instead
                # of parsing every message JSON (~60s -> <0.1s on large DBs).
                min_r = conn.execute("SELECT MIN(time_created) FROM message").fetchone()
                if min_r and min_r[0] is not None:
                    _note_source_first(int(min_r[0]))
                s_rows = conn.execute("SELECT id, parent_id, directory FROM session").fetchall()
                parents = {r[0]: r[1] for r in s_rows}
                dirs = {r[0]: r[2] for r in s_rows}
                tag_cache = {}
                for sid, ts, cost, model, provider, tin, tout, cread, cwrite in conn.execute(
                    """
                    SELECT session_id, time_created,
                           json_extract(data, '$.cost'),
                           json_extract(data, '$.modelID'),
                           json_extract(data, '$.providerID'),
                           json_extract(data, '$.tokens.input'),
                           json_extract(data, '$.tokens.output'),
                           json_extract(data, '$.tokens.cache.read'),
                           json_extract(data, '$.tokens.cache.write')
                      FROM message
                     WHERE time_created >= ? AND time_created < ?
                       AND json_extract(data, '$.role') = 'assistant'
                    """,
                    (since_ms, until_ms),
                ).fetchall():
                    root = root_of(sid, parents)
                    if root not in tag_cache:
                        tag_cache[root] = effective_tag(root, dirs.get(root), session_tag_map=session_tag_map)[0]
                    backend = _classify_backend("opencode", provider, model)
                    _add(int(ts), tag_cache[root], backend, model, tin or 0, tout or 0, cread or 0, cwrite or 0, cost or 0.0)
            finally:
                try:
                    conn.rollback()
                finally:
                    conn.close()

        if goose_db and os.path.exists(goose_db):
            try:
                g_conn = connect_ro(goose_db)
                g_conn.execute("BEGIN")
                try:
                    min_r = g_conn.execute("SELECT MIN(created_timestamp) FROM usage_ledger").fetchone()
                    if min_r and min_r[0] is not None:
                        _note_source_first(int(min_r[0]) * 1000)
                    since_s = since_ms // 1000
                    until_s = (until_ms + 999) // 1000
                    g_ledger_rows = g_conn.execute(
                        """
                        SELECT session_id, created_timestamp, model,
                               input_tokens, output_tokens,
                               cache_read_tokens, cache_write_tokens, cost
                          FROM usage_ledger
                         WHERE created_timestamp >= ? AND created_timestamp < ?
                        """,
                        (since_s, until_s),
                    ).fetchall()
                    g_s_rows = []
                    if g_ledger_rows:
                        g_s_rows = g_conn.execute(
                            """
                            WITH RECURSIVE needed_sessions(id) AS (
                                SELECT DISTINCT session_id FROM usage_ledger
                                 WHERE created_timestamp >= ? AND created_timestamp < ?
                                UNION
                                SELECT s.parent_session_id FROM sessions s
                                JOIN needed_sessions n ON s.id = n.id
                                WHERE s.parent_session_id IS NOT NULL
                            )
                            SELECT s.id, s.parent_session_id, s.name, s.session_type,
                                   json_extract(s.recipe_json, '$.title'), s.provider_name
                              FROM sessions s
                              JOIN needed_sessions n ON s.id = n.id
                            """,
                            (since_s, until_s),
                        ).fetchall()
                finally:
                    try:
                        g_conn.rollback()
                    finally:
                        g_conn.close()

                g_parents = {r[0]: r[1] for r in g_s_rows}
                g_names = {r[0]: r[2] for r in g_s_rows}
                g_types = {r[0]: r[3] for r in g_s_rows}
                g_titles = {r[0]: r[4] for r in g_s_rows}
                g_providers = {r[0]: r[5] for r in g_s_rows}
                g_tag_cache = {}
                for sid, created_ts, model, in_tok, out_tok, cread_tok, cwrite_tok, ledger_cost in g_ledger_rows:
                    ts = int(created_ts) * 1000
                    if ts < since_ms or ts >= until_ms:
                        continue
                    root_id = root_of(sid, g_parents)
                    root = f"goose:{root_id}"
                    if root not in g_tag_cache:
                        if root in session_tag_map:
                            g_tag_cache[root] = session_tag_map[root]
                        else:
                            g_tag_cache[root] = goose_auto_key(
                                recipe_title=g_titles.get(root_id),
                                name=g_names.get(root_id),
                                session_type=g_types.get(root_id),
                            )
                    day_str = datetime.datetime.fromtimestamp(ts / 1000, ET).strftime("%Y-%m-%d")
                    cost, _ = compute_goose_cost(model, in_tok, out_tok, cread_tok, cwrite_tok, ledger_cost, day=day_str)
                    cread = cread_tok or 0
                    cwrite = cwrite_tok or 0
                    uncached_in = max(0, (in_tok or 0) - cread - cwrite)
                    backend = _classify_backend("goose", g_providers.get(sid), model)
                    _add(ts, g_tag_cache[root], backend, model, uncached_in, out_tok or 0, cread, cwrite, cost)
            except Exception as e:
                warnings.append(f"goose usage not counted: {e}")

        lgtm_first_ts: int | None = None
        for (
            _root, tag, _src, _title, ts, cost, _unpriced, _toks,
            model, uncached_in, out_tok, cread_i, cwrite_i,
        ) in iter_lgtm_ledger(lgtm_ledger, since_ms, until_ms, session_tag_map, warnings):
            if lgtm_first_ts is None or ts < lgtm_first_ts:
                lgtm_first_ts = ts
            backend = _classify_backend("lgtm", None, model)
            _add(ts, tag, backend, model, uncached_in, out_tok, cread_i, cwrite_i, cost)
        _note_source_first(lgtm_first_ts)

        if em_ledger_dir and os.path.isdir(em_ledger_dir):
            em_first_ts = _earliest_em_ts_ms(em_ledger_dir)
            for (
                _root, tag, _src, _title, ts, cost, _unpriced, _toks, _outcome,
                model, inp, out, cread, cwrite, port,
            ) in iter_em_ledger(em_ledger_dir, since_ms, until_ms, session_tag_map, warnings):
                if em_first_ts is None or ts < em_first_ts:
                    em_first_ts = ts
                backend = _classify_backend("em", None, model, port=port)
                _add(ts, tag, backend, model, inp, out, cread, cwrite, cost)
            _note_source_first(em_first_ts)

    rows = []
    for (h_str, tag, backend, model), v in sorted(acc.items()):
        rows.append({
            "host": host,
            "hour_utc": h_str,
            "tag": tag,
            "backend": backend,
            "model": model,
            "requests": v["requests"],
            "input": v["input"],
            "output": v["output"],
            "cache_read": v["cache_read"],
            "cache_write": v["cache_write"],
            "cost_usd": round(v["cost_usd"], 6),
        })
    # Use the latest per-source start so truncating/recreating one source (e.g.
    # opencode.db) still preserves its earlier exported rows while fresher rows
    # from surviving sources overwrite their own keys during merge.
    first_hour_utc = _hour_utc_str(max(source_firsts)) if source_firsts else None
    return rows, first_hour_utc


def _add_db_options(parser: argparse.ArgumentParser) -> None:
    """Attach --db/--tags-db/--goose-db to a SUBparser without clobbering parent's value.

    default=SUPPRESS is the whole point (workstation-ueaf). A subparser writes
    its defaults into the same namespace the parent already populated, so
    re-declaring these with their real defaults made
    `oc-tags --tags-db /tmp/x set ...` silently fall back to the REAL
    ~/.local/share paths -- and report success while doing it. SUPPRESS means
    "set this only if it was actually passed", so the parent's parsed value
    survives and the post-subcommand form still wins when both are given.

    The flags are duplicated onto every subparser (rather than left only on the
    parent) so that both orders work; users reach for the post-subcommand form
    and shells complete it more naturally.
    """
    parser.add_argument(
        "--db", default=argparse.SUPPRESS, help="path to opencode.db"
    )
    parser.add_argument(
        "--tags-db", default=argparse.SUPPRESS, help="path to tags.db"
    )
    parser.add_argument(
        "--goose-db", default=argparse.SUPPRESS, help="path to goose sessions.db"
    )
    parser.add_argument(
        "--lgtm-ledger",
        default=argparse.SUPPRESS,
        help="path to lgtm's goose-usage.jsonl",
    )
    parser.add_argument(
        "--em-ledger-dir",
        default=argparse.SUPPRESS,
        help="path to eternal-machinery spend ledger directory",
    )


_PROVIDER_HELP = (
    "comma-separated provider ids: keep only opencode messages whose providerID "
    "(and goose sessions whose provider_name) is listed, e.g. 'anthropic' for "
    "the Claude Max pool on devbox. The lgtm and eternal-machinery ledgers carry "
    "no provider field and are EXCLUDED whenever this is given"
)


def build_parser() -> argparse.ArgumentParser:
    desc = __doc__.splitlines()[0] if __doc__ else ""
    p = argparse.ArgumentParser(
        prog=os.path.basename(sys.argv[0]) or "session-tags", description=desc
    )
    # The parent owns the real defaults; every subparser SUPPRESSes its own.
    p.add_argument("--db", default=DEFAULT_OPENCODE_DB, help="path to opencode.db")
    p.add_argument("--tags-db", default=DEFAULT_TAGS_DB, help="path to tags.db")
    p.add_argument("--goose-db", default=DEFAULT_GOOSE_DB, help="path to goose sessions.db")
    p.add_argument(
        "--lgtm-ledger",
        default=None,
        help="path to lgtm's goose-usage.jsonl (default ~/.local/state/lgtm/goose-usage.jsonl)",
    )
    p.add_argument(
        "--em-ledger-dir",
        default=None,
        help="path to eternal-machinery spend ledger directory (default ~/.local/state/eternal-machinery/spend)",
    )

    sub = p.add_subparsers(dest="command", required=True)

    # set
    set_p = sub.add_parser("set", help="tag a session")
    set_p.add_argument("target", nargs="?", help="tag")
    set_p.add_argument("session_id", nargs="?", help="optional session id")
    set_p.add_argument(
        "--goose-dir",
        action="append",
        dest="goose_dir",
        default=[],
        help="tag goose sessions matching this directory",
    )
    set_p.add_argument(
        "--since",
        type=int,
        default=None,
        help="minimum created_at epoch ms for goose sessions",
    )
    _add_db_options(set_p)

    # ls
    ls_p = sub.add_parser("ls", help="list tags")
    ls_p.add_argument("--counts", action="store_true", help="show session counts")
    _add_db_options(ls_p)

    # which
    which_p = sub.add_parser("which", help="print the effective tag of a session")
    which_p.add_argument(
        "session_id",
        nargs="?",
        help="session id (defaults to $OPENCODE_SESSION_ID)",
    )
    _add_db_options(which_p)

    # rm
    rm_p = sub.add_parser("rm", help="remove a tag")
    rm_p.add_argument("target", nargs="?", help="session id to remove")
    _add_db_options(rm_p)

    # sessions
    sessions_p = sub.add_parser(
        "sessions", help="print the root session ids carrying a tag, one per line"
    )
    sessions_p.add_argument("tag", help="tag to list")
    _add_db_options(sessions_p)

    # report
    rep = sub.add_parser("report", help="text table of dollars by tag by day")
    rep.add_argument("--days", type=int, default=14, help="number of days to report")
    rep.add_argument("--fold", help="comma-separated tag prefixes to fold into one band (e.g. em-agents,em-bench)")
    rep.add_argument("--provider", default=None, help=_PROVIDER_HELP)
    rep.add_argument(
        "--backend",
        choices=("max", "vertex"),
        default=None,
        help="build the report only from claude-failover-proxy events for this "
        "backend (cloudbox; opencode reports one providerID for both). Joins "
        "usage to route events on requestId; dollars are cfp's notional `cost`. "
        "Replaces the opencode/goose/ledger sources; cannot combine with --provider",
    )
    rep.add_argument(
        "--cfp-events",
        default=None,
        help=f"path to cfp events.jsonl for --backend (default {cfp_events_path()})",
    )
    rep.add_argument(
        "--account-weeks",
        nargs="?",
        const=ACCOUNT_WEEK_USD,
        default=None,
        type=float,
        metavar="DOLLARS",
        help="add an acct-wk column = dollars / DOLLARS (default "
        f"{ACCOUNT_WEEK_USD:g}, list-price $ per Claude Max 20x account-week) "
        "and a per-week rate line; only meaningful with --provider or --backend",
    )
    _add_db_options(rep)

    # top
    top_p = sub.add_parser("top", help="rank untagged root sessions by dollars")
    top_p.add_argument("--days", type=int, default=14, help="number of days to look back")
    top_p.add_argument("--min", type=float, default=0.0, help="minimum dollar threshold")
    top_p.add_argument("--provider", default=None, help=_PROVIDER_HELP)
    _add_db_options(top_p)

    # export-hourly
    exp_p = sub.add_parser(
        "export-hourly",
        help="export hourly per-program spend rows as JSONL (for quota-telemetry)",
    )
    exp_p.add_argument("--host", required=True, help="host name to stamp on emitted rows")
    exp_p.add_argument("--since", required=True, help="inclusive window start (ISO-8601 UTC)")
    exp_p.add_argument("--until", required=True, help="exclusive window end (ISO-8601 UTC)")
    exp_p.add_argument(
        "--cfp-events",
        default=None,
        help="optional cfp events.jsonl (uses cfp backends + session resolver instead of opencode/goose Claude rows)",
    )
    exp_p.add_argument(
        "--meta-out",
        default=None,
        help="optional path to write JSON metadata ({first_hour_utc})",
    )
    _add_db_options(exp_p)

    return p


def _unattributable_id_hint(sid: str) -> str | None:
    raw = sid[len("goose:"):] if sid.startswith("goose:") else sid
    if raw.startswith("gse_"):
        return f"'{sid}' is a pigeon id; tag the goose session as goose:<native id> (in a goose session: goose:$AGENT_SESSION_ID; else pigeon sessions.backend_session_id)"
    if re.match(r"^\d{8}_\d+$", sid):
        return f"'{sid}' looks like a goose session id; did you mean goose:{sid}?"
    return None


def cmd_set(args: argparse.Namespace) -> int:
    tag = args.target
    if not tag:
        sys.stderr.write("Error: tag is required\n")
        return 1
    try:
        norm = normalise_tag(tag)
    except ValueError as e:
        sys.stderr.write(f"Error: {e}\n")
        return 1

    goose_dirs = getattr(args, "goose_dir", None) or []
    if goose_dirs:
        norm_dirs = {os.path.normpath(os.path.abspath(os.path.expanduser(d))) for d in goose_dirs}
        since_ms = getattr(args, "since", None)
        matching_ids = []

        goose_db = getattr(args, "goose_db", DEFAULT_GOOSE_DB)
        if goose_db and os.path.exists(goose_db):
            try:
                g_conn = connect_ro(goose_db)
                try:
                    rows = g_conn.execute("SELECT id, working_dir, created_at FROM sessions").fetchall()
                    for sid, wdir, cat in rows:
                        if not wdir:
                            continue
                        if os.path.normpath(os.path.abspath(os.path.expanduser(wdir))) not in norm_dirs:
                            continue
                        if since_ms is not None:
                            cat_ms = _parse_goose_created_at_ms(cat)
                            if cat_ms is not None and cat_ms < since_ms:
                                continue
                        matching_ids.append(f"goose:{sid}")
                finally:
                    g_conn.close()
            except Exception as e:
                sys.stderr.write(f"Error: {e}\n")
                return 1

        with open_store(args.tags_db) as st:
            for gid in matching_ids:
                set_session_tag(st, gid, norm)

        print(f"tagged {len(matching_ids)} goose session(s) as {norm}")
        return 0

    target_sid = args.session_id or os.environ.get("OPENCODE_SESSION_ID")
    if not target_sid:
        sys.stderr.write("Error: no session ID provided and OPENCODE_SESSION_ID is not set\n")
        return 1

    hint = _unattributable_id_hint(target_sid)
    if hint is not None:
        sys.stderr.write(f"Error: {hint}\n")
        return 1

    root_sid = target_sid
    if target_sid.startswith("goose:"):
        goose_sid = target_sid[len("goose:"):]
        goose_db = getattr(args, "goose_db", DEFAULT_GOOSE_DB)
        if goose_db and os.path.exists(goose_db):
            try:
                g_conn = connect_ro(goose_db)
                try:
                    s_rows = g_conn.execute("SELECT id, parent_session_id FROM sessions").fetchall()
                    parents = {r[0]: r[1] for r in s_rows}
                    root_sid = f"goose:{root_of(goose_sid, parents)}"
                finally:
                    g_conn.close()
            except Exception:
                pass
    elif os.path.exists(args.db):
        try:
            conn = connect_ro(args.db)
            try:
                s_rows = conn.execute("SELECT id, parent_id FROM session").fetchall()
                parents = {r[0]: r[1] for r in s_rows}
                root_sid = root_of(target_sid, parents)
            finally:
                conn.close()
        except Exception:
            pass

    try:
        with open_store(args.tags_db) as st:
            set_session_tag(st, root_sid, norm)
    except ValueError as e:
        sys.stderr.write(f"Error: {e}\n")
        return 1

    if root_sid != target_sid:
        print(f"Tagged root session '{root_sid}' (resolved from '{target_sid}') as '{norm}'")
    else:
        print(f"Tagged session '{root_sid}' as '{norm}'")
    return 0


def cmd_ls(args: argparse.Namespace) -> int:
    with open_store(args.tags_db, readonly=True) as conn:
        warn_retired_dir_tags(conn)
        s_tags = session_tags(conn)

    if args.counts:
        all_tags = sorted(set(s_tags.values()))
        if not all_tags:
            print("No tags defined.")
            return 0
        s_counts = collections.Counter(s_tags.values())
        print(f"{'tag':<36} {'sessions':>10}")
        print("-" * 47)
        for t in all_tags:
            print(f"{t:<36} {s_counts[t]:>10}")
    else:
        if not s_tags:
            print("No tags defined.")
            return 0
        print("Sessions:")
        for s, t in s_tags.items():
            print(f"  {s} -> {t}")
    return 0


def cmd_which(args: argparse.Namespace) -> int:
    """Print the tag a session's dollars are billed to, and where it came from.

    `ls` prints the raw mappings; it does not print the ANSWER, because the
    answer needs precedence (session tag > auto: fallback).
    Without this command a consumer has to reimplement that precedence, and a
    second implementation drifts from the chart — the tag shown next to a
    session would then disagree with the tag its dollars land under.

    Output is one tab-separated line — tag, source, resolved root session id,
    kind — so it is parseable without a JSON dependency. The root id is
    included because it is not always the id that was asked about: tags live
    on roots, and a subagent resolves to its parent.

    source (column 2) is 'manual' or 'auto' and is a FROZEN contract: pigeon's
    footer resolver (tag-resolver.ts parseWhich) reads it and deploys
    separately. kind (column 4) was added after, additively: 'session' (an
    explicit session tag) or 'auto' (the fallback).
    opencode-launch and pigeon /launch inherit a parent's tag only when kind
    is 'session'. A consumer that sees only three columns is talking to an
    older oc-tags and must treat the kind as unknown (do not inherit).
    Readers must tolerate further trailing columns.
    """
    target_sid = (args.session_id or os.environ.get("OPENCODE_SESSION_ID") or "").strip()
    if not target_sid:
        sys.stderr.write("Error: no session ID provided and OPENCODE_SESSION_ID is not set\n")
        return 1

    root_sid = target_sid
    directory: str | None = None
    if target_sid.startswith("em:"):
        # eternal-machinery spend ledger roots: em:<spend>
        with open_store(args.tags_db, readonly=True) as st:
            warn_retired_dir_tags(st)
            s_tags = session_tags(st)
        if target_sid in s_tags:
            tag, kind = s_tags[target_sid], "session"
        else:
            spend = target_sid[len("em:"):]
            if spend.startswith("agents/"):
                name = spend[len("agents/"):]
                tag = f"em-agents:{name}"
            elif spend.startswith("bench/"):
                name = spend[len("bench/"):]
                tag = f"em-bench:{name}"
            else:
                tag = f"em:{spend}"
            kind = "auto"
        print(f"{tag}\tmanual\t{target_sid}\t{kind}")
        return 0
    if target_sid.startswith("lgtm-goose:"):
        # lgtm's goose spend ledger roots: the chart bills them to lgtm-runs
        # unless tags.db names the root (read_lgtm_ledger).
        with open_store(args.tags_db, readonly=True) as st:
            warn_retired_dir_tags(st)
            s_tags = session_tags(st)
        if target_sid in s_tags:
            tag, kind = s_tags[target_sid], "session"
        else:
            tag, kind = LGTM_LEDGER_TAG, "auto"
        print(f"{tag}\tmanual\t{target_sid}\t{kind}")
        return 0
    if target_sid.startswith("goose:"):
        goose_sid = target_sid[len("goose:"):]
        goose_db = getattr(args, "goose_db", DEFAULT_GOOSE_DB)
        g_name = ""
        g_type = ""
        g_title = ""
        if goose_db and os.path.exists(goose_db):
            try:
                conn = connect_ro(goose_db)
                try:
                    s_rows = conn.execute(
                        """
                        WITH RECURSIVE ancestry(id, parent_session_id) AS (
                            SELECT id, parent_session_id FROM sessions WHERE id = ?
                            UNION ALL
                            SELECT s.id, s.parent_session_id FROM sessions s
                            JOIN ancestry a ON s.id = a.parent_session_id
                        )
                        SELECT s.id, s.parent_session_id, s.working_dir, s.name, s.session_type,
                               json_extract(s.recipe_json, '$.title')
                          FROM sessions s
                          JOIN ancestry a ON s.id = a.id
                        """,
                        (goose_sid,),
                    ).fetchall()
                    parents = {r[0]: r[1] for r in s_rows}
                    dirs = {r[0]: r[2] for r in s_rows}
                    names = {r[0]: r[3] for r in s_rows}
                    types = {r[0]: r[4] for r in s_rows}
                    titles = {r[0]: r[5] for r in s_rows}

                    root_raw = root_of(goose_sid, parents)
                    root_sid = f"goose:{root_raw}"
                    directory = dirs.get(root_raw)
                    g_name = names.get(root_raw) or ""
                    g_type = types.get(root_raw) or ""
                    g_title = titles.get(root_raw) or ""
                finally:
                    conn.close()
            except Exception as e:
                sys.stderr.write(f"which: goose-db unreadable ({e}); tag resolved without it\n")

        with open_store(args.tags_db, readonly=True) as st:
            warn_retired_dir_tags(st)
            s_tags = session_tags(st)

        if root_sid in s_tags:
            tag = s_tags[root_sid]
            source = "manual"
            kind = "session"
        else:
            tag = goose_auto_key(recipe_title=g_title, name=g_name, session_type=g_type)
            source = "auto"
            kind = "auto"

        safe_tag = " ".join(tag.split()) or tag
        print(f"{safe_tag}\t{source}\t{root_sid}\t{kind}")
        return 0

    # opencode.db supplies root resolution and the directory. Both are
    # refinements: without it a session tag still resolves, and the fallback is
    # the honest auto:no-dir rather than a wrong-but-plausible label. An absent
    # or unreadable DB is therefore degraded, not fatal — the caller is often a
    # notification path where one missing line beats an error.
    if os.path.exists(args.db):
        try:
            conn = connect_ro(args.db)
            try:
                s_rows = conn.execute("SELECT id, parent_id, directory FROM session").fetchall()
                parents = {r[0]: r[1] for r in s_rows}
                dirs = {r[0]: r[2] for r in s_rows}
                root_sid = root_of(target_sid, parents)
                directory = dirs.get(root_sid)
            finally:
                conn.close()
        except Exception as e:
            # stdout stays a parseable answer and the exit code stays 0 — the
            # caller is a notification footer, and one missing line beats an
            # error. But an unreadable DB and a genuinely untagged session
            # otherwise produce byte-identical output, so say so on stderr.
            sys.stderr.write(f"which: opencode.db unreadable ({e}); tag resolved without it\n")

    with open_store(args.tags_db, readonly=True) as st:
        warn_retired_dir_tags(st)
        s_tags = session_tags(st)

    tag, source, kind = effective_tag_kind(
        root_sid, directory, session_tag_map=s_tags
    )
    # Belt to normalise_tag's braces: a row written before that validator
    # existed can still hold a tab or a newline, and one such row would turn a
    # four-field answer into six fields or two lines.
    safe_tag = " ".join(tag.split()) or tag
    print(f"{safe_tag}\t{source}\t{root_sid}\t{kind}")
    return 0


def cmd_sessions(args: argparse.Namespace) -> int:
    """Print the session ids tagged `args.tag`, one per line.

    A MACHINE CONTRACT (the nvim stall-watch picker reads it): bare ids,
    newline-separated, nothing else on stdout. An unknown tag -- or no tags.db
    at all -- is an empty answer with exit 0, not an error: "nobody carries
    this tag" is a legitimate state. Only an invalid tag exits non-zero.

    Tags are stored on ROOT sessions (`set` resolves a subagent to its root),
    so these are root ids. This reads tags.db only; resolving an id to its
    tree is oc-session-list's job (`--ids`), not this tool's.
    """
    try:
        tag = normalise_tag(args.tag)
    except ValueError as e:
        sys.stderr.write(f"Error: {e}\n")
        return 1
    with open_store(args.tags_db, readonly=True) as st:
        warn_retired_dir_tags(st)
        ids = tagged_sessions(st, tag)
    for sid in ids:
        print(sid)
    return 0


def cmd_rm(args: argparse.Namespace) -> int:
    if args.target:
        with open_store(args.tags_db) as st:
            deleted = rm_session_tag(st, args.target)
        if deleted:
            print(f"Removed session tag for '{args.target}'")
            return 0
        msg = f"Error: no session tag found for '{args.target}'"
        hint = _unattributable_id_hint(args.target)
        if hint is not None:
            msg += f"\n{hint}"
        sys.stderr.write(f"{msg}\n")
        return 1

    sys.stderr.write("Error: specify session-id\n")
    return 1


def cmd_report(args: argparse.Namespace) -> int:
    try:
        providers = parse_providers(getattr(args, "provider", None))
    except ValueError as e:
        sys.stderr.write(f"Error: {e}\n")
        return 2
    backend = getattr(args, "backend", None)
    if backend and providers:
        sys.stderr.write(
            "Error: --backend builds the report from cfp events and cannot be combined with --provider\n"
        )
        return 2
    acct_usd = getattr(args, "account_weeks", None)
    if acct_usd is not None and acct_usd <= 0:
        sys.stderr.write("Error: --account-weeks DOLLARS must be positive\n")
        return 2
    if acct_usd is not None and not backend and not providers:
        sys.stderr.write(
            "Warning: --account-weeks is only meaningful with --provider or --backend; "
            "without one the total includes spend that does not draw on a Max account\n"
        )

    if backend:
        events_path = getattr(args, "cfp_events", None) or cfp_events_path()
        agg = load_cfp_aggregate(
            backend,
            events_path=events_path,
            db_path=args.db,
            tags_db=args.tags_db,
            days=args.days,
            goose_db=getattr(args, "goose_db", DEFAULT_GOOSE_DB),
            lgtm_ledger=getattr(args, "lgtm_ledger", None),
        )
    else:
        agg = load_aggregate(
            db_path=args.db,
            tags_db=args.tags_db,
            days=args.days,
            goose_db=getattr(args, "goose_db", DEFAULT_GOOSE_DB),
            lgtm_ledger=getattr(args, "lgtm_ledger", None),
            em_ledger_dir=getattr(args, "em_ledger_dir", None),
            providers=providers,
        )
    if getattr(args, "fold", None):
        agg = fold_aggregate(agg, [x.strip() for x in args.fold.split(",") if x.strip()])
    for w in agg.warnings:
        sys.stderr.write(f"{w}\n")

    win = agg.window
    since_str = win.since_str if win else ""
    until_str = win.until_str if win else ""

    print(f"Consumed at list price (USD) -- not billed.  Window: {since_str}..{until_str} (ET)")
    if backend:
        print(f"Source: cfp events, backend={backend} ({events_path}); opencode/goose/ledger rows not read")
    elif providers:
        print(f"Provider filter: {','.join(sorted(providers))} (lgtm/EM ledgers excluded)")
    print()

    if not agg.totals:
        print("No assistant messages found in this window.")
        return 0

    total_dollars = sum(agg.totals.values())
    if acct_usd is not None:
        width = 64
        print(f"{'tag':<36} {'total':>10} {'acct-wk':>8} {'share':>7}")
    else:
        width = 55
        print(f"{'tag':<36} {'total':>10} {'share':>7}")
    print("-" * width)
    for tag, dollars in agg.totals.items():
        share = (dollars / total_dollars * 100.0) if total_dollars > 0 else 0.0
        if acct_usd is not None:
            print(f"{tag:<36} {dollars:>10.2f} {agg.acct_usd.get(tag, 0.0) / acct_usd:>8.2f} {share:>6.1f}%")
        else:
            print(f"{tag:<36} {dollars:>10.2f} {share:>6.1f}%")
    print("-" * width)
    if acct_usd is not None:
        total_acct = sum(agg.acct_usd.get(t, 0.0) for t in agg.totals) / acct_usd
        print(f"{'total':<36} {total_dollars:>10.2f} {total_acct:>8.2f}\n")
        print(
            f"acct-wk = tokens priced at opus-5-5 list / ${acct_usd:g}; includes any "
            "usage-billed seat traffic (cloudbox), which draws no Max quota"
        )
        # Elapsed, not calendar: the window runs to the end of today, which is
        # still in progress, and dividing by the whole span would understate it.
        # And never earlier than the source's own start (cfp retention).
        start_ms = max(win.since_ms, agg.data_start_ms or 0) if win else 0
        elapsed_ms = (min(win.now_ms, win.until_ms) - start_ms) if win else 0
        weeks = elapsed_ms / (7 * 86_400_000)
        rate = f"{total_acct / weeks:.2f}" if weeks > 0 else "n/a"
        print(
            f"1 account-week = ${acct_usd:g} list price.  "
            f"{total_acct:.2f} account-weeks over {weeks * 7:.1f} days = "
            f"{rate} account-weeks/week"
        )
        print()
    else:
        print(f"{'total':<36} {total_dollars:>10.2f}\n")

    if agg.unpriced:
        unpriced_parts = []
        for model in sorted(agg.unpriced):
            info = agg.unpriced[model]
            msgs = info["messages"]
            toks = info["tokens"]
            if toks >= 1_000_000:
                tok_str = f"{toks / 1_000_000:.1f}M"
            elif toks >= 1_000:
                tok_str = f"{toks / 1_000:.1f}K"
            else:
                tok_str = str(toks)
            msg_str = "msg" if msgs == 1 else "msgs"
            unpriced_parts.append(f"{model} ({msgs} {msg_str}, {tok_str} tok)")
        print(f"Unpriced models: {', '.join(unpriced_parts)}")

    if agg.partial_bucket:
        print("Newest bucket is PARTIAL (in-flight turns carry no cost until they complete).")

    return 0


def cmd_top(args: argparse.Namespace) -> int:
    try:
        providers = parse_providers(getattr(args, "provider", None))
    except ValueError as e:
        sys.stderr.write(f"Error: {e}\n")
        return 2
    agg = load_aggregate(
        db_path=args.db,
        tags_db=args.tags_db,
        days=args.days,
        goose_db=getattr(args, "goose_db", DEFAULT_GOOSE_DB),
        lgtm_ledger=getattr(args, "lgtm_ledger", None),
        providers=providers,
    )
    for w in agg.warnings:
        sys.stderr.write(f"{w}\n")

    untagged = []
    for root_id, dollars in agg.root_totals.items():
        meta = agg.root_meta.get(root_id, {})
        if meta.get("source") == "auto" and dollars >= args.min and dollars > 0:
            untagged.append((dollars, root_id, meta.get("title") or "", meta.get("directory") or ""))

    untagged.sort(key=lambda item: (-item[0], item[1]))

    if not untagged:
        print("No untagged root sessions found.")
        return 0

    print(f"{'dollars':>10}  {'session_id':<32}  {'title':<40}  directory")
    print("-" * 110)
    for dollars, root_id, title, directory in untagged:
        d_str = f"${dollars:,.2f}"
        t_disp = title if len(title) <= 40 else title[:37] + "..."
        print(f"{d_str:>10}  {root_id:<32}  {t_disp:<40}  {directory}")

    return 0


def cmd_export_hourly(args: argparse.Namespace) -> int:
    since_ms = _iso_to_ms(args.since)
    until_ms = _iso_to_ms(args.until)
    if since_ms is None:
        sys.stderr.write(f"error: invalid --since timestamp: {args.since}\n")
        return 2
    if until_ms is None:
        sys.stderr.write(f"error: invalid --until timestamp: {args.until}\n")
        return 2
    warnings: list[str] = []
    rows, first_hour_utc = export_hourly(
        host=args.host,
        since_ms=since_ms,
        until_ms=until_ms,
        db_path=args.db,
        tags_db=args.tags_db,
        goose_db=getattr(args, "goose_db", DEFAULT_GOOSE_DB),
        lgtm_ledger=getattr(args, "lgtm_ledger", None),
        em_ledger_dir=getattr(args, "em_ledger_dir", None),
        cfp_events=getattr(args, "cfp_events", None),
        warnings=warnings,
    )
    for w in warnings:
        sys.stderr.write(f"Warning: {w}\n")
    for r in rows:
        print(json.dumps(r, sort_keys=True))
    if args.meta_out:
        with open(args.meta_out, "w", encoding="utf-8") as mf:
            json.dump({"first_hour_utc": first_hour_utc}, mf, sort_keys=True)
            mf.write("\n")
    return 0


def parse_args(argv: list[str]) -> argparse.Namespace:
    return build_parser().parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    try:
        args = parser.parse_args(sys.argv[1:] if argv is None else argv)
    except SystemExit as e:
        return e.code if isinstance(e.code, int) else 2

    if args.command in ("report", "top", "ls", "which", "sessions", "export-hourly"):
        try:
            if args.command == "report":
                return cmd_report(args)
            elif args.command == "top":
                return cmd_top(args)
            elif args.command == "ls":
                return cmd_ls(args)
            elif args.command == "which":
                return cmd_which(args)
            elif args.command == "sessions":
                return cmd_sessions(args)
            elif args.command == "export-hourly":
                return cmd_export_hourly(args)
        except BrokenPipeError:
            try:
                devnull = os.open(os.devnull, os.O_WRONLY)
                try:
                    os.dup2(devnull, sys.stdout.fileno())
                finally:
                    os.close(devnull)
            except Exception:
                pass
            return 0

    if args.command == "set":
        return cmd_set(args)
    elif args.command == "rm":
        return cmd_rm(args)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
