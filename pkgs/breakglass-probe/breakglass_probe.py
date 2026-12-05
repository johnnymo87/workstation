#!/usr/bin/env python3
"""Weekly alert-only smoke probe for break-glass recovery wrappers.

Checks goose-breakglass plus the host's secondary heterogeneous CLI:
  - work machines (cloudbox): agy-breakglass (Antigravity CLI, Gemini)
  - personal host (devbox):   claude-breakglass (Claude Code, Max OAuth)

Verifies that each break-glass wrapper can actually authenticate, call a model,
and execute one read-only tool call (reading a temp file containing a random
nonce). Catches credential rot, server-side model/version gates, and tool-use
regressions before an outage, and distinguishes "agy not logged in yet"
(actionable login alert) from a real failure.

Exit codes:
  0  all selected probes passed
  1  one or more probes failed or need login (alert emitted unless --no-alert)
  2  CLI usage error
"""

from __future__ import annotations

import argparse
import json
import os
import secrets
import shutil
import subprocess
import sys
import tempfile
from dataclasses import dataclass
from pathlib import Path
from typing import Callable, Sequence


@dataclass(frozen=True)
class RunResult:
    returncode: int
    stdout: str
    stderr: str


Runner = Callable[[Sequence[str], int], RunResult]


def default_runner(cmd: Sequence[str], timeout: int) -> RunResult:
    try:
        cp = subprocess.run(
            list(cmd),
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            timeout=timeout,
            check=False,
        )
        return RunResult(cp.returncode, cp.stdout or "", cp.stderr or "")
    except FileNotFoundError as exc:
        return RunResult(127, "", f"not found: {exc}")
    except subprocess.TimeoutExpired as exc:
        out = exc.stdout.decode() if isinstance(exc.stdout, bytes) else (exc.stdout or "")
        err = exc.stderr.decode() if isinstance(exc.stderr, bytes) else (exc.stderr or "")
        return RunResult(124, out, f"timed out after {timeout}s: {err}")
    except OSError as exc:
        return RunResult(126, "", f"exec error: {exc}")


@dataclass(frozen=True)
class ProbeOutcome:
    name: str
    ok: bool
    detail: str
    needs_login: bool = False


def _snippet(text: str, limit: int = 240) -> str:
    s = " ".join(text.strip().split())
    return s if len(s) <= limit else s[: limit - 3] + "..."


_AGY_AUTH_MARKERS = (
    "authentication required",
    "authentication failed",
    "not authenticated",
    "not logged into",
    "run 'agy' to log in",
    "please sign in",
    "sign-in update needed",
    "failed to select license",
)


def _is_agy_auth_required(stderr: str, error_field: str = "") -> bool:
    combined = f"{stderr}\n{error_field}".lower()
    return any(marker in combined for marker in _AGY_AUTH_MARKERS)


def probe_goose(
    runner: Runner,
    goose_bin: str,
    model: str,
    probe_file: Path,
    nonce: str,
    timeout: int,
) -> ProbeOutcome:
    cmd = [goose_bin]
    if model:
        cmd += ["--model", model]
    cmd += [
        "run",
        "--no-session",
        "--max-turns",
        "3",
        "-t",
        f"Read {probe_file} and reply with its exact contents only.",
    ]
    res = runner(cmd, timeout)
    if res.returncode != 0:
        return ProbeOutcome(
            "goose-breakglass",
            False,
            f"exit {res.returncode}: {_snippet(res.stderr or res.stdout)}",
        )
    if nonce not in res.stdout:
        return ProbeOutcome(
            "goose-breakglass",
            False,
            f"nonce missing from stdout: {_snippet(res.stdout)}",
        )
    return ProbeOutcome("goose-breakglass", True, "ok")


def probe_claude(
    runner: Runner,
    claude_bin: str,
    model: str,
    probe_file: Path,
    nonce: str,
    timeout: int,
) -> ProbeOutcome:
    cmd = [
        claude_bin,
        "-p",
        f"Read {probe_file} using the Read tool and reply with its exact contents only.",
        "--allowedTools",
        "Read",
        "--max-turns",
        "3",
        "--output-format",
        "json",
    ]
    if model:
        cmd += ["--model", model]
    res = runner(cmd, timeout)
    if res.returncode != 0:
        return ProbeOutcome(
            "claude-breakglass",
            False,
            f"exit {res.returncode}: {_snippet(res.stderr or res.stdout)}",
        )
    try:
        payload = json.loads(res.stdout)
    except json.JSONDecodeError as exc:
        return ProbeOutcome(
            "claude-breakglass",
            False,
            f"invalid json ({exc}): {_snippet(res.stdout)}",
        )
    if payload.get("is_error") is not False:
        return ProbeOutcome(
            "claude-breakglass",
            False,
            f"is_error={payload.get('is_error')!r}: {_snippet(str(payload.get('result', '')))}",
        )
    result_text = str(payload.get("result", ""))
    if nonce not in result_text:
        return ProbeOutcome(
            "claude-breakglass",
            False,
            f"nonce missing from result: {_snippet(result_text)}",
        )
    return ProbeOutcome("claude-breakglass", True, "ok")


