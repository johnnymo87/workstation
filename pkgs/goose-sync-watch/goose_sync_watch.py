#!/usr/bin/env python3
"""goose-sync-watch: alert the goose coordinator when L1 upstream-sync.yml fails or goes quiet.

Bead: workstation-6w7i.27.19 (decouples L1 workflow-failure alerting and the L1
no-success-in-N-days dead-man from L3b / workstation-6w7i.27.9).

Checks johnnymo87/goose upstream-sync.yml runs via `gh api`, deduplicates failed
runs by run id in a local state file, and wakes the `goose` program coordinator
via pigeon's `/swarm/send` endpoint (never Slack).
"""

from __future__ import annotations

import argparse
import datetime
import json
import os
import re
import subprocess
import sys
import urllib.error
import urllib.request
from pathlib import Path
from typing import Any

DEFAULT_REPO = "johnnymo87/goose"
DEFAULT_WORKFLOW = "upstream-sync.yml"
DEFAULT_PROGRAM = "goose"
DEFAULT_STATE_FILE = str(Path.home() / ".local/state/goose-sync-watch/state.json")
DEFAULT_PIGEON_URL = "http://127.0.0.1:4731"
DEFAULT_TOKEN_FILE = "/run/secrets/pigeon_daemon_auth_token"
DEFAULT_SENDER = "goose-sync-watch"
DEFAULT_KIND = "alert"
MAX_ALERTED_IDS = 200

FAILURE_CONCLUSIONS = frozenset({"failure", "timed_out", "startup_failure", "action_required"})
# GitHub Actions reports a job that exceeds timeout-minutes as conclusion="cancelled".
# With cancel-in-progress: false on upstream-sync.yml, a scheduled run is only cancelled
# by a timeout or manual intervention, so treat cancelled scheduled runs as failures too.
SCHEDULE_FAILURE_CONCLUSIONS = FAILURE_CONCLUSIONS | frozenset({"cancelled"})
REHEARSAL_RE = re.compile(r"(?:^|[\s\[\(/])test-", re.IGNORECASE)
COORD_TO_RE = re.compile(r"\bto=(gse_\S+)")


def run_dedup_key(run: dict[str, Any]) -> str:
    run_id = int(run["id"])
    attempt = int(run.get("run_attempt") or 1)
    return f"{run_id}:{attempt}"


def is_failure_conclusion(conclusion: str | None, *, event: str | None = None) -> bool:
    if event == "schedule":
        return conclusion in SCHEDULE_FAILURE_CONCLUSIONS
    return conclusion in FAILURE_CONCLUSIONS


def parse_iso(ts: str) -> datetime.datetime:
    s = ts.strip()
    if s.endswith("Z"):
        s = s[:-1] + "+00:00"
    dt = datetime.datetime.fromisoformat(s)
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=datetime.timezone.utc)
    return dt.astimezone(datetime.timezone.utc)


def is_rehearsal_run(run: dict[str, Any]) -> bool:
    for field in ("display_title", "name"):
        val = str(run.get(field) or "")
        if val and REHEARSAL_RE.search(val):
            return True
    head_branch = str(run.get("head_branch") or "")
    if head_branch.lower().startswith("test-"):
        return True
    return False


def _run_ts(run: dict[str, Any], key: str = "created_at") -> datetime.datetime:
    raw = run.get(key) or run.get("created_at") or run.get("updated_at")
    if not raw:
        raise ValueError(f"run {run.get('id')} missing timestamp")
    return parse_iso(str(raw))


def _visible_runs(runs: list[dict[str, Any]], now: datetime.datetime) -> list[dict[str, Any]]:
    """Ignore runs created after `now` so --now replays don't leak future runs."""
    return [r for r in runs if _run_ts(r, "created_at") <= now]


