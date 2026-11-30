"""Tool-call output byte, spill-file re-read, and polling-loop telemetry ingest.

Scans local goose (`sessions.db`) and opencode (`opencode.db`) session databases
incrementally (by session `updated_at` / `time_updated` watermark) and writes
per-session-hour tool metrics and repeated polling streaks into `ledger.db`.

Design constraints:
- Measure ACTUAL UTF-8 text output bytes (exclude goose `structuredContent` JSON
  duplication) so truncation-knee decisions reflect real prompt-token weight.
- Do all source DB reads outside `LedgerLock` so the 5-minute `llm-ledger` +
  `quota-watch` critical path is never blocked.
- Replace rows per `(harness, session_id)` so in-flight sessions and
  spill-re-read / polling-streak spans across cursor boundaries stay exact and
  idempotent.
"""
from __future__ import annotations

import contextlib
import datetime
import json
import os
import re
import sqlite3
from collections import defaultdict
from typing import Any

import oc_tags

TOOL_TELEMETRY_SCHEMA_SQL = """
CREATE TABLE IF NOT EXISTS tool_session_hourly (
  hour INTEGER NOT NULL,
  harness TEXT NOT NULL,
  session_id TEXT NOT NULL,
  attr_key TEXT NOT NULL,
  tool TEXT NOT NULL,
  calls INTEGER NOT NULL,
  text_bytes INTEGER NOT NULL,
  over_10k INTEGER NOT NULL,
  over_16k INTEGER NOT NULL,
  over_24k INTEGER NOT NULL,
  over_32k INTEGER NOT NULL,
  over_50k INTEGER NOT NULL,
  max_bytes INTEGER NOT NULL,
  spills INTEGER NOT NULL,
  spill_rereads INTEGER NOT NULL,
  spill_reread_calls INTEGER NOT NULL,
  PRIMARY KEY (hour, harness, session_id, tool));
CREATE INDEX IF NOT EXISTS tool_session_hourly_session
  ON tool_session_hourly(harness, session_id);
CREATE INDEX IF NOT EXISTS tool_session_hourly_hour_tool
  ON tool_session_hourly(hour, tool);
CREATE INDEX IF NOT EXISTS tool_session_hourly_attr
  ON tool_session_hourly(attr_key, hour);

CREATE TABLE IF NOT EXISTS tool_polling_streaks (
  harness TEXT NOT NULL,
  session_id TEXT NOT NULL,
  attr_key TEXT NOT NULL,
  tool TEXT NOT NULL,
  command_norm TEXT NOT NULL,
  first_ts INTEGER NOT NULL,
  last_ts INTEGER NOT NULL,
  total_calls INTEGER NOT NULL,
  max_streak INTEGER NOT NULL,
  total_bytes INTEGER NOT NULL,
  PRIMARY KEY (harness, session_id, tool, command_norm));
CREATE INDEX IF NOT EXISTS tool_polling_streaks_last_ts
  ON tool_polling_streaks(last_ts);
CREATE INDEX IF NOT EXISTS tool_polling_streaks_attr
  ON tool_polling_streaks(attr_key, last_ts);
"""

# Matches goose developer/shell.rs ("Full output saved to /tmp/.tmpXYZ/stdout-0."),
# future ro-shell ("Full output saved to /tmp/ro-shell-.../output-0."),
# and opencode ("Full output saved to: /home/dev/.local/share/opencode/tool-output/tool_...").
SPILL_PATH_RE = re.compile(r"Full output saved to:?\s+(/[^\s\]\)'\"`]+)")

COMMAND_TOOLS = frozenset({"shell", "ro-shell__shell", "bash"})
OVERLAP_S = 300
HOUR_MS = 3_600_000
MAX_CMD_NORM_LEN = 200
POLL_MIN_TOTAL = 3
POLL_MIN_STREAK = 2


def normalize_command(cmd: str) -> str:
    """Collapse whitespace runs and cap length for polling-streak grouping."""
    return " ".join(cmd.strip().split())[:MAX_CMD_NORM_LEN]