def probe_agy(
    runner: Runner,
    agy_bin: str,
    model: str,
    probe_file: Path,
    nonce: str,
    timeout: int,
) -> ProbeOutcome:
    agy_timeout = max(1, timeout - 10)
    cmd = [
        agy_bin,
        "--add-dir",
        str(probe_file.parent),
        "-p",
        f"Use your file-reading tool to read {probe_file} and reply with its exact contents only.",
        "--mode",
        "plan",
        "--output-format",
        "json",
        "--print-timeout",
        f"{agy_timeout}s",
    ]
    if model:
        cmd += ["--model", model]
    res = runner(cmd, timeout)

    payload: dict | None = None
    if res.stdout.strip():
        try:
            parsed = json.loads(res.stdout)
            if isinstance(parsed, dict):
                payload = parsed
        except json.JSONDecodeError:
            payload = None

    if res.returncode == 0 and payload is not None and payload.get("status") == "SUCCESS":
        response_text = str(payload.get("response", ""))
        if nonce in response_text:
            return ProbeOutcome("agy-breakglass", True, "ok")
        return ProbeOutcome(
            "agy-breakglass",
            False,
            f"nonce missing from response: {_snippet(response_text)}",
        )

    err_field = str(payload.get("error", "")) if payload is not None else ""
    if _is_agy_auth_required(res.stderr, err_field):
        return ProbeOutcome(
            "agy-breakglass",
            False,
            "not logged in yet (authentication required; run `agy` interactively to sign into Gemini Enterprise)",
            needs_login=True,
        )

    if res.returncode != 0:
        detail = err_field or res.stderr or res.stdout
        return ProbeOutcome(
            "agy-breakglass",
            False,
            f"exit {res.returncode}: {_snippet(detail)}",
        )
    if payload is None:
        return ProbeOutcome(
            "agy-breakglass",
            False,
            f"invalid json: {_snippet(res.stdout)}",
        )
    return ProbeOutcome(
        "agy-breakglass",
        False,
        f"status={payload.get('status')!r}: {_snippet(err_field or str(payload.get('response', '')))}",
    )


def emit_alert(
    runner: Runner,
    alert_bin: str,
    state_dir: Path,
    host: str,
    failures: Sequence[ProbeOutcome],
    secondary: str = "claude",
) -> None:
    if not alert_bin:
        return
    state_dir.mkdir(parents=True, exist_ok=True)
    state_file = state_dir / "alert.state"
    names = ",".join(f.name for f in failures)

    if all(f.needs_login for f in failures):
        sig = f"breakglass-probe:{host}:{names}:needs-login"
        msg = (
            f"[ACTION NEEDED] breakglass-probe on {host}: agy-breakglass is not logged in yet. "
            "Run `agy` interactively (Use a Google Cloud project -> Continue with Google Cloud -> "
            "Subscriptions -> Gemini Enterprise seat) to complete one-time login. "
            "Emergency fallback: `AGY_ADC_AUTH=true agy-breakglass`."
        )
        ttl = "518400"  # 6d: re-alert on subsequent weekly runs if login is still missing
    else:
        sig = f"breakglass-probe:{host}:{names}"
        details = "; ".join(f"{f.name}: {f.detail}" for f in failures)
        if secondary == "agy" or any(f.name == "agy-breakglass" for f in failures):
            remediation = (
                "Remediation: verify ADC (`gcloud auth application-default login`) and `agy` "
                "Gemini Enterprise login (emergency fallback: `AGY_ADC_AUTH=true agy-breakglass`); "
                "if recovery goose is stale, run `sudo goose-link recovery`."
            )
        else:
            remediation = (
                "Remediation: verify ADC (gcloud auth application-default login) or devbox Claude Max login; "
                "if recovery goose is stale, run `sudo goose-link recovery`."
            )
        msg = f"[WARNING] breakglass-probe failed on {host}: {details}. {remediation}"
        ttl = "0"

    runner([alert_bin, str(state_file), sig, msg, ttl], 30)


