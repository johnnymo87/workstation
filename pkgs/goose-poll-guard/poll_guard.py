#!/usr/bin/env python3
"""Goose PreToolUse poll-guard hook & classifier.

Detects long sleeps, shell polling loops, repeated sleep streaks, and deprecated
polling scripts in worker sessions, logs telemetry to JSONL, and (only when
explicitly put in `enforce` mode) denies with a context-aware redirect pointing
to lgtm-shepherd (`agent-wait add --watch`), `agent-wait`, or `swarm_schedule`.

Design & safety invariants:
  - Env-gated on `WORKER_GUARD=1` (set on goose-serve.service only; lanes,
    interactive CLI `goose`, probes, and standalone `goose run` exit 0 fast).
  - Session-scoped inside goose-serve: coordinators (`coord-sessions/`),
    lanes (`lane-maven-renovate-home`), untagged/system-tagged sessions, and
    per-session opt-outs (`exempt-sessions`) are skipped.
  - Fail-open by contract: any unexpected error, unreadable DB, bad JSON, or
    missing file exits 0 with empty stdout so no worker turn is ever bricked.
  - Default mode is `log-only`: never exits 2 unless mode is explicitly
    `enforce` (via state file `~/.local/state/poll-guard/mode` or
    `POLL_GUARD_MODE=enforce`) and kill-switch `~/.local/state/poll-guard/disabled`
    is absent.
"""

from __future__ import annotations

import dataclasses
import json
import os
import re
import sqlite3
import sys
import tempfile
import time
from pathlib import Path
from typing import Any

# ---- Tunable thresholds (documented in docs/plans/2026-12-09-poll-guard-design.md) ----
LONG_SLEEP_SEC = 60.0
STREAK_MIN_SLEEP_SEC = 15.0
STREAK_WINDOW_SEC = 600.0
STREAK_MIN_COUNT = 3
STREAK_MIN_TOTAL_SEC = 90.0
STREAK_PAIR_MIN_COUNT = 2
LOOP_LOCAL_MAX_SLEEP_SEC = 5.0
LOOP_LOCAL_MAX_BUDGET_SEC = 180.0
LOOP_EXTERNAL_MIN_SLEEP_SEC = 10.0
LOOP_EXTERNAL_MIN_BUDGET_SEC = 120.0
LOOP_GENERIC_MIN_BUDGET_SEC = 300.0
LOOP_UNBOUNDED_MIN_SLEEP_SEC = 10.0
TMP_SCRIPT_MAX_BYTES = 16384

EXEMPT_TAGS = frozenset({
    "stall-watcher-runs",
    "maven-deps-runs",
    "interactive",
    "personal",
})

# ---- Regexes ----
_SLEEP_ARG_RE = re.compile(r"^([0-9]+(?:\.[0-9]+)?)([smhd]?)$")
_ENV_ASSIGN_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*=.*$")
_HEREDOC_OP_RE = re.compile(r"<<(-?)\s*(['\"]?)([A-Za-z_][A-Za-z0-9_-]*)\2")
_CAT_REDIRECT_RE = re.compile(r"(?:^|[;&|\n])\s*(?:cat|tee)\b[^;\n]*?(?:>{1,2}\s*|-a\s+)?(/[^\s;&|\"'<>]+|\./[^\s;&|\"'<>]+)")
_TMP_SCRIPT_REF_RE = re.compile(r"(?:^|[;&|(\n\s])(?:(?:bash|sh|dash|zsh|source|\.)\s+|timeout\s+(?:-[A-Za-z]+\s+\S+\s+)*[0-9]+[smhd]?\s+(?:(?:bash|sh)\s+)?)?(/tmp/[A-Za-z0-9._/-]+\.sh)\b")

_LOOP_KW_RE = re.compile(r"(?:^|[;&|(\n\s])(for|while|until)\b")
_SEQ_BOUND_RE = re.compile(r"\bseq\s+(?:1\s+)?([0-9]+)\b")
_BRACE_BOUND_RE = re.compile(r"\{(?:0|1)\.\.([0-9]+)\}")
_ARITH_BOUND_RE = re.compile(r"\(\([^)]*<[=]?\s*([0-9]+)")
_FOR_WORDLIST_RE = re.compile(r"\bfor\s+[A-Za-z_][A-Za-z0-9_]*\s+in\s+([^;\n]+?)(?:;|\n|\s+do\b)")

