#!/usr/bin/env python3
"""Unit tests for sdd_telemetry.py (bead workstation-aty9.2.4)."""
from __future__ import annotations

import contextlib
import datetime
import io
import json
import os
import sqlite3
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
sys.path.insert(0, str(HERE.parent / "oc-tags"))

import llm_ledger
import sdd_telemetry


def _create_goose_db(path: str) -> sqlite3.Connection:
    conn = sqlite3.connect(path)
    conn.executescript(
        """
        CREATE TABLE sessions (
            id TEXT PRIMARY KEY,
            created_at TIMESTAMP NOT NULL,
            updated_at TIMESTAMP NOT NULL,
            session_type TEXT NOT NULL,
            parent_session_id TEXT,
            recipe_json TEXT
        );
        CREATE TABLE messages (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            session_id TEXT NOT NULL,
            role TEXT NOT NULL,
            content_json TEXT NOT NULL,
            created_timestamp INTEGER
        );
        """
    )
    return conn


def _create_ledger_db(path: str) -> sqlite3.Connection:
    conn = sqlite3.connect(path)
    conn.executescript(
        """
        CREATE TABLE hourly (
            hour INTEGER NOT NULL,
            attr_key TEXT NOT NULL,
            backend TEXT NOT NULL DEFAULT 'test',
            model TEXT NOT NULL,
            n INTEGER DEFAULT 1,
            input INTEGER DEFAULT 10,
            output INTEGER DEFAULT 10,
            cache_read INTEGER DEFAULT 0,
            cache_write INTEGER DEFAULT 0,
            cost_usd REAL,
            PRIMARY KEY (hour, attr_key, backend, model)
        );
        """
    )
    return conn


def _add_session(
    conn: sqlite3.Connection,
    sid: str,
    created_at: str,
    session_type: str = "user",
    parent_session_id: str | None = None,
    recipe_title: str | None = None,
    updated_at: str | None = None,
) -> None:
    if updated_at is None:
        updated_at = created_at
    recipe_json = json.dumps({"title": recipe_title}) if recipe_title else None
    conn.execute(
        "INSERT INTO sessions (id, created_at, updated_at, session_type, parent_session_id, recipe_json) "
        "VALUES (?, ?, ?, ?, ?, ?)",
        (sid, created_at, updated_at, session_type, parent_session_id, recipe_json),
    )


def _add_message(
    conn: sqlite3.Connection,
    sid: str,
    role: str = "assistant",
    content_json: str = "[]",
    created_timestamp: int | None = 1700000000,
) -> None:
    conn.execute(
        "INSERT INTO messages (session_id, role, content_json, created_timestamp) "
        "VALUES (?, ?, ?, ?)",
        (sid, role, content_json, created_timestamp),
    )


def _tool_req(name: str, arguments: dict) -> dict:
    return {
        "type": "toolRequest",
        "id": "call_1",
        "toolCall": {"status": "success", "value": {"name": name, "arguments": arguments}},
    }


