"""Weekly ISO-week SDD adoption, PR overlap, multi-commit tree, and implementer latency/volume telemetry.

Reads goose `sessions.db` and llm-ledger `ledger.db` strictly read-only (?mode=ro)
and computes weekly ISO-8601 UTC SDD metrics matching Part 2 and R4 of
2026-12-18-sdd-helium-and-adoption-design.md (private workstation-notes repo).
"""
from __future__ import annotations

import argparse
import datetime
import json
import os
import re
import sqlite3
import statistics
import sys
import time
import urllib.parse
from collections import defaultdict
from typing import Any

DEFAULT_GOOSE_DB = os.path.expanduser("~/.local/share/goose/sessions/sessions.db")
DEFAULT_LEDGER_DB = "/var/lib/llm-ledger/ledger.db"

SDD_TELEMETRY_SCHEMA_SQL = """
CREATE TABLE IF NOT EXISTS sdd_weekly (
  week TEXT NOT NULL PRIMARY KEY,
  week_start_ms INTEGER NOT NULL,
  oc_sessions INTEGER,
  goose_sessions INTEGER,
  goose_active INTEGER NOT NULL,
  pr_sessions INTEGER NOT NULL,
  multic_sessions INTEGER NOT NULL,
  plan_skill_sessions INTEGER NOT NULL,
  impl_and_pr INTEGER NOT NULL,
  spec_and_pr INTEGER NOT NULL,
  code_and_pr INTEGER NOT NULL,
  adv_and_pr INTEGER NOT NULL,
  sdd_and_pr INTEGER NOT NULL,
  sdd_and_multic INTEGER NOT NULL,
  sdd_pr_pct REAL,
  sdd_multic_pct REAL,
  adv_pr_pct REAL,
  impl_parents INTEGER NOT NULL,
  spec_parents INTEGER NOT NULL,
  spec_and_impl_parents INTEGER NOT NULL,
  spec_to_impl_parent_ratio REAL,
  impl_runs INTEGER NOT NULL,
  impl_median_asst_msgs REAL,
  impl_median_duration_s REAL,
  flash_usd REAL,
  updated_at INTEGER NOT NULL);
CREATE INDEX IF NOT EXISTS sdd_weekly_week_start ON sdd_weekly(week_start_ms);
"""


def _connect_ro(path: str) -> sqlite3.Connection:
    """Open a SQLite database strictly read-only using URI mode=ro."""
    abs_path = os.path.abspath(os.path.expanduser(path))
    quoted_path = urllib.parse.quote(abs_path, safe="/")
    uri = f"file:{quoted_path}?mode=ro"
    conn = sqlite3.connect(uri, uri=True)
    conn.execute("PRAGMA busy_timeout=30000")
    return conn


def iso_week_from_ts(ts_str: str) -> str:
    """Parse a timestamp string and return ISO-8601 UTC week 'YYYY-Www'.

    Converts timezone-aware timestamps to UTC; treats naive timestamps as UTC.
    """
    dt = datetime.datetime.fromisoformat(ts_str.replace("Z", "+00:00"))
    if dt.tzinfo is not None:
        dt = dt.astimezone(datetime.timezone.utc)
    else:
        dt = dt.replace(tzinfo=datetime.timezone.utc)
    y, w, _ = dt.isocalendar()
    return f"{y}-W{w:02d}"


def iso_week_from_ms(ms: int) -> str:
    """Convert epoch milliseconds to ISO-8601 UTC week 'YYYY-Www'."""
    dt = datetime.datetime.fromtimestamp(ms / 1000.0, datetime.timezone.utc)
    y, w, _ = dt.isocalendar()
    return f"{y}-W{w:02d}"


def iso_week_start_ms(week_str: str) -> int:
    """Parse ISO-8601 UTC week 'YYYY-Www' and return Monday 00:00:00 UTC epoch ms."""
    if not re.fullmatch(r"[0-9]{4}-W[0-9]{2}", week_str):
        raise ValueError(f"Invalid ISO week string {week_str!r}, expected 'YYYY-Www'")
    year, week = int(week_str[:4]), int(week_str[6:8])
    monday = datetime.date.fromisocalendar(year, week, 1)
    dt = datetime.datetime.combine(monday, datetime.time.min, tzinfo=datetime.timezone.utc)
    return int(dt.timestamp() * 1000)


