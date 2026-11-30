"""Tests for oc-tags. Run: python3 pkgs/oc-tags/test_oc_tags.py"""

from __future__ import annotations

import argparse
import contextlib
import datetime
import io
import json
import os
import re
import sqlite3
import sys
import tempfile
import unittest
import unittest.mock
import xml.etree.ElementTree as ET
from unittest import mock
from pathlib import Path

# Allow `import oc_tags` when running from repo root or anywhere else.
sys.path.insert(0, str(Path(__file__).resolve().parent))

# Redirect HOME to a throwaway dir BEFORE importing oc_tags, because
# DEFAULT_TAGS_DB / DEFAULT_OPENCODE_DB are `os.path.expanduser` results
# computed at import time. Without this, any test that reaches a default path
# -- by regression, or simply by someone forgetting to pass --tags-db to a new
# main() test -- writes into the developer's REAL
# ~/.local/share/oc-tags/tags.db and reports nothing amiss.
#
# That is not hypothetical: the suite for the workstation-ueaf fix
# (`--tags-db` before the subcommand being silently discarded) did exactly this
# on its first, correctly-failing run, and a row had to be removed from the
# production DB by hand. A test that detects a data-integrity bug by causing it
# is only half a test.
#
# flake.nix's oc-tags-tests check already exports HOME="$TMPDIR", so this only
# closes the gap for a suite run directly (`python3 test_oc_tags.py`), which is
# how it is run while developing -- i.e. exactly when the code is most likely
# to be wrong.
_HOME_SANDBOX = tempfile.TemporaryDirectory(prefix="oc-tags-test-home-")
os.environ["HOME"] = _HOME_SANDBOX.name

import oc_tags  # noqa: E402

# Every fixture in this file timestamps its rows at FIXTURE_NOW_MS (2026-09-08
# 09:30 ET). Window selection, however, is relative to *now*: `days=N` spans
# [today_start - N days, today_start + 1 day]. Left on the wall clock, each of
# those tests is a time bomb that passes for N days after 2026-09-08 and then
# reports "No data in window" -- which is a false RED for an `assertIn` and a
# false GREEN for an `assertNotIn`. `days=1` duly broke CI on 2026-09-10 and
# blocked two unrelated dependency bumps.
#
# `calculate_window` already honours OC_TAGS_NOW_MS, so pin the clock for the
# whole suite. Tests that pass now_ms= explicitly still override this.
FIXTURE_NOW_MS = 1788874200000
os.environ["OC_TAGS_NOW_MS"] = str(FIXTURE_NOW_MS)


class TestParseArgs(unittest.TestCase):
    def test_report_defaults(self):
        args = oc_tags.parse_args(["report"])
        self.assertEqual(args.command, "report")
        self.assertEqual(args.days, 14)

class TestGlobalDbFlagsBeforeSubcommand(unittest.TestCase):
    """`--tags-db X set ...` must not be silently discarded (workstation-ueaf).

    Every subparser re-declares --db/--tags-db. argparse applies a subparser's
    default over whatever the parent already parsed, so the pre-subcommand form
    used to lose the value and fall back to the REAL ~/.local/share paths --
    while printing success. That is the worst shape a bug can have: someone
    isolating a test run silently writes to the production tag DB and is told
    it worked. (Found by adversarial review of PR #491; reproduced on cloudbox
    by tagging into /tmp/probe.db and finding the row in the real tags.db.)

    Both orders must work, for every subcommand that takes these flags.
    """

    SUBCOMMAND_ARGV = {
        "set": ["mytag", "ses_x"],
        "ls": [],
        "rm": ["ses_x"],
        "which": ["ses_x"],
        "sessions": ["mytag"],
        "report": [],
        "top": [],
        "export-hourly": ["--host", "devbox", "--since", "2026-11-30T00:00:00Z", "--until", "2026-11-30T01:00:00Z"],
    }

    def test_before_subcommand_is_honoured(self):
        for cmd, rest in self.SUBCOMMAND_ARGV.items():
            with self.subTest(command=cmd):
                args = oc_tags.parse_args(
                    ["--tags-db", "/tmp/t.db", "--db", "/tmp/o.db", "--goose-db", "/tmp/g.db", cmd, *rest]
                )
                self.assertEqual(args.tags_db, "/tmp/t.db")
                self.assertEqual(args.db, "/tmp/o.db")
                self.assertEqual(args.goose_db, "/tmp/g.db")

    def test_after_subcommand_still_works(self):
        # The form that always worked must keep working -- this is the half a
        # naive "just delete the duplicated options" fix would break.
        for cmd, rest in self.SUBCOMMAND_ARGV.items():
            with self.subTest(command=cmd):
                args = oc_tags.parse_args(
                    [cmd, "--tags-db", "/tmp/t.db", "--db", "/tmp/o.db", "--goose-db", "/tmp/g.db", *rest]
                )
                self.assertEqual(args.tags_db, "/tmp/t.db")
                self.assertEqual(args.db, "/tmp/o.db")
                self.assertEqual(args.goose_db, "/tmp/g.db")

    def test_after_subcommand_wins_over_before(self):
        # Ordinary argparse last-wins. Stated as a test so the behaviour is
        # deliberate rather than incidental.
        args = oc_tags.parse_args(
            ["--tags-db", "/tmp/first.db", "set", "--tags-db", "/tmp/second.db", "mytag", "ses_x"]
        )
        self.assertEqual(args.tags_db, "/tmp/second.db")

    def test_defaults_survive_when_neither_is_passed(self):
        for cmd, rest in self.SUBCOMMAND_ARGV.items():
            with self.subTest(command=cmd):
                args = oc_tags.parse_args([cmd, *rest])
                self.assertEqual(args.tags_db, oc_tags.DEFAULT_TAGS_DB)
                self.assertEqual(args.db, oc_tags.DEFAULT_OPENCODE_DB)

    def test_writes_land_in_the_named_db_not_the_default(self):
        # The parse-level assertions above are necessary but not sufficient:
        # this is the end-to-end shape the bug actually took.
        #
        # Both halves are load-bearing, and the second one is the one that was
        # missing. "The named file was written" catches a regression, but it
        # does not say WHERE a regression would write instead -- and the honest
        # answer is DEFAULT_TAGS_DB, i.e. the developer's real tag database.
        # So point that default at a decoy inside the tempdir and assert the
        # decoy stays absent. The test then proves "wrote here AND nowhere
        # else", and a regression damages a throwaway file rather than
        # production data.
        #
        # Patching the module attribute works because build_parser() reads
        # DEFAULT_TAGS_DB at call time, not at import time.
        with tempfile.TemporaryDirectory() as td:
            tags_db = os.path.join(td, "isolated.db")
            opencode_db = os.path.join(td, "absent-opencode.db")
            decoy = os.path.join(td, "decoy-default-tags.db")
            with mock.patch.object(oc_tags, "DEFAULT_TAGS_DB", decoy):
                with contextlib.redirect_stdout(io.StringIO()):
                    rc = oc_tags.main(
                        ["--tags-db", tags_db, "--db", opencode_db, "set", "isolation-probe", "ses_probe"]
                    )
            self.assertEqual(rc, 0)
            self.assertTrue(
                os.path.exists(tags_db),
                "write went somewhere other than --tags-db (this is the bug)",
            )
            self.assertFalse(
                os.path.exists(decoy),
                "write fell back to the DEFAULT tags.db -- in production that is the "
                "developer's real ~/.local/share/oc-tags/tags.db",
            )
            with oc_tags.open_store(tags_db, readonly=True) as conn:
                self.assertEqual(oc_tags.session_tags(conn).get("ses_probe"), "isolation-probe")

    def test_subcommand_roster_is_complete(self):
        # The tests above loop over SUBCOMMAND_ARGV, and a loop asserts nothing
        # about entries it does not contain: drop a subcommand from that dict
        # (or add one to the parser without adding it here) and the suite stays
        # green while covering less. Pin the roster to the parser itself.
        #
        # This reaches into argparse's private _SubParsersAction. That is a
        # deliberate trade: if the private shape ever changes, this test ERRORS
        # loudly on the next run, which is strictly better than the silent
        # coverage loss it exists to prevent.
        sub_actions = [
            a for a in oc_tags.build_parser()._actions
            if isinstance(a, argparse._SubParsersAction)
        ]
        self.assertEqual(len(sub_actions), 1, "expected exactly one subparser group")
        self.assertEqual(
            set(self.SUBCOMMAND_ARGV),
            set(sub_actions[0].choices),
            "SUBCOMMAND_ARGV has drifted from the parser's actual subcommands",
        )


class TestAutoKey(unittest.TestCase):
    def test_worktree_keeps_slug(self):
        self.assertEqual(
            oc_tags.auto_key("/home/dev/projects/workstation/.worktrees/billing-evidence"),
            "auto:workstation/billing-evidence",
        )

    def test_primary_root(self):
        self.assertEqual(oc_tags.auto_key("/home/dev/projects/mono"), "auto:mono")

    def test_tmp_collapses(self):
        self.assertEqual(oc_tags.auto_key("/tmp/yt0p-verify"), "auto:tmp")
        self.assertEqual(oc_tags.auto_key("/tmp"), "auto:tmp")

    def test_nested_worktree_path(self):
        self.assertEqual(
            oc_tags.auto_key("/home/dev/projects/mono/.worktrees/w3-pr2/sub/dir"),
            "auto:mono/w3-pr2",
        )

    def test_missing_directory(self):
        self.assertEqual(oc_tags.auto_key(None), "auto:no-dir")
        self.assertEqual(oc_tags.auto_key(""), "auto:no-dir")

    def test_trailing_slash(self):
        self.assertEqual(oc_tags.auto_key("/home/dev/projects/mono/"), "auto:mono")

    def test_worktree_container_without_slug(self):
        self.assertEqual(oc_tags.auto_key("/home/dev/projects/mono/.worktrees"), "auto:mono")
        self.assertEqual(oc_tags.auto_key("/home/dev/projects/mono/.worktrees/"), "auto:mono")

    def test_doubled_slash_in_worktrees(self):
        self.assertEqual(
            oc_tags.auto_key("/home/dev/projects/mono/.worktrees//w3-pr2"),
            "auto:mono/w3-pr2",
        )

    def test_root_worktrees_slug(self):
        self.assertEqual(oc_tags.auto_key("/.worktrees/slug"), "auto:root/slug")

    def test_root_directory(self):
        self.assertEqual(oc_tags.auto_key("/"), "auto:root")

    def test_casing_is_lowercased(self):
        self.assertEqual(
            oc_tags.auto_key("/home/dev/projects/Mono/.worktrees/PR-123"),
            "auto:mono/pr-123",
        )


class TestRootOf(unittest.TestCase):
    def test_root_is_itself(self):
        self.assertEqual(oc_tags.root_of("a", {"a": None}), "a")

    def test_child_resolves_to_parent(self):
        self.assertEqual(oc_tags.root_of("b", {"a": None, "b": "a"}), "a")

    def test_dangling_parent_stops_at_self(self):
        # 983 live sessions point at a deleted parent. Attribute to the
        # topmost EXISTING ancestor -- here, the child itself.
        self.assertEqual(oc_tags.root_of("b", {"b": "gone"}), "b")

    def test_dangling_grandparent_stops_at_existing(self):
        self.assertEqual(oc_tags.root_of("c", {"b": "gone", "c": "b"}), "b")

    def test_cycle_guard(self):
        self.assertEqual(oc_tags.root_of("a", {"a": "b", "b": "a"}), "a")

    def test_unknown_session(self):
        self.assertEqual(oc_tags.root_of("zzz", {"a": None}), "zzz")

    def test_lasso_cycle(self):
        self.assertEqual(oc_tags.root_of("c", {"c": "b", "b": "a", "a": "b"}), "b")

    def test_empty_parents_map(self):
        self.assertEqual(oc_tags.root_of("a", {}), "a")


