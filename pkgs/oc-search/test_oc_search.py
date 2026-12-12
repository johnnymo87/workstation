#!/usr/bin/env python3
"""Tests for oc-search. Run: python3 pkgs/oc-search/test_oc_search.py

Wired into CI as the `oc-search` flake check (see flake.nix), which invokes
this file directly.
"""

from __future__ import annotations

import contextlib
import io
import json
import os
import sqlite3
import sys
import tempfile
import time
import unittest
from pathlib import Path
from typing import Any
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent))

import oc_search  # noqa: E402

# Guard against reading any real DB during test runs
oc_search.DEFAULT_DB = os.path.join(
    tempfile.gettempdir(), "nonexistent-test-goose-sessions.db"
)
oc_search.DEFAULT_GOOSE_DB = oc_search.DEFAULT_DB

BASE_MS = 1_780_000_000_000


def make_goose_db(path: str) -> sqlite3.Connection:
    conn = sqlite3.connect(path)
    conn.executescript(
        """
        CREATE TABLE sessions (
          id TEXT PRIMARY KEY,
          name TEXT,
          session_type TEXT,
          working_dir TEXT
        );
        CREATE TABLE messages (
          id INTEGER PRIMARY KEY,
          message_id TEXT,
          session_id TEXT,
          role TEXT,
          content_json TEXT NOT NULL,
          created_timestamp INTEGER NOT NULL,
          timestamp TEXT,
          tokens INTEGER,
          metadata_json TEXT
        );
        """
    )
    return conn


class GooseFixture:
    def __init__(self):
        self.dir = tempfile.TemporaryDirectory()
        self.db = os.path.join(self.dir.name, "sessions.db")
        self.conn = make_goose_db(self.db)
        self.msg_id = 0

    def add_session(
        self,
        sid: str,
        *,
        name: str = "a goose session",
        session_type: str | None = "user",
        working_dir: str = "/tmp/goose",
        directory: str | None = None,
    ):
        wd = directory if directory is not None else working_dir
        self.conn.execute(
            "INSERT INTO sessions (id, name, session_type, working_dir) VALUES (?, ?, ?, ?)",
            (sid, name, session_type, wd),
        )

    def add_message(
        self,
        sid: str,
        items: Any,
        *,
        created_timestamp: int = 1_780_000_000,
        role: str = "assistant",
        metadata_json: Any = None,
    ):
        self.msg_id += 1
        content_json = json.dumps(items) if not isinstance(items, str) else items
        meta_json = (
            json.dumps(metadata_json)
            if metadata_json is not None and not isinstance(metadata_json, str)
            else metadata_json
        )
        self.conn.execute(
            "INSERT INTO messages (id, message_id, session_id, role, content_json, created_timestamp, metadata_json)"
            " VALUES (?, ?, ?, ?, ?, ?, ?)",
            (self.msg_id, f"msg_{self.msg_id}", sid, role, content_json, created_timestamp, meta_json),
        )

    def commit(self):
        self.conn.commit()

    def close(self):
        self.conn.close()
        self.dir.cleanup()

    def search(self, *args: str) -> tuple[int, str, str]:
        out = io.StringIO()
        err = io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            rc = oc_search.run(["--db", self.db, *args])
        return rc, out.getvalue(), err.getvalue()

    def sessions(self, *args: str) -> list[dict[str, Any]]:
        rc, out, err = self.search("--json", *args)
        if rc != 0:
            raise RuntimeError(f"search failed ({rc}): {err}")
        return json.loads(out)


class ParseArgsTest(unittest.TestCase):
    def test_missing_query_is_an_error(self):
        with self.assertRaises(SystemExit):
            oc_search.parse_args([])

    def test_two_queries_are_an_error(self):
        with self.assertRaises(SystemExit):
            oc_search.parse_args(["a", "b"])

    def test_double_dash_protects_a_dash_leading_query(self):
        args = oc_search.parse_args(["--", "-foo"])
        self.assertEqual(args.query, "-foo")

    def test_defaults_to_tool_parts(self):
        args = oc_search.parse_args(["needle"])
        self.assertEqual(oc_search.resolve_types(args), ["tool"])

    def test_all_beats_types(self):
        args = oc_search.parse_args(["--types", "text", "--all", "needle"])
        self.assertIsNone(oc_search.resolve_types(args))

    def test_types_space_separated(self):
        args = oc_search.parse_args(["--types", "tool,text", "needle"])
        self.assertEqual(oc_search.resolve_types(args), ["tool", "text"])

    def test_types_equals_form(self):
        args = oc_search.parse_args(["--types=tool,text", "needle"])
        self.assertEqual(oc_search.resolve_types(args), ["tool", "text"])

    def test_goose_db_implies_goose(self):
        args = oc_search.parse_args(["--goose-db", "/tmp/sessions.db", "needle"])
        self.assertTrue(args.goose)
        self.assertEqual(args.goose_db, "/tmp/sessions.db")