def extract_spill_paths(text: str) -> list[str]:
    """Return deduplicated spill file paths referenced by a tool output notice."""
    if not text or "Full output saved to" not in text:
        return []
    seen: list[str] = []
    for raw in SPILL_PATH_RE.findall(text):
        cleaned = raw.rstrip(".,;:")
        if cleaned and cleaned not in seen:
            seen.append(cleaned)
    return seen


def _resolve_root(sid: str, parent_map: dict[str, str | None]) -> str:
    cur = sid
    visited = {cur}
    while True:
        parent = parent_map.get(cur)
        if not parent or parent in visited:
            return cur
        visited.add(parent)
        cur = parent


def _new_bucket() -> list[int]:
    # [calls, text_bytes, over_10k, over_16k, over_24k, over_32k, over_50k,
    #  max_bytes, spills, spill_rereads, spill_reread_calls]
    return [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]


def _record_call_bucket(bucket: list[int], size: int, is_spill: bool) -> None:
    bucket[0] += 1
    bucket[1] += size
    if size >= 10_000:
        bucket[2] += 1
    if size >= 16_384:
        bucket[3] += 1
    if size >= 24_576:
        bucket[4] += 1
    if size >= 32_768:
        bucket[5] += 1
    if size >= 50_000:
        bucket[6] += 1
    if size > bucket[7]:
        bucket[7] = size
    if is_spill:
        bucket[8] += 1


class _SessionAccumulator:
    """Accumulates hourly tool metrics, spill re-reads, and polling streaks for one session."""

    def __init__(self, harness: str, session_id: str, attr_key: str) -> None:
        self.harness = harness
        self.session_id = session_id
        self.attr_key = attr_key
        self.buckets: dict[tuple[int, str], list[int]] = {}
        # spill_path -> (event_id, spill_hour_ms, spill_tool)
        self._active_spills: dict[str, tuple[int, int, str]] = {}
        self._reread_events: set[int] = set()
        self._next_spill_eid = 0
        # polling tracker: (tool, command_norm) -> [first_ts, last_ts, total_calls, max_streak, total_bytes]
        self._polls: dict[tuple[str, str], list[int]] = {}
        self._prev_poll_key: tuple[str, str] | None = None
        self._cur_streak = 0

    def _bucket(self, hour_ms: int, tool: str) -> list[int]:
        key = (hour_ms, tool)
        b = self.buckets.get(key)
        if b is None:
            b = _new_bucket()
            self.buckets[key] = b
        return b

    def check_request_reread(self, args_serialized: str) -> None:
        """Check whether a subsequent tool request references any previously spilled file."""
        if not self._active_spills or not args_serialized:
            return
        matched: dict[int, tuple[int, str]] = {}
        for path, (eid, spill_hour, spill_tool) in self._active_spills.items():
            if path in args_serialized:
                matched[eid] = (spill_hour, spill_tool)
        for eid, (spill_hour, spill_tool) in matched.items():
            b = self._bucket(spill_hour, spill_tool)
            b[10] += 1  # spill_reread_calls
            if eid not in self._reread_events:
                self._reread_events.add(eid)
                b[9] += 1  # spill_rereads

    def record_completed_call(
        self,
        ts_ms: int,
        tool: str,
        text_output: str,
        command: str | None = None,
    ) -> None:
        hour_ms = (ts_ms // HOUR_MS) * HOUR_MS
        size = len(text_output.encode("utf-8")) if text_output else 0
        spill_paths = extract_spill_paths(text_output)
        b = self._bucket(hour_ms, tool)
        _record_call_bucket(b, size, is_spill=bool(spill_paths))

        if spill_paths:
            self._next_spill_eid += 1
            eid = self._next_spill_eid
            for p in spill_paths:
                self._active_spills[p] = (eid, hour_ms, tool)

        if tool in COMMAND_TOOLS and command:
            norm = normalize_command(command)
            if norm:
                pkey = (tool, norm)
                if pkey == self._prev_poll_key:
                    self._cur_streak += 1
                else:
                    self._prev_poll_key = pkey
                    self._cur_streak = 1
                pstat = self._polls.get(pkey)
                if pstat is None:
                    self._polls[pkey] = [ts_ms, ts_ms, 1, self._cur_streak, size]
                else:
                    if ts_ms < pstat[0]:
                        pstat[0] = ts_ms
                    if ts_ms > pstat[1]:
                        pstat[1] = ts_ms
                    pstat[2] += 1
                    if self._cur_streak > pstat[3]:
                        pstat[3] = self._cur_streak
                    pstat[4] += size
                return

        # Non-command tool call breaks consecutive polling streak.
        self._prev_poll_key = None
        self._cur_streak = 0

    def hourly_rows(self, min_hour_ms: int | None = None) -> list[tuple[Any, ...]]:
        rows: list[tuple[Any, ...]] = []
        for (hour_ms, tool), b in self.buckets.items():
            if min_hour_ms is not None and hour_ms < min_hour_ms:
                continue
            rows.append((
                hour_ms,
                self.harness,
                self.session_id,
                self.attr_key,
                tool,
                b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10],
            ))
        return rows

    def polling_rows(self, min_last_ts_ms: int | None = None) -> list[tuple[Any, ...]]:
        rows: list[tuple[Any, ...]] = []
        for (tool, cmd_norm), p in self._polls.items():
            if min_last_ts_ms is not None and p[1] < min_last_ts_ms:
                continue
            if p[2] >= POLL_MIN_TOTAL or p[3] >= POLL_MIN_STREAK:
                rows.append((
                    self.harness,
                    self.session_id,
                    self.attr_key,
                    tool,
                    cmd_norm,
                    p[0], p[1], p[2], p[3], p[4],
                ))
        return rows


