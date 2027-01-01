#!/usr/bin/env python3
"""Hourly Cloudflare Free Plan quota watchdog for cloudbox (bead pigeon-0i5z).

Queries Cloudflare's GraphQL Analytics API for the current UTC day across the
entire account (all Workers and all D1 databases — zero Worker requests and
zero D1 writes added) and posts plain-language warnings to the local Pigeon
daemon's `POST /alert` (`#alerts`) when usage approaches or paces past daily
free-tier limits:

  - Worker requests:  100,000 / UTC day
  - D1 rows read:   5,000,000 / UTC day
  - D1 rows written:  100,000 / UTC day

Note: Cloudflare Observability Free (effective Dec 1, 2026) is capped at 0.5 GB
of uncompressed ingestion bytes per day rather than an event count, and
Cloudflare's GraphQL/telemetry APIs do not expose daily ingestion bytes, so it
is intentionally omitted here rather than guessing a fragile event threshold.
"""

from __future__ import annotations

import argparse
import dataclasses
import json
import os
import sys
import urllib.error
import urllib.request
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import Any, Callable
from zoneinfo import ZoneInfo

ET_TZ = ZoneInfo("America/New_York")
GRAPHQL_URL = "https://api.cloudflare.com/client/v4/graphql"
D1_LIST_URL_TMPL = "https://api.cloudflare.com/client/v4/accounts/{account_id}/d1/database"
DEFAULT_PIGEON_ALERT_URL = "http://127.0.0.1:4731/alert"
DEFAULT_STATE_PATH = Path("/var/lib/cf-quota-watch/state.json")

DEFAULT_WARN_PCT = 80.0
DEFAULT_CRIT_PCT = 95.0
DEFAULT_PACE_MIN_HOURS = 6.0
DEFAULT_PACE_MIN_USED_PCT = 35.0
DEFAULT_EMPTY_DATA_MIN_HOURS = 1.0
DEFAULT_FAILURE_THRESHOLD = 3
HTTP_TIMEOUT_SEC = 20


class QuotaCheckError(RuntimeError):
    """Raised when querying Cloudflare fails or returns unusable data."""


@dataclasses.dataclass(frozen=True)
class LimitSpec:
    key: str
    label: str
    limit: int
    unit: str
    impact: str


LIMIT_SPECS: tuple[LimitSpec, ...] = (
    LimitSpec(
        key="worker_requests",
        label="Cloudflare Worker requests",
        limit=100_000,
        unit="requests",
        impact="Cloudflare blocks all Worker requests across the account (pigeon Slack bot/daemon polling and podcast workers) until reset.",
    ),
    LimitSpec(
        key="d1_rows_read",
        label="Cloudflare D1 rows read",
        limit=5_000_000,
        unit="rows read",
        impact="Cloudflare rejects all D1 queries (reads and writes) until reset, so pigeon stops delivering Slack messages, routing sessions, and queuing commands.",
    ),
    LimitSpec(
        key="d1_rows_written",
        label="Cloudflare D1 rows written",
        limit=100_000,
        unit="rows written",
        impact="Cloudflare rejects all D1 queries (reads and writes) until reset, so pigeon stops delivering Slack messages, routing sessions, and queuing commands.",
    ),
)


@dataclasses.dataclass(frozen=True)
class AccountUsage:
    worker_requests_by_script: dict[str, int]
    d1_rows_read_by_db: dict[str, int]
    d1_rows_written_by_db: dict[str, int]

    def by_limit_key(self, key: str) -> dict[str, int]:
        if key == "worker_requests":
            return self.worker_requests_by_script
        if key == "d1_rows_read":
            return self.d1_rows_read_by_db
        if key == "d1_rows_written":
            return self.d1_rows_written_by_db
        raise KeyError(key)


def _sanitize(text: str, secrets: list[str] | None) -> str:
    out = text
    for s in secrets or []:
        if s:
            out = out.replace(s, "[REDACTED]")
    return out