class TestSddTelemetryReadOnly(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def test_connect_ro_readonly_file_and_directory(self) -> None:
        sub_dir = os.path.join(self.tmp.name, "ro_sub")
        os.mkdir(sub_dir)
        db_path = os.path.join(sub_dir, "ro.db")

        rw_conn = sqlite3.connect(db_path)
        rw_conn.execute("CREATE TABLE sample (id INT PRIMARY KEY, val TEXT)")
        rw_conn.execute("INSERT INTO sample VALUES (1, 'hello')")
        rw_conn.commit()
        rw_conn.close()

        os.chmod(db_path, 0o444)
        os.chmod(sub_dir, 0o555)

        try:
            ro_conn = sdd_telemetry._connect_ro(db_path)
            row = ro_conn.execute("SELECT val FROM sample WHERE id = 1").fetchone()
            self.assertEqual(row, ("hello",))
            ro_conn.close()

            # Confirm no WAL or journal sidecars were created in read-only dir
            created_files = os.listdir(sub_dir)
            self.assertEqual(created_files, ["ro.db"])
        finally:
            os.chmod(sub_dir, 0o755)
            os.chmod(db_path, 0o644)

    def test_connect_ro_prevents_insert(self) -> None:
        db_path = os.path.join(self.tmp.name, "rw.db")
        rw_conn = sqlite3.connect(db_path)
        rw_conn.execute("CREATE TABLE sample (id INT PRIMARY KEY, val TEXT)")
        rw_conn.commit()
        rw_conn.close()

        ro_conn = sdd_telemetry._connect_ro(db_path)
        with self.assertRaises(sqlite3.OperationalError):
            ro_conn.execute("INSERT INTO sample VALUES (1, 'fail')")
        ro_conn.close()

    def test_connect_ro_special_uri_characters(self) -> None:
        # File path containing URI characters: '?', '#', '%'
        db_path = os.path.join(self.tmp.name, "spec?ial#db%20name.db")
        rw_conn = sqlite3.connect(db_path)
        rw_conn.execute("CREATE TABLE test_data (num INT)")
        rw_conn.execute("INSERT INTO test_data VALUES (42)")
        rw_conn.commit()
        rw_conn.close()

        ro_conn = sdd_telemetry._connect_ro(db_path)
        row = ro_conn.execute("SELECT num FROM test_data").fetchone()
        self.assertEqual(row, (42,))
        ro_conn.close()


class TestSddTelemetryIsoWeek(unittest.TestCase):
    def test_iso_week_from_ts_naive_and_offsets(self) -> None:
        # Naive UTC timestamps
        self.assertEqual(sdd_telemetry.iso_week_from_ts("2026-11-30 12:00:00"), "2026-W49")
        self.assertEqual(sdd_telemetry.iso_week_from_ts("2026-12-18T14:20:00"), "2026-W51")

        # Trailing 'Z'
        self.assertEqual(sdd_telemetry.iso_week_from_ts("2026-11-30T00:00:00Z"), "2026-W49")

        # Explicit -05:00 offset: Sunday evening locally is Monday early morning UTC (crosses boundary)
        self.assertEqual(sdd_telemetry.iso_week_from_ts("2026-11-29T20:00:00-05:00"), "2026-W49")

        # Explicit +05:00 offset: Monday morning locally is Sunday night UTC (crosses boundary)
        self.assertEqual(sdd_telemetry.iso_week_from_ts("2026-11-30T02:00:00+05:00"), "2026-W48")

    def test_iso_week_from_ms(self) -> None:
        dt = datetime.datetime(2026, 11, 30, 12, 0, 0, tzinfo=datetime.timezone.utc)
        epoch_ms = int(dt.timestamp() * 1000)
        self.assertEqual(sdd_telemetry.iso_week_from_ms(epoch_ms), "2026-W49")

    def test_iso_week_year_boundaries(self) -> None:
        # 2026 has 53 ISO weeks; 2026-12-31 is Thursday of W53, 2027-01-01 is Friday of 2026-W53
        self.assertEqual(sdd_telemetry.iso_week_from_ts("2026-12-31T23:59:59"), "2026-W53")
        self.assertEqual(sdd_telemetry.iso_week_from_ts("2027-01-01T00:00:01"), "2026-W53")
        # 2027-01-04 is Monday of 2027-W01
        self.assertEqual(sdd_telemetry.iso_week_from_ts("2027-01-04T08:00:00"), "2027-W01")

    def test_default_since_date(self) -> None:
        fixed_today = datetime.date(2026, 12, 18)  # Friday of 2026-W51
        # Current Monday: 2026-12-14. 8 weeks lookback (weeks - 1 = 7 weeks back) -> 2026-10-26
        self.assertEqual(sdd_telemetry.default_since_date(8, today=fixed_today), "2026-10-26")
        # 1 week lookback -> Monday of current week
        self.assertEqual(sdd_telemetry.default_since_date(1, today=fixed_today), "2026-12-14")

        # Without today argument: returns Monday
        d_str = sdd_telemetry.default_since_date(4)
        d = datetime.date.fromisoformat(d_str)
        self.assertEqual(d.weekday(), 0)

    def test_default_since_date_invalid_weeks(self) -> None:
        with self.assertRaises(ValueError):
            sdd_telemetry.default_since_date(0)
        with self.assertRaises(ValueError):
            sdd_telemetry.default_since_date(-2)


class TestSddTelemetryTreeCommits(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.goose_db = os.path.join(self.tmp.name, "sessions.db")

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def test_multic_lead_zero_child_two_commits(self) -> None:
        g = _create_goose_db(self.goose_db)
        _add_session(g, "root", "2026-11-24 10:00:00", session_type="user")
        _add_message(g, "root", role="assistant", content_json='[{"type":"text","text":"planning"}]')

        _add_session(g, "child", "2026-11-24 11:00:00", session_type="sub_agent", parent_session_id="root", recipe_title="implementer")
        _add_message(g, "child", role="assistant", content_json=json.dumps([_tool_req("shell", {"command": "git commit -m 'c1'"})]))
        _add_message(g, "child", role="assistant", content_json=json.dumps([_tool_req("shell", {"command": "git commit -m 'c2'"})]))
        g.commit()
        g.close()

        rep = sdd_telemetry.compute_sdd_telemetry(self.goose_db, since="2026-11-23")
        w = rep["weeks"][0]
        self.assertEqual(w["goose_active"], 1)
        self.assertEqual(w["multic_sessions"], 1)

    def test_multic_lead_one_child_one_commit(self) -> None:
        g = _create_goose_db(self.goose_db)
        _add_session(g, "root", "2026-11-24 10:00:00", session_type="user")
        _add_message(g, "root", role="assistant", content_json=json.dumps([_tool_req("shell", {"command": "git commit -m 'root commit'"})]))

        _add_session(g, "child", "2026-11-24 11:00:00", session_type="sub_agent", parent_session_id="root", recipe_title="implementer")
        _add_message(g, "child", role="assistant", content_json=json.dumps([_tool_req("shell", {"command": "git commit -m 'child commit'"})]))
        g.commit()
        g.close()

        rep = sdd_telemetry.compute_sdd_telemetry(self.goose_db, since="2026-11-23")
        w = rep["weeks"][0]
        self.assertEqual(w["multic_sessions"], 1)

    def test_multic_multi_level_tree(self) -> None:
        g = _create_goose_db(self.goose_db)
        _add_session(g, "root", "2026-11-24 10:00:00", session_type="user")
        _add_message(g, "root", role="assistant", content_json=json.dumps([_tool_req("shell", {"command": "git commit -m 'c0'"})]))

        _add_session(g, "child", "2026-11-24 11:00:00", session_type="sub_agent", parent_session_id="root", recipe_title="coordinator")
        _add_message(g, "child", role="assistant", content_json=json.dumps([_tool_req("shell", {"command": "git commit -m 'c1'"})]))

        _add_session(g, "grandchild", "2026-11-24 12:00:00", session_type="sub_agent", parent_session_id="child", recipe_title="implementer")
        _add_message(g, "grandchild", role="assistant", content_json=json.dumps([_tool_req("shell", {"command": "git commit -m 'c2'"})]))
        g.commit()
        g.close()

        rep = sdd_telemetry.compute_sdd_telemetry(self.goose_db, since="2026-11-23")
        w = rep["weeks"][0]
        self.assertEqual(w["multic_sessions"], 1)

    def test_multic_single_commit_not_multic(self) -> None:
        g = _create_goose_db(self.goose_db)
        _add_session(g, "root", "2026-11-24 10:00:00", session_type="user")
        _add_message(g, "root", role="assistant", content_json=json.dumps([_tool_req("shell", {"command": "git commit -m 'only one'"})]))
        g.commit()
        g.close()

        rep = sdd_telemetry.compute_sdd_telemetry(self.goose_db, since="2026-11-23")
        w = rep["weeks"][0]
        self.assertEqual(w["goose_active"], 1)
        self.assertEqual(w["multic_sessions"], 0)

    def test_multic_non_active_sessions_excluded(self) -> None:
        g = _create_goose_db(self.goose_db)
        # 1. session_type = 'sub_agent' is excluded from active
        _add_session(g, "sub_only", "2026-11-24 10:00:00", session_type="sub_agent")
        _add_message(g, "sub_only", role="assistant", content_json=json.dumps([_tool_req("shell", {"command": "git commit -m 'c1'"})]))
        _add_message(g, "sub_only", role="assistant", content_json=json.dumps([_tool_req("shell", {"command": "git commit -m 'c2'"})]))

        # 2. session_type = 'user' but 0 assistant messages is excluded from active
        _add_session(g, "user_no_asst", "2026-11-24 11:00:00", session_type="user")
        _add_message(g, "user_no_asst", role="user", content_json="hello")
        g.commit()
        g.close()

        rep = sdd_telemetry.compute_sdd_telemetry(self.goose_db, since="2026-11-23")
        self.assertEqual(rep["weeks"], [])
        self.assertEqual(rep["summary"]["goose_active"], 0)
        self.assertEqual(rep["summary"]["multic_sessions"], 0)

    def test_multic_parent_cycle_does_not_infinite_loop(self) -> None:
        g = _create_goose_db(self.goose_db)
        # Cycle: s1 -> s2 -> s1
        _add_session(g, "s1", "2026-11-24 10:00:00", session_type="user", parent_session_id="s2")
        _add_session(g, "s2", "2026-11-24 10:05:00", session_type="user", parent_session_id="s1")
        _add_message(g, "s1", role="assistant", content_json=json.dumps([_tool_req("shell", {"command": "git commit -m 'c1'"})]))
        _add_message(g, "s2", role="assistant", content_json=json.dumps([_tool_req("shell", {"command": "git commit -m 'c2'"})]))
        g.commit()
        g.close()

        rep = sdd_telemetry.compute_sdd_telemetry(self.goose_db, since="2026-11-23")
        self.assertEqual(len(rep["weeks"]), 1)


class TestSddTelemetryPrOverlap(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.goose_db = os.path.join(self.tmp.name, "sessions.db")

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def test_pr_session_with_multiple_subagents_overlap_numerators(self) -> None:
        g = _create_goose_db(self.goose_db)
        _add_session(g, "pr_root", "2026-11-24 10:00:00", session_type="user")
        _add_message(g, "pr_root", role="assistant", content_json=json.dumps([_tool_req("shell", {"command": "gh pr create --title 'x'"})]))

        _add_session(g, "sub_impl", "2026-11-24 10:10:00", session_type="sub_agent", parent_session_id="pr_root", recipe_title="implementer")
        _add_message(g, "sub_impl", role="assistant", content_json="[]")

        _add_session(g, "sub_spec", "2026-11-24 10:20:00", session_type="sub_agent", parent_session_id="pr_root", recipe_title="spec-reviewer")
        _add_message(g, "sub_spec", role="assistant", content_json="[]")

        _add_session(g, "sub_adv", "2026-11-24 10:30:00", session_type="sub_agent", parent_session_id="pr_root", recipe_title="adversarial-reviewer-opus")
        _add_message(g, "sub_adv", role="assistant", content_json="[]")

        _add_session(g, "sub_code", "2026-11-24 10:40:00", session_type="sub_agent", parent_session_id="pr_root", recipe_title="code-reviewer")
        _add_message(g, "sub_code", role="assistant", content_json="[]")
        g.commit()
        g.close()

        rep = sdd_telemetry.compute_sdd_telemetry(self.goose_db, since="2026-11-23")
        w = rep["weeks"][0]
        self.assertEqual(w["pr_sessions"], 1)
        self.assertEqual(w["impl_and_pr"], 1)
        self.assertEqual(w["spec_and_pr"], 1)
        self.assertEqual(w["code_and_pr"], 1)
        self.assertEqual(w["adv_and_pr"], 1)
        # SDD union (impl | spec | code) must not double-count the single PR session
        self.assertEqual(w["sdd_and_pr"], 1)
        self.assertEqual(w["sdd_pr_pct"], 100.0)
        self.assertEqual(w["adv_pr_pct"], 100.0)

    def test_non_pr_session_counts_in_multic_and_spec_impl_not_pr(self) -> None:
        g = _create_goose_db(self.goose_db)
        _add_session(g, "no_pr_root", "2026-11-24 10:00:00", session_type="user")
        _add_message(g, "no_pr_root", role="assistant", content_json='[{"type":"text","text":"no PR"}]')

        _add_session(g, "sub_impl", "2026-11-24 10:10:00", session_type="sub_agent", parent_session_id="no_pr_root", recipe_title="implementer")
        _add_message(g, "sub_impl", role="assistant", content_json=json.dumps([_tool_req("shell", {"command": "git commit -m 'c1'"})]))

        _add_session(g, "sub_spec", "2026-11-24 10:20:00", session_type="sub_agent", parent_session_id="no_pr_root", recipe_title="spec-reviewer")
        _add_message(g, "sub_spec", role="assistant", content_json=json.dumps([_tool_req("shell", {"command": "git commit -m 'c2'"})]))
        g.commit()
        g.close()

        rep = sdd_telemetry.compute_sdd_telemetry(self.goose_db, since="2026-11-23")
        w = rep["weeks"][0]
        self.assertEqual(w["pr_sessions"], 0)
        self.assertEqual(w["multic_sessions"], 1)
        self.assertEqual(w["impl_and_pr"], 0)
        self.assertEqual(w["spec_and_pr"], 0)
        self.assertEqual(w["sdd_and_pr"], 0)
        self.assertIsNone(w["sdd_pr_pct"])

        self.assertEqual(w["impl_parents"], 1)
        self.assertEqual(w["spec_parents"], 1)
        self.assertEqual(w["spec_and_impl_parents"], 1)
        self.assertEqual(w["spec_to_impl_parent_ratio"], 1.0)
        self.assertEqual(w["sdd_and_multic"], 1)
        self.assertEqual(w["sdd_multic_pct"], 100.0)

    def test_standalone_spec_reviewer_does_not_inflate_ratio(self) -> None:
        g = _create_goose_db(self.goose_db)
        # s1: runs implementer only
        _add_session(g, "s1", "2026-11-24 10:00:00", session_type="user")
        _add_message(g, "s1", role="assistant", content_json="[]")
        _add_session(g, "sub_impl1", "2026-11-24 10:05:00", session_type="sub_agent", parent_session_id="s1", recipe_title="implementer")
        _add_message(g, "sub_impl1", role="assistant", content_json="[]")

        # s2: runs implementer AND spec-reviewer
        _add_session(g, "s2", "2026-11-24 10:10:00", session_type="user")
        _add_message(g, "s2", role="assistant", content_json="[]")
        _add_session(g, "sub_impl2", "2026-11-24 10:15:00", session_type="sub_agent", parent_session_id="s2", recipe_title="implementer")
        _add_message(g, "sub_impl2", role="assistant", content_json="[]")
        _add_session(g, "sub_spec2", "2026-11-24 10:20:00", session_type="sub_agent", parent_session_id="s2", recipe_title="spec-reviewer")
        _add_message(g, "sub_spec2", role="assistant", content_json="[]")

        # s3: standalone spec-reviewer probe session (never ran implementer)
        _add_session(g, "s3", "2026-11-24 10:30:00", session_type="user")
        _add_message(g, "s3", role="assistant", content_json="[]")
        _add_session(g, "sub_spec3", "2026-11-24 10:35:00", session_type="sub_agent", parent_session_id="s3", recipe_title="spec-reviewer")
        _add_message(g, "sub_spec3", role="assistant", content_json="[]")

        # s4: another standalone spec-reviewer probe session
        _add_session(g, "s4", "2026-11-24 10:40:00", session_type="user")
        _add_message(g, "s4", role="assistant", content_json="[]")
        _add_session(g, "sub_spec4", "2026-11-24 10:45:00", session_type="sub_agent", parent_session_id="s4", recipe_title="spec-reviewer")
        _add_message(g, "sub_spec4", role="assistant", content_json="[]")

        g.commit()
        g.close()

        rep = sdd_telemetry.compute_sdd_telemetry(self.goose_db, since="2026-11-23")
        w = rep["weeks"][0]
        self.assertEqual(w["impl_parents"], 2)
        self.assertEqual(w["spec_parents"], 3)
        self.assertEqual(w["spec_and_impl_parents"], 1)
        # Ratio is (1 / 2) = 0.5 (50%), bounded in [0.0, 1.0], not inflated to (3 / 2) = 1.5
        self.assertEqual(w["spec_to_impl_parent_ratio"], 0.5)

        summary = rep["summary"]
        self.assertEqual(summary["impl_parents"], 2)
        self.assertEqual(summary["spec_parents"], 3)
        self.assertEqual(summary["spec_and_impl_parents"], 1)
        self.assertEqual(summary["spec_to_impl_parent_ratio"], 0.5)

    def test_subagent_created_next_week_attributed_to_root_week(self) -> None:
        g = _create_goose_db(self.goose_db)
        # Root session created in W48 (2026-11-24)
        _add_session(g, "root_w48", "2026-11-24 10:00:00", session_type="user")
        _add_message(g, "root_w48", role="assistant", content_json=json.dumps([_tool_req("shell", {"command": "gh pr create --title 'p'"})]))

        # Subagent created in W49 (2026-12-01), parent is root_w48
        _add_session(g, "sub_w49", "2026-12-01 10:00:00", session_type="sub_agent", parent_session_id="root_w48", recipe_title="implementer")
        _add_message(g, "sub_w49", role="assistant", content_json="[]", created_timestamp=1700000000)
        g.commit()
        g.close()

        rep = sdd_telemetry.compute_sdd_telemetry(self.goose_db, since="2026-11-23")
        weeks_by_id = {w["week"]: w for w in rep["weeks"]}
        self.assertIn("2026-W48", weeks_by_id)
        w48 = weeks_by_id["2026-W48"]
        # In W48, root_w48 is active, has PR, and has implementer subagent attached
        self.assertEqual(w48["pr_sessions"], 1)
        self.assertEqual(w48["impl_and_pr"], 1)
        self.assertEqual(w48["sdd_and_pr"], 1)


class TestSddTelemetryPlanSkill(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.goose_db = os.path.join(self.tmp.name, "sessions.db")

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def test_plan_skill_loads_target_skills_counted(self) -> None:
        g = _create_goose_db(self.goose_db)
        skills = ["writing-plans", "executing-plans", "subagent-driven-development"]
        for i, sk in enumerate(skills):
            sid = f"plan_{i}"
            _add_session(g, sid, "2026-11-24 10:00:00", session_type="user")
            _add_message(
                g,
                sid,
                role="assistant",
                content_json=json.dumps([_tool_req("load_skill", {"name": sk})]),
            )
        g.commit()
        g.close()

        rep = sdd_telemetry.compute_sdd_telemetry(self.goose_db, since="2026-11-23")
        w = rep["weeks"][0]
        self.assertEqual(w["plan_skill_sessions"], 3)

    def test_plan_skill_other_skills_not_counted(self) -> None:
        g = _create_goose_db(self.goose_db)
        _add_session(g, "s_other", "2026-11-24 10:00:00", session_type="user")
        _add_message(
            g,
            "s_other",
            role="assistant",
            content_json=json.dumps([_tool_req("load_skill", {"name": "brainstorming"})]),
        )
        g.commit()
        g.close()

        rep = sdd_telemetry.compute_sdd_telemetry(self.goose_db, since="2026-11-23")
        w = rep["weeks"][0]
        self.assertEqual(w["plan_skill_sessions"], 0)

    def test_plan_skill_malformed_json_and_null_arguments_handled(self) -> None:
        g = _create_goose_db(self.goose_db)
        _add_session(g, "s_malformed", "2026-11-24 10:00:00", session_type="user")

        # 1. Non-JSON string matching LIKE '%load_skill%'
        _add_message(g, "s_malformed", role="assistant", content_json="load_skill: not valid json {")

        # 2. Array containing non-dict item and toolRequest with arguments: null before valid load_skill
        items = [
            "raw_string_item",
            {"type": "toolRequest", "toolCall": {"value": {"name": "load_skill", "arguments": None}}},
            _tool_req("load_skill", {"name": "writing-plans"}),
        ]
        _add_message(g, "s_malformed", role="assistant", content_json=json.dumps(items))
        g.commit()
        g.close()

        rep = sdd_telemetry.compute_sdd_telemetry(self.goose_db, since="2026-11-23")
        w = rep["weeks"][0]
        self.assertEqual(w["plan_skill_sessions"], 1)


class TestSddTelemetryImplementerMedians(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.goose_db = os.path.join(self.tmp.name, "sessions.db")

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def test_implementer_latency_and_volume_medians_and_summary_true_median(self) -> None:
        g = _create_goose_db(self.goose_db)
        _add_session(g, "lead_w48", "2026-11-24 09:00:00", session_type="user")
        _add_message(g, "lead_w48", role="assistant", content_json="[]")
        _add_session(g, "lead_w49", "2026-12-01 09:00:00", session_type="user")
        _add_message(g, "lead_w49", role="assistant", content_json="[]")

        # Week 48: 1 run -> 10 msgs, duration 100.0s
        _add_session(g, "impl_1", "2026-11-24 10:00:00", session_type="sub_agent", parent_session_id="lead_w48", recipe_title="implementer")
        for i in range(10):
            _add_message(g, "impl_1", role="assistant", content_json="[]", created_timestamp=1000 + i * 10)

        # Week 49: 2 runs -> run A (20 msgs, dur 200.0s), run B (30 msgs, dur 300.0s)
        _add_session(g, "impl_2", "2026-12-01 10:00:00", session_type="sub_agent", parent_session_id="lead_w49", recipe_title="implementer")
        for i in range(20):
            _add_message(g, "impl_2", role="assistant", content_json="[]", created_timestamp=2000 + i * 10)

        _add_session(g, "impl_3", "2026-12-01 11:00:00", session_type="sub_agent", parent_session_id="lead_w49", recipe_title="implementer")
        for i in range(30):
            _add_message(g, "impl_3", role="assistant", content_json="[]", created_timestamp=3000 + i * 10)

        g.commit()
        g.close()

        rep = sdd_telemetry.compute_sdd_telemetry(self.goose_db, since="2026-11-23")
        weeks_by_id = {w["week"]: w for w in rep["weeks"]}
        w48 = weeks_by_id["2026-W48"]
        w49 = weeks_by_id["2026-W49"]

        # Week 48 medians
        self.assertEqual(w48["impl_runs"], 1)
        self.assertEqual(w48["impl_median_asst_msgs"], 10.0)
        self.assertEqual(w48["impl_median_duration_s"], 90.0)  # 1090 - 1000 = 90.0

        # Week 49 medians: median of [20, 30] = 25.0; median of [190.0, 290.0] = 240.0
        self.assertEqual(w49["impl_runs"], 2)
        self.assertEqual(w49["impl_median_asst_msgs"], 25.0)
        self.assertEqual(w49["impl_median_duration_s"], 240.0)

        # Summary must be the true window median of [10, 20, 30] = 20.0 and [90.0, 190.0, 290.0] = 190.0
        # (distinct from median-of-medians which would be 17.5 and 165.0)
        summary = rep["summary"]
        self.assertEqual(summary["impl_runs"], 3)
        self.assertEqual(summary["impl_median_asst_msgs"], 20.0)
        self.assertEqual(summary["impl_median_duration_s"], 190.0)

    def test_implementer_duration_fallback_and_clamping(self) -> None:
        g = _create_goose_db(self.goose_db)
        _add_session(g, "lead", "2026-11-24 09:00:00", session_type="user")
        _add_message(g, "lead", role="assistant", content_json="[]")

        # Fallback to updated_at - created_at when min_ts / max_ts is None
        _add_session(
            g,
            "impl_fallback",
            "2026-11-24 10:00:00",
            session_type="sub_agent",
            parent_session_id="lead",
            recipe_title="implementer",
            updated_at="2026-11-24 10:02:30",
        )
        _add_message(g, "impl_fallback", role="assistant", content_json="[]", created_timestamp=None)

        # Fallback with updated_at < created_at clamped to 0.0
        _add_session(
            g,
            "impl_clamped",
            "2026-11-24 11:00:00",
            session_type="sub_agent",
            parent_session_id="lead",
            recipe_title="implementer",
            updated_at="2026-11-24 10:55:00",
        )
        _add_message(g, "impl_clamped", role="assistant", content_json="[]", created_timestamp=None)
        g.commit()
        g.close()

        rep = sdd_telemetry.compute_sdd_telemetry(self.goose_db, since="2026-11-23")
        w = rep["weeks"][0]
        self.assertEqual(w["impl_runs"], 2)
        # Median of [150.0, 0.0] = 75.0
        self.assertEqual(w["impl_median_duration_s"], 75.0)

    def test_implementer_zero_assistant_messages_excluded(self) -> None:
        g = _create_goose_db(self.goose_db)
        _add_session(g, "lead", "2026-11-24 09:00:00", session_type="user")
        _add_message(g, "lead", role="assistant", content_json="[]")

        # Implementer with 0 assistant messages (only user message)
        _add_session(g, "impl_zero", "2026-11-24 10:00:00", session_type="sub_agent", parent_session_id="lead", recipe_title="implementer")
        _add_message(g, "impl_zero", role="user", content_json="[]")
        g.commit()
        g.close()

        rep = sdd_telemetry.compute_sdd_telemetry(self.goose_db, since="2026-11-23")
        w = rep["weeks"][0]
        self.assertEqual(w["impl_runs"], 0)
        self.assertIsNone(w["impl_median_asst_msgs"])
        self.assertIsNone(w["impl_median_duration_s"])


class TestSddTelemetryLedgerAndEdgeCases(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.goose_db = os.path.join(self.tmp.name, "sessions.db")
        self.ledger_db = os.path.join(self.tmp.name, "ledger.db")

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def test_zero_division_when_no_prs_multic_or_implementers(self) -> None:
        g = _create_goose_db(self.goose_db)
        _add_session(g, "lead", "2026-11-24 10:00:00", session_type="user")
        _add_message(g, "lead", role="assistant", content_json='[{"type":"text","text":"hello"}]')
        g.commit()
        g.close()

        rep = sdd_telemetry.compute_sdd_telemetry(self.goose_db, since="2026-11-23")
        w = rep["weeks"][0]
        self.assertEqual(w["goose_active"], 1)
        self.assertEqual(w["pr_sessions"], 0)
        self.assertEqual(w["multic_sessions"], 0)
        self.assertEqual(w["impl_runs"], 0)
        self.assertIsNone(w["sdd_pr_pct"])
        self.assertIsNone(w["sdd_multic_pct"])
        self.assertIsNone(w["adv_pr_pct"])
        self.assertIsNone(w["spec_to_impl_parent_ratio"])
        self.assertIsNone(w["impl_median_asst_msgs"])
        self.assertIsNone(w["impl_median_duration_s"])

        # format_report must render "-" cleanly without crashing
        rendered = sdd_telemetry.format_report(rep)
        self.assertIn("2026-W48", rendered)
        self.assertIn("Total", rendered)

    def test_empty_goose_db(self) -> None:
        g = _create_goose_db(self.goose_db)
        g.close()

        rep = sdd_telemetry.compute_sdd_telemetry(self.goose_db, since="2026-11-23")
        self.assertEqual(rep["weeks"], [])
        self.assertEqual(rep["summary"]["goose_active"], 0)
        self.assertIsNone(rep["summary"]["sdd_pr_pct"])

        rendered = sdd_telemetry.format_report(rep)
        self.assertIn("Total", rendered)

    def test_missing_ledger_db(self) -> None:
        g = _create_goose_db(self.goose_db)
        _add_session(g, "lead", "2026-11-24 10:00:00", session_type="user")
        _add_message(g, "lead", role="assistant", content_json="[]")
        g.commit()
        g.close()

        # Non-existent ledger path
        rep = sdd_telemetry.compute_sdd_telemetry(self.goose_db, ledger_db=os.path.join(self.tmp.name, "missing.db"), since="2026-11-23")
        self.assertFalse(rep["ledger_available"])
        self.assertIsNone(rep["summary"]["oc_sessions"])
        self.assertIsNone(rep["summary"]["goose_sessions"])
        self.assertIsNone(rep["summary"]["flash_usd"])

        rendered = sdd_telemetry.format_report(rep)
        self.assertIn("2026-W48", rendered)

    def test_ledger_db_lacks_hourly_table_degrades_gracefully(self) -> None:
        g = _create_goose_db(self.goose_db)
        _add_session(g, "lead", "2026-11-24 10:00:00", session_type="user")
        _add_message(g, "lead", role="assistant", content_json="[]")
        g.commit()
        g.close()

        # Database exists on disk but has no hourly table
        leg = sqlite3.connect(self.ledger_db)
        leg.execute("CREATE TABLE other_table (id INT)")
        leg.commit()
        leg.close()

        rep = sdd_telemetry.compute_sdd_telemetry(self.goose_db, ledger_db=self.ledger_db, since="2026-11-23")
        self.assertFalse(rep["ledger_available"])
        self.assertIsNone(rep["summary"]["oc_sessions"])
        self.assertIsNone(rep["summary"]["goose_sessions"])
        self.assertIsNone(rep["summary"]["flash_usd"])

        w = rep["weeks"][0]
        self.assertIsNone(w["oc_sessions"])
        self.assertIsNone(w["goose_sessions"])
        self.assertIsNone(w["flash_usd"])

        rendered = sdd_telemetry.format_report(rep)
        self.assertIn("Total", rendered)
        self.assertIn(
            "Note: Total OC/Goose are distinct sessions across the window; Spec/Impl = (spec ∩ impl) / impl.",
            rendered,
        )

    def test_present_ledger_db_and_window_distinct_sessions(self) -> None:
        g = _create_goose_db(self.goose_db)
        _add_session(g, "lead_w48", "2026-11-24 10:00:00", session_type="user")
        _add_message(g, "lead_w48", role="assistant", content_json="[]")
        _add_session(g, "lead_w49", "2026-12-01 10:00:00", session_type="user")
        _add_message(g, "lead_w49", role="assistant", content_json="[]")
        g.commit()
        g.close()

        leg = _create_ledger_db(self.ledger_db)
        ms_w48 = int(datetime.datetime(2026, 11, 24, 12, 0, 0, tzinfo=datetime.timezone.utc).timestamp() * 1000)
        ms_w49 = int(datetime.datetime(2026, 12, 1, 12, 0, 0, tzinfo=datetime.timezone.utc).timestamp() * 1000)

        # ses_oc1 appears in both weeks
        leg.execute("INSERT INTO hourly (hour, attr_key, model, cost_usd) VALUES (?, 'ses_oc1', 'gemini-3.8-flash', 10.0)", (ms_w48,))
        leg.execute("INSERT INTO hourly (hour, attr_key, model, cost_usd) VALUES (?, 'ses_oc1', 'gemini-3.8-flash', 20.0)", (ms_w49,))

        # goose:g1 in W48 (non-flash model)
        leg.execute("INSERT INTO hourly (hour, attr_key, model, cost_usd) VALUES (?, 'goose:g1', 'claude-3-5-sonnet', 5.0)", (ms_w48,))

        # goose:g2 in W49 (flash model)
        leg.execute("INSERT INTO hourly (hour, attr_key, model, cost_usd) VALUES (?, 'goose:g2', 'google/gemini-3.8-flash-preview', 15.0)", (ms_w49,))
        leg.commit()
        leg.close()

        rep = sdd_telemetry.compute_sdd_telemetry(self.goose_db, ledger_db=self.ledger_db, since="2026-11-23")
        self.assertTrue(rep["ledger_available"])
        weeks_by_id = {w["week"]: w for w in rep["weeks"]}

        w48 = weeks_by_id["2026-W48"]
        self.assertEqual(w48["oc_sessions"], 1)
        self.assertEqual(w48["goose_sessions"], 1)
        self.assertEqual(w48["flash_usd"], 10.0)

        w49 = weeks_by_id["2026-W49"]
        self.assertEqual(w49["oc_sessions"], 1)
        self.assertEqual(w49["goose_sessions"], 1)
        self.assertEqual(w49["flash_usd"], 35.0)

        # Summary must count distinct sessions across window: ses_oc1 counted once
        summary = rep["summary"]
        self.assertEqual(summary["oc_sessions"], 1)
        self.assertEqual(summary["goose_sessions"], 2)  # goose:g1 and goose:g2
        self.assertEqual(summary["flash_usd"], 45.0)


class TestSddTelemetryCli(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.goose_db = os.path.join(self.tmp.name, "sessions.db")
        self.ledger_db = os.path.join(self.tmp.name, "ledger.db")

        g = _create_goose_db(self.goose_db)
        _add_session(g, "cli_lead", "2026-11-24 10:00:00", session_type="user")
        _add_message(g, "cli_lead", role="assistant", content_json="[]")
        g.commit()
        g.close()

        leg = _create_ledger_db(self.ledger_db)
        leg.close()

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def test_cli_table_output(self) -> None:
        buf_out = io.StringIO()
        buf_err = io.StringIO()
        with contextlib.redirect_stdout(buf_out), contextlib.redirect_stderr(buf_err):
            rc = llm_ledger.main([
                "sdd-telemetry",
                "--goose-db", self.goose_db,
                "--db", self.ledger_db,
                "--since", "2026-11-23",
            ])
        self.assertEqual(rc, 0)
        out = buf_out.getvalue()
        self.assertIn("2026-W48", out)
        self.assertIn("Total", out)
        self.assertIn(
            "Note: Total OC/Goose are distinct sessions across the window; Spec/Impl = (spec ∩ impl) / impl.",
            out,
        )

    def test_cli_json_output(self) -> None:
        buf_out = io.StringIO()
        buf_err = io.StringIO()
        with contextlib.redirect_stdout(buf_out), contextlib.redirect_stderr(buf_err):
            rc = llm_ledger.main([
                "sdd-telemetry",
                "--goose-db", self.goose_db,
                "--db", self.ledger_db,
                "--since", "2026-11-23",
                "--json",
            ])
        self.assertEqual(rc, 0)
        data = json.loads(buf_out.getvalue())
        self.assertEqual(data["since"], "2026-11-23")
        self.assertIn("weeks", data)
        self.assertIn("summary", data)
        self.assertTrue(data["ledger_available"])

    def test_cli_invalid_since_exits_1(self) -> None:
        buf_out = io.StringIO()
        buf_err = io.StringIO()
        with contextlib.redirect_stdout(buf_out), contextlib.redirect_stderr(buf_err):
            rc = llm_ledger.main([
                "sdd-telemetry",
                "--goose-db", self.goose_db,
                "--since", "invalid-since-date",
            ])
        self.assertEqual(rc, 1)
        self.assertIn("Invalid since date", buf_err.getvalue())

    def test_cli_missing_goose_db_exits_1(self) -> None:
        buf_out = io.StringIO()
        buf_err = io.StringIO()
        with contextlib.redirect_stdout(buf_out), contextlib.redirect_stderr(buf_err):
            rc = llm_ledger.main([
                "sdd-telemetry",
                "--goose-db", "/nonexistent/path/to/sessions.db",
            ])
        self.assertEqual(rc, 1)
        self.assertTrue(len(buf_err.getvalue()) > 0)


class TestSddTelemetrySync(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.goose_db = os.path.join(self.tmp.name, "sessions.db")
        self.ledger_db = os.path.join(self.tmp.name, "ledger.db")

        conn_g = _create_goose_db(self.goose_db)
        _add_session(conn_g, "root_1", "2026-11-23T10:00:00Z")
        _add_message(conn_g, "root_1", "assistant", json.dumps([_tool_req("shell", {"command": "gh pr create"})]))
        _add_session(conn_g, "impl_1", "2026-11-23T10:05:00Z", session_type="sub_agent", parent_session_id="root_1", recipe_title="implementer")
        _add_message(conn_g, "impl_1", "assistant", "[]", created_timestamp=1795428300)
        _add_message(conn_g, "impl_1", "assistant", "[]", created_timestamp=1795428600)
        conn_g.commit()
        conn_g.close()

        conn_l = llm_ledger.open_ledger_db(self.ledger_db)
        conn_l.execute(
            "INSERT INTO hourly (hour, attr_key, backend, model, n, input, output, cache_read, cache_write, cost_usd) "
            "VALUES (?, ?, 'vertex', ?, 1, 100, 100, 0, 0, 3.5)",
            (sdd_telemetry.iso_week_start_ms("2026-W48") + 3600_000, "goose:root_1", "gemini-3.8-flash"),
        )
        conn_l.commit()
        conn_l.close()

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def test_iso_week_start_ms_normal_and_boundaries(self) -> None:
        self.assertEqual(
            sdd_telemetry.iso_week_start_ms("2026-W48"),
            int(datetime.datetime(2026, 11, 23, 0, 0, 0, tzinfo=datetime.timezone.utc).timestamp() * 1000),
        )
        # Year-boundary ISO weeks whose Mondays fall in the preceding calendar year
        self.assertEqual(
            sdd_telemetry.iso_week_start_ms("2026-W01"),
            int(datetime.datetime(2025, 12, 29, 0, 0, 0, tzinfo=datetime.timezone.utc).timestamp() * 1000),
        )
        self.assertEqual(
            sdd_telemetry.iso_week_start_ms("2020-W53"),
            int(datetime.datetime(2020, 12, 28, 0, 0, 0, tzinfo=datetime.timezone.utc).timestamp() * 1000),
        )
        self.assertEqual(sdd_telemetry.iso_week_from_ms(sdd_telemetry.iso_week_start_ms("2026-W01")), "2026-W01")
        self.assertEqual(sdd_telemetry.iso_week_from_ms(sdd_telemetry.iso_week_start_ms("2020-W53")), "2020-W53")
        with self.assertRaises(ValueError):
            sdd_telemetry.iso_week_start_ms("not-a-week")

    def test_sync_populates_and_is_idempotent_outside_lock(self) -> None:
        lock_events: list[str] = []

        class TrackingLock:
            def __init__(self, _db_path: str, timeout_s: float | None = None) -> None:
                assert timeout_s == 60.0, f"expected timeout_s=60.0, got {timeout_s}"

            def __enter__(self) -> TrackingLock:
                lock_events.append("enter")
                return self

            def __exit__(self, *args: object) -> None:
                lock_events.append("exit")

        orig_compute = sdd_telemetry.compute_sdd_telemetry
        compute_saw_lock: list[bool] = []

        def wrapped_compute(*args: object, **kwargs: object) -> dict:
            compute_saw_lock.append(lock_events == ["enter"])
            return orig_compute(*args, **kwargs)  # type: ignore[arg-type]

        sdd_telemetry.compute_sdd_telemetry = wrapped_compute  # type: ignore[assignment]
        try:
            res1 = sdd_telemetry.sync_sdd_telemetry(
                db_path=self.ledger_db,
                open_ledger_db_fn=llm_ledger.open_ledger_db,
                lock_cls=TrackingLock,
                goose_db=self.goose_db,
                since="2026-11-23",
            )
            self.assertEqual(res1, {"weeks_upserted": 1, "since": "2026-11-23"})
            self.assertEqual(compute_saw_lock, [False])
            self.assertEqual(lock_events, ["enter", "exit"])

            # Mutate goose DB and re-sync: row is updated in place without duplicating
            conn_g = sqlite3.connect(self.goose_db)
            _add_session(conn_g, "root_2", "2026-11-24T10:00:00Z")
            _add_message(conn_g, "root_2", "assistant", "[]")
            conn_g.commit()
            conn_g.close()

            res2 = sdd_telemetry.sync_sdd_telemetry(
                db_path=self.ledger_db,
                open_ledger_db_fn=llm_ledger.open_ledger_db,
                lock_cls=TrackingLock,
                goose_db=self.goose_db,
                since="2026-11-23",
            )
            self.assertEqual(res2, {"weeks_upserted": 1, "since": "2026-11-23"})
        finally:
            sdd_telemetry.compute_sdd_telemetry = orig_compute  # type: ignore[assignment]

        conn = sqlite3.connect(self.ledger_db)
        try:
            rows = conn.execute(
                "SELECT week, week_start_ms, goose_active, pr_sessions, impl_and_pr, "
                "impl_runs, impl_median_asst_msgs, impl_median_duration_s, flash_usd "
                "FROM sdd_weekly"
            ).fetchall()
        finally:
            conn.close()

        self.assertEqual(len(rows), 1)
        self.assertEqual(
            rows[0],
            (
                "2026-W48",
                sdd_telemetry.iso_week_start_ms("2026-W48"),
                2,
                1,
                1,
                1,
                2.0,
                300.0,
                3.5,
            ),
        )

    def test_sync_missing_goose_db_returns_zero_without_failing(self) -> None:
        fresh_ledger = os.path.join(self.tmp.name, "fresh.db")
        res = sdd_telemetry.sync_sdd_telemetry(
            db_path=fresh_ledger,
            open_ledger_db_fn=llm_ledger.open_ledger_db,
            lock_cls=llm_ledger.LedgerLock,
            goose_db=os.path.join(self.tmp.name, "does-not-exist.db"),
            since="2026-11-23",
        )
        self.assertEqual(res, {"weeks_upserted": 0, "since": "2026-11-23"})

    def test_sync_fresh_host_without_ledger_db(self) -> None:
        fresh_ledger = os.path.join(self.tmp.name, "fresh_ledger.db")
        self.assertFalse(os.path.exists(fresh_ledger))
        res = sdd_telemetry.sync_sdd_telemetry(
            db_path=fresh_ledger,
            open_ledger_db_fn=llm_ledger.open_ledger_db,
            lock_cls=llm_ledger.LedgerLock,
            goose_db=self.goose_db,
            since="2026-11-23",
        )
        self.assertEqual(res, {"weeks_upserted": 1, "since": "2026-11-23"})
        self.assertTrue(os.path.exists(fresh_ledger))

        conn = sqlite3.connect(fresh_ledger)
        try:
            row = conn.execute(
                "SELECT week, goose_active, oc_sessions, goose_sessions, flash_usd FROM sdd_weekly"
            ).fetchone()
        finally:
            conn.close()
        self.assertEqual(row, ("2026-W48", 1, None, None, None))

    def test_sync_existing_unreadable_ledger_raises_without_overwriting(self) -> None:
        # First populate sdd_weekly cleanly
        sdd_telemetry.sync_sdd_telemetry(
            db_path=self.ledger_db,
            open_ledger_db_fn=llm_ledger.open_ledger_db,
            lock_cls=llm_ledger.LedgerLock,
            goose_db=self.goose_db,
            since="2026-11-23",
        )
        conn = sqlite3.connect(self.ledger_db)
        try:
            before_rows = conn.execute(
                "SELECT week, oc_sessions, goose_sessions, flash_usd FROM sdd_weekly"
            ).fetchall()
            # Drop the hourly table so reading the existing ledger DB fails transiently/returns ledger_available=False
            conn.execute("DROP TABLE hourly")
            conn.commit()
        finally:
            conn.close()

        self.assertEqual(before_rows, [("2026-W48", 0, 1, 3.5)])

        with self.assertRaisesRegex(RuntimeError, "refusing to overwrite sdd_weekly with NULL ledger columns"):
            sdd_telemetry.sync_sdd_telemetry(
                db_path=self.ledger_db,
                open_ledger_db_fn=llm_ledger.open_ledger_db,
                lock_cls=llm_ledger.LedgerLock,
                goose_db=self.goose_db,
                since="2026-11-23",
            )

        conn = sqlite3.connect(self.ledger_db)
        try:
            after_rows = conn.execute(
                "SELECT week, oc_sessions, goose_sessions, flash_usd FROM sdd_weekly"
            ).fetchall()
        finally:
            conn.close()
        self.assertEqual(after_rows, before_rows)

    def test_cli_sync_sdd_telemetry_end_to_end(self) -> None:
        buf_out = io.StringIO()
        buf_err = io.StringIO()
        with contextlib.redirect_stdout(buf_out), contextlib.redirect_stderr(buf_err):
            rc = llm_ledger.main([
                "sync-sdd-telemetry",
                "--db", self.ledger_db,
                "--goose-db", self.goose_db,
                "--since", "2026-11-23",
                "--weeks", "4",
            ])
        self.assertEqual(rc, 0, msg=buf_err.getvalue())
        self.assertIn("sync-sdd-telemetry weeks_upserted=1 since=2026-11-23", buf_out.getvalue())

        conn = sqlite3.connect(self.ledger_db)
        try:
            cnt = conn.execute("SELECT COUNT(*) FROM sdd_weekly").fetchone()[0]
        finally:
            conn.close()
        self.assertEqual(cnt, 1)

    def test_cli_sync_sdd_telemetry_invalid_since_exits_1(self) -> None:
        buf_out = io.StringIO()
        buf_err = io.StringIO()
        with contextlib.redirect_stdout(buf_out), contextlib.redirect_stderr(buf_err):
            rc = llm_ledger.main([
                "sync-sdd-telemetry",
                "--db", self.ledger_db,
                "--goose-db", self.goose_db,
                "--since", "not-a-date",
            ])
        self.assertEqual(rc, 1)
        self.assertIn("sync-sdd-telemetry failed", buf_err.getvalue())


if __name__ == "__main__":
    unittest.main()
