"""Tests for worker-scorecard. Run: python3 pkgs/worker-scorecard/test_worker_scorecard.py

Hermetic: sqlite fixtures in a temp dir, fake subprocess runner for
session-tags / psql, fake GitHub. Nothing here reads a real store.
"""

from __future__ import annotations

import datetime as dt
import io
import json
import os
import sqlite3
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace

sys.path.insert(0, str(Path(__file__).resolve().parent))

import worker_scorecard as ws  # noqa: E402

BRIEF = "You're working for Jonathan, sent by the goose program's stall-watch coordinator. Do X."
T0 = 1_794_000_000_000  # 2026-11-06-ish, ms


# --------------------------------------------------------------------------
# fixtures
# --------------------------------------------------------------------------


class TempDir(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = self.tmp.name

    def tearDown(self):
        self.tmp.cleanup()


def make_goose_db(path: str) -> sqlite3.Connection:
    con = sqlite3.connect(path)
    con.executescript("""
        CREATE TABLE sessions (id TEXT PRIMARY KEY, name TEXT, working_dir TEXT, created_at TIMESTAMP, parent_session_id TEXT,
                               model_config_json TEXT);
        CREATE TABLE messages (id INTEGER PRIMARY KEY AUTOINCREMENT, session_id TEXT, role TEXT, content_json TEXT,
                               created_timestamp INTEGER, metadata_json TEXT);
        CREATE TABLE usage_ledger (id INTEGER PRIMARY KEY AUTOINCREMENT, session_id TEXT, created_timestamp INTEGER, model TEXT,
                                   input_tokens INTEGER, output_tokens INTEGER, cache_read_tokens INTEGER, cache_write_tokens INTEGER);
    """)
    return con


def make_waits_db(path: str) -> sqlite3.Connection:
    con = sqlite3.connect(path)
    con.executescript("""
        CREATE TABLE wait (
            id TEXT PRIMARY KEY,
            kind TEXT,
            object TEXT,
            params TEXT,
            waiter_kind TEXT,
            waiter TEXT,
            registered_by TEXT,
            host TEXT,
            status TEXT,
            close_reason TEXT,
            created_at INT,
            updated_at INT,
            closed_at INT
        );
    """)
    return con


def insert_owner(
    con: sqlite3.Connection,
    wid: str,
    repo: str,
    number: int,
    waiter: str,
    *,
    status: str = "open",
    close_reason: str | None = None,
    created_at: int = 1_798_000_000,
    closed_at: int | None = -1,
    kind: str = "owner",
    waiter_kind: str = "session",
    obj: str | None = None,
    host: str = "cloudbox",
) -> None:
    if closed_at == -1:
        closed_at = None if status == "open" else created_at + 60
    con.execute(
        "INSERT INTO wait (id, kind, object, params, waiter_kind, waiter, registered_by, host, status, close_reason, created_at, updated_at, closed_at) "
        "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
        (
            wid,
            kind,
            obj if obj is not None else f"pr:{repo}#{number}",
            json.dumps({"repo": repo, "number": number}),
            waiter_kind,
            waiter,
            waiter.removeprefix("goose:") if waiter else "",
            host,
            status,
            close_reason,
            created_at,
            created_at,
            closed_at,
        ),
    )


def text(t, **kw):
    return {"type": "text", "text": t, **kw}


class FakeRun:
    """Stands in for subprocess.run: session-tags and psql."""

    def __init__(self, tagged=(), ledger_lines=(), psql_rc=0):
        self.tagged = list(tagged)
        self.ledger_lines = list(ledger_lines)
        self.psql_rc = psql_rc
        self.calls = []

    def __call__(self, args, **kw):
        self.calls.append(args)
        if args[0] == "session-tags":
            return SimpleNamespace(returncode=0, stdout="\n".join(self.tagged) + "\n", stderr="")
        if "psql" in args:
            return SimpleNamespace(returncode=self.psql_rc, stdout="\n".join(self.ledger_lines) + "\n", stderr="boom")
        raise AssertionError(f"unexpected command {args}")


class FakeGitHub(ws.GitHub):
    def __init__(self, prs=None, searches=None, pr_errors=None):
        self.prs = prs or {}
        self.searches = searches or []
        self.pr_errors = pr_errors or {}
        self.pr_calls = []
        self.queries = []

    def pr(self, repo, number):
        self.pr_calls.append((repo, number))
        if (repo, number) in self.pr_errors:
            raise self.pr_errors[(repo, number)]
        return self.prs.get((repo, number))

    def search_prs(self, query):
        self.queries.append(query)
        return self.searches


def pr_node(n, created, merged=None, state="MERGED", title="Fix it", head="b", commits=(), reviews=(), author="me"):
    return {"number": n, "title": title, "state": state, "createdAt": created, "mergedAt": merged,
            "headRefName": head, "author": {"login": author},
            "commits": {"nodes": [{"commit": c} for c in commits]},
            "reviews": {"nodes": list(reviews)}}


def iso(ms):
    return dt.datetime.fromtimestamp(ms / 1000, dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


# --------------------------------------------------------------------------
# brief parsing
# --------------------------------------------------------------------------


class TestBrief(unittest.TestCase):
    def test_arm_exact_line(self):
        self.assertEqual(ws.parse_arm("blah\nStage-1 arm: goose\nmore"), "goose")
        self.assertEqual(ws.parse_arm("Stage-1 arm: opencode"), "opencode")

    def test_arm_tolerant_forms(self):
        self.assertEqual(ws.parse_arm("**Arm:** GOOSE"), "goose")
        self.assertEqual(ws.parse_arm("arm=`opencode`"), "opencode")

    def test_no_arm(self):
        self.assertIsNone(ws.parse_arm("the A/B coin from 6w7i.1 and its arm"))
        self.assertIsNone(ws.parse_arm(""))

    def test_coordinator_brief_is_worker(self):
        self.assertTrue(ws.is_worker_brief(BRIEF))
        self.assertTrue(ws.is_worker_brief("You're working for Jonathan, sent by the lgtm program's stall-watch coordinator."))

    def test_mentioning_coordinators_is_not_a_worker(self):
        # A lead's brief for its own sub-worker talks about the coordinators.
        self.assertFalse(ws.is_worker_brief("goose-serve restarts kill about 22 stall-watch coordinators."))
        self.assertFalse(ws.is_worker_brief("please read this blog post"))

    def test_arm_marker_alone_makes_a_worker(self):
        self.assertTrue(ws.is_worker_brief("Do X.\nStage-1 arm: goose"))


# --------------------------------------------------------------------------
# step-ins
# --------------------------------------------------------------------------


class TestStepIns(unittest.TestCase):
    def test_classify(self):
        self.assertEqual(ws.classify_user_text('<swarm_message v="1" kind="chat" from="stall-watch" to="x">hi'), "swarm:stall-watch")
        self.assertEqual(ws.classify_user_text('<swarm_message v="1" from="lgtm-shepherd">'), "swarm:lgtm-shepherd")
        self.assertEqual(ws.classify_user_text("<beads-context>\n..."), "hook")
        self.assertEqual(ws.classify_user_text("<turn-context>..."), "hook")
        self.assertEqual(ws.classify_user_text("   "), "hook")
        self.assertEqual(ws.classify_user_text("merged please deploy"), "human")

    def test_count(self):
        msgs = [
            {"text": BRIEF},
            {"text": "<beads-context>", "synthetic": True},
            {"text": '<swarm_message v="1" from="stall-watch">nudge'},
            {"text": '<swarm_message v="1" from="lgtm-shepherd">merged'},
            {"text": "green light"},
            {"text": "", "compaction": True},
            {"text": "Resume for Jonathan: bead X ..."},  # agent-written resume prompt
            {"text": "<beads-context>", "synthetic": True},
            {"text": "please deploy"},
        ]
        self.assertEqual(ws.count_step_ins(msgs), (2, 1))

    def test_resume_skip_is_only_the_message_right_after_compaction(self):
        # The resume prompt is queued with the compaction, so it is the next
        # non-hook message. Once anything else arrives, a human text is human.
        msgs = [{"text": BRIEF}, {"text": "", "compaction": True},
                {"text": '<swarm_message from="stall-watch">'}, {"text": "hello"}]
        self.assertEqual(ws.count_step_ins(msgs), (1, 1))

    def test_brief_not_counted(self):
        self.assertEqual(ws.count_step_ins([{"text": "please do X"}]), (0, 0))


# --------------------------------------------------------------------------
# pricing
# --------------------------------------------------------------------------


class TestPricing(unittest.TestCase):
    def test_claude_card(self):
        t = ws.Tokens(input=1_000_000, output=1_000_000, cache_read=1_000_000, cache_write=1_000_000)
        self.assertAlmostEqual(ws.price(t, ws.CLAUDE_CARD), 4 + 20 + 0.2 + 5)

    def test_claude_cost_warns_for_non_opus(self):
        w = []
        calls = [ws.Call("s", 0, "claude-opus-5-5@default", ws.Tokens(output=1_000_000, calls=1)),
                 ws.Call("s", 0, "claude-fable-5-2@default", ws.Tokens(output=1_000_000, calls=1))]
        self.assertAlmostEqual(ws.claude_cost(calls, w), 40.0)
        self.assertEqual(len(w), 1)
        self.assertIn("claude-fable-5-2@default", w[0])

    def test_gemini_ledger_only(self):
        w = []
        led = [{"client_session_id": "a", "ts_ms": 100, "model": "gemini-3.8-flash", "dollars": 0.5},
               {"client_session_id": "a", "ts_ms": 200, "model": "gemini-3.8-flash", "dollars": 0.25}]
        calls = [ws.Call("a", 150, "gemini-3.8-flash", ws.Tokens(input=10**6, calls=1))]
        self.assertEqual(ws.gemini_cost(calls, led, w), (0.75, 2, 0))
        self.assertEqual(w, [])

    def test_gemini_card_only(self):
        calls = [ws.Call("a", 1, "gemini-3.8-flash", ws.Tokens(input=10**6, output=10**6, cache_read=10**6, calls=1))]
        usd, nl, nc = ws.gemini_cost(calls, [], [])
        self.assertAlmostEqual(usd, 0.75 + 3.75 + 0.075)
        self.assertEqual((nl, nc), (0, 1))

    def test_gemini_split_at_first_ledger_row(self):
        # Headers started mid-session: calls before the first ledger row are carded.
        led = [{"client_session_id": "a", "ts_ms": 10_000, "model": "gemini-3.8-flash", "dollars": 1.0}]
        calls = [ws.Call("a", 1_000, "gemini-3.8-flash", ws.Tokens(input=10**6, calls=1)),
                 ws.Call("a", 10_500, "gemini-3.8-flash", ws.Tokens(input=10**6, calls=1)),
                 ws.Call("b", 20_000, "gemini-3.8-flash", ws.Tokens(input=10**6, calls=1))]
        usd, nl, nc = ws.gemini_cost(calls, led, [])
        self.assertAlmostEqual(usd, 1.0 + 0.75 + 0.75)
        self.assertEqual((nl, nc), (1, 2))

    def test_gemini_null_dollar_row_priced_from_card(self):
        # The gateway ledgers tokens with NULL dollars for models its own price
        # table lacks (gemini-4-neon on day one). Price those rows from the card.
        w = []
        led = [{"client_session_id": "a", "ts_ms": 1, "model": "gemini-4-neon", "dollars": None,
                "tokens": ws.Tokens(input=1_000_000, output=100_000, cache_read=2_000_000), "region": "global"},
               {"client_session_id": "a", "ts_ms": 2, "model": "gemini-4-neon", "dollars": None,
                "tokens": ws.Tokens(input=1_000_000), "region": "us-east5"}]
        usd, nl, nc = ws.gemini_cost([], led, w)
        self.assertAlmostEqual(usd, (3.0 + 1.5 + 0.3) + 3.0 * 1.1)
        self.assertEqual((nl, nc, w), (2, 0, []))

    def test_gemini_unpriced_warns(self):
        w = []
        led = [{"client_session_id": "a", "ts_ms": 1, "model": "gemini-3.8-flash", "dollars": None}]
        calls = [ws.Call("b", 1, "gemini-4-carbon", ws.Tokens(input=1, calls=1))]
        self.assertEqual(ws.gemini_cost(calls, led, w), (0.0, 0, 0))
        self.assertEqual(len(w), 2)

    def test_gemini_38_flash_dated_phases(self):
        t_intro = int(dt.datetime(2026, 12, 31, 23, 59, 59, tzinfo=dt.timezone.utc).timestamp() * 1000)
        t_std = int(dt.datetime(2027, 1, 1, 0, 0, 0, tzinfo=dt.timezone.utc).timestamp() * 1000)

        # 1. Card-only calls
        call_intro = [ws.Call("a", t_intro, "gemini-3.8-flash", ws.Tokens(input=10**6, output=10**6, cache_read=10**6, calls=1))]
        usd, nl, nc = ws.gemini_cost(call_intro, [], [])
        self.assertAlmostEqual(usd, 0.75 + 3.75 + 0.075)
        self.assertEqual((nl, nc), (0, 1))

        call_std = [ws.Call("a", t_std, "gemini-3.8-flash", ws.Tokens(input=10**6, output=10**6, cache_read=10**6, calls=1))]
        usd, nl, nc = ws.gemini_cost(call_std, [], [])
        self.assertAlmostEqual(usd, 1.50 + 7.50 + 0.15)
        self.assertEqual((nl, nc), (0, 1))

        # 2. NULL-dollar ledger row fallback
        led_intro = [{"client_session_id": "a", "ts_ms": t_intro, "model": "gemini-3.8-flash", "dollars": None,
                      "tokens": ws.Tokens(input=10**6, output=10**6, cache_read=10**6), "region": "global"}]
        usd, nl, nc = ws.gemini_cost([], led_intro, [])
        self.assertAlmostEqual(usd, 0.75 + 3.75 + 0.075)
        self.assertEqual((nl, nc), (1, 0))

        led_std = [{"client_session_id": "a", "ts_ms": t_std, "model": "gemini-3.8-flash", "dollars": None,
                    "tokens": ws.Tokens(input=10**6, output=10**6, cache_read=10**6), "region": "global"}]
        usd, nl, nc = ws.gemini_cost([], led_std, [])
        self.assertAlmostEqual(usd, 1.50 + 7.50 + 0.15)
        self.assertEqual((nl, nc), (1, 0))

    def test_gemini_helium_dated_phases(self):
        t_before = int(dt.datetime(2027, 1, 11, 23, 59, 59, tzinfo=dt.timezone.utc).timestamp() * 1000)
        t_after = int(dt.datetime(2027, 1, 12, 0, 0, 0, tzinfo=dt.timezone.utc).timestamp() * 1000)

        toks = ws.Tokens(input=10**6, output=10**6, cache_read=10**6, cache_write=10**6)

        # 1. Card-only calls before vs after cache-write pricing
        call_before = [ws.Call("a", t_before, "gemini-helium", toks)]
        usd, nl, nc = ws.gemini_cost(call_before, [], [])
        self.assertAlmostEqual(usd, 1.50 + 7.50 + 0.075 + 0.0)
        self.assertEqual((nl, nc), (0, 1))

        call_after = [ws.Call("a", t_after, "gemini-helium", toks)]
        usd, nl, nc = ws.gemini_cost(call_after, [], [])
        self.assertAlmostEqual(usd, 1.50 + 7.50 + 0.075 + 1.875)
        self.assertEqual((nl, nc), (0, 1))

        # 2. NULL-dollar ledger row fallback (global)
        led_before_global = [{"client_session_id": "a", "ts_ms": t_before, "model": "gemini-helium", "dollars": None,
                              "tokens": toks, "region": "global"}]
        usd, nl, nc = ws.gemini_cost([], led_before_global, [])
        self.assertAlmostEqual(usd, 1.50 + 7.50 + 0.075 + 0.0)
        self.assertEqual((nl, nc), (1, 0))

        led_after_global = [{"client_session_id": "a", "ts_ms": t_after, "model": "gemini-helium", "dollars": None,
                             "tokens": toks, "region": "global"}]
        usd, nl, nc = ws.gemini_cost([], led_after_global, [])
        self.assertAlmostEqual(usd, 1.50 + 7.50 + 0.075 + 1.875)
        self.assertEqual((nl, nc), (1, 0))

        # 3. NULL-dollar ledger row fallback (non-global, +10%)
        led_before_nonglobal = [{"client_session_id": "a", "ts_ms": t_before, "model": "gemini-helium", "dollars": None,
                                 "tokens": toks, "region": "us-east5"}]
        usd, nl, nc = ws.gemini_cost([], led_before_nonglobal, [])
        self.assertAlmostEqual(usd, (1.50 + 7.50 + 0.075 + 0.0) * 1.1)
        self.assertEqual((nl, nc), (1, 0))

        led_after_nonglobal = [{"client_session_id": "a", "ts_ms": t_after, "model": "gemini-helium", "dollars": None,
                                "tokens": toks, "region": "us-east5"}]
        usd, nl, nc = ws.gemini_cost([], led_after_nonglobal, [])
        self.assertAlmostEqual(usd, (1.50 + 7.50 + 0.075 + 1.875) * 1.1)
        self.assertEqual((nl, nc), (1, 0))

    def test_gemini_card_for_dated_resolution(self):
        t_intro = int(dt.datetime(2026, 12, 31, 23, 59, 59, tzinfo=dt.timezone.utc).timestamp() * 1000)
        t_std = int(dt.datetime(2027, 1, 1, 0, 0, 0, tzinfo=dt.timezone.utc).timestamp() * 1000)
        card_intro = ws.gemini_card_for("gemini-3.8-flash", t_intro)
        card_std = ws.gemini_card_for("gemini-3.8-flash", t_std)
        self.assertIsNotNone(card_intro)
        self.assertIsNotNone(card_std)
        self.assertEqual((card_intro["input"], card_intro["output"], card_intro["cache_read"]), (0.75, 3.75, 0.075))
        self.assertEqual((card_std["input"], card_std["output"], card_std["cache_read"]), (1.5, 7.5, 0.15))

        t_before = int(dt.datetime(2027, 1, 11, 23, 59, 59, tzinfo=dt.timezone.utc).timestamp() * 1000)
        t_after = int(dt.datetime(2027, 1, 12, 0, 0, 0, tzinfo=dt.timezone.utc).timestamp() * 1000)
        card_before = ws.gemini_card_for("gemini-helium", t_before)
        card_after = ws.gemini_card_for("gemini-helium", t_after)
        self.assertIsNotNone(card_before)
        self.assertIsNotNone(card_after)
        self.assertEqual((card_before["input"], card_before["output"], card_before["cache_read"], card_before["cache_write"]),
                         (1.5, 7.5, 0.075, 0.0))
        self.assertEqual(card_after["cache_write"], 1.875)

        # Strips @tag
        card_tagged = ws.gemini_card_for("gemini-helium@default", t_after)
        self.assertEqual(card_tagged, card_after)

        # Undated dict model returns directly
        card_neon = ws.gemini_card_for("gemini-4-neon", t_std)
        self.assertEqual(card_neon, ws.GEMINI_CARD["gemini-4-neon"])

        # Unknown model returns None
        self.assertIsNone(ws.gemini_card_for("unknown-model", t_std))


# --------------------------------------------------------------------------
# PR ownership (agent-wait waits.db)
# --------------------------------------------------------------------------


class TestOwnerRegistry(TempDir):
    def test_open_owner_loaded(self):
        p = os.path.join(self.dir, "waits.db")
        con = make_waits_db(p)
        insert_owner(con, "w1", "o/r", 1, "goose:20261223_1")
        insert_owner(con, "w2", "o/r", 2, "gse_remote_uuid", host="devbox")
        con.commit()
        con.close()
        w = []
        owners = ws.load_pr_owners(p, w)
        self.assertEqual(owners, {
            ("o/r", 1): ws.OwnerRecord("goose:20261223_1", "open", None),
            ("o/r", 2): ws.OwnerRecord("gse_remote_uuid", "open", None),
        })
        self.assertEqual(w, [])

    def test_ignores_non_owner_and_non_session_rows(self):
        p = os.path.join(self.dir, "waits.db")
        con = make_waits_db(p)
        insert_owner(con, "w1", "o/r", 1, "goose:20261223_1")
        insert_owner(con, "w2", "o/r", 2, "goose:20261223_1", kind="pr")
        insert_owner(con, "w3", "o/r", 3, "shepherd", waiter_kind="program")
        con.commit()
        con.close()
        self.assertEqual(ws.load_pr_owners(p, []), {("o/r", 1): ws.OwnerRecord("goose:20261223_1", "open", None)})

    def test_ignores_superseded_and_ranks_open_over_expired_over_cancelled(self):
        p = os.path.join(self.dir, "waits.db")
        con = make_waits_db(p)
        # Handed off: A superseded by B -> only B owns o/r#1 (no double count).
        insert_owner(con, "w1", "o/r", 1, "goose:A", status="closed", close_reason="superseded", created_at=100)
        insert_owner(con, "w2", "o/r", 1, "goose:B", status="open", created_at=200)
        # Cancelled record kept with closed_at_ms so attribute_prs can gate on post-merge cleanup.
        insert_owner(con, "w3", "o/r", 2, "goose:A", status="cancelled", close_reason="PR merged", created_at=100, closed_at=500)
        # Expired beats cancelled even if cancelled has a later created_at.
        insert_owner(con, "w4", "o/r", 3, "goose:A", status="closed", close_reason="expired", created_at=100, closed_at=900)
        insert_owner(con, "w5", "o/r", 3, "goose:B", status="cancelled", close_reason="cancelled", created_at=200, closed_at=210)
        # Open beats cancelled even if cancelled has a later created_at.
        insert_owner(con, "w6", "o/r", 4, "goose:A", status="open", created_at=100)
        insert_owner(con, "w7", "o/r", 4, "goose:B", status="cancelled", close_reason="cancelled", created_at=200, closed_at=210)
        con.commit()
        con.close()
        self.assertEqual(ws.load_pr_owners(p, []), {
            ("o/r", 1): ws.OwnerRecord("goose:B", "open", None),
            ("o/r", 2): ws.OwnerRecord("goose:A", "cancelled", 500_000),
            ("o/r", 3): ws.OwnerRecord("goose:A", "expired", 900_000),
            ("o/r", 4): ws.OwnerRecord("goose:A", "open", None),
        })

    def test_expired_owner_counts_unless_open_owner_exists(self):
        p = os.path.join(self.dir, "waits.db")
        con = make_waits_db(p)
        # Expired after 90 days with no newer open owner: still counts for historical reports.
        insert_owner(con, "w1", "o/r", 1, "goose:A", status="closed", close_reason="expired", created_at=100, closed_at=200)
        # Expired row superseded later by a new open owner (different repo casing): open owner wins globally.
        insert_owner(con, "w2", "o/r", 2, "goose:A", status="closed", close_reason="expired", created_at=100, closed_at=200)
        insert_owner(con, "w3", "O/R", 2, "goose:X", status="open", created_at=200)
        con.commit()
        con.close()
        self.assertEqual(ws.load_pr_owners(p, []), {
            ("o/r", 1): ws.OwnerRecord("goose:A", "expired", 200_000),
            ("O/R", 2): ws.OwnerRecord("goose:X", "open", None),
        })

    def test_case_insensitive_dedup_latest_created_then_id_wins(self):
        p = os.path.join(self.dir, "waits.db")
        con = make_waits_db(p)
        insert_owner(con, "wa", "Org/Repo", 7, "goose:A", created_at=100)
        insert_owner(con, "wb", "org/repo", 7, "goose:B", created_at=200)
        # Same created_at: higher id wins (matches agentwait/cli.py ORDER BY created_at DESC, id DESC).
        insert_owner(con, "w1", "o/r", 8, "goose:A", created_at=300)
        insert_owner(con, "w2", "o/r", 8, "goose:B", created_at=300)
        con.commit()
        con.close()
        self.assertEqual(ws.load_pr_owners(p, []), {
            ("org/repo", 7): ws.OwnerRecord("goose:B", "open", None),
            ("o/r", 8): ws.OwnerRecord("goose:B", "open", None),
        })

    def test_skips_malformed_object_and_empty_waiter(self):
        p = os.path.join(self.dir, "waits.db")
        con = make_waits_db(p)
        insert_owner(con, "w1", "o/r", 1, "goose:A")
        insert_owner(con, "w2", "o/r", 2, "goose:A", obj="pr:no-slash#2")
        insert_owner(con, "w3", "o/r", 3, "goose:A", obj="pr:o/r#0")
        insert_owner(con, "w4", "o/r", 4, "goose:A", obj="not-a-pr")
        insert_owner(con, "w5", "o/r", 5, "")
        con.commit()
        con.close()
        self.assertEqual(ws.load_pr_owners(p, []), {("o/r", 1): ws.OwnerRecord("goose:A", "open", None)})

    def test_missing_waits_db_warns_and_returns_none(self):
        w = []
        self.assertIsNone(ws.load_pr_owners(os.path.join(self.dir, "missing.db"), w))
        self.assertTrue(any("PRs not counted" in m for m in w))

    def test_corrupt_waits_db_warns_and_returns_none(self):
        p = os.path.join(self.dir, "corrupt.db")
        with open(p, "w") as f:
            f.write("not a sqlite database")
        w = []
        self.assertIsNone(ws.load_pr_owners(p, w))
        self.assertTrue(any("PRs not counted" in m for m in w))


# --------------------------------------------------------------------------
# PR outcomes
# --------------------------------------------------------------------------


class TestOutcome(unittest.TestCase):
    def test_states(self):
        self.assertEqual(ws.pr_outcome(pr_node(1, iso(0), merged=iso(1)))["state"], "merged")
        self.assertEqual(ws.pr_outcome(pr_node(1, iso(0), state="CLOSED"))["state"], "closed")
        self.assertEqual(ws.pr_outcome(pr_node(1, iso(0), state="OPEN"))["state"], "open")

    def test_ci_red_and_review_fixes(self):
        commits = [
            {"oid": "a", "committedDate": iso(1000), "statusCheckRollup": {"state": "FAILURE"}},
            {"oid": "b", "committedDate": iso(5000), "statusCheckRollup": {"state": "ERROR"}},
            {"oid": "c", "committedDate": iso(9000), "statusCheckRollup": {"state": "SUCCESS"}},
            {"oid": "d", "committedDate": iso(12000), "statusCheckRollup": None},
        ]
        reviews = [{"author": {"login": "me"}, "submittedAt": iso(2000), "state": "COMMENTED"},  # author: ignored
                   {"author": {"login": "gemini-code-assist"}, "submittedAt": iso(6000), "state": "COMMENTED"}]
        o = ws.pr_outcome(pr_node(1, iso(0), merged=iso(20000), commits=commits, reviews=reviews))
        self.assertEqual(o["ci_red"], 2)
        self.assertEqual(o["review_fixes"], 2)

    def test_is_revert_of(self):
        self.assertTrue(ws.is_revert_of({"title": 'Revert "Fix it"', "body": ""}, "o/r", 5, "Fix it"))
        self.assertTrue(ws.is_revert_of({"title": "Revert the thing", "body": "Reverts o/r#5"}, "o/r", 5, "x"))
        self.assertFalse(ws.is_revert_of({"title": "Revert the thing", "body": "Reverts o/r#55"}, "o/r", 5, "x"))
        self.assertFalse(ws.is_revert_of({"title": "Fix it again", "body": "#5"}, "o/r", 5, "Fix it"))

    def test_attribute_prs_end_to_end(self):
        owners = {
            ("o/r", 1): ws.OwnerRecord("goose:W", "open", None),
            ("o/r", 2): ws.OwnerRecord("goose:X", "open", None),
        }
        gh = FakeGitHub(
            prs={("o/r", 1): pr_node(1, iso(2_000), merged=iso(100_000)),
                 ("o/r", 2): pr_node(2, iso(4_000), state="OPEN")},
            searches=[{"number": 9, "title": 'Revert "Fix it"', "body": "", "createdAt": iso(200_000)}])
        out = ws.attribute_prs(owners, {"goose:W"}, gh, [])
        self.assertEqual([(p["number"], p["state"], p["reverted"]) for p in out["goose:W"]], [(1, "merged", True)])
        self.assertEqual(gh.pr_calls, [("o/r", 1)])
        self.assertIn("repo:o/r is:pr revert in:title", gh.queries[0])

    def test_cancelled_owner_counts_only_after_merge(self):
        owners = {
            # Cancelled post-merge (housekeeping): counts.
            ("o/r", 1): ws.OwnerRecord("goose:W", "cancelled", 150_000),
            # Cancelled right at merge second: counts.
            ("o/r", 2): ws.OwnerRecord("goose:W", "cancelled", 100_000),
            # Cancelled BEFORE merge (mistaken --watch undone): excluded.
            ("o/r", 3): ws.OwnerRecord("goose:W", "cancelled", 90_000),
            # Cancelled on unmerged closed PR (wrong PR number): excluded.
            ("o/r", 4): ws.OwnerRecord("goose:W", "cancelled", 150_000),
            # Cancelled with missing closed_at: excluded.
            ("o/r", 5): ws.OwnerRecord("goose:W", "cancelled", None),
        }
        gh = FakeGitHub(prs={
            ("o/r", 1): pr_node(1, iso(2_000), merged=iso(100_000)),
            ("o/r", 2): pr_node(2, iso(2_000), merged=iso(100_000)),
            ("o/r", 3): pr_node(3, iso(2_000), merged=iso(100_000)),
            ("o/r", 4): pr_node(4, iso(2_000), merged=None, state="CLOSED"),
            ("o/r", 5): pr_node(5, iso(2_000), merged=iso(100_000)),
        })
        out = ws.attribute_prs(owners, {"goose:W"}, gh, [])
        self.assertEqual([p["number"] for p in out["goose:W"]], [1, 2])

    def test_revert_outside_seven_days_does_not_count(self):
        owners = {("o/r", 1): ws.OwnerRecord("goose:W", "open", None)}
        gh = FakeGitHub(prs={("o/r", 1): pr_node(1, iso(2_000), merged=iso(100_000))},
                        searches=[{"number": 9, "title": 'Revert "Fix it"', "body": "", "createdAt": iso(100_000 + 8 * 86400_000)}])
        self.assertFalse(ws.attribute_prs(owners, {"goose:W"}, gh, [])["goose:W"][0]["reverted"])

    def test_github_lookup_error_warns_and_continues(self):
        owners = {
            ("o/r", 1): ws.OwnerRecord("goose:W", "open", None),
            ("o/r", 2): ws.OwnerRecord("goose:W", "open", None),
        }
        gh = FakeGitHub(prs={("o/r", 2): pr_node(2, iso(2_000), merged=iso(10_000))},
                        pr_errors={("o/r", 1): RuntimeError("boom")})
        w = []
        out = ws.attribute_prs(owners, {"goose:W"}, gh, w)
        self.assertEqual([p["number"] for p in out["goose:W"]], [2])
        self.assertTrue(any("o/r#1: GitHub lookup failed" in m for m in w))


# --------------------------------------------------------------------------
# harness loaders
# --------------------------------------------------------------------------


class TestGooseLoader(TempDir):
    def test_inclusive_input_and_messages(self):
        path = os.path.join(self.dir, "g.db")
        con = make_goose_db(path)
        con.execute("INSERT INTO sessions VALUES ('20261117_4','w','/w','2026-11-17 02:15:50',NULL,NULL)")
        con.execute("INSERT INTO sessions VALUES ('20261117_5','d','/w','2026-11-17 02:16:00','20261117_4',NULL)")
        con.execute("INSERT INTO sessions VALUES ('20261117_9','x','/w','2026-11-17 02:16:00',NULL,NULL)")
        L = "INSERT INTO usage_ledger (session_id,created_timestamp,model,input_tokens,output_tokens,cache_read_tokens,cache_write_tokens) VALUES (?,?,?,?,?,?,?)"
        con.execute(L, ("20261117_4", 1_794_900_000, "claude-opus-5-5", 1000, 10, 700, 200))
        con.execute(L, ("20261117_5", 1_794_900_010, "gemini-3.8-flash", 500, 5, 400, None))
        con.execute(L, ("20261117_4", 1_794_900_020, None, 99, 9, 0, 0))  # carried_forward
        con.execute(L, ("20261117_9", 1_794_900_020, "claude-opus-5-5", 5, 5, 0, 0))
        M = "INSERT INTO messages (session_id,role,content_json,created_timestamp,metadata_json) VALUES (?,?,?,?,?)"
        vis = json.dumps({"userVisible": True, "agentVisible": True})
        con.execute(M, ("20261117_4", "user", json.dumps([text("<turn-context>x")]), 1_794_900_000,
                        json.dumps({"userVisible": False, "agentVisible": True, "turnContext": True})))
        con.execute(M, ("20261117_4", "user", json.dumps([text(BRIEF + "\nStage-1 arm: goose")]), 1_794_900_000, vis))
        con.execute(M, ("20261117_4", "user", json.dumps([{"type": "toolResponse", "id": "c"}]), 1_794_900_005, vis))
        con.execute(M, ("20261117_4", "assistant", json.dumps([text("ok")]), 1_794_900_006, vis))
        con.execute(M, ("20261117_4", "user", json.dumps([text("please deploy")]), 1_794_903_600, vis))
        con.execute(M, ("20261117_5", "user", json.dumps([text("delegate prompt")]), 1_794_900_001, vis))
        con.commit()
        w = []
        ro_con = ws._ro(path)
        s = ws.load_goose_session(ro_con, "goose:20261117_4", w)
        ro_con.close()
        con.close()
        self.assertEqual(s.native_id, "20261117_4")
        self.assertEqual(sorted(s.tree), ["20261117_4", "20261117_5"])
        t = s.claude_calls[0].tokens
        self.assertEqual((t.input, t.output, t.cache_read, t.cache_write), (100, 10, 700, 200))
        g = s.gemini_calls[0].tokens
        self.assertEqual((g.input, g.cache_read, g.cache_write), (100, 400, 0))
        self.assertEqual(len(w), 1)
        self.assertTrue(s.brief.startswith("You're working"))
        self.assertEqual(ws.parse_arm(s.brief), "goose")
        self.assertEqual(ws.count_step_ins(s.user_msgs), (1, 0))
        self.assertEqual(s.last_ms - s.first_ms, 3_600_000)
        self.assertEqual(s.created_ms, int(dt.datetime(2026, 11, 17, 2, 15, 50, tzinfo=dt.timezone.utc).timestamp() * 1000))


class TestGooseCompaction(TempDir):
    """Real goose shape (sessions.db, 2026-10): compaction flips every earlier
    message to agentVisible false, writes a userVisible-false summary row, and
    queues the resume prompt as a steer."""

    def test_brief_and_replies_survive_compaction(self):
        path = os.path.join(self.dir, "g.db")
        con = make_goose_db(path)
        cfg = json.dumps({"model_name": "claude-opus-5-5", "request_params": {"cache_ttl": "1h"}})
        con.execute("INSERT INTO sessions VALUES ('20261120_7','w','/w','2026-11-20 00:00:00',NULL,?)", (cfg,))
        M = "INSERT INTO messages (session_id,role,content_json,created_timestamp,metadata_json) VALUES (?,?,?,?,?)"
        old = json.dumps({"userVisible": True, "agentVisible": False})
        rows = [
            (BRIEF + "\nStage-1 arm: goose", old),
            ("<turn-context>x", json.dumps({"userVisible": False, "agentVisible": False, "turnContext": True})),
            ("green light", old),
            ('<swarm_message v="1" kind="chat" from="gse_abc" to="20261120_7">From stall-watch\'s coordinator for goose, working for Jonathan.', old),
            ('<swarm_message v="1" kind="chat" from="gse_abc" to="20261120_7">honk coordinator here', old),
            ("# Conversation Summary\n...", json.dumps({"userVisible": False, "agentVisible": True})),
            ("You are goose session 20261120_7, resuming after a self-compaction", json.dumps({"userVisible": True, "agentVisible": True, "steer": True})),
            ("*skip", json.dumps({"userVisible": True, "agentVisible": True, "steer": True})),
            ("merged, please deploy", json.dumps({"userVisible": True, "agentVisible": True})),
        ]
        for i, (t, meta) in enumerate(rows):
            con.execute(M, ("20261120_7", "user", json.dumps([text(t)]), 1_795_000_000 + i, meta))
        L = "INSERT INTO usage_ledger (session_id,created_timestamp,model,input_tokens,output_tokens,cache_read_tokens,cache_write_tokens) VALUES (?,?,?,?,?,?,?)"
        con.execute(L, ("20261120_7", 1_795_000_001, "claude-opus-5-5", 1_000_000, 0, 0, 1_000_000))
        con.commit()
        ro_con = ws._ro(path)
        s = ws.load_goose_session(ro_con, "goose:20261120_7", [])
        ro_con.close()
        con.close()
        self.assertTrue(ws.is_worker_brief(s.brief))
        self.assertEqual(ws.parse_arm(s.brief), "goose")
        # green light, *skip, merged please deploy; the resume steer is not Jonathan
        self.assertEqual(ws.count_step_ins(s.user_msgs), (3, 1))
        # 1h cache writes at 8 $/M, not 5
        self.assertAlmostEqual(ws.claude_cost(s.claude_calls, []), 8.0)


class TestReviewFixes(unittest.TestCase):
    def test_ledger_rows_bounded_by_session_lifetime(self):
        # Another goose store reuses the id 20261117_1 at the same gateway.
        sess = ws.Session("goose:20261117_1", "goose", "20261117_1", created_ms=0)
        sess.tree = ["20261117_1"]
        sess.spans = {"20261117_1": (100_000, 200_000)}
        sess.gemini_calls = []
        led = [{"client_session_id": "20261117_1", "ts_ms": 150_000, "model": "gemini-3.8-flash", "dollars": 1.0},
               {"client_session_id": "20261117_1", "ts_ms": 9_000_000, "model": "gemini-3.8-flash", "dollars": 50.0},
               {"client_session_id": "20261117_1", "ts_ms": 90_000, "model": "gemini-3.8-flash", "dollars": 50.0}]
        r = ws.build_row(sess, led, [], [])
        self.assertAlmostEqual(r.gemini_usd, 1.0)

    def test_stallwatch_payload_from_coordinator_id(self):
        self.assertEqual(ws.classify_user_text(
            '<swarm_message v="1" from="gse_x" to="y">stall-watch here, checking in'), "swarm:stall-watch")
        self.assertEqual(ws.classify_user_text(
            '<swarm_message v="1" from="gse_x" to="y">honk coordinator re: x'), "swarm:gse_x")


# --------------------------------------------------------------------------
# ledger fetch
# --------------------------------------------------------------------------


class TestLedger(unittest.TestCase):
    def test_parse_and_sanitise(self):
        run = FakeRun(ledger_lines=["ses_a\t1000\tgemini-3.8-flash\t0.5\t10\t2\t30\t0\tglobal",
                                    "ses_a\t2000\tgemini-4-carbon\t\t\t\t\t\tglobal"])
        rows = ws.fetch_gemini_ledger(["ses_a", "bad'; drop table x;--"], "psql -U x", run)
        self.assertEqual(rows, [{"client_session_id": "ses_a", "ts_ms": 1000, "model": "gemini-3.8-flash", "dollars": 0.5,
                                 "tokens": ws.Tokens(input=10, output=2, cache_read=30, calls=1), "region": "global"},
                                {"client_session_id": "ses_a", "ts_ms": 2000, "model": "gemini-4-carbon", "dollars": None,
                                 "tokens": None, "region": "global"}])
        sql = run.calls[0][-1]
        self.assertIn("'ses_a'", sql)
        self.assertNotIn("drop", sql)

    def test_failure_returns_none(self):
        self.assertIsNone(ws.fetch_gemini_ledger(["ses_a"], "psql", FakeRun(psql_rc=2)))

    def test_no_ids_no_query(self):
        run = FakeRun()
        self.assertEqual(ws.fetch_gemini_ledger([], "psql", run), [])
        self.assertEqual(run.calls, [])


# --------------------------------------------------------------------------
# summary and CLI
# --------------------------------------------------------------------------


def row(arm, usd, states):
    return ws.Row("w", "opencode", arm, False, 0, 1.0, usd, 0.0, 0, 0,
                  [{"state": s, "reverted": False, "ci_red": 0, "review_fixes": 0} for s in states], 0, 0, "t")


class TestSummary(unittest.TestCase):
    def test_total_over_merged_counts_abandoned_cost(self):
        s = ws.summarize([row("goose", 10, ["merged", "merged"]), row("goose", 6, []), row("opencode", 3, ["closed"])])
        g = next(a for a in s if a["arm"] == "goose")
        self.assertEqual((g["workers"], g["workers_with_merge"], g["merged"]), (3 - 1, 1, 2))
        self.assertAlmostEqual(g["usd_per_merged_pr"], 8.0)
        o = next(a for a in s if a["arm"] == "opencode")
        self.assertIsNone(o["usd_per_merged_pr"])


class TestArgs(unittest.TestCase):
    def test_days_positive(self):
        with self.assertRaises(SystemExit):
            ws.parse_args(["goose", "--days", "0"])

    def test_until_needs_since(self):
        with self.assertRaises(SystemExit):
            ws.parse_args(["goose", "--days", "3", "--until", "2026-11-01"])

    def test_window(self):
        now = dt.datetime(2026, 11, 17, tzinfo=dt.timezone.utc)
        a = ws.parse_args(["goose"])
        s, e = ws.window_ms(a, now)
        self.assertEqual(e - s, 30 * 86400_000)
        a = ws.parse_args(["goose", "--since", "2026-11-01", "--until", "2026-11-02"])
        s, e = ws.window_ms(a, now)
        self.assertEqual(e - s, 86400_000)


class TestMain(TempDir):
    def build(self):
        g = os.path.join(self.dir, "g.db")
        gc = make_goose_db(g)
        now_ms = int(dt.datetime(2026, 11, 17, tzinfo=dt.timezone.utc).timestamp() * 1000)
        t = now_ms - 5 * 86400_000
        t_iso = dt.datetime.fromtimestamp(t / 1000, dt.timezone.utc).strftime("%Y-%m-%d %H:%M:%S")
        old_iso = dt.datetime.fromtimestamp((now_ms - 40 * 86400_000) / 1000, dt.timezone.utc).strftime("%Y-%m-%d %H:%M:%S")
        vis = json.dumps({"userVisible": True, "agentVisible": True})
        L = "INSERT INTO usage_ledger (session_id,created_timestamp,model,input_tokens,output_tokens,cache_read_tokens,cache_write_tokens) VALUES (?,?,?,?,?,?,?)"
        M = "INSERT INTO messages (session_id,role,content_json,created_timestamp,metadata_json) VALUES (?,?,?,?,?)"
        for sid, brief in [("20261117_w1", BRIEF),
                           ("20261117_human", "please read this"),
                           ("20261117_w2", BRIEF + "\nStage-1 arm: opencode")]:
            gc.execute("INSERT INTO sessions VALUES (?, 'w', '/w', ?, NULL, NULL)", (sid, t_iso))
            gc.execute(M, (sid, "user", json.dumps([text(brief)]), t // 1000, vis))
            gc.execute(L, (sid, (t + 1) // 1000, "claude-opus-5-5", 0, 1_000_000, 0, 0))
        gc.execute("INSERT INTO sessions VALUES ('20261117_old', 'w', '/w', ?, NULL, NULL)", (old_iso,))
        gc.execute(M, ("20261117_old", "user", json.dumps([text(BRIEF)]), (now_ms - 40 * 86400_000) // 1000, vis))
        gc.execute("INSERT INTO sessions VALUES ('20261117_w1_sub', 'sub', '/w', ?, '20261117_w1', NULL)", (t_iso,))
        gc.execute(M, ("20261117_w1_sub", "user", json.dumps([text("sub prompt")]), t // 1000, vis))
        gc.execute(L, ("20261117_w1_sub", (t + 2) // 1000, "gemini-3.8-flash", 1_000_000, 0, 0, 0))
        gc.commit()
        gc.close()
        waits = os.path.join(self.dir, "waits.db")
        wc = make_waits_db(waits)
        insert_owner(wc, "w1", "o/r", 1, "goose:20261117_w1", created_at=(t + 5) // 1000)
        wc.commit()
        wc.close()
        run = FakeRun(tagged=["goose:20261117_w1", "goose:20261117_human", "goose:20261117_w2", "goose:20261117_old", "goose:missing"],
                      ledger_lines=[f"20261117_w1_sub\t{t + 10_000}\tgemini-3.8-flash\t2.0"])
        gh = FakeGitHub(prs={("o/r", 1): pr_node(1, iso(t + 10), merged=iso(t + 100))})
        return g, waits, run, gh, dt.datetime(2026, 11, 17, tzinfo=dt.timezone.utc)

    def test_markdown(self):
        g, waits, run, gh, now = self.build()
        out = io.StringIO()
        ws.main(["goose", "--goose-db", g, "--waits-db", waits, "--psql", "psql"],
                run=run, gh=gh, now=now, out=out)
        text_out = out.getvalue()
        # 20 Claude + 2.00 ledger Gemini + 0.75 carded Gemini from before the first ledger row
        self.assertIn("| goose-baseline | 1 | 1 | 22.75 | 20.00 | 2.75 |", text_out)
        self.assertIn("2.75 (1/1)", text_out)
        self.assertIn("| opencode | 1 | 0 | 20.00 |", text_out)
        self.assertIn("goose:20261117_w2 | opencode (MISMATCH)", text_out)
        self.assertIn("goose:20261117_human (brief is not a coordinator launch; $20.00, 0 PR(s))", text_out)
        self.assertNotIn("20261117_old", text_out)

    def test_json_include_exclude(self):
        g, waits, run, gh, now = self.build()
        out = io.StringIO()
        ws.main(["goose", "--json", "--goose-db", g, "--waits-db", waits, "--psql", "psql",
                 "--include", "goose:20261117_human", "--exclude", "goose:20261117_w2"], run=run, gh=gh, now=now, out=out)
        d = json.loads(out.getvalue())
        ids = sorted(w["worker_id"] for w in d["workers"])
        self.assertEqual(ids, ["goose:20261117_human", "goose:20261117_w1"])
        self.assertEqual(d["excluded"], [["goose:20261117_w2", "--exclude; $20.00, 0 PR(s)"]])
        base = d["summary"][0]
        self.assertEqual(base["merged"], 1)
        self.assertAlmostEqual(base["usd_per_merged_pr"], 42.75)

    def test_ledger_down_still_reports(self):
        g, waits, run, gh, now = self.build()
        run.psql_rc = 1
        out = io.StringIO()
        ws.main(["goose", "--json", "--goose-db", g, "--waits-db", waits, "--psql", "psql"],
                run=run, gh=gh, now=now, out=out)
        d = json.loads(out.getvalue())
        self.assertIn("gateway ledger unavailable: all Gemini priced from the card", d["warnings"])

    def test_missing_waits_db_still_reports_with_warning(self):
        g, _, run, gh, now = self.build()
        out = io.StringIO()
        ws.main(["goose", "--json", "--goose-db", g, "--waits-db", os.path.join(self.dir, "nope.db"), "--psql", "psql"],
                run=run, gh=gh, now=now, out=out)
        d = json.loads(out.getvalue())
        self.assertTrue(any("PRs not counted" in w for w in d["warnings"]))
        self.assertFalse(any("no owned PR in waits.db" in w for w in d["warnings"]))
        self.assertEqual(sum(a["prs"] for a in d["summary"]), 0)

    def test_coverage_warnings_pre_and_post_reliable_date(self):
        g, waits, run, gh, now = self.build()
        # build() window is 2026-10-18 .. 2026-11-17 (before 2026-12-09), and w2 has $20 with 0 PRs.
        out = io.StringIO()
        ws.main(["goose", "--json", "--goose-db", g, "--waits-db", waits, "--psql", "psql"],
                run=run, gh=gh, now=now, out=out)
        d = json.loads(out.getvalue())
        self.assertTrue(any(ws.OWNER_COVERAGE_FROM_DATE in w for w in d["warnings"]))
        self.assertTrue(any("goose:20261117_w2" in w and "no owned PR in waits.db" in w for w in d["warnings"]))
        self.assertFalse(any("goose:20261117_w1" in w and "no owned PR in waits.db" in w for w in d["warnings"]))

        # Window starting on/after OWNER_COVERAGE_FROM_DATE emits no pre-coverage warning.
        out2 = io.StringIO()
        ws.main(["goose", "--json", "--since", "2026-12-09", "--until", "2026-12-20",
                 "--goose-db", g, "--waits-db", waits, "--psql", "psql"],
                run=run, gh=gh, now=dt.datetime(2026, 12, 20, tzinfo=dt.timezone.utc), out=out2)
        d2 = json.loads(out2.getvalue())
        self.assertFalse(any(ws.OWNER_COVERAGE_FROM_DATE in w for w in d2["warnings"]))


# Real post-#502 brief openings (2026-11-24/25), trimmed.
BRIEF_MODEL = ("Model: follow\n\nYou're a worker for the stall-watcher program on cloudbox, in "
               "~/projects/eng-agent-platform (stall-watch lives in stallwatch/). Make your own git worktree")
BRIEF_NO_LINES = ("You're a worker for the stall-watcher program on cloudbox, in ~/projects/eng-agent-platform "
                  "(stall-watch lives in stallwatch/). Make your own git worktree before editing.")
BRIEF_HONK = ("You are a honk-program worker, started by stall-watch's honk coordinator at Jonathan's explicit "
              "request.\n...\nModel: follow")
BRIEF_TAGLINE = ("You are a worker for Jonathan on cloudbox. Program tag: supply-chain-inputs. Coordinator: "
                 "gse_0dc87024-4ffd-44de-8e2c-3c85b3775366.\nModel: opus (this changes production data)")
HUMAN = "i somehow broke the stall watcher swarm coordinator with my message to it"
COORD_DIR = "/home/dev/.local/state/stall-watch/coord-sessions/stall-watcher-1795400000000"


def tool_out(t):
    return json.dumps([{"type": "toolResponse", "id": "toolu_1", "toolResult": {"status": "success", "value": {
        "content": [{"type": "text", "text": t}]}}}])


class TestLaunchRecord(TempDir):
    def test_needles(self):
        self.assertIn("native=20261125_30 ", ws.launch_needles("goose:20261125_30"))
        self.assertIn("Tagged session 'ses_x'", ws.launch_needles("ses_x"))
        out = [(1000_000, tool_out("native=20261125_30 gse=gse_8a7c6e20 tag=stall-watcher prompt=ok"))]
        self.assertTrue(ws.coordinator_launched("goose:20261125_30", 1000_000, out))
        # a prefix of another id is not a launch of this one
        self.assertFalse(ws.coordinator_launched("goose:20261125_3", 1000_000, out))
        # read later (a log, a Slack thread), outside the launch window
        self.assertFalse(ws.coordinator_launched("goose:20261125_30", 1000_000 + 3600_000, out))

    def test_post_502_briefs_are_not_recognised_by_text(self):
        for b in (BRIEF_MODEL, BRIEF_NO_LINES, BRIEF_TAGLINE):
            self.assertFalse(ws.is_worker_brief(b))

    def build(self):
        now = dt.datetime(2026, 11, 26, tzinfo=dt.timezone.utc)
        t = ws.LAUNCH_RECORD_FROM_MS + 3600_000
        g = os.path.join(self.dir, "g.db")
        gc = make_goose_db(g)
        L = "INSERT INTO usage_ledger (session_id,created_timestamp,model,input_tokens,output_tokens,cache_read_tokens,cache_write_tokens) VALUES (?,?,?,?,?,?,?)"
        M = "INSERT INTO messages (session_id,role,content_json,created_timestamp,metadata_json) VALUES (?,?,?,?,?)"
        t_iso = dt.datetime.fromtimestamp(t / 1000, dt.timezone.utc).strftime("%Y-%m-%d %H:%M:%S")
        before_t = ws.LAUNCH_RECORD_FROM_MS - 3600_000
        before_iso = dt.datetime.fromtimestamp(before_t / 1000, dt.timezone.utc).strftime("%Y-%m-%d %H:%M:%S")
        vis = json.dumps({"userVisible": True, "agentVisible": True})

        briefs = [("20261125_10", t, t_iso, BRIEF_NO_LINES),
                  ("20261125_human", t, t_iso, HUMAN),
                  ("20261125_subworker", t, t_iso, BRIEF_MODEL),
                  ("20261125_mentioned", t, t_iso, BRIEF_HONK),
                  ("20261125_before", before_t, before_iso, BRIEF_NO_LINES)]
        for sid, ts, s_iso, brief in briefs:
            gc.execute("INSERT INTO sessions VALUES (?, 'w', '/w', ?, NULL, NULL)", (sid, s_iso))
            gc.execute(M, (sid, "user", json.dumps([text(brief)]), ts // 1000, vis))
            gc.execute(L, (sid, (ts + 1) // 1000, "claude-opus-5-5", 0, 1000, 0, 0))

        gc.execute("INSERT INTO sessions VALUES ('20261125_1','coord',?,'2026-11-24 06:00:00',NULL,NULL)", (COORD_DIR,))
        gc.execute("INSERT INTO sessions VALUES ('20261125_9','honk coord',?,'2026-11-24 06:00:00',NULL,NULL)",
                   (COORD_DIR.replace("stall-watcher", "honk"),))
        # a renamed program keeps its coordinator's old folder; stall-watch's state.db names it
        gc.execute("INSERT INTO sessions VALUES ('20261019_2','sci coord',?,'2026-10-19 06:00:00',NULL,NULL)",
                   (COORD_DIR.replace("stall-watcher", "supply-network"),))
        self.sw = os.path.join(self.dir, "sw.db")
        st = sqlite3.connect(self.sw)
        st.execute("CREATE TABLE program (tag TEXT, coord_session TEXT)")
        st.execute("INSERT INTO program VALUES ('supply-chain-inputs', '20261019_2')")
        st.commit()
        st.close()
        for sid, brief in [("20261125_30", BRIEF_MODEL), ("20261125_31", BRIEF_TAGLINE), ("20261125_2", BRIEF_TAGLINE)]:
            gc.execute("INSERT INTO sessions VALUES (?,'w','/w',?,NULL,NULL)", (sid, t_iso))
            gc.execute(M, (sid, "user", json.dumps([text(brief)]), t // 1000, "{}"))

        rows = [("20261125_1", "user", tool_out("native=20261125_30 gse=gse_8a7c tag=stall-watcher prompt=ok")),
                ("20261125_1", "user", tool_out("native=20261125_10 gse=gse_8a7d tag=stall-watcher prompt=ok")),
                ("20261125_1", "user", tool_out("Tagged session 'goose:20261125_before' as 'stall-watcher'")),
                # the coordinator writing about an id is not a launch
                ("20261125_1", "assistant", json.dumps([text("Tagged session 'goose:20261125_mentioned' --session 20261125_mentioned")])),
                # another program's coordinator launched this one
                ("20261125_9", "user", tool_out("native=20261125_31 gse=gse_1 tag=honk prompt=ok")),
                ("20261019_2", "user", tool_out("native=20261125_2 gse=gse_2 tag=supply-chain-inputs prompt=ok")),
                # pigeon's Slack reply for a session Jonathan started, read by the coordinator hours later
                ("20261125_1", "user", tool_out("🏷 Tagged session 'goose:20261125_human' as 'stall-watcher'"))]
        for sid, role, cj in rows:
            late = 5 * 3600 if "20261125_human" in cj else 0
            gc.execute(M, (sid, role, cj, t // 1000 + late, "{}"))
        gc.commit()
        gc.close()
        waits = os.path.join(self.dir, "waits.db")
        make_waits_db(waits).close()
        run = FakeRun(tagged=["goose:20261125_10", "goose:20261125_human", "goose:20261125_subworker",
                              "goose:20261125_mentioned", "goose:20261125_before",
                              "goose:20261125_30", "goose:20261125_31", "goose:20261125_1"])
        return g, waits, run, now

    def test_launch_record_counts_post_502_workers_only(self):
        g, waits, run, now = self.build()
        out = io.StringIO()
        ws.main(["stall-watcher", "--json", "--goose-db", g, "--waits-db", waits, "--psql", "psql",
                 "--sw-state", self.sw], run=run, gh=FakeGitHub(), now=now, out=out)
        d = json.loads(out.getvalue())
        self.assertEqual(sorted(w["worker_id"] for w in d["workers"]), ["goose:20261125_10", "goose:20261125_30"])
        self.assertEqual(sorted(i for i, _ in d["excluded"]),
                         ["goose:20261125_1", "goose:20261125_31", "goose:20261125_before", "goose:20261125_human",
                          "goose:20261125_mentioned", "goose:20261125_subworker"])

    def test_renamed_program_uses_state_db_coordinator(self):
        g, waits, run, now = self.build()
        run.tagged = ["goose:20261125_2", "goose:20261125_31"]
        args = ["supply-chain-inputs", "--json", "--goose-db", g, "--waits-db", waits, "--psql", "psql"]
        out = io.StringIO()
        ws.main(args + ["--sw-state", self.sw], run=run, gh=FakeGitHub(), now=now, out=out)
        d = json.loads(out.getvalue())
        self.assertEqual([w["worker_id"] for w in d["workers"]], ["goose:20261125_2"])
        out = io.StringIO()
        ws.main(args + ["--sw-state", os.path.join(self.dir, "missing.db")], run=run, gh=FakeGitHub(), now=now, out=out)
        d = json.loads(out.getvalue())
        self.assertEqual(d["workers"], [])
        self.assertTrue(any("no coordinator launch record" in w for w in d["warnings"]))


if __name__ == "__main__":
    unittest.main()