def default_since_date(weeks: int = 8, today: datetime.date | None = None) -> str:
    """Return YYYY-MM-DD for the Monday of the ISO week (weeks - 1) weeks before today."""
    if weeks < 1:
        raise ValueError(f"weeks must be >= 1, got {weeks}")
    if today is None:
        today = datetime.datetime.now(datetime.timezone.utc).date()
    current_monday = today - datetime.timedelta(days=today.weekday())
    target_monday = current_monday - datetime.timedelta(weeks=weeks - 1)
    return target_monday.isoformat()


def _resolve_root(sid: str, parent_map: dict[str, str | None]) -> str:
    """Resolve a session id to its root parent in the session tree."""
    cur = sid
    visited = {cur}
    while True:
        parent = parent_map.get(cur)
        if not parent or parent in visited:
            return cur
        visited.add(parent)
        cur = parent


def compute_sdd_telemetry(
    goose_db: str,
    ledger_db: str | None = None,
    *,
    since: str | None = None,
    weeks: int = 8,
    today: datetime.date | None = None,
) -> dict[str, Any]:
    """Compute weekly ISO-8601 UTC SDD adoption and implementer latency metrics.

    Args:
        goose_db: Path to goose sessions.db.
        ledger_db: Path to llm-ledger ledger.db (optional; if missing or None,
            ledger-derived fields are None).
        since: Start date YYYY-MM-DD (optional, overrides weeks).
        weeks: Lookback weeks if since is None (default: 8).
        today: Override today date for default_since_date calculation.

    Returns:
        dict containing 'since', 'weeks' (list of weekly metric dicts),
        'summary' (aggregated window totals/rates), and 'ledger_available'.
    """
    if since is not None:
        try:
            start_date_obj = datetime.date.fromisoformat(since)
        except ValueError as e:
            raise ValueError(f"Invalid since date {since!r}, expected YYYY-MM-DD: {e}") from e
        start_date = start_date_obj.isoformat()
    else:
        start_date = default_since_date(weeks=weeks, today=today)
        start_date_obj = datetime.date.fromisoformat(start_date)

    conn_goose = _connect_ro(goose_db)
    try:
        # Active non-subagent goose sessions
        active: dict[str, dict[str, Any]] = {}
        for sid, ca, st in conn_goose.execute(
            """
            SELECT s.id, s.created_at, s.session_type FROM sessions s
            WHERE s.created_at >= ? AND s.session_type IN ('user', 'acp')
              AND EXISTS (SELECT 1 FROM messages m WHERE m.session_id = s.id AND m.role = 'assistant')
            """,
            (start_date,),
        ):
            active[sid] = {"wk": iso_week_from_ts(ca), "type": st}

        parent_map: dict[str, str | None] = dict(
            conn_goose.execute("SELECT id, parent_session_id FROM sessions").fetchall()
        )

        sub_by_root: dict[str, list[str]] = defaultdict(list)
        for sid, pid, title in conn_goose.execute(
            """
            SELECT id, parent_session_id, COALESCE(json_extract(recipe_json, '$.title'), '')
            FROM sessions WHERE created_at >= ? AND parent_session_id IS NOT NULL
            """,
            (start_date,),
        ):
            root = _resolve_root(sid, parent_map)
            if root in active:
                sub_by_root[root].append(title)

        pr_sids = {
            r[0]
            for r in conn_goose.execute(
                """
                SELECT DISTINCT m.session_id FROM messages m JOIN sessions s ON s.id = m.session_id
                WHERE s.created_at >= ? AND s.session_type IN ('user', 'acp')
                  AND m.role = 'assistant' AND m.content_json LIKE '%gh pr create%'
                """,
                (start_date,),
            )
            if r[0] in active
        }

        tree_commits: dict[str, int] = defaultdict(int)
        for sid, cnt in conn_goose.execute(
            """
            SELECT m.session_id, count(*)
            FROM messages m JOIN sessions s ON s.id = m.session_id
            WHERE s.created_at >= ? AND m.role = 'assistant' AND m.content_json LIKE '%git commit%'
            GROUP BY m.session_id
            """,
            (start_date,),
        ):
            root = _resolve_root(sid, parent_map)
            tree_commits[root] += cnt

        mc_sids = {sid for sid, cnt in tree_commits.items() if cnt >= 2 and sid in active}

        plan_skill_sids: set[str] = set()
        for sid, cj in conn_goose.execute(
            """
            SELECT m.session_id, m.content_json FROM messages m JOIN sessions s ON s.id = m.session_id
            WHERE s.created_at >= ? AND s.session_type IN ('user', 'acp')
              AND m.role = 'assistant' AND m.content_json LIKE '%load_skill%'
            """,
            (start_date,),
        ):
            if sid not in active or not cj:
                continue
            try:
                arr = json.loads(cj)
            except Exception:
                continue
            if not isinstance(arr, list):
                continue
            for item in arr:
                if isinstance(item, dict) and item.get("type") == "toolRequest":
                    tc = item.get("toolCall", {})
                    val = tc.get("value", {}) if isinstance(tc, dict) else {}
                    if (
                        isinstance(val, dict)
                        and val.get("name") == "load_skill"
                    ):
                        args = val.get("arguments")
                        if (
                            isinstance(args, dict)
                            and args.get("name", "")
                            in ("writing-plans", "executing-plans", "subagent-driven-development")
                        ):
                            plan_skill_sids.add(sid)

        impl_runs_by_week: dict[str, list[dict[str, Any]]] = defaultdict(list)
        all_impl_asst_msgs: list[int] = []
        all_impl_durations_s: list[float] = []

        for sid, ca, ua, asst_cnt, min_ts, max_ts in conn_goose.execute(
            """
            SELECT s.id, s.created_at, s.updated_at,
                   COUNT(CASE WHEN m.role = 'assistant' THEN 1 END) as asst_cnt,
                   MIN(m.created_timestamp) as min_ts,
                   MAX(m.created_timestamp) as max_ts
            FROM sessions s
            LEFT JOIN messages m ON m.session_id = s.id
            WHERE s.created_at >= ?
              AND s.parent_session_id IS NOT NULL
              AND json_extract(s.recipe_json, '$.title') = 'implementer'
            GROUP BY s.id
            """,
            (start_date,),
        ):
            if asst_cnt < 1:
                continue
            wk = iso_week_from_ts(ca)
            if min_ts is not None and max_ts is not None:
                dur = max(0.0, float(max_ts - min_ts))
            else:
                dt_c = datetime.datetime.fromisoformat(ca.replace("Z", "+00:00"))
                dt_u = datetime.datetime.fromisoformat(ua.replace("Z", "+00:00"))
                if dt_c.tzinfo is not None and dt_u.tzinfo is None:
                    dt_u = dt_u.replace(tzinfo=dt_c.tzinfo)
                elif dt_u.tzinfo is not None and dt_c.tzinfo is None:
                    dt_c = dt_c.replace(tzinfo=dt_u.tzinfo)
                dur = max(0.0, (dt_u - dt_c).total_seconds())

            impl_runs_by_week[wk].append({"asst_cnt": asst_cnt, "duration_s": dur})
            all_impl_asst_msgs.append(asst_cnt)
            all_impl_durations_s.append(dur)
    finally:
        conn_goose.close()

    ledger_available = False
    ledger_wk: dict[str, dict[str, Any]] = defaultdict(lambda: {"oc": set(), "g": set(), "flash_usd": 0.0})
    all_ledger_oc: set[str] = set()
    all_ledger_g: set[str] = set()
    total_flash_usd = 0.0

    if ledger_db is not None:
        ledger_db = os.path.expanduser(ledger_db)
    if ledger_db is not None and os.path.exists(ledger_db):
        conn_ledger = None
        try:
            conn_ledger = _connect_ro(ledger_db)
            dt_midnight = datetime.datetime.combine(start_date_obj, datetime.time.min, tzinfo=datetime.timezone.utc)
            start_epoch_ms = int(dt_midnight.timestamp() * 1000)
            for hr, ak, model, usd in conn_ledger.execute(
                """
                SELECT hour, attr_key, model, cost_usd FROM hourly
                WHERE hour >= ?
                """,
                (start_epoch_ms,),
            ):
                wk = iso_week_from_ms(hr)
                ak_str = ak or ""
                if ak_str.startswith("ses_"):
                    ledger_wk[wk]["oc"].add(ak_str)
                    all_ledger_oc.add(ak_str)
                elif ak_str.startswith("goose:"):
                    ledger_wk[wk]["g"].add(ak_str)
                    all_ledger_g.add(ak_str)
                if "gemini-3.8-flash" in (model or "").lower():
                    cost = usd or 0.0
                    ledger_wk[wk]["flash_usd"] += cost
                    total_flash_usd += cost
            ledger_available = True
        except (sqlite3.Error, OSError):
            ledger_available = False
        finally:
            if conn_ledger is not None:
                try:
                    conn_ledger.close()
                except (sqlite3.Error, OSError):
                    pass

    active_by_week: dict[str, set[str]] = defaultdict(set)
    for sid, v in active.items():
        active_by_week[v["wk"]].add(sid)

    weeks_set = set(active_by_week.keys()) | set(impl_runs_by_week.keys())
    sorted_weeks = sorted(weeks_set)

    week_rows: list[dict[str, Any]] = []
    for wk in sorted_weeks:
        sids = active_by_week.get(wk, set())
        prs = sids & pr_sids
        mcs = sids & mc_sids
        psk = sids & plan_skill_sids

        impl_p = {s for s in sids if "implementer" in sub_by_root[s]}
        spec_p = {s for s in sids if "spec-reviewer" in sub_by_root[s]}
        code_p = {s for s in sids if "code-reviewer" in sub_by_root[s]}
        adv_p = {s for s in sids if any(t.startswith("adversarial-reviewer") for t in sub_by_root[s])}
        sdd_parents = impl_p | spec_p | code_p

        impl_and_pr = len(impl_p & prs)
        spec_and_pr = len(spec_p & prs)
        code_and_pr = len(code_p & prs)
        adv_and_pr = len(adv_p & prs)
        sdd_and_pr = len(sdd_parents & prs)
        sdd_and_multic = len(sdd_parents & mcs)

        sdd_pr_pct = (100.0 * sdd_and_pr / len(prs)) if prs else None
        sdd_multic_pct = (100.0 * sdd_and_multic / len(mcs)) if mcs else None
        adv_pr_pct = (100.0 * adv_and_pr / len(prs)) if prs else None

        impl_parents = len(impl_p)
        spec_parents = len(spec_p)
        spec_and_impl_parents = len(spec_p & impl_p)
        spec_to_impl_parent_ratio = (spec_and_impl_parents / impl_parents) if impl_parents else None

        w_impl_runs = impl_runs_by_week.get(wk, [])
        impl_runs = len(w_impl_runs)
        if w_impl_runs:
            impl_median_asst_msgs = float(statistics.median([r["asst_cnt"] for r in w_impl_runs]))
            impl_median_duration_s = float(statistics.median([r["duration_s"] for r in w_impl_runs]))
        else:
            impl_median_asst_msgs = None
            impl_median_duration_s = None

        if ledger_available:
            lw = ledger_wk[wk]
            oc_sessions: int | None = len(lw["oc"])
            goose_sessions: int | None = len(lw["g"])
            flash_usd: float | None = float(lw["flash_usd"])
        else:
            oc_sessions = None
            goose_sessions = None
            flash_usd = None

        week_rows.append({
            "week": wk,
            "oc_sessions": oc_sessions,
            "goose_sessions": goose_sessions,
            "goose_active": len(sids),
            "pr_sessions": len(prs),
            "multic_sessions": len(mcs),
            "plan_skill_sessions": len(psk),
            "impl_and_pr": impl_and_pr,
            "spec_and_pr": spec_and_pr,
            "code_and_pr": code_and_pr,
            "adv_and_pr": adv_and_pr,
            "sdd_and_pr": sdd_and_pr,
            "sdd_and_multic": sdd_and_multic,
            "sdd_pr_pct": sdd_pr_pct,
            "sdd_multic_pct": sdd_multic_pct,
            "adv_pr_pct": adv_pr_pct,
            "impl_parents": impl_parents,
            "spec_parents": spec_parents,
            "spec_and_impl_parents": spec_and_impl_parents,
            "spec_to_impl_parent_ratio": spec_to_impl_parent_ratio,
            "impl_runs": impl_runs,
            "impl_median_asst_msgs": impl_median_asst_msgs,
            "impl_median_duration_s": impl_median_duration_s,
            "flash_usd": flash_usd,
        })

    total_goose_active = sum(w["goose_active"] for w in week_rows)
    total_pr_sessions = sum(w["pr_sessions"] for w in week_rows)
    total_multic_sessions = sum(w["multic_sessions"] for w in week_rows)
    total_plan_skill_sessions = sum(w["plan_skill_sessions"] for w in week_rows)
    total_impl_and_pr = sum(w["impl_and_pr"] for w in week_rows)
    total_spec_and_pr = sum(w["spec_and_pr"] for w in week_rows)
    total_code_and_pr = sum(w["code_and_pr"] for w in week_rows)
    total_adv_and_pr = sum(w["adv_and_pr"] for w in week_rows)
    total_sdd_and_pr = sum(w["sdd_and_pr"] for w in week_rows)
    total_sdd_and_multic = sum(w["sdd_and_multic"] for w in week_rows)
    total_impl_parents = sum(w["impl_parents"] for w in week_rows)
    total_spec_parents = sum(w["spec_parents"] for w in week_rows)
    total_spec_and_impl_parents = sum(w["spec_and_impl_parents"] for w in week_rows)
    total_impl_runs = sum(w["impl_runs"] for w in week_rows)

    summary_sdd_pr_pct = (100.0 * total_sdd_and_pr / total_pr_sessions) if total_pr_sessions else None
    summary_sdd_multic_pct = (100.0 * total_sdd_and_multic / total_multic_sessions) if total_multic_sessions else None
    summary_adv_pr_pct = (100.0 * total_adv_and_pr / total_pr_sessions) if total_pr_sessions else None
    summary_spec_to_impl_ratio = (total_spec_and_impl_parents / total_impl_parents) if total_impl_parents else None

    if all_impl_asst_msgs:
        summary_impl_median_asst_msgs = float(statistics.median(all_impl_asst_msgs))
        summary_impl_median_duration_s = float(statistics.median(all_impl_durations_s))
    else:
        summary_impl_median_asst_msgs = None
        summary_impl_median_duration_s = None

    summary = {
        "oc_sessions": len(all_ledger_oc) if ledger_available else None,
        "goose_sessions": len(all_ledger_g) if ledger_available else None,
        "goose_active": total_goose_active,
        "pr_sessions": total_pr_sessions,
        "multic_sessions": total_multic_sessions,
        "plan_skill_sessions": total_plan_skill_sessions,
        "impl_and_pr": total_impl_and_pr,
        "spec_and_pr": total_spec_and_pr,
        "code_and_pr": total_code_and_pr,
        "adv_and_pr": total_adv_and_pr,
        "sdd_and_pr": total_sdd_and_pr,
        "sdd_and_multic": total_sdd_and_multic,
        "sdd_pr_pct": summary_sdd_pr_pct,
        "sdd_multic_pct": summary_sdd_multic_pct,
        "adv_pr_pct": summary_adv_pr_pct,
        "impl_parents": total_impl_parents,
        "spec_parents": total_spec_parents,
        "spec_and_impl_parents": total_spec_and_impl_parents,
        "spec_to_impl_parent_ratio": summary_spec_to_impl_ratio,
        "impl_runs": total_impl_runs,
        "impl_median_asst_msgs": summary_impl_median_asst_msgs,
        "impl_median_duration_s": summary_impl_median_duration_s,
        "flash_usd": total_flash_usd if ledger_available else None,
    }

    return {
        "since": start_date,
        "weeks": week_rows,
        "summary": summary,
        "ledger_available": ledger_available,
    }