def select_failed_runs(
    runs: list[dict[str, Any]],
    *,
    now: datetime.datetime,
    alerted_keys: set[str],
    max_age_hours: float,
    include_dispatch: bool,
) -> list[dict[str, Any]]:
    """Return eligible unalerted failed runs, oldest-first."""
    visible = _visible_runs(runs, now)
    latest_schedule_success_ts: datetime.datetime | None = None
    for r in visible:
        if (
            r.get("status") == "completed"
            and r.get("event") == "schedule"
            and r.get("conclusion") == "success"
            and not is_rehearsal_run(r)
        ):
            ts = _run_ts(r, "updated_at")
            if latest_schedule_success_ts is None or ts > latest_schedule_success_ts:
                latest_schedule_success_ts = ts

    max_age_secs = max_age_hours * 3600.0
    selected: list[dict[str, Any]] = []
    for r in visible:
        if r.get("status") != "completed":
            continue
        if is_rehearsal_run(r):
            continue
        event = r.get("event")
        if event == "schedule":
            pass
        elif event == "workflow_dispatch" and include_dispatch:
            pass
        else:
            continue

        if not is_failure_conclusion(r.get("conclusion"), event=event):
            continue

        key = run_dedup_key(r)
        if key in alerted_keys:
            continue

        updated_ts = _run_ts(r, "updated_at")
        if (now - updated_ts).total_seconds() > max_age_secs:
            continue

        if (
            event == "schedule"
            and latest_schedule_success_ts is not None
            and updated_ts < latest_schedule_success_ts
        ):
            continue

        selected.append(r)

    selected.sort(key=lambda r: _run_ts(r, "updated_at"))
    return selected


def evaluate_deadman(
    runs: list[dict[str, Any]],
    *,
    now: datetime.datetime,
    deadman_days: float,
    last_alert_at: datetime.datetime | None,
    cooldown_hours: float,
    repo: str = DEFAULT_REPO,
    workflow: str = DEFAULT_WORKFLOW,
) -> tuple[str, str | None, dict[str, Any] | None]:
    """Evaluate whether scheduled L1 runs have gone quiet for > deadman_days.

    Returns (status, alert_text_or_None, latest_schedule_success_or_None)
    where status is one of: "ok", "alert", "suppressed".
    """
    visible = _visible_runs(runs, now)
    latest_success: dict[str, Any] | None = None
    latest_ts: datetime.datetime | None = None
    for r in visible:
        if (
            r.get("status") == "completed"
            and r.get("event") == "schedule"
            and r.get("conclusion") == "success"
            and not is_rehearsal_run(r)
        ):
            # Use updated_at so a successful re-run of an older run resets the dead-man clock.
            ts = _run_ts(r, "updated_at")
            if latest_ts is None or ts > latest_ts:
                latest_ts = ts
                latest_success = r

    if latest_success is not None and latest_ts is not None:
        age_secs = (now - latest_ts).total_seconds()
        if age_secs <= deadman_days * 86400.0:
            return ("ok", None, latest_success)

    if last_alert_at is not None and (now - last_alert_at).total_seconds() < cooldown_hours * 3600.0:
        return ("suppressed", None, latest_success)

    text = format_deadman_alert(repo, workflow, latest_success, deadman_days, now)
    return ("alert", text, latest_success)


def evaluate_replay_run(run: dict[str, Any]) -> tuple[str, Any]:
    """Evaluate a single run for --replay-run-id mode."""
    status = run.get("status")
    if status != "completed":
        return ("skip", f"run {run.get('id')} is not completed (status={status})")
    if is_rehearsal_run(run):
        return ("skip", f"run {run.get('id')} looks like a rehearsal (test-*)")
    if is_failure_conclusion(run.get("conclusion"), event=run.get("event")):
        return ("alert", run)
    return ("ok", f"run {run.get('id')} did not fail (conclusion={run.get('conclusion')})")


def _summarize_failed_jobs(jobs: list[dict[str, Any]] | None) -> str:
    if not jobs:
        return ""
    parts: list[str] = []
    for job in jobs:
        if is_failure_conclusion(job.get("conclusion")):
            jname = str(job.get("name") or "unknown")
            fsteps = [
                str(s.get("name") or "?")
                for s in (job.get("steps") or [])
                if is_failure_conclusion(s.get("conclusion"))
            ]
            if fsteps:
                parts.append(f"{jname} (step: {', '.join(fsteps)})")
            else:
                parts.append(jname)
    return "; ".join(parts)