class DeadlineTest(unittest.TestCase):
    def test_zero_timeout_means_no_deadline(self):
        d = oc_search.Deadline(0)
        self.assertFalse(d.expired())
        self.assertIsNone(d.deadline)

    def test_expired_deadline_reports_instead_of_dying_silently(self):
        d = oc_search.Deadline(0.001)
        time.sleep(0.005)
        self.assertTrue(d.expired())
        with self.assertRaises(oc_search.TimedOut):
            d.check()


class MissingDatabaseTest(unittest.TestCase):
    def test_reports_and_exits_one(self):
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            rc = oc_search.run(["q", "--db", "/nonexistent/sessions.db"])
        self.assertEqual(rc, 1)
        self.assertIn("database not found", err.getvalue())

    def test_missing_goose_db_exits_one(self):
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            rc = oc_search.run(["q", "--goose-db", "/nonexistent/sessions.db"])
        self.assertEqual(rc, 1)
        self.assertIn("database not found", err.getvalue())


class IndexInfoAndDeprecatedFlagsTest(unittest.TestCase):
    def test_index_info_returns_json(self):
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            rc = oc_search.run(["--index-info"])
        self.assertEqual(rc, 0)
        data = json.loads(out.getvalue())
        self.assertFalse(data["exists"])
        self.assertIn("deprecated", data["reason"])

    def test_index_flag_exits_zero(self):
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            rc = oc_search.run(["--index"])
        self.assertEqual(rc, 0)
        self.assertIn("deprecated", out.getvalue())

    def test_index_if_exists_exits_zero(self):
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            rc = oc_search.run(["--index", "--if-exists"])
        self.assertEqual(rc, 0)
        self.assertIn("nothing to refresh", out.getvalue())