_PR_TARGET_RE = re.compile(
    r"\b(gh\s+(?:pr\s+(?:view|checks|list|status|diff)|run\s+(?:view|watch|list)|api\s+[^\n]*pulls/)|"
    r"mergeQueueEntry|statusCheckRollup|monitor-pr\.py|jenkins|buildbuddy)\b",
    re.IGNORECASE,
)
_DEPLOY_TARGET_RE = re.compile(
    r"\b(kubectl\s+(?:rollout|get\s+(?:pods?|deploy|deployment|job|jobs)|wait)|"
    r"argocd|monitor-rollout\.py|dd-cli|docker\s+logs|journalctl\b.*-u\s+|lgtm-mono\s+status)\b",
    re.IGNORECASE,
)
_SLACK_JIRA_TARGET_RE = re.compile(
    r"\b(slack[-_ ]?api|conversations\.replies|conversations\.history|jira|atlassian|/rest/api/[23]/issue)\b",
    re.IGNORECASE,
)
_EXTERNAL_POLL_TARGET_RE = re.compile(
    r"\b(gh\s+(?:pr|run|api)|kubectl\s+(?:rollout|get\s+(?:pods?|deploy|deployment|job|jobs)|wait)|"
    r"argocd|jenkins|dd-cli|gcloud\s+compute|docker\s+logs|journalctl\b|monitor-pr\.py|monitor-rollout\.py)\b",
    re.IGNORECASE,
)
_DETACHED_SYSTEMD_RE = re.compile(r"\bsystemd-run\b[^\n]*--no-block")
_MONITOR_PR_RE = re.compile(r"(?:^|[;&|(\n\s/])monitor-pr\.py\b")
_MONITOR_ROLLOUT_RE = re.compile(r"(?:^|[;&|(\n\s/])monitor-rollout\.py\b")

_UNIT_MULT = {"": 1.0, "s": 1.0, "m": 60.0, "h": 3600.0, "d": 86400.0}


@dataclasses.dataclass
class Classification:
    matched: bool
    rule: str | None = None
    wait_kind: str | None = None
    sleep_sec: float = 0.0
    loop_budget_sec: float = 0.0
    source: str = "none"
    exempt_reason: str | None = None
    redirect_message: str | None = None
    has_any_sleep: bool = False


def parse_sleep_duration(token: str) -> float | None:
    m = _SLEEP_ARG_RE.match(token.strip())
    if not m:
        return None
    return float(m.group(1)) * _UNIT_MULT[m.group(2)]


def split_heredocs(cmd: str) -> tuple[str, list[tuple[str, str, bool]]]:
    """Split shell command into (outer_without_heredoc_bodies, [(header_line, body, executed)]).

    A heredoc is considered executed if:
      - its header line pipes/feeds directly into bash/sh (e.g. `bash <<'EOF'`), OR
      - its header line redirects into a file path that is subsequently executed in the
        outer command (`bash <path>`, `sh <path>`, `timeout ... <path>`, `chmod +x <path>`, etc.).
    """
    lines = cmd.splitlines()
    outer_lines: list[str] = []
    heredocs: list[tuple[str, list[str], str | None]] = []  # (header, body_lines, target_file)
    active_delim: str | None = None
    active_strip_tabs = False
    active_header = ""
    active_body: list[str] = []
    active_target: str | None = None

    for line in lines:
        if active_delim is not None:
            check = line.lstrip("\t") if active_strip_tabs else line
            if check.strip() == active_delim:
                heredocs.append((active_header, active_body, active_target))
                active_delim = None
                active_body = []
                active_header = ""
                active_target = None
            else:
                active_body.append(line)
            continue

        m = _HEREDOC_OP_RE.search(line)
        if m:
            active_strip_tabs = m.group(1) == "-"
            active_delim = m.group(3)
            active_header = line
            active_body = []
            # Detect target file if written via `cat > /path <<EOF` or `tee /path <<EOF`
            tm = re.search(r"(?:>{1,2}\s*|tee\s+(?:-a\s+)?)([^\s;&|<>\"']+)", line[: m.start()])
            active_target = tm.group(1) if tm else None
            outer_lines.append(line)
        else:
            outer_lines.append(line)

    if active_delim is not None:
        # Unterminated heredoc (truncated snippet) — still record it
        heredocs.append((active_header, active_body, active_target))

    outer_text = "\n".join(outer_lines)
    result: list[tuple[str, str, bool]] = []
    for header, body_lines, target in heredocs:
        body = "\n".join(body_lines)
        executed = False
        # Direct shell execution: `bash <<'EOF'`, `sh -s <<'EOF'`
        if re.search(r"(?:^|[;&|(\s])(bash|sh|dash|zsh)\b", header):
            executed = True
        elif target:
            # Whitelist actual execution of target in outer_text (after header line).
            # Excludes syntax checks (`bash -n`), `chmod +x`, `git add`, `shellcheck`, etc.
            esc = re.escape(target)
            after_write = outer_text.replace(header, "", 1)
            for seg in _strip_comments_and_extract_segments(after_write):
                if _DETACHED_SYSTEMD_RE.search(seg):
                    continue
                toks = seg.split()
                idx = 0
                while idx < len(toks) and (toks[idx] in {"then", "do", "else", "elif", "!", "time", "exec", "command"} or _ENV_ASSIGN_RE.match(toks[idx])):
                    idx += 1
                if idx < len(toks) and toks[idx] == "timeout":
                    idx += 1
                    while idx < len(toks) and toks[idx].startswith("-"):
                        idx += 2 if toks[idx] in ("-k", "-s", "--kill-after", "--signal") else 1
                    if idx < len(toks):
                        idx += 1
                if idx >= len(toks):
                    continue
                v = os.path.basename(toks[idx])
                if v in ("bash", "sh", "dash", "zsh"):
                    # Skip flags; `-n` is syntax-check only, not execution.
                    flags = []
                    j = idx + 1
                    while j < len(toks) and toks[j].startswith("-"):
                        flags.append(toks[j])
                        j += 1
                    if any("n" in f.lstrip("-") for f in flags if not f.startswith("--")):
                        continue
                    if j < len(toks) and (toks[j] == target or toks[j].endswith("/" + target)):
                        executed = True
                        break
                elif v in ("source", "."):
                    if idx + 1 < len(toks) and toks[idx + 1] == target:
                        executed = True
                        break
                elif toks[idx] == target or (("/" in toks[idx]) and toks[idx] == f"./{target}"):
                    executed = True
                    break
        result.append((header, body, executed))

    return outer_text, result