def sync_sdd_telemetry(
    db_path: str,
    open_ledger_db_fn: Any,
    lock_cls: Any,
    goose_db: str = DEFAULT_GOOSE_DB,
    weeks: int = 26,
    since: str | None = None,
) -> dict[str, Any]:
    """Compute weekly ISO-week SDD telemetry outside the lock and upsert into sdd_weekly."""
    resolved_goose_db = os.path.expanduser(goose_db)
    if not os.path.exists(resolved_goose_db):
        return {"weeks_upserted": 0, "since": since}

    ledger_exists = os.path.exists(db_path)
    report = compute_sdd_telemetry(
        goose_db=resolved_goose_db,
        ledger_db=db_path if ledger_exists else None,
        since=since,
        weeks=weeks,
    )
    if ledger_exists and not report["ledger_available"]:
        raise RuntimeError(
            f"failed to read existing ledger DB {db_path}; "
            "refusing to overwrite sdd_weekly with NULL ledger columns"
        )

    updated_at = int(time.time() * 1000)
    rows = [
        (
            w["week"],
            iso_week_start_ms(w["week"]),
            w["oc_sessions"],
            w["goose_sessions"],
            w["goose_active"],
            w["pr_sessions"],
            w["multic_sessions"],
            w["plan_skill_sessions"],
            w["impl_and_pr"],
            w["spec_and_pr"],
            w["code_and_pr"],
            w["adv_and_pr"],
            w["sdd_and_pr"],
            w["sdd_and_multic"],
            w["sdd_pr_pct"],
            w["sdd_multic_pct"],
            w["adv_pr_pct"],
            w["impl_parents"],
            w["spec_parents"],
            w["spec_and_impl_parents"],
            w["spec_to_impl_parent_ratio"],
            w["impl_runs"],
            w["impl_median_asst_msgs"],
            w["impl_median_duration_s"],
            w["flash_usd"],
            updated_at,
        )
        for w in report["weeks"]
    ]

    with lock_cls(db_path, timeout_s=60.0):
        conn = open_ledger_db_fn(db_path)
        try:
            with conn:
                if rows:
                    conn.executemany(
                        """
                        INSERT OR REPLACE INTO sdd_weekly (
                          week, week_start_ms,
                          oc_sessions, goose_sessions,
                          goose_active, pr_sessions, multic_sessions, plan_skill_sessions,
                          impl_and_pr, spec_and_pr, code_and_pr, adv_and_pr,
                          sdd_and_pr, sdd_and_multic,
                          sdd_pr_pct, sdd_multic_pct, adv_pr_pct,
                          impl_parents, spec_parents, spec_and_impl_parents, spec_to_impl_parent_ratio,
                          impl_runs, impl_median_asst_msgs, impl_median_duration_s,
                          flash_usd, updated_at
                        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                        """,
                        rows,
                    )
        finally:
            conn.close()

    return {"weeks_upserted": len(report["weeks"]), "since": report["since"]}