def format_reset_et(now_utc: datetime) -> str:
    """Return e.g. '7:00 PM EST (in 5h 15m)' for the next 00:00 UTC reset."""
    now_utc = now_utc.astimezone(timezone.utc)
    next_reset_utc = (now_utc + timedelta(days=1)).replace(hour=0, minute=0, second=0, microsecond=0)
    reset_et = next_reset_utc.astimezone(ET_TZ)
    tz_abbr = reset_et.tzname() or "ET"
    hour12 = reset_et.hour % 12 or 12
    ampm = "AM" if reset_et.hour < 12 else "PM"
    remaining_sec = max(0, int((next_reset_utc - now_utc).total_seconds()))
    rem_h, rem_rem = divmod(remaining_sec, 3600)
    rem_m = rem_rem // 60
    return f"{hour12}:{reset_et.minute:02d} {ampm} {tz_abbr} (in {rem_h}h {rem_m:02d}m)"


def _top_consumer_line(breakdown: dict[str, int], total: int) -> str:
    if not breakdown:
        return "Top consumer: none recorded"
    name, count = max(breakdown.items(), key=lambda kv: (kv[1], kv[0]))
    if total > 0:
        share = (count / total) * 100.0
        return f"Top consumer: {name} ({count:,}, {share:.1f}%)"
    return f"Top consumer: {name} ({count:,})"


def format_quota_alert(
    spec: LimitSpec,
    tier: str,
    used: int,
    breakdown: dict[str, int],
    now_utc: datetime,
    projected: int | None = None,
    warn_pct: float = DEFAULT_WARN_PCT,
    crit_pct: float = DEFAULT_CRIT_PCT,
    test_label: str = "",
) -> str:
    pct = (used / spec.limit) * 100.0
    reset_str = format_reset_et(now_utc)
    top_line = _top_consumer_line(breakdown, used)
    prefix = f"{test_label} " if test_label else ""

    if tier == "95":
        headline = f"{prefix}{spec.label} at {pct:.1f}% of daily free limit ({crit_pct:g}% alert)"
    elif tier == "80":
        headline = f"{prefix}{spec.label} at {pct:.1f}% of daily free limit ({warn_pct:g}% warning)"
    else:
        proj_str = f"~{projected:,}" if projected is not None else "over limit"
        headline = f"{prefix}{spec.label} on pace to pass daily free limit ({proj_str}/day)"

    lines = [
        headline,
        f"Used today (UTC): {used:,} / {spec.limit:,} {spec.unit} ({pct:.1f}%)",
    ]
    if tier == "pace" and projected is not None:
        lines.append(f"Projected by reset: ~{projected:,} / {spec.limit:,}")
    lines.extend([
        top_line,
        f"Resets at: {reset_str}",
        f"If hit: {spec.impact}",
    ])
    return "\n".join(lines)


def format_failure_alert(consecutive_failures: int, reason: str, test_label: str = "") -> str:
    prefix = f"{test_label} " if test_label else ""
    return "\n".join([
        f"{prefix}Cloudflare quota check failed {consecutive_failures} checks in a row",
        f"Reason: {reason}",
        "Cloudflare free-tier usage (Worker requests, D1 reads/writes) is currently unmonitored until this is fixed.",
    ])


def _load_state(path: Path) -> dict[str, Any]:
    if not path.exists():
        return {}
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
        return data if isinstance(data, dict) else {}
    except Exception:
        return {}