def _strip_comments_and_extract_segments(code: str) -> list[str]:
    """Split shell code into simple-command segments respecting quotes and comments.

    Quoted strings are replaced by placeholders inside outer segments EXCEPT that
    `bash -c '...'` / `sh -c '...'` payloads (when not under `systemd-run --no-block`)
    are recursively unpacked as additional segments so `bash -c 'sleep 120'` is caught
    while `bd note "sleep 120"` or `git commit -m "sleep 120"` is ignored.
    """
    segments: list[str] = []
    buf: list[str] = []
    in_sq = False
    in_dq = False
    escaped = False
    i = 0
    n = len(code)

    # Track quoted literals per segment so we can inspect `bash -c '<payload>'`
    seg_quotes: list[str] = []
    cur_quote: list[str] = []

    def flush() -> None:
        nonlocal buf, seg_quotes
        seg = "".join(buf).strip()
        if seg:
            segments.append(seg)
            # Unpack `bash -c <q>` / `sh -c <q>` unless detached via systemd-run --no-block
            if (
                seg_quotes
                and not _DETACHED_SYSTEMD_RE.search(seg)
                and re.search(r"(?:^|\s)(?:bash|sh|dash|zsh)\s+(?:-[a-zA-Z]*c[a-zA-Z]*)\b", seg)
            ):
                # Do not unpack container entrypoints like `kubectl run ... -- sh -c 'sleep ...'`
                if not re.search(r"\b(?:kubectl\s+run|docker\s+run)\b", seg):
                    for q in seg_quotes:
                        segments.extend(_strip_comments_and_extract_segments(q))
        buf = []
        seg_quotes = []

    while i < n:
        ch = code[i]
        if escaped:
            if in_dq:
                cur_quote.append(ch)
            escaped = False
            i += 1
            continue

        if in_sq:
            if ch == "'":
                in_sq = False
                seg_quotes.append("".join(cur_quote))
                cur_quote = []
                buf.append("__Q__")
            else:
                cur_quote.append(ch)
            i += 1
            continue

        if in_dq:
            if ch == "\\":
                escaped = True
                i += 1
                continue
            if ch == '"':
                in_dq = False
                seg_quotes.append("".join(cur_quote))
                cur_quote = []
                buf.append("__Q__")
            else:
                cur_quote.append(ch)
            i += 1
            continue

        # Outside quotes
        if ch == "\\":
            escaped = True
            i += 1
            continue
        if ch == "'":
            in_sq = True
            cur_quote = []
            i += 1
            continue
        if ch == '"':
            in_dq = True
            cur_quote = []
            i += 1
            continue
        if ch == "#":
            # Shell comment to end of line (only at start or after whitespace/separator)
            if not buf or buf[-1] in (" ", "\t", "\n", ";", "&", "|", "(", "{"):
                while i < n and code[i] != "\n":
                    i += 1
                continue
        if ch in (";", "\n", "|", "&", "(", ")", "{", "}"):
            flush()
            i += 1
            continue
        buf.append(ch)
        i += 1

    flush()
    return segments