class GooseSearchTest(unittest.TestCase):
    def test_basic_search_finds_matching_session(self):
        gf = GooseFixture()
        try:
            gf.add_session("ses_1", name="Test Session", directory="/home/dev/test")
            gf.add_message("ses_1", [{"type": "toolResponse", "text": "find_this_term"}])
            gf.commit()

            rows = gf.sessions("find_this_term")
            self.assertEqual(len(rows), 1)
            self.assertEqual(rows[0]["id"], "goose:ses_1")
            self.assertEqual(rows[0]["title"], "Test Session")
            self.assertEqual(rows[0]["directory"], "/home/dev/test")
            self.assertEqual(rows[0]["matches"], 1)
        finally:
            gf.close()

    def test_search_defaults_to_goose_without_goose_flag(self):
        gf = GooseFixture()
        try:
            gf.add_session("ses_g", name="Goose Default")
            gf.add_message("ses_g", [{"type": "toolResponse", "text": "target_needle"}])
            gf.commit()

            # Calling without --goose searches goose directly
            rows = gf.sessions("target_needle")
            self.assertEqual(len(rows), 1)
            self.assertEqual(rows[0]["id"], "goose:ses_g")
        finally:
            gf.close()

    def test_types_mapping_tool(self):
        gf = GooseFixture()
        try:
            gf.add_session("s_tool")
            gf.add_message(
                "s_tool",
                [
                    {"type": "toolRequest", "text": "target_tool_req"},
                    {"type": "toolResponse", "text": "target_tool_resp"},
                ],
            )
            gf.commit()

            rows = gf.sessions("--types", "tool", "target_tool")
            self.assertEqual([r["id"] for r in rows], ["goose:s_tool"])
            self.assertEqual(rows[0]["matches"], 2)
        finally:
            gf.close()

    def test_types_mapping_text(self):
        gf = GooseFixture()
        try:
            gf.add_session("s_text")
            gf.add_message("s_text", [{"type": "text", "text": "target_text"}])
            gf.commit()

            rows = gf.sessions("--types", "text", "target_text")
            self.assertEqual([r["id"] for r in rows], ["goose:s_text"])
            self.assertEqual(rows[0]["matches"], 1)
        finally:
            gf.close()

    def test_types_mapping_reasoning(self):
        gf = GooseFixture()
        try:
            gf.add_session("s_reasoning")
            gf.add_message(
                "s_reasoning",
                [
                    {"type": "thinking", "text": "target_thinking"},
                    {"type": "redactedThinking", "text": "target_redacted"},
                ],
            )
            gf.commit()

            rows = gf.sessions("--types", "reasoning", "target_")
            self.assertEqual([r["id"] for r in rows], ["goose:s_reasoning"])
            self.assertEqual(rows[0]["matches"], 2)
        finally:
            gf.close()

    def test_types_mapping_compound(self):
        gf = GooseFixture()
        try:
            gf.add_session("s1")
            gf.add_message(
                "s1",
                [
                    {"type": "toolRequest", "text": "target_compound"},
                    {"type": "toolResponse", "text": "target_compound"},
                    {"type": "text", "text": "target_compound"},
                    {"type": "thinking", "text": "target_compound"},
                ],
            )
            gf.commit()

            rows = gf.sessions("--types", "tool,text", "target_compound")
            self.assertEqual(len(rows), 1)
            self.assertEqual(rows[0]["id"], "goose:s1")
            self.assertEqual(rows[0]["matches"], 3)
        finally:
            gf.close()

    def test_types_unmapped_yields_no_hits(self):
        gf = GooseFixture()
        try:
            gf.add_session("s1")
            gf.add_message("s1", [{"type": "toolResponse", "text": "target_needle"}])
            gf.commit()

            rows = gf.sessions("--types", "patch", "target_needle")
            self.assertEqual(rows, [])
        finally:
            gf.close()

    def test_all_matches_all_types(self):
        gf = GooseFixture()
        try:
            gf.add_session("s_all")
            gf.add_message(
                "s_all",
                [
                    {"type": "toolResponse", "text": "target_all"},
                    {"type": "text", "text": "target_all"},
                    {"type": "thinking", "text": "target_all"},
                    {"type": "customType", "text": "target_all"},
                ],
            )
            gf.commit()

            rows = gf.sessions("--all", "target_all")
            self.assertEqual(len(rows), 1)
            self.assertEqual(rows[0]["matches"], 4)
        finally:
            gf.close()

    def test_match_counted_per_item_not_per_message(self):
        gf = GooseFixture()
        try:
            gf.add_session("s_multi")
            gf.add_message(
                "s_multi",
                [
                    {"type": "toolResponse", "text": "item_needle_1"},
                    {"type": "toolResponse", "text": "item_needle_2"},
                ],
            )
            gf.commit()

            rows = gf.sessions("item_needle")
            self.assertEqual(len(rows), 1)
            self.assertEqual(rows[0]["id"], "goose:s_multi")
            self.assertEqual(rows[0]["matches"], 2)
        finally:
            gf.close()

    def test_hidden_sessions_excluded(self):
        gf = GooseFixture()
        try:
            gf.add_session("s_vis", session_type="user")
            gf.add_message("s_vis", [{"type": "toolResponse", "text": "find_me"}])

            gf.add_session("s_hid", session_type="hidden")
            gf.add_message("s_hid", [{"type": "toolResponse", "text": "find_me"}])
            gf.commit()

            rows = gf.sessions("find_me")
            self.assertEqual([r["id"] for r in rows], ["goose:s_vis"])
        finally:
            gf.close()

    def test_null_session_type_is_included(self):
        gf = GooseFixture()
        try:
            gf.add_session("s_null", session_type=None)
            gf.add_message("s_null", [{"type": "toolResponse", "text": "find_null_type"}])
            gf.commit()

            rows = gf.sessions("find_null_type")
            self.assertEqual([r["id"] for r in rows], ["goose:s_null"])
            self.assertEqual(rows[0]["matches"], 1)
        finally:
            gf.close()

    def test_turn_context_messages_excluded(self):
        gf = GooseFixture()
        try:
            gf.add_session("s_turn")
            gf.add_message(
                "s_turn",
                [{"type": "toolResponse", "text": "target_turn_ctx"}],
                metadata_json={"turnContext": 1},
            )

            gf.add_session("s_regular")
            gf.add_message(
                "s_regular",
                [{"type": "toolResponse", "text": "target_turn_ctx"}],
                metadata_json={"turnContext": 0},
            )
            gf.commit()

            rows = gf.sessions("target_turn_ctx")
            matched_ids = {r["id"] for r in rows}
            self.assertNotIn("goose:s_turn", matched_ids)
            self.assertIn("goose:s_regular", matched_ids)
        finally:
            gf.close()

    def test_turn_context_null_or_invalid_json_included(self):
        gf = GooseFixture()
        try:
            gf.add_session("s_null")
            gf.add_message(
                "s_null",
                [{"type": "toolResponse", "text": "target_meta"}],
                metadata_json=None,
            )

            gf.add_session("s_invalid")
            gf.add_message(
                "s_invalid",
                [{"type": "toolResponse", "text": "target_meta"}],
                metadata_json="not valid json",
            )
            gf.commit()

            rows = gf.sessions("target_meta")
            matched_ids = {r["id"] for r in rows}
            self.assertIn("goose:s_null", matched_ids)
            self.assertIn("goose:s_invalid", matched_ids)
        finally:
            gf.close()

    def test_malformed_content_json_skipped(self):
        gf = GooseFixture()
        try:
            gf.add_session("s_good")
            gf.add_message("s_good", [{"type": "toolResponse", "text": "valid_json_needle"}])
            gf.add_session("s_bad")
            gf.add_message("s_bad", "NOT VALID JSON with valid_json_needle")
            gf.commit()

            rows = gf.sessions("valid_json_needle")
            self.assertEqual([r["id"] for r in rows], ["goose:s_good"])
            self.assertEqual(rows[0]["matches"], 1)
        finally:
            gf.close()

    def test_corrupt_database_warns(self):
        gf = GooseFixture()
        try:
            corrupt_path = os.path.join(gf.dir.name, "corrupt.db")
            with open(corrupt_path, "w") as fp:
                fp.write("this is not a sqlite database")
            out = io.StringIO()
            err = io.StringIO()
            with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
                rc = oc_search.run(["--db", corrupt_path, "needle"])
            self.assertEqual(rc, 0)
            self.assertIn("database error", err.getvalue())
        finally:
            gf.close()

    def test_deadline_trips_exits_two(self):
        gf = GooseFixture()
        try:
            gf.add_session("ses_g")
            for _ in range(200):
                gf.add_message("ses_g", [{"type": "toolResponse", "text": "needle_dl"}])
            gf.commit()

            orig_open_source = oc_search.open_source

            def fake_open_source(path, deadline=None):
                conn = orig_open_source(path, deadline)
                if deadline is not None:
                    deadline.deadline = time.monotonic() - 1
                    deadline.tripped.set()
                return conn

            out, err = io.StringIO(), io.StringIO()
            with mock.patch("oc_search.open_source", side_effect=fake_open_source):
                with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
                    rc = oc_search.run(
                        ["--db", gf.db, "--timeout", "1", "needle_dl"]
                    )
            self.assertEqual(rc, 2)
            self.assertIn("did not finish", err.getvalue())
        finally:
            gf.close()

    def test_limit_restricts_output_count(self):
        gf = GooseFixture()
        try:
            base_sec = BASE_MS // 1000
            for i in range(5):
                gf.add_session(f"g_{i}")
                gf.add_message(
                    f"g_{i}",
                    [{"type": "toolResponse", "text": "limit_needle"}],
                    created_timestamp=base_sec + i,
                )
            gf.commit()

            rows = gf.sessions("--limit", "2", "limit_needle")
            self.assertEqual(len(rows), 2)
            self.assertEqual([r["id"] for r in rows], ["goose:g_4", "goose:g_3"])
        finally:
            gf.close()

    def test_limit_orders_by_last_match_desc(self):
        gf = GooseFixture()
        try:
            base_sec = BASE_MS // 1000
            gf.add_session("older")
            gf.add_message("older", [{"type": "toolResponse", "text": "order_needle"}], created_timestamp=base_sec)
            gf.add_session("newer")
            gf.add_message("newer", [{"type": "toolResponse", "text": "order_needle"}], created_timestamp=base_sec + 100)
            gf.commit()

            rows = gf.sessions("order_needle")
            self.assertEqual([r["id"] for r in rows], ["goose:newer", "goose:older"])
        finally:
            gf.close()

    def test_json_output_format_and_keys(self):
        gf = GooseFixture()
        try:
            gf.add_session("ses_j", name="JSON Session", directory="/home/test")
            gf.add_message("ses_j", [{"type": "toolResponse", "text": "key_needle"}], created_timestamp=1_780_000_000)
            gf.commit()

            rows = gf.sessions("key_needle")
            self.assertEqual(len(rows), 1)
            expected_keys = {"id", "title", "directory", "last_match_ms", "matches"}
            self.assertEqual(set(rows[0].keys()), expected_keys)
            self.assertEqual(rows[0]["id"], "goose:ses_j")
            self.assertEqual(rows[0]["title"], "JSON Session")
            self.assertEqual(rows[0]["directory"], "/home/test")
            self.assertEqual(rows[0]["last_match_ms"], 1_780_000_000_000)
            self.assertEqual(rows[0]["matches"], 1)
        finally:
            gf.close()

    def test_table_output_columns_and_formatting(self):
        gf = GooseFixture()
        try:
            gf.add_session("ses_tbl", name="Table Session", directory="/home/test")
            gf.add_message("ses_tbl", [{"type": "toolResponse", "text": "tbl_needle"}])
            gf.commit()

            rc, out, err = gf.search("tbl_needle")
            self.assertEqual(rc, 0)
            lines = out.strip().splitlines()
            self.assertTrue(len(lines) >= 3)
            self.assertIn("id", lines[0])
            self.assertIn("title", lines[0])
            self.assertIn("directory", lines[0])
            self.assertIn("last_match", lines[0])
            self.assertIn("matches", lines[0])
            self.assertIn("goose:ses_tbl", lines[2])
        finally:
            gf.close()

    def test_no_match_warns_and_exits_zero(self):
        gf = GooseFixture()
        try:
            gf.add_session("ses_1")
            gf.add_message("ses_1", [{"type": "toolResponse", "text": "something_else"}])
            gf.commit()

            rc, out, err = gf.search("nonexistent_needle")
            self.assertEqual(rc, 0)
            self.assertEqual(out, "")
            self.assertIn("no sessions matched", err)
        finally:
            gf.close()

    def test_custom_goose_db_flag(self):
        gf = GooseFixture()
        try:
            gf.add_session("ses_custom")
            gf.add_message("ses_custom", [{"type": "toolResponse", "text": "custom_needle"}])
            gf.commit()

            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                rc = oc_search.run(["--goose-db", gf.db, "--json", "custom_needle"])
            self.assertEqual(rc, 0)
            rows = json.loads(out.getvalue())
            self.assertEqual(len(rows), 1)
            self.assertEqual(rows[0]["id"], "goose:ses_custom")
        finally:
            gf.close()

    def test_empty_database_returns_no_match(self):
        gf = GooseFixture()
        try:
            rc, out, err = gf.search("any_query")
            self.assertEqual(rc, 0)
            self.assertIn("no sessions matched", err)
        finally:
            gf.close()

    def test_case_sensitive_exact_matching(self):
        gf = GooseFixture()
        try:
            gf.add_session("case_ses")
            gf.add_message("case_ses", [{"type": "toolResponse", "text": "ExactCase"}])
            gf.commit()

            rows = gf.sessions("ExactCase")
            self.assertEqual(len(rows), 1)

            rows_lower = gf.sessions("exactcase")
            self.assertEqual(len(rows_lower), 0)
        finally:
            gf.close()

    def test_ties_broken_by_id_desc(self):
        gf = GooseFixture()
        try:
            ts = 1_780_000_000
            gf.add_session("ses_a")
            gf.add_message("ses_a", [{"type": "toolResponse", "text": "tie_needle"}], created_timestamp=ts)
            gf.add_session("ses_b")
            gf.add_message("ses_b", [{"type": "toolResponse", "text": "tie_needle"}], created_timestamp=ts)
            gf.commit()

            rows = gf.sessions("tie_needle")
            self.assertEqual(len(rows), 2)
            self.assertEqual(rows[0]["id"], "goose:ses_b")
            self.assertEqual(rows[1]["id"], "goose:ses_a")
        finally:
            gf.close()


if __name__ == "__main__":
    unittest.main(verbosity=2)