def _save_state(path: Path, state: dict[str, Any]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(path.suffix + ".tmp")
    tmp.write_text(json.dumps(state, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    os.replace(tmp, path)


def _has_control_or_whitespace(value: str) -> bool:
    return any(ch.isspace() or ord(ch) < 0x20 or ord(ch) == 0x7F for ch in value)


def _validate_token(name: str, token: str) -> None:
    if not token:
        raise QuotaCheckError(f"{name} is empty or unset")
    if _has_control_or_whitespace(token):
        raise QuotaCheckError(f"{name} contains invalid whitespace or control characters")


def fetch_cloudflare_usage(token: str, account_id: str, utc_day: str) -> AccountUsage:
    _validate_token("CLOUDFLARE_API_TOKEN", token)
    if not account_id:
        raise QuotaCheckError("CLOUDFLARE_ACCOUNT_ID is empty or unset")

    query = f"""
    query {{
      viewer {{
        accounts(filter: {{accountTag: "{account_id}"}}) {{
          workers: workersInvocationsAdaptive(
            limit: 100
            filter: {{ date_geq: "{utc_day}", date_leq: "{utc_day}" }}
          ) {{
            dimensions {{ scriptName }}
            sum {{ requests }}
          }}
          d1: d1AnalyticsAdaptiveGroups(
            limit: 100
            filter: {{ date_geq: "{utc_day}", date_leq: "{utc_day}" }}
          ) {{
            dimensions {{ databaseId }}
            sum {{ rowsRead rowsWritten }}
          }}
        }}
      }}
    }}
    """
    req = urllib.request.Request(
        GRAPHQL_URL,
        data=json.dumps({"query": query}).encode("utf-8"),
        headers={
            "Authorization": f"Bearer {token}",
            "Content-Type": "application/json",
            "User-Agent": "cf-quota-watch/0.1",
        },
        method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=HTTP_TIMEOUT_SEC) as resp:
            raw = resp.read().decode("utf-8")
    except urllib.error.HTTPError as exc:
        raise QuotaCheckError(f"Cloudflare GraphQL HTTP {exc.code} {exc.reason}") from None
    except Exception as exc:
        raise QuotaCheckError(f"Cloudflare GraphQL request failed: {exc}") from None

    try:
        payload = json.loads(raw)
    except Exception as exc:
        raise QuotaCheckError(f"Cloudflare GraphQL returned invalid JSON: {exc}") from None

    errors = payload.get("errors")
    if errors:
        msg = errors[0].get("message", str(errors[0])) if isinstance(errors[0], dict) else str(errors[0])
        raise QuotaCheckError(f"Cloudflare GraphQL error: {msg}")

    accounts = (((payload.get("data") or {}).get("viewer") or {}).get("accounts")) or []
    if not accounts or not isinstance(accounts[0], dict):
        raise QuotaCheckError("Cloudflare GraphQL returned no account data")

    acct = accounts[0]
    workers_rows = acct.get("workers")
    d1_rows = acct.get("d1")
    if workers_rows is None or d1_rows is None:
        raise QuotaCheckError("Cloudflare GraphQL response missing workers or d1 datasets")

    worker_requests: dict[str, int] = {}
    for row in workers_rows:
        name = str((row.get("dimensions") or {}).get("scriptName") or "unknown")
        reqs = int((row.get("sum") or {}).get("requests") or 0)
        worker_requests[name] = worker_requests.get(name, 0) + reqs

    # Resolve D1 database UUID -> name (best-effort; never fails the check).
    db_names: dict[str, str] = {}
    if d1_rows:
        try:
            d1_req = urllib.request.Request(
                D1_LIST_URL_TMPL.format(account_id=account_id),
                headers={
                    "Authorization": f"Bearer {token}",
                    "User-Agent": "cf-quota-watch/0.1",
                },
                method="GET",
            )
            with urllib.request.urlopen(d1_req, timeout=HTTP_TIMEOUT_SEC) as resp:
                d1_list = json.loads(resp.read().decode("utf-8"))
            for item in d1_list.get("result") or []:
                uuid = item.get("uuid")
                name = item.get("name")
                if uuid and name:
                    db_names[str(uuid)] = str(name)
        except Exception:
            pass

    d1_read: dict[str, int] = {}
    d1_written: dict[str, int] = {}
    for row in d1_rows:
        db_id = str((row.get("dimensions") or {}).get("databaseId") or "unknown")
        label = db_names.get(db_id, db_id)
        s = row.get("sum") or {}
        rr = int(s.get("rowsRead") or 0)
        rw = int(s.get("rowsWritten") or 0)
        d1_read[label] = d1_read.get(label, 0) + rr
        d1_written[label] = d1_written.get(label, 0) + rw

    return AccountUsage(
        worker_requests_by_script=worker_requests,
        d1_rows_read_by_db=d1_read,
        d1_rows_written_by_db=d1_written,
    )


def make_pigeon_poster(alert_url: str, auth_token: str) -> Callable[[str, str], bool]:
    def _post(text: str, severity: str) -> bool:
        if auth_token and _has_control_or_whitespace(auth_token):
            print("ERROR: PIGEON_DAEMON_AUTH_TOKEN contains invalid whitespace or control characters", file=sys.stderr)
            return False
        sev = severity if severity in ("info", "warning", "error") else "warning"
        headers = {
            "Content-Type": "application/json",
            "User-Agent": "cf-quota-watch/0.1",
        }
        if auth_token:
            headers["Authorization"] = f"Bearer {auth_token}"
        req = urllib.request.Request(
            alert_url,
            data=json.dumps({"text": text, "severity": sev}).encode("utf-8"),
            headers=headers,
            method="POST",
        )
        try:
            with urllib.request.urlopen(req, timeout=HTTP_TIMEOUT_SEC) as resp:
                return 200 <= resp.status < 300
        except Exception as exc:
            safe = _sanitize(str(exc), [auth_token])
            print(f"ERROR: failed to post to pigeon /alert: {safe}", file=sys.stderr)
            return False

    return _post


def run_check(
    *,
    fetch_usage: Callable[[], AccountUsage],
    post_alert: Callable[[str, str], bool],
    state_path: Path,
    now: datetime | None = None,
    warn_pct: float = DEFAULT_WARN_PCT,
    crit_pct: float = DEFAULT_CRIT_PCT,
    pace_min_hours: float = DEFAULT_PACE_MIN_HOURS,
    pace_min_used_pct: float = DEFAULT_PACE_MIN_USED_PCT,
    empty_data_min_hours: float = DEFAULT_EMPTY_DATA_MIN_HOURS,
    failure_threshold: int = DEFAULT_FAILURE_THRESHOLD,
    redact_secrets: list[str] | None = None,
    test_label: str = "",
) -> int:
    now_utc = (now or datetime.now(timezone.utc)).astimezone(timezone.utc)
    today_utc = now_utc.strftime("%Y-%m-%d")
    day_start = now_utc.replace(hour=0, minute=0, second=0, microsecond=0)
    elapsed_hours = (now_utc - day_start).total_seconds() / 3600.0

    state = _load_state(state_path)
    if state.get("day") != today_utc:
        state["day"] = today_utc
        state["alerted"] = {}
    state.setdefault("alerted", {})
    state.setdefault("consecutive_failures", 0)
    state.setdefault("failure_alerted", False)

    try:
        usage = fetch_usage()
        if elapsed_hours >= empty_data_min_hours:
            w_total = sum(usage.worker_requests_by_script.values())
            d1_read_total = sum(usage.d1_rows_read_by_db.values())
            if w_total == 0 or d1_read_total == 0:
                raise QuotaCheckError(
                    f"Cloudflare returned missing/empty usage data after {elapsed_hours:.1f}h UTC "
                    f"(worker_requests={w_total}, d1_rows_read={d1_read_total})"
                )
    except Exception as exc:
        reason = _sanitize(str(exc), redact_secrets)
        state["consecutive_failures"] = int(state.get("consecutive_failures", 0)) + 1
        print(
            f"ERROR: cf-quota-watch failure #{state['consecutive_failures']}: {reason}",
            file=sys.stderr,
        )
        delivery_failed = False
        if (
            state["consecutive_failures"] >= failure_threshold
            and not state.get("failure_alerted", False)
        ):
            msg = format_failure_alert(state["consecutive_failures"], reason, test_label=test_label)
            if post_alert(msg, "error"):
                state["failure_alerted"] = True
            else:
                delivery_failed = True
        try:
            _save_state(state_path, state)
        except Exception as save_exc:
            print(f"ERROR: failed to persist state to {state_path}: {save_exc}", file=sys.stderr)
            return 1
        # Exit 0 when the failure was handled and persisted cleanly so systemd OnFailure
        # does not page on failure #1; exit 1 only when alert delivery or state persistence fails.
        return 1 if delivery_failed else 0

    # Query succeeded — clear failure tracking.
    state["consecutive_failures"] = 0
    state["failure_alerted"] = False
    state["last_ok_utc"] = now_utc.strftime("%Y-%m-%dT%H:%M:%SZ")

    delivery_failed = False
    for spec in LIMIT_SPECS:
        breakdown = usage.by_limit_key(spec.key)
        used = sum(breakdown.values())
        pct = (used / spec.limit) * 100.0
        already = set(state["alerted"].get(spec.key) or [])

        projected: int | None = None
        pace_triggered = False
        if elapsed_hours >= pace_min_hours and pct >= pace_min_used_pct:
            projected = int(round(used / (elapsed_hours / 24.0)))
            if projected >= spec.limit:
                pace_triggered = True

        # Pick at most one (the highest) un-alerted tier per limit per run.
        tier: str | None = None
        severity = "warning"
        tiers_to_mark: set[str] = set()

        if pct >= crit_pct:
            if "95" not in already:
                tier = "95"
                severity = "error"
                tiers_to_mark = {"pace", "80", "95"}
        elif pct >= warn_pct:
            if "80" not in already:
                tier = "80"
                severity = "warning"
                tiers_to_mark = {"pace", "80"}
        elif pace_triggered:
            if "pace" not in already:
                tier = "pace"
                severity = "warning"
                tiers_to_mark = {"pace"}

        if tier is not None:
            msg = format_quota_alert(
                spec=spec,
                tier=tier,
                used=used,
                breakdown=breakdown,
                now_utc=now_utc,
                projected=projected,
                warn_pct=warn_pct,
                crit_pct=crit_pct,
                test_label=test_label,
            )
            if post_alert(msg, severity):
                already.update(tiers_to_mark)
                state["alerted"][spec.key] = sorted(already)
                try:
                    _save_state(state_path, state)
                except Exception as save_exc:
                    print(f"ERROR: failed to persist state to {state_path}: {save_exc}", file=sys.stderr)
                    return 1
            else:
                delivery_failed = True

    try:
        _save_state(state_path, state)
    except Exception as save_exc:
        print(f"ERROR: failed to persist state to {state_path}: {save_exc}", file=sys.stderr)
        return 1
    return 1 if delivery_failed else 0


def _read_secret(env_var: str, file_path: str | None) -> str:
    val = os.environ.get(env_var, "").strip()
    if val:
        return val
    if file_path:
        p = Path(file_path)
        if p.is_file():
            return p.read_text(encoding="utf-8").strip()
    return ""


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Check Cloudflare free-tier daily quota and alert via Pigeon.")
    parser.add_argument("--account-id", default=os.environ.get("CLOUDFLARE_ACCOUNT_ID", ""))
    parser.add_argument("--token-file", default=os.environ.get("CLOUDFLARE_API_TOKEN_FILE", ""))
    parser.add_argument("--pigeon-url", default=os.environ.get("PIGEON_ALERT_URL", DEFAULT_PIGEON_ALERT_URL))
    parser.add_argument("--pigeon-token-file", default=os.environ.get("PIGEON_DAEMON_AUTH_TOKEN_FILE", ""))
    parser.add_argument("--state-file", default=os.environ.get("CF_QUOTA_STATE_FILE", str(DEFAULT_STATE_PATH)))
    parser.add_argument("--warn-pct", type=float, default=DEFAULT_WARN_PCT)
    parser.add_argument("--crit-pct", type=float, default=DEFAULT_CRIT_PCT)
    parser.add_argument("--failure-threshold", type=int, default=DEFAULT_FAILURE_THRESHOLD)
    parser.add_argument("--test-label", default="")
    parser.add_argument("--dry-run", action="store_true", help="Print usage and any alerts to stdout without posting or writing state.")
    args = parser.parse_args(argv)

    cf_token = _read_secret("CLOUDFLARE_API_TOKEN", args.token_file or None)
    pigeon_token = _read_secret("PIGEON_DAEMON_AUTH_TOKEN", args.pigeon_token_file or None)
    now_utc = datetime.now(timezone.utc)
    today_utc = now_utc.strftime("%Y-%m-%d")

    def _fetch() -> AccountUsage:
        return fetch_cloudflare_usage(cf_token, args.account_id, today_utc)

    if args.dry_run:
        usage = _fetch()
        print(f"Cloudflare account usage for {today_utc} UTC (as of {now_utc.strftime('%H:%M:%SZ')}):")
        for spec in LIMIT_SPECS:
            breakdown = usage.by_limit_key(spec.key)
            used = sum(breakdown.values())
            pct = (used / spec.limit) * 100.0
            print(f"  {spec.label}: {used:,} / {spec.limit:,} ({pct:.1f}%) — {_top_consumer_line(breakdown, used)}")
        return 0

    poster = make_pigeon_poster(args.pigeon_url, pigeon_token)
    return run_check(
        fetch_usage=_fetch,
        post_alert=poster,
        state_path=Path(args.state_file),
        now=now_utc,
        warn_pct=args.warn_pct,
        crit_pct=args.crit_pct,
        failure_threshold=args.failure_threshold,
        redact_secrets=[cf_token, pigeon_token],
        test_label=args.test_label,
    )


if __name__ == "__main__":
    raise SystemExit(main())
