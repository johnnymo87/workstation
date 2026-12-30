"""quota-watch: monitors Claude Max pool quota, predicts shortfall, and manages alerts."""

from __future__ import annotations

import bisect
import collections
import dataclasses
import datetime
import json
import math
import os
import re
import sqlite3
import socket
import subprocess
import sys
import tempfile
import time
from collections.abc import Sequence
from pathlib import Path
from typing import Any
from zoneinfo import ZoneInfo

# Import oc_tags (sibling directory in repo checkout or beside this file in store)
try:
    import oc_tags
except ImportError:
    sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "oc-tags"))
    import oc_tags

try:
    import org_config
except ImportError:
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    import org_config

CAP: float = 0.98
RESET_DROP: float = 0.05
CARRY_MS: int = 15 * 60 * 1000  # 15 min
RESYNC_GAP_MS: int = 60 * 60 * 1000  # 1 h
STALE_HOLD_MS: int = 15 * 60 * 1000  # 15 min
DRY_H: float = 0.10
DRY_CLEAR_H: float = 0.15
SHORT_FIRE_H: float = 2.0
SHORT_CLEAR_H: float = 0.5
ACCT_HI: float = 0.90
ACCT_REARM: float = 0.85
ACCT_PAGE_MAX_H: float = 1.0
FORECAST_ZERO_H: float = 0.02
BLIND_MS: int = 60 * 60 * 1000  # 60 min
GATEWAY_FEED_ALERT_MS = 30 * 60 * 1000
HORIZON_MS: int = 24 * 60 * 60 * 1000  # 24 h
STEP_MS: int = 5 * 60 * 1000  # 5 min
HOUR_MS: int = 3600 * 1000  # 1 h
WEEK_MS: int = 7 * 24 * 3600 * 1000  # 7 d
K_MIN_BURN: float = 0.5
STALE_INPUT_MS: int = 20 * 60 * 1000  # 20 min
FLEET_WATERMARK_LAG_MS: int = 3 * 3600 * 1000  # 3 h (matches fleet-stale)
FLEET_K_HOLD_MS: int = 48 * 3600 * 1000  # 48 h hold when a watermark lags
FLEET_MIN_COVERAGE_MS: int = 24 * 3600 * 1000  # minimum shared remote coverage window
FLEET_SHARE_MIN: float = 0.01  # plausibility floor (1%): avoids runaway k_fleet when local_u ~ 0
DEFAULT_ACCOUNT_MAP: str = "/var/lib/llm-fleet/telemetry/account-map.json"

NY_TZ = ZoneInfo("America/New_York")
RECORD_TIMEOUT_S: float = 30.0


class QuotaRecordError(RuntimeError):
    """Raised when recording runs into the ledger fails."""


@dataclasses.dataclass
class ReplayEvent:
    ts: int
    kind: str  # "pool-dry" | "shortfall" | "account-high"
    action: str  # "fire" | "clear"
    metrics: dict[str, Any] = dataclasses.field(default_factory=dict)

    def __str__(self) -> str:
        et = datetime.datetime.fromtimestamp(self.ts / 1000, tz=NY_TZ).strftime("%Y-%m-%d %H:%M")
        if self.kind == "pool-dry":
            symbol = "DRY+" if self.action == "fire" else "DRY-"
            if self.action == "fire":
                return f"{et} {symbol} H0={self.metrics.get('H0', 0.0):.3f} spill15=${self.metrics.get('spill_15m', 0.0):.1f}"
            return f"{et} {symbol} H0={self.metrics.get('H0', 0.0):.3f}"
        elif self.kind == "shortfall":
            symbol = "SHORT+" if self.action == "fire" else "SHORT-"
            if self.action == "fire":
                k_val = round(self.metrics["k"]) if self.metrics.get("k") is not None else "None"
                return (
                    f"{et} {symbol} zero_h={self.metrics.get('zero_h', 0.0):.1f} "
                    f"H0={self.metrics.get('H0', 0.0):.2f} "
                    f"burn={self.metrics.get('B', 0.0):.3f} "
                    f"k={k_val}"
                )
            return f"{et} {symbol} zero_h={self.metrics.get('zero_h', 0.0):.1f}"
        elif self.kind == "account-high":
            symbol = "ACCT_HI+" if self.action == "fire" else "ACCT_HI-"
            page_str = f" page={'yes' if self.metrics.get('page') else 'no'}" if self.action == "fire" else ""
            return f"{et} {symbol} {self.metrics.get('account')} u7d={self.metrics.get('u7d', 0.0):.2f}{page_str}"
        return f"{et} {self.kind} {self.action}"


class Accumulator:
    """High-water mark burn accumulator per account."""

    def __init__(self, excluded: set[str] | None = None) -> None:
        self.excluded: set[str] = set(excluded or [])
        self.st: dict[str, dict[str, Any]] = {}
        self.burn_events: list[tuple[int, float]] = []

    def feed(self, ts: int, account: str, u7d: float | None, r7d: int | None) -> None:
        if account in self.excluded:
            return
        if u7d is None:
            return

        if account not in self.st:
            self.st[account] = {"hw": u7d, "last_ts": ts, "r": r7d}
            return

        s = self.st[account]
        gap = ts - s["last_ts"]
        crossed = s["r"] is not None and ts >= s["r"]

        if gap > RESYNC_GAP_MS:
            s["hw"] = u7d
        elif (s["hw"] - u7d > RESET_DROP) or (crossed and u7d < s["hw"]):
            # Reset detected
            self.burn_events.append((ts, u7d))
            s["hw"] = u7d
        elif crossed and (ts - s["r"] <= STALE_HOLD_MS):
            # Stale tick after r7d: hold
            s["last_ts"] = ts
            return
        elif u7d > s["hw"]:
            self.burn_events.append((ts, u7d - s["hw"]))
            s["hw"] = u7d
        # else: jitter

        s["last_ts"] = ts
        if r7d is not None:
            s["r"] = r7d

    def burn(self, T: int, W: int) -> float:
        """Sum burn events over (T - W, T]."""
        idx_start = bisect.bisect_left(self.burn_events, (T - W + 1, 0.0))
        idx_end = bisect.bisect_right(self.burn_events, (T, float("inf")))
        return sum(amt for _, amt in self.burn_events[idx_start:idx_end])


def compute_burn_events(
    samples: Sequence[tuple[int, str, float | None, int | None]],
    excluded: set[str] | None = None,
) -> list[tuple[int, float]]:
    acc = Accumulator(excluded=excluded)
    for ts, account, u7d, r7d in sorted(samples, key=lambda r: r[0]):
        acc.feed(ts, account, u7d, r7d)
    return acc.burn_events


class PoolTracker:
    """Incremental pool tracker across ticks.

    Tracks present accounts, carries u7d <= CARRY_MS, records latest non-null r7d,
    and excludes both explicitly excluded accounts and accounts with no non-null
    u7d in the loaded window.
    """

    def __init__(self, excluded: set[str] | None = None) -> None:
        self.excluded: set[str] = set(excluded or [])
        self.seen: collections.Counter[str] = collections.Counter()
        self.all_null: collections.Counter[str] = collections.Counter()
        self.last_u: dict[str, tuple[float, int]] = {}  # account -> (u7d, tick_ts)
        self.latest_r7d: dict[str, int] = {}  # account -> latest non-null r7d
        self.present_accounts: set[str] = set()
        self.current_tick: int = 0

    def feed_tick(
        self,
        T: int,
        rows: Sequence[tuple[str, float | None, int | None]],
    ) -> None:
        self.current_tick = T
        self.present_accounts = set()
        for account, u7d, r7d in rows:
            self.present_accounts.add(account)
            self.seen[account] += 1
            if u7d is None:
                self.all_null[account] += 1
            else:
                self.last_u[account] = (u7d, T)

            if r7d is not None:
                self.latest_r7d[account] = r7d

    def excluded_accounts(self) -> set[str]:
        auto_excluded = {a for a in self.seen if self.seen[a] == self.all_null[a]}
        return auto_excluded | self.excluded

    def pool(self) -> dict[str, tuple[float, int | None]]:
        full_excluded = self.excluded_accounts()
        res: dict[str, tuple[float, int | None]] = {}
        for account in self.present_accounts:
            if account in full_excluded:
                continue
            if account in self.last_u:
                u_val, u_ts = self.last_u[account]
                if self.current_tick - u_ts <= CARRY_MS:
                    r_eff = self.latest_r7d.get(account)
                    res[account] = (u_val, r_eff)
        return res


def pool_at(
    samples_by_tick: dict[int, list[tuple[str, float | None, int | None]]] | Sequence[tuple[int, str, float | None, int | None]],
    T: int,
    excluded: set[str] | None = None,
) -> dict[str, tuple[float, int | None]]:
    """Determine pool membership and effective (u7d, r7d) at tick T."""
    tracker = PoolTracker(excluded=excluded)
    ticks_map: dict[int, list[tuple[str, float | None, int | None]]]
    if isinstance(samples_by_tick, dict):
        ticks_map = samples_by_tick
    else:
        ticks_map = collections.defaultdict(list)
        for ts, account, u7d, r7d in samples_by_tick:
            ticks_map[ts].append((account, u7d, r7d))

    for tick in sorted(t for t in ticks_map if t <= T):
        tracker.feed_tick(tick, ticks_map[tick])
    return tracker.pool()


def estimate_k(burn_7d: float, max_usd_7d: float) -> float | None:
    """k (local) = 7-day Max $ / 7-day burn; None if burn_7d < K_MIN_BURN."""
    if burn_7d < K_MIN_BURN:
        return None
    return max_usd_7d / burn_7d


def burn_rate(
    burn_6h: float,
    burn_24h: float,
    spill_6h: float,
    spill_24h: float,
    k: float | None,
) -> float:
    """Burn rate B = max(rate(6), rate(24)) in units/h."""
    rate_6h = (burn_6h + ((spill_6h / k) if k else 0.0)) / 6.0
    rate_24h = (burn_24h + ((spill_24h / k) if k else 0.0)) / 24.0
    return max(rate_6h, rate_24h)


