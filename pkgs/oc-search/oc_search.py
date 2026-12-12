#!/usr/bin/env python3
"""oc-search -- search Goose session history for a substring.

Searches transcripts in Goose's sessions.db (~/.local/share/goose/sessions/sessions.db)
matching sessions by substring over message content items.
"""

from __future__ import annotations

import argparse
import json
import os
import sqlite3
import sys
import threading
import time
import urllib.parse
from typing import Any

DEFAULT_DB = "~/.local/share/goose/sessions/sessions.db"
DEFAULT_GOOSE_DB = DEFAULT_DB
DEFAULT_TYPES = "tool"
DEFAULT_NONINTERACTIVE_TIMEOUT_S = 25.0

GOOSE_TYPE_MAP: dict[str, tuple[str, ...]] = {
    "tool": ("toolRequest", "toolResponse"),
    "text": ("text",),
    "reasoning": ("thinking", "redactedThinking"),
}


def parse_args(argv: list[str]) -> argparse.Namespace:
    p = argparse.ArgumentParser(
        prog="oc-search",
        description="Search Goose session history for a substring.",
    )
    p.add_argument("query", nargs="?", help="Search query string.")
    p.add_argument(
        "--types",
        default=DEFAULT_TYPES,
        help=f"Comma-separated part types to search (default: {DEFAULT_TYPES}). Maps to Goose message content types.",
    )
    p.add_argument(
        "--all",
        action="store_true",
        dest="search_all",
        help="Search all part/content types (overrides --types).",
    )
    p.add_argument(
        "--limit",
        type=int,
        default=0,
        metavar="N",
        help="Stop after N matching sessions (default: unlimited).",
    )
    p.add_argument(
        "--json",
        action="store_true",
        help="Emit JSON array of sessions instead of a table.",
    )
    p.add_argument(
        "--timeout",
        type=float,
        metavar="SECONDS",
        help=(
            "Wall-clock deadline in seconds. Defaults to 25s when stdout is not "
            "a TTY, or unlimited interactively."
        ),
    )
    p.add_argument(
        "--db",
        help=f"Path to goose sessions.db (default: {DEFAULT_DB}).",
    )
    p.add_argument(
        "--goose",
        action="store_true",
        help="Search goose session transcripts (default behavior; kept for backward compatibility).",
    )
    p.add_argument(
        "--goose-db",
        metavar="PATH",
        help=f"Path to goose sessions.db (default: {DEFAULT_GOOSE_DB}). Implies --goose.",
    )
    # Deprecated index flags kept for backward compatibility (e.g. systemd timer calls):
    p.add_argument("--index-path", help=argparse.SUPPRESS)
    p.add_argument(
        "--index",
        action="store_true",
        help="Deprecated (Goose sessions are searched directly without an index).",
    )
    p.add_argument(
        "--index-info",
        action="store_true",
        help="Deprecated (returns JSON info indicating no sidecar index).",
    )
    p.add_argument("--if-exists", action="store_true", help=argparse.SUPPRESS)
    p.add_argument("--rebuild", action="store_true", help=argparse.SUPPRESS)
    p.add_argument("--jobs", "-j", type=int, default=1, help=argparse.SUPPRESS)
    p.add_argument("--no-index", action="store_true", help=argparse.SUPPRESS)

    args = p.parse_args(argv)
    if args.goose_db:
        args.goose = True
    if not (args.index or args.index_info) and not args.query:
        p.error("a search query is required")
    return args


def warn(msg: str) -> None:
    print(f"oc-search: {msg}", file=sys.stderr, flush=True)


class TimedOut(Exception):
    pass


class Deadline:
    """A wall-clock budget enforced from inside SQLite's progress handler."""

    def __init__(self, seconds: float | None):
        self.deadline = None if not seconds else time.monotonic() + seconds
        self.seconds = seconds
        self.tripped = threading.Event()

    def expired(self) -> bool:
        if self.deadline is None:
            return False
        if time.monotonic() > self.deadline:
            self.tripped.set()
        return self.tripped.is_set()

    def arm(self, conn: sqlite3.Connection) -> None:
        if self.deadline is None:
            return
        conn.set_progress_handler(lambda: 1 if self.expired() else 0, 2_000)

    def check(self) -> None:
        if self.expired():
            raise TimedOut()


def file_ro_uri(path: str) -> str:
    return "file:" + urllib.parse.quote(os.path.abspath(os.path.expanduser(path))) + "?mode=ro"


def open_source(path: str, deadline: Deadline | None = None) -> sqlite3.Connection:
    conn = sqlite3.connect(file_ro_uri(path), uri=True, timeout=5.0)
    try:
        conn.row_factory = sqlite3.Row
        conn.execute("PRAGMA query_only=ON")
        conn.execute("PRAGMA busy_timeout=2000")
        conn.execute("PRAGMA temp_store=MEMORY")
        conn.execute("PRAGMA cache_size=-65536")
        if deadline is not None:
            deadline.arm(conn)
        return conn
    except Exception:
        conn.close()
        raise


def resolve_types(args: argparse.Namespace) -> list[str] | None:
    if args.search_all:
        return None
    types = [t.strip() for t in args.types.split(",") if t.strip()]
    return types or None