def _extract_command_sleeps(code: str) -> tuple[list[float], bool, bool]:
    """Return (sleep_durations_sec, saw_container_entrypoint_sleep, saw_detached_systemd_sleep)."""
    segments = _strip_comments_and_extract_segments(code)
    sleeps: list[float] = []
    container_sleep = False
    detached_sleep = False

    shell_prefixes = {"then", "do", "else", "elif", "!", "command", "builtin", "exec", "time", "nohup", "setsid"}

    for seg in segments:
        if _DETACHED_SYSTEMD_RE.search(seg):
            if "sleep" in seg or re.search(r"\bsleep\b", code):
                detached_sleep = True
            continue
        if re.search(r"\b(?:kubectl\b[^\n]*\brun\b|docker\s+run)\b", seg) and re.search(r"\bsleep\b", seg):
            container_sleep = True
            continue

        tokens = seg.split()
        idx = 0
        # Skip leading shell keywords, env assignments, and `timeout [opts] <dur>`
        while idx < len(tokens):
            tok = tokens[idx]
            if tok in shell_prefixes or _ENV_ASSIGN_RE.match(tok):
                idx += 1
                continue
            if tok == "timeout":
                idx += 1
                # Skip timeout flags and its duration arg
                while idx < len(tokens) and tokens[idx].startswith("-"):
                    if tokens[idx] in ("-k", "-s", "--kill-after", "--signal"):
                        idx += 2
                    else:
                        idx += 1
                if idx < len(tokens):
                    idx += 1  # timeout duration
                continue
            if tok == "env":
                idx += 1
                while idx < len(tokens) and (tokens[idx].startswith("-") or _ENV_ASSIGN_RE.match(tokens[idx])):
                    idx += 1
                continue
            break

        if idx >= len(tokens):
            continue
        verb = os.path.basename(tokens[idx])
        if verb == "sleep" and idx + 1 < len(tokens):
            total = 0.0
            got_any = False
            for arg in tokens[idx + 1 :]:
                if arg.startswith(">") or arg.startswith("<") or arg.startswith("2>"):
                    break
                dur = parse_sleep_duration(arg)
                if dur is not None:
                    total += dur
                    got_any = True
                else:
                    break
            if got_any:
                sleeps.append(total)

    return sleeps, container_sleep, detached_sleep


def _estimate_loop_iters(code: str) -> int | None:
    for rx in (_SEQ_BOUND_RE, _BRACE_BOUND_RE, _ARITH_BOUND_RE):
        m = rx.search(code)
        if m:
            try:
                return int(m.group(1))
            except ValueError:
                pass
    wm = _FOR_WORDLIST_RE.search(code)
    if wm:
        body = wm.group(1).strip()
        # Only count static word lists (no command substitution / globs / vars)
        if body and not any(ch in body for ch in ("$", "`", "*", "?", "{")):
            words = body.split()
            if words:
                return len(words)
    return None


def _extract_loop_bodies(code: str) -> list[tuple[str, int | None]]:
    """Extract (loop_text, estimated_iters) blocks for real `for/while/until ... do ... done` loops."""
    if not _LOOP_KW_RE.search(code):
        return []
    loops: list[tuple[str, int | None]] = []
    for m in re.finditer(r"(?:^|[;&|(\n\s])((?:for|while|until)\b[\s\S]*?\bdo\b[\s\S]*?\bdone\b)", code):
        block = m.group(1)
        iters = _estimate_loop_iters(block)
        loops.append((block, iters))
    return loops


def infer_wait_kind(text: str, recent_context: str = "") -> str:
    """Infer what the worker is waiting on from command text (and optional recent context)."""
    combined = f"{text}\n{recent_context}" if recent_context else text
    if _PR_TARGET_RE.search(combined):
        return "pr_poll"
    if _SLACK_JIRA_TARGET_RE.search(combined):
        return "slack_jira_poll"
    if _DEPLOY_TARGET_RE.search(combined):
        return "deploy_poll"
    return "generic_sleep"