def forecast(
    H0: float,
    B: float,
    refills: list[tuple[int, float]],
    k: float | None,
    T: int,
    path: list[tuple[int, float]] | None = None,
) -> tuple[float, float | None, tuple[int, float] | None]:
    """Forecast zero headroom hours over 24h horizon in 5-min steps.

    next_refill is the earliest upcoming refill of any pool account even if beyond the horizon.
    The simulation only includes refills within the 24h horizon.
    If path is provided, appends (t, h) for T and each 5-min step through the 24h horizon.
    Returns (zero_h, vertex_usd, next_refill).
    """
    sorted_all = sorted(refills, key=lambda r: r[0])
    next_refill = sorted_all[0] if sorted_all else None
    sim_refills = [ref for ref in sorted_all if ref[0] <= T + HORIZON_MS]

    h = H0
    zero_h = 0.0
    t = T
    i = 0
    step_h = STEP_MS / 3600_000.0

    if path is not None:
        path.append((t, h))

    while t < T + HORIZON_MS:
        t += STEP_MS
        h = max(0.0, h - B * step_h)
        while i < len(sim_refills) and sim_refills[i][0] <= t:
            h += sim_refills[i][1]
            i += 1
        if path is not None:
            path.append((t, h))
        if h < FORECAST_ZERO_H:
            zero_h += step_h

    vertex_usd = (zero_h * B * k) if k is not None else None
    return zero_h, vertex_usd, next_refill


def format_dt_et(ts: int) -> str:
    return datetime.datetime.fromtimestamp(ts / 1000, tz=NY_TZ).strftime("%m-%d %H:%M ET")


def verdict_from_state(state: dict[str, Any]) -> str:
    """Return coordinator-facing quota verdict: 'dry' | 'tight' | 'ample'.

    Derived from alert state:
    - pool_dry -> 'dry'
    - shortfall -> 'tight'
    - else -> 'ample'
    """
    if state.get("pool_dry"):
        return "dry"
    if state.get("shortfall"):
        return "tight"
    return "ample"


def step_alerts(
    state: dict[str, Any],
    metrics: dict[str, Any],
) -> tuple[dict[str, Any], list[dict[str, Any]]]:
    """Pure alert state transition step.

    Returns (new_state, actions).
    Actions have keys: type ("send" | "clear"), kind, name, signature, text, ttl, max.
    """
    new_state: dict[str, Any] = {}
    actions: list[dict[str, Any]] = []

    H0: float = metrics.get("H0", 0.0)
    zero_h: float = metrics.get("zero_h", 0.0)
    spill_15m: float = metrics.get("spill_15m", 0.0)
    spill_30m: float = metrics.get("spill_30m", 0.0)
    pool: dict[str, tuple[float, int | None]] = metrics.get("pool", {})
    B: float = metrics.get("B", 0.0)
    k: float | None = metrics.get("k")
    vertex_usd: float | None = metrics.get("vertex_usd")
    next_refill: tuple[int, float] | None = metrics.get("next_refill")

    refill_str = (
        f"Next refill: {format_dt_et(next_refill[0])}, +{next_refill[1]:.2f}.\n"
        if next_refill else "Next refill: none known.\n"
    )
    burn_str = f"burn {B:.3f}/h" + (f" (one account every ~{1 / B:.0f} h)" if B > 0 else "")
    vertex_str = (
        f", about ${round(vertex_usd)} of Vertex cash at the current rate" if vertex_usd is not None else ""
    )
    hot_accts = sorted(
        [f"{a} {u:.2f}" for a, (u, _) in pool.items() if u >= ACCT_HI]
    )
    hot_str = (
        f"Accounts at or above {ACCT_HI:.2f}: " + ", ".join(hot_accts) + ".\n"
        if hot_accts else ""
    )
    units_note = (
        "Headroom is in account-weeks: the sum over accounts of max(0, "
        f"{CAP:.2f} - u7d); teamclaude stops using an account at about {CAP:.2f}. "
        + (
            f"The Vertex $ are cloudbox's alone (devbox and the Mac spill on their own), "
            f"estimated with k(local)={round(k)}: cloudbox's notional Max $ per account-week "
            "of pool burn over the last 7 days."
            if k is not None
            else "No Vertex $ estimate: too little burn in the last 7 days to fit k."
        )
    )

    # 1. pool-dry alert
    was_dry: bool = bool(state.get("pool_dry", False))
    is_dry: bool
    if not was_dry:
        is_dry = (H0 < DRY_H) and (spill_15m > 0)
    else:
        if (H0 >= DRY_CLEAR_H) or (spill_30m == 0):
            is_dry = False
        else:
            is_dry = True

    new_state["pool_dry"] = is_dry
    if was_dry and not is_dry:
        actions.append({"type": "clear", "kind": "pool-dry", "name": "pool-dry"})
    elif is_dry:
        text = (
            "Claude Max pool is DRY: Max traffic is spilling to Vertex, which is cash.\n"
            f"${spill_15m:.2f} spilled in the last 15 min. Headroom {H0:.3f}, {burn_str}.\n"
            + hot_str
            + refill_str
            + f"Forecast: {zero_h:.1f} h dry in the next 24 h{vertex_str}.\n"
            + units_note
        )
        actions.append({
            "type": "send",
            "kind": "pool-dry",
            "name": "pool-dry",
            "signature": "quota-pool-dry",
            "text": text,
            "ttl": 900,
            "max": 14400,
        })

    # 2. shortfall alert
    was_short: bool = bool(state.get("shortfall", False))
    is_short: bool
    if not was_short:
        is_short = zero_h >= SHORT_FIRE_H
    else:
        if zero_h < SHORT_CLEAR_H:
            is_short = False
        else:
            is_short = True

    new_state["shortfall"] = is_short
    if was_short and not is_short:
        actions.append({"type": "clear", "kind": "shortfall", "name": "shortfall"})
    elif is_short and not is_dry:
        # Not sent while pool-dry is active
        text = (
            f"Claude Max pool is projected to run dry: {zero_h:.1f} h at zero headroom "
            f"in the next 24 h{vertex_str}.\n"
            f"Now: headroom {H0:.3f}, {burn_str}.\n"
            + hot_str
            + refill_str
            + units_note
        )
        actions.append({
            "type": "send",
            "kind": "shortfall",
            "name": "shortfall",
            "signature": "quota-shortfall",
            "text": text,
            "ttl": 3600,
            "max": 14400,
        })

    # 3. account-high alerts
    old_acct_high = dict(state.get("acct_high", {}))
    new_acct_high = dict(old_acct_high)

    for account, (u_eff, r7d_eff) in pool.items():
        sanitized = re.sub(r"[^A-Za-z0-9._-]", "_", account)
        name = f"acct-{sanitized}"
        sig = f"quota-acct:{account}"
        was_latched = bool(old_acct_high.get(account, False))

        if u_eff >= ACCT_HI:
            if not was_latched:
                new_acct_high[account] = True
                should_page = H0 < ACCT_PAGE_MAX_H
                if should_page:
                    reset_text = f"It resets {format_dt_et(r7d_eff)}.\n" if r7d_eff else ""
                    text = (
                        f"Claude Max account '{account}' is at u7d={u_eff:.2f} "
                        f"(warning at {ACCT_HI:.2f}; teamclaude stops using it at about {CAP:.2f}).\n"
                        + reset_text
                        + f"Pool headroom {H0:.3f} account-weeks, {burn_str}."
                    )
                    actions.append({
                        "type": "send",
                        "kind": "account-high",
                        "name": name,
                        "signature": sig,
                        "text": text,
                        "ttl": 0,
                        "max": 14400,
                    })
        elif u_eff < ACCT_REARM:
            if was_latched:
                new_acct_high[account] = False
                actions.append({
                    "type": "clear",
                    "kind": "account-high",
                    "name": name,
                })

    new_state["acct_high"] = new_acct_high
    return new_state, actions


def sum_buckets(buckets: dict[int, float], T: int, W: int) -> float:
    """Sum bucket values over window (T - W, T] with T - W <= b < T."""
    end_b = (T // STEP_MS) * STEP_MS
    start_b = end_b - W
    return sum(buckets.get(b, 0.0) for b in range(start_b, end_b, STEP_MS))


def parse_et_datetime(val: str | None, end_of_day_for_date: bool = False) -> int:
    """Parse ISO date or datetime string, interpreting naive datetimes in America/New_York.

    If given as date only (YYYY-MM-DD) and end_of_day_for_date=True, returns the next midnight ET.
    """
    if val is None or val == "now":
        return int(time.time() * 1000)
    val = val.strip()
    is_date_only = len(val) == 10 and val.count("-") == 2 and "T" not in val and " " not in val
    try:
        dt = datetime.datetime.fromisoformat(val)
    except Exception as e:
        raise ValueError(f"Invalid ISO datetime string: {val}") from e

    if is_date_only and end_of_day_for_date:
        dt = dt + datetime.timedelta(days=1)

    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=NY_TZ)
    else:
        dt = dt.astimezone(NY_TZ)
    return int(dt.timestamp() * 1000)


def load_inputs(
    conn: sqlite3.Connection,
    since_ms: int,
    host: str | None = None,
) -> tuple[list[tuple[int, str, float | None, int | None]], dict[int, float], dict[int, float]]:
    """Load samples and 5-minute buckets of spillover $ and Max $ since since_ms."""
    cur = conn.execute(
        "SELECT ts, account, u7d, r7d FROM quota_samples WHERE ts >= ? ORDER BY ts ASC, account ASC",
        (since_ms,),
    )
    samples = cur.fetchall()

    if host is not None:
        spill_cur = conn.execute(
            "SELECT (q.ts / 300000) * 300000 AS b, SUM(q.cost_usd) "
            "FROM requests q JOIN route r USING(request_id) "
            "WHERE q.ts >= ? AND r.desired = 'max' AND q.backend = 'vertex' AND q.host = ? "
            "GROUP BY b",
            (since_ms, host),
        )
        max_cur = conn.execute(
            "SELECT (ts / 300000) * 300000 AS b, SUM(cost_usd) "
            "FROM requests "
            "WHERE ts >= ? AND backend = 'max' AND host = ? "
            "GROUP BY b",
            (since_ms, host),
        )
    else:
        spill_cur = conn.execute(
            "SELECT (q.ts / 300000) * 300000 AS b, SUM(q.cost_usd) "
            "FROM requests q JOIN route r USING(request_id) "
            "WHERE q.ts >= ? AND r.desired = 'max' AND q.backend = 'vertex' "
            "GROUP BY b",
            (since_ms,),
        )
        max_cur = conn.execute(
            "SELECT (ts / 300000) * 300000 AS b, SUM(cost_usd) "
            "FROM requests "
            "WHERE ts >= ? AND backend = 'max' "
            "GROUP BY b",
            (since_ms,),
        )

    spill_buckets = {
        row[0]: float(row[1]) for row in spill_cur if row[0] is not None and row[1] is not None
    }
    max_buckets = {
        row[0]: float(row[1]) for row in max_cur if row[0] is not None and row[1] is not None
    }

    return samples, spill_buckets, max_buckets