class TestStore(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.path = str(Path(self.tmp.name) / "tags.db")

    def tearDown(self):
        self.tmp.cleanup()

    def test_open_store_readonly(self):
        with oc_tags.open_store(self.path) as st:
            oc_tags.set_session_tag(st, "ses_1", "test-tag")
        with oc_tags.open_store(self.path, readonly=True) as st:
            self.assertEqual(oc_tags.session_tags(st), {"ses_1": "test-tag"})
            with self.assertRaises(sqlite3.OperationalError):
                st.execute("INSERT INTO session_tag VALUES ('x', 'y', 1)")

    def test_set_and_get_session_tag(self):
        with oc_tags.open_store(self.path) as st:
            oc_tags.set_session_tag(st, "ses_a", "billing")
            self.assertEqual(oc_tags.session_tags(st), {"ses_a": "billing"})

    def test_one_tag_per_session_overwrites(self):
        with oc_tags.open_store(self.path) as st:
            oc_tags.set_session_tag(st, "ses_a", "billing")
            oc_tags.set_session_tag(st, "ses_a", "infra")
            # A stacked area's top edge must equal the total; two tags on one
            # session would double count. Last write wins.
            self.assertEqual(oc_tags.session_tags(st), {"ses_a": "infra"})

    def test_tag_normalised_to_lowercase(self):
        with oc_tags.open_store(self.path) as st:
            oc_tags.set_session_tag(st, "ses_a", "  Infra  ")
            self.assertEqual(oc_tags.session_tags(st), {"ses_a": "infra"})

    def test_empty_tag_rejected(self):
        with oc_tags.open_store(self.path) as st:
            with self.assertRaises(ValueError):
                oc_tags.set_session_tag(st, "ses_a", "   ")

    def test_tag_rejects_auto_prefix(self):
        with oc_tags.open_store(self.path) as st:
            with self.assertRaises(ValueError):
                oc_tags.set_session_tag(st, "ses_a", "auto:foo")
            with self.assertRaises(ValueError):
                oc_tags.set_session_tag(st, "ses_a", "  AUTO:foo  ")

    def test_concurrency_pragmas(self):
        with oc_tags.open_store(self.path) as st:
            mode = st.execute("PRAGMA journal_mode").fetchone()[0]
            self.assertEqual(mode.lower(), "wal")
            timeout = st.execute("PRAGMA busy_timeout").fetchone()[0]
            self.assertEqual(timeout, 5000)

    def test_rollback_on_exception(self):
        with self.assertRaises(RuntimeError):
            with oc_tags.open_store(self.path) as st:
                oc_tags.set_session_tag(st, "ses_fail", "tag")
                raise RuntimeError("boom")
        with oc_tags.open_store(self.path) as st:
            self.assertEqual(oc_tags.session_tags(st), {})

    def test_rm_session_tag(self):
        with oc_tags.open_store(self.path) as st:
            oc_tags.set_session_tag(st, "ses_a", "billing")
            self.assertTrue(oc_tags.rm_session_tag(st, "ses_a"))
            self.assertEqual(oc_tags.session_tags(st), {})
            self.assertFalse(oc_tags.rm_session_tag(st, "ses_a"))

    def test_schema_created_idempotently(self):
        with oc_tags.open_store(self.path) as st:
            oc_tags.set_session_tag(st, "ses_a", "billing")
        with oc_tags.open_store(self.path) as st:
            self.assertEqual(oc_tags.session_tags(st), {"ses_a": "billing"})


class TestNormaliseTagRejectsWhitespace(unittest.TestCase):
    """A tag is a column in a tab-separated machine contract (`oc-tags which`).

    oc-tags owns the tag namespace, so it owns the invariant rather than asking
    every consumer to re-validate. Interior whitespace also makes a tag
    unquotable in the `oc-tags set` line the tools print back at people.
    """

    def test_interior_tab_or_newline_is_rejected(self):
        for bad in ("bill\ting", "bill\ning", "bill\x00ing"):
            with self.subTest(tag=bad):
                with self.assertRaises(ValueError):
                    oc_tags.normalise_tag(bad)

    def test_interior_space_is_rejected(self):
        with self.assertRaises(ValueError):
            oc_tags.normalise_tag("two words")

    def test_surrounding_whitespace_is_still_stripped(self):
        self.assertEqual(oc_tags.normalise_tag("  Billing \n"), "billing")


class TestEffectiveTag(unittest.TestCase):
    def test_session_tag_wins(self):
        self.assertEqual(
            oc_tags.effective_tag(
                "ses_a", "/home/dev/projects/workstation",
                session_tag_map={"ses_a": "billing"},
            ),
            ("billing", "manual"),
        )

    def test_auto_fallback(self):
        self.assertEqual(
            oc_tags.effective_tag("ses_a", "/home/dev/projects/workstation", {}),
            ("auto:workstation", "auto"),
        )

    def test_no_directory(self):
        self.assertEqual(
            oc_tags.effective_tag("ses_a", None, {}), ("auto:no-dir", "auto")
        )


class TestEffectiveTagKind(unittest.TestCase):
    def test_session_tag_is_kind_session(self):
        self.assertEqual(
            oc_tags.effective_tag_kind(
                "ses_a", "/home/dev/projects/workstation",
                session_tag_map={"ses_a": "billing"},
            ),
            ("billing", "manual", "session"),
        )

    def test_fallback_is_kind_auto(self):
        self.assertEqual(
            oc_tags.effective_tag_kind("ses_a", "/home/dev/projects/workstation", {}),
            ("auto:workstation", "auto", "auto"),
        )

    def test_effective_tag_is_the_first_two_fields(self):
        cases = [
            ("ses_a", "/x", {"ses_a": "t"}),
            ("ses_a", "/x", {}),
            ("ses_a", None, {}),
        ]
        for c in cases:
            self.assertEqual(oc_tags.effective_tag(*c), oc_tags.effective_tag_kind(*c)[:2])


class TestBucketing(unittest.TestCase):
    def test_hour_bucket_et(self):
        # 2026-09-08T13:30:00Z == 09:30 ET (EDT, UTC-4)
        self.assertEqual(oc_tags.bucket_key(1788874200000, "hour"), "2026-09-08T09")

    def test_day_bucket_et(self):
        self.assertEqual(oc_tags.bucket_key(1788874200000, "day"), "2026-09-08")

    def test_utc_midnight_is_previous_et_day(self):
        # 2026-09-08T02:00:00Z is 2026-09-07 22:00 ET. A UTC bucket would put
        # this on the wrong side of the 0-ET spend-cap reset.
        self.assertEqual(oc_tags.bucket_key(1788832800000, "day"), "2026-09-07")

    def test_choose_bucket_size(self):
        self.assertEqual(oc_tags.choose_bucket(1), "hour")
        self.assertEqual(oc_tags.choose_bucket(3), "hour")
        self.assertEqual(oc_tags.choose_bucket(4), "day")
        self.assertEqual(oc_tags.choose_bucket(30), "day")


def _fixture_db(path, cap_row: bool = False):
    conn = sqlite3.connect(path)
    conn.executescript(
        """
        CREATE TABLE session (id TEXT PRIMARY KEY, parent_id TEXT,
                              directory TEXT, title TEXT, cost REAL,
                              time_created INTEGER, time_updated INTEGER);
        CREATE TABLE message (id TEXT PRIMARY KEY, session_id TEXT,
                              time_created INTEGER, data TEXT);
        """
    )
    sessions = [
        # id,        parent,   directory,                                       title
        ("root_a", None, "/home/dev/projects/mono", "FBM OOS webhook investigation"),
        ("kid_a", "root_a", "/home/dev/projects/mono", "subagent"),
        ("root_b", None, "/home/dev/projects/mono/.worktrees/w3-pr2", "w3 pr2"),
        # dangling parent: parent row does not exist
        ("orphan", "deleted_parent", "/home/dev/projects/salmon", "orphan"),
        ("tmp_s", None, "/tmp/yt0p-verify", "throwaway"),
        # non-Claude work, kept in its own session so provider-filter tests do
        # not perturb the Claude-only expectations above
        ("astra_s", None, "/home/dev/projects/astra", "astra subagent"),
    ]
    for sid, par, d, title in sessions:
        conn.execute(
            "INSERT INTO session VALUES (?,?,?,?,0,?,?)",
            (sid, par, d, title, 1788874200000, 1788874200000),
        )

    def msg(mid, sid, ts, cost, model: str | None = "claude-opus-5@default",
            provider="google-vertex-anthropic", role="assistant", tokens=None):
        data = {
            "role": role, "cost": cost, "modelID": model, "providerID": provider,
            "time": {"created": ts},
            "tokens": tokens or {"input": 10, "output": 20,
                                 "cache": {"read": 100, "write": 5}},
        }
        conn.execute("INSERT INTO message VALUES (?,?,?,?)",
                     (mid, sid, ts, json.dumps(data)))

    t = 1788874200000                    # 2026-09-08 09:30 ET
    msg("m1", "root_a", t, 1.50)
    msg("m2", "kid_a", t, 0.50)          # rolls up to root_a
    msg("m3", "root_b", t, 2.00)
    msg("m4", "orphan", t, 0.25)
    msg("m5", "tmp_s", t, 0.10)
    # zero-token error row: $0 is correct, must not crash
    msg("m6", "root_a", t, 0.0, tokens={"input": 0, "output": 0,
                                        "cache": {"read": 0, "write": 0}})
    # a user message must never be counted
    msg("m7", "root_a", t, 99.0, role="user")
    # unpriced model with tokens.total: must use total (5000), not sum of parts (3600)
    msg("m8", "root_b", t, 0.0, model="claude-brand-new@default",
        tokens={"total": 5000, "input": 1000, "output": 2000, "cache": {"read": 500, "write": 100}})
    # outside the window (much older)
    msg("m9", "root_a", t - 90 * 86400 * 1000, 5.00)
    # unpriced model with missing total and null modelID:
    # fallback to input+output+cache.read+cache.write = 200; model defaults to "unknown"
    msg("m10", "root_a", t, 0.0, model=None,
        tokens={"input": 50, "output": 50, "cache": {"read": 90, "write": 10}})
    # Non-Claude row, priced. Belongs in the chart's tag totals but NOT in the
    # cfp comparison: notionalVertexCost covers Claude alone, and this dollar
    # amount alone would clear the $195 cap threshold.
    msg("m11", "astra_s", t, 250.0, model="gpt-6-astra", provider="openai")
    if cap_row:
        # One Claude row large enough to cross the $195 cap on its own, an hour
        # later, so the cap-hit TIME is unambiguous. Opt-in: every other test
        # asserts against a fixture that never reaches the threshold.
        msg("m12", "root_a", t + 3600 * 1000, 300.0)
    conn.commit()
    conn.close()


class TestAggregate(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.db = str(Path(self.tmp.name) / "opencode.db")
        _fixture_db(self.db)

    def tearDown(self):
        self.tmp.cleanup()

    def _agg(self, session_tags=None):
        return oc_tags.aggregate(
            self.db,
            since_ms=1788874200000 - 86400 * 1000,
            until_ms=1788874200000 + 86400 * 1000,
            bucket="day",
            session_tags=session_tags or {},
        )

    def test_child_cost_rolls_up_to_root(self):
        rows = self._agg()
        # root_a: 1.50 + 0.50 (child) + 0.0 = 2.00; the $99 user row excluded
        self.assertAlmostEqual(rows.totals["auto:mono"], 2.00)

    def test_worktree_slug_preserved(self):
        rows = self._agg()
        self.assertIn("auto:mono/w3-pr2", rows.totals)

    def test_orphan_attributed_not_dropped(self):
        rows = self._agg()
        self.assertAlmostEqual(rows.totals["auto:salmon"], 0.25)

    def test_claude_day_excludes_non_claude_providers(self):
        """claude_day feeds coverage/drift, whose denominator is Claude-only cfp notional."""
        rows = self._agg()
        # Fixture Claude rows on 2026-09-08: 1.50 + 0.50 + 2.00 + 0.25 + 0.10
        # (+ three $0 rows). The $99 user row and the $250 openai row are out.
        self.assertAlmostEqual(rows.claude_day["2026-09-08"], 4.35)

    def test_tag_totals_still_include_non_claude_providers(self):
        """The chart itself is all-provider -- only the cfp comparison is Claude-only."""
        rows = self._agg()
        self.assertAlmostEqual(rows.totals["auto:astra"], 250.00)

    def test_cap_hit_not_triggered_by_non_claude_dollars(self):
        """The $195 cap is a cfp/Claude billing cap; astra list price cannot hit it."""
        rows = self._agg()
        self.assertNotIn("2026-09-08", rows.cap_hits)

    def test_cap_hit_recorded_when_claude_dollars_cross_threshold(self):
        """Paired with the negative above: an accumulator that never fires would pass that one alone."""
        db = str(Path(self.tmp.name) / "cap.db")
        _fixture_db(db, cap_row=True)
        rows = oc_tags.aggregate(
            db,
            since_ms=1788874200000 - 86400 * 1000,
            until_ms=1788874200000 + 86400 * 1000,
            bucket="day",
            session_tags={},
        )
        # $4.35 of Claude at 09:30 ET, then $300 at 10:30 ET crosses $195.
        self.assertEqual(rows.cap_hits.get("2026-09-08"), "10:30")

    def test_manual_tag_applied(self):
        rows = self._agg(session_tags={"root_a": "billing"})
        self.assertAlmostEqual(rows.totals["billing"], 2.00)
        self.assertNotIn("auto:mono", rows.totals)

    def test_window_excludes_old_rows(self):
        rows = self._agg()
        self.assertNotIn(5.00, rows.totals.values())

    def test_unpriced_models_reported(self):
        rows = self._agg()
        self.assertIn("claude-brand-new@default", rows.unpriced)
        self.assertEqual(rows.unpriced["claude-brand-new@default"]["messages"], 1)
        self.assertEqual(rows.unpriced["claude-brand-new@default"]["tokens"], 5000)
        self.assertIn("unknown", rows.unpriced)
        self.assertEqual(rows.unpriced["unknown"]["messages"], 1)
        self.assertEqual(rows.unpriced["unknown"]["tokens"], 200)

    def test_root_totals_and_meta(self):
        rows = self._agg()
        self.assertAlmostEqual(rows.root_totals["root_a"], 2.00)
        self.assertEqual(
            rows.root_meta["root_a"],
            {
                "title": "FBM OOS webhook investigation",
                "directory": "/home/dev/projects/mono",
                "tag": "auto:mono",
                "source": "auto",
            },
        )
        self.assertAlmostEqual(rows.root_totals["root_b"], 2.00)
        self.assertEqual(
            rows.root_meta["root_b"],
            {
                "title": "w3 pr2",
                "directory": "/home/dev/projects/mono/.worktrees/w3-pr2",
                "tag": "auto:mono/w3-pr2",
                "source": "auto",
            },
        )

    def test_partial_bucket_in_flight_vs_past(self):
        t = 1788874200000  # 2026-09-08 09:30 ET
        # When now_ms is in the current bucket (day: 2026-09-08):
        agg_now = oc_tags.aggregate(
            self.db,
            since_ms=t - 86400 * 1000,
            until_ms=t + 86400 * 1000,
            bucket="day",
            session_tags={},
            now_ms=t,
        )
        self.assertEqual(agg_now.partial_bucket, "2026-09-08")

        # When the window ends in the past relative to now_ms:
        agg_past = oc_tags.aggregate(
            self.db,
            since_ms=t - 86400 * 1000,
            until_ms=t + 86400 * 1000,
            bucket="day",
            session_tags={},
            now_ms=t + 10 * 86400 * 1000,  # 10 days later
        )
        self.assertIsNone(agg_past.partial_bucket)

    def test_totals_ordered_descending_by_dollars(self):
        rows = self._agg()
        totals_list = list(rows.totals.values())
        self.assertEqual(totals_list, sorted(totals_list, reverse=True))

    def test_aggregate_transaction_lifecycle(self):
        executed = []
        real_connect = oc_tags.connect_ro

        class ConnectionProxy:
            def __init__(self, target):
                self._target = target
            def execute(self, sql, *args):
                executed.append(sql.strip().split()[0].upper())
                return self._target.execute(sql, *args)
            def rollback(self):
                executed.append("ROLLBACK")
                return self._target.rollback()
            def close(self):
                return self._target.close()
            def __getattr__(self, name):
                return getattr(self._target, name)

        def tracking_connect(path):
            return ConnectionProxy(real_connect(path))

        try:
            oc_tags.connect_ro = tracking_connect
            self._agg()
            self.assertIn("BEGIN", executed)
            self.assertIn("ROLLBACK", executed)
        finally:
            oc_tags.connect_ro = real_connect

    def test_buckets_are_populated(self):
        rows = self._agg()
        self.assertEqual(set(rows.series["auto:mono"]), {"2026-09-08"})


class TestCli(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.db = str(Path(self.tmp.name) / "opencode.db")
        self.tags_db = str(Path(self.tmp.name) / "tags.db")
        _fixture_db(self.db)

    def tearDown(self):
        self.tmp.cleanup()

    def test_set_session_with_explicit_id_resolves_to_root(self):
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            # kid_a's parent is root_a; must resolve to root_a
            rc = oc_tags.main(["set", "billing", "kid_a", "--db", self.db, "--tags-db", self.tags_db])
        self.assertEqual(rc, 0)
        with oc_tags.open_store(self.tags_db) as st:
            self.assertEqual(oc_tags.session_tags(st), {"root_a": "billing"})

    def test_set_session_with_opencode_session_id_env(self):
        buf = io.StringIO()
        old_env = os.environ.get("OPENCODE_SESSION_ID")
        try:
            os.environ["OPENCODE_SESSION_ID"] = "kid_a"
            with contextlib.redirect_stdout(buf):
                rc = oc_tags.main(["set", "billing", "--db", self.db, "--tags-db", self.tags_db])
            self.assertEqual(rc, 0)
            with oc_tags.open_store(self.tags_db) as st:
                self.assertEqual(oc_tags.session_tags(st), {"root_a": "billing"})
        finally:
            if old_env is None:
                os.environ.pop("OPENCODE_SESSION_ID", None)
            else:
                os.environ["OPENCODE_SESSION_ID"] = old_env

    def test_set_without_session_id_or_env_fails(self):
        buf = io.StringIO()
        err = io.StringIO()
        old_env = os.environ.get("OPENCODE_SESSION_ID")
        try:
            os.environ.pop("OPENCODE_SESSION_ID", None)
            with contextlib.redirect_stdout(buf), contextlib.redirect_stderr(err):
                rc = oc_tags.main(["set", "billing", "--db", self.db, "--tags-db", self.tags_db])
            self.assertNotEqual(rc, 0)
            self.assertIn("OPENCODE_SESSION_ID", err.getvalue())
        finally:
            if old_env is not None:
                os.environ["OPENCODE_SESSION_ID"] = old_env

    def test_set_dir_rejected(self):
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            rc = oc_tags.main(["set", "--dir", "/path", "billing", "--tags-db", self.tags_db])
        self.assertNotEqual(rc, 0)
        self.assertIn("unrecognized arguments", err.getvalue())

    def test_rm_dir_rejected(self):
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            rc = oc_tags.main(["rm", "--dir", "/path", "--tags-db", self.tags_db])
        self.assertNotEqual(rc, 0)
        self.assertIn("unrecognized arguments", err.getvalue())

    def test_rm_without_target_gives_specify_session_id_error(self):
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            rc = oc_tags.main(["rm", "--tags-db", self.tags_db])
        self.assertEqual(rc, 1)
        self.assertIn("specify session-id\n", err.getvalue())
        self.assertNotIn("--dir", err.getvalue())

    def test_rm_session_tag(self):
        with oc_tags.open_store(self.tags_db) as st:
            oc_tags.set_session_tag(st, "root_a", "billing")
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            rc = oc_tags.main(["rm", "root_a", "--tags-db", self.tags_db])
        self.assertEqual(rc, 0)
        with oc_tags.open_store(self.tags_db) as st:
            self.assertEqual(oc_tags.session_tags(st), {})

    def test_ls_without_counts_and_with_counts(self):
        with oc_tags.open_store(self.tags_db) as st:
            oc_tags.set_session_tag(st, "root_a", "billing")
            oc_tags.set_session_tag(st, "root_b", "infra")

        # Without --counts
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            rc = oc_tags.main(["ls", "--tags-db", self.tags_db])
        self.assertEqual(rc, 0)
        out = buf.getvalue()
        self.assertIn("root_a", out)
        self.assertIn("billing", out)
        self.assertIn("root_b", out)
        self.assertIn("infra", out)
        self.assertNotIn("Directory patterns:", out)

        # With --counts
        buf_counts = io.StringIO()
        with contextlib.redirect_stdout(buf_counts):
            rc = oc_tags.main(["ls", "--counts", "--tags-db", self.tags_db])
        self.assertEqual(rc, 0)
        out_counts = buf_counts.getvalue()
        self.assertIn("tag", out_counts)
        self.assertIn("sessions", out_counts)
        self.assertNotIn("dirs", out_counts)
        self.assertIn("billing", out_counts)
        self.assertIn("infra", out_counts)

    def test_report_output_table(self):
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            rc = oc_tags.main(["report", "--days", "7", "--db", self.db, "--tags-db", self.tags_db])
        self.assertEqual(rc, 0)
        out = buf.getvalue()
        self.assertIn("Consumed at list price (USD) -- not billed.", out)
        self.assertIn("tag", out)
        self.assertIn("total", out)
        self.assertIn("share", out)
        self.assertIn("auto:mono", out)
        self.assertIn("Unpriced models:", out)

    def test_report_empty_window(self):
        # Empty opencode db
        empty_db = str(Path(self.tmp.name) / "empty.db")
        conn = sqlite3.connect(empty_db)
        conn.executescript(
            """
            CREATE TABLE session (id TEXT PRIMARY KEY, parent_id TEXT, directory TEXT, title TEXT);
            CREATE TABLE message (id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER, data TEXT);
            """
        )
        conn.close()

        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            rc = oc_tags.main(["report", "--days", "1", "--db", empty_db, "--tags-db", self.tags_db])
        self.assertEqual(rc, 0)
        out = buf.getvalue()
        self.assertIn("No assistant messages found", out)

    def test_top_auto_source_roots_appear_and_manual_do_not(self):
        # Manually tag root_a
        with oc_tags.open_store(self.tags_db) as st:
            oc_tags.set_session_tag(st, "root_a", "billing")

        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            rc = oc_tags.main(["top", "--days", "7", "--db", self.db, "--tags-db", self.tags_db])
        self.assertEqual(rc, 0)
        out = buf.getvalue()
        # root_b (auto) should appear
        self.assertIn("root_b", out)
        self.assertIn("w3 pr2", out)
        # root_a (manual) must NOT appear
        self.assertNotIn("root_a", out)
        self.assertNotIn("FBM OOS webhook investigation", out)

    def test_top_ordering_and_min_filter(self):
        # Without --min, orphan ($0.25) appears
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            rc = oc_tags.main(["top", "--days", "7", "--db", self.db, "--tags-db", self.tags_db])
        self.assertEqual(rc, 0)
        out = buf.getvalue()
        self.assertIn("orphan", out)
        # Verify ordering: root_a ($2.00) appears before orphan ($0.25)
        pos_root = out.find("root_a")
        pos_orphan = out.find("orphan")
        self.assertLess(pos_root, pos_orphan)

        # With --min 1.0, orphan ($0.25) is filtered out
        buf_min = io.StringIO()
        with contextlib.redirect_stdout(buf_min):
            rc = oc_tags.main(["top", "--days", "7", "--min", "1.0", "--db", self.db, "--tags-db", self.tags_db])
        self.assertEqual(rc, 0)
        out_min = buf_min.getvalue()
        self.assertIn("root_a", out_min)
        self.assertNotIn("orphan", out_min)

    # ---- which -------------------------------------------------------
    #
    # `which` answers the question `ls` cannot: not "what mappings exist" but
    # "what tag would this session's dollars be billed to". It exists so that
    # consumers (pigeon's chat footer) do not reimplement effective_tag's
    # precedence, which would drift from the chart.

    def test_which_tolerates_a_legacy_whitespace_tag(self):
        # normalise_tag now refuses these, but a row written before it did
        # would still be there, and a tag containing a tab would split into
        # phantom columns for a machine reader. Write one past the validator
        # to prove the OUTPUT is one line of exactly four fields.
        with oc_tags.open_store(self.tags_db) as st:
            st.execute(
                "INSERT INTO session_tag (session_id, tag, created_at) VALUES (?,?,?)",
                ("root_a", "bill\ting\nx", 0),
            )
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            rc = oc_tags.main(["which", "root_a", "--db", self.db, "--tags-db", self.tags_db])
        self.assertEqual(rc, 0)
        out = buf.getvalue().strip()
        self.assertEqual(len(out.splitlines()), 1)
        self.assertEqual(out.split("\t"), ["bill ing x", "manual", "root_a", "session"])

    def test_which_warns_on_stderr_when_opencode_db_is_unreadable(self):
        # An unreadable DB and a genuinely untagged session produce the SAME
        # stdout. stdout stays parseable and the exit code stays 0 — the
        # difference goes to stderr, where ops can see it.
        broken = Path(self.tmp.name) / "broken.db"
        broken.write_text("this is not a sqlite database")
        buf, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(buf), contextlib.redirect_stderr(err):
            rc = oc_tags.main(["which", "root_a", "--db", str(broken), "--tags-db", self.tags_db])
        self.assertEqual(rc, 0)
        self.assertEqual(buf.getvalue().strip().split("\t"), ["auto:no-dir", "auto", "root_a", "auto"])
        self.assertIn("opencode.db", err.getvalue())

    def test_which_reports_manual_session_tag(self):
        with oc_tags.open_store(self.tags_db) as st:
            oc_tags.set_session_tag(st, "root_a", "billing")
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            rc = oc_tags.main(["which", "root_a", "--db", self.db, "--tags-db", self.tags_db])
        self.assertEqual(rc, 0)
        self.assertEqual(buf.getvalue().strip().split("\t"), ["billing", "manual", "root_a", "session"])

    def test_which_resolves_a_child_to_its_root(self):
        # Tags live on roots, so a subagent session must answer with its root's
        # tag rather than falling through to the auto: branch.
        with oc_tags.open_store(self.tags_db) as st:
            oc_tags.set_session_tag(st, "root_a", "billing")
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            rc = oc_tags.main(["which", "kid_a", "--db", self.db, "--tags-db", self.tags_db])
        self.assertEqual(rc, 0)
        self.assertEqual(buf.getvalue().strip().split("\t"), ["billing", "manual", "root_a", "session"])

    def test_which_reports_auto_fallback(self):
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            rc = oc_tags.main(["which", "root_a", "--db", self.db, "--tags-db", self.tags_db])
        self.assertEqual(rc, 0)
        self.assertEqual(buf.getvalue().strip().split("\t"), ["auto:mono", "auto", "root_a", "auto"])

    def _which_fields(self, *argv):
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            # DB flags go BEFORE the subcommand so a `--` in argv (which ends
            # option parsing) cannot swallow them as positionals.
            rc = oc_tags.main(["--db", self.db, "--tags-db", self.tags_db, "which", *argv])
        self.assertEqual(rc, 0)
        return buf.getvalue().strip().split("\t")

    def test_which_column_two_is_manual_for_session_tag(self):
        with oc_tags.open_store(self.tags_db) as st:
            oc_tags.set_session_tag(st, "root_a", "billing")
        sess = self._which_fields("root_a")
        self.assertEqual(sess[:3], ["billing", "manual", "root_a"])
        self.assertEqual(sess[3], "session")

    def test_which_kind_session_for_a_child_of_a_tagged_root(self):
        with oc_tags.open_store(self.tags_db) as st:
            oc_tags.set_session_tag(st, "root_a", "billing")
        self.assertEqual(self._which_fields("kid_a"), ["billing", "manual", "root_a", "session"])

    def test_which_kind_auto_for_untagged(self):
        self.assertEqual(self._which_fields("root_a")[3], "auto")

    def test_which_accepts_double_dash_before_the_session_id(self):
        # opencode-launch calls `oc-tags which -- "$OPENCODE_SESSION_ID"` so a
        # hostile id can never be read as a flag.
        with oc_tags.open_store(self.tags_db) as st:
            oc_tags.set_session_tag(st, "root_a", "billing")
        self.assertEqual(self._which_fields("--", "root_a"), ["billing", "manual", "root_a", "session"])

    def test_which_unknown_session_still_answers(self):
        # A session opencode.db has never heard of has no directory, so the
        # only honest answer is the no-dir auto key. Exit 0: "not in the DB
        # yet" is the normal state of a session seconds after creation, and a
        # caller polling a brand-new session should not see an error.
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            rc = oc_tags.main(["which", "ses_never_seen", "--db", self.db, "--tags-db", self.tags_db])
        self.assertEqual(rc, 0)
        self.assertEqual(
            buf.getvalue().strip().split("\t"), ["auto:no-dir", "auto", "ses_never_seen", "auto"]
        )

    def test_which_missing_opencode_db_degrades_to_session_tag(self):
        # The session tag does not need opencode.db at all; only root
        # resolution and the directory do. Losing the DB must not lose the tag.
        with oc_tags.open_store(self.tags_db) as st:
            oc_tags.set_session_tag(st, "root_a", "billing")
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            rc = oc_tags.main([
                "which", "root_a",
                "--db", str(Path(self.tmp.name) / "absent.db"),
                "--tags-db", self.tags_db,
            ])
        self.assertEqual(rc, 0)
        self.assertEqual(buf.getvalue().strip().split("\t"), ["billing", "manual", "root_a", "session"])

    def test_which_requires_a_session_id(self):
        err = io.StringIO()
        old_env = os.environ.get("OPENCODE_SESSION_ID")
        try:
            os.environ.pop("OPENCODE_SESSION_ID", None)
            with contextlib.redirect_stderr(err):
                rc = oc_tags.main(["which", "--db", self.db, "--tags-db", self.tags_db])
            self.assertNotEqual(rc, 0)
            self.assertIn("OPENCODE_SESSION_ID", err.getvalue())
        finally:
            if old_env is not None:
                os.environ["OPENCODE_SESSION_ID"] = old_env

    def test_which_falls_back_to_opencode_session_id_env(self):
        with oc_tags.open_store(self.tags_db) as st:
            oc_tags.set_session_tag(st, "root_a", "billing")
        buf = io.StringIO()
        old_env = os.environ.get("OPENCODE_SESSION_ID")
        try:
            os.environ["OPENCODE_SESSION_ID"] = "kid_a"
            with contextlib.redirect_stdout(buf):
                rc = oc_tags.main(["which", "--db", self.db, "--tags-db", self.tags_db])
            self.assertEqual(rc, 0)
            self.assertEqual(buf.getvalue().strip().split("\t"), ["billing", "manual", "root_a", "session"])
        finally:
            if old_env is None:
                os.environ.pop("OPENCODE_SESSION_ID", None)
            else:
                os.environ["OPENCODE_SESSION_ID"] = old_env

    def test_load_aggregate_helper(self):
        agg = oc_tags.load_aggregate(db_path=self.db, tags_db=self.tags_db, days=7)
        self.assertIsNotNone(agg.window)
        self.assertIn("root_a", agg.root_totals)

    def test_broken_pipe_suppressed(self):
        class BrokenPipeWriter:
            def write(self, s):
                raise BrokenPipeError(32, "Broken pipe")
            def flush(self):
                raise BrokenPipeError(32, "Broken pipe")

        with contextlib.redirect_stdout(BrokenPipeWriter()):
            rc = oc_tags.main(["top", "--days", "7", "--db", self.db, "--tags-db", self.tags_db])
        self.assertEqual(rc, 0)

    def test_set_refusing_gse_id_writes_nothing(self):
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            rc = oc_tags.main(["set", "billing", "gse_x", "--db", self.db, "--tags-db", self.tags_db])
        self.assertEqual(rc, 1)
        self.assertIn("Error: 'gse_x' is a pigeon id; tag the goose session as goose:<native id> (in a goose session: goose:$AGENT_SESSION_ID; else pigeon sessions.backend_session_id)\n", err.getvalue())
        with oc_tags.open_store(self.tags_db) as st:
            self.assertEqual(oc_tags.session_tags(st), {})

    def test_set_refusing_goose_prefixed_gse_id_writes_nothing(self):
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            rc = oc_tags.main(["set", "billing", "goose:gse_x", "--db", self.db, "--tags-db", self.tags_db])
        self.assertEqual(rc, 1)
        self.assertIn("Error: 'goose:gse_x' is a pigeon id; tag the goose session as goose:<native id> (in a goose session: goose:$AGENT_SESSION_ID; else pigeon sessions.backend_session_id)\n", err.getvalue())
        with oc_tags.open_store(self.tags_db) as st:
            self.assertEqual(oc_tags.session_tags(st), {})

    def test_set_refusing_bare_goose_id(self):
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            rc = oc_tags.main(["set", "billing", "20261102_2", "--db", self.db, "--tags-db", self.tags_db])
        self.assertEqual(rc, 1)
        self.assertIn("Error: '20261102_2' looks like a goose session id; did you mean goose:20261102_2?\n", err.getvalue())
        with oc_tags.open_store(self.tags_db) as st:
            self.assertEqual(oc_tags.session_tags(st), {})

    def test_set_accepting_prefixed_goose_id(self):
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            rc = oc_tags.main(["set", "billing", "goose:20261102_2", "--db", self.db, "--tags-db", self.tags_db])
        self.assertEqual(rc, 0)
        with oc_tags.open_store(self.tags_db) as st:
            self.assertEqual(oc_tags.session_tags(st), {"goose:20261102_2": "billing"})

    def test_rm_stored_gse_id_still_removes_it(self):
        with oc_tags.open_store(self.tags_db) as st:
            oc_tags.set_session_tag(st, "gse_x", "billing")
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            rc = oc_tags.main(["rm", "gse_x", "--tags-db", self.tags_db])
        self.assertEqual(rc, 0)
        with oc_tags.open_store(self.tags_db) as st:
            self.assertEqual(oc_tags.session_tags(st), {})

    def test_rm_missing_bare_goose_id_prints_hint(self):
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            rc = oc_tags.main(["rm", "20261102_2", "--tags-db", self.tags_db])
        self.assertEqual(rc, 1)
        expected = "Error: no session tag found for '20261102_2'\n'20261102_2' looks like a goose session id; did you mean goose:20261102_2?\n"
        self.assertEqual(err.getvalue(), expected)

    def test_which_gse_id_keeps_exit_zero_and_today_output(self):
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            rc = oc_tags.main(["which", "gse_x", "--db", self.db, "--tags-db", self.tags_db])
        self.assertEqual(rc, 0)
        self.assertEqual(buf.getvalue(), "auto:no-dir\tauto\tgse_x\tauto\n")


class TestSessionsSubcommand(unittest.TestCase):
    """`oc-tags sessions <tag>` (workstation-p8ch): newline-separated ids."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.tags_db = str(Path(self.tmp.name) / "tags.db")
        with oc_tags.open_store(self.tags_db) as st:
            oc_tags.set_session_tag(st, "ses_fixture_b", "alpha")
            oc_tags.set_session_tag(st, "ses_fixture_a", "alpha")
            oc_tags.set_session_tag(st, "ses_fixture_c", "beta")

    def tearDown(self):
        self.tmp.cleanup()

    def _run(self, *argv):
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            rc = oc_tags.main(["sessions", *argv, "--tags-db", self.tags_db])
        return rc, out.getvalue(), err.getvalue()

    def test_lists_only_that_tags_ids_sorted_one_per_line(self):
        rc, out, _ = self._run("alpha")
        self.assertEqual(rc, 0)
        self.assertEqual(out, "ses_fixture_a\nses_fixture_b\n")

    def test_unknown_tag_is_empty_output_exit_zero(self):
        rc, out, err = self._run("gamma")
        self.assertEqual(rc, 0)
        self.assertEqual(out, "")
        self.assertEqual(err, "")

    def test_tag_is_normalised_like_set(self):
        rc, out, _ = self._run("  BETA ")
        self.assertEqual(rc, 0)
        self.assertEqual(out, "ses_fixture_c\n")

    def test_missing_tags_db_is_empty_not_an_error(self):
        missing = str(Path(self.tmp.name) / "nope" / "tags.db")
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            rc = oc_tags.main(["sessions", "alpha", "--tags-db", missing])
        self.assertEqual(rc, 0)
        self.assertEqual(out.getvalue(), "")
        self.assertFalse(os.path.exists(missing), "a read must not create tags.db")

    def test_invalid_tag_exits_nonzero(self):
        rc, out, err = self._run("auto:x")
        self.assertEqual(rc, 1)
        self.assertEqual(out, "")
        self.assertIn("auto:", err)


class TestWindowDerivedBuckets(unittest.TestCase):
    """Buckets come from the window, not from observed rows (workstation-6f0c).

    Deriving them from rows DELETED empty buckets: days=1 hourly drew 19
    contiguous bars for a 48-hour window with labels jumping 05 -> 08 -> 10.
    The area chart lied by interpolating across a gap; bars lied by removing
    it, which misleads about WHEN as well as HOW MUCH.
    """

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.db = str(Path(self.tmp.name) / "opencode.db")
        conn = sqlite3.connect(self.db)
        conn.execute("CREATE TABLE session (id TEXT PRIMARY KEY, parent_id TEXT, directory TEXT, title TEXT, time_created INTEGER, time_updated INTEGER)")
        conn.execute("CREATE TABLE message (id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER, data TEXT)")
        conn.execute("INSERT INTO session VALUES ('s1', NULL, '/home/dev/projects/repo', 'T', 0, 0)")
        self.now = 1788874200000  # 2026-09-08 09:30 ET
        # Rows at 05, 08 and 09 -- UNEVEN gaps on purpose. With evenly spaced
        # rows the label-spacing test cannot fail: two data points yield one
        # interval, and a set of one element is trivially uniform.
        for i, off in enumerate((-4 * 3600 * 1000, -1 * 3600 * 1000, 0)):
            conn.execute(
                "INSERT INTO message VALUES (?, 's1', ?, ?)",
                (f"m{i}", self.now + off, json.dumps({"role": "assistant", "cost": 2.0, "modelID": "m", "tokens": {"input": 1, "output": 1}})),
            )
        conn.commit()
        conn.close()

    def tearDown(self):
        self.tmp.cleanup()

    def _agg(self, since_off_h, until_off_h, bucket="hour", now=None):
        return oc_tags.aggregate(
            self.db,
            since_ms=self.now + since_off_h * 3600 * 1000,
            until_ms=self.now + until_off_h * 3600 * 1000,
            bucket=bucket,
            session_tags={},
            now_ms=self.now if now is None else now,
        )

    def test_empty_hours_between_data_are_kept_as_buckets(self):
        agg = self._agg(-5, 1)
        # Window is 04:30 -> 10:30, clamped to now (09:30). The bucket holding
        # since_ms counts: a row at 04:45 is inside the window and belongs to
        # hour 04, so omitting it would drop a slot that can hold data.
        # Data exists only in 05 and 09; 06/07/08 are the empties under test.
        self.assertEqual(
            agg.buckets,
            ["2026-09-08T04", "2026-09-08T05", "2026-09-08T06",
             "2026-09-08T07", "2026-09-08T08", "2026-09-08T09"],
        )

    def test_buckets_are_contiguous_in_time(self):
        agg = self._agg(-8, 1)
        hours = [int(b[-2:]) for b in agg.buckets]
        self.assertEqual(hours, list(range(hours[0], hours[0] + len(hours))))

    def test_no_buckets_are_drawn_beyond_now(self):
        # calculate_window ends at tomorrow 00:00, so without a clamp an hourly
        # view would draw a dozen empty FUTURE hours.
        agg = oc_tags.load_aggregate(db_path=self.db, tags_db="/nonexistent", days=1, now_ms=self.now)
        self.assertEqual(agg.buckets[-1], "2026-09-08T09")

    def test_clamping_to_now_keeps_the_partial_bucket_detectable(self):
        # The clamp is what makes the newest bucket the CURRENT one, which is
        # what partial-bucket detection depends on. Without it the newest
        # bucket would be 23:00 and an in-flight turn would go unlabelled.
        agg = oc_tags.load_aggregate(db_path=self.db, tags_db="/nonexistent", days=1, now_ms=self.now)
        self.assertEqual(agg.partial_bucket, "2026-09-08T09")

    def test_observed_data_is_never_dropped_off_the_axis(self):
        # A row timestamped ahead of now (clock skew between concurrent serves)
        # must still get a slot, or its dollars would count in the legend total
        # while appearing in no bar.
        conn = sqlite3.connect(self.db)
        conn.execute(
            "INSERT INTO message VALUES ('future', 's1', ?, ?)",
            (self.now + 6 * 3600 * 1000, json.dumps({"role": "assistant", "cost": 3.0, "modelID": "m", "tokens": {"input": 1, "output": 1}})),
        )
        conn.commit()
        conn.close()
        agg = self._agg(-2, 8)
        self.assertIn("2026-09-08T15", agg.buckets)
        # ...and the hours between now and that row must be filled in, not
        # skipped. Unioning the stray key onto a now-clamped range produced
        # [T07, T08, T09, T15]: data preserved, axis broken -- the same defect
        # in the code written to prevent the other one.
        hours = [int(b[-2:]) for b in agg.buckets]
        self.assertEqual(hours, list(range(hours[0], hours[0] + len(hours))))

    def test_partial_bucket_survives_a_later_bucket_being_appended(self):
        # Detection is membership, not "is the newest bucket". The union above
        # can append a clock-skewed bucket AFTER the current one, and the
        # in-flight bucket must still be labelled partial -- otherwise one
        # skewed row silently removes the under-reporting warning from a bar
        # that is genuinely still filling.
        conn = sqlite3.connect(self.db)
        conn.execute(
            "INSERT INTO message VALUES ('future', 's1', ?, ?)",
            (self.now + 6 * 3600 * 1000, json.dumps({"role": "assistant", "cost": 3.0, "modelID": "m", "tokens": {"input": 1, "output": 1}})),
        )
        conn.commit()
        conn.close()
        agg = self._agg(-2, 8)
        self.assertGreater(agg.buckets[-1], "2026-09-08T09")  # a later bucket exists
        self.assertEqual(agg.partial_bucket, "2026-09-08T09")  # yet 09 is still partial

    def test_the_current_bucket_is_always_marked_partial(self):
        # Also a consequence: the window always contains now, so the current
        # bucket always exists and is always labelled. Previously the label
        # appeared only once that bucket had rows, which meant an in-flight
        # turn that had not yet recorded cost went unmarked -- a false
        # negative on exactly the bar most likely to be under-reporting.
        empty = str(Path(self.tmp.name) / "empty.db")
        conn = sqlite3.connect(empty)
        conn.execute("CREATE TABLE session (id TEXT PRIMARY KEY, parent_id TEXT, directory TEXT, title TEXT, time_created INTEGER, time_updated INTEGER)")
        conn.execute("CREATE TABLE message (id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER, data TEXT)")
        conn.commit()
        conn.close()
        agg = oc_tags.load_aggregate(db_path=empty, tags_db="/nonexistent", days=1, now_ms=self.now)
        self.assertEqual(agg.partial_bucket, "2026-09-08T09")

class TestRetiredDirTagWarning(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.db = str(Path(self.tmp.name) / "opencode.db")
        _fixture_db(self.db)
        self.tags_db = str(Path(self.tmp.name) / "tags.db")
        # The warning is once per process; each test is its own "process".
        oc_tags._warned_retired_dir_tags = False

    def tearDown(self):
        self.tmp.cleanup()

    def test_warning_is_emitted_once_per_process(self):
        with oc_tags.open_store(self.tags_db) as st:
            st.execute(
                "INSERT INTO dir_tag (pattern, tag, created_at) VALUES (?, ?, ?)",
                ("/home/dev/projects/mono", "monorepo", 0),
            )
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            for _ in range(3):
                oc_tags.load_aggregate(
                    days=7, db_path=self.db, tags_db=self.tags_db,
                )
        self.assertEqual(err.getvalue().count("retired directory rule"), 1)

    def test_non_empty_dir_tag_ignored_and_warns_on_which(self):
        with oc_tags.open_store(self.tags_db) as st:
            st.execute(
                "INSERT INTO dir_tag (pattern, tag, created_at) VALUES (?, ?, ?)",
                ("/home/dev/projects/mono", "monorepo", 0),
            )
        buf, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(buf), contextlib.redirect_stderr(err):
            rc = oc_tags.main(["which", "root_a", "--db", self.db, "--tags-db", self.tags_db])
        self.assertEqual(rc, 0)
        self.assertEqual(
            buf.getvalue().strip().split("\t"),
            ["auto:mono", "auto", "root_a", "auto"],
        )
        self.assertIn(
            "Warning: tags.db has 1 retired directory rule(s) in dir_tag; they are ignored. Convert them to session tags (see pkgs/oc-tags/README.md).\n",
            err.getvalue(),
        )

    def test_non_empty_dir_tag_warns_on_report(self):
        with oc_tags.open_store(self.tags_db) as st:
            st.execute(
                "INSERT INTO dir_tag (pattern, tag, created_at) VALUES (?, ?, ?)",
                ("/home/dev/projects/mono", "monorepo", 0),
            )
        buf, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(buf), contextlib.redirect_stderr(err):
            rc = oc_tags.main(["report", "--days", "7", "--db", self.db, "--tags-db", self.tags_db])
        self.assertEqual(rc, 0)
        self.assertIn(
            "Warning: tags.db has 1 retired directory rule(s) in dir_tag; they are ignored. Convert them to session tags (see pkgs/oc-tags/README.md).\n",
            err.getvalue(),
        )

    def test_non_empty_dir_tag_warns_on_top(self):
        with oc_tags.open_store(self.tags_db) as st:
            st.execute(
                "INSERT INTO dir_tag (pattern, tag, created_at) VALUES (?, ?, ?)",
                ("/home/dev/projects/mono", "monorepo", 0),
            )
        buf, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(buf), contextlib.redirect_stderr(err):
            rc = oc_tags.main(["top", "--days", "7", "--db", self.db, "--tags-db", self.tags_db])
        self.assertEqual(rc, 0)
        self.assertIn(
            "Warning: tags.db has 1 retired directory rule(s) in dir_tag; they are ignored. Convert them to session tags (see pkgs/oc-tags/README.md).\n",
            err.getvalue(),
        )

    def test_non_empty_dir_tag_warns_on_ls(self):
        with oc_tags.open_store(self.tags_db) as st:
            st.execute(
                "INSERT INTO dir_tag (pattern, tag, created_at) VALUES (?, ?, ?)",
                ("/home/dev/projects/mono", "monorepo", 0),
            )
        buf, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(buf), contextlib.redirect_stderr(err):
            rc = oc_tags.main(["ls", "--tags-db", self.tags_db])
        self.assertEqual(rc, 0)
        self.assertIn(
            "Warning: tags.db has 1 retired directory rule(s) in dir_tag; they are ignored. Convert them to session tags (see pkgs/oc-tags/README.md).\n",
            err.getvalue(),
        )

    def test_empty_dir_tag_produces_no_warning(self):
        with oc_tags.open_store(self.tags_db) as st:
            pass
        buf, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(buf), contextlib.redirect_stderr(err):
            rc = oc_tags.main(["which", "root_a", "--db", self.db, "--tags-db", self.tags_db])
        self.assertEqual(rc, 0)
        self.assertNotIn("Warning: tags.db has", err.getvalue())

    def test_absent_dir_tag_table_produces_no_warning(self):
        conn = sqlite3.connect(self.tags_db)
        conn.execute("CREATE TABLE session_tag (session_id TEXT PRIMARY KEY, tag TEXT, created_at INTEGER)")
        conn.commit()
        conn.close()

        buf, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(buf), contextlib.redirect_stderr(err):
            rc = oc_tags.main(["which", "root_a", "--db", self.db, "--tags-db", self.tags_db])
        self.assertEqual(rc, 0)
        self.assertNotIn("Warning: tags.db has", err.getvalue())


class TestGoosePricingAndRates(unittest.TestCase):
    def test_goose_rate_lookup(self):
        rate = oc_tags.goose_rate_for("claude-opus-5-5")
        self.assertIsNotNone(rate)
        self.assertEqual(rate["input"], 4.0)
        self.assertEqual(rate["output"], 20.0)
        self.assertEqual(rate["cache_read"], 0.20)
        self.assertEqual(rate["cache_write"], 5.0)

        # Strips suffix
        rate_suffixed = oc_tags.goose_rate_for("claude-opus-5-5@something")
        self.assertEqual(rate, rate_suffixed)

        # Unknown model returns None
        self.assertIsNone(oc_tags.goose_rate_for("unknown-model-xyz"))
        self.assertIsNone(oc_tags.goose_rate_for(None))

    def test_compute_goose_cost_ledger_present(self):
        cost, unpriced = oc_tags.compute_goose_cost(
            model="claude-opus-5-5",
            input_tokens=1000,
            output_tokens=500,
            cache_read_tokens=200,
            cache_write_tokens=100,
            ledger_cost=0.05,
        )
        self.assertEqual(cost, 0.05)
        self.assertFalse(unpriced)

    def test_compute_goose_cost_null_cost_with_cache_semantics(self):
        # input_tokens in goose includes cache_read + cache_write
        # uncached_in = 1000 - 200 - 100 = 700
        # cost = (700 * 4 + 500 * 20 + 200 * 0.2 + 100 * 5) / 1e6 = (2800 + 10000 + 40 + 500) / 1e6 = 0.01334
        cost, unpriced = oc_tags.compute_goose_cost(
            model="claude-opus-5-5",
            input_tokens=1000,
            output_tokens=500,
            cache_read_tokens=200,
            cache_write_tokens=100,
            ledger_cost=None,
        )
        self.assertAlmostEqual(cost, 0.01334, places=6)
        self.assertFalse(unpriced)

    def test_compute_goose_cost_null_cost_unknown_model(self):
        cost, unpriced = oc_tags.compute_goose_cost(
            model="unpriced-new-model",
            input_tokens=1000,
            output_tokens=500,
            cache_read_tokens=200,
            cache_write_tokens=100,
            ledger_cost=None,
        )
        self.assertEqual(cost, 0.0)
        self.assertTrue(unpriced)

    def test_dated_gemini_rates(self):
        # Through 2026-12-31: introductory rate 0.75 / 3.75
        rate_2026 = oc_tags.goose_rate_for("gemini-3.6-flash", day="2026-09-08")
        self.assertIsNotNone(rate_2026)
        self.assertEqual(rate_2026["input"], 0.75)
        self.assertEqual(rate_2026["output"], 3.75)
        self.assertEqual(rate_2026["cache_read"], 0.075)

        # From 2027-01-01: standard rate 1.50 / 7.50
        rate_2027 = oc_tags.goose_rate_for("gemini-3.6-flash", day="2027-01-01")
        self.assertIsNotNone(rate_2027)
        self.assertEqual(rate_2027["input"], 1.50)
        self.assertEqual(rate_2027["output"], 7.50)
        self.assertEqual(rate_2027["cache_read"], 0.15)

    def test_dated_gemini_4_argon_rates(self):
        # Intro 2 / 10 / 0.10 through 2026-11-30; standard 4 / 20 / 0.20 from
        # 2026-12-01 (boundary inclusive).
        last_intro = oc_tags.goose_rate_for("gemini-4-argon", day="2026-11-30")
        self.assertEqual(
            (last_intro["input"], last_intro["output"], last_intro["cache_read"]),
            (2.0, 10.0, 0.10))
        standard = oc_tags.goose_rate_for("gemini-4-argon", day="2026-12-01")
        self.assertEqual(
            (standard["input"], standard["output"], standard["cache_read"]),
            (4.0, 20.0, 0.20))

    def test_dated_gemini_4_hydrogen_rates(self):
        # Flat 1.50 / 7.50 / 0.075 (no promo).
        rate = oc_tags.goose_rate_for("gemini-4-hydrogen", day="2026-11-12")
        self.assertEqual(
            (rate["input"], rate["output"], rate["cache_read"]),
            (1.5, 7.5, 0.075))

    def test_dated_gemini_4_neon_rates(self):
        rate = oc_tags.goose_rate_for("gemini-4-neon", day="2026-11-24")
        self.assertEqual(
            (rate["input"], rate["output"], rate["cache_read"], rate["cache_write"]),
            (3.0, 15.0, 0.15, 0.0))
        self.assertEqual(oc_tags.goose_rate_for("gemini-4-neon", day="2027-01-12")["cache_write"], 3.75)


class TestGooseRateDrift(unittest.TestCase):
    """Assert GOOSE_MODEL_RATES stays in sync with pkgs/oc-cost/oc_cost.py."""

    def setUp(self):
        import importlib.util
        oc_cost_path = Path(__file__).resolve().parent.parent / "oc-cost" / "oc_cost.py"
        spec = importlib.util.spec_from_file_location("oc_cost", str(oc_cost_path))
        self.oc_cost = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(self.oc_cost)

    def test_every_goose_model_matches_oc_cost(self):
        dates = ["2026-09-08", "2027-01-02"]
        for model in oc_tags.GOOSE_MODEL_RATES:
            for d in dates:
                goose_rate = oc_tags.goose_rate_for(model, day=d)
                self.assertIsNotNone(goose_rate, f"No goose rate for {model} on {d}")

                # Match in oc-cost under google-vertex, google-vertex-anthropic, or anthropic
                if ("google-vertex", model) in self.oc_cost.RATES:
                    cost_rate = self.oc_cost.rate_for("google-vertex", model, day=d)
                elif ("google-vertex-anthropic", model) in self.oc_cost.RATES:
                    cost_rate = self.oc_cost.rate_for("google-vertex-anthropic", model, day=d)
                elif ("openai", model) in self.oc_cost.RATES:
                    cost_rate = self.oc_cost.rate_for("openai", model, day=d)
                elif model.startswith("gpt-"):
                    # Codex models sourced from users/dev/opencode-config.nix
                    continue
                else:
                    cost_rate = self.oc_cost.rate_for("anthropic", model, day=d)
                self.assertIsNotNone(cost_rate, f"oc-cost has no rate for {model} on {d}")

                self.assertEqual(
                    goose_rate["input"], cost_rate["input"],
                    f"input rate mismatch for {model} on {d}: {goose_rate['input']} vs {cost_rate['input']}"
                )
                self.assertEqual(
                    goose_rate["output"], cost_rate["output"],
                    f"output rate mismatch for {model} on {d}: {goose_rate['output']} vs {cost_rate['output']}"
                )
                self.assertEqual(
                    goose_rate["cache_read"], cost_rate["cache_read"],
                    f"cache_read rate mismatch for {model} on {d}: {goose_rate['cache_read']} vs {cost_rate['cache_read']}"
                )
                self.assertEqual(
                    goose_rate["cache_write"], cost_rate.get("cache_write", 0),
                    f"cache_write rate mismatch for {model} on {d}: {goose_rate['cache_write']} vs {cost_rate.get('cache_write', 0)}"
                )


class TestGooseSlug(unittest.TestCase):
    def test_slug_from_recipe_title(self):
        r_json = json.dumps({"title": "Example Recipe", "version": "1.0.0"})
        slug = oc_tags.goose_slug(r_json, name="fallback name", session_type="user")
        self.assertEqual(slug, "example-recipe")
        self.assertEqual(oc_tags.goose_auto_key(r_json, name="fallback name", session_type="user"), "auto:goose/example-recipe")

    def test_slug_from_session_name(self):
        # Empty title in recipe
        r_json = json.dumps({"title": "   ", "version": "1.0.0"})
        slug = oc_tags.goose_slug(r_json, name="Batch 123 Task", session_type="user")
        self.assertEqual(slug, "batch-123-task")

        # Invalid recipe json
        slug2 = oc_tags.goose_slug("not valid json", name="My Analysis", session_type="user")
        self.assertEqual(slug2, "my-analysis")

    def test_slug_from_session_type(self):
        slug = oc_tags.goose_slug(None, name="", session_type="scheduled")
        self.assertEqual(slug, "scheduled")

    def test_slug_fallback(self):
        slug = oc_tags.goose_slug(None, name="", session_type="")
        self.assertEqual(slug, "session")


def _fixture_goose_db(path: str) -> None:
    conn = sqlite3.connect(path)
    conn.executescript(
        """
        CREATE TABLE sessions (
            id TEXT PRIMARY KEY,
            name TEXT NOT NULL DEFAULT '',
            description TEXT NOT NULL DEFAULT '',
            session_type TEXT NOT NULL DEFAULT 'user',
            working_dir TEXT NOT NULL,
            created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
            provider_name TEXT,
            recipe_json TEXT,
            parent_session_id TEXT
        );
        CREATE TABLE usage_ledger (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            session_id TEXT NOT NULL REFERENCES sessions(id),
            created_timestamp INTEGER NOT NULL,
            model TEXT,
            input_tokens INTEGER,
            output_tokens INTEGER,
            total_tokens INTEGER,
            cache_read_tokens INTEGER,
            cache_write_tokens INTEGER,
            cost REAL,
            cost_source TEXT,
            is_compaction INTEGER DEFAULT 0
        );
        """
    )
    # Timestamps in seconds (FIXTURE_NOW_MS is in ms)
    now_s = FIXTURE_NOW_MS // 1000

    # root_1: recipe title "Alpha Run", cost NULL -> priced
    conn.execute(
        "INSERT INTO sessions (id, name, session_type, working_dir, created_at, provider_name, recipe_json, parent_session_id) "
        "VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
        ("root_1", "", "user", "/home/dev/projects/alpha", "2026-09-08 13:30:00", "gcp_vertex_ai", json.dumps({"title": "Alpha Run"}), None),
    )
    conn.execute(
        "INSERT INTO usage_ledger (session_id, created_timestamp, model, input_tokens, output_tokens, cache_read_tokens, cache_write_tokens, cost) "
        "VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
        ("root_1", now_s, "claude-opus-5-5", 1000, 500, 200, 100, None),
    )

    # child_1: rolls up to root_1, explicit cost 0.05
    conn.execute(
        "INSERT INTO sessions (id, name, session_type, working_dir, created_at, provider_name, recipe_json, parent_session_id) "
        "VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
        ("child_1", "Sub task", "user", "/home/dev/projects/alpha", "2026-09-08 13:31:00", "gcp_vertex_ai", None, "root_1"),
    )
    conn.execute(
        "INSERT INTO usage_ledger (session_id, created_timestamp, model, input_tokens, output_tokens, cost) "
        "VALUES (?, ?, ?, ?, ?, ?)",
        ("child_1", now_s + 60, "claude-opus-5-5", 500, 100, 0.05),
    )

    # root_2: name "Beta Task", explicit cost 1.00
    conn.execute(
        "INSERT INTO sessions (id, name, session_type, working_dir, created_at, provider_name, recipe_json, parent_session_id) "
        "VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
        ("root_2", "Beta Task", "user", "/home/dev/projects/beta", "2026-09-08 13:30:00", "gcp_vertex_ai", None, None),
    )
    conn.execute(
        "INSERT INTO usage_ledger (session_id, created_timestamp, model, input_tokens, output_tokens, cost) "
        "VALUES (?, ?, ?, ?, ?, ?)",
        ("root_2", now_s, "claude-opus-5-5", 2000, 1000, 1.00),
    )

    # root_3: session_type "scheduled", unpriced model
    conn.execute(
        "INSERT INTO sessions (id, name, session_type, working_dir, created_at, provider_name, recipe_json, parent_session_id) "
        "VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
        ("root_3", "", "scheduled", "/home/dev/projects/gamma", "2026-09-08 13:30:00", "gcp_vertex_ai", None, None),
    )
    conn.execute(
        "INSERT INTO usage_ledger (session_id, created_timestamp, model, input_tokens, output_tokens, cache_read_tokens, cache_write_tokens, cost) "
        "VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
        ("root_3", now_s, "unpriced-model-xyz", 500, 50, 100, 0, None),
    )

    # row outside window (old)
    conn.execute(
        "INSERT INTO usage_ledger (session_id, created_timestamp, model, input_tokens, output_tokens, cost) "
        "VALUES (?, ?, ?, ?, ?, ?)",
        ("root_2", now_s - 30 * 86400, "claude-opus-5-5", 5000, 2000, 99.0),
    )

    # unreferenced session (no usage ledger rows)
    conn.execute(
        "INSERT INTO sessions (id, name, session_type, working_dir, created_at, provider_name, recipe_json, parent_session_id) "
        "VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
        ("unref_s", "Unreferenced Session", "user", "/home/dev/projects/unreferenced", "2026-09-08 13:30:00", "gcp_vertex_ai", None, None),
    )
    conn.commit()
    conn.close()


class TestGooseAggregate(unittest.TestCase):
    def setUp(self):
        self.td = tempfile.TemporaryDirectory()
        self.goose_db = os.path.join(self.td.name, "goose.db")
        self.empty_opencode_db = os.path.join(self.td.name, "opencode.db")
        _fixture_goose_db(self.goose_db)

        # Empty opencode db
        conn = sqlite3.connect(self.empty_opencode_db)
        conn.executescript(
            """
            CREATE TABLE session (id TEXT PRIMARY KEY, parent_id TEXT, directory TEXT, title TEXT);
            CREATE TABLE message (id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER, data TEXT);
            """
        )
        conn.commit()
        conn.close()

    def tearDown(self):
        self.td.cleanup()

    def test_aggregate_goose_pricing_and_cache_semantics(self):
        # Window around FIXTURE_NOW_MS
        since_ms = FIXTURE_NOW_MS - 86400 * 1000
        until_ms = FIXTURE_NOW_MS + 86400 * 1000
        agg = oc_tags.aggregate(
            self.empty_opencode_db,
            since_ms=since_ms,
            until_ms=until_ms,
            bucket="day",
            session_tags={},
            goose_db_path=self.goose_db,
            now_ms=FIXTURE_NOW_MS,
        )
        # root_1: uncached_in = 1000-200-100 = 700; cost = (700*4 + 500*20 + 200*0.2 + 100*5)/1e6 = 0.01334
        # child_1: ledger cost = 0.05
        # Total for goose:root_1 = 0.01334 + 0.05 = 0.06334
        self.assertIn("goose:root_1", agg.root_totals)
        self.assertAlmostEqual(agg.root_totals["goose:root_1"], 0.06334, places=5)

    def test_aggregate_goose_auto_tag_fallback(self):
        since_ms = FIXTURE_NOW_MS - 86400 * 1000
        until_ms = FIXTURE_NOW_MS + 86400 * 1000
        agg = oc_tags.aggregate(
            self.empty_opencode_db,
            since_ms=since_ms,
            until_ms=until_ms,
            bucket="day",
            session_tags={},
            goose_db_path=self.goose_db,
            now_ms=FIXTURE_NOW_MS,
        )
        # root_1 recipe title "Alpha Run" -> auto:goose/alpha-run
        # root_2 name "Beta Task" -> auto:goose/beta-task
        # root_3 session_type "scheduled" -> auto:goose/scheduled
        self.assertIn("auto:goose/alpha-run", agg.totals)
        self.assertAlmostEqual(agg.totals["auto:goose/alpha-run"], 0.06334, places=5)
        self.assertEqual(agg.sources["auto:goose/alpha-run"], "auto")

        self.assertIn("auto:goose/beta-task", agg.totals)
        self.assertAlmostEqual(agg.totals["auto:goose/beta-task"], 1.00, places=5)

        self.assertIn("auto:goose/scheduled", agg.totals)
        self.assertEqual(agg.totals["auto:goose/scheduled"], 0.0)

    def test_aggregate_goose_explicit_session_tag(self):
        since_ms = FIXTURE_NOW_MS - 86400 * 1000
        until_ms = FIXTURE_NOW_MS + 86400 * 1000
        # Tag goose:root_1 explicitly
        session_tags = {"goose:root_1": "alpha-runs"}
        agg = oc_tags.aggregate(
            self.empty_opencode_db,
            since_ms=since_ms,
            until_ms=until_ms,
            bucket="day",
            session_tags=session_tags,
            goose_db_path=self.goose_db,
            now_ms=FIXTURE_NOW_MS,
        )
        self.assertIn("alpha-runs", agg.totals)
        self.assertAlmostEqual(agg.totals["alpha-runs"], 0.06334, places=5)
        self.assertEqual(agg.sources["alpha-runs"], "manual")
        self.assertNotIn("auto:goose/alpha-run", agg.totals)

    def test_aggregate_goose_excluded_from_claude_providers(self):
        since_ms = FIXTURE_NOW_MS - 86400 * 1000
        until_ms = FIXTURE_NOW_MS + 86400 * 1000
        agg = oc_tags.aggregate(
            self.empty_opencode_db,
            since_ms=since_ms,
            until_ms=until_ms,
            bucket="day",
            session_tags={},
            goose_db_path=self.goose_db,
            now_ms=FIXTURE_NOW_MS,
        )
        # Claude provider spend must remain 0 / empty
        self.assertEqual(len(agg.claude_day), 0)
        self.assertEqual(len(agg.cap_hits), 0)

    def test_aggregate_goose_window_filtering(self):
        since_ms = FIXTURE_NOW_MS - 86400 * 1000
        until_ms = FIXTURE_NOW_MS + 86400 * 1000
        agg = oc_tags.aggregate(
            self.empty_opencode_db,
            since_ms=since_ms,
            until_ms=until_ms,
            bucket="day",
            session_tags={},
            goose_db_path=self.goose_db,
            now_ms=FIXTURE_NOW_MS,
        )
        # Old 99.0 cost was 30 days ago, must not be included
        self.assertEqual(agg.totals["auto:goose/beta-task"], 1.00)

    def test_aggregate_goose_unpriced_tokens_semantics(self):
        since_ms = FIXTURE_NOW_MS - 86400 * 1000
        until_ms = FIXTURE_NOW_MS + 86400 * 1000
        agg = oc_tags.aggregate(
            self.empty_opencode_db,
            since_ms=since_ms,
            until_ms=until_ms,
            bucket="day",
            session_tags={},
            goose_db_path=self.goose_db,
            now_ms=FIXTURE_NOW_MS,
        )
        # root_3: model unpriced-model-xyz, in=500, out=50, cread=100, cwrite=0
        # uncached_in = 500 - 100 - 0 = 400.
        # total tokens with opencode semantics = 400 + 50 + 100 + 0 = 550.
        self.assertIn("unpriced-model-xyz", agg.unpriced)
        self.assertEqual(agg.unpriced["unpriced-model-xyz"]["messages"], 1)
        self.assertEqual(agg.unpriced["unpriced-model-xyz"]["tokens"], 550)

    def test_aggregate_goose_missing_db_silently_skipped(self):
        since_ms = FIXTURE_NOW_MS - 86400 * 1000
        until_ms = FIXTURE_NOW_MS + 86400 * 1000
        agg = oc_tags.aggregate(
            self.empty_opencode_db,
            since_ms=since_ms,
            until_ms=until_ms,
            bucket="day",
            session_tags={},
            goose_db_path=os.path.join(self.td.name, "non_existent.db"),
            now_ms=FIXTURE_NOW_MS,
        )
        self.assertEqual(len(agg.totals), 0)

    def test_top_shows_untagged_goose_roots(self):
        # root_meta should have title and directory
        since_ms = FIXTURE_NOW_MS - 86400 * 1000
        until_ms = FIXTURE_NOW_MS + 86400 * 1000
        agg = oc_tags.aggregate(
            self.empty_opencode_db,
            since_ms=since_ms,
            until_ms=until_ms,
            bucket="day",
            session_tags={},
            goose_db_path=self.goose_db,
            now_ms=FIXTURE_NOW_MS,
        )
        meta = agg.root_meta.get("goose:root_1")
        self.assertIsNotNone(meta)
        self.assertEqual(meta["title"], "Alpha Run")
        self.assertEqual(meta["directory"], "/home/dev/projects/alpha")
        self.assertEqual(meta["source"], "auto")

    def test_aggregate_restricts_sessions_to_referenced_in_window(self):
        since_ms = FIXTURE_NOW_MS - 86400 * 1000
        until_ms = FIXTURE_NOW_MS + 86400 * 1000
        agg = oc_tags.aggregate(
            self.empty_opencode_db,
            since_ms=since_ms,
            until_ms=until_ms,
            bucket="day",
            session_tags={},
            goose_db_path=self.goose_db,
            now_ms=FIXTURE_NOW_MS,
        )
        # unref_s has no usage ledger rows in the window and should not be loaded into root_meta
        self.assertNotIn("goose:unref_s", agg.root_meta)


class TestGooseCliCommands(unittest.TestCase):
    def setUp(self):
        self.td = tempfile.TemporaryDirectory()
        self.tags_db = os.path.join(self.td.name, "tags.db")
        self.goose_db = os.path.join(self.td.name, "goose.db")
        self.opencode_db = os.path.join(self.td.name, "opencode.db")
        _fixture_goose_db(self.goose_db)

        # Empty opencode db
        conn = sqlite3.connect(self.opencode_db)
        conn.executescript(
            """
            CREATE TABLE session (id TEXT PRIMARY KEY, parent_id TEXT, directory TEXT, title TEXT);
            CREATE TABLE message (id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER, data TEXT);
            """
        )
        conn.commit()
        conn.close()

    def tearDown(self):
        self.td.cleanup()

    def test_set_goose_dir_exact_match(self):
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            # /home/dev/projects/alpha matches root_1 and child_1
            rc = oc_tags.main([
                "set", "alpha-runs",
                "--goose-dir", "/home/dev/projects/alpha/",
                "--tags-db", self.tags_db,
                "--goose-db", self.goose_db,
                "--db", self.opencode_db,
            ])
        self.assertEqual(rc, 0)
        self.assertEqual(buf.getvalue().strip(), "tagged 2 goose session(s) as alpha-runs")

        # Verify rows in tags.db
        with oc_tags.open_store(self.tags_db, readonly=True) as st:
            s_tags = oc_tags.session_tags(st)
        self.assertEqual(s_tags.get("goose:root_1"), "alpha-runs")
        self.assertEqual(s_tags.get("goose:child_1"), "alpha-runs")
        self.assertNotIn("goose:root_2", s_tags)

    def test_set_goose_dir_multiple_dirs(self):
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            rc = oc_tags.main([
                "set", "combo-runs",
                "--goose-dir", "/home/dev/projects/alpha",
                "--goose-dir", "/home/dev/projects/beta",
                "--tags-db", self.tags_db,
                "--goose-db", self.goose_db,
                "--db", self.opencode_db,
            ])
        self.assertEqual(rc, 0)
        self.assertEqual(buf.getvalue().strip(), "tagged 3 goose session(s) as combo-runs")

    def test_set_goose_dir_since_filter(self):
        # In fixture: root_1 created_at is 2026-09-08 13:30:00 UTC (1788874200000 ms)
        # child_1 created_at is 2026-09-08 13:31:00 UTC (1788874260000 ms)
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            rc = oc_tags.main([
                "set", "recent-alpha",
                "--goose-dir", "/home/dev/projects/alpha",
                "--since", "1788874230000",
                "--tags-db", self.tags_db,
                "--goose-db", self.goose_db,
                "--db", self.opencode_db,
            ])
        self.assertEqual(rc, 0)
        # Only child_1 meets created_at >= since
        self.assertEqual(buf.getvalue().strip(), "tagged 1 goose session(s) as recent-alpha")

    def test_set_goose_dir_zero_matches(self):
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            rc = oc_tags.main([
                "set", "alpha-runs",
                "--goose-dir", "/home/dev/projects/nonexistent",
                "--tags-db", self.tags_db,
                "--goose-db", self.goose_db,
                "--db", self.opencode_db,
            ])
        self.assertEqual(rc, 0)
        self.assertEqual(buf.getvalue().strip(), "tagged 0 goose session(s) as alpha-runs")

    def test_set_goose_dir_invalid_tag(self):
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            rc = oc_tags.main([
                "set", "auto:forbidden",
                "--goose-dir", "/home/dev/projects/alpha",
                "--tags-db", self.tags_db,
                "--goose-db", self.goose_db,
                "--db", self.opencode_db,
            ])
        self.assertEqual(rc, 1)
        self.assertIn("tag must not start with 'auto:'", err.getvalue())

    def test_rm_goose_session(self):
        # Tag root_1 first
        with oc_tags.open_store(self.tags_db) as st:
            oc_tags.set_session_tag(st, "goose:root_1", "alpha-runs")

        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            rc = oc_tags.main(["rm", "goose:root_1", "--tags-db", self.tags_db])
        self.assertEqual(rc, 0)
        self.assertEqual(buf.getvalue().strip(), "Removed session tag for 'goose:root_1'")

        with oc_tags.open_store(self.tags_db, readonly=True) as st:
            self.assertNotIn("goose:root_1", oc_tags.session_tags(st))

    def test_which_goose_session(self):
        # 1. Untagged root_1
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            rc = oc_tags.main([
                "which", "goose:root_1",
                "--tags-db", self.tags_db,
                "--goose-db", self.goose_db,
                "--db", self.opencode_db,
            ])
        self.assertEqual(rc, 0)
        line = buf.getvalue().strip()
        parts = line.split("\t")
        self.assertEqual(parts, ["auto:goose/alpha-run", "auto", "goose:root_1", "auto"])

        # 2. Untagged child_1 resolves to root_1
        buf2 = io.StringIO()
        with contextlib.redirect_stdout(buf2):
            rc = oc_tags.main([
                "which", "goose:child_1",
                "--tags-db", self.tags_db,
                "--goose-db", self.goose_db,
                "--db", self.opencode_db,
            ])
        self.assertEqual(rc, 0)
        self.assertEqual(buf2.getvalue().strip().split("\t"), ["auto:goose/alpha-run", "auto", "goose:root_1", "auto"])

        # 3. Explicitly tagged root_1
        with oc_tags.open_store(self.tags_db) as st:
            oc_tags.set_session_tag(st, "goose:root_1", "alpha-runs")

        buf3 = io.StringIO()
        with contextlib.redirect_stdout(buf3):
            rc = oc_tags.main([
                "which", "goose:child_1",
                "--tags-db", self.tags_db,
                "--goose-db", self.goose_db,
                "--db", self.opencode_db,
            ])
        self.assertEqual(rc, 0)
        self.assertEqual(buf3.getvalue().strip().split("\t"), ["alpha-runs", "manual", "goose:root_1", "session"])

    def test_sessions_lists_goose_ids(self):
        with oc_tags.open_store(self.tags_db) as st:
            oc_tags.set_session_tag(st, "goose:root_1", "alpha-runs")
            oc_tags.set_session_tag(st, "ses_open1", "alpha-runs")

        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            rc = oc_tags.main(["sessions", "alpha-runs", "--tags-db", self.tags_db])
        self.assertEqual(rc, 0)
        lines = [line.strip() for line in buf.getvalue().splitlines() if line.strip()]
        self.assertEqual(lines, ["goose:root_1", "ses_open1"])

    def test_top_command_shows_untagged_goose_roots(self):
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            rc = oc_tags.main([
                "top",
                "--days", "2",
                "--tags-db", self.tags_db,
                "--goose-db", self.goose_db,
                "--db", self.opencode_db,
            ])
        self.assertEqual(rc, 0)
        out = buf.getvalue()
        # root_1 has title "Alpha Run" and directory "/home/dev/projects/alpha"
        self.assertIn("goose:root_1", out)
        self.assertIn("Alpha Run", out)
        self.assertIn("/home/dev/projects/alpha", out)
        # root_2 has name "Beta Task" and directory "/home/dev/projects/beta"
        self.assertIn("goose:root_2", out)
        self.assertIn("Beta Task", out)
        self.assertIn("/home/dev/projects/beta", out)


class TestGooseFailureHandling(unittest.TestCase):
    def setUp(self):
        self.td = tempfile.TemporaryDirectory()
        self.tags_db = os.path.join(self.td.name, "tags.db")
        self.opencode_db = os.path.join(self.td.name, "opencode.db")
        self.bad_goose_db = os.path.join(self.td.name, "bad_goose.db")
        self.missing_goose_db = os.path.join(self.td.name, "missing_goose.db")

        # Create corrupted / invalid schema sqlite file: table usage_ledger is missing
        conn = sqlite3.connect(self.bad_goose_db)
        conn.execute("CREATE TABLE wrong_table (id INTEGER PRIMARY KEY);")
        conn.commit()
        conn.close()

        # Valid empty opencode db
        conn2 = sqlite3.connect(self.opencode_db)
        conn2.executescript(
            """
            CREATE TABLE session (id TEXT PRIMARY KEY, parent_id TEXT, directory TEXT, title TEXT);
            CREATE TABLE message (id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER, data TEXT);
            """
        )
        conn2.commit()
        conn2.close()

    def tearDown(self):
        self.td.cleanup()

    def test_corrupted_goose_db_records_warning_in_aggregate(self):
        agg = oc_tags.aggregate(
            self.opencode_db,
            since_ms=FIXTURE_NOW_MS - 1000,
            until_ms=FIXTURE_NOW_MS + 1000,
            bucket="day",
            session_tags={},
            goose_db_path=self.bad_goose_db,
            now_ms=FIXTURE_NOW_MS,
        )
        self.assertTrue(any("goose usage not counted:" in w for w in agg.warnings))

    def test_corrupted_goose_db_emits_warning_in_report_and_top(self):
        err_rep = io.StringIO()
        out_rep = io.StringIO()
        with contextlib.redirect_stderr(err_rep), contextlib.redirect_stdout(out_rep):
            rc = oc_tags.main([
                "report",
                "--days", "2",
                "--tags-db", self.tags_db,
                "--goose-db", self.bad_goose_db,
                "--db", self.opencode_db,
            ])
        self.assertEqual(rc, 0)
        self.assertIn("goose usage not counted:", err_rep.getvalue())

        err_top = io.StringIO()
        out_top = io.StringIO()
        with contextlib.redirect_stderr(err_top), contextlib.redirect_stdout(out_top):
            rc2 = oc_tags.main([
                "top",
                "--days", "2",
                "--tags-db", self.tags_db,
                "--goose-db", self.bad_goose_db,
                "--db", self.opencode_db,
            ])
        self.assertEqual(rc2, 0)
        self.assertIn("goose usage not counted:", err_top.getvalue())

    def test_set_goose_dir_corrupted_db_fails_nonzero(self):
        err = io.StringIO()
        out = io.StringIO()
        with contextlib.redirect_stderr(err), contextlib.redirect_stdout(out):
            rc = oc_tags.main([
                "set", "alpha-runs",
                "--goose-dir", "/home/dev/projects/alpha",
                "--tags-db", self.tags_db,
                "--goose-db", self.bad_goose_db,
                "--db", self.opencode_db,
            ])
        self.assertNotEqual(rc, 0)
        self.assertIn("Error:", err.getvalue())

    def test_missing_goose_db_stays_completely_silent(self):
        err_rep = io.StringIO()
        out_rep = io.StringIO()
        with contextlib.redirect_stderr(err_rep), contextlib.redirect_stdout(out_rep):
            agg = oc_tags.aggregate(
                self.opencode_db,
                since_ms=FIXTURE_NOW_MS - 1000,
                until_ms=FIXTURE_NOW_MS + 1000,
                bucket="day",
                session_tags={},
                goose_db_path=self.missing_goose_db,
                now_ms=FIXTURE_NOW_MS,
            )
            self.assertEqual(len(agg.warnings), 0)

            rc = oc_tags.main([
                "report",
                "--days", "2",
                "--tags-db", self.tags_db,
                "--goose-db", self.missing_goose_db,
                "--db", self.opencode_db,
            ])
            self.assertEqual(rc, 0)
        self.assertEqual(err_rep.getvalue(), "")

        # set --goose-dir with missing goose db exits 0 and prints tagged 0
        buf = io.StringIO()
        err_set = io.StringIO()
        with contextlib.redirect_stdout(buf), contextlib.redirect_stderr(err_set):
            rc_set = oc_tags.main([
                "set", "alpha-runs",
                "--goose-dir", "/home/dev/projects/alpha",
                "--tags-db", self.tags_db,
                "--goose-db", self.missing_goose_db,
                "--db", self.opencode_db,
            ])
        self.assertEqual(rc_set, 0)
        self.assertEqual(buf.getvalue().strip(), "tagged 0 goose session(s) as alpha-runs")
        self.assertEqual(err_set.getvalue(), "")


# Without this guard, `python3 test_oc_tags.py` imports the module, defines
# every test, runs NONE, prints nothing and exits 0 -- the exact failure mode
# documented at the bottom of pkgs/oc-cost/test_oc_cost.py. The flake check
# runs this file directly, so the guard is what makes the check able to fail.
def _ledger_row(**kw):
    row = {
        "v": 1,
        "kind": "review",
        "key": "review:lgr-food-truck_mono-7-aaaaaa:t1-1111",
        "at": "2026-09-08T13:00:00.000Z",
        "repo": "food-truck/mono",
        "pr": 7,
        "session": "lgr-food-truck_mono-7-aaaaaa",
        "turnId": "t1-1111",
        "model": "claude-opus-5-5",
        "inputTokens": 1000,
        "outputTokens": 100,
        "costUsd": 1.25,
        "costSource": "goose",
        "recordedAt": "2026-09-08T13:05:00.000Z",
    }
    row.update(kw)
    return row


class TestLgtmGooseLedger(unittest.TestCase):
    """lgtm's goose spend ledger counts under lgtm-runs (eng-agent-platform-kz5a.2.11)."""

    def setUp(self):
        self.td = tempfile.TemporaryDirectory()
        self.ledger = os.path.join(self.td.name, "goose-usage.jsonl")
        self.goose_db = os.path.join(self.td.name, "goose.db")
        self.opencode_db = os.path.join(self.td.name, "opencode.db")
        self.tags_db = os.path.join(self.td.name, "tags.db")
        _fixture_goose_db(self.goose_db)
        conn = sqlite3.connect(self.opencode_db)
        conn.executescript(
            """
            CREATE TABLE session (id TEXT PRIMARY KEY, parent_id TEXT, directory TEXT, title TEXT);
            CREATE TABLE message (id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER, data TEXT);
            """
        )
        # An opencode lgtm review, tagged lgtm-runs the way opencode-launch --tag does.
        conn.execute("INSERT INTO session VALUES ('ses_lgtm', NULL, '/home/dev/projects/mono/.worktrees/lgtm-pr-8', 'review')")
        conn.execute(
            "INSERT INTO message VALUES ('m1', 'ses_lgtm', ?, ?)",
            (FIXTURE_NOW_MS - 3_600_000, json.dumps({"role": "assistant", "cost": 2.0, "modelID": "claude-opus-5-5", "providerID": "google-vertex-anthropic"})),
        )
        conn.commit()
        conn.close()

    def tearDown(self):
        self.td.cleanup()

    def write(self, *rows, raw_tail=""):
        with open(self.ledger, "w", encoding="utf-8") as fh:
            for r in rows:
                fh.write(json.dumps(r) + "\n")
            fh.write(raw_tail)

    def agg(self, session_tags=None, goose=False, since_ms=None, until_ms=None):
        return oc_tags.aggregate(
            self.opencode_db,
            since_ms=since_ms if since_ms is not None else FIXTURE_NOW_MS - 86400 * 1000,
            until_ms=until_ms if until_ms is not None else FIXTURE_NOW_MS + 86400 * 1000,
            bucket="day",
            session_tags={"ses_lgtm": "lgtm-runs"} if session_tags is None else session_tags,
            goose_db_path=self.goose_db if goose else None,
            lgtm_ledger_path=self.ledger,
            now_ms=FIXTURE_NOW_MS,
        )

    def test_review_and_gather_rows_join_lgtm_runs_alongside_opencode_reviews(self):
        self.write(
            _ledger_row(),
            _ledger_row(key="review:lgr-food-truck_mono-7-aaaaaa:t2-2222", turnId="t2-2222", costUsd=0.75),
            _ledger_row(kind="gather", key="gather:food_truck_mono-7-1-abc", session=None, turnId=None,
                        cacheReadTokens=10, cacheWriteTokens=5, costUsd=0.5),
        )
        agg = self.agg()
        self.assertAlmostEqual(agg.totals["lgtm-runs"], 2.0 + 1.25 + 0.75 + 0.5)
        self.assertEqual(agg.sources["lgtm-runs"], "manual")
        self.assertAlmostEqual(agg.root_totals["lgtm-goose:lgr-food-truck_mono-7-aaaaaa"], 2.0)
        self.assertAlmostEqual(agg.root_totals["lgtm-goose:gather:food-truck/mono#7"], 0.5)
        self.assertEqual(agg.root_meta["lgtm-goose:gather:food-truck/mono#7"]["title"], "food-truck/mono#7 (goose gather)")
        self.assertEqual(agg.series["lgtm-runs"], {"2026-09-08": 4.5})

    def test_dedupes_on_key_first_row_wins(self):
        # The mirror and a racing writer may append the same turn twice.
        self.write(_ledger_row(), _ledger_row(costUsd=99.0))
        self.assertAlmostEqual(self.agg(session_tags={}).totals["lgtm-runs"], 1.25)

    def test_window_uses_at_not_file_order(self):
        self.write(
            _ledger_row(key="late-backfill", at="2026-09-01T12:00:00.000Z", costUsd=7.0),
            _ledger_row(),
        )
        agg = self.agg(session_tags={})
        self.assertAlmostEqual(agg.totals["lgtm-runs"], 1.25)
        wide = self.agg(session_tags={}, since_ms=FIXTURE_NOW_MS - 30 * 86400 * 1000)
        self.assertAlmostEqual(wide.totals["lgtm-runs"], 8.25)

    def test_malformed_torn_and_unknown_rows_are_skipped(self):
        self.write(
            _ledger_row(),
            {"no": "key"},
            _ledger_row(key="bad-at", at="yesterday"),
            _ledger_row(key="naive-at", at="2026-09-08T13:00:00"),
            _ledger_row(key="other-kind", kind="assist"),
            _ledger_row(key="review-no-session", session=None),
            raw_tail='not json\n{"key": "torn',
        )
        agg = self.agg(session_tags={})
        self.assertAlmostEqual(agg.totals["lgtm-runs"], 1.25)
        # Keyed rows it could not use are reported; keyless torn lines are not.
        self.assertEqual(len(agg.warnings), 1)
        self.assertIn("4 row(s) not counted", agg.warnings[0])

    def test_an_unknown_schema_version_is_loud(self):
        self.write(_ledger_row(), _ledger_row(key="v2", v=2))
        agg = self.agg(session_tags={})
        self.assertAlmostEqual(agg.totals["lgtm-runs"], 1.25)
        self.assertIn("1 row(s) not counted", agg.warnings[0])

    def test_which_agrees_with_the_chart_for_ledger_roots(self):
        root = "lgtm-goose:lgr-food-truck_mono-7-aaaaaa"
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            oc_tags.main(["which", root, "--tags-db", self.tags_db, "--db", self.opencode_db])
        self.assertEqual(out.getvalue().strip().split("\t"), ["lgtm-runs", "manual", root, "auto"])
        with oc_tags.open_store(self.tags_db) as st:
            oc_tags.set_session_tag(st, root, "goose-pilot")
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            oc_tags.main(["which", root, "--tags-db", self.tags_db, "--db", self.opencode_db])
        self.assertEqual(out.getvalue().strip().split("\t"), ["goose-pilot", "manual", root, "session"])

    def test_missing_ledger_is_silent(self):
        agg = oc_tags.aggregate(
            self.opencode_db, since_ms=0, until_ms=FIXTURE_NOW_MS * 2, bucket="day",
            session_tags={}, lgtm_ledger_path=os.path.join(self.td.name, "absent.jsonl"), now_ms=FIXTURE_NOW_MS,
        )
        self.assertEqual(agg.warnings, [])
        self.assertNotIn("lgtm-runs", agg.totals)

    def test_tags_db_overrides_the_default_tag(self):
        self.write(_ledger_row())
        agg = self.agg(session_tags={"lgtm-goose:lgr-food-truck_mono-7-aaaaaa": "goose-pilot"})
        self.assertAlmostEqual(agg.totals["goose-pilot"], 1.25)
        self.assertEqual(agg.sources["goose-pilot"], "manual")

    def test_not_counted_toward_claude_day_or_cap(self):
        # Matches goose-serve spend today. A known undercount (goose traffic does
        # pass through cfp), to be fixed for both sources together; this pins
        # the current behaviour, not a rule.
        self.write(_ledger_row(costUsd=500.0))
        agg = self.agg(session_tags={})
        self.assertAlmostEqual(agg.claude_day.get("2026-09-08", 0.0), 2.0)
        self.assertEqual(agg.cap_hits, {})

    def test_zero_cost_with_tokens_is_repriced_or_loud(self):
        self.write(
            # Review turn: no cache split, cannot be repriced -> unpriced, not $0 silence.
            _ledger_row(costUsd=0, costSource="tokens", model="mystery-model"),
            # Gather run with a cache split and a known model -> repriced.
            _ledger_row(kind="gather", key="gather:g1", session=None, costUsd=0, costSource=None,
                        inputTokens=1000, outputTokens=500, cacheReadTokens=200, cacheWriteTokens=100),
        )
        agg = self.agg(session_tags={})
        self.assertEqual(agg.unpriced, {"mystery-model": {"messages": 1, "tokens": 1100}})
        # (700*4 + 500*20 + 200*0.2 + 100*5)/1e6
        self.assertAlmostEqual(agg.root_totals["lgtm-goose:gather:food-truck/mono#7"], 0.01334)

    def test_goose_serve_spend_is_unchanged_by_the_ledger(self):
        base = oc_tags.aggregate(
            self.opencode_db, since_ms=FIXTURE_NOW_MS - 86400 * 1000, until_ms=FIXTURE_NOW_MS + 86400 * 1000,
            bucket="day", session_tags={}, goose_db_path=self.goose_db, now_ms=FIXTURE_NOW_MS,
        )
        self.write(_ledger_row())
        both = self.agg(session_tags={}, goose=True)
        for tag, dollars in base.totals.items():
            if tag != "lgtm-runs":
                self.assertAlmostEqual(both.totals[tag], dollars)
        self.assertAlmostEqual(both.totals["lgtm-runs"], 1.25)

    def test_report_and_chart_read_the_ledger_by_default(self):
        self.write(_ledger_row(at="2026-09-08T13:00:00.000Z", costUsd=3.5))
        with mock.patch.object(oc_tags, "DEFAULT_LGTM_LEDGER", self.ledger), \
                mock.patch.dict(os.environ, {"OC_TAGS_NOW_MS": str(FIXTURE_NOW_MS)}):
            buf = io.StringIO()
            with contextlib.redirect_stdout(buf), contextlib.redirect_stderr(io.StringIO()):
                rc = oc_tags.main(["report", "--days", "1", "--db", self.opencode_db,
                                   "--tags-db", self.tags_db, "--goose-db", self.goose_db + ".absent"])
            self.assertEqual(rc, 0)
            self.assertRegex(buf.getvalue(), r"lgtm-runs\s+3\.50")
        # And an explicit --lgtm-ledger wins.
        other = os.path.join(self.td.name, "other.jsonl")
        with open(other, "w") as fh:
            fh.write(json.dumps(_ledger_row(costUsd=9.0)) + "\n")
        with mock.patch.dict(os.environ, {"OC_TAGS_NOW_MS": str(FIXTURE_NOW_MS)}):
            buf = io.StringIO()
            with contextlib.redirect_stdout(buf), contextlib.redirect_stderr(io.StringIO()):
                oc_tags.main(["report", "--days", "1", "--db", self.opencode_db, "--tags-db", self.tags_db,
                              "--goose-db", self.goose_db + ".absent", "--lgtm-ledger", other])
            self.assertRegex(buf.getvalue(), r"lgtm-runs\s+9\.00")

    def test_ledger_alone_is_enough_to_report(self):
        self.write(_ledger_row())
        agg = oc_tags.load_aggregate(
            db_path=os.path.join(self.td.name, "none.db"), tags_db=self.tags_db, days=1,
            now_ms=FIXTURE_NOW_MS, goose_db=os.path.join(self.td.name, "none-goose.db"), lgtm_ledger=self.ledger,
        )
        self.assertAlmostEqual(agg.totals["lgtm-runs"], 1.25)


def _em_row(**kw):
    row = {
        "v": 1,
        "key": "test-key-1",
        "at": "2026-09-08T13:00:00.123+00:00",
        "port": 4318,
        "spend": "agents/warrior_f",
        "attributed": True,
        "conflict": False,
        "model": "claude-sonnet-5-5",
        "status": 200,
        "outcome": "ok",
        "input": 12,
        "output": 340,
        "cache_read": 48210,
        "cache_write": 340,
        "max_context": 48562,
    }
    row.update(kw)
    return row


class TestEmSpendLedger(unittest.TestCase):
    """eternal-machinery runtime spend ledger tests (workstation-2wtm.6)."""

    def setUp(self):
        self.td = tempfile.TemporaryDirectory()
        self.em_dir = os.path.join(self.td.name, "spend")
        os.makedirs(self.em_dir, exist_ok=True)
        self.opencode_db = os.path.join(self.td.name, "opencode.db")
        self.tags_db = os.path.join(self.td.name, "tags.db")
        conn = sqlite3.connect(self.opencode_db)
        conn.executescript(
            """
            CREATE TABLE session (id TEXT PRIMARY KEY, parent_id TEXT, directory TEXT, title TEXT);
            CREATE TABLE message (id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER, data TEXT);
            """
        )
        conn.commit()
        conn.close()

    def tearDown(self):
        self.td.cleanup()

    def write_shard(self, month_str, *rows, raw_tail=""):
        path = os.path.join(self.em_dir, f"spend-{month_str}.jsonl")
        with open(path, "a", encoding="utf-8") as fh:
            for r in rows:
                if isinstance(r, str):
                    fh.write(r + "\n")
                else:
                    fh.write(json.dumps(r) + "\n")
            if raw_tail:
                fh.write(raw_tail)

    def write(self, *rows, raw_tail=""):
        for r in rows:
            if isinstance(r, dict) and "at" in r:
                m = r["at"][:7]
            else:
                m = "2026-09"
            self.write_shard(m, r)
        if raw_tail:
            self.write_shard("2026-09", raw_tail=raw_tail)

    def agg(self, session_tags=None, since_ms=None, until_ms=None, em_dir=None):
        return oc_tags.aggregate(
            self.opencode_db,
            since_ms=since_ms if since_ms is not None else FIXTURE_NOW_MS - 86400 * 1000,
            until_ms=until_ms if until_ms is not None else FIXTURE_NOW_MS + 86400 * 1000,
            bucket="day",
            session_tags={} if session_tags is None else session_tags,
            now_ms=FIXTURE_NOW_MS,
            em_ledger_path=self.em_dir if em_dir is None else em_dir,
        )

    def test_read_em_ledger_attribution_and_tags(self):
        self.write(
            _em_row(key="k1", spend="agents/warrior_f", input=100, output=100, cache_read=0, cache_write=0),
            _em_row(key="k2", spend="bench/social_rig", port=4319, input=100, output=100, cache_read=0, cache_write=0),
        )
        agg = self.agg()
        self.assertIn("em-agents:warrior_f", agg.totals)
        self.assertIn("em-bench:social_rig", agg.totals)
        self.assertEqual(agg.sources["em-agents:warrior_f"], "manual")
        self.assertEqual(agg.sources["em-bench:social_rig"], "manual")
        self.assertIn("em:agents/warrior_f", agg.root_totals)
        self.assertIn("em:bench/social_rig", agg.root_totals)

        # tags.db override
        agg_override = self.agg(session_tags={"em:agents/warrior_f": "custom-warrior"})
        self.assertIn("custom-warrior", agg_override.totals)
        self.assertNotIn("em-agents:warrior_f", agg_override.totals)
        self.assertEqual(agg_override.sources["custom-warrior"], "manual")

    def test_read_em_ledger_dedupes_on_key_first_wins(self):
        self.write(
            _em_row(key="dup-1", input=100, output=100, cache_read=0, cache_write=0),
            _em_row(key="dup-1", input=99999, output=99999, cache_read=0, cache_write=0),
        )
        agg = self.agg()
        # claude-sonnet-5-5: 2/10 -> (100*2 + 100*10)/1e6 = 1200/1e6 = 0.0012
        self.assertAlmostEqual(agg.totals["em-agents:warrior_f"], 0.0012)

    def test_read_em_ledger_schema_warning_incl_invalid_json(self):
        self.write(
            _em_row(key="valid-1", input=100, output=100, cache_read=0, cache_write=0),
            _em_row(key="bad-v", v=2),
            _em_row(key="bad-at", at="not-a-date"),
            _em_row(key="naive-at", at="2026-09-08T13:00:00"),
            _em_row(key="", spend="agents/warrior_f"),
            {"no": "key"},
            raw_tail='not json at all\n{"key": "torn\n',
        )
        agg = self.agg()
        self.assertAlmostEqual(agg.totals["em-agents:warrior_f"], 0.0012)
        # Exactly one warning with count of rejected rows (6 bad lines)
        self.assertEqual(len(agg.warnings), 1)
        self.assertIn("6 row(s) not counted", agg.warnings[0])
        self.assertIn("EM spend ledger", agg.warnings[0])

    def test_pricing_hand_computed(self):
        # claude-sonnet-5-5: input=2.0, output=10.0, cache_read=0.10, cache_write=2.5 per Mtok
        # ledger stores uncached input: input=100, output=50, cache_read=1000, cache_write=200
        # inclusive input to goose: 100 + 1000 + 200 = 1300
        # cost = (100 * 2.0 + 50 * 10.0 + 1000 * 0.10 + 200 * 2.5) / 1_000_000
        #      = (200 + 500 + 100 + 500) / 1_000_000 = 1300 / 1_000_000 = 0.0013
        self.write(_em_row(
            key="hand-calc",
            model="claude-sonnet-5-5",
            input=100,
            output=50,
            cache_read=1000,
            cache_write=200,
        ))
        agg = self.agg()
        self.assertAlmostEqual(agg.totals["em-agents:warrior_f"], 0.0013)

    def test_unpriced_unknown_model(self):
        self.write(_em_row(
            key="unknown-mod",
            model="unknown-em-model-xyz",
            input=500,
            output=500,
            cache_read=0,
            cache_write=0,
        ))
        agg = self.agg()
        self.assertEqual(agg.totals.get("em-agents:warrior_f", 0.0), 0.0)
        self.assertIn("unknown-em-model-xyz", agg.unpriced)
        self.assertEqual(agg.unpriced["unknown-em-model-xyz"]["messages"], 1)
        self.assertEqual(agg.unpriced["unknown-em-model-xyz"]["tokens"], 1000)

    def test_zero_token_rows_not_unpriced(self):
        self.write(
            _em_row(key="k-http", status=429, outcome="http_error", input=0, output=0, cache_read=0, cache_write=0),
            _em_row(key="k-proxy", status=502, outcome="proxy_error", input=0, output=0, cache_read=0, cache_write=0),
            # Price by tokens, never by status/outcome: status 200 with error outcome carries billed tokens
            _em_row(key="k-err-tokens", status=200, outcome="error", input=100, output=100, cache_read=0, cache_write=0),
        )
        agg = self.agg()
        self.assertEqual(agg.unpriced, {})
        # k-err-tokens is priced: (100*2 + 100*10)/1e6 = 0.0012
        self.assertAlmostEqual(agg.totals["em-agents:warrior_f"], 0.0012)

    def test_proxy_error_footer_count(self):
        self.write(
            _em_row(key="pe-1", outcome="proxy_error", input=0, output=0, cache_read=0, cache_write=0),
            _em_row(key="pe-2", outcome="proxy_error", input=0, output=0, cache_read=0, cache_write=0),
            _em_row(key="ok-1", outcome="ok", input=100, output=100, cache_read=0, cache_write=0),
        )
        agg = self.agg()
        self.assertEqual(agg.em_proxy_errors, 2)

    def test_shard_selection_by_window(self):
        # Shards in 2026-08, 2026-09, 2026-10
        self.write_shard("2026-08", _em_row(key="k-aug", at="2026-08-15T12:00:00.000+00:00", input=100, output=100, cache_read=0, cache_write=0))
        self.write_shard("2026-09", _em_row(key="k-sep", at="2026-09-08T12:00:00.000+00:00", input=200, output=200, cache_read=0, cache_write=0))
        self.write_shard("2026-10", _em_row(key="k-oct", at="2026-10-15T12:00:00.000+00:00", input=300, output=300, cache_read=0, cache_write=0))

        # Window covering only September 2026
        dt_sep_since = int(datetime.datetime(2026, 9, 1, tzinfo=datetime.timezone.utc).timestamp() * 1000)
        dt_sep_until = int(datetime.datetime(2026, 9, 30, tzinfo=datetime.timezone.utc).timestamp() * 1000)

        agg = self.agg(since_ms=dt_sep_since, until_ms=dt_sep_until)
        # Only September row counted: (200*2 + 200*10)/1e6 = 0.0024
        self.assertAlmostEqual(agg.totals["em-agents:warrior_f"], 0.0024)

    def test_em_ledger_freshness(self):
        now_ms = FIXTURE_NOW_MS
        ts_4318 = now_ms - 2 * 3600 * 1000  # 2h ago
        ts_4319 = now_ms - 5 * 86400 * 1000  # 5d ago
        dt_4318 = datetime.datetime.fromtimestamp(ts_4318 / 1000, datetime.timezone.utc).isoformat()
        dt_4319 = datetime.datetime.fromtimestamp(ts_4319 / 1000, datetime.timezone.utc).isoformat()
        self.write(
            _em_row(key="f-4318", port=4318, at=dt_4318, spend="agents/warrior_f"),
            _em_row(key="f-4319", port=4319, at=dt_4319, spend="bench/social"),
        )
        agg = self.agg()
        self.assertEqual(agg.em_freshness, "EM ledger: last row 2h ago (:4318), 5d ago (:4319)")

        # When ledger dir does not exist -> no freshness
        agg_no_em = self.agg(em_dir=os.path.join(self.td.name, "absent_dir"))
        self.assertIsNone(agg_no_em.em_freshness)

    def test_em_ledger_freshness_bounds_shard_walk(self):
        # 3 shards: 2026-09 (newest), 2026-08, 2026-07 (3 months back)
        now_ms = FIXTURE_NOW_MS
        ts_4318 = now_ms - 2 * 3600 * 1000
        ts_4319 = now_ms - 30 * 86400 * 1000
        ts_4320 = now_ms - 60 * 86400 * 1000
        dt_4318 = datetime.datetime.fromtimestamp(ts_4318 / 1000, datetime.timezone.utc).isoformat()
        dt_4319 = datetime.datetime.fromtimestamp(ts_4319 / 1000, datetime.timezone.utc).isoformat()
        dt_4320 = datetime.datetime.fromtimestamp(ts_4320 / 1000, datetime.timezone.utc).isoformat()

        self.write_shard("2026-09", _em_row(key="k-sep", port=4318, at=dt_4318))
        self.write_shard("2026-08", _em_row(key="k-aug", port=4319, at=dt_4319))
        self.write_shard("2026-07", _em_row(key="k-jul", port=4320, at=dt_4320))

        real_open = open
        opened_files = []

        def spy_open(file, *args, **kwargs):
            opened_files.append(str(file))
            return real_open(file, *args, **kwargs)

        with mock.patch("builtins.open", side_effect=spy_open):
            port_fresh = oc_tags.em_ledger_port_freshness(self.em_dir)

        # At most 2 shards opened
        self.assertIn(4318, port_fresh)
        self.assertIn(4319, port_fresh)
        self.assertNotIn(4320, port_fresh)
        jul_shard = os.path.join(self.em_dir, "spend-2026-07.jsonl")
        self.assertNotIn(jul_shard, opened_files)

    def test_which_em_session(self):
        root_agent = "em:agents/warrior_f"
        root_bench = "em:bench/eval_1"
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            oc_tags.main(["which", root_agent, "--tags-db", self.tags_db, "--db", self.opencode_db])
        self.assertEqual(out.getvalue().strip().split("\t"), ["em-agents:warrior_f", "manual", root_agent, "auto"])

        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            oc_tags.main(["which", root_bench, "--tags-db", self.tags_db, "--db", self.opencode_db])
        self.assertEqual(out.getvalue().strip().split("\t"), ["em-bench:eval_1", "manual", root_bench, "auto"])

        # With tags.db tag
        with oc_tags.open_store(self.tags_db) as st:
            oc_tags.set_session_tag(st, root_agent, "custom-tag")
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            oc_tags.main(["which", root_agent, "--tags-db", self.tags_db, "--db", self.opencode_db])
        self.assertEqual(out.getvalue().strip().split("\t"), ["custom-tag", "manual", root_agent, "session"])

    def test_load_aggregate_early_return_counts_em_ledger(self):
        self.write(_em_row(key="k-load", input=100, output=100, cache_read=0, cache_write=0))
        agg = oc_tags.load_aggregate(
            db_path=os.path.join(self.td.name, "none.db"),
            tags_db=self.tags_db,
            days=1,
            now_ms=FIXTURE_NOW_MS,
            goose_db=os.path.join(self.td.name, "none-goose.db"),
            lgtm_ledger=os.path.join(self.td.name, "none-lgtm.jsonl"),
            em_ledger_dir=self.em_dir,
        )
        self.assertIn("em-agents:warrior_f", agg.totals)

    def test_not_counted_toward_claude_day_or_cap(self):
        self.write(_em_row(key="k-cap", input=1000000, output=1000000, cache_read=0, cache_write=0))
        agg = self.agg()
        self.assertEqual(agg.claude_day, {})
        self.assertEqual(agg.cap_hits, {})

    def test_rates_added(self):
        haiku_rate = oc_tags.goose_rate_for("claude-haiku-5-5")
        self.assertIsNotNone(haiku_rate)
        self.assertEqual(haiku_rate["input"], 0.10)
        self.assertEqual(haiku_rate["output"], 0.50)
        self.assertEqual(haiku_rate["cache_read"], 0.01)
        self.assertEqual(haiku_rate["cache_write"], 0.125)

        for mod, inp, out, cread, cwrite in [
            ("gpt-6-astra", 10.0, 50.0, 1.0, 12.5),
            ("gpt-6.1-sol", 2.0, 10.0, 0.1, 2.5),
            ("gpt-6-luna", 0.10, 0.50, 0.01, 0.125),
            ("gpt-5.6-sol", 4.0, 20.0, 0.40, 5.0),
            ("gpt-5.6-terra", 2.0, 12.0, 0.20, 2.5),
            ("gpt-5.6-luna", 0.20, 1.20, 0.02, 0.25),
        ]:
            r = oc_tags.goose_rate_for(mod)
            self.assertIsNotNone(r, f"Missing rate for {mod}")
            self.assertEqual(r["input"], inp, f"Mismatch input for {mod}")
            self.assertEqual(r["output"], out, f"Mismatch output for {mod}")
            self.assertEqual(r["cache_read"], cread, f"Mismatch cache_read for {mod}")
            self.assertEqual(r["cache_write"], cwrite, f"Mismatch cache_write for {mod}")



class TestProviderFilter(unittest.TestCase):
    """--provider: restrict rows to the Max pool (workstation-ynoq.3)."""

    SINCE = FIXTURE_NOW_MS - 86400 * 1000
    UNTIL = FIXTURE_NOW_MS + 86400 * 1000

    def setUp(self):
        self.td = tempfile.TemporaryDirectory()
        self.db = os.path.join(self.td.name, "opencode.db")
        self.goose_db = os.path.join(self.td.name, "goose.db")
        self.tags_db = os.path.join(self.td.name, "tags.db")
        _fixture_db(self.db)
        conn = sqlite3.connect(self.db)
        # A first-party Max row (devbox's providerID) in root_b.
        conn.execute(
            "INSERT INTO message VALUES ('mx1', 'root_b', ?, ?)",
            (FIXTURE_NOW_MS, json.dumps({"role": "assistant", "cost": 7.0, "modelID": "claude-opus-5-5",
                                         "providerID": "anthropic",
                                         "tokens": {"input": 1, "output": 1, "cache": {"read": 0, "write": 0}}})),
        )
        conn.commit()
        conn.close()
        _fixture_goose_db(self.goose_db)
        g = sqlite3.connect(self.goose_db)
        g.execute(
            "INSERT INTO sessions (id, name, session_type, working_dir, provider_name) "
            "VALUES ('max_1', 'Max Work', 'user', '/home/dev/projects/maxwork', 'anthropic')"
        )
        g.execute(
            "INSERT INTO usage_ledger (session_id, created_timestamp, model, input_tokens, output_tokens, cost) "
            "VALUES ('max_1', ?, 'claude-opus-5-5', 10, 10, 3.0)",
            (FIXTURE_NOW_MS // 1000,),
        )
        g.commit()
        g.close()

    def tearDown(self):
        self.td.cleanup()

    def _agg(self, providers, **kw):
        return oc_tags.aggregate(
            self.db, since_ms=self.SINCE, until_ms=self.UNTIL, bucket="day",
            session_tags={}, now_ms=FIXTURE_NOW_MS, providers=providers, **kw,
        )

    def test_opencode_rows_filtered_by_provider_id(self):
        agg = self._agg(frozenset({"anthropic"}))
        self.assertEqual(agg.totals, {"auto:mono/w3-pr2": 7.0})

    def test_opencode_multiple_providers(self):
        agg = self._agg(frozenset({"anthropic", "openai"}))
        self.assertEqual(agg.totals, {"auto:astra": 250.0, "auto:mono/w3-pr2": 7.0})

    def test_opencode_unfiltered_unchanged(self):
        agg = self._agg(None)
        self.assertIn("auto:astra", agg.totals)
        self.assertIn("auto:mono", agg.totals)
        self.assertAlmostEqual(agg.totals["auto:mono/w3-pr2"], 9.0)

    def test_goose_rows_filtered_by_provider_name(self):
        agg = self._agg(frozenset({"anthropic"}), goose_db_path=self.goose_db)
        self.assertEqual(agg.totals["auto:goose/max-work"], 3.0)
        self.assertNotIn("auto:goose/alpha-run", agg.totals)
        self.assertNotIn("auto:goose/beta-task", agg.totals)
        # ... and the opencode half is filtered in the same call
        self.assertEqual(agg.totals["auto:mono/w3-pr2"], 7.0)
        self.assertNotIn("auto:astra", agg.totals)

    def test_goose_other_provider_excludes_max_session(self):
        agg = self._agg(frozenset({"gcp_vertex_ai"}), goose_db_path=self.goose_db)
        self.assertNotIn("auto:goose/max-work", agg.totals)
        self.assertIn("auto:goose/beta-task", agg.totals)

    def test_ledgers_excluded_when_provider_given(self):
        lgtm = os.path.join(self.td.name, "goose-usage.jsonl")
        with open(lgtm, "w", encoding="utf-8") as fh:
            fh.write(json.dumps(_ledger_row(at="2026-09-08T13:00:00.000Z")) + "\n")
        em_dir = os.path.join(self.td.name, "em")
        os.makedirs(em_dir)
        with open(os.path.join(em_dir, "spend-2026-09.jsonl"), "w", encoding="utf-8") as fh:
            fh.write(json.dumps(_em_row(at="2026-09-08T13:00:00.123+00:00")) + "\n")

        unfiltered = self._agg(None, lgtm_ledger_path=lgtm, em_ledger_path=em_dir)
        self.assertIn("lgtm-runs", unfiltered.totals)
        self.assertIn("em-agents:warrior_f", unfiltered.totals)

        filtered = self._agg(frozenset({"anthropic"}), lgtm_ledger_path=lgtm, em_ledger_path=em_dir)
        self.assertNotIn("lgtm-runs", filtered.totals)
        self.assertNotIn("em-agents:warrior_f", filtered.totals)
        self.assertFalse(filtered.em_ledger_dir_exists)

    def test_provider_filter_leaves_cfp_reference_inputs_unfiltered(self):
        # claude_day / cap_hits compare against cfp's all-provider totals, so a
        # filter that drops the Claude rows must not shrink them.
        conn = sqlite3.connect(self.db)
        conn.execute(
            "INSERT INTO message VALUES ('mcap', 'root_a', ?, ?)",
            (FIXTURE_NOW_MS + 3600 * 1000, json.dumps({
                "role": "assistant", "cost": 300.0, "modelID": "claude-opus-5-5",
                "providerID": "google-vertex-anthropic",
                "tokens": {"input": 1, "output": 1, "cache": {"read": 0, "write": 0}}})),
        )
        conn.commit()
        conn.close()
        full = self._agg(None)
        filt = self._agg(frozenset({"openai"}))
        self.assertEqual(filt.claude_day, full.claude_day)
        self.assertEqual(filt.cap_hits, full.cap_hits)
        self.assertTrue(filt.cap_hits)
        self.assertEqual(filt.totals, {"auto:astra": 250.0})

    def test_parse_providers(self):
        self.assertIsNone(oc_tags.parse_providers(None))
        self.assertEqual(oc_tags.parse_providers("anthropic"), frozenset({"anthropic"}))
        self.assertEqual(
            oc_tags.parse_providers(" anthropic, google-vertex-anthropic ,"),
            frozenset({"anthropic", "google-vertex-anthropic"}),
        )
        with self.assertRaises(ValueError):
            oc_tags.parse_providers(" , ")

    def test_report_cli_provider(self):
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            rc = oc_tags.main(["report", "--days", "7", "--provider", "anthropic",
                               "--db", self.db, "--goose-db", self.goose_db, "--tags-db", self.tags_db])
        self.assertEqual(rc, 0)
        out = buf.getvalue()
        self.assertIn("Provider filter: anthropic", out)
        self.assertIn("auto:mono/w3-pr2", out)
        self.assertIn("auto:goose/max-work", out)
        self.assertNotIn("auto:astra", out)

    def test_top_cli_provider(self):
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            rc = oc_tags.main(["top", "--days", "7", "--provider", "openai",
                               "--db", self.db, "--goose-db", self.goose_db, "--tags-db", self.tags_db])
        self.assertEqual(rc, 0)
        out = buf.getvalue()
        self.assertIn("astra subagent", out)
        self.assertNotIn("w3 pr2", out)

    def test_report_cli_empty_provider_is_an_error(self):
        err = io.StringIO()
        with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(err):
            rc = oc_tags.main(["report", "--provider", ",", "--db", self.db, "--tags-db", self.tags_db])
        self.assertEqual(rc, 2)
        self.assertIn("--provider", err.getvalue())

class TestCfpBackend(unittest.TestCase):
    """--backend max|vertex: build the report from cfp events (workstation-ynoq.3)."""

    T = FIXTURE_NOW_MS  # 2026-09-08 09:30 ET

    def setUp(self):
        self.td = tempfile.TemporaryDirectory()
        self.db = os.path.join(self.td.name, "opencode.db")
        self.goose_db = os.path.join(self.td.name, "goose.db")
        self.tags_db = os.path.join(self.td.name, "tags.db")
        self.events = os.path.join(self.td.name, "events.jsonl")
        _fixture_db(self.db)
        conn = sqlite3.connect(self.db)
        conn.execute("INSERT INTO session VALUES ('ses_root', NULL, '/home/dev/projects/mono', 'root', 0, 0, 0)")
        conn.execute("INSERT INTO session VALUES ('ses_kid', 'ses_root', '/home/dev/projects/mono', 'kid', 0, 0, 0)")
        conn.commit()
        conn.close()
        _fixture_goose_db(self.goose_db)
        g = sqlite3.connect(self.goose_db)
        g.execute(
            "INSERT INTO sessions (id, name, session_type, working_dir, provider_name) "
            "VALUES ('20260908_3', 'Goose Max', 'user', '/home/dev/projects/gx', 'anthropic')"
        )
        # goose-serve's own record of activity on that session, at T
        g.execute(
            "INSERT INTO usage_ledger (session_id, created_timestamp, model, input_tokens, output_tokens, cost) "
            "VALUES ('20260908_3', ?, 'claude-opus-5-5', 1, 1, 0.01)", (self.T // 1000,)
        )
        g.commit()
        g.close()
        self.lgtm = os.path.join(self.td.name, "goose-usage.jsonl")

    def tearDown(self):
        self.td.cleanup()

    @staticmethod
    def usage(rid, cost, backend="max", ts=None, **kw):
        ev = {"type": "usage", "ts": ts if ts is not None else TestCfpBackend.T, "requestId": rid,
              "backend": backend, "usage": {"input": 1, "output": 1, "cacheRead": 0, "cacheWrite": 0},
              "cost": cost, "status": 200}
        ev.update(kw)
        return ev

    @staticmethod
    def route(rid, sid, model="claude-opus-5-5"):
        return {"type": "route", "ts": TestCfpBackend.T, "requestId": rid, "sessionId": sid,
                "desired": "max", "chosen": "max", "model": model}

    def write(self, *events, raw=()):
        with open(self.events, "w", encoding="utf-8") as fh:
            for e in events:
                fh.write(json.dumps(e) + "\n")
            for r in raw:
                fh.write(r + "\n")

    def load(self, backend="max", session_tags=None, **kw):
        if session_tags:
            with oc_tags.open_store(self.tags_db) as st:
                for k, v in session_tags.items():
                    oc_tags.set_session_tag(st, k, v)
        return oc_tags.load_cfp_aggregate(
            backend, events_path=self.events, db_path=self.db, tags_db=self.tags_db, days=7,
            goose_db=self.goose_db, lgtm_ledger=self.lgtm, now_ms=self.T, **kw,
        )

    def write_lgtm(self, *rows):
        with open(self.lgtm, "w", encoding="utf-8") as fh:
            for r in rows:
                fh.write(json.dumps(r) + "\n")

    def test_default_events_path_is_under_cfp_dir(self):
        self.assertEqual(
            oc_tags.cfp_events_path(), os.path.join(oc_tags.CFP_DIR, "events.jsonl")
        )
        self.assertEqual(oc_tags.cfp_events_path("/x"), "/x/events.jsonl")

    def test_join_opencode_goose_unrouted_and_malformed(self):
        self.write(
            self.route("r1", "ses_kid"), self.usage("r1", 1.25),          # subagent -> root, auto tag
            self.route("r2", "ses_root"), self.usage("r2", 0.75),
            self.route("r3", "20260908_3"), self.usage("r3", 2.0),         # goose
            self.usage("r4", 0.5),                                         # no route
            self.route("r5", "ses_root"), self.usage("r5", 100.0, backend="vertex"),  # other backend
            self.route("r6", "ses_root"),                                  # route without usage
            raw=["{not json", "", '["array"]', '{"type":"usage","ts":"bad"}'],
        )
        agg = self.load("max")
        self.assertEqual(
            agg.totals,
            {"auto:goose/goose-max": 2.0, "auto:mono": 2.0, "cfp:unrouted": 0.5},
        )
        self.assertEqual(agg.root_totals["ses_root"], 2.0)
        self.assertEqual(agg.root_totals["goose:20260908_3"], 2.0)
        self.assertEqual(agg.series["auto:mono"], {"2026-09-08": 2.0})
        self.assertEqual(agg.sources["auto:mono"], "auto")
        self.assertEqual(agg.sources["cfp:unrouted"], "manual")

    def test_vertex_backend_selects_other_events(self):
        self.write(
            self.route("r1", "ses_root"), self.usage("r1", 1.0, backend="max"),
            self.route("r2", "ses_root"), self.usage("r2", 4.0, backend="vertex"),
        )
        self.assertEqual(self.load("vertex").totals, {"auto:mono": 4.0})

    def test_explicit_tags_apply_to_opencode_root_and_goose_root(self):
        self.write(
            self.route("r1", "ses_kid"), self.usage("r1", 1.0),
            self.route("r2", "20260908_3"), self.usage("r2", 2.0),
        )
        agg = self.load("max", session_tags={"ses_root": "billing", "goose:20260908_3": "gx-prog"})
        self.assertEqual(agg.totals, {"gx-prog": 2.0, "billing": 1.0})
        self.assertEqual(agg.sources["billing"], "manual")

    def test_opencode_db_rows_are_not_double_counted(self):
        # The fixture db holds $250 of openai and Claude rows; cfp mode must ignore them.
        self.write(self.route("r1", "ses_root"), self.usage("r1", 1.0))
        self.assertEqual(self.load("max").totals, {"auto:mono": 1.0})

    def test_window_and_day_bucket_use_et(self):
        late = int(datetime.datetime(2026, 9, 9, 3, 30, tzinfo=datetime.timezone.utc).timestamp() * 1000)  # 23:30 ET on the 8th
        old = self.T - 30 * 86400 * 1000
        self.write(
            self.route("r1", "ses_root"), self.usage("r1", 1.0, ts=late),
            self.route("r2", "ses_root"), self.usage("r2", 9.0, ts=old),
        )
        agg = self.load("max")
        self.assertEqual(agg.series["auto:mono"], {"2026-09-08": 1.0})

    def test_goose_shaped_id_not_in_goose_serve_is_goose_unknown(self):
        self.write(self.route("r1", "20260908_9"), self.usage("r1", 1.0))
        agg = self.load("max")
        self.assertEqual(agg.totals, {"cfp:goose-unknown": 1.0})
        self.assertNotIn("auto:goose/session", agg.totals)

    def test_goose_id_collision_attributed_to_lgtm(self):
        # lgtm's private goose root reuses 20260908_3; goose-serve has no
        # activity on that id near this request, and an lgtm row sits 10 min away.
        t = self.T + 3_600_000
        at = datetime.datetime.fromtimestamp((t - 600_000) / 1000, datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.000Z")
        self.write_lgtm(_ledger_row(at=at))
        self.write(self.route("r1", "20260908_3"), self.usage("r1", 2.5, ts=t))
        agg = self.load("max")
        self.assertEqual(agg.totals, {"lgtm-runs": 2.5})
        self.assertEqual(agg.root_totals, {"lgtm-goose:lgr-food-truck_mono-7-aaaaaa": 2.5})

    def test_goose_serve_match_wins_when_its_ledger_has_a_row_near(self):
        # same lgtm row exists, but goose-serve itself logged this request
        at = datetime.datetime.fromtimestamp(self.T / 1000, datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.000Z")
        self.write_lgtm(_ledger_row(at=at))
        self.write(self.route("r1", "20260908_3"), self.usage("r1", 2.0))
        self.assertEqual(self.load("max").totals, {"auto:goose/goose-max": 2.0})

    def test_lgtm_row_beyond_a_day_does_not_capture(self):
        t = self.T + 3_600_000
        at = datetime.datetime.fromtimestamp((t - 2 * 86_400_000) / 1000, datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.000Z")
        self.write_lgtm(_ledger_row(at=at))
        self.write(self.route("r1", "20260908_9"), self.usage("r1", 1.0, ts=t))
        self.assertEqual(self.load("max").totals, {"cfp:goose-unknown": 1.0})

    def test_usage_tokens_priced_at_opus_list_for_acct_usd(self):
        self.write(
            self.route("r1", "ses_root"),
            self.usage("r1", 0.01, usage={"input": 1_000_000, "output": 1_000_000,
                                          "cacheRead": 1_000_000, "cacheWrite": 1_000_000}),
        )
        agg = self.load("max")
        self.assertEqual(agg.totals, {"auto:mono": 0.01})
        self.assertAlmostEqual(agg.acct_usd["auto:mono"], 29.2)

    def test_tokens_without_cost_are_unpriced_by_route_model(self):
        self.write(
            self.route("r1", "ses_root", model="claude-new-model"),
            self.usage("r1", 0, usage={"input": 100, "output": 50, "cacheRead": 10, "cacheWrite": 0}),
            self.route("r2", "ses_root", model="claude-new-model"),
            {k: v for k, v in self.usage("r2", 0, usage={"input": 5, "output": 5, "cacheRead": 0, "cacheWrite": 0}).items() if k != "cost"},
            self.route("r3", "ses_root"),
            self.usage("r3", 0, usage={"input": 0, "output": 0, "cacheRead": 0, "cacheWrite": 0}),  # no tokens: not unpriced
        )
        agg = self.load("max")
        self.assertEqual(agg.unpriced, {"claude-new-model": {"messages": 2, "tokens": 170}})

    def test_events_retention_shorter_than_window(self):
        first = self.T - 2 * 86400 * 1000
        self.write(self.route("r1", "ses_root"), {**self.usage("r1", 1.0, ts=first)})
        agg = self.load("max")
        self.assertEqual(agg.data_start_ms, first)
        self.assertTrue(any("start" in w and "window" in w for w in agg.warnings))

    def test_events_covering_window_do_not_warn(self):
        first = oc_tags.calculate_window(7, now_ms=self.T).since_ms
        self.write(self.route("r1", "ses_root"), self.usage("r1", 1.0, ts=first))
        agg = self.load("max")
        self.assertFalse(any("window" in w for w in agg.warnings))

    def test_report_rate_line_uses_events_start(self):
        first = self.T - 86400 * 1000  # events begin exactly 1 day before "now"
        self.write(self.route("r1", "ses_root"),
                   self.usage("r1", 1.0, ts=first, usage={"input": 380_000_000, "output": 0, "cacheRead": 0, "cacheWrite": 0}))
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            rc = oc_tags.main(["report", "--days", "7", "--backend", "max", "--cfp-events", self.events,
                               "--lgtm-ledger", self.lgtm,
                               "--account-weeks", "1520", "--db", self.db, "--goose-db", self.goose_db,
                               "--tags-db", self.tags_db])
        self.assertEqual(rc, 0)
        # 380M x $4/M = $1520 = 1 account-week over 1 day => 7.00/week
        self.assertIn("1.00 account-weeks over 1.0 days = 7.00 account-weeks/week", out.getvalue())
        self.assertIn("window", err.getvalue())

    def test_missing_events_file_warns(self):
        agg = self.load("max")
        self.assertEqual(agg.totals, {})
        self.assertTrue(any("events" in w for w in agg.warnings))

    def test_usage_before_route_still_joins(self):
        self.write(self.usage("r1", 1.5), self.route("r1", "ses_root"))
        self.assertEqual(self.load("max").totals, {"auto:mono": 1.5})

    def test_report_cli_backend(self):
        self.write(self.route("r1", "ses_root"), self.usage("r1", 3.0), self.usage("r9", 1.0))
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf), contextlib.redirect_stderr(io.StringIO()):
            rc = oc_tags.main(["report", "--days", "7", "--backend", "max", "--cfp-events", self.events,
                               "--db", self.db, "--goose-db", self.goose_db, "--tags-db", self.tags_db])
        self.assertEqual(rc, 0)
        out = buf.getvalue()
        self.assertIn("backend=max", out)
        self.assertIn("auto:mono", out)
        self.assertIn("cfp:unrouted", out)
        self.assertNotIn("auto:astra", out)

    def test_report_cli_rejects_backend_with_provider(self):
        err = io.StringIO()
        with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(err):
            rc = oc_tags.main(["report", "--backend", "max", "--provider", "anthropic",
                               "--db", self.db, "--tags-db", self.tags_db])
        self.assertEqual(rc, 2)
        self.assertIn("--backend", err.getvalue())

    def test_backend_choices(self):
        with contextlib.redirect_stderr(io.StringIO()):
            rc = oc_tags.main(["report", "--backend", "bogus"])
        self.assertEqual(rc, 2)


class TestCfpSessionResolver(unittest.TestCase):
    """CfpSessionResolver: opencode/goose/lgtm session resolution extracted from load_cfp_aggregate (workstation-4si2.1)."""

    T = FIXTURE_NOW_MS  # 2026-09-08 09:30 ET

    def setUp(self):
        self.td = tempfile.TemporaryDirectory()
        self.db = os.path.join(self.td.name, "opencode.db")
        self.goose_db = os.path.join(self.td.name, "goose.db")
        self.tags_db = os.path.join(self.td.name, "tags.db")
        self.lgtm = os.path.join(self.td.name, "goose-usage.jsonl")

        _fixture_db(self.db)
        conn = sqlite3.connect(self.db)
        conn.execute("INSERT INTO session VALUES ('ses_root', NULL, '/home/dev/projects/mono', 'root', 0, 0, 0)")
        conn.execute("INSERT INTO session VALUES ('ses_kid', 'ses_root', '/home/dev/projects/mono', 'kid', 0, 0, 0)")
        conn.commit()
        conn.close()

        _fixture_goose_db(self.goose_db)
        g = sqlite3.connect(self.goose_db)
        g.execute(
            "INSERT INTO sessions (id, name, session_type, working_dir, provider_name) "
            "VALUES ('20260908_3', 'Goose Max', 'user', '/home/dev/projects/gx', 'anthropic')"
        )
        g.execute(
            "INSERT INTO sessions (id, parent_session_id, name, session_type, working_dir, provider_name) "
            "VALUES ('20260908_4', '20260908_3', 'Goose Child', 'user', '/home/dev/projects/gx', 'anthropic')"
        )
        # goose-serve's own record of activity on that session, at T
        g.execute(
            "INSERT INTO usage_ledger (session_id, created_timestamp, model, input_tokens, output_tokens, cost) "
            "VALUES ('20260908_3', ?, 'claude-opus-5-5', 1, 1, 0.01)", (self.T // 1000,)
        )
        g.commit()
        g.close()

    def tearDown(self):
        self.td.cleanup()

    def write_lgtm(self, *rows):
        with open(self.lgtm, "w", encoding="utf-8") as fh:
            for r in rows:
                fh.write(json.dumps(r) + "\n")

    def _resolver(self, session_tags=None, session_ids=None, warnings=None, **kw):
        sids = session_ids if session_ids is not None else {
            "ses_root", "ses_kid", "20260908_3", "20260908_4", "20260908_9", "20260908_99"
        }
        return oc_tags.CfpSessionResolver(
            db_path=self.db,
            goose_db=self.goose_db,
            session_tags=session_tags or {},
            lgtm_ledger=self.lgtm,
            since_ms=self.T - 86_400_000,
            until_ms=self.T + 86_400_000,
            session_ids=sids,
            warnings=warnings if warnings is not None else [],
            **kw,
        )

    def test_in_goose_serve(self):
        res = self._resolver()
        self.assertTrue(res.in_goose_serve("20260908_3"))
        self.assertTrue(res.in_goose_serve("20260908_4"))
        self.assertFalse(res.in_goose_serve("20260908_99"))
        self.assertFalse(res.in_goose_serve("ses_root"))
        self.assertFalse(res.in_goose_serve(None))

    def test_in_opencode(self):
        res = self._resolver()
        self.assertTrue(res.in_opencode("ses_root"))
        self.assertTrue(res.in_opencode("ses_kid"))
        self.assertFalse(res.in_opencode("ses_unknown"))
        self.assertFalse(res.in_opencode("20260908_3"))
        self.assertFalse(res.in_opencode(None))

    def test_goose_claim_requires_goose_shaped_id(self):
        at = datetime.datetime.fromtimestamp(self.T / 1000, datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.000Z")
        self.write_lgtm(_ledger_row(at=at))
        res = self._resolver()
        # Even though an lgtm row sits right at self.T, non-goose-shaped sids are never claimed
        self.assertIsNone(res.goose_claim("ses_root", self.T))
        self.assertIsNone(res.goose_claim("not_a_goose_id", self.T))
        self.assertIsNone(res.goose_claim(None, self.T))

    def test_goose_claim_active_in_goose_serve_suppresses_lgtm(self):
        at = datetime.datetime.fromtimestamp(self.T / 1000, datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.000Z")
        self.write_lgtm(_ledger_row(at=at))
        res = self._resolver()
        # Active in goose-serve at self.T, so lgtm claim is suppressed
        self.assertIsNone(res.goose_claim("20260908_3", self.T))

    def test_goose_claim_inactive_in_goose_serve_claimed_by_lgtm(self):
        t = self.T + 3_600_000
        at = datetime.datetime.fromtimestamp((t - 600_000) / 1000, datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.000Z")
        self.write_lgtm(_ledger_row(at=at))
        res = self._resolver()
        claim = res.goose_claim("20260908_3", t)
        self.assertIsNotNone(claim)
        root, tag, source, title = claim
        self.assertEqual(root, "lgtm-goose:lgr-food-truck_mono-7-aaaaaa")
        self.assertEqual(tag, "lgtm-runs")
        self.assertEqual(source, "manual")
        self.assertEqual(title, "food-truck/mono#7 (goose review)")

    def test_goose_claim_sid_not_in_goose_serve_claimed_by_lgtm(self):
        at = datetime.datetime.fromtimestamp(self.T / 1000, datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.000Z")
        self.write_lgtm(_ledger_row(at=at))
        res = self._resolver()
        claim = res.goose_claim("20260908_9", self.T)
        self.assertIsNotNone(claim)
        root, tag, source, title = claim
        self.assertEqual(root, "lgtm-goose:lgr-food-truck_mono-7-aaaaaa")
        self.assertEqual(tag, "lgtm-runs")
        self.assertEqual(source, "manual")

    def test_goose_claim_no_lgtm_row_within_window(self):
        res = self._resolver()
        self.assertIsNone(res.goose_claim("20260908_9", self.T))

    def test_goose_claim_boundaries(self):
        # 1. goose-serve active suppression boundary:
        # 20260908_3 has usage_ledger row at self.T
        # An lgtm row exists at self.T + 2 * oc_tags.GOOSE_LEDGER_JOIN_MS
        lgtm_t = self.T + 2 * oc_tags.GOOSE_LEDGER_JOIN_MS
        at = datetime.datetime.fromtimestamp(lgtm_t / 1000, datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.000Z")
        self.write_lgtm(_ledger_row(at=at))
        res = self._resolver()

        # At exactly GOOSE_LEDGER_JOIN_MS from usage_ledger (self.T):
        # active suppression triggers -> no claim
        t_in = self.T + oc_tags.GOOSE_LEDGER_JOIN_MS
        self.assertIsNone(res.goose_claim("20260908_3", t_in))

        # At GOOSE_LEDGER_JOIN_MS + 1 ms from usage_ledger (self.T):
        # active suppression no longer triggers; lgtm row at lgtm_t is within LGTM_JOIN_MS -> claimed!
        t_out = self.T + oc_tags.GOOSE_LEDGER_JOIN_MS + 1
        claim = res.goose_claim("20260908_3", t_out)
        self.assertIsNotNone(claim)

        # 2. LGTM_JOIN_MS boundary for sid not in goose-serve:
        # lgtm row is at lgtm_t
        # At exactly LGTM_JOIN_MS from lgtm_t: claimed
        self.assertIsNotNone(res.goose_claim("20260908_9", lgtm_t + oc_tags.LGTM_JOIN_MS))
        # At LGTM_JOIN_MS + 1 ms from lgtm_t: out of window -> None
        self.assertIsNone(res.goose_claim("20260908_9", lgtm_t + oc_tags.LGTM_JOIN_MS + 1))

    def test_resolve_opencode_child_to_root_and_tag(self):
        res = self._resolver()
        # Child inherits parent root 'ses_root', directory and title
        resolved = res.resolve("ses_kid", self.T)
        self.assertEqual(resolved, ("ses_root", "auto:mono", "auto", "root", "/home/dev/projects/mono"))

        # With session tag override on root
        res_tagged = self._resolver(session_tags={"ses_root": "billing"})
        self.assertEqual(res_tagged.resolve("ses_kid", self.T), ("ses_root", "billing", "manual", "root", "/home/dev/projects/mono"))

    def test_resolve_goose_serve_auto_and_tags_override(self):
        res = self._resolver()
        # goose-serve root session with goose_auto_key fallback
        resolved = res.resolve("20260908_3", self.T)
        self.assertEqual(resolved, ("goose:20260908_3", "auto:goose/goose-max", "auto", "Goose Max", "/home/dev/projects/gx"))

        # goose child session resolves to root goose session
        resolved_child = res.resolve("20260908_4", self.T)
        self.assertEqual(resolved_child, ("goose:20260908_3", "auto:goose/goose-max", "auto", "Goose Max", "/home/dev/projects/gx"))

        # with tags override
        res_tagged = self._resolver(session_tags={"goose:20260908_3": "gx-prog"})
        self.assertEqual(res_tagged.resolve("20260908_3", self.T), ("goose:20260908_3", "gx-prog", "manual", "Goose Max", "/home/dev/projects/gx"))

    def test_resolve_lgtm_claim(self):
        t = self.T + 3_600_000
        at = datetime.datetime.fromtimestamp((t - 600_000) / 1000, datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.000Z")
        self.write_lgtm(_ledger_row(at=at))
        res = self._resolver()
        resolved = res.resolve("20260908_3", t)
        self.assertEqual(
            resolved,
            ("lgtm-goose:lgr-food-truck_mono-7-aaaaaa", "lgtm-runs", "manual", "food-truck/mono#7 (goose review)", None)
        )

    def test_resolve_unknown_goose(self):
        res = self._resolver()
        resolved = res.resolve("20260908_99", self.T)
        self.assertEqual(
            resolved,
            (oc_tags.CFP_GOOSE_UNKNOWN_TAG, oc_tags.CFP_GOOSE_UNKNOWN_TAG, "manual",
             "goose-shaped cfp session id in no known ledger", None)
        )

    def test_resolve_unrouted_and_none(self):
        res = self._resolver()
        self.assertEqual(
            res.resolve(None, self.T),
            (oc_tags.CFP_UNROUTED_TAG, oc_tags.CFP_UNROUTED_TAG, "manual", "cfp usage with no route/session", None)
        )
        self.assertEqual(
            res.resolve("not_a_session_id", self.T),
            (oc_tags.CFP_UNROUTED_TAG, oc_tags.CFP_UNROUTED_TAG, "manual", "cfp usage with no route/session", None)
        )

    def test_corrupt_goose_db_warning(self):
        warns = []
        bad_goose = os.path.join(self.td.name, "corrupt_goose.db")
        with open(bad_goose, "w", encoding="utf-8") as fh:
            fh.write("not a sqlite database")
        res = oc_tags.CfpSessionResolver(
            session_ids={"ses_root", "20260908_3"},
            db_path=self.db,
            goose_db=bad_goose,
            session_tags={"ses_root": "tagged"},
            lgtm_ledger=self.lgtm,
            since_ms=self.T - 1000,
            until_ms=self.T + 1000,
            warnings=warns,
        )
        self.assertEqual(res.resolve("ses_root", self.T)[1], "tagged")
        # Unreadable goose DB produced a warning
        self.assertTrue(any("goose sessions not read" in w for w in warns))

    def test_session_ids_required_keyword(self):
        with self.assertRaises(TypeError):
            oc_tags.CfpSessionResolver()
        with self.assertRaises(TypeError):
            oc_tags.CfpSessionResolver({"ses_root"})


class TestAccountWeeks(unittest.TestCase):
    """--account-weeks: dollars -> Claude Max account-weeks (workstation-ynoq.3)."""

    def setUp(self):
        self.td = tempfile.TemporaryDirectory()
        self.db = os.path.join(self.td.name, "opencode.db")
        self.tags_db = os.path.join(self.td.name, "tags.db")
        _fixture_db(self.db)
        conn = sqlite3.connect(self.db)
        conn.execute(
            "INSERT INTO message VALUES ('mx1', 'root_b', ?, ?)",
            # $ column says 100; the TOKENS price to $760 at opus-5-5 list
            # (190M uncached input x $4/M), which is what acct-wk must use.
            (FIXTURE_NOW_MS, json.dumps({"role": "assistant", "cost": 100.0, "modelID": "claude-sonnet-5-5",
                                         "providerID": "anthropic",
                                         "tokens": {"input": 190_000_000, "output": 0, "cache": {"read": 0, "write": 0}}})),
        )
        conn.commit()
        conn.close()

    def tearDown(self):
        self.td.cleanup()

    def report(self, *extra):
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            rc = oc_tags.main(["report", "--days", "7", "--provider", "anthropic",
                               "--db", self.db, "--tags-db", self.tags_db, *extra])
        return rc, out.getvalue(), err.getvalue()

    def test_constant(self):
        self.assertEqual(oc_tags.ACCOUNT_WEEK_USD, 1520.0)

    def test_default_divisor(self):
        rc, out, err = self.report("--account-weeks")
        self.assertEqual(rc, 0)
        self.assertIn("acct-wk", out)
        row = next(l for l in out.splitlines() if l.startswith("auto:mono/w3-pr2"))
        self.assertIn("100.00", row)   # $ column unchanged
        self.assertIn("0.50", row.split())  # tokens at opus-5-5 list: 760 / 1520
        self.assertIn("1 account-week = $1520", out)
        self.assertIn(
            "acct-wk = tokens priced at opus-5-5 list / $1520; includes any usage-billed "
            "seat traffic (cloudbox), which draws no Max quota", out)
        self.assertEqual(err, "")

    def test_explicit_divisor(self):
        rc, out, _err = self.report("--account-weeks", "380")
        row = next(l for l in out.splitlines() if l.startswith("auto:mono/w3-pr2"))
        self.assertIn("2.00", row.split())  # 760 / 380
        self.assertIn("1 account-week = $380", out)
        self.assertIn("/ $380;", out)

    def test_rate_line_per_week(self):
        # window start = today_start - 7d; now = 09:30 ET on the last day => 7.39 days
        rc, out, _err = self.report("--account-weeks", "760")
        elapsed_days = (FIXTURE_NOW_MS - oc_tags.calculate_window(7, now_ms=FIXTURE_NOW_MS).since_ms) / 86400000
        expected = 1.0 / (elapsed_days / 7)
        self.assertIn(f"{expected:.2f} account-weeks/week", out)

    def test_column_absent_without_flag(self):
        rc, out, _err = self.report()
        self.assertNotIn("acct-wk", out)

    def test_opus_list_cost_rates(self):
        # $4 input, $5 cache write, $0.20 cache read, $20 output, per Mtok
        self.assertAlmostEqual(oc_tags.opus_list_cost(1_000_000, 1_000_000, 1_000_000, 1_000_000), 29.2)

    def test_aggregate_acct_usd_opencode_and_goose_tokens(self):
        td = Path(self.td.name)
        gdb = str(td / "goose.db")
        _fixture_goose_db(gdb)
        g = sqlite3.connect(gdb)
        g.execute("INSERT INTO sessions (id, name, session_type, working_dir, provider_name) "
                  "VALUES ('gm', 'Gm', 'user', '/x/gm', 'anthropic')")
        # goose input INCLUDES cache: uncached = 3M - 1M - 1M = 1M
        g.execute("INSERT INTO usage_ledger (session_id, created_timestamp, model, input_tokens, output_tokens, "
                  "cache_read_tokens, cache_write_tokens, cost) VALUES ('gm', ?, 'claude-sonnet-5-5', "
                  "3000000, 1000000, 1000000, 1000000, 0.01)", (FIXTURE_NOW_MS // 1000,))
        g.commit()
        g.close()
        agg = oc_tags.aggregate(
            self.db, since_ms=FIXTURE_NOW_MS - 86400000, until_ms=FIXTURE_NOW_MS + 86400000, bucket="day",
            session_tags={}, now_ms=FIXTURE_NOW_MS, goose_db_path=gdb, providers=frozenset({"anthropic"}),
        )
        self.assertAlmostEqual(agg.acct_usd["auto:mono/w3-pr2"], 760.0)
        self.assertAlmostEqual(agg.acct_usd["auto:goose/gm"], 4.0 + 20.0 + 0.2 + 5.0)
        self.assertAlmostEqual(agg.totals["auto:goose/gm"], 0.01)

    def test_fold_keeps_acct_usd(self):
        agg = oc_tags.Aggregate()
        agg.buckets = ["2026-09-08"]
        agg.totals = {"em-agents:a": 1.0, "em-agents:b": 2.0, "x": 3.0}
        agg.series = {"em-agents:a": {"2026-09-08": 1.0}, "em-agents:b": {"2026-09-08": 2.0}, "x": {"2026-09-08": 3.0}}
        agg.acct_usd = {"em-agents:a": 10.0, "em-agents:b": 20.0, "x": 5.0}
        folded = oc_tags.fold_aggregate(agg, ["em-agents"])
        self.assertEqual(folded.acct_usd, {"em-agents": 30.0, "x": 5.0})

    def test_warns_without_provider_or_backend(self):
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            rc = oc_tags.main(["report", "--days", "7", "--account-weeks",
                               "--db", self.db, "--tags-db", self.tags_db])
        self.assertEqual(rc, 0)
        self.assertIn("--account-weeks", err.getvalue())
        self.assertIn("--provider", err.getvalue())

    def test_nonpositive_divisor_rejected(self):
        rc, _out, err = self.report("--account-weeks", "0")
        self.assertEqual(rc, 2)
        self.assertIn("--account-weeks", err)

    def test_flag_before_other_option_takes_default(self):
        args = oc_tags.parse_args(["report", "--account-weeks", "--days", "3"])
        self.assertEqual(args.account_weeks, oc_tags.ACCOUNT_WEEK_USD)
        self.assertEqual(args.days, 3)
        self.assertIsNone(oc_tags.parse_args(["report"]).account_weeks)


class TestExportHourly(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.db = os.path.join(self.tmp.name, "opencode.db")
        self.tags_db = os.path.join(self.tmp.name, "tags.db")
        self.goose_db = os.path.join(self.tmp.name, "goose.db")
        self.lgtm_ledger = os.path.join(self.tmp.name, "lgtm.jsonl")
        self.em_dir = os.path.join(self.tmp.name, "em-spend")
        os.makedirs(self.em_dir, exist_ok=True)

    def tearDown(self):
        self.tmp.cleanup()

    def test_standard_mode_reconciles_with_load_aggregate(self):
        # 2026-11-30 10:00Z .. 12:00Z
        t0 = int(datetime.datetime(2026, 11, 30, 10, 0, tzinfo=datetime.timezone.utc).timestamp() * 1000)
        t1 = t0 + 3600 * 1000
        t2 = t1 + 3600 * 1000

        # opencode.db: one Claude Max session + one codex session
        conn = sqlite3.connect(self.db)
        conn.execute("CREATE TABLE session (id TEXT PRIMARY KEY, parent_id TEXT, directory TEXT, title TEXT)")
        conn.execute("CREATE TABLE message (id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER, data TEXT)")
        conn.execute("INSERT INTO session VALUES ('ses_a', NULL, '/home/dev/projects/workstation', 'sA')")
        conn.execute("INSERT INTO session VALUES ('ses_b', NULL, '/home/dev/projects/eternal-machinery', 'sB')")
        conn.execute(
            "INSERT INTO message VALUES ('m1', 'ses_a', ?, ?)",
            (t0 + 60000, json.dumps({
                "role": "assistant", "cost": 1.25, "modelID": "claude-opus-5-5",
                "providerID": "anthropic",
                "tokens": {"input": 1000, "output": 500, "cache": {"read": 2000, "write": 300}},
            })),
        )
        conn.execute(
            "INSERT INTO message VALUES ('m2', 'ses_b', ?, ?)",
            (t0 + 120000, json.dumps({
                "role": "assistant", "cost": 0.40, "modelID": "gpt-6-astra",
                "providerID": "openai",
                "tokens": {"input": 400, "output": 200, "cache": {"read": 0, "write": 0}},
            })),
        )
        conn.commit()
        conn.close()

        # goose sessions.db
        gconn = sqlite3.connect(self.goose_db)
        gconn.execute(
            "CREATE TABLE sessions (id TEXT PRIMARY KEY, parent_session_id TEXT, working_dir TEXT, "
            "name TEXT, session_type TEXT, recipe_json TEXT, provider_name TEXT)"
        )
        gconn.execute(
            "CREATE TABLE usage_ledger (id INTEGER PRIMARY KEY, session_id TEXT, created_timestamp INTEGER, "
            "model TEXT, input_tokens INTEGER, output_tokens INTEGER, total_tokens INTEGER, "
            "cache_read_tokens INTEGER, cache_write_tokens INTEGER, cost REAL, cost_source TEXT)"
        )
        gconn.execute(
            "INSERT INTO sessions VALUES ('20261130_1', NULL, '/home/dev/projects/em', 'g1', 'user', NULL, 'anthropic')"
        )
        gconn.execute(
            "INSERT INTO usage_ledger VALUES (1, '20261130_1', ?, 'claude-opus-5-5', 10000, 1000, 11000, 8000, 1000, NULL, NULL)",
            ((t1 + 60000) // 1000,),
        )
        gconn.commit()
        gconn.close()

        # Tag ses_a and goose:20261130_1
        with oc_tags.open_store(self.tags_db) as tconn:
            oc_tags.set_session_tag(tconn, "ses_a", "workstation")
            oc_tags.set_session_tag(tconn, "goose:20261130_1", "eternal-machinery")

        # lgtm ledger
        with open(self.lgtm_ledger, "w", encoding="utf-8") as fh:
            fh.write(json.dumps(_ledger_row(
                key="lgtm-1",
                at="2026-11-30T10:30:00Z",
                costUsd=0.75,
                model="claude-sonnet-5-5",
            )) + "\n")

        # EM spend ledger: one Max agent (:4318) and one codex bench (:2455)
        with open(os.path.join(self.em_dir, "spend-2026-11.jsonl"), "w", encoding="utf-8") as fh:
            fh.write(json.dumps(_em_row(
                key="em-1",
                at="2026-11-30T10:15:00Z",
                spend="agents/warrior_f",
                port=4318,
                model="claude-sonnet-5-5",
                input=100_000, output=10_000, cache_read=0, cache_write=0,
            )) + "\n")
            fh.write(json.dumps(_em_row(
                key="em-2",
                at="2026-11-30T11:15:00Z",
                spend="bench/social_rig",
                port=2455,
                model="gpt-6-astra",
                input=50_000, output=5_000, cache_read=0, cache_write=0,
            )) + "\n")

        rows, first_hour = oc_tags.export_hourly(
            host="devbox",
            since_ms=t0,
            until_ms=t2,
            db_path=self.db,
            tags_db=self.tags_db,
            goose_db=self.goose_db,
            lgtm_ledger=self.lgtm_ledger,
            em_ledger_dir=self.em_dir,
        )
        # max(source_firsts): opencode/lgtm/EM start at 10:00Z, goose starts at 11:00Z
        self.assertEqual(first_hour, "2026-11-30T11:00Z")

        # Compare tag totals with aggregate() over the exact same window
        with oc_tags.open_store(self.tags_db, readonly=True) as tconn:
            session_tags = oc_tags.session_tags(tconn)
        agg = oc_tags.aggregate(
            self.db, t0, t2, "hour", session_tags,
            now_ms=t2,
            goose_db_path=self.goose_db,
            lgtm_ledger_path=self.lgtm_ledger,
            em_ledger_path=self.em_dir,
        )
        by_tag = {}
        by_key = {}
        for r in rows:
            by_tag[r["tag"]] = by_tag.get(r["tag"], 0.0) + r["cost_usd"]
            by_key[(r["tag"], r["backend"], r["model"])] = r

        self.assertEqual(set(by_tag.keys()), set(agg.totals.keys()))
        for tag, expected_usd in agg.totals.items():
            self.assertAlmostEqual(by_tag[tag], expected_usd, places=5, msg=f"mismatch for tag {tag}")

        # Backend classification checks
        self.assertIn(("workstation", "max", "claude-opus-5-5"), by_key)
        self.assertIn(("auto:eternal-machinery", "codex", "gpt-6-astra"), by_key)
        self.assertIn(("eternal-machinery", "max", "claude-opus-5-5"), by_key)
        self.assertIn(("lgtm-runs", "max", "claude-sonnet-5-5"), by_key)
        self.assertIn(("em-agents:warrior_f", "max", "claude-sonnet-5-5"), by_key)
        self.assertIn(("em-bench:social_rig", "codex", "gpt-6-astra"), by_key)

    def test_cfp_mode_mac_includes_cfp_backends_codex_and_vertex_gemini_excess(self):
        t0 = int(datetime.datetime(2026, 11, 30, 10, 0, tzinfo=datetime.timezone.utc).timestamp() * 1000)
        t1 = t0 + 3600 * 1000
        cfp_path = os.path.join(self.tmp.name, "events.jsonl")

        # opencode.db with a tagged session
        conn = sqlite3.connect(self.db)
        conn.execute("CREATE TABLE session (id TEXT PRIMARY KEY, parent_id TEXT, directory TEXT, title TEXT)")
        conn.execute("CREATE TABLE message (id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER, data TEXT)")
        conn.execute("INSERT INTO session VALUES ('ses_mac', NULL, '/Users/dev/Code/workstation', 'mac')")
        conn.execute(
            "INSERT INTO message VALUES ('m_codex', 'ses_mac', ?, ?)",
            (t0 + 10000, json.dumps({
                "role": "assistant", "cost": 0.50, "modelID": "gpt-6-astra",
                "providerID": "openai",
                "tokens": {"input": 100, "output": 50, "cache": {"read": 0, "write": 0}},
            })),
        )
        conn.commit()
        conn.close()

        # goose.db with a tagged session having agy + vertex-gemini fallback
        gconn = sqlite3.connect(self.goose_db)
        gconn.execute(
            "CREATE TABLE sessions (id TEXT PRIMARY KEY, parent_session_id TEXT, working_dir TEXT, "
            "name TEXT, session_type TEXT, recipe_json TEXT, provider_name TEXT)"
        )
        gconn.execute(
            "CREATE TABLE usage_ledger (id INTEGER PRIMARY KEY, session_id TEXT, created_timestamp INTEGER, "
            "model TEXT, input_tokens INTEGER, output_tokens INTEGER, total_tokens INTEGER, "
            "cache_read_tokens INTEGER, cache_write_tokens INTEGER, cost REAL, cost_source TEXT)"
        )
        gconn.execute(
            "INSERT INTO sessions VALUES ('20261130_2', NULL, '/Users/dev/Code/workstation', 'gm', 'user', NULL, 'gcp_vertex_ai')"
        )
        gconn.execute(
            "INSERT INTO usage_ledger VALUES (1, '20261130_2', ?, 'gemini-4-neon', 1000, 500, 1500, 0, 0, 1.50, 'provider')",
            ((t0 + 20000) // 1000,),
        )
        gconn.commit()
        gconn.close()

        with oc_tags.open_store(self.tags_db) as tconn:
            oc_tags.set_session_tag(tconn, "ses_mac", "workstation")
            oc_tags.set_session_tag(tconn, "goose:20261130_2", "workstation")

        with open(cfp_path, "w", encoding="utf-8") as fh:
            for ev in [
                {"type": "route", "ts": t0 + 1000, "requestId": "r1", "sessionId": "ses_mac", "model": "claude-opus-5-5"},
                {"type": "usage", "ts": t0 + 2000, "requestId": "r1", "backend": "vertex", "cost": 2.0,
                 "usage": {"input": 100, "output": 50, "cacheRead": 0, "cacheWrite": 0}},
                {"type": "route", "ts": t0 + 3000, "requestId": "r2", "sessionId": "20261130_2", "model": "gemini-4-neon"},
                {"type": "usage", "ts": t0 + 4000, "requestId": "r2", "backend": "agy", "cost": 1.0,
                 "usage": {"input": 500, "output": 200, "cacheRead": 0, "cacheWrite": 0}},
            ]:
                fh.write(json.dumps(ev) + "\n")

        rows, first_hour = oc_tags.export_hourly(
            host="mac",
            since_ms=t0,
            until_ms=t1,
            db_path=self.db,
            tags_db=self.tags_db,
            goose_db=self.goose_db,
            lgtm_ledger=self.lgtm_ledger,
            em_ledger_dir=self.em_dir,
            cfp_events=cfp_path,
        )
        self.assertEqual(first_hour, "2026-11-30T10:00Z")
        by_backend = {r["backend"]: r for r in rows}
        self.assertAlmostEqual(by_backend["vertex"]["cost_usd"], 2.0)
        self.assertAlmostEqual(by_backend["agy"]["cost_usd"], 1.0)
        self.assertAlmostEqual(by_backend["vertex-gemini"]["cost_usd"], 0.5)
        self.assertAlmostEqual(by_backend["codex"]["cost_usd"], 0.5)
        for r in rows:
            self.assertEqual(r["tag"], "workstation")
            self.assertEqual(r["host"], "mac")

    def test_cli_export_hourly_writes_jsonl_and_meta(self):
        meta_path = os.path.join(self.tmp.name, "meta.json")
        with open(os.path.join(self.em_dir, "spend-2026-11.jsonl"), "w", encoding="utf-8") as fh:
            fh.write(json.dumps(_em_row(
                key="cli-1",
                at="2026-11-30T10:15:00Z",
                spend="agents/healer_m",
                port=4318,
                model="claude-sonnet-5-5",
                input=100_000, output=10_000, cache_read=0, cache_write=0,
            )) + "\n")

        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            rc = oc_tags.main([
                "export-hourly",
                "--host", "devbox",
                "--since", "2026-11-30T10:00:00Z",
                "--until", "2026-11-30T11:00:00Z",
                "--db", self.db,
                "--tags-db", self.tags_db,
                "--goose-db", self.goose_db,
                "--lgtm-ledger", self.lgtm_ledger,
                "--em-ledger-dir", self.em_dir,
                "--meta-out", meta_path,
            ])
        self.assertEqual(rc, 0, err.getvalue())
        lines = [json.loads(l) for l in out.getvalue().splitlines() if l.strip()]
        self.assertEqual(len(lines), 1)
        self.assertEqual(lines[0]["tag"], "em-agents:healer_m")
        self.assertEqual(lines[0]["backend"], "max")
        with open(meta_path, "r", encoding="utf-8") as mf:
            meta = json.load(mf)
        self.assertEqual(meta["first_hour_utc"], "2026-11-30T10:00Z")

    def test_cli_export_hourly_rejects_bad_timestamp(self):
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            rc = oc_tags.main([
                "export-hourly", "--host", "devbox", "--since", "not-a-date", "--until", "2026-11-30T11:00:00Z",
            ])
        self.assertEqual(rc, 2)


if __name__ == "__main__":
    unittest.main()