def build_redirect_message(wait_kind: str, rule: str, sleep_sec: float, loop_budget_sec: float) -> str:
    detail = (
        f"loop budget ~{int(loop_budget_sec)}s"
        if rule == "poll_loop" and loop_budget_sec > 0
        else (f"sleep {int(sleep_sec)}s" if sleep_sec > 0 else rule)
    )
    if wait_kind == "pr_poll":
        return (
            f"poll-guard ({rule}, {detail}): do not sleep/poll on a PR or CI. "
            "For your OWN PR, register ownership once with `agent-wait add --pr <owner/repo#N> --watch` "
            "(if not already registered), arm auto-merge if permitted, and end your turn — lgtm-shepherd "
            "wakes you on CI failure, review feedback, or conflicts (`load_skill('shepherding-pull-requests')`). "
            "For SOMEONE ELSE's PR, run `agent-wait add --pr <owner/repo#N> --until merged` "
            "(or `approved`/`feedback`) and end your turn (`load_skill('scheduling-wakes')`)."
        )
    if wait_kind == "slack_jira_poll":
        return (
            f"poll-guard ({rule}, {detail}): do not sleep/poll for a Slack or Jira reply. "
            "Register a wait and end your turn: "
            "`agent-wait add --slack <permalink-or-channel-id> --note '<what to do>'` or "
            "`agent-wait add --jira <KEY-123> --until comment` (or `status:<name>`). "
            "See `load_skill('scheduling-wakes')`."
        )
    if wait_kind == "deploy_poll":
        return (
            f"poll-guard ({rule}, {detail}): do not block your turn sleeping on a rollout, monitor, or daemon cycle. "
            "For a Datadog log condition, use `agent-wait add --log '<query>' --match '<pattern>'`. "
            "For a timed follow-up check (rollout/service cycle), call "
            "`swarm_schedule(after: '10m', ref: '<bead/PR>', message: '<self-contained check>')` and end your turn. "
            "See `load_skill('monitoring-deployments')` and `load_skill('scheduling-wakes')`."
        )
    return (
        f"poll-guard ({rule}, {detail}): do not hold a turn open with long sleeps or sleep loops "
        "(it wastes context and blocks quiet windows). Use the right wait tool and end your turn: "
        "(1) own PR/CI -> `agent-wait add --pr <owner/repo#N> --watch` (lgtm-shepherd wakes you); "
        "(2) other PR / Slack / Jira / date -> `agent-wait add --pr|--slack|--jira|--at ...`; "
        "(3) timed check back -> `swarm_schedule(after: '5m', ref: '<bead/PR>', message: '<self-contained>')`. "
        "Short local readiness loops (<=5s/iter, <=3m total checking ss/localhost/systemctl) remain allowed."
    )


def _analyze_code_block(code: str, source: str, recent_context: str = "") -> Classification:
    # 1. Deprecated monitor scripts
    if _MONITOR_PR_RE.search(code):
        return Classification(
            matched=True,
            rule="deprecated_monitor",
            wait_kind="pr_poll",
            source=source,
            redirect_message=build_redirect_message("pr_poll", "deprecated_monitor", 0.0, 0.0),
        )

    sleeps, container_sleep, detached_sleep = _extract_command_sleeps(code)

    # 2. Check loops first (so a `for i in $(seq 1 40); do ... sleep 30; done` gets rule=poll_loop)
    loops = _extract_loop_bodies(code)
    for loop_text, iters in loops:
        loop_sleeps, _, _ = _extract_command_sleeps(loop_text)
        if not loop_sleeps:
            continue
        max_s = max(loop_sleeps)
        budget = (iters * max_s) if iters is not None else 0.0
        has_external = bool(_EXTERNAL_POLL_TARGET_RE.search(loop_text))

        # Explicit local-readiness exemption (AGENTS.md bounded local polls)
        if (
            max_s <= LOOP_LOCAL_MAX_SLEEP_SEC
            and iters is not None
            and budget <= LOOP_LOCAL_MAX_BUDGET_SEC
            and not has_external
        ):
            continue

        if (
            max_s >= LONG_SLEEP_SEC
            or (has_external and max_s >= LOOP_EXTERNAL_MIN_SLEEP_SEC and (iters is None or budget >= LOOP_EXTERNAL_MIN_BUDGET_SEC))
            or (iters is not None and budget >= LOOP_GENERIC_MIN_BUDGET_SEC)
            or (iters is None and max_s >= LOOP_UNBOUNDED_MIN_SLEEP_SEC)
        ):
            wk = infer_wait_kind(loop_text, recent_context)
            return Classification(
                matched=True,
                rule="poll_loop",
                wait_kind=wk,
                sleep_sec=max_s,
                loop_budget_sec=budget,
                source=source,
                redirect_message=build_redirect_message(wk, "poll_loop", max_s, budget),
                has_any_sleep=True,
            )

    if _MONITOR_ROLLOUT_RE.search(code) and loops:
        return Classification(
            matched=True,
            rule="deprecated_monitor",
            wait_kind="deploy_poll",
            source=source,
            redirect_message=build_redirect_message("deploy_poll", "deprecated_monitor", 0.0, 0.0),
        )

    # 3. Single long sleep >= 60s
    if sleeps:
        max_s = max(sleeps)
        if max_s >= LONG_SLEEP_SEC:
            wk = infer_wait_kind(code, recent_context)
            return Classification(
                matched=True,
                rule="long_sleep",
                wait_kind=wk,
                sleep_sec=max_s,
                source=source,
                redirect_message=build_redirect_message(wk, "long_sleep", max_s, 0.0),
                has_any_sleep=True,
            )
        # Short sleep (<60s) — may be exempt local loop or standalone short sleep
        if loops:
            return Classification(
                matched=False,
                sleep_sec=max_s,
                source=source,
                exempt_reason="local_readiness_loop",
                has_any_sleep=True,
            )
        return Classification(
            matched=False,
            sleep_sec=max_s,
            source=source,
            exempt_reason="short_sleep",
            has_any_sleep=True,
        )

    if container_sleep:
        return Classification(matched=False, exempt_reason="container_entrypoint")
    if detached_sleep:
        return Classification(matched=False, exempt_reason="detached_systemd_run")
    return Classification(matched=False)