def _enterprise_seat_reclassified(conn: sqlite3.Connection) -> bool:
    """Return True if llm-ledger has already moved enterprise-seat requests out of backend='max'."""
    try:
        row = conn.execute(
            "SELECT 1 FROM ingest_state WHERE key = 'enterprise_seat_reclassified_ts' LIMIT 1"
        ).fetchone()
        return row is not None
    except sqlite3.OperationalError:
        return False


def _is_enterprise_seat_account(acct: str | None) -> bool:
    if not acct:
        return False
    low = acct.strip().lower()
    return any(low.endswith(dom) for dom in org_config.enterprise_seat_domains())


def load_teamclaude_account_buckets(
    conn: sqlite3.Connection,
    since_ms: int,
    host: str | None = None,
) -> dict[str, dict[int, float]]:
    """Load 5-minute buckets of local teamclaude Max $ keyed by short account name.

    Returns {} if the teamclaude_usage table does not exist (older DBs).
    Short account names match quota_samples.account (local-part before '@').
    When enterprise-seat rows have already been reclassified out of requests(backend='max'),
    skip them here so subtract_excluded_max_7d does not subtract them a second time.
    """
    skip_enterprise_seat = _enterprise_seat_reclassified(conn)
    try:
        if host is not None:
            cur = conn.execute(
                "SELECT account, (ts / 300000) * 300000 AS b, SUM(cost_usd) "
                "FROM teamclaude_usage "
                "WHERE ts >= ? AND host = ? AND cost_usd IS NOT NULL "
                "GROUP BY account, b",
                (since_ms, host),
            )
        else:
            cur = conn.execute(
                "SELECT account, (ts / 300000) * 300000 AS b, SUM(cost_usd) "
                "FROM teamclaude_usage "
                "WHERE ts >= ? AND cost_usd IS NOT NULL "
                "GROUP BY account, b",
                (since_ms,),
            )
        rows = cur.fetchall()
    except sqlite3.OperationalError:
        return {}

    buckets: dict[str, dict[int, float]] = collections.defaultdict(dict)
    for acct, b, cost in rows:
        if not acct or b is None or cost is None:
            continue
        if skip_enterprise_seat and _is_enterprise_seat_account(acct):
            continue
        short_acct = acct.split("@")[0] if "@" in acct else acct
        buckets[short_acct][b] = buckets[short_acct].get(b, 0.0) + float(cost)
    return dict(buckets)


def subtract_excluded_max_7d(
    max_7d: float,
    T: int,
    excluded_accounts: set[str],
    tc_acct_buckets: dict[str, dict[int, float]],
) -> float:
    """Subtract 7-day Max $ attributable to excluded/usage-seat accounts from max_7d."""
    if not excluded_accounts or not tc_acct_buckets:
        return max_7d
    excl_short = {a.split("@")[0] if "@" in a else a for a in excluded_accounts if a}
    excl_7d = sum(
        sum_buckets(tc_acct_buckets[a], T, 7 * 24 * 3600 * 1000)
        for a in excl_short
        if a in tc_acct_buckets
    )
    return max(0.0, max_7d - excl_7d)


def load_account_map(
    path: str | None,
    warn_missing: bool = False,
) -> dict[str, str | None] | None:
    """Load remote email -> short account name map (null value = explicit ignore).

    Returns None if path is None, missing, unreadable, or invalid.
    """
    if path is None:
        return None
    expanded = os.path.expanduser(path)
    try:
        with open(expanded, "r", encoding="utf-8") as f:
            raw = json.load(f)
    except FileNotFoundError:
        if warn_missing:
            sys.stderr.write(f"quota-watch: account map not found at {expanded}\n")
        return None
    except Exception as e:
        sys.stderr.write(f"quota-watch: could not read account map {expanded}: {e}\n")
        return None

    if not isinstance(raw, dict):
        sys.stderr.write(f"quota-watch: account map {expanded} must be a JSON object\n")
        return None

    parsed: dict[str, str | None] = {}
    for k, v in raw.items():
        if not isinstance(k, str) or (v is not None and not isinstance(v, str)):
            sys.stderr.write(
                f"quota-watch: invalid entry in account map {expanded} for key {k!r}; ignoring map\n"
            )
            return None
        parsed[k] = v
    return parsed


def load_fleet_max_units(
    conn: sqlite3.Connection,
    since_ms: int,
    host: str | None = None,
) -> tuple[
    dict[str, tuple[int | None, int | None]],
    dict[int, float],
    dict[str, dict[int, float]],
    dict[str, dict[int, float]],
]:
    """Load remote coverage/watermarks and hourly Max list-price token units (opus_list_cost).

    Returns (remote_hosts_info, local_max_units, local_tc_acct_units, remote_max_acct_units),
    where remote_hosts_info maps host -> (first_hour, exported_through).
    All tables beyond `hourly` are optional so older DBs degrade cleanly.
    """
    remote_hosts_info: dict[str, tuple[int | None, int | None]] = {}
    try:
        if host is not None:
            wm_rows = conn.execute(
                "SELECT host, first_hour, exported_through FROM remote_hosts WHERE host != ?",
                (host,),
            ).fetchall()
        else:
            wm_rows = conn.execute(
                "SELECT host, first_hour, exported_through FROM remote_hosts"
            ).fetchall()
        for r_host, r_first, r_exp in wm_rows:
            remote_hosts_info[str(r_host)] = (
                int(r_first) if r_first is not None else None,
                int(r_exp) if r_exp is not None else None,
            )
    except sqlite3.OperationalError:
        pass

    local_max_units: dict[int, float] = {}
    try:
        h_rows = conn.execute(
            "SELECT hour, SUM(input), SUM(output), SUM(cache_read), SUM(cache_write) "
            "FROM hourly WHERE backend = 'max' AND hour >= ? GROUP BY hour",
            (since_ms,),
        ).fetchall()
        for h, inp, out, cr, cw in h_rows:
            if h is not None:
                local_max_units[int(h)] = oc_tags.opus_list_cost(
                    inp or 0, out or 0, cr or 0, cw or 0
                )
    except sqlite3.OperationalError:
        pass

    skip_enterprise_seat = _enterprise_seat_reclassified(conn)
    local_tc_acct_units: dict[str, dict[int, float]] = collections.defaultdict(dict)
    try:
        if host is not None:
            tc_rows = conn.execute(
                "SELECT account, hour, SUM(input), SUM(output), SUM(cache_read), "
                "SUM(cache_write_5m + cache_write_1h) "
                "FROM teamclaude_hourly WHERE host = ? AND hour >= ? "
                "GROUP BY account, hour",
                (host, since_ms),
            ).fetchall()
        else:
            tc_rows = conn.execute(
                "SELECT account, hour, SUM(input), SUM(output), SUM(cache_read), "
                "SUM(cache_write_5m + cache_write_1h) "
                "FROM teamclaude_hourly WHERE hour >= ? "
                "GROUP BY account, hour",
                (since_ms,),
            ).fetchall()
        for acct, h, inp, out, cr, cw in tc_rows:
            if not acct or h is None:
                continue
            if skip_enterprise_seat and _is_enterprise_seat_account(acct):
                continue
            short_acct = acct.split("@")[0] if "@" in acct else acct
            u = oc_tags.opus_list_cost(inp or 0, out or 0, cr or 0, cw or 0)
            local_tc_acct_units[short_acct][int(h)] = (
                local_tc_acct_units[short_acct].get(int(h), 0.0) + u
            )
    except sqlite3.OperationalError:
        pass

    remote_max_acct_units: dict[str, dict[int, float]] = collections.defaultdict(dict)
    try:
        if host is not None:
            r_rows = conn.execute(
                "SELECT account, hour, SUM(input), SUM(output), SUM(cache_read), "
                "SUM(cache_write_5m + cache_write_1h) "
                "FROM remote_hourly WHERE backend = 'max' AND host != ? AND hour >= ? "
                "GROUP BY account, hour",
                (host, since_ms),
            ).fetchall()
        else:
            r_rows = conn.execute(
                "SELECT account, hour, SUM(input), SUM(output), SUM(cache_read), "
                "SUM(cache_write_5m + cache_write_1h) "
                "FROM remote_hourly WHERE backend = 'max' AND hour >= ? "
                "GROUP BY account, hour",
                (since_ms,),
            ).fetchall()
        for acct, h, inp, out, cr, cw in r_rows:
            if h is None:
                continue
            raw_acct = acct or ""
            u = oc_tags.opus_list_cost(inp or 0, out or 0, cr or 0, cw or 0)
            remote_max_acct_units[raw_acct][int(h)] = (
                remote_max_acct_units[raw_acct].get(int(h), 0.0) + u
            )
    except sqlite3.OperationalError:
        pass

    return (
        remote_hosts_info,
        local_max_units,
        dict(local_tc_acct_units),
        dict(remote_max_acct_units),
    )


def sum_hourly_window(hourly_map: dict[int, float], w_start_ms: int, w_end_ms: int) -> float:
    """Sum hourly bucket values over [w_start_ms, w_end_ms)."""
    return sum(v for h, v in hourly_map.items() if w_start_ms <= h < w_end_ms)


