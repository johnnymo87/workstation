#!/usr/bin/env python3
"""Weekly alert-only smoke probe for goose-breakglass and claude-breakglass.

Verifies that each break-glass wrapper can actually authenticate, call a model,
and execute one read-only tool call (reading a temp file containing a random
nonce). Catches credential rot, server-side model/version gates, and tool-use
regressions before an outage.

Exit codes:
  0  all selected probes passed
  1  one or more probes failed (alert emitted unless --no-alert)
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


def _snippet(text: str, limit: int = 240) -> str:
    s = " ".join(text.strip().split())
    return s if len(s) <= limit else s[: limit - 3] + "..."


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


def emit_alert(
    runner: Runner,
    alert_bin: str,
    state_dir: Path,
    host: str,
    failures: Sequence[ProbeOutcome],
) -> None:
    if not alert_bin:
        return
    state_dir.mkdir(parents=True, exist_ok=True)
    state_file = state_dir / "alert.state"
    names = ",".join(f.name for f in failures)
    sig = f"breakglass-probe:{host}:{names}"
    details = "; ".join(f"{f.name}: {f.detail}" for f in failures)
    msg = (
        f"[WARNING] breakglass-probe failed on {host}: {details}. "
        "Remediation: verify ADC (gcloud auth application-default login) or devbox Claude Max login; "
        "if recovery goose is stale, run `sudo goose-link recovery`."
    )
    runner([alert_bin, str(state_file), sig, msg, "0"], 30)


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
    claude_bin: str,
    goose_model: str,
    claude_model: str,
    alert_bin: str,
    state_dir: Path,
    runner: Runner = default_runner,
    nonce: str | None = None,
) -> tuple[int, list[ProbeOutcome]]:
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
        if only in ("all", "claude"):
            outcomes.append(
                probe_claude(runner, claude_bin, claude_model, probe_file, token, timeout)
            )

        failures = [o for o in outcomes if not o.ok]
        if failures:
            if not no_alert:
                emit_alert(runner, alert_bin, state_dir, host, failures)
            return 1, outcomes
        if not no_alert:
            clear_alert_state(state_dir)
        return 0, outcomes
    finally:
        shutil.rmtree(tmp_dir, ignore_errors=True)


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Weekly read-only break-glass smoke probe")
    parser.add_argument("--only", choices=("all", "goose", "claude"), default="all")
    parser.add_argument("--timeout", type=int, default=120)
    parser.add_argument("--no-alert", action="store_true")
    args = parser.parse_args(argv)

    env = os.environ
    host = env.get("BREAKGLASS_PROBE_HOST") or os.uname().nodename
    goose_bin = env.get("BREAKGLASS_PROBE_GOOSE_BIN", "goose-breakglass")
    claude_bin = env.get("BREAKGLASS_PROBE_CLAUDE_BIN", "claude-breakglass")
    goose_model = env.get("BREAKGLASS_PROBE_GOOSE_MODEL", "")
    claude_model = env.get("BREAKGLASS_PROBE_CLAUDE_MODEL", "")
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
            goose_model=goose_model,
            claude_model=claude_model,
            alert_bin=alert_bin,
            state_dir=state_dir,
        )
    except Exception as exc:  # pragma: no cover - defensive last-resort alert
        outcome = ProbeOutcome("breakglass-probe", False, f"unhandled error: {exc}")
        if not args.no_alert:
            try:
                emit_alert(default_runner, alert_bin, state_dir, host, [outcome])
            except Exception:
                pass
        print(f"breakglass-probe: FAIL ({outcome.detail})", file=sys.stderr)
        return 1
    for o in outcomes:
        status = "PASS" if o.ok else "FAIL"
        print(f"breakglass-probe: {o.name}: {status} ({o.detail})")
    return rc


if __name__ == "__main__":
    sys.exit(main())