def format_failure_alert(
    repo: str,
    workflow: str,
    run: dict[str, Any],
    *,
    failed_jobs: list[dict[str, Any]] | None = None,
) -> str:
    run_id = run["id"]
    run_num = run.get("run_number", "?")
    attempt = int(run.get("run_attempt") or 1)
    event = run.get("event", "?")
    conclusion = run.get("conclusion", "?")
    created = run.get("created_at", "?")
    url = run.get("html_url") or f"https://github.com/{repo}/actions/runs/{run_id}"

    attempt_tag = f" attempt={attempt}" if attempt > 1 else ""
    dispatch_tag = " [workflow_dispatch — verify not a rehearsal]" if event == "workflow_dispatch" else ""
    lines = [
        f"[goose-sync-watch] L1 workflow failure: {repo} {workflow} run #{run_num} (id={run_id}{attempt_tag}){dispatch_tag}",
        f"event={event} conclusion={conclusion} created_at={created}",
    ]
    job_summary = _summarize_failed_jobs(failed_jobs)
    if job_summary:
        lines.append(f"failed jobs: {job_summary}")
    lines.append(f"url: {url}")
    lines.append(f"Inspect: gh run view {run_id} --repo {repo} --log-failed")
    lines.append("Context: workstation-6w7i.27 (goose upgrade lane L1 watcher).")
    return "\n".join(lines)


def format_deadman_alert(
    repo: str,
    workflow: str,
    latest_success: dict[str, Any] | None,
    deadman_days: float,
    now: datetime.datetime,
) -> str:
    days_label = f"{deadman_days:g}d"
    lines = [
        f"[goose-sync-watch] L1 dead-man: no successful scheduled run of {repo} {workflow} in > {days_label}",
    ]
    if latest_success is not None:
        ts = _run_ts(latest_success, "updated_at")
        age_hours = (now - ts).total_seconds() / 3600.0
        lines.append(
            f"last scheduled success: run #{latest_success.get('run_number', '?')} "
            f"(id={latest_success['id']}) at {latest_success.get('updated_at') or latest_success.get('created_at')} ({age_hours:.1f}h ago)"
        )
    else:
        lines.append("last scheduled success: none in recent workflow runs")
    lines.append(f"workflow: https://github.com/{repo}/actions/workflows/{workflow}")
    lines.append(f"Inspect: gh run list --repo {repo} --workflow {workflow} --limit 10")
    lines.append("Context: workstation-6w7i.27 (goose upgrade lane L1 watcher).")
    return "\n".join(lines)


def parse_coordinator_output(output: str) -> str:
    m = COORD_TO_RE.search(output)
    if not m:
        raise RuntimeError(f"could not parse coordinator session id from output: {output!r}")
    return m.group(1)


def resolve_coordinator(program: str, cmd: str = "coordinator") -> str:
    res = subprocess.run([cmd, program], capture_output=True, text=True, timeout=15)
    if res.returncode != 0:
        raise RuntimeError(
            f"{cmd} {program} exited {res.returncode}: {(res.stderr or res.stdout).strip()}"
        )
    return parse_coordinator_output(res.stdout)


def read_pigeon_token(token_file: str | None) -> str | None:
    env_tok = os.environ.get("PIGEON_DAEMON_AUTH_TOKEN", "").strip()
    if env_tok:
        return env_tok
    if token_file:
        try:
            tok = Path(token_file).read_text(encoding="utf-8").strip()
            if tok:
                return tok
        except OSError:
            pass
    return None


def send_swarm(
    pigeon_url: str,
    token: str | None,
    to: str,
    payload: str,
    *,
    sender: str = DEFAULT_SENDER,
    kind: str = DEFAULT_KIND,
    timeout: float = 15.0,
) -> str:
    url = pigeon_url.rstrip("/") + "/swarm/send"
    body = json.dumps(
        {
            "from": sender,
            "to": to,
            "kind": kind,
            "priority": "normal",
            "payload": payload,
        }
    ).encode("utf-8")
    headers = {"Content-Type": "application/json"}
    if token:
        headers["Authorization"] = f"Bearer {token}"
    req = urllib.request.Request(url, data=body, headers=headers, method="POST")
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            status = resp.status
            resp_body = json.loads(resp.read() or b"{}")
    except urllib.error.HTTPError as e:
        err_text = e.read().decode("utf-8", errors="ignore")
        raise RuntimeError(f"pigeon /swarm/send HTTP {e.code}: {err_text}") from e
    if status != 202 or not resp_body.get("accepted"):
        raise RuntimeError(f"pigeon /swarm/send answered {status}: {resp_body}")
    return str(resp_body.get("msg_id") or "")


def _gh_api_json(endpoint: str) -> dict[str, Any]:
    res = subprocess.run(
        ["gh", "api", endpoint],
        capture_output=True,
        text=True,
        timeout=30,
    )
    if res.returncode != 0:
        raise RuntimeError(f"gh api {endpoint} exited {res.returncode}: {res.stderr.strip()}")
    return json.loads(res.stdout)