def _read_invoked_tmp_scripts(outer_code: str) -> list[tuple[str, str]]:
    """Read small existing /tmp/*.sh scripts invoked (or template-copied then invoked) by outer_code."""
    if _DETACHED_SYSTEMD_RE.search(outer_code):
        return []
    # Only read /tmp/*.sh files if the command actually invokes a /tmp/*.sh script
    invokes_tmp = False
    for seg in _strip_comments_and_extract_segments(outer_code):
        if _DETACHED_SYSTEMD_RE.search(seg):
            continue
        if re.search(r"(?:^|\s)(?:(?:bash|sh|dash|zsh|source|\.)\s+(?!-[a-zA-Z]*n\b)|timeout\s+\S+\s+(?:(?:bash|sh)\s+)?)?/tmp/[A-Za-z0-9._/-]+\.sh\b", seg):
            if not re.match(r"^\s*(?:cat|ls|rm|wc|head|tail|chmod|grep|rg|sed|cp|mv|stat|file)\b", seg):
                invokes_tmp = True
                break
    if not invokes_tmp:
        return []

    out: list[tuple[str, str]] = []
    seen: set[str] = set()
    for m in re.finditer(r"(/tmp/[A-Za-z0-9._/-]+\.sh)\b", outer_code):
        raw_path = m.group(1)
        if raw_path in seen:
            continue
        seen.add(raw_path)
        try:
            p = Path(raw_path).resolve()
            if not str(p).startswith("/tmp/") or not p.is_file():
                continue
            if p.stat().st_size > TMP_SCRIPT_MAX_BYTES:
                continue
            out.append((raw_path, p.read_text(encoding="utf-8", errors="replace")))
        except OSError:
            continue
    return out


def classify_command(
    command: str,
    *,
    allow_tmp_script_read: bool = True,
    now_s: float | None = None,
    streak_history: list[tuple[float, float]] | None = None,
    recent_context: str = "",
) -> Classification:
    """Classify one shell command string. Pure except optional /tmp/*.sh read."""
    if not command or not command.strip():
        return Classification(matched=False)

    outer, heredocs = split_heredocs(command)

    # 1. Analyze outer command
    res = _analyze_code_block(outer, "direct", recent_context)
    if res.matched:
        return res

    # 2. Analyze any executed heredocs
    non_exec_heredoc_had_sleep = False
    for _hdr, body, executed in heredocs:
        if executed:
            hres = _analyze_code_block(body, "exec_heredoc", f"{outer}\n{recent_context}")
            if hres.matched:
                return hres
            if hres.has_any_sleep and not res.has_any_sleep:
                res = hres
        else:
            if re.search(r"\bsleep\s+[0-9]", body):
                non_exec_heredoc_had_sleep = True

    # 3. Analyze any invoked /tmp/*.sh scripts on disk (live hook mode)
    if allow_tmp_script_read:
        for _path, body in _read_invoked_tmp_scripts(outer):
            sres = _analyze_code_block(body, "tmp_script", f"{outer}\n{recent_context}")
            if sres.matched:
                return sres

    # 4. Streak check for repeated shorter sleeps (15s <= sleep < 60s)
    if (
        res.exempt_reason == "short_sleep"
        and res.sleep_sec >= STREAK_MIN_SLEEP_SEC
        and streak_history is not None
    ):
        ts = now_s if now_s is not None else time.time()
        cutoff = ts - STREAK_WINDOW_SEC
        recent = [(t, s) for (t, s) in streak_history if t >= cutoff and s >= STREAK_MIN_SLEEP_SEC]
        total_count = len(recent) + 1
        total_sec = sum(s for _, s in recent) + res.sleep_sec
        if total_count >= STREAK_MIN_COUNT or (
            total_count >= STREAK_PAIR_MIN_COUNT and total_sec >= STREAK_MIN_TOTAL_SEC
        ):
            wk = infer_wait_kind(outer, recent_context)
            return Classification(
                matched=True,
                rule="sleep_streak",
                wait_kind=wk,
                sleep_sec=res.sleep_sec,
                loop_budget_sec=total_sec,
                source=res.source,
                redirect_message=build_redirect_message(wk, "sleep_streak", res.sleep_sec, total_sec),
                has_any_sleep=True,
            )

    if not res.exempt_reason and non_exec_heredoc_had_sleep:
        return Classification(matched=False, exempt_reason="non_exec_heredoc")
    return res