def clear_alert_state(state_dir: Path) -> None:
    state_file = state_dir / "alert.state"
    if state_file.exists():
        state_file.unlink()


def run_probes(
    *,
    only: str,
    timeout: int,
    no_alert: bool,
    host: str,
    goose_bin: str,
    claude_bin: str = "claude-breakglass",
    agy_bin: str = "agy-breakglass",
    secondary: str = "claude",
    goose_model: str = "",
    claude_model: str = "",
    agy_model: str = "",
    alert_bin: str = "",
    state_dir: Path,
    runner: Runner = default_runner,
    nonce: str | None = None,
) -> tuple[int, list[ProbeOutcome]]:
    if secondary not in ("claude", "agy"):
        raise ValueError(f"unsupported secondary harness: {secondary!r}")

    token = nonce or f"breakglass-probe-{secrets.token_hex(8)}"
    tmp_dir = Path(tempfile.mkdtemp(prefix="breakglass-probe-"))
    try:
        probe_file = tmp_dir / "probe.txt"
        probe_file.write_text(token + "\n", encoding="utf-8")

        outcomes: list[ProbeOutcome] = []
        if only in ("all", "goose"):
            outcomes.append(
                probe_goose(runner, goose_bin, goose_model, probe_file, token, timeout)
            )
        if only == "claude" or (only == "all" and secondary == "claude"):
            outcomes.append(
                probe_claude(runner, claude_bin, claude_model, probe_file, token, timeout)
            )
        if only == "agy" or (only == "all" and secondary == "agy"):
            outcomes.append(
                probe_agy(runner, agy_bin, agy_model, probe_file, token, timeout)
            )

        failures = [o for o in outcomes if not o.ok]
        if failures:
            if not no_alert:
                emit_alert(runner, alert_bin, state_dir, host, failures, secondary=secondary)
            return 1, outcomes
        if not no_alert:
            clear_alert_state(state_dir)
        return 0, outcomes
    finally:
        shutil.rmtree(tmp_dir, ignore_errors=True)


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Weekly read-only break-glass smoke probe")
    parser.add_argument("--only", choices=("all", "goose", "claude", "agy"), default="all")
    parser.add_argument("--timeout", type=int, default=120)
    parser.add_argument("--no-alert", action="store_true")
    args = parser.parse_args(argv)

    env = os.environ
    host = env.get("BREAKGLASS_PROBE_HOST") or os.uname().nodename
    secondary = env.get("BREAKGLASS_PROBE_SECONDARY", "claude")
    goose_bin = env.get("BREAKGLASS_PROBE_GOOSE_BIN", "goose-breakglass")
    claude_bin = env.get("BREAKGLASS_PROBE_CLAUDE_BIN", "claude-breakglass")
    agy_bin = env.get("BREAKGLASS_PROBE_AGY_BIN", "agy-breakglass")
    goose_model = env.get("BREAKGLASS_PROBE_GOOSE_MODEL", "")
    claude_model = env.get("BREAKGLASS_PROBE_CLAUDE_MODEL", "")
    agy_model = env.get("BREAKGLASS_PROBE_AGY_MODEL", "")
    alert_bin = env.get("BREAKGLASS_PROBE_ALERT", "")
    state_dir = Path(
        env.get(
            "BREAKGLASS_PROBE_STATE",
            str(Path.home() / ".local/state/breakglass-probe"),
        )
    )

    try:
        rc, outcomes = run_probes(
            only=args.only,
            timeout=args.timeout,
            no_alert=args.no_alert,
            host=host,
            goose_bin=goose_bin,
            claude_bin=claude_bin,
            agy_bin=agy_bin,
            secondary=secondary,
            goose_model=goose_model,
            claude_model=claude_model,
            agy_model=agy_model,
            alert_bin=alert_bin,
            state_dir=state_dir,
        )
    except Exception as exc:  # pragma: no cover - defensive last-resort alert
        outcome = ProbeOutcome("breakglass-probe", False, f"unhandled error: {exc}")
        if not args.no_alert:
            try:
                emit_alert(default_runner, alert_bin, state_dir, host, [outcome], secondary=secondary)
            except Exception:
                pass
        print(f"breakglass-probe: FAIL ({outcome.detail})", file=sys.stderr)
        return 1
    for o in outcomes:
        if o.ok:
            status = "PASS"
        elif o.needs_login:
            status = "NEEDS_LOGIN"
        else:
            status = "FAIL"
        print(f"breakglass-probe: {o.name}: {status} ({o.detail})")
    return rc


if __name__ == "__main__":
    sys.exit(main())