def fetch_workflow_runs(
    repo: str,
    workflow: str,
    *,
    per_page: int = 100,
    include_dispatch: bool = False,
) -> list[dict[str, Any]]:
    # Filter by event=schedule so bursts of manual rehearsals cannot push scheduled runs
    # out of the page window.
    data = _gh_api_json(
        f"repos/{repo}/actions/workflows/{workflow}/runs?event=schedule&per_page={per_page}"
    )
    runs = list(data.get("workflow_runs") or [])
    if include_dispatch:
        ddata = _gh_api_json(
            f"repos/{repo}/actions/workflows/{workflow}/runs?event=workflow_dispatch&per_page=30"
        )
        runs.extend(ddata.get("workflow_runs") or [])
    return runs


def fetch_single_run(repo: str, run_id: int) -> dict[str, Any]:
    return _gh_api_json(f"repos/{repo}/actions/runs/{run_id}")


def fetch_run_jobs(repo: str, run_id: int) -> list[dict[str, Any]]:
    try:
        data = _gh_api_json(f"repos/{repo}/actions/runs/{run_id}/jobs")
        return list(data.get("jobs") or [])
    except Exception as e:
        print(f"[goose-sync-watch] warning: could not fetch jobs for run {run_id}: {e}", file=sys.stderr)
        return []


def _normalize_alerted_keys(raw: Any) -> list[str]:
    keys: list[str] = []
    for item in (raw or []):
        if isinstance(item, int):
            keys.append(f"{item}:1")
        elif isinstance(item, str) and item.strip():
            s = item.strip()
            keys.append(s if ":" in s else f"{s}:1")
    return keys


def load_state(path: Path) -> dict[str, Any]:
    if not path.exists():
        return {"alerted_run_keys": [], "deadman_last_alert_at": None}
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
        if not isinstance(data, dict):
            raise ValueError("state is not a JSON object")
        raw_keys = data.get("alerted_run_keys")
        if raw_keys is None:
            raw_keys = data.get("alerted_run_ids")
        keys = _normalize_alerted_keys(raw_keys)
        deadman_at = data.get("deadman_last_alert_at")
        if deadman_at is not None and not isinstance(deadman_at, str):
            deadman_at = None
        return {"alerted_run_keys": keys, "deadman_last_alert_at": deadman_at}
    except Exception as e:
        print(f"[goose-sync-watch] warning: unreadable state at {path} ({e}); starting fresh", file=sys.stderr)
        return {"alerted_run_keys": [], "deadman_last_alert_at": None}