def compute_fleet_share(
    w_end_ms: int,
    local_max_units: dict[int, float],
    local_tc_acct_units: dict[str, dict[int, float]],
    remote_max_acct_units: dict[str, dict[int, float]],
    account_map: dict[str, str | None],
    active_pool_accounts: set[str],
    excluded_accounts: set[str],
    warned_unmapped: set[str] | None = None,
    w_start_ms: int | None = None,
) -> float | None:
    """Compute local host's share s of fleet Max usage over [w_start_ms, w_end_ms).

    Defaults to a 7-day window [w_end_ms - 7d, w_end_ms), or a clipped window when
    w_start_ms is supplied (e.g. clipped to remote coverage start).
    Both sides are measured in oc_tags.opus_list_cost token units.
    Remote rows count only if their account maps (via account_map) to a member of
    active_pool_accounts (pool members with non-null u7d). Accounts mapped to None
    are explicitly ignored; unmapped accounts warn once to stderr and are excluded.
    Returns None if the pool is empty, if non-ignored remote rows exist but none
    match the pool, or if s < FLEET_SHARE_MIN.
    """
    if not active_pool_accounts:
        return None

    start_ms = w_end_ms - WEEK_MS if w_start_ms is None else w_start_ms
    if w_end_ms - start_ms < FLEET_MIN_COVERAGE_MS:
        return None

    local_u = sum_hourly_window(local_max_units, start_ms, w_end_ms)
    if excluded_accounts and local_tc_acct_units:
        excl_short = {a.split("@")[0] if "@" in a else a for a in excluded_accounts if a}
        excl_u = sum(
            sum_hourly_window(local_tc_acct_units[a], start_ms, w_end_ms)
            for a in excl_short
            if a in local_tc_acct_units
        )
        local_u = max(0.0, local_u - excl_u)

    remote_u = 0.0
    remote_non_ignored_u = 0.0
    for raw_acct, h_map in remote_max_acct_units.items():
        u = sum_hourly_window(h_map, start_ms, w_end_ms)
        if u <= 0.0:
            continue
        if raw_acct not in account_map:
            remote_non_ignored_u += u
            if warned_unmapped is None or raw_acct not in warned_unmapped:
                if warned_unmapped is not None:
                    warned_unmapped.add(raw_acct)
                sys.stderr.write(
                    f"quota-watch: unmapped remote account {raw_acct!r}; excluding from fleet k\n"
                )
            continue
        mapped = account_map[raw_acct]
        if mapped is None:
            continue
        remote_non_ignored_u += u
        if mapped in active_pool_accounts:
            remote_u += u

    if remote_non_ignored_u > 0.0 and remote_u <= 0.0:
        return None

    fleet_u = local_u + remote_u
    if local_u <= 0.0 or fleet_u <= 0.0:
        return None
    s = local_u / fleet_u
    if s < FLEET_SHARE_MIN:
        return None
    return s


def _valid_hold(hold_state: Any, T: int) -> float | None:
    """Return held k_fleet if hold_state is valid and <= FLEET_K_HOLD_MS old."""
    if not isinstance(hold_state, dict):
        return None
    kf = _safe_float(hold_state.get("k_fleet"))
    ts = _safe_int(hold_state.get("ts"))
    if kf is None or kf <= 0.0 or ts is None:
        return None
    age_ms = T - ts
    if 0 <= age_ms <= FLEET_K_HOLD_MS:
        return kf
    return None


def _parse_host_list(hosts: str | Sequence[str] | None) -> list[str]:
    if hosts is None:
        return []
    if isinstance(hosts, str):
        return [h.strip() for h in hosts.split(",") if h.strip()]
    return [str(h).strip() for h in hosts if str(h).strip()]