def resolve_goose_types(types: list[str] | None) -> list[str] | None:
    if types is None:
        return None
    goose_types: list[str] = []
    for t in types:
        for gt in GOOSE_TYPE_MAP.get(t, ()):
            if gt not in goose_types:
                goose_types.append(gt)
    return goose_types


def search_goose(
    db_path: str,
    query: str,
    types: list[str] | None,
    deadline: Deadline,
) -> list[dict[str, Any]]:
    deadline.check()
    expanded_path = os.path.expanduser(db_path)
    if not os.path.exists(expanded_path):
        warn(f"database not found at {expanded_path}")
        return []

    conn: sqlite3.Connection | None = None
    try:
        conn = open_source(expanded_path, deadline)
        goose_types = resolve_goose_types(types)

        sql = [
            "SELECT m.session_id, s.name, s.working_dir, count(*) AS matches, max(m.created_timestamp) AS max_ts",
            "FROM messages m JOIN sessions s ON s.id = m.session_id, json_each(m.content_json) j",
            "WHERE (s.session_type != 'hidden' OR s.session_type IS NULL)",
            "  AND COALESCE(CASE WHEN json_valid(m.metadata_json) THEN json_extract(m.metadata_json, '$.turnContext') END, 0) = 0",
            "  AND json_valid(m.content_json)",
            "  AND instr(m.content_json, ?) > 0",
            "  AND instr(j.value, ?) > 0",
        ]
        params: list[Any] = [query, query]

        if goose_types is None:
            pass
        elif goose_types:
            placeholders = ",".join("?" * len(goose_types))
            sql.append(f"  AND json_extract(j.value, '$.type') IN ({placeholders})")
            params.extend(goose_types)
        else:
            sql.append("  AND 0")

        sql.append("GROUP BY m.session_id")
        q = "\n".join(sql)

        rows: list[dict[str, Any]] = []
        for r in conn.execute(q, params):
            rows.append(
                {
                    "id": f"goose:{r['session_id']}",
                    "title": r["name"] or "",
                    "directory": r["working_dir"] or "",
                    "last_match_ms": (int(r["max_ts"]) if r["max_ts"] is not None else 0) * 1000,
                    "matches": int(r["matches"]),
                }
            )
        deadline.check()
        rows.sort(key=lambda r: (r["last_match_ms"], r["id"]), reverse=True)
        return rows
    except (sqlite3.DatabaseError, TimedOut) as exc:
        if deadline.tripped.is_set() or isinstance(exc, TimedOut):
            raise
        warn(f"database error: {exc}")
        return []
    finally:
        if conn is not None:
            conn.close()


def render_table(rows: list[dict[str, Any]]) -> str:
    """The column layout matching oc-search's table format."""
    header = ["id", "title", "directory", "last_match", "matches"]
    body = [
        [
            r["id"],
            r["title"][:40],
            r["directory"][:45],
            time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(r["last_match_ms"] / 1000)),
            str(r["matches"]),
        ]
        for r in rows
    ]
    widths = [len(h) for h in header]
    for line in body:
        for i, cell in enumerate(line):
            widths[i] = max(widths[i], len(cell))
    out = [
        "  ".join(h.ljust(widths[i]) for i, h in enumerate(header)),
        "  ".join("-" * widths[i] for i in range(len(header))),
    ]
    out += ["  ".join(c.ljust(widths[i]) for i, c in enumerate(line)) for line in body]
    return "\n".join(out)


def run(argv: list[str], *, stats: dict[str, Any] | None = None) -> int:
    args = parse_args(argv)

    if args.index_info:
        info = {
            "index_path": os.path.expanduser(args.index_path or "~/.cache/oc-search/index.db"),
            "exists": False,
            "reason": "indexing is deprecated; goose sessions are searched directly without an index",
        }
        print(json.dumps(info, indent=2))
        return 0

    if args.index:
        if args.if_exists:
            print("no index; nothing to refresh")
            return 0
        print("oc-search: indexing is deprecated; goose sessions are searched directly without an index")
        return 0

    db_path = os.path.expanduser(args.goose_db or args.db or DEFAULT_DB)
    if not os.path.exists(db_path):
        warn(f"database not found at {db_path}")
        return 1

    if args.timeout is not None:
        budget: float | None = args.timeout
    else:
        budget = None if sys.stdout.isatty() else DEFAULT_NONINTERACTIVE_TIMEOUT_S
    deadline = Deadline(budget)

    query = args.query or ""
    types = resolve_types(args)

    try:
        rows = search_goose(db_path, query, types, deadline)
    except (sqlite3.DatabaseError, TimedOut):
        if deadline.tripped.is_set():
            warn(f"aborted after {budget:g}s: search of {db_path} did not finish.")
            return 2
        raise

    if args.limit > 0:
        rows = rows[: args.limit]

    if args.json:
        print(json.dumps(rows, indent=2))
        return 0
    if not rows:
        warn(f"no sessions matched {query!r}")
        return 0
    print(render_table(rows))
    return 0


def main() -> int:
    try:
        return run(sys.argv[1:])
    except BrokenPipeError:
        return 0
    except KeyboardInterrupt:
        return 130


if __name__ == "__main__":
    sys.exit(main())