def save_state(path: Path, state: dict[str, Any]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    trimmed = {
        "alerted_run_keys": list(state.get("alerted_run_keys") or [])[-MAX_ALERTED_IDS:],
        "deadman_last_alert_at": state.get("deadman_last_alert_at"),
    }
    tmp = path.with_suffix(path.suffix + f".tmp.{os.getpid()}")
    tmp.write_text(json.dumps(trimmed, indent=2) + "\n", encoding="utf-8")
    os.replace(tmp, path)


def touch_last_success(state_path: Path, now: datetime.datetime) -> None:
    """Write a lane-deadman-watch-compatible ISO timestamp beside state.json on rc=0."""
    stamp_path = state_path.parent / "last-success"
    stamp_path.parent.mkdir(parents=True, exist_ok=True)
    tmp = stamp_path.with_suffix(f".tmp.{os.getpid()}")
    tmp.write_text(now.strftime("%Y-%m-%dT%H:%M:%SZ") + "\n", encoding="utf-8")
    os.replace(tmp, stamp_path)


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(
        prog="goose-sync-watch",
        description="Alert the goose coordinator when upstream-sync.yml fails or stops succeeding.",
    )
    p.add_argument("--repo", default=DEFAULT_REPO)
    p.add_argument("--workflow", default=DEFAULT_WORKFLOW)
    p.add_argument("--program", default=DEFAULT_PROGRAM)
    p.add_argument("--state-file", default=DEFAULT_STATE_FILE)
    p.add_argument("--pigeon-url", default=os.environ.get("PIGEON_URL", DEFAULT_PIGEON_URL))
    p.add_argument("--token-file", default=os.environ.get("PIGEON_DAEMON_AUTH_TOKEN_FILE", DEFAULT_TOKEN_FILE))
    p.add_argument("--coordinator-cmd", default="coordinator")
    p.add_argument("--coordinator-id", default=None, help="Explicit gse_... target (skips coordinator lookup)")
    p.add_argument("--deadman-days", type=float, default=3.0)
    p.add_argument("--deadman-cooldown-hours", type=float, default=24.0)
    p.add_argument("--max-age-hours", type=float, default=48.0)
    p.add_argument("--include-dispatch", action="store_true")
    p.add_argument("--replay-run-id", type=int, default=None, help="Evaluate a single run id (for proof/testing)")
    p.add_argument("--dry-run", action="store_true", help="Print alerts without sending or writing state")
    p.add_argument("--now", default=None, help="Override current UTC time (ISO8601, test seam)")
    return p


def _deliver(
    args: argparse.Namespace,
    payload: str,
    coord_cache: list[str],
) -> None:
    if args.dry_run:
        target = args.coordinator_id or f"<program:{args.program}>"
        print(f"[goose-sync-watch] DRY-RUN would send to {target}:\n{payload}\n---")
        return
    if not coord_cache:
        cid = args.coordinator_id or resolve_coordinator(args.program, cmd=args.coordinator_cmd)
        coord_cache.append(cid)
    token = read_pigeon_token(args.token_file)
    msg_id = send_swarm(args.pigeon_url, token, coord_cache[0], payload)
    print(f"[goose-sync-watch] sent alert to {coord_cache[0]} (msg_id={msg_id})")


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    now = parse_iso(args.now) if args.now else datetime.datetime.now(datetime.timezone.utc)
    coord_cache: list[str] = []

    if args.replay_run_id is not None:
        run = fetch_single_run(args.repo, args.replay_run_id)
        kind, detail = evaluate_replay_run(run)
        if kind != "alert":
            print(f"[goose-sync-watch] replay quiet ({kind}): {detail}")
            return 0
        jobs = fetch_run_jobs(args.repo, int(run["id"]))
        payload = format_failure_alert(args.repo, args.workflow, run, failed_jobs=jobs)
        _deliver(args, payload, coord_cache)
        return 0

    state_path = Path(args.state_file)
    state = load_state(state_path)
    alerted_keys = set(state["alerted_run_keys"])
    last_deadman_at = parse_iso(state["deadman_last_alert_at"]) if state["deadman_last_alert_at"] else None

    runs = fetch_workflow_runs(args.repo, args.workflow, include_dispatch=args.include_dispatch)
    failed = select_failed_runs(
        runs,
        now=now,
        alerted_keys=alerted_keys,
        max_age_hours=args.max_age_hours,
        include_dispatch=args.include_dispatch,
    )

    rc = 0
    for run in failed:
        run_id = int(run["id"])
        key = run_dedup_key(run)
        jobs = fetch_run_jobs(args.repo, run_id)
        payload = format_failure_alert(args.repo, args.workflow, run, failed_jobs=jobs)
        try:
            _deliver(args, payload, coord_cache)
        except Exception as e:
            print(f"[goose-sync-watch] ERROR delivering failure alert for run {run_id}: {e}", file=sys.stderr)
            rc = 1
            continue
        if not args.dry_run:
            state["alerted_run_keys"].append(key)
            save_state(state_path, state)

    dm_status, dm_text, _ = evaluate_deadman(
        runs,
        now=now,
        deadman_days=args.deadman_days,
        last_alert_at=last_deadman_at,
        cooldown_hours=args.deadman_cooldown_hours,
        repo=args.repo,
        workflow=args.workflow,
    )
    if dm_status == "ok":
        if state["deadman_last_alert_at"] is not None and not args.dry_run:
            state["deadman_last_alert_at"] = None
            save_state(state_path, state)
        if not failed:
            print("[goose-sync-watch] OK: no unalerted failures and recent scheduled success is fresh.")
    elif dm_status == "suppressed":
        print("[goose-sync-watch] dead-man still stale, suppressed by cooldown.")
    elif dm_status == "alert" and dm_text is not None:
        try:
            _deliver(args, dm_text, coord_cache)
        except Exception as e:
            print(f"[goose-sync-watch] ERROR delivering dead-man alert: {e}", file=sys.stderr)
            rc = 1
        else:
            if not args.dry_run:
                state["deadman_last_alert_at"] = now.isoformat().replace("+00:00", "Z")
                save_state(state_path, state)

    if rc == 0 and not args.dry_run:
        touch_last_success(state_path, now)

    return rc


if __name__ == "__main__":
    sys.exit(main())