# ---- Hook runtime (state, exemptions, telemetry, CLI entrypoint) ----

def _state_dir() -> Path:
    return Path(os.environ.get("POLL_GUARD_STATE_DIR", os.path.expanduser("~/.local/state/poll-guard")))


def _tags_db_path() -> Path:
    return Path(os.environ.get("POLL_GUARD_TAGS_DB", os.path.expanduser("~/.local/share/oc-tags/tags.db")))


def resolve_mode(state_dir: Path) -> str:
    """Resolve effective mode: 'off' | 'log-only' | 'enforce'. Always defaults to 'log-only'."""
    if (state_dir / "disabled").exists():
        return "off"
    mode_file = state_dir / "mode"
    if mode_file.is_file():
        try:
            val = mode_file.read_text(encoding="utf-8").strip().lower()
            if val in ("off", "log-only", "enforce"):
                return val
        except OSError:
            pass
    env_mode = os.environ.get("POLL_GUARD_MODE", "log-only").strip().lower()
    if env_mode in ("off", "log-only", "enforce"):
        return env_mode
    return "log-only"


def lookup_session_tag(session_id: str, tags_db: Path) -> tuple[str | None, bool]:
    """Return (tag_or_none, lookup_ok). Fail-open on DB errors."""
    if not session_id or not tags_db.is_file():
        return None, False
    try:
        conn = sqlite3.connect(f"file:{tags_db}?mode=ro", uri=True, timeout=0.05)
        try:
            row = conn.execute(
                "SELECT tag FROM session_tag WHERE session_id = ?",
                (f"goose:{session_id}",),
            ).fetchone()
            return (row[0] if row else None), True
        finally:
            conn.close()
    except Exception:
        return None, False


def check_session_exempt(
    session_id: str,
    working_dir: str,
    state_dir: Path,
    tags_db: Path,
) -> tuple[str | None, str | None]:
    """Return (skip_reason_or_none, program_tag_or_none)."""
    wd = working_dir or ""
    if "/.local/state/stall-watch/coord-sessions/" in wd or wd.endswith("/coord-sessions"):
        return "coordinator", "stall-watcher-runs"
    if "lane-maven-renovate-home" in wd or "/.local/state/lane-" in wd:
        return "lane", "maven-deps-runs"

    exempt_file = state_dir / "exempt-sessions"
    if session_id and exempt_file.is_file():
        try:
            exempt_ids = {
                ln.strip() for ln in exempt_file.read_text(encoding="utf-8").splitlines() if ln.strip() and not ln.strip().startswith("#")
            }
            if session_id in exempt_ids:
                return "exempt_file", None
        except OSError:
            pass

    tag, ok = lookup_session_tag(session_id, tags_db)
    if ok:
        if tag is None:
            return "untagged", None
        prog = tag.split("/")[0] if "/" in tag else tag
        if prog in EXEMPT_TAGS or tag in EXEMPT_TAGS:
            return "exempt_tag", prog
        return None, prog
    # tags.db missing/unreadable -> fail-open (exempt)
    return "tags_db_unavailable", None


def _load_streak_state(state_dir: Path, session_id: str) -> tuple[list[tuple[float, float]], str]:
    safe_id = re.sub(r"[^A-Za-z0-9_.-]", "_", session_id or "unknown")
    p = state_dir / "streaks" / f"{safe_id}.json"
    if not p.is_file():
        return [], ""
    try:
        data = json.loads(p.read_text(encoding="utf-8"))
        sleeps = [(float(x[0]), float(x[1])) for x in data.get("sleeps", []) if isinstance(x, list) and len(x) == 2]
        last_cmd = str(data.get("last_cmd", ""))[:400]
        return sleeps, last_cmd
    except Exception:
        return [], ""