def resolve_fleet_k(
    k_local: float | None,
    T: int,
    remote_watermarks: dict[str, int | None | tuple[int | None, int | None]],
    local_max_units: dict[int, float],
    local_tc_acct_units: dict[str, dict[int, float]],
    remote_max_acct_units: dict[str, dict[int, float]],
    account_map: dict[str, str | None] | None,
    active_pool_accounts: set[str],
    excluded_accounts: set[str],
    hold_state: Any,
    fleet_k_enabled: bool,
    warned_unmapped: set[str] | None = None,
    required_hosts: Sequence[str] | None = None,
) -> tuple[float | None, float | None, str, dict[str, Any] | None]:
    """Resolve (k_burn, k_fleet_recorded, k_scope, new_hold_state).

    `remote_watermarks` maps host -> exported_through OR host -> (first_hour, exported_through).
    When `required_hosts` is non-empty (e.g. `--alert-stale-hosts`, defaulting to `devbox`),
    only those hosts gate watermark lag (so a legitimately sleeping Mac does not trigger holds);
    otherwise all remote hosts in `remote_watermarks` are gated.
    The share window ends at the oldest gated watermark (capped at T) and starts at
    max(w_end - 7d, max_first_hour_of_gated_hosts) so both sides are compared over identical
    coverage. When gated watermarks lag (>3h) or fresh computation fails, holds the last good
    k_fleet for up to FLEET_K_HOLD_MS (48 h) without refreshing its timestamp, then falls back
    to k_local.
    """
    if k_local is None:
        return None, None, "local", hold_state if isinstance(hold_state, dict) else None

    # Normalize remote_watermarks values to (first_hour, exported_through)
    norm_hosts: dict[str, tuple[int | None, int | None]] = {}
    for h, val in remote_watermarks.items():
        if isinstance(val, tuple):
            norm_hosts[h] = (val[0], val[1])
        else:
            norm_hosts[h] = (None, val)

    gated = [h for h in (required_hosts or []) if h]
    if not gated:
        gated = list(norm_hosts.keys())

    watermarks_fresh = False
    oldest_wm: int | None = None
    max_first_hour: int | None = None
    if account_map is not None and gated and all(
        h in norm_hosts and norm_hosts[h][1] is not None for h in gated
    ):
        wm_vals = [norm_hosts[h][1] for h in gated if norm_hosts[h][1] is not None]
        oldest_wm = min(wm_vals)
        first_vals = [norm_hosts[h][0] for h in gated if norm_hosts[h][0] is not None]
        if first_vals:
            max_first_hour = max(first_vals)
        if T - oldest_wm <= FLEET_WATERMARK_LAG_MS:
            watermarks_fresh = True

    if watermarks_fresh and oldest_wm is not None and account_map is not None:
        w_end_ms = (min(T, oldest_wm) // HOUR_MS) * HOUR_MS
        w_start_ms = w_end_ms - WEEK_MS
        if max_first_hour is not None and max_first_hour > w_start_ms:
            w_start_ms = max_first_hour
        s = compute_fleet_share(
            w_end_ms=w_end_ms,
            w_start_ms=w_start_ms,
            local_max_units=local_max_units,
            local_tc_acct_units=local_tc_acct_units,
            remote_max_acct_units=remote_max_acct_units,
            account_map=account_map,
            active_pool_accounts=active_pool_accounts,
            excluded_accounts=excluded_accounts,
            warned_unmapped=warned_unmapped,
        )
        if s is not None:
            k_fleet = k_local / s
            new_hold = {"k_fleet": k_fleet, "ts": T}
            if fleet_k_enabled:
                return k_fleet, k_fleet, "fleet", new_hold
            return k_local, k_fleet, "local(fleet)", new_hold

    held_k = _valid_hold(hold_state, T)
    if held_k is not None:
        kept_hold = {"k_fleet": held_k, "ts": int(hold_state["ts"])}
        if fleet_k_enabled:
            return held_k, held_k, "fleet-held", kept_hold
        return k_local, held_k, "local(fleet-held)", kept_hold

    return k_local, None, "local", None


def load_or_seed_state(
    state_path: str,
    pool: dict[str, tuple[float, int | None]],
) -> tuple[dict[str, Any], bool]:
    """Load state.json; if missing or corrupt, warn on stderr, start fresh, and seed acct_high silently."""
    is_fresh = False
    state: dict[str, Any] = {}
    if not os.path.exists(state_path):
        is_fresh = True
        sys.stderr.write("quota-watch: state missing or corrupt (file not found); starting fresh\n")
    else:
        try:
            with open(state_path, "r", encoding="utf-8") as f:
                raw = json.load(f)
            if not isinstance(raw, dict):
                is_fresh = True
                sys.stderr.write("quota-watch: state missing or corrupt (not a dict); starting fresh\n")
            elif not isinstance(raw.get("acct_high"), dict):
                is_fresh = True
                sys.stderr.write("quota-watch: state missing or corrupt (acct_high not a dict); starting fresh\n")
            else:
                state = raw
        except Exception as e:
            is_fresh = True
            sys.stderr.write(f"quota-watch: state missing or corrupt ({e}); starting fresh\n")

    if is_fresh:
        state = {
            "pool_dry": False,
            "shortfall": False,
            "acct_high": {},
        }
        for account, (u_eff, _) in pool.items():
            if u_eff >= ACCT_HI:
                state["acct_high"][account] = True

    return state, is_fresh


def ensure_quota_watch_columns(conn: Any) -> None:
    """Ensure verdict, k_fleet, and k_scope exist on quota_watch_runs (in that order)."""
    cols = [row[1] for row in conn.execute("PRAGMA table_info(quota_watch_runs)").fetchall()]
    for col_name, col_type in (
        ("verdict", "TEXT"),
        ("k_fleet", "REAL"),
        ("k_scope", "TEXT"),
    ):
        if col_name not in cols:
            try:
                conn.execute(f"ALTER TABLE quota_watch_runs ADD COLUMN {col_name} {col_type}")
                cols.append(col_name)
            except sqlite3.OperationalError as e:
                if "duplicate column name" in str(e).lower():
                    pass
                else:
                    raise


def ensure_verdict_column(conn: Any) -> None:
    """Ensure the 'verdict' (and trailing fleet-k) columns exist on quota_watch_runs."""
    ensure_quota_watch_columns(conn)


def _normalize_run_row(row: Sequence[Any]) -> tuple[Any, ...]:
    """Pad a 14-, 15-, or 16-element run tuple with trailing None to 17 elements."""
    t = tuple(row)
    if len(t) < 17:
        t = t + (None,) * (17 - len(t))
    return t


def record_run(
    db: str,
    row: dict[str, Any] | Sequence[Any],
    path: list[tuple[int, float]] | None = None,
    timeout: float | None = None,
) -> None:
    """Record quota watch run and forecast path in the ledger.

    Best-effort: catches sqlite3.Error, OSError, and ImportError, writes warning to stderr, returns.
    """
    t = RECORD_TIMEOUT_S if timeout is None else timeout
    try:
        from llm_ledger import QUOTA_WATCH_SCHEMA_SQL

        if isinstance(row, dict):
            row_tuple = (
                row["ts"],
                row["h0"],
                row["burn_h"],
                row.get("burn_6h"),
                row.get("burn_24h"),
                row.get("spill_6h"),
                row.get("spill_24h"),
                row.get("k"),
                row["zero_h"],
                row.get("vertex_usd"),
                row.get("next_refill_ts"),
                row.get("next_refill_amt"),
                row["pool_n"],
                row.get("source", "live"),
                row.get("verdict"),
                row.get("k_fleet"),
                row.get("k_scope"),
            )
            run_ts = row["ts"]
        else:
            row_tuple = _normalize_run_row(row)
            run_ts = row_tuple[0]

        conn = sqlite3.connect(db, timeout=t)
        try:
            with conn:
                for stmt in QUOTA_WATCH_SCHEMA_SQL.strip().split(";"):
                    stmt = stmt.strip()
                    if stmt:
                        conn.execute(stmt)
                ensure_quota_watch_columns(conn)
                conn.execute(
                    """INSERT OR REPLACE INTO quota_watch_runs (
  ts, h0, burn_h, burn_6h, burn_24h, spill_6h, spill_24h,
  k, zero_h, vertex_usd, next_refill_ts, next_refill_amt,
  pool_n, source, verdict, k_fleet, k_scope) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)""",
                    row_tuple,
                )
                if path:
                    conn.execute("DELETE FROM quota_forecast")
                    forecast_rows = [(t, h, run_ts) for t, h in path]
                    conn.executemany(
                        "INSERT INTO quota_forecast (ts, headroom, run_ts) VALUES (?, ?, ?)",
                        forecast_rows,
                    )
        finally:
            conn.close()
    except (sqlite3.Error, OSError, ImportError) as e:
        sys.stderr.write(f"quota-watch: could not record run: {e}\n")
        return


def record_replay_runs(
    db: str,
    rows: list[tuple[Any, ...]],
    timeout: float | None = None,
) -> tuple[int, int]:
    """Record replay runs into quota_watch_runs using INSERT OR IGNORE and backfill verdicts.

    Returns the number of rows inserted and verdicts filled, and prints the counts.
    """
    if not rows:
        print("quota-replay: recorded 0 rows, filled 0 verdicts")
        return (0, 0)
    from llm_ledger import QUOTA_WATCH_SCHEMA_SQL

    t = RECORD_TIMEOUT_S if timeout is None else timeout
    try:
        conn = sqlite3.connect(db, timeout=t)
        try:
            with conn:
                for stmt in QUOTA_WATCH_SCHEMA_SQL.strip().split(";"):
                    stmt = stmt.strip()
                    if stmt:
                        conn.execute(stmt)
                ensure_quota_watch_columns(conn)
                changes_before_insert = conn.total_changes
                norm_rows = [_normalize_run_row(r) for r in rows]
                conn.executemany(
                    """INSERT OR IGNORE INTO quota_watch_runs (
  ts, h0, burn_h, burn_6h, burn_24h, spill_6h, spill_24h,
  k, zero_h, vertex_usd, next_refill_ts, next_refill_amt,
  pool_n, source, verdict, k_fleet, k_scope) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)""",
                    norm_rows,
                )
                inserted = conn.total_changes - changes_before_insert

                changes_before_fill = conn.total_changes
                update_params = [
                    (r[14], r[0])
                    for r in norm_rows
                    if len(r) > 14 and r[14] is not None
                ]
                conn.executemany(
                    "UPDATE quota_watch_runs SET verdict=? WHERE ts=? AND verdict IS NULL",
                    update_params,
                )
                filled = conn.total_changes - changes_before_fill
        finally:
            conn.close()
    except (sqlite3.Error, OSError) as e:
        sys.stderr.write(f"quota-replay: could not record: {e}\n")
        raise QuotaRecordError(str(e)) from e
    print(f"quota-replay: recorded {inserted} rows, filled {filled} verdicts")
    return (inserted, filled)


def _handle_alert(
    state_dir: str,
    alert_filename: str,
    name: str,
    text: str | None,
    ttl: str = "3600",
    max_ttl: str = "14400",
    alert_cmd: str | None = None,
) -> None:
    alert_file = os.path.join(state_dir, alert_filename)
    if text is not None:
        if alert_cmd:
            argv = [
                alert_cmd,
                alert_file,
                name,
                text,
                str(ttl),
                str(max_ttl),
            ]
            try:
                res = subprocess.run(argv, timeout=60)
                if res.returncode != 0:
                    sys.stderr.write(f"warning: alert command exited with code {res.returncode}: {argv}\n")
            except subprocess.TimeoutExpired:
                sys.stderr.write(f"warning: alert command timed out after 60s: {argv}\n")
        else:
            print(f"would-alert: {name} ttl={ttl} max={max_ttl} text={text}")
    else:
        if os.path.exists(alert_file):
            try:
                os.remove(alert_file)
            except OSError:
                pass


def run_live(
    db: str,
    state_dir: str,
    alert_cmd: str | None = None,
    now: float | None = None,
    excluded: set[str] | None = None,
    host: str | None = None,
    alert_stale_hosts: str | Sequence[str] | None = "devbox",
    outlook_pushed_file: str | None = None,
    fleet_k: bool = False,
    account_map: str | None = None,
) -> int:
    """Run live quota watch check."""
    host = host or socket.gethostname()
    conn = sqlite3.connect(f"file:{db}?mode=ro", uri=True, timeout=30.0)
    try:
        if _enterprise_seat_reclassified(conn):
            # Seat rows are skipped by account below, which needs the org config.
            # Fail here, before any alert is sent or any run recorded; a host whose
            # ledger never reclassified seat rows (no secret) is unaffected.
            org_config.enterprise_seat_domains()

        row = conn.execute("SELECT max(ts) FROM quota_samples").fetchone()
        T: int | None = row[0] if (row and row[0] is not None) else None

        # cfp freshness only: aigateway Gemini rows (backend 'vertex-gemini') are
        # polled by a separate step and would otherwise mask a stalled cfp tail.
        req_row = conn.execute(
            "SELECT max(ts) FROM requests WHERE host = ? AND COALESCE(backend, '') <> 'vertex-gemini'",
            (host,),
        ).fetchone()
        req_T: int | None = req_row[0] if (req_row and req_row[0] is not None) else None

        if now is None:
            now_ms = int(time.time() * 1000)
        elif now < 1e11:
            now_ms = int(now * 1000)
        else:
            now_ms = int(now)

        # Blind-spot alert check:
        # if now - T > BLIND_MS = 60 min, OR newest requests.ts for host is older than now - 60 min
        blind_reasons: list[str] = []
        if T is None:
            blind_reasons.append("quota_samples has no rows")
        elif now_ms - T > BLIND_MS:
            stale_s_min = (now_ms - T) / 60000.0
            blind_reasons.append(f"quota_samples is {stale_s_min:.1f} min old")

        if req_T is None:
            blind_reasons.append(f"requests for host '{host}' has no rows")
        elif now_ms - req_T > BLIND_MS:
            stale_r_min = (now_ms - req_T) / 60000.0
            blind_reasons.append(f"requests for host '{host}' is {stale_r_min:.1f} min old")

        if blind_reasons:
            stale_desc = " and ".join(blind_reasons)
            blind_text = (
                f"Claude Max quota watch blind spot: {stale_desc} (threshold {BLIND_MS // 60000} min). "
                "Quota alerts are not trustworthy until it recovers."
            )
        else:
            blind_text = None
        _handle_alert(state_dir, "blind.alert", "quota-watch-blind", blind_text, alert_cmd=alert_cmd)

        # Gemini (aigateway) feed: the writer records poll failures instead of
        # failing (so they cannot suspend this unit), and they are paged here
        # under their own name once they have lasted 30 min. The model-switch
        # controller's Neon cap reads this feed (bead eng-agent-platform-ul4.28.4).
        try:
            gw = dict(conn.execute(
                "SELECT key, value FROM ingest_state WHERE key IN "
                "('gateway_status', 'gateway_error', 'gateway_error_since_ms')"
            ).fetchall())
            gw_text = None
            if gw.get("gateway_status") == "error" and gw.get("gateway_error_since_ms"):
                age_ms = now_ms - int(gw["gateway_error_since_ms"])
                if age_ms > GATEWAY_FEED_ALERT_MS:
                    gw_text = (
                        f"Gemini spend feed stale: llm-ledger has failed to read aigateway's ledger for "
                        f"{age_ms // 60000} min ({gw.get('gateway_error', '?')[:200]}). Neon spend is "
                        "uncounted, so the model-switch Neon cap reads an incomplete feed. Check: "
                        "journalctl -u llm-ledger.service -n 50; docker ps | grep dev-postgres"
                    )
            _handle_alert(state_dir, "gemini-feed.alert", "gemini-feed-stale", gw_text, alert_cmd=alert_cmd)
        except Exception as e:
            sys.stderr.write(f"quota-watch: gemini feed check failed: {e}\n")

        # Fleet-stale alert check:
        try:
            if alert_stale_hosts is None:
                stale_hosts_list: list[str] = []
            elif isinstance(alert_stale_hosts, str):
                stale_hosts_list = [h.strip() for h in alert_stale_hosts.split(",") if h.strip()]
            else:
                stale_hosts_list = [str(h).strip() for h in alert_stale_hosts if str(h).strip()]

            if stale_hosts_list:
                host_watermarks: dict[str, int | None] = {}
                table_exists = False
                try:
                    rows = conn.execute("SELECT host, exported_through FROM remote_hosts").fetchall()
                    host_watermarks = {r[0]: r[1] for r in rows}
                    table_exists = True
                except sqlite3.OperationalError:
                    pass

                stale_entries: list[str] = []
                for h in stale_hosts_list:
                    if not table_exists or h not in host_watermarks or host_watermarks[h] is None:
                        stale_entries.append(f"host '{h}' has no export watermark")
                    else:
                        exp = host_watermarks[h]
                        assert exp is not None
                        age_ms = now_ms - exp
                        if age_ms > 3 * 3600 * 1000:
                            age_h = age_ms / 3600000.0
                            stale_entries.append(f"host '{h}' is {age_h:.1f}h old")

                if stale_entries:
                    stale_desc = "; ".join(stale_entries)
                    subject = "That host's" if len(stale_entries) == 1 else "Those hosts'"
                    fleet_text = (
                        f"Fleet telemetry stale: {stale_desc} (threshold 3h). "
                        f"{subject} quota-telemetry export or its GitHub key may be broken; "
                        "devbox's quota verdict sync uses the same key, so devbox may also read quota unknown."
                    )
                else:
                    fleet_text = None
                _handle_alert(state_dir, "fleet-stale.alert", "fleet-stale", fleet_text, alert_cmd=alert_cmd)
        except Exception as e:
            sys.stderr.write(f"quota-watch: fleet check failed: {e}\n")

        # Outlook-stale alert check:
        try:
            if outlook_pushed_file is not None:
                pushed_path = os.path.expanduser(outlook_pushed_file)
                if not os.path.exists(pushed_path):
                    outlook_text = (
                        "cloudbox hasn't published its quota outlook (file missing); "
                        "devbox reads quota unknown after 20 min"
                    )
                else:
                    try:
                        mtime = os.path.getmtime(pushed_path)
                        now_s = now_ms / 1000.0
                        age_s = now_s - mtime
                        if age_s > 15 * 60:
                            age_min = int(age_s / 60.0)
                            outlook_text = (
                                f"cloudbox hasn't published its quota outlook for {age_min} min; "
                                "devbox reads quota unknown after 20 min"
                            )
                        else:
                            outlook_text = None
                    except OSError as e:
                        outlook_text = (
                            f"cloudbox hasn't published its quota outlook (error reading file: {e}); "
                            "devbox reads quota unknown after 20 min"
                        )
                _handle_alert(state_dir, "outlook-stale.alert", "outlook-stale", outlook_text, alert_cmd=alert_cmd)
        except Exception as e:
            sys.stderr.write(f"quota-watch: fleet check failed: {e}\n")

        # 20-min stale skip
        if T is None:
            print("quota-watch: no quota samples found; skipping")
            return 0

        if now_ms - T > STALE_INPUT_MS:
            stale_min = (now_ms - T) / 60000.0
            print(f"quota-watch: stale input (last sample T was {stale_min:.1f} min ago); skipping")
            return 0

        since_ms = T - 8 * 24 * 3600 * 1000
        samples, spill_buckets, max_buckets = load_inputs(conn, since_ms, host=host)
        tc_acct_buckets = load_teamclaude_account_buckets(conn, since_ms, host=host)
        (
            remote_watermarks,
            local_max_units,
            local_tc_acct_units,
            remote_max_acct_units,
        ) = load_fleet_max_units(conn, since_ms, host=host)
    finally:
        conn.close()

    acc = Accumulator(excluded=excluded)
    tracker = PoolTracker(excluded=excluded)

    samples_by_tick: dict[int, list[tuple[str, float | None, int | None]]] = collections.defaultdict(list)
    for ts, a, u, r in samples:
        samples_by_tick[ts].append((a, u, r))

    for ts in sorted(samples_by_tick):
        rows = samples_by_tick[ts]
        tracker.feed_tick(ts, rows)
        for a, u, r in rows:
            acc.feed(ts, a, u, r)

    pool = tracker.pool()
    state_path = os.path.join(state_dir, "state.json")
    state, is_fresh = load_or_seed_state(state_path, pool)

    H0 = sum(max(0.0, CAP - u) for u, _ in pool.values())
    burn_7d = acc.burn(T, 7 * 24 * 3600 * 1000)
    max_7d = subtract_excluded_max_7d(
        sum_buckets(max_buckets, T, 7 * 24 * 3600 * 1000),
        T,
        tracker.excluded_accounts(),
        tc_acct_buckets,
    )
    k = estimate_k(burn_7d, max_7d)

    acct_map_data = load_account_map(account_map, warn_missing=fleet_k)
    warned_unmapped: set[str] = set()
    required_fleet_hosts = _parse_host_list(alert_stale_hosts)
    k_burn, k_fleet_val, k_scope, new_fleet_k_hold = resolve_fleet_k(
        k_local=k,
        T=T,
        remote_watermarks=remote_watermarks,
        local_max_units=local_max_units,
        local_tc_acct_units=local_tc_acct_units,
        remote_max_acct_units=remote_max_acct_units,
        account_map=acct_map_data,
        active_pool_accounts=set(pool.keys()),
        excluded_accounts=tracker.excluded_accounts(),
        hold_state=state.get("fleet_k_hold"),
        fleet_k_enabled=fleet_k,
        warned_unmapped=warned_unmapped,
        required_hosts=required_fleet_hosts,
    )

    burn_6h = acc.burn(T, 6 * 3600 * 1000)
    burn_24h = acc.burn(T, 24 * 3600 * 1000)
    spill_6h = sum_buckets(spill_buckets, T, 6 * 3600 * 1000)
    spill_24h = sum_buckets(spill_buckets, T, 24 * 3600 * 1000)
    B = burn_rate(burn_6h, burn_24h, spill_6h, spill_24h, k_burn)

    all_refills = [
        (max(r, T + STEP_MS), min(u, CAP))
        for _, (u, r) in pool.items()
        if r is not None
    ]
    forecast_path: list[tuple[int, float]] = []
    # vertex_usd always uses k (local): cloudbox's $ per fleet account-week
    zero_h, vertex_usd, next_refill = forecast(H0, B, all_refills, k, T, path=forecast_path)

    spill_15m = sum_buckets(spill_buckets, T, 15 * 60 * 1000)
    spill_30m = sum_buckets(spill_buckets, T, 30 * 60 * 1000)

    metrics = {
        "H0": H0,
        "zero_h": zero_h,
        "spill_15m": spill_15m,
        "spill_30m": spill_30m,
        "pool": pool,
        "B": B,
        "k": k,
        "vertex_usd": vertex_usd,
        "next_refill": next_refill,
        "T": T,
    }

    new_state, actions = step_alerts(state, metrics)
    if new_fleet_k_hold is not None:
        new_state["fleet_k_hold"] = new_fleet_k_hold

    # Persist state atomically
    os.makedirs(state_dir, exist_ok=True)
    tmp_fd, tmp_path = tempfile.mkstemp(prefix="state-", suffix=".tmp", dir=state_dir)
    with os.fdopen(tmp_fd, "w", encoding="utf-8") as f:
        json.dump(new_state, f)
    os.replace(tmp_path, state_path)

    # Process actions
    for action in actions:
        alert_file = os.path.join(state_dir, f"{action['name']}.alert")
        if action["type"] == "clear":
            if os.path.exists(alert_file):
                try:
                    os.remove(alert_file)
                except OSError:
                    pass
        elif action["type"] == "send":
            if alert_cmd:
                argv = [
                    alert_cmd,
                    alert_file,
                    action["signature"],
                    action["text"],
                    str(action["ttl"]),
                    str(action["max"]),
                ]
                try:
                    res = subprocess.run(argv, timeout=60)
                    if res.returncode != 0:
                        sys.stderr.write(f"warning: alert command exited with code {res.returncode}: {argv}\n")
                except subprocess.TimeoutExpired:
                    sys.stderr.write(f"warning: alert command timed out after 60s: {argv}\n")
            else:
                print(f"would-alert: {action['signature']} ttl={action['ttl']} max={action['max']} text={action['text']}")

    # Record run and forecast path in the ledger (best-effort)
    run_row = {
        "ts": T,
        "h0": H0,
        "burn_h": B,
        "burn_6h": burn_6h,
        "burn_24h": burn_24h,
        "spill_6h": spill_6h,
        "spill_24h": spill_24h,
        "k": k,
        "zero_h": zero_h,
        "vertex_usd": vertex_usd,
        "next_refill_ts": next_refill[0] if next_refill else None,
        "next_refill_amt": next_refill[1] if next_refill else None,
        "pool_n": len(pool),
        "source": "live",
        "verdict": verdict_from_state(new_state),
        "k_fleet": k_fleet_val,
        "k_scope": k_scope,
    }
    record_run(db, run_row, forecast_path)

    # Print summary line
    t_et = datetime.datetime.fromtimestamp(T / 1000, tz=NY_TZ).strftime("%Y-%m-%d %H:%M")
    k_str = str(round(k)) if k is not None else "none"
    kf_part = (
        f" k(fleet)={round(k_fleet_val)}[{k_scope}]"
        if k_fleet_val is not None
        else (f" k_scope={k_scope}" if fleet_k else "")
    )
    v_str = f"${round(vertex_usd)}" if vertex_usd is not None else "none"
    pool_dry_str = "yes" if new_state.get("pool_dry") else "no"
    short_str = "yes" if new_state.get("shortfall") else "no"
    acct_hi_cnt = sum(1 for v in new_state.get("acct_high", {}).values() if v)

    print(
        f"quota-watch T={t_et} headroom={H0:.2f} burn={B:.3f}/h k(local)={k_str}{kf_part} "
        f"dry_h={zero_h:.1f} vertex≈{v_str} pool_dry={pool_dry_str} short={short_str} acct_hi={acct_hi_cnt}"
    )
    return 0


@dataclasses.dataclass
class VerdictEpisode:
    verdict: str
    start_ts: int
    end_ts: int
    duration_h: float
    peak_forecast_usd: float | None
    actual_spillover_usd: float
    is_open: bool = False

    def __getitem__(self, key: str) -> Any:
        return getattr(self, key)


def verdict_episodes(
    rows: list[tuple[Any, ...]] | list[dict[str, Any]],
    spill_buckets: dict[int, float] | None = None,
) -> list[VerdictEpisode]:
    """Group contiguous tight and dry episodes from replay rows."""
    episodes: list[VerdictEpisode] = []
    current_verdict: str | None = None
    episode_rows: list[tuple[int, float | None]] = []

    def flush_episode(is_open: bool) -> None:
        nonlocal current_verdict, episode_rows
        if not current_verdict or not episode_rows:
            return
        start_ts = episode_rows[0][0]
        end_ts = episode_rows[-1][0]
        duration_h = (end_ts - start_ts) / 3600_000.0
        forecasts = [v for _, v in episode_rows if v is not None]
        peak_forecast_usd = max(forecasts) if forecasts else None
        actual_spillover = 0.0
        if spill_buckets:
            start_b = (start_ts // STEP_MS) * STEP_MS
            window_end = end_ts + 24 * 3600 * 1000
            actual_spillover = sum(
                cost for b, cost in spill_buckets.items()
                if start_b <= b <= window_end
            )
        episodes.append(
            VerdictEpisode(
                verdict=current_verdict,
                start_ts=start_ts,
                end_ts=end_ts,
                duration_h=duration_h,
                peak_forecast_usd=peak_forecast_usd,
                actual_spillover_usd=actual_spillover,
                is_open=is_open,
            )
        )
        current_verdict = None
        episode_rows = []

    for r in rows:
        if isinstance(r, dict):
            ts = r["ts"]
            v = r.get("verdict")
            v_usd = r.get("vertex_usd")
        else:
            ts = r[0]
            v = r[14] if len(r) > 14 else None
            v_usd = r[9] if len(r) > 9 else None

        if v in ("tight", "dry"):
            if current_verdict == v:
                if episode_rows and (ts - episode_rows[-1][0] > STALE_INPUT_MS):
                    flush_episode(is_open=False)
                    current_verdict = v
                    episode_rows = [(ts, v_usd)]
                else:
                    episode_rows.append((ts, v_usd))
            else:
                if current_verdict:
                    flush_episode(is_open=False)
                current_verdict = v
                episode_rows = [(ts, v_usd)]
        else:
            if current_verdict:
                flush_episode(is_open=False)

    if current_verdict:
        flush_episode(is_open=True)

    return episodes


def format_verdict_episode(ep: VerdictEpisode) -> str:
    """Format one verdict episode into a summary line."""
    start_str = format_dt_et(ep.start_ts)
    end_str = format_dt_et(ep.end_ts)
    open_str = ", open" if ep.is_open else ""
    v_forecast = f"${round(ep.peak_forecast_usd)}" if ep.peak_forecast_usd is not None else "none"
    actual_spill = f"${ep.actual_spillover_usd:.2f}"
    return (
        f"episode {ep.verdict}: {start_str} to {end_str} "
        f"({ep.duration_h:.1f}h{open_str}) · "
        f"peak forecast {v_forecast} · "
        f"actual spillover (+24h) {actual_spill}"
    )


def format_verdict_episodes(episodes: list[VerdictEpisode]) -> list[str]:
    """Format all verdict episodes with a header explaining non-additive evaluation windows."""
    if not episodes:
        return []
    lines = [
        "--- Quota episodes (actual spillover evaluated over [start, end+24h]; windows may overlap, non-additive) ---"
    ]
    for ep in episodes:
        lines.append(format_verdict_episode(ep))
    return lines


def replay(
    db: str,
    since_ms: int,
    until_ms: int,
    excluded: set[str] | None = None,
    host: str | None = None,
    record: bool = False,
    fleet_k: bool = False,
    account_map: str | None = None,
    alert_stale_hosts: str | Sequence[str] | None = "devbox",
) -> list[ReplayEvent]:
    """Replay quota watch evaluation tick-by-tick."""
    host = host or socket.gethostname()
    conn = sqlite3.connect(f"file:{db}?mode=ro", uri=True, timeout=30.0)
    try:
        warmup_since = since_ms - 8 * 24 * 3600 * 1000
        samples, spill_buckets, max_buckets = load_inputs(conn, warmup_since, host=host)
        tc_acct_buckets = load_teamclaude_account_buckets(conn, warmup_since, host=host)
        (
            remote_watermarks,
            local_max_units,
            local_tc_acct_units,
            remote_max_acct_units,
        ) = load_fleet_max_units(conn, warmup_since, host=host)
    finally:
        conn.close()

    acct_map_data = load_account_map(account_map, warn_missing=fleet_k)
    warned_unmapped: set[str] = set()
    fleet_k_hold: dict[str, Any] | None = None

    samples_by_tick: dict[int, list[tuple[str, float | None, int | None]]] = collections.defaultdict(list)
    for ts, a, u, r in samples:
        samples_by_tick[ts].append((a, u, r))

    acc = Accumulator(excluded=excluded)
    tracker = PoolTracker(excluded=excluded)
    alert_state: dict[str, Any] = {}
    events: list[ReplayEvent] = []
    replay_rows: list[tuple[Any, ...]] = []

    for T in sorted(samples_by_tick):
        rows = samples_by_tick[T]
        tracker.feed_tick(T, rows)
        for a, u, r in rows:
            acc.feed(T, a, u, r)

        if T < since_ms:
            continue
        if T > until_ms:
            break

        pool = tracker.pool()
        H0 = sum(max(0.0, CAP - u) for u, _ in pool.values())
        burn_7d = acc.burn(T, 7 * 24 * 3600 * 1000)
        max_7d = subtract_excluded_max_7d(
            sum_buckets(max_buckets, T, 7 * 24 * 3600 * 1000),
            T,
            tracker.excluded_accounts(),
            tc_acct_buckets,
        )
        k = estimate_k(burn_7d, max_7d)
        k_burn, k_fleet_val, k_scope, fleet_k_hold = resolve_fleet_k(
            k_local=k,
            T=T,
            remote_watermarks=remote_watermarks,
            local_max_units=local_max_units,
            local_tc_acct_units=local_tc_acct_units,
            remote_max_acct_units=remote_max_acct_units,
            account_map=acct_map_data,
            active_pool_accounts=set(pool.keys()),
            excluded_accounts=tracker.excluded_accounts(),
            hold_state=fleet_k_hold,
            fleet_k_enabled=fleet_k,
            warned_unmapped=warned_unmapped,
            required_hosts=_parse_host_list(alert_stale_hosts),
        )

        burn_6h = acc.burn(T, 6 * 3600 * 1000)
        burn_24h = acc.burn(T, 24 * 3600 * 1000)
        spill_6h = sum_buckets(spill_buckets, T, 6 * 3600 * 1000)
        spill_24h = sum_buckets(spill_buckets, T, 24 * 3600 * 1000)
        B = burn_rate(burn_6h, burn_24h, spill_6h, spill_24h, k_burn)

        all_refills = [
            (max(r, T + STEP_MS), min(u, CAP))
            for _, (u, r) in pool.items()
            if r is not None
        ]
        zero_h, vertex_usd, next_refill = forecast(H0, B, all_refills, k, T)

        spill_15m = sum_buckets(spill_buckets, T, 15 * 60 * 1000)
        spill_30m = sum_buckets(spill_buckets, T, 30 * 60 * 1000)

        metrics = {
            "H0": H0,
            "zero_h": zero_h,
            "spill_15m": spill_15m,
            "spill_30m": spill_30m,
            "pool": pool,
            "B": B,
            "k": k,
            "vertex_usd": vertex_usd,
            "next_refill": next_refill,
            "T": T,
        }

        new_alert_state, _ = step_alerts(alert_state, metrics)
        verdict = verdict_from_state(new_alert_state)

        replay_rows.append(
            (
                T,
                H0,
                B,
                burn_6h,
                burn_24h,
                spill_6h,
                spill_24h,
                k,
                zero_h,
                vertex_usd,
                next_refill[0] if next_refill else None,
                next_refill[1] if next_refill else None,
                len(pool),
                "replay",
                verdict,
                k_fleet_val,
                k_scope,
            )
        )

        # Detect transitions
        was_dry = bool(alert_state.get("pool_dry", False))
        is_dry = bool(new_alert_state.get("pool_dry", False))
        if not was_dry and is_dry:
            events.append(ReplayEvent(ts=T, kind="pool-dry", action="fire", metrics={"H0": H0, "spill_15m": spill_15m}))
        elif was_dry and not is_dry:
            events.append(ReplayEvent(ts=T, kind="pool-dry", action="clear", metrics={"H0": H0}))

        was_short = bool(alert_state.get("shortfall", False))
        is_short = bool(new_alert_state.get("shortfall", False))
        if not was_short and is_short:
            events.append(ReplayEvent(ts=T, kind="shortfall", action="fire", metrics={"zero_h": zero_h, "H0": H0, "B": B, "k": k}))
        elif was_short and not is_short:
            events.append(ReplayEvent(ts=T, kind="shortfall", action="clear", metrics={"zero_h": zero_h}))

        old_acct = alert_state.get("acct_high", {})
        new_acct = new_alert_state.get("acct_high", {})
        for a, latched in new_acct.items():
            was_latched = bool(old_acct.get(a, False))
            if not was_latched and latched:
                u_val = pool.get(a, (0.0, None))[0]
                should_page = H0 < ACCT_PAGE_MAX_H
                events.append(
                    ReplayEvent(
                        ts=T,
                        kind="account-high",
                        action="fire",
                        metrics={"account": a, "u7d": u_val, "page": should_page},
                    )
                )
            elif was_latched and not latched:
                u_val = pool.get(a, (0.0, None))[0]
                events.append(
                    ReplayEvent(
                        ts=T,
                        kind="account-high",
                        action="clear",
                        metrics={"account": a, "u7d": u_val},
                    )
                )

        alert_state = new_alert_state

    if record:
        record_replay_runs(db, replay_rows)

    episodes = verdict_episodes(replay_rows, spill_buckets)
    for line in format_verdict_episodes(episodes):
        print(line)

    return events


def _safe_float(val: Any) -> float | None:
    """Return float or None for None, bool, NaN, inf, or unparseable values."""
    if val is None or isinstance(val, bool):
        return None
    try:
        f = float(val)
        if math.isnan(f) or math.isinf(f):
            return None
        return f
    except (ValueError, TypeError):
        return None


def _safe_int(val: Any) -> int | None:
    """Return int or None for None, bool, or unparseable values."""
    if val is None or isinstance(val, bool):
        return None
    try:
        return int(val)
    except (ValueError, TypeError):
        return None


def format_line(d: dict) -> str:
    """Format single-line quota summary for coordinators (<= 200 bytes)."""
    verdict = d.get("verdict", "unknown")
    ts = _safe_int(d.get("ts"))
    now_ms = _safe_int(d.get("now_ms"))
    if ts is not None:
        dt = datetime.datetime.fromtimestamp(ts / 1000, tz=NY_TZ)
    elif now_ms is not None:
        dt = datetime.datetime.fromtimestamp(now_ms / 1000, tz=NY_TZ)
    else:
        dt = datetime.datetime.now(tz=NY_TZ)
    time_str = dt.strftime("%H:%M")

    if verdict not in ("ample", "tight", "dry"):
        line = f"quota@{time_str}: unknown (outlook unavailable)"
    else:
        clauses: list[str] = []
        h0 = _safe_float(d.get("h0"))
        if h0 is not None:
            clauses.append(f"headroom {h0:.2f} acct-wk")

        next_refill_ts = _safe_int(d.get("next_refill_ts"))
        if next_refill_ts is not None:
            try:
                refill_dt = datetime.datetime.fromtimestamp(next_refill_ts / 1000, tz=NY_TZ)
                refill_str = refill_dt.strftime("%a %H:%M")
                amt = _safe_float(d.get("next_refill_amt"))
                if amt is not None:
                    clauses.append(f"next refill {refill_str} ET (+{amt:.2f})")
                else:
                    clauses.append(f"next refill {refill_str} ET")
            except (OverflowError, OSError, ValueError):
                pass

        if verdict == "ample":
            prefix = f"quota@{time_str}: AMPLE"
        else:
            verdict_word = "TIGHT" if verdict == "tight" else "DRY"
            prefix = f"quota@{time_str}: {verdict_word}"
            zero_h = _safe_float(d.get("zero_h"))
            if zero_h is not None:
                prefix += f" — Max forecast dry ~{zero_h:.1f}h in next 24h (forecast over-predicts)"

        if clauses:
            line = f"{prefix} · " + " · ".join(clauses)
        else:
            line = prefix

    encoded = line.encode("utf-8")
    if len(encoded) > 200:
        line = encoded[:200].decode("utf-8", errors="ignore")
    return line


def outlook(db: str, now_ms: int | None = None) -> dict[str, Any]:
    """Return JSON-serializable quota outlook for coordinators."""
    if now_ms is None:
        now_ms = int(time.time() * 1000)

    # Busy timeout of 1 s (connect's timeout= and PRAGMA busy_timeout are the
    # same setting). The consumer (stall-watch/agent-wait) kills the command
    # after 3 s, and treats a timeout and an error alike as "unknown". 1 s rides
    # out the ledger writer's commit window, so a stall-watch tick that lands in
    # it doesn't read "unknown" (which holds nothing) during a tight episode.
    # Worst case: ~0.1 s startup + 1 s + 0.2 s sleep + 1 s retry ≈ 2.3 s.
    row = None
    fetch_error = None
    for attempt in range(2):
        try:
            conn = sqlite3.connect(f"file:{db}?mode=ro", uri=True, timeout=1.0)
            try:
                conn.execute("PRAGMA busy_timeout=1000")
                row = conn.execute(
                    "SELECT ts, h0, burn_h, zero_h, next_refill_ts, next_refill_amt, verdict "
                    "FROM quota_watch_runs WHERE source='live' ORDER BY ts DESC LIMIT 1"
                ).fetchone()
            finally:
                conn.close()
            fetch_error = None
            break
        except sqlite3.OperationalError as e:
            fetch_error = e
            msg = str(e).lower()
            if attempt == 0 and ("readonly" in msg or "rollback" in msg):
                # A hot journal is only left by a crashed writer; the writer's next
                # run rolls it back. Keep the sleep short (budget above).
                time.sleep(0.2)
                continue
            break
        except Exception as e:
            fetch_error = e
            break

    if fetch_error is not None:
        err_msg = str(fetch_error)[:200]
        try:
            line = format_line({"verdict": "unknown", "now_ms": now_ms})
        except Exception:
            try:
                time_str = datetime.datetime.fromtimestamp(now_ms / 1000, tz=NY_TZ).strftime("%H:%M")
            except Exception:
                time_str = "--:--"
            line = f"quota@{time_str}: unknown (outlook unavailable)"
        return {
            "verdict": "unknown",
            "ts": None,
            "age_s": None,
            "h0": None,
            "burn_h": None,
            "zero_h": None,
            "next_refill_ts": None,
            "next_refill_amt": None,
            "line": line,
            "error": err_msg,
        }

    if row is None:
        try:
            line = format_line({"verdict": "unknown", "now_ms": now_ms})
        except Exception:
            try:
                time_str = datetime.datetime.fromtimestamp(now_ms / 1000, tz=NY_TZ).strftime("%H:%M")
            except Exception:
                time_str = "--:--"
            line = f"quota@{time_str}: unknown (outlook unavailable)"
        return {
            "verdict": "unknown",
            "ts": None,
            "age_s": None,
            "h0": None,
            "burn_h": None,
            "zero_h": None,
            "next_refill_ts": None,
            "next_refill_amt": None,
            "line": line,
            "error": "no live rows",
        }

    return _outlook_from_row(row, now_ms)


def _unknown_outlook(now_ms: int, error: str) -> dict[str, Any]:
    try:
        line = format_line({"verdict": "unknown", "now_ms": now_ms})
    except Exception:
        line = "quota@--:--: unknown (outlook unavailable)"
    return {
        "verdict": "unknown",
        "ts": None,
        "age_s": None,
        "h0": None,
        "burn_h": None,
        "zero_h": None,
        "next_refill_ts": None,
        "next_refill_amt": None,
        "line": line,
        "error": str(error)[:200],
    }


OUTLOOK_JSON_MAX_BYTES: int = 64 * 1024


def outlook_from_json(path: str, now_ms: int | None = None) -> dict[str, Any]:
    """Outlook from a copy of another host's `quota-outlook` JSON (devbox reads cloudbox's).

    The copy is only a carrier for the reading: age, staleness, clock skew and the line are
    re-derived here from the reading's own ts, exactly as outlook() does for a DB row, so a
    copy that stops being refreshed turns unknown after 20 min instead of repeating itself.
    """
    path = os.path.expanduser(path)
    if now_ms is None:
        now_ms = int(time.time() * 1000)
    try:
        with open(path, "rb") as f:
            raw = f.read(OUTLOOK_JSON_MAX_BYTES + 1)
        if len(raw) > OUTLOOK_JSON_MAX_BYTES:
            return _unknown_outlook(now_ms, f"published outlook too large (> {OUTLOOK_JSON_MAX_BYTES} bytes)")
        d = json.loads(raw.decode("utf-8"))
    except FileNotFoundError:
        return _unknown_outlook(now_ms, f"no published outlook at {path}")
    except Exception as e:
        return _unknown_outlook(now_ms, f"published outlook unreadable: {e}")
    if not isinstance(d, dict):
        return _unknown_outlook(now_ms, "published outlook is not a JSON object")
    verdict = d.get("verdict")
    if verdict not in ("ample", "tight", "dry"):
        detail = d.get("error")
        detail = f": {str(detail)[:150]}" if detail else ""
        return _unknown_outlook(now_ms, f"remote verdict {str(verdict)[:20]!r}{detail}")
    if _safe_int(d.get("ts")) is None:
        return _unknown_outlook(now_ms, "published outlook has no ts")
    row = (
        d.get("ts"), d.get("h0"), d.get("burn_h"), d.get("zero_h"),
        d.get("next_refill_ts"), d.get("next_refill_amt"), verdict,
    )
    return _outlook_from_row(row, now_ms)


def _outlook_from_row(row: Sequence[Any], now_ms: int) -> dict[str, Any]:
    try:
        ts_val, h0_val, burn_val, zero_val, refill_ts_val, refill_amt_val, stored_verdict = row
        ts = _safe_int(ts_val)
        h0 = _safe_float(h0_val)
        burn_h = _safe_float(burn_val)
        zero_h = _safe_float(zero_val)
        next_refill_ts = _safe_int(refill_ts_val)
        next_refill_amt = _safe_float(refill_amt_val)

        age_s = (now_ms - ts) // 1000 if ts is not None else None

        if ts is None:
            verdict = "unknown"
            error = "ts is NULL"
        elif age_s is not None and age_s > 1200:
            verdict = "unknown"
            error = f"stale: age_s={age_s}"
        elif age_s is not None and age_s < -60:
            verdict = "unknown"
            error = f"clock skew: age_s={age_s}"
        elif stored_verdict is None:
            verdict = "unknown"
            error = "verdict is NULL"
        elif stored_verdict not in ("ample", "tight", "dry"):
            verdict = "unknown"
            error = f"invalid verdict: {stored_verdict}"
        else:
            verdict = stored_verdict
            error = None

        res = {
            "verdict": verdict,
            "ts": ts,
            "age_s": age_s,
            "h0": h0,
            "burn_h": burn_h,
            "zero_h": zero_h,
            "next_refill_ts": next_refill_ts,
            "next_refill_amt": next_refill_amt,
        }
        try:
            line = format_line(res)
        except Exception:
            try:
                time_str = datetime.datetime.fromtimestamp(
                    (ts if ts is not None else now_ms) / 1000, tz=NY_TZ
                ).strftime("%H:%M")
            except Exception:
                time_str = "--:--"
            line = f"quota@{time_str}: unknown (outlook unavailable)"
        res["line"] = line
        if error is not None:
            res["error"] = error
        return res
    except Exception as e:
        err_msg = str(e)[:200]
        try:
            line = format_line({"verdict": "unknown", "now_ms": now_ms})
        except Exception:
            try:
                time_str = datetime.datetime.fromtimestamp(now_ms / 1000, tz=NY_TZ).strftime("%H:%M")
            except Exception:
                time_str = "--:--"
            line = f"quota@{time_str}: unknown (outlook unavailable)"
        return {
            "verdict": "unknown",
            "ts": None,
            "age_s": None,
            "h0": None,
            "burn_h": None,
            "zero_h": None,
            "next_refill_ts": None,
            "next_refill_amt": None,
            "line": line,
            "error": err_msg,
        }