def _fmt_int(v: int | None) -> str:
    return "-" if v is None else str(v)


def _fmt_pct(v: float | None) -> str:
    return "-" if v is None else f"{v:.1f}%"


def _fmt_ratio(v: float | None) -> str:
    return "-" if v is None else f"{v * 100.0:.1f}%"


def _fmt_msg(v: float | None) -> str:
    if v is None:
        return "-"
    return str(int(v)) if v == int(v) else f"{v:.1f}"


def _fmt_dur(v: float | None) -> str:
    if v is None:
        return "-"
    if v >= 60.0:
        return f"{v / 60.0:.1f}m"
    return f"{round(v)}s"


def _fmt_usd(v: float | None) -> str:
    return "-" if v is None else f"${round(v):,d}"


def format_report(report: dict[str, Any]) -> str:
    """Format SDD telemetry report as a readable, fixed-width ASCII table."""
    headers = [
        "ISO Week", "OC", "Goose", "Active", "PR", "MultiC", "Plan",
        "Impl&PR", "Spec&PR", "Code&PR", "Adv&PR",
        "SDD/PR", "SDD/MC", "Adv/PR", "Spec/Impl",
        "ImplN", "MedMsg", "MedDur", "Flash$",
    ]
    widths = [8, 5, 5, 6, 4, 6, 4, 7, 7, 7, 6, 6, 6, 6, 9, 5, 6, 6, 7]

    def _row_to_cells(r: dict[str, Any], label: str) -> list[str]:
        return [
            label,
            _fmt_int(r["oc_sessions"]),
            _fmt_int(r["goose_sessions"]),
            _fmt_int(r["goose_active"]),
            _fmt_int(r["pr_sessions"]),
            _fmt_int(r["multic_sessions"]),
            _fmt_int(r["plan_skill_sessions"]),
            _fmt_int(r["impl_and_pr"]),
            _fmt_int(r["spec_and_pr"]),
            _fmt_int(r["code_and_pr"]),
            _fmt_int(r["adv_and_pr"]),
            _fmt_pct(r["sdd_pr_pct"]),
            _fmt_pct(r["sdd_multic_pct"]),
            _fmt_pct(r["adv_pr_pct"]),
            _fmt_ratio(r["spec_to_impl_parent_ratio"]),
            _fmt_int(r["impl_runs"]),
            _fmt_msg(r["impl_median_asst_msgs"]),
            _fmt_dur(r["impl_median_duration_s"]),
            _fmt_usd(r["flash_usd"]),
        ]

    lines: list[str] = []
    header_line = " ".join(f"{h:>{w}}" if i > 0 else f"{h:<{w}}" for i, (h, w) in enumerate(zip(headers, widths)))
    sep_line = "-" * len(header_line)
    lines.append(header_line)
    lines.append(sep_line)

    for w in report["weeks"]:
        cells = _row_to_cells(w, w["week"])
        lines.append(" ".join(f"{c:>{w}}" if i > 0 else f"{c:<{w}}" for i, (c, w) in enumerate(zip(cells, widths))))

    lines.append(sep_line)
    sum_cells = _row_to_cells(report["summary"], "Total")
    lines.append(" ".join(f"{c:>{w}}" if i > 0 else f"{c:<{w}}" for i, (c, w) in enumerate(zip(sum_cells, widths))))
    lines.append("Note: Total OC/Goose are distinct sessions across the window; Spec/Impl = (spec ∩ impl) / impl.")

    return "\n".join(lines)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Weekly ISO-week SDD adoption & latency telemetry report."
    )
    parser.add_argument(
        "--since",
        type=str,
        default=None,
        help="Start date YYYY-MM-DD (defaults to Monday of (weeks - 1) weeks ago).",
    )
    parser.add_argument(
        "--weeks",
        type=int,
        default=8,
        help="Number of lookback weeks (default: 8).",
    )
    parser.add_argument(
        "--goose-db",
        type=str,
        default=DEFAULT_GOOSE_DB,
        help=f"Path to goose sessions.db (default: {DEFAULT_GOOSE_DB}).",
    )
    parser.add_argument(
        "--ledger-db",
        type=str,
        default=DEFAULT_LEDGER_DB,
        help=f"Path to llm-ledger ledger.db (default: {DEFAULT_LEDGER_DB}).",
    )
    parser.add_argument(
        "--json",
        action="store_true",
        help="Output JSON instead of ASCII table.",
    )

    args = parser.parse_args(argv)

    try:
        rep = compute_sdd_telemetry(
            goose_db=args.goose_db,
            ledger_db=args.ledger_db,
            since=args.since,
            weeks=args.weeks,
        )
    except Exception as e:
        sys.stderr.write(f"sdd_telemetry: error: {e}\n")
        return 1

    if args.json:
        print(json.dumps(rep, indent=2, default=str))
    else:
        print(format_report(rep))

    return 0


if __name__ == "__main__":
    sys.exit(main())
