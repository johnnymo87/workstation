#!/usr/bin/env python3
"""Unit tests for tool_telemetry.py (bead eng-agent-platform-689y.1)."""
from __future__ import annotations

import datetime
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
import tool_telemetry


def _create_goose_db(path: str) -> sqlite3.Connection:
    conn = sqlite3.connect(path)
    conn.executescript(
        """
        CREATE TABLE sessions (
            id TEXT PRIMARY KEY,
            updated_at TIMESTAMP NOT NULL,
            parent_session_id TEXT
        );
        CREATE TABLE messages (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            session_id TEXT NOT NULL,
            role TEXT NOT NULL,
            content_json TEXT NOT NULL,
            created_timestamp INTEGER NOT NULL
        );
        """
    )
    return conn


def _create_opencode_db(path: str) -> sqlite3.Connection:
    conn = sqlite3.connect(path)
    conn.executescript(
        """
        CREATE TABLE session (
            id TEXT PRIMARY KEY,
            parent_id TEXT,
            time_created INTEGER NOT NULL,
            time_updated INTEGER NOT NULL
        );
        CREATE TABLE part (
            id TEXT PRIMARY KEY,
            message_id TEXT NOT NULL,
            session_id TEXT NOT NULL,
            time_created INTEGER NOT NULL,
            time_updated INTEGER NOT NULL,
            data TEXT NOT NULL
        );
        """
    )
    return conn


def _goose_req(call_id: str, name: str, arguments: dict) -> dict:
    return {
        "type": "toolRequest",
        "id": call_id,
        "toolCall": {"status": "success", "value": {"name": name, "arguments": arguments}},
    }


def _goose_resp(call_id: str, text: str, structured: dict | None = None) -> dict:
    val: dict = {"content": [{"type": "text", "text": text}]}
    if structured is not None:
        val["structuredContent"] = structured
    return {
        "type": "toolResponse",
        "id": call_id,
        "toolResult": {"status": "success", "value": val},
    }


class TestToolTelemetryHelpers(unittest.TestCase):
    def test_normalize_command_collapses_whitespace_and_truncates(self) -> None:
        self.assertEqual(
            tool_telemetry.normalize_command("  gh   run\n\tview   12345  "),
            "gh run view 12345",
        )
        long_cmd = "echo " + ("a" * 300)
        norm = tool_telemetry.normalize_command(long_cmd)
        self.assertEqual(len(norm), tool_telemetry.MAX_CMD_NORM_LEN)

    def test_extract_spill_paths_all_harnesses(self) -> None:
        goose_txt = (
            "[Output exceeded 50000 byte limit (57323 bytes total). "
            "Full output saved to /tmp/.tmpyofAZe/stdout-0. Read it...]\n"
            "[Output exceeded 50000 byte limit (57323 bytes total). "
            "Full output saved to /tmp/.tmpyofAZe/output-0. Read it...]"
        )
        self.assertEqual(
            tool_telemetry.extract_spill_paths(goose_txt),
            ["/tmp/.tmpyofAZe/stdout-0", "/tmp/.tmpyofAZe/output-0"],
        )

        ro_txt = "[ro-shell: truncated. Full output saved to /tmp/ro-shell-abc123/output-0.]"
        self.assertEqual(
            tool_telemetry.extract_spill_paths(ro_txt),
            ["/tmp/ro-shell-abc123/output-0"],
        )

        oc_txt = (
            "Full output saved to: /home/dev/.local/share/opencode/tool-output/tool_xyz123\n"
            "Use Read with offset/limit."
        )
        self.assertEqual(
            tool_telemetry.extract_spill_paths(oc_txt),
            ["/home/dev/.local/share/opencode/tool-output/tool_xyz123"],
        )

        self.assertEqual(tool_telemetry.extract_spill_paths("ordinary output"), [])