def _save_streak_state(
    state_dir: Path,
    session_id: str,
    sleeps: list[tuple[float, float]],
    last_cmd: str,
    now_s: float,
) -> None:
    try:
        safe_id = re.sub(r"[^A-Za-z0-9_.-]", "_", session_id or "unknown")
        sdir = state_dir / "streaks"
        sdir.mkdir(parents=True, exist_ok=True)
        cutoff = now_s - STREAK_WINDOW_SEC
        pruned = [[round(t, 2), round(s, 2)] for (t, s) in sleeps if t >= cutoff][-20:]
        payload = json.dumps({"sleeps": pruned, "last_cmd": last_cmd[:400]})
        fd, tmp = tempfile.mkstemp(prefix=f".{safe_id}.", dir=str(sdir))
        try:
            os.write(fd, payload.encode("utf-8"))
        finally:
            os.close(fd)
        os.replace(tmp, str(sdir / f"{safe_id}.json"))
    except Exception:
        pass


def _append_event(state_dir: Path, event: dict[str, Any]) -> None:
    try:
        state_dir.mkdir(parents=True, exist_ok=True)
        path = state_dir / "events.jsonl"
        line = json.dumps(event, separators=(",", ":"), ensure_ascii=True) + "\n"
        with open(path, "a", encoding="utf-8") as f:
            f.write(line)
    except Exception:
        pass


def handle_payload(payload: dict[str, Any], *, now_s: float | None = None) -> tuple[int, str]:
    """Process one PreToolUse JSON payload. Returns (exit_code, stderr_message)."""
    if os.environ.get("WORKER_GUARD") != "1":
        return 0, ""

    state_dir = _state_dir()
    mode = resolve_mode(state_dir)
    if mode == "off":
        return 0, ""

    tool_name = str(payload.get("tool_name") or "")
    if tool_name not in ("shell", "developer__shell"):
        return 0, ""

    tool_input = payload.get("tool_input")
    if not isinstance(tool_input, dict):
        return 0, ""
    command = tool_input.get("command")
    if not isinstance(command, str) or not command.strip():
        return 0, ""

    session_id = str(payload.get("session_id") or "")
    working_dir = str(payload.get("working_dir") or "")
    ts = now_s if now_s is not None else time.time()

    skip_reason, program = check_session_exempt(session_id, working_dir, state_dir, _tags_db_path())
    if skip_reason is not None:
        return 0, ""

    sleeps_hist, last_cmd = _load_streak_state(state_dir, session_id)
    cls = classify_command(
        command,
        allow_tmp_script_read=True,
        now_s=ts,
        streak_history=sleeps_hist,
        recent_context=last_cmd,
    )

    # Update lightweight per-session streak / recent-command memory
    if cls.has_any_sleep and cls.sleep_sec >= STREAK_MIN_SLEEP_SEC:
        sleeps_hist.append((ts, cls.sleep_sec))
        _save_streak_state(state_dir, session_id, sleeps_hist, last_cmd, ts)
    elif not cls.has_any_sleep:
        # Remember non-sleep command so a bare `sleep 60` next turn knows what it's polling
        if _EXTERNAL_POLL_TARGET_RE.search(command) or _SLACK_JIRA_TARGET_RE.search(command):
            _save_streak_state(state_dir, session_id, sleeps_hist, command[:400], ts)

    if not cls.matched:
        return 0, ""

    outcome = "deny" if mode == "enforce" else "would_deny"
    _append_event(
        state_dir,
        {
            "ts": int(ts),
            "session_id": session_id,
            "program": program or "unknown",
            "working_dir": working_dir,
            "tool_name": tool_name,
            "tool_call_id": payload.get("tool_call_id"),
            "mode": mode,
            "outcome": outcome,
            "rule": cls.rule,
            "wait_kind": cls.wait_kind,
            "source": cls.source,
            "sleep_sec": round(cls.sleep_sec, 1),
            "loop_budget_sec": round(cls.loop_budget_sec, 1),
            "cmd_prefix": command.replace("\n", " \\n ")[:200],
        },
    )

    if mode == "enforce" and cls.redirect_message:
        return 2, cls.redirect_message
    return 0, ""


def main() -> int:
    try:
        if os.environ.get("WORKER_GUARD") != "1":
            return 0
        raw = sys.stdin.read()
        if not raw.strip():
            return 0
        payload = json.loads(raw)
        if not isinstance(payload, dict):
            return 0
        rc, err = handle_payload(payload)
        if rc == 2 and err:
            sys.stderr.write(err + "\n")
        return rc
    except Exception:
        # Strict fail-open: never block or emit noisy stdout/stderr on unexpected errors.
        return 0


if __name__ == "__main__":
    sys.exit(main())