def _extract_goose_text(tool_result: dict[str, Any]) -> str:
    """Extract only actual text content from a goose toolResponse (excluding structuredContent)."""
    val = tool_result.get("value")
    if not isinstance(val, dict):
        return ""
    content = val.get("content")
    if not isinstance(content, list):
        return ""
    parts: list[str] = []
    for item in content:
        if isinstance(item, dict) and item.get("type") == "text":
            txt = item.get("text")
            if isinstance(txt, str):
                parts.append(txt)
    return "".join(parts)


def scan_goose_sessions(
    goose_db_path: str,
    since_s: int,
    min_ts_ms: int | None = None,
) -> tuple[list[str], list[tuple[Any, ...]], list[tuple[Any, ...]], int | None]:
    """Scan goose sessions updated at or after `since_s` (epoch seconds).

    Returns (scanned_session_ids, hourly_rows, polling_rows, max_updated_s).
    """
    if not goose_db_path or not os.path.exists(goose_db_path):
        return [], [], [], None

    since_str = datetime.datetime.fromtimestamp(
        max(0, since_s), tz=datetime.timezone.utc
    ).strftime("%Y-%m-%d %H:%M:%S")

    conn = oc_tags.connect_ro(goose_db_path)
    try:
        parent_map: dict[str, str | None] = dict(
            conn.execute("SELECT id, parent_session_id FROM sessions").fetchall()
        )
        session_rows = conn.execute(
            "SELECT id, updated_at FROM sessions WHERE updated_at >= ? ORDER BY updated_at ASC",
            (since_str,),
        ).fetchall()
        if not session_rows:
            return [], [], [], None

        scanned_sids: list[str] = []
        hourly_rows: list[tuple[Any, ...]] = []
        polling_rows: list[tuple[Any, ...]] = []
        max_updated_s: int | None = None

        for sid, updated_at in session_rows:
            scanned_sids.append(sid)
            if isinstance(updated_at, str) and updated_at:
                try:
                    dt = datetime.datetime.fromisoformat(updated_at.replace("Z", "+00:00"))
                    if dt.tzinfo is None:
                        dt = dt.replace(tzinfo=datetime.timezone.utc)
                    u_s = int(dt.timestamp())
                    if max_updated_s is None or u_s > max_updated_s:
                        max_updated_s = u_s
                except ValueError:
                    pass

            root_sid = _resolve_root(sid, parent_map)
            acc = _SessionAccumulator("goose", sid, f"goose:{root_sid}")
            # call_id -> (tool_name, command_or_none)
            pending_calls: dict[str, tuple[str, str | None]] = {}

            for ts_s, cj in conn.execute(
                "SELECT created_timestamp, content_json FROM messages "
                "WHERE session_id = ? ORDER BY created_timestamp ASC, id ASC",
                (sid,),
            ):
                if not cj or ("toolRequest" not in cj and "toolResponse" not in cj):
                    continue
                try:
                    items = json.loads(cj)
                except (ValueError, TypeError):
                    continue
                if not isinstance(items, list):
                    continue

                ts_ms = int(ts_s) * 1000
                for it in items:
                    if not isinstance(it, dict):
                        continue
                    itype = it.get("type")
                    if itype == "toolRequest":
                        cid = it.get("id")
                        tc = it.get("toolCall")
                        val = tc.get("value") if isinstance(tc, dict) else None
                        if not isinstance(val, dict):
                            continue
                        tool_name = val.get("name") or ""
                        args = val.get("arguments")
                        cmd: str | None = None
                        if isinstance(args, dict):
                            raw_cmd = args.get("command")
                            if isinstance(raw_cmd, str):
                                cmd = raw_cmd
                            if acc._active_spills:
                                acc.check_request_reread(json.dumps(args))
                        if isinstance(cid, str):
                            pending_calls[cid] = (tool_name, cmd)
                    elif itype == "toolResponse":
                        cid = it.get("id")
                        tool_name, cmd = pending_calls.get(cid, ("unknown", None)) if isinstance(cid, str) else ("unknown", None)
                        tr = it.get("toolResult")
                        text_out = _extract_goose_text(tr) if isinstance(tr, dict) else ""
                        acc.record_completed_call(ts_ms, tool_name, text_out, command=cmd)

            min_hour_ms = (min_ts_ms // HOUR_MS) * HOUR_MS if min_ts_ms is not None else None
            hourly_rows.extend(acc.hourly_rows(min_hour_ms=min_hour_ms))
            polling_rows.extend(acc.polling_rows(min_last_ts_ms=min_ts_ms))

        return scanned_sids, hourly_rows, polling_rows, max_updated_s
    finally:
        conn.close()


def scan_opencode_sessions(
    opencode_db_path: str,
    since_ms: int,
    min_ts_ms: int | None = None,
) -> tuple[list[str], list[tuple[Any, ...]], list[tuple[Any, ...]], int | None]:
    """Scan opencode sessions updated at or after `since_ms` (epoch ms).

    Returns (scanned_session_ids, hourly_rows, polling_rows, max_updated_ms).
    """
    if not opencode_db_path or not os.path.exists(opencode_db_path):
        return [], [], [], None

    conn = oc_tags.connect_ro(opencode_db_path)
    try:
        parent_map: dict[str, str | None] = dict(
            conn.execute("SELECT id, parent_id FROM session").fetchall()
        )
        session_rows = conn.execute(
            "SELECT id, time_updated FROM session WHERE time_updated >= ? ORDER BY time_updated ASC",
            (max(0, since_ms),),
        ).fetchall()
        if not session_rows:
            return [], [], [], None

        scanned_sids: list[str] = []
        hourly_rows: list[tuple[Any, ...]] = []
        polling_rows: list[tuple[Any, ...]] = []
        max_updated_ms: int | None = None

        for sid, time_updated in session_rows:
            scanned_sids.append(sid)
            if isinstance(time_updated, (int, float)):
                u_ms = int(time_updated)
                if max_updated_ms is None or u_ms > max_updated_ms:
                    max_updated_ms = u_ms

            root_sid = _resolve_root(sid, parent_map)
            acc = _SessionAccumulator("opencode", sid, root_sid)

            for tc_ms, data in conn.execute(
                "SELECT time_created, data FROM part WHERE session_id = ? ORDER BY time_created ASC, id ASC",
                (sid,),
            ):
                if not data or '"tool"' not in data:
                    continue
                try:
                    d = json.loads(data)
                except (ValueError, TypeError):
                    continue
                if not isinstance(d, dict) or d.get("type") != "tool":
                    continue
                state = d.get("state")
                if not isinstance(state, dict):
                    continue
                status = state.get("status")
                out = state.get("output")
                # Skip in-flight tool calls that have no completed output yet.
                if status not in ("completed", "error") and out is None:
                    continue

                tool_name = d.get("tool") or "unknown"
                inp = state.get("input")
                cmd: str | None = None
                if isinstance(inp, dict):
                    raw_cmd = inp.get("command")
                    if isinstance(raw_cmd, str):
                        cmd = raw_cmd
                    if acc._active_spills:
                        acc.check_request_reread(json.dumps(inp))

                text_out = out if isinstance(out, str) else ""
                ts_ms = int(tc_ms) if isinstance(tc_ms, (int, float)) else 0
                acc.record_completed_call(ts_ms, tool_name, text_out, command=cmd)

            min_hour_ms = (min_ts_ms // HOUR_MS) * HOUR_MS if min_ts_ms is not None else None
            hourly_rows.extend(acc.hourly_rows(min_hour_ms=min_hour_ms))
            polling_rows.extend(acc.polling_rows(min_last_ts_ms=min_ts_ms))

        return scanned_sids, hourly_rows, polling_rows, max_updated_ms
    finally:
        conn.close()


def sync_tool_telemetry(
    db_path: str,
    open_ledger_db_fn: Any,
    lock_cls: Any,
    goose_db: str | None = None,
    opencode_db: str | None = None,
    days: int = 14,
    now_ms: int | None = None,
    take_lock: bool = True,
) -> dict[str, int]:
    """Incrementally ingest goose and opencode tool-call & polling telemetry into `ledger.db`."""
    now_s = int(now_ms // 1000) if now_ms is not None else int(datetime.datetime.now(datetime.timezone.utc).timestamp())
    now_ms_eff = now_ms if now_ms is not None else now_s * 1000
    backfill_since_s = max(0, now_s - days * 86400)
    backfill_since_ms = backfill_since_s * 1000

    actual_goose_db = goose_db if goose_db is not None else oc_tags.DEFAULT_GOOSE_DB
    actual_opencode_db = opencode_db if opencode_db is not None else oc_tags.DEFAULT_OPENCODE_DB

    # Step 1: read cursors under a brief lock.
    lock_ctx: Any = lock_cls(db_path, timeout_s=60.0) if take_lock else contextlib.nullcontext()
    with lock_ctx:
        conn = open_ledger_db_fn(db_path)
        try:
            state = dict(conn.execute("SELECT key, value FROM ingest_state").fetchall())
            has_goose = conn.execute(
                "SELECT 1 FROM tool_session_hourly WHERE harness = 'goose' LIMIT 1"
            ).fetchone() is not None
            has_opencode = conn.execute(
                "SELECT 1 FROM tool_session_hourly WHERE harness = 'opencode' LIMIT 1"
            ).fetchone() is not None
        finally:
            conn.close()

    goose_since_s = backfill_since_s
    if has_goose and "tool_telemetry_goose_cursor_s" in state:
        try:
            goose_since_s = max(0, int(state["tool_telemetry_goose_cursor_s"]) - OVERLAP_S)
        except ValueError:
            pass

    opencode_since_ms = backfill_since_ms
    if has_opencode and "tool_telemetry_opencode_cursor_ms" in state:
        try:
            opencode_since_ms = max(0, int(state["tool_telemetry_opencode_cursor_ms"]) - OVERLAP_S * 1000)
        except ValueError:
            pass

    floor_ms = backfill_since_ms
    if "tool_telemetry_floor_ms" in state:
        try:
            floor_ms = int(state["tool_telemetry_floor_ms"])
        except ValueError:
            pass

    # Step 2: scan source DBs outside the ledger write lock.
    g_sids, g_hourly, g_polls, g_max_s = scan_goose_sessions(
        actual_goose_db, goose_since_s, min_ts_ms=floor_ms
    )
    o_sids, o_hourly, o_polls, o_max_ms = scan_opencode_sessions(
        actual_opencode_db, opencode_since_ms, min_ts_ms=floor_ms
    )

    # Step 3: atomically replace scanned sessions' rows and advance cursors.
    lock_ctx = lock_cls(db_path, timeout_s=60.0) if take_lock else contextlib.nullcontext()
    with lock_ctx:
        conn = open_ledger_db_fn(db_path)
        try:
            with conn:
                if g_sids:
                    conn.executemany(
                        "DELETE FROM tool_session_hourly WHERE harness = 'goose' AND session_id = ?",
                        [(s,) for s in g_sids],
                    )
                    conn.executemany(
                        "DELETE FROM tool_polling_streaks WHERE harness = 'goose' AND session_id = ?",
                        [(s,) for s in g_sids],
                    )
                if o_sids:
                    conn.executemany(
                        "DELETE FROM tool_session_hourly WHERE harness = 'opencode' AND session_id = ?",
                        [(s,) for s in o_sids],
                    )
                    conn.executemany(
                        "DELETE FROM tool_polling_streaks WHERE harness = 'opencode' AND session_id = ?",
                        [(s,) for s in o_sids],
                    )

                all_hourly = g_hourly + o_hourly
                all_polls = g_polls + o_polls
                if all_hourly:
                    conn.executemany(
                        "INSERT INTO tool_session_hourly "
                        "(hour, harness, session_id, attr_key, tool, calls, text_bytes, "
                        "over_10k, over_16k, over_24k, over_32k, over_50k, max_bytes, "
                        "spills, spill_rereads, spill_reread_calls) "
                        "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
                        all_hourly,
                    )
                if all_polls:
                    conn.executemany(
                        "INSERT INTO tool_polling_streaks "
                        "(harness, session_id, attr_key, tool, command_norm, "
                        "first_ts, last_ts, total_calls, max_streak, total_bytes) "
                        "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
                        all_polls,
                    )

                if "tool_telemetry_floor_ms" not in state:
                    conn.execute(
                        "INSERT OR REPLACE INTO ingest_state (key, value) VALUES (?, ?)",
                        ("tool_telemetry_floor_ms", str(floor_ms)),
                    )

                if g_max_s is not None:
                    prev_g = int(state.get("tool_telemetry_goose_cursor_s", "0") or "0")
                    conn.execute(
                        "INSERT OR REPLACE INTO ingest_state (key, value) VALUES (?, ?)",
                        ("tool_telemetry_goose_cursor_s", str(max(prev_g, g_max_s))),
                    )
                elif actual_goose_db and os.path.exists(actual_goose_db):
                    prev_g = int(state.get("tool_telemetry_goose_cursor_s", "0") or "0")
                    conn.execute(
                        "INSERT OR REPLACE INTO ingest_state (key, value) VALUES (?, ?)",
                        ("tool_telemetry_goose_cursor_s", str(max(prev_g, now_s))),
                    )

                if o_max_ms is not None:
                    prev_o = int(state.get("tool_telemetry_opencode_cursor_ms", "0") or "0")
                    conn.execute(
                        "INSERT OR REPLACE INTO ingest_state (key, value) VALUES (?, ?)",
                        ("tool_telemetry_opencode_cursor_ms", str(max(prev_o, o_max_ms))),
                    )
                elif actual_opencode_db and os.path.exists(actual_opencode_db):
                    prev_o = int(state.get("tool_telemetry_opencode_cursor_ms", "0") or "0")
                    conn.execute(
                        "INSERT OR REPLACE INTO ingest_state (key, value) VALUES (?, ?)",
                        ("tool_telemetry_opencode_cursor_ms", str(max(prev_o, now_ms_eff))),
                    )
        finally:
            conn.close()

    return {
        "goose_sessions": len(g_sids),
        "opencode_sessions": len(o_sids),
        "hourly_rows": len(g_hourly) + len(o_hourly),
        "polling_rows": len(g_polls) + len(o_polls),
    }