class TestToolTelemetryIngest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.ledger_db = os.path.join(self.tmp.name, "ledger.db")
        self.goose_db = os.path.join(self.tmp.name, "goose.db")
        self.opencode_db = os.path.join(self.tmp.name, "opencode.db")
        # Fixed reference time: 2026-11-30 12:00:00 UTC
        self.now_s = int(datetime.datetime(2026, 11, 30, 12, 0, 0, tzinfo=datetime.timezone.utc).timestamp())
        self.now_ms = self.now_s * 1000
        self.t_call = self.now_s - 3600  # 11:00:00 UTC
        self.hour_ms = (self.t_call * 1000 // 3_600_000) * 3_600_000

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def test_goose_excludes_structured_content_and_counts_utf8_bytes(self) -> None:
        g = _create_goose_db(self.goose_db)
        g.execute("INSERT INTO sessions VALUES ('20261130_1', '2026-11-30 11:30:00', NULL)")
        # 5 bytes ASCII + 4 bytes emoji = 9 UTF-8 bytes; huge structuredContent must be ignored
        g.execute(
            "INSERT INTO messages (session_id, role, content_json, created_timestamp) VALUES (?, 'assistant', ?, ?)",
            ("20261130_1", json.dumps([_goose_req("c1", "shell", {"command": "echo hi"})]), self.t_call),
        )
        g.execute(
            "INSERT INTO messages (session_id, role, content_json, created_timestamp) VALUES (?, 'user', ?, ?)",
            (
                "20261130_1",
                json.dumps([_goose_resp("c1", "hello\U0001f680", structured={"stdout": "X" * 80_000})]),
                self.t_call + 1,
            ),
        )
        g.commit()
        g.close()

        res = tool_telemetry.sync_tool_telemetry(
            db_path=self.ledger_db,
            open_ledger_db_fn=llm_ledger.open_ledger_db,
            lock_cls=llm_ledger.LedgerLock,
            goose_db=self.goose_db,
            opencode_db=self.opencode_db,  # missing -> skipped cleanly
            now_ms=self.now_ms,
        )
        self.assertEqual(res["goose_sessions"], 1)
        self.assertEqual(res["opencode_sessions"], 0)

        conn = sqlite3.connect(self.ledger_db)
        row = conn.execute(
            "SELECT calls, text_bytes, over_10k, max_bytes, attr_key FROM tool_session_hourly"
        ).fetchone()
        conn.close()
        self.assertEqual(row, (1, 9, 0, 9, "goose:20261130_1"))

    def test_tail_bucket_thresholds_and_parent_attribution(self) -> None:
        g = _create_goose_db(self.goose_db)
        g.execute("INSERT INTO sessions VALUES ('20261130_root', '2026-11-30 11:00:00', NULL)")
        g.execute("INSERT INTO sessions VALUES ('20261130_child', '2026-11-30 11:30:00', '20261130_root')")
        sizes = [9_999, 10_000, 16_384, 24_576, 32_768, 50_000]
        for i, sz in enumerate(sizes):
            cid = f"c{i}"
            g.execute(
                "INSERT INTO messages (session_id, role, content_json, created_timestamp) VALUES (?, 'assistant', ?, ?)",
                ("20261130_child", json.dumps([_goose_req(cid, "ro-shell__shell", {"command": f"cmd {i}"})]), self.t_call + i * 2),
            )
            g.execute(
                "INSERT INTO messages (session_id, role, content_json, created_timestamp) VALUES (?, 'user', ?, ?)",
                ("20261130_child", json.dumps([_goose_resp(cid, "x" * sz)]), self.t_call + i * 2 + 1),
            )
        g.commit()
        g.close()

        tool_telemetry.sync_tool_telemetry(
            db_path=self.ledger_db,
            open_ledger_db_fn=llm_ledger.open_ledger_db,
            lock_cls=llm_ledger.LedgerLock,
            goose_db=self.goose_db,
            opencode_db=self.opencode_db,
            now_ms=self.now_ms,
        )
        conn = sqlite3.connect(self.ledger_db)
        row = conn.execute(
            "SELECT attr_key, tool, calls, text_bytes, over_10k, over_16k, over_24k, over_32k, over_50k, max_bytes "
            "FROM tool_session_hourly WHERE session_id = '20261130_child'"
        ).fetchone()
        conn.close()
        self.assertEqual(
            row,
            ("goose:20261130_root", "ro-shell__shell", 6, sum(sizes), 5, 4, 3, 2, 1, 50_000),
        )

    def test_goose_spill_and_reread_tracking(self) -> None:
        g = _create_goose_db(self.goose_db)
        g.execute("INSERT INTO sessions VALUES ('20261130_s', '2026-11-30 11:30:00', NULL)")
        msgs = [
            # Spill 1 (read twice via stdout-0 and output-0 -> spills=1, spill_rereads=1, spill_reread_calls=2)
            ("assistant", [_goose_req("c1", "shell", {"command": "pytest"})], self.t_call),
            (
                "user",
                [
                    _goose_resp(
                        "c1",
                        "[Output exceeded 50000 byte limit. Full output saved to /tmp/.tmpAAA/stdout-0.]\n"
                        "[Output exceeded 50000 byte limit. Full output saved to /tmp/.tmpAAA/output-0.]",
                    )
                ],
                self.t_call + 1,
            ),
            ("assistant", [_goose_req("c2", "shell", {"command": "head -n 50 /tmp/.tmpAAA/stdout-0"})], self.t_call + 2),
            ("user", [_goose_resp("c2", "line1\nline2")], self.t_call + 3),
            ("assistant", [_goose_req("c3", "shell", {"command": "tail -n 50 /tmp/.tmpAAA/output-0"})], self.t_call + 4),
            ("user", [_goose_resp("c3", "lastline")], self.t_call + 5),
            # Spill 2 (never re-read -> spills+=1, spill_rereads unchanged)
            ("assistant", [_goose_req("c4", "shell", {"command": "bazel test"})], self.t_call + 6),
            ("user", [_goose_resp("c4", "Full output saved to /tmp/.tmpBBB/stdout-0.")], self.t_call + 7),
        ]
        for role, items, ts in msgs:
            g.execute(
                "INSERT INTO messages (session_id, role, content_json, created_timestamp) VALUES ('20261130_s', ?, ?, ?)",
                (role, json.dumps(items), ts),
            )
        g.commit()
        g.close()

        tool_telemetry.sync_tool_telemetry(
            db_path=self.ledger_db,
            open_ledger_db_fn=llm_ledger.open_ledger_db,
            lock_cls=llm_ledger.LedgerLock,
            goose_db=self.goose_db,
            opencode_db=self.opencode_db,
            now_ms=self.now_ms,
        )
        conn = sqlite3.connect(self.ledger_db)
        row = conn.execute(
            "SELECT calls, spills, spill_rereads, spill_reread_calls FROM tool_session_hourly"
        ).fetchone()
        conn.close()
        self.assertEqual(row, (4, 2, 1, 2))

    def test_opencode_ingest_spill_reread_and_pending_skip(self) -> None:
        o = _create_opencode_db(self.opencode_db)
        t_ms = self.t_call * 1000
        o.execute("INSERT INTO session VALUES ('ses_root', NULL, ?, ?)", (t_ms, t_ms + 5000))
        o.execute("INSERT INTO session VALUES ('ses_child', 'ses_root', ?, ?)", (t_ms, t_ms + 5000))
        parts = [
            # Pending tool call with no output -> skipped
            ("p0", "m0", "ses_child", t_ms, t_ms, json.dumps({"type": "tool", "tool": "bash", "state": {"status": "running", "input": {"command": "sleep 10"}}})),
            # Completed bash tool that spills
            (
                "p1", "m1", "ses_child", t_ms + 1000, t_ms + 1000,
                json.dumps({
                    "type": "tool",
                    "tool": "bash",
                    "state": {
                        "status": "completed",
                        "input": {"command": "rg foo"},
                        "output": "Full output saved to: /home/dev/.local/share/opencode/tool-output/tool_123\nUse read.",
                    },
                }),
            ),
            # Read tool that re-reads the spill file
            (
                "p2", "m2", "ses_child", t_ms + 2000, t_ms + 2000,
                json.dumps({
                    "type": "tool",
                    "tool": "read",
                    "state": {
                        "status": "completed",
                        "input": {"filePath": "/home/dev/.local/share/opencode/tool-output/tool_123", "offset": 1},
                        "output": "snippet",
                    },
                }),
            ),
        ]
        o.executemany("INSERT INTO part VALUES (?, ?, ?, ?, ?, ?)", parts)
        o.commit()
        o.close()

        res = tool_telemetry.sync_tool_telemetry(
            db_path=self.ledger_db,
            open_ledger_db_fn=llm_ledger.open_ledger_db,
            lock_cls=llm_ledger.LedgerLock,
            goose_db=self.goose_db,
            opencode_db=self.opencode_db,
            now_ms=self.now_ms,
        )
        self.assertEqual(res["opencode_sessions"], 2)

        conn = sqlite3.connect(self.ledger_db)
        rows = conn.execute(
            "SELECT attr_key, tool, calls, spills, spill_rereads, spill_reread_calls "
            "FROM tool_session_hourly ORDER BY tool"
        ).fetchall()
        conn.close()
        self.assertEqual(
            rows,
            [
                ("ses_root", "bash", 1, 1, 1, 1),
                ("ses_root", "read", 1, 0, 0, 0),
            ],
        )

    def test_polling_streak_detection(self) -> None:
        g = _create_goose_db(self.goose_db)
        g.execute("INSERT INTO sessions VALUES ('20261130_poll', '2026-11-30 11:30:00', NULL)")
        # 3 consecutive `sleep 60`, then 3 interleaved `gh run view 42` + `sleep 10`, plus 1 one-off `ls`
        cmds = [
            "sleep 60",
            "sleep   60",
            "sleep 60",
            "gh run view 42",
            "sleep 10",
            "gh run view 42",
            "sleep 10",
            "gh run view 42",
            "ls -la",
        ]
        for i, cmd in enumerate(cmds):
            cid = f"c{i}"
            g.execute(
                "INSERT INTO messages (session_id, role, content_json, created_timestamp) VALUES ('20261130_poll', 'assistant', ?, ?)",
                (json.dumps([_goose_req(cid, "shell", {"command": cmd})]), self.t_call + i * 10),
            )
            g.execute(
                "INSERT INTO messages (session_id, role, content_json, created_timestamp) VALUES ('20261130_poll', 'user', ?, ?)",
                (json.dumps([_goose_resp(cid, "ok")]), self.t_call + i * 10 + 1),
            )
        g.commit()
        g.close()

        tool_telemetry.sync_tool_telemetry(
            db_path=self.ledger_db,
            open_ledger_db_fn=llm_ledger.open_ledger_db,
            lock_cls=llm_ledger.LedgerLock,
            goose_db=self.goose_db,
            opencode_db=self.opencode_db,
            now_ms=self.now_ms,
        )
        conn = sqlite3.connect(self.ledger_db)
        rows = conn.execute(
            "SELECT command_norm, total_calls, max_streak, total_bytes "
            "FROM tool_polling_streaks ORDER BY command_norm"
        ).fetchall()
        conn.close()
        # `sleep 10` (total=2, max_streak=1) and `ls -la` (total=1, max_streak=1) must be excluded
        self.assertEqual(
            rows,
            [
                ("gh run view 42", 3, 1, 6),
                ("sleep 60", 3, 3, 6),
            ],
        )

    def test_incremental_cursor_idempotency_and_session_update(self) -> None:
        g = _create_goose_db(self.goose_db)
        g.execute("INSERT INTO sessions VALUES ('20261130_inc', '2026-11-30 11:00:00', NULL)")
        g.execute(
            "INSERT INTO messages (session_id, role, content_json, created_timestamp) VALUES ('20261130_inc', 'assistant', ?, ?)",
            (json.dumps([_goose_req("c1", "shell", {"command": "echo 1"})]), self.t_call),
        )
        g.execute(
            "INSERT INTO messages (session_id, role, content_json, created_timestamp) VALUES ('20261130_inc', 'user', ?, ?)",
            (json.dumps([_goose_resp("c1", "1234")]), self.t_call + 1),
        )
        g.commit()

        # Run 1: initial backfill
        r1 = tool_telemetry.sync_tool_telemetry(
            db_path=self.ledger_db,
            open_ledger_db_fn=llm_ledger.open_ledger_db,
            lock_cls=llm_ledger.LedgerLock,
            goose_db=self.goose_db,
            opencode_db=self.opencode_db,
            now_ms=self.now_ms,
        )
        self.assertEqual(r1["goose_sessions"], 1)

        # Run 2: idempotent re-run (within overlap window)
        tool_telemetry.sync_tool_telemetry(
            db_path=self.ledger_db,
            open_ledger_db_fn=llm_ledger.open_ledger_db,
            lock_cls=llm_ledger.LedgerLock,
            goose_db=self.goose_db,
            opencode_db=self.opencode_db,
            now_ms=self.now_ms + 60_000,
        )
        conn = sqlite3.connect(self.ledger_db)
        self.assertEqual(
            conn.execute("SELECT calls, text_bytes FROM tool_session_hourly").fetchone(),
            (1, 4),
        )
        conn.close()

        # Append a second call to the same session and advance updated_at
        g.execute("UPDATE sessions SET updated_at = '2026-11-30 12:05:00' WHERE id = '20261130_inc'")
        g.execute(
            "INSERT INTO messages (session_id, role, content_json, created_timestamp) VALUES ('20261130_inc', 'assistant', ?, ?)",
            (json.dumps([_goose_req("c2", "shell", {"command": "echo 2"})]), self.t_call + 10),
        )
        g.execute(
            "INSERT INTO messages (session_id, role, content_json, created_timestamp) VALUES ('20261130_inc', 'user', ?, ?)",
            (json.dumps([_goose_resp("c2", "567890")]), self.t_call + 11),
        )
        g.commit()
        g.close()

        tool_telemetry.sync_tool_telemetry(
            db_path=self.ledger_db,
            open_ledger_db_fn=llm_ledger.open_ledger_db,
            lock_cls=llm_ledger.LedgerLock,
            goose_db=self.goose_db,
            opencode_db=self.opencode_db,
            now_ms=self.now_ms + 600_000,
        )
        conn = sqlite3.connect(self.ledger_db)
        self.assertEqual(
            conn.execute("SELECT calls, text_bytes FROM tool_session_hourly").fetchone(),
            (2, 10),
        )
        conn.close()

    def test_cli_sync_tool_telemetry_subcommand(self) -> None:
        g = _create_goose_db(self.goose_db)
        now_utc = datetime.datetime.now(datetime.timezone.utc)
        now_ts = int(now_utc.timestamp())
        g.execute(
            "INSERT INTO sessions VALUES ('20261130_cli', ?, NULL)",
            (now_utc.strftime("%Y-%m-%d %H:%M:%S"),),
        )
        g.execute(
            "INSERT INTO messages (session_id, role, content_json, created_timestamp) VALUES ('20261130_cli', 'assistant', ?, ?)",
            (json.dumps([_goose_req("c1", "shell", {"command": "date"})]), now_ts - 5),
        )
        g.execute(
            "INSERT INTO messages (session_id, role, content_json, created_timestamp) VALUES ('20261130_cli', 'user', ?, ?)",
            (json.dumps([_goose_resp("c1", "Mon Nov 30")]), now_ts - 4),
        )
        g.commit()
        g.close()

        rc = llm_ledger.main([
            "sync-tool-telemetry",
            "--db", self.ledger_db,
            "--goose-db", self.goose_db,
            "--opencode-db", self.opencode_db,
            "--days", "7",
        ])
        self.assertEqual(rc, 0)
        conn = sqlite3.connect(self.ledger_db)
        self.assertEqual(
            conn.execute("SELECT calls, text_bytes FROM tool_session_hourly").fetchone(),
            (1, 10),
        )
        conn.close()

    def test_floor_excludes_pre_backfill_tail_from_long_lived_session(self) -> None:
        g = _create_goose_db(self.goose_db)
        g.execute("INSERT INTO sessions VALUES ('20261130_long', '2026-11-30 11:30:00', NULL)")
        old_ts = self.now_s - 30 * 86400  # 30 days ago (before 14d backfill floor)
        # Old polling streak + old call
        for i in range(3):
            g.execute(
                "INSERT INTO messages (session_id, role, content_json, created_timestamp) VALUES ('20261130_long', 'assistant', ?, ?)",
                (json.dumps([_goose_req(f"old{i}", "shell", {"command": "sleep 60"})]), old_ts + i * 10),
            )
            g.execute(
                "INSERT INTO messages (session_id, role, content_json, created_timestamp) VALUES ('20261130_long', 'user', ?, ?)",
                (json.dumps([_goose_resp(f"old{i}", "old")]), old_ts + i * 10 + 1),
            )
        # Recent call inside 14d window
        g.execute(
            "INSERT INTO messages (session_id, role, content_json, created_timestamp) VALUES ('20261130_long', 'assistant', ?, ?)",
            (json.dumps([_goose_req("new1", "shell", {"command": "echo hi"})]), self.t_call),
        )
        g.execute(
            "INSERT INTO messages (session_id, role, content_json, created_timestamp) VALUES ('20261130_long', 'user', ?, ?)",
            (json.dumps([_goose_resp("new1", "hi")]), self.t_call + 1),
        )
        g.commit()
        g.close()

        tool_telemetry.sync_tool_telemetry(
            db_path=self.ledger_db,
            open_ledger_db_fn=llm_ledger.open_ledger_db,
            lock_cls=llm_ledger.LedgerLock,
            goose_db=self.goose_db,
            opencode_db=self.opencode_db,
            days=14,
            now_ms=self.now_ms,
        )
        conn = sqlite3.connect(self.ledger_db)
        hourly = conn.execute("SELECT hour, calls FROM tool_session_hourly").fetchall()
        polls = conn.execute("SELECT command_norm FROM tool_polling_streaks").fetchall()
        conn.close()
        self.assertEqual(hourly, [(self.hour_ms, 1)])
        self.assertEqual(polls, [])


if __name__ == "__main__":
    unittest.main()
