#!/usr/bin/env python3
"""Goose PreToolUse & Stop poll-guard hook & classifier.

Detects long sleeps, blocking watch commands (`gh pr checks --watch`,
`gh run watch`), shell polling loops, repeated sleep streaks, and deprecated
polling scripts in worker sessions, logs telemetry to JSONL, and (only when
explicitly put in `enforce` mode by unit env) denies with a context-aware
redirect pointing to lgtm-shepherd (`agent-wait add --watch`), `agent-wait`,
or `swarm_schedule`. Also handles `Stop` / `SessionStart` hooks
to clear streak and recent-command state across turn boundaries.

Design & safety invariants:
  - Installed in goose-serve's dedicated WorkingDirectory
    (`~/.local/state/goose-serve/.agents/plugins/poll-guard`) so standalone
    `goose run` lanes and interactive CLI `goose` never discover it.
  - Belt-and-suspenders env gate on `WORKER_GUARD=1` (set on goose-serve.service
    only; any process without it exits 0 fast).
  - Session-scoped inside goose-serve: coordinators (`coord-sessions/`),
    lanes (`lane-maven-renovate-home`), untagged/subagent/system-tagged
    sessions, and per-session opt-outs (`exempt-sessions`) are skipped.
  - Mode file (`~/.local/state/poll-guard/mode`) is downgrade-only: it can
    lower `enforce` -> `log-only` or `off`, but can never escalate `log-only`
    to `enforce`. Only `POLL_GUARD_MODE=enforce` from the unit env can enforce.
  - Fail-open by contract: any unexpected error, unreadable DB, bad JSON, or
    missing file exits 0 with empty stdout so no worker turn is ever bricked.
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

# ---- Tunable thresholds ----
LONG_SLEEP_SEC = 60.0
LAST_CMD_TTL_SEC = 120.0
STREAK_MIN_SLEEP_SEC = 15.0
STREAK_WINDOW_SEC = 300.0
STREAK_MIN_COUNT = 3
STREAK_MIN_TOTAL_SEC = 90.0
STREAK_PAIR_MIN_COUNT = 2
LOOP_LOCAL_MAX_SLEEP_SEC = 5.0
LOOP_LOCAL_MAX_BUDGET_SEC = 180.0
LOOP_EXTERNAL_MIN_SLEEP_SEC = 10.0
LOOP_EXTERNAL_MIN_BUDGET_SEC = 120.0
LOOP_GENERIC_MIN_BUDGET_SEC = 300.0
LOOP_UNBOUNDED_MIN_SLEEP_SEC = 10.0
LOOP_HARNESS_MAX_BUDGET_SEC = 480.0
TMP_SCRIPT_MAX_BYTES = 16384

EXEMPT_TAGS = frozenset({
    "stall-watcher-runs",
    "maven-deps-runs",
    "interactive",
    "personal",
    "e2e",
    "e2e-test",
})

_MODE_RANK = {"off": 0, "log-only": 1, "enforce": 2}
_SHELL_PREFIXES = frozenset({"then", "do", "else", "elif", "!", "command", "builtin", "exec", "time", "nohup", "setsid"})

# ---- Regexes ----
_SLEEP_ARG_RE = re.compile(r"^([0-9]+(?:\.[0-9]+)?)([smhd]?)$")
_ENV_ASSIGN_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*=.*$")
_HEREDOC_OP_RE = re.compile(r"<<(-?)\s*(['\"]?)([A-Za-z_][A-Za-z0-9_-]*)\2")
_SEQ_BOUND_RE = re.compile(r"\bseq\s+(?:1\s+)?([0-9]+)\b")
_BRACE_BOUND_RE = re.compile(r"\{(?:0|1)\.\.([0-9]+)\}")
_ARITH_BOUND_RE = re.compile(r"\(\([^)]*<[=]?\s*([0-9]+)")
_FOR_WORDLIST_RE = re.compile(r"\bfor\s+[A-Za-z_][A-Za-z0-9_]*\s+in\s+([^;\n]+?)(?:;|\n|\s+do\b)")

_PR_TARGET_PAT = (
    r"\b(?:gh\s+(?:pr\s+(?:view|checks|list|status|diff|create)|run\s+(?:view|watch|list)|api\s+[^\n]*pulls/)|"
    r"az\s+pipelines|"
    r"mergeQueueEntry|statusCheckRollup|monitor-pr\.py|jenkins|buildbuddy)\b"
)
_DEPLOY_TARGET_PAT = (
    r"\b(?:kubectl-ate\s+(?:get|logs|describe|wait|status)|"
    r"kubectl\s+(?:rollout|get\s+(?:pods?|deploy|deployment|job|jobs)|wait)|"
    r"argocd|monitor-rollout\.py|dd-cli|docker\s+logs|journalctl\b[^\n]*-u\s+|lgtm-mono\s+status)\b"
)
_EXTRA_EXTERNAL_POLL_PAT = r"\b(?:gh\s+(?:pr|run|api)|gcloud\s+compute|journalctl)\b"

_PR_TARGET_RE = re.compile(_PR_TARGET_PAT, re.IGNORECASE)
_DEPLOY_TARGET_RE = re.compile(_DEPLOY_TARGET_PAT, re.IGNORECASE)
_SLACK_JIRA_TARGET_RE = re.compile(
    r"\b(slack[-_ ]?api|conversations\.replies|conversations\.history|atlassian)\b|(?<!no-)\bjira\b|/rest/api/[23]/issue\b",
    re.IGNORECASE,
)
_EXTERNAL_POLL_TARGET_RE = re.compile(
    rf"(?:{_PR_TARGET_PAT}|{_DEPLOY_TARGET_PAT}|{_EXTRA_EXTERNAL_POLL_PAT})",
    re.IGNORECASE,
)
_HARNESS_DISALLOWED_LOOP_RE = re.compile(
    r"\b(?:kubectl\s+rollout|argocd|monitor-rollout\.py|lgtm-mono\s+status|dd-cli|journalctl)\b",
    re.IGNORECASE,
)
_DETACHED_SYSTEMD_RE = re.compile(r"\bsystemd-run\b[^\n]*--no-block")
_TMP_SH_PATH_RE = re.compile(r"^/tmp/[A-Za-z0-9._/-]+\.sh$")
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


def _mask_quotes_and_comments_with_map(code: str) -> tuple[str, list[str], list[int]]:
    """Replace single/double-quoted interiors with `__Q__`, strip `#` comments, and return pos_map.

    Returns (masked_code, unpacked_bash_c_payloads, pos_map). pos_map maps each character
    index in masked_code to its raw character index in code. Preserves shell operators
    and newlines so loop/verb scanning never fires on quoted prose in commit
    messages, notes, PR bodies, or rg patterns.
    """
    out: list[str] = []
    pos_map: list[int] = []
    unpacked: list[str] = []
    cur_seg_chars: list[str] = []
    seg_quotes: list[str] = []
    cur_quote: list[str] = []
    in_sq = False
    in_dq = False
    escaped = False
    q_start = 0
    i = 0
    n = len(code)

    def flush_seg() -> None:
        nonlocal cur_seg_chars, seg_quotes
        seg = "".join(cur_seg_chars).strip()
        if (
            seg
            and seg_quotes
            and not _DETACHED_SYSTEMD_RE.search(seg)
            and re.search(r"(?:^|\s)(?:bash|sh|dash|zsh)\s+(?:-[a-zA-Z]*c[a-zA-Z]*)\b", seg)
            and not re.search(r"\b(?:kubectl\b[^\n]*\brun\b|docker\s+run)\b", seg)
        ):
            for q in seg_quotes:
                unpacked.append(q)
        cur_seg_chars = []
        seg_quotes = []

    while i < n:
        ch = code[i]
        if escaped:
            if in_dq:
                cur_quote.append(ch)
            else:
                out.append(ch)
                pos_map.append(i)
                cur_seg_chars.append(ch)
            escaped = False
            i += 1
            continue

        if in_sq:
            if ch == "'":
                in_sq = False
                seg_quotes.append("".join(cur_quote))
                cur_quote = []
                out.append("__Q__")
                pos_map.extend([q_start, q_start, q_start, q_start, i])
                cur_seg_chars.append("__Q__")
            else:
                cur_quote.append(ch)
            i += 1
            continue

        if in_dq:
            if ch == "\\":
                escaped = True
            elif ch == '"':
                in_dq = False
                seg_quotes.append("".join(cur_quote))
                cur_quote = []
                out.append("__Q__")
                pos_map.extend([q_start, q_start, q_start, q_start, i])
                cur_seg_chars.append("__Q__")
            else:
                cur_quote.append(ch)
            i += 1
            continue

        if ch == "\\":
            escaped = True
            i += 1
            continue
        if ch == "'":
            in_sq = True
            q_start = i
            cur_quote = []
            i += 1
            continue
        if ch == '"':
            in_dq = True
            q_start = i
            cur_quote = []
            i += 1
            continue
        if ch == "#" and (not out or out[-1] in (" ", "\t", "\n", ";", "&", "|", "(", "{")):
            while i < n and code[i] != "\n":
                i += 1
            continue

        out.append(ch)
        pos_map.append(i)
        if ch in (";", "\n", "|", "&", "(", ")", "{", "}"):
            flush_seg()
        else:
            cur_seg_chars.append(ch)
        i += 1

    flush_seg()
    return "".join(out), unpacked, pos_map


def _mask_quotes_and_comments(code: str) -> tuple[str, list[str]]:
    masked, unpacked, _ = _mask_quotes_and_comments_with_map(code)
    return masked, unpacked


def _strip_comments_and_extract_segments(code: str) -> list[str]:
    """Split shell code into simple-command segments with quotes masked.

    Unpacks `bash -c '...'` / `sh -c '...'` payloads recursively (unless under
    `systemd-run --no-block` or container entrypoints).
    """
    masked, unpacked = _mask_quotes_and_comments(code)
    segments = [s.strip() for s in re.split(r"[;\n|&(){}]+", masked) if s.strip()]
    for payload in unpacked:
        segments.extend(_strip_comments_and_extract_segments(payload))
    return segments


def _command_raw_token_and_args(seg: str) -> tuple[str, list[str]]:
    """Strip shell keywords, env assignments, env, timeout, and stdbuf wrappers; return (raw_cmd, args)."""
    tokens = seg.split()
    idx = 0
    while idx < len(tokens):
        tok = tokens[idx]
        if tok in _SHELL_PREFIXES or _ENV_ASSIGN_RE.match(tok):
            idx += 1
            continue
        if tok == "timeout":
            idx += 1
            while idx < len(tokens) and tokens[idx].startswith("-"):
                idx += 2 if tokens[idx] in ("-k", "-s", "--kill-after", "--signal") else 1
            if idx < len(tokens):
                idx += 1
            continue
        if tok == "env":
            idx += 1
            while idx < len(tokens) and (tokens[idx].startswith("-") or _ENV_ASSIGN_RE.match(tokens[idx])):
                idx += 1
            continue
        if tok == "stdbuf":
            idx += 1
            while idx < len(tokens):
                flag = tokens[idx]
                if flag in ("-i", "-o", "-e", "--input", "--output", "--error"):
                    idx += 2
                elif flag.startswith(("-i", "-o", "-e")) or any(
                    flag.startswith(f"{p}=") for p in ("--input", "--output", "--error")
                ):
                    idx += 1
                elif flag.startswith("-"):
                    idx += 1
                else:
                    break
            continue
        break
    if idx >= len(tokens):
        return "", []
    return tokens[idx], tokens[idx + 1 :]


def _command_verb_and_args(seg: str) -> tuple[str, list[str]]:
    """Strip shell keywords, env assignments, env, timeout, and stdbuf wrappers; return (verb, args)."""
    raw_cmd, args = _command_raw_token_and_args(seg)
    return os.path.basename(raw_cmd) if raw_cmd else "", args


def _split_raw_segments_with_prev(code: str) -> list[tuple[str, str | None]]:
    """Split shell code into simple-command segments respecting quotes/comments, preserving connector operators."""
    segments: list[tuple[str, str | None]] = []
    cur: list[str] = []
    depth = 0
    in_sq = False
    in_dq = False
    escaped = False
    prev_op: str | None = None
    i = 0
    n = len(code)

    def flush(next_op: str | None) -> None:
        nonlocal cur, prev_op
        s = "".join(cur).strip()
        if s:
            segments.append((s, prev_op))
            prev_op = next_op
        elif next_op is not None:
            prev_op = next_op
        cur = []

    while i < n:
        ch = code[i]
        if escaped:
            cur.append(ch)
            escaped = False
            i += 1
            continue

        if in_sq:
            cur.append(ch)
            if ch == "'":
                in_sq = False
            i += 1
            continue

        if in_dq:
            cur.append(ch)
            if ch == "\\":
                escaped = True
            elif ch == '"':
                in_dq = False
            i += 1
            continue

        if ch == "\\":
            cur.append(ch)
            escaped = True
            i += 1
            continue

        if ch == "'":
            in_sq = True
            cur.append(ch)
            i += 1
            continue

        if ch == '"':
            in_dq = True
            cur.append(ch)
            i += 1
            continue

        # Comments outside quotes
        if ch == "#" and (not cur or cur[-1] in (" ", "\t", "\n", ";", "&", "|", "(", "{")):
            while i < n and code[i] != "\n":
                i += 1
            continue

        if ch == "(":
            depth += 1
            cur.append(ch)
            i += 1
            continue

        if ch == ")":
            if depth > 0:
                depth -= 1
            cur.append(ch)
            i += 1
            continue

        if depth == 0:
            if ch == "&" and i + 1 < n and code[i + 1] == "&":
                flush("&&")
                i += 2
                continue
            if ch == "|" and i + 1 < n and code[i + 1] == "|":
                flush("||")
                i += 2
                continue
            if ch in (";", "\n", "|", "&"):
                flush(ch)
                i += 1
                continue

        cur.append(ch)
        i += 1

    flush(None)
    return segments


def _first_positional_arg(tokens: list[str], val_flags: set[str]) -> str:
    """Return the first non-flag positional token, skipping known value-taking flags."""
    k = 0
    while k < len(tokens):
        tok = tokens[k]
        if tok == "--":
            k += 1
            return tokens[k].strip("'\"") if k < len(tokens) else ""
        if tok.startswith("-"):
            if "=" in tok:
                k += 1
            elif tok in val_flags:
                k += 2
            else:
                k += 1
            continue
        return tok.strip("'\"")
    return ""


def _strip_shell_comments(code: str) -> str:
    """Strip `#` comments outside quotes while preserving quoted strings."""
    out: list[str] = []
    in_sq = False
    in_dq = False
    escaped = False
    i = 0
    n = len(code)
    while i < n:
        ch = code[i]
        if escaped:
            out.append(ch)
            escaped = False
            i += 1
            continue
        if in_sq:
            if ch == "'":
                in_sq = False
            out.append(ch)
            i += 1
            continue
        if in_dq:
            if ch == "\\":
                escaped = True
            elif ch == '"':
                in_dq = False
            out.append(ch)
            i += 1
            continue
        if ch == "\\":
            escaped = True
            out.append(ch)
            i += 1
            continue
        if ch == "'":
            in_sq = True
            out.append(ch)
            i += 1
            continue
        if ch == '"':
            in_dq = True
            out.append(ch)
            i += 1
            continue
        if ch == "#" and (not out or out[-1] in (" ", "\t", "\n", ";", "&", "|", "(", "{")):
            while i < n and code[i] != "\n":
                i += 1
            continue
        out.append(ch)
        i += 1
    return "".join(out)


def _target_aliases(target: str) -> list[str]:
    """Expand a variable target (`$A` or `${A}`) to both shell forms."""
    m = re.fullmatch(r"\$\{?([A-Za-z_][A-Za-z0-9_]*)\}?", target)
    if m:
        name = m.group(1)
        return [f"${name}", f"${{{name}}}"]
    return [target] if target else []


def _extract_ephemeral_creation(seg: str) -> tuple[str, list[str]] | None:
    """Check if simple-command segment creates an ephemeral live-test resource.

    Returns (family, target_tokens) or None.
    family is one of "kubectl-ate", "kubectl", "docker".
    target_tokens is a non-empty list of resource names / shell variable references
    that the subsequent loop must reference.
    """
    seg_clean = seg.strip()
    while (
        (seg_clean.startswith("(") and seg_clean.endswith(")"))
        or (seg_clean.startswith("{") and seg_clean.endswith("}"))
    ):
        seg_clean = seg_clean[1:-1].strip()
    captured_var: str | None = None
    # Unwrap `VAR=$(...)` / `VAR="$(...)"` / `export VAR=$(...)` / `local VAR=$(...)`
    m_assign = re.match(
        r"^(?:(?:export|local|readonly)\s+)?([A-Za-z_][A-Za-z0-9_]*)=\"?\$\((.+)\)\"?$",
        seg_clean,
        re.DOTALL,
    )
    if m_assign:
        captured_var = m_assign.group(1)
        seg_clean = m_assign.group(2).strip()

    verb, args = _command_verb_and_args(seg_clean)
    if not verb or not args:
        return None

    family: str | None = None
    explicit_target = ""

    if verb == "kubectl-ate":
        j = 0
        val_flags = {"-a", "-n", "--namespace", "--context", "--kubeconfig"}
        while j < len(args) and args[j].startswith("-"):
            if "=" in args[j]:
                j += 1
            elif args[j] in val_flags:
                j += 2
            else:
                j += 1
        sub = args[j:]
        if len(sub) >= 2 and sub[0] == "create" and sub[1] == "actor":
            family = "kubectl-ate"
            explicit_target = _first_positional_arg(
                sub[2:],
                val_flags | {"--template", "-t", "-f", "--filename"},
            )

    elif verb == "kubectl":
        j = 0
        val_flags = {"-n", "--namespace", "--context", "--kubeconfig", "--as"}
        while j < len(args) and args[j].startswith("-"):
            if "=" in args[j]:
                j += 1
            elif args[j] in val_flags:
                j += 2
            else:
                j += 1
        sub = args[j:]
        kubectl_sub_val_flags = val_flags | {
            "--image", "--restart", "-o", "--output", "--from",
            "-l", "--labels", "--env", "--port", "--overrides", "-f", "--filename",
        }
        if len(sub) >= 1 and sub[0] == "run":
            family = "kubectl"
            explicit_target = _first_positional_arg(sub[1:], kubectl_sub_val_flags)
        elif len(sub) >= 2 and sub[0] == "create" and sub[1] in ("job", "pod"):
            family = "kubectl"
            explicit_target = _first_positional_arg(sub[2:], kubectl_sub_val_flags)

    elif verb == "docker":
        j = 0
        val_flags = {"-H", "--context", "-c", "--config"}
        while j < len(args) and args[j].startswith("-"):
            if "=" in args[j]:
                j += 1
            elif args[j] in val_flags:
                j += 2
            else:
                j += 1
        sub = args[j:]
        if len(sub) >= 1 and sub[0] == "run":
            family = "docker"
            k = 1
            while k < len(sub):
                arg = sub[k]
                if arg == "--name" and k + 1 < len(sub):
                    explicit_target = sub[k + 1].strip("'\"")
                    break
                if arg.startswith("--name="):
                    explicit_target = arg.split("=", 1)[1].strip("'\"")
                    break
                k += 1

    if family is None:
        return None

    targets: list[str] = []
    if explicit_target:
        targets.extend(_target_aliases(explicit_target))
    if captured_var:
        for alias in _target_aliases(f"${captured_var}"):
            if alias not in targets:
                targets.append(alias)
    if not targets:
        return None
    return family, targets


def _matches_ephemeral_harness(prefix_raw: str, loop_raw: str, loop_masked: str) -> bool:
    """Verify ephemeral target creation in prefix_raw linked to loop_raw / loop_masked."""
    if not prefix_raw:
        return False

    segments = _split_raw_segments_with_prev(prefix_raw)
    creations: list[tuple[str, list[str]]] = []
    for seg, _prev_op in segments:
        creation = _extract_ephemeral_creation(seg)
        if creation is not None:
            creations.append(creation)

    if not creations:
        return False

    loop_no_comments = _strip_shell_comments(loop_raw)
    for family, targets in creations:
        if family not in loop_masked:
            continue
        for target in targets:
            if target.startswith("${") and target.endswith("}"):
                if target in loop_no_comments:
                    return True
            else:
                pat = r"(?<![A-Za-z0-9_])" + re.escape(target) + r"(?![A-Za-z0-9_])"
                if re.search(pat, loop_no_comments):
                    return True

    return False


def split_heredocs(cmd: str) -> tuple[str, list[tuple[str, str, bool]]]:
    """Split shell command into (outer_without_heredoc_bodies, [(header_line, body, executed)]).

    A heredoc is considered executed only when:
      - the header line's actual command verb is bash/sh/dash/zsh (not a word
        inside a quoted --title/--body flag), OR
      - its file target is subsequently executed in the outer command (excluding
        `bash -n`, `chmod`, `cat`, `ls`, `rm`, etc.).
    """
    lines = cmd.splitlines()
    outer_lines: list[str] = []
    heredocs: list[tuple[str, list[str], str | None]] = []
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

        # Only match heredoc operator outside quotes/comments on this line
        masked_line, _ = _mask_quotes_and_comments(line)
        m = _HEREDOC_OP_RE.search(masked_line)
        if m:
            # Find the actual operator in the raw line so quotes around delimiter are preserved
            rm = _HEREDOC_OP_RE.search(line)
            if rm:
                active_strip_tabs = rm.group(1) == "-"
                active_delim = rm.group(3)
                active_header = line
                active_body = []
                tm = re.search(r"(?:>{1,2}\s*|tee\s+(?:-a\s+)?)([^\s;&|<>\"']+)", line[: rm.start()])
                active_target = tm.group(1) if tm else None
                outer_lines.append(line)
                continue
        outer_lines.append(line)

    if active_delim is not None:
        heredocs.append((active_header, active_body, active_target))

    outer_text = "\n".join(outer_lines)
    result: list[tuple[str, str, bool]] = []
    for header, body_lines, target in heredocs:
        body = "\n".join(body_lines)
        executed = False
        # Check command verb on the header segment that contains `<<`
        for hseg in _strip_comments_and_extract_segments(header):
            if "<<" not in hseg:
                continue
            verb, args = _command_verb_and_args(hseg)
            if verb in ("bash", "sh", "dash", "zsh"):
                flags = [a for a in args if a.startswith("-") and not a.startswith("--")]
                if not any("n" in f.lstrip("-") for f in flags):
                    executed = True
                    break

        if not executed and target:
            after_write = outer_text.replace(header, "", 1)
            for seg in _strip_comments_and_extract_segments(after_write):
                if _DETACHED_SYSTEMD_RE.search(seg):
                    continue
                verb, args = _command_verb_and_args(seg)
                if not verb:
                    continue
                if verb in ("bash", "sh", "dash", "zsh"):
                    flags = []
                    j = 0
                    while j < len(args) and args[j].startswith("-"):
                        flags.append(args[j])
                        j += 1
                    if any("n" in f.lstrip("-") for f in flags if not f.startswith("--")):
                        continue
                    if j < len(args) and (args[j] == target or args[j].endswith("/" + target)):
                        executed = True
                        break
                elif verb in ("source", "."):
                    if args and args[0] == target:
                        executed = True
                        break
                else:
                    # Direct path execution: `/tmp/wait.sh` or `./wait.sh`
                    raw_toks = seg.split()
                    for tok in raw_toks:
                        if tok in _SHELL_PREFIXES or _ENV_ASSIGN_RE.match(tok):
                            continue
                        if tok == "timeout":
                            # handled via verb already; recheck first non-flag after timeout dur
                            break
                        if tok == target or tok == f"./{target}":
                            executed = True
                        break
                    if not executed and seg.lstrip().startswith("timeout "):
                        # Check the command token after timeout duration
                        parts = seg.split()
                        k = 1
                        while k < len(parts) and parts[k].startswith("-"):
                            k += 2 if parts[k] in ("-k", "-s", "--kill-after", "--signal") else 1
                        k += 1  # duration
                        if k < len(parts) and (parts[k] == target or parts[k] == f"./{target}"):
                            executed = True
                    if executed:
                        break
        result.append((header, body, executed))

    return outer_text, result


def _extract_command_sleeps(code: str) -> tuple[list[float], bool, bool]:
    """Return (sleep_durations_sec, saw_container_entrypoint_sleep, saw_detached_systemd_sleep)."""
    segments = _strip_comments_and_extract_segments(code)
    sleeps: list[float] = []
    container_sleep = False
    detached_sleep = False

    for seg in segments:
        if _DETACHED_SYSTEMD_RE.search(seg):
            if "sleep" in seg or re.search(r"\bsleep\b", code):
                detached_sleep = True
            continue
        if re.search(r"\b(?:kubectl\b[^\n]*\brun\b|docker\s+run)\b", seg) and re.search(r"\bsleep\b", seg):
            container_sleep = True
            continue

        verb, args = _command_verb_and_args(seg)
        if verb == "sleep" and args:
            total = 0.0
            got_any = False
            for arg in args:
                if arg.startswith((">", "<", "2>")):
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


def _has_deprecated_monitor_pr(code: str) -> bool:
    for seg in _strip_comments_and_extract_segments(code):
        if _DETACHED_SYSTEMD_RE.search(seg):
            continue
        verb, args = _command_verb_and_args(seg)
        if verb == "monitor-pr.py":
            return True
        if verb in ("python", "python3", "uv", "bash", "sh") and any(
            os.path.basename(a) == "monitor-pr.py" for a in args
        ):
            return True
    return False


def _has_monitor_rollout(code: str) -> bool:
    for seg in _strip_comments_and_extract_segments(code):
        if _DETACHED_SYSTEMD_RE.search(seg):
            continue
        verb, args = _command_verb_and_args(seg)
        if verb == "monitor-rollout.py":
            return True
        if verb in ("python", "python3", "uv", "bash", "sh") and any(
            os.path.basename(a) == "monitor-rollout.py" for a in args
        ):
            return True
    return False


def _has_blocking_gh_watch(code: str) -> bool:
    """Detect `gh pr checks ... --watch` (-w) and `gh run watch ...` at command position."""
    for seg in _strip_comments_and_extract_segments(code):
        if _DETACHED_SYSTEMD_RE.search(seg):
            continue
        verb, args = _command_verb_and_args(seg)
        if verb != "gh" or len(args) < 2:
            continue
        if args[0] == "run" and args[1] == "watch":
            return True
        if args[0] == "pr" and args[1] == "checks":
            if any(a == "--watch" or a == "-w" or a.startswith("--watch=") for a in args[2:]):
                return True
    return False


def _estimate_loop_iters(masked_block: str) -> int | None:
    for rx in (_SEQ_BOUND_RE, _BRACE_BOUND_RE, _ARITH_BOUND_RE):
        m = rx.search(masked_block)
        if m:
            try:
                return int(m.group(1))
            except ValueError:
                pass
    wm = _FOR_WORDLIST_RE.search(masked_block)
    if wm:
        body = wm.group(1).strip()
        if body and not any(ch in body for ch in ("$", "`", "*", "?", "{", "__Q__")):
            words = body.split()
            if words:
                return len(words)
    return None


def _extract_loop_bodies_with_prefix(code: str, outer_prefix: str = "") -> list[tuple[str, int | None, str, str]]:
    """Linear-time O(n) loop extractor returning (loop_masked, iters, prefix_raw, loop_raw).

    Finds matched `for|while|until ... do ... done` blocks without quadratic
    regex backtracking and without matching prose inside quotes or comments.
    """
    masked, unpacked, pos_map = _mask_quotes_and_comments_with_map(code)
    loops: list[tuple[str, int | None, str, str]] = []

    # Tokenize loop keywords with character spans in a single linear pass
    kw_re = re.compile(r"(?:^|(?<=[;&|(\n\s]))(for|while|until|do|done)(?=$|[;&|)\n\s])")
    stack: list[tuple[int, bool]] = []  # (start_idx, saw_do)
    for m in kw_re.finditer(masked):
        kw = m.group(1)
        if kw in ("for", "while", "until"):
            stack.append((m.start(), False))
        elif kw == "do":
            if stack and not stack[-1][1]:
                stack[-1] = (stack[-1][0], True)
        elif kw == "done":
            if stack:
                start_idx, saw_do = stack.pop()
                if saw_do:
                    block = masked[start_idx : m.end()]
                    raw_start = pos_map[start_idx]
                    raw_end = pos_map[m.end() - 1] + 1
                    loop_raw = code[raw_start:raw_end]
                    loop_prefix = code[:raw_start]
                    full_prefix = f"{outer_prefix}\n{loop_prefix}" if outer_prefix else loop_prefix
                    loops.append((block, _estimate_loop_iters(block), full_prefix, loop_raw))

    outer_for_payload = outer_prefix
    m_bash = re.search(r"(?:^|[;&|\n\s])(?:bash|sh|dash|zsh)\s+-[a-zA-Z]*c[a-zA-Z]*\b", masked)
    if m_bash:
        raw_bash_start = pos_map[m_bash.start()]
        pre_bash = code[:raw_bash_start]
        outer_for_payload = f"{outer_prefix}\n{pre_bash}" if outer_prefix else pre_bash
    elif code:
        outer_for_payload = f"{outer_prefix}\n{code}" if outer_prefix else code

    for payload in unpacked:
        loops.extend(_extract_loop_bodies_with_prefix(payload, outer_for_payload))
    return loops


def _extract_loop_bodies(code: str) -> list[tuple[str, int | None]]:
    return [(block, iters) for block, iters, _, _ in _extract_loop_bodies_with_prefix(code)]


def _infer_wait_kind_single(text: str) -> str:
    if not text:
        return "generic_sleep"
    if _PR_TARGET_RE.search(text):
        return "pr_poll"
    if _SLACK_JIRA_TARGET_RE.search(text):
        return "slack_jira_poll"
    if _DEPLOY_TARGET_RE.search(text):
        return "deploy_poll"
    return "generic_sleep"


def infer_wait_kind(text: str, recent_context: str = "") -> str:
    """Infer what the worker is waiting on from command text (and optional recent context)."""
    kind = _infer_wait_kind_single(text)
    if kind != "generic_sleep":
        return kind
    if recent_context:
        return _infer_wait_kind_single(recent_context)
    return "generic_sleep"


def build_redirect_message(wait_kind: str, rule: str, sleep_sec: float, loop_budget_sec: float) -> str:
    detail = (
        f"loop budget ~{int(loop_budget_sec)}s"
        if rule == "poll_loop" and loop_budget_sec > 0
        else (f"sleep {int(sleep_sec)}s" if sleep_sec > 0 else rule)
    )
    if wait_kind == "pr_poll":
        action = (
            "do not block your turn with gh pr checks --watch / gh run watch."
            if rule == "blocking_watch"
            else "do not sleep/poll or watch on a PR or CI."
        )
        return (
            f"poll-guard ({rule}, {detail}): {action} "
            "For your OWN PR, register ownership once with `agent-wait add --pr <owner/repo#N> --watch` "
            "(if not already registered), arm auto-merge if permitted, and end your turn — lgtm-shepherd "
            "wakes you on CI failure, review feedback, or conflicts (`load_skill('shepherding-pull-requests')`). "
            "For SOMEONE ELSE's PR, run `agent-wait add --pr <owner/repo#N> --until merged` "
            "(or `approved`/`feedback`) and end your turn (`load_skill('scheduling-wakes')`). "
            "For a GitHub Actions workflow run (standalone run, or a still-running/cancelling run on your own PR "
            "where `gh run rerun` returned 403 and no pending always-run aggregate check will wake you), run "
            "`agent-wait add --run <owner>/<repo>#<run_id> --deadline +3h --deadline-wakes --note '<conditional next step>'` "
            "and end your turn; if a stale checkout prints `unrecognized arguments: --run`, register one timed fallback "
            "(`agent-wait add --at <RFC3339> --note '<same note>'`, or `swarm_schedule` if `agent-wait` predates the relay) "
            "and report that the checkout needs `git pull --ff-only`."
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
        "(3) timed check back -> `swarm_schedule(after: '10m', ref: '<bead/PR>', message: '<self-contained>')`. "
        "Bounded local readiness loops (<=5s/iter, <=3m checking ss/localhost/systemctl) remain allowed."
    )


def _analyze_code_block(code: str, source: str, recent_context: str = "", outer_prefix: str = "") -> Classification:
    # 1. Deprecated monitor scripts (command-position only)
    if _has_deprecated_monitor_pr(code):
        return Classification(
            matched=True,
            rule="deprecated_monitor",
            wait_kind="pr_poll",
            source=source,
            redirect_message=build_redirect_message("pr_poll", "deprecated_monitor", 0.0, 0.0),
        )

    # 2. Blocking gh watch (`gh pr checks --watch` / `gh run watch`)
    if _has_blocking_gh_watch(code):
        return Classification(
            matched=True,
            rule="blocking_watch",
            wait_kind="pr_poll",
            source=source,
            redirect_message=build_redirect_message("pr_poll", "blocking_watch", 0.0, 0.0),
        )

    sleeps, container_sleep, detached_sleep = _extract_command_sleeps(code)

    # 3. Loops (extracted on quote-masked text in linear time)
    loops = _extract_loop_bodies_with_prefix(code, outer_prefix=outer_prefix)
    saw_live_test_harness = False
    for loop_text, iters, prefix_raw, loop_raw in loops:
        loop_sleeps, _, _ = _extract_command_sleeps(loop_text)
        if not loop_sleeps:
            continue
        max_s = max(loop_sleeps)
        budget = (iters * max_s) if iters is not None else 0.0
        has_external = bool(_EXTERNAL_POLL_TARGET_RE.search(loop_text))

        if (
            max_s <= LOOP_LOCAL_MAX_SLEEP_SEC
            and iters is not None
            and budget <= LOOP_LOCAL_MAX_BUDGET_SEC
            and not has_external
        ):
            continue

        if (
            max_s <= LOOP_LOCAL_MAX_SLEEP_SEC
            and iters is not None
            and budget <= LOOP_HARNESS_MAX_BUDGET_SEC
            and not _PR_TARGET_RE.search(loop_text)
            and not _SLACK_JIRA_TARGET_RE.search(loop_text)
            and not _HARNESS_DISALLOWED_LOOP_RE.search(loop_text)
            and _matches_ephemeral_harness(prefix_raw, loop_raw, loop_text)
        ):
            saw_live_test_harness = True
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

    if _has_monitor_rollout(code) and loops:
        return Classification(
            matched=True,
            rule="deprecated_monitor",
            wait_kind="deploy_poll",
            source=source,
            redirect_message=build_redirect_message("deploy_poll", "deprecated_monitor", 0.0, 0.0),
        )

    # 4. Single long sleep >= 60s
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
        if loops:
            return Classification(
                matched=False,
                sleep_sec=max_s,
                source=source,
                exempt_reason="live_test_harness" if saw_live_test_harness else "local_readiness_loop",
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
    invoked_paths: list[str] = []
    seen_invoked: set[str] = set()
    template_sources: dict[str, list[str]] = {}

    def add_invoked(path_str: str) -> None:
        if path_str not in seen_invoked:
            seen_invoked.add(path_str)
            invoked_paths.append(path_str)

    for seg in _strip_comments_and_extract_segments(outer_code):
        if _DETACHED_SYSTEMD_RE.search(seg):
            continue

        # Template-copy redirects: e.g. sed ... > /tmp/dst.sh or cat ... >> /tmp/dst.sh
        for m in re.finditer(r"(?:^|\s|[0-9])(?:>>|>)\s*(/tmp/[A-Za-z0-9._/-]+\.sh)\b", seg):
            dst = m.group(1)
            all_tmp_sh = re.findall(r"(/tmp/[A-Za-z0-9._/-]+\.sh)\b", seg)
            srcs = [p for p in all_tmp_sh if p != dst]
            if srcs:
                template_sources.setdefault(dst, []).extend(srcs)

        raw_cmd, args = _command_raw_token_and_args(seg)
        if not raw_cmd:
            continue

        verb = os.path.basename(raw_cmd)

        # Template-copy via cp: e.g. cp /tmp/src.sh /tmp/dst.sh
        if verb == "cp":
            cp_args: list[str] = []
            for a in args:
                if a.startswith(">") or a.startswith("<"):
                    break
                cp_args.append(a)
            non_flags = [a for a in cp_args if not a.startswith("-")]
            if len(non_flags) >= 2:
                dst = non_flags[-1]
                if _TMP_SH_PATH_RE.match(dst):
                    srcs = [a for a in non_flags[:-1] if _TMP_SH_PATH_RE.match(a)]
                    if srcs:
                        template_sources.setdefault(dst, []).extend(srcs)

        # a) Direct invocation: resolved raw command token matches ^/tmp/...sh$
        if _TMP_SH_PATH_RE.match(raw_cmd):
            add_invoked(raw_cmd)
        # b) Shell/source invocation
        elif verb in ("bash", "sh", "dash", "zsh"):
            j = 0
            flags: list[str] = []
            syntax_check = False
            while j < len(args):
                arg = args[j]
                if arg == "--":
                    j += 1
                    break
                if not (arg.startswith("-") or arg.startswith("+")) or arg in ("-", "+"):
                    break
                flags.append(arg)
                flag_body = arg.lstrip("-+")
                if arg.startswith("-") and not arg.startswith("--") and "n" in arg[1:]:
                    syntax_check = True
                takes_opt_arg = (
                    arg in ("-o", "+o", "-O", "+O")
                    or (not arg.startswith("--") and flag_body and flag_body[-1] in ("o", "O"))
                )
                j += 1
                if takes_opt_arg and j < len(args):
                    opt_val = args[j]
                    if arg.startswith("-") and opt_val == "noexec":
                        syntax_check = True
                    j += 1

            if syntax_check:
                pass
            elif j < len(args):
                candidate = args[j]
                if candidate == "<" and j + 1 < len(args):
                    candidate = args[j + 1]
                elif candidate.startswith("<"):
                    candidate = candidate[1:]
                if _TMP_SH_PATH_RE.match(candidate):
                    add_invoked(candidate)
        elif verb in ("source", "."):
            j = 0
            if j < len(args) and args[j] == "--":
                j += 1
            if j < len(args):
                candidate = args[j]
                if candidate == "<" and j + 1 < len(args):
                    candidate = args[j + 1]
                elif candidate.startswith("<"):
                    candidate = candidate[1:]
                if _TMP_SH_PATH_RE.match(candidate):
                    add_invoked(candidate)

    if not invoked_paths:
        return []

    candidate_paths: list[str] = []
    seen_candidates: set[str] = set()

    def add_candidate(path_str: str) -> None:
        if path_str not in seen_candidates:
            seen_candidates.add(path_str)
            candidate_paths.append(path_str)

    for p in invoked_paths:
        add_candidate(p)
        for src in template_sources.get(p, []):
            add_candidate(src)

    out: list[tuple[str, str]] = []
    seen_resolved: set[Path] = set()
    for raw_path in candidate_paths:
        try:
            p = Path(raw_path).resolve()
            if not str(p).startswith("/tmp/") or not p.is_file():
                continue
            if p in seen_resolved:
                continue
            seen_resolved.add(p)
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

    res = _analyze_code_block(outer, "direct", recent_context)
    if res.matched:
        return res

    fallback_ctx = outer if _infer_wait_kind_single(outer) != "generic_sleep" else recent_context

    non_exec_heredoc_had_sleep = False
    for _hdr, body, executed in heredocs:
        if executed:
            hres = _analyze_code_block(body, "exec_heredoc", fallback_ctx, outer_prefix=outer)
            if hres.matched:
                return hres
            if hres.has_any_sleep and not res.has_any_sleep:
                res = hres
            elif hres.exempt_reason == "live_test_harness":
                res = hres
        else:
            if re.search(r"\bsleep\s+[0-9]", body):
                non_exec_heredoc_had_sleep = True

    if allow_tmp_script_read:
        for path_str, body in _read_invoked_tmp_scripts(outer):
            idx = outer.find(path_str)
            pre = outer[:idx] if idx != -1 else outer
            sres = _analyze_code_block(body, "tmp_script", fallback_ctx, outer_prefix=pre)
            if sres.matched:
                return sres
            if sres.has_any_sleep and not res.has_any_sleep:
                res = sres
            elif sres.exempt_reason == "live_test_harness":
                res = sres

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


def _sessions_db_path() -> Path:
    return Path(os.environ.get("POLL_GUARD_SESSIONS_DB", os.path.expanduser("~/.local/share/goose/sessions/sessions.db")))


def _honk_sessions_dir() -> Path:
    return Path(os.environ.get("POLL_GUARD_HONK_SESSIONS_DIR", os.path.expanduser("~/.local/state/honk/sessions")))


def resolve_mode(state_dir: Path) -> str:
    """Resolve effective mode: 'off' | 'log-only' | 'enforce'.

    Env (`POLL_GUARD_MODE`, default `log-only`) sets the ceiling; the writable
    state file `~/.local/state/poll-guard/mode` can only LOWER the mode
    (e.g., `enforce` -> `log-only` or `off`), never escalate `log-only` to
    `enforce`. `disabled` always forces `off`.
    """
    if (state_dir / "disabled").exists():
        return "off"
    env_mode = os.environ.get("POLL_GUARD_MODE", "log-only").strip().lower()
    if env_mode not in _MODE_RANK:
        env_mode = "log-only"
    effective = env_mode

    mode_file = state_dir / "mode"
    if mode_file.is_file():
        try:
            val = mode_file.read_text(encoding="utf-8").strip().lower()
            if val in _MODE_RANK and _MODE_RANK[val] < _MODE_RANK[effective]:
                effective = val
        except OSError:
            pass
    return effective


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


def _session_id_in_file(path: Path, session_id: str) -> bool:
    if not session_id or not path.is_file():
        return False
    try:
        ids = {
            ln.strip()
            for ln in path.read_text(encoding="utf-8").splitlines()
            if ln.strip() and not ln.strip().startswith("#")
        }
        return session_id in ids
    except Exception:
        return False


def lookup_session_metadata(session_id: str, sessions_db: Path) -> tuple[str | None, str | None]:
    """Return (session_name, launched_by). Fail-open on DB errors."""
    if not session_id or not sessions_db or not sessions_db.is_file():
        return None, None
    try:
        conn = sqlite3.connect(f"file:{sessions_db}?mode=ro", uri=True, timeout=0.05)
        try:
            session_name = None
            row = conn.execute(
                "SELECT name FROM sessions WHERE id = ?",
                (session_id,),
            ).fetchone()
            if row and row[0]:
                session_name = str(row[0])

            launched_by = None
            try:
                tag_row = conn.execute(
                    "SELECT value FROM session_tags WHERE session_id = ? AND key = 'launched_by'",
                    (session_id,),
                ).fetchone()
                if tag_row and tag_row[0]:
                    launched_by = str(tag_row[0])
            except sqlite3.OperationalError:
                pass

            return session_name, launched_by
        finally:
            conn.close()
    except Exception:
        return None, None


def _detect_honk_human_session(session_id: str, honk_sessions_dir: Path) -> bool:
    """Return True if honk session log indicates a human-initiated interactive session."""
    if not session_id or not re.fullmatch(r"[A-Za-z0-9_.-]+", session_id):
        return False
    p = honk_sessions_dir / f"{session_id}.jsonl"
    if not p.is_file():
        return False
    try:
        with open(p, "r", encoding="utf-8") as f:
            line1 = f.readline()
            if not line1:
                return False
            first_obj = json.loads(line1)
            if first_obj.get("epoch") != 1:
                return False

            for _ in range(40):
                line = f.readline()
                if not line:
                    break
                if "user_message_chunk" in line and "client_req_id" in line:
                    data = json.loads(line)
                    client_req_id = (
                        data.get("frame", {})
                        .get("params", {})
                        .get("update", {})
                        .get("_meta", {})
                        .get("honk", {})
                        .get("source", {})
                        .get("client_req_id")
                    )
                    if not isinstance(client_req_id, str) or not client_req_id:
                        return False
                    if client_req_id.startswith("honk-chat-") or bool(re.fullmatch(r"[0-9a-fA-F]{32}", client_req_id)):
                        return True
                    return False
        return False
    except Exception:
        return False


def _record_human_session(state_dir: Path, session_id: str) -> None:
    try:
        if not session_id or not re.fullmatch(r"[A-Za-z0-9_.-]+", session_id):
            return
        path = state_dir / "human-sessions"
        if _session_id_in_file(path, session_id):
            return
        state_dir.mkdir(parents=True, exist_ok=True)
        with open(path, "a", encoding="utf-8") as f:
            f.write(f"{session_id}\n")
    except Exception:
        pass


def check_session_exempt(
    session_id: str,
    working_dir: str,
    state_dir: Path,
    tags_db: Path,
    *,
    sessions_db: Path | None = None,
    honk_sessions_dir: Path | None = None,
) -> tuple[str | None, str | None]:
    """Return (skip_reason_or_none, program_tag_or_none)."""
    wd = working_dir or ""
    if "/.local/state/stall-watch/coord-sessions/" in wd or wd.endswith("/coord-sessions"):
        return "coordinator", "stall-watcher-runs"
    if "lane-maven-renovate-home" in wd or "/.local/state/lane-" in wd:
        return "lane", "maven-deps-runs"

    if session_id:
        if _session_id_in_file(state_dir / "exempt-sessions", session_id):
            return "exempt_file", None
        if _session_id_in_file(state_dir / "human-sessions", session_id):
            return "launched_by_human", None

    tag, ok = lookup_session_tag(session_id, tags_db)
    if not ok:
        return "tags_db_unavailable", None
    if tag is None:
        return "untagged", None
    prog = tag.split("/")[0] if "/" in tag else tag
    if prog in EXEMPT_TAGS or tag in EXEMPT_TAGS:
        return "exempt_tag", prog

    # For tagged non-exempt sessions only: check sessions_db and honk_sessions_dir
    if sessions_db is not None:
        session_name, launched_by = lookup_session_metadata(session_id, sessions_db)
        if launched_by and launched_by.lower() == "human":
            return "launched_by_human", None
        if (wd == "/tmp" or wd.startswith("/tmp/")) and session_name and session_name.lower().startswith("e2e-"):
            return "e2e_test_session", None

    if honk_sessions_dir is not None:
        if _detect_honk_human_session(session_id, honk_sessions_dir):
            _record_human_session(state_dir, session_id)
            return "launched_by_human", None

    return None, prog


def _load_streak_state(
    state_dir: Path, session_id: str, now_s: float | None = None
) -> tuple[list[tuple[float, float]], str, float]:
    safe_id = re.sub(r"[^A-Za-z0-9_.-]", "_", session_id or "unknown")
    p = state_dir / "streaks" / f"{safe_id}.json"
    if not p.is_file():
        return [], "", 0.0
    try:
        data = json.loads(p.read_text(encoding="utf-8"))
        sleeps = [(float(x[0]), float(x[1])) for x in data.get("sleeps", []) if isinstance(x, list) and len(x) == 2]
        last_cmd = str(data.get("last_cmd", ""))[:400]
        last_cmd_ts = float(data.get("last_cmd_ts", 0.0))
        ts = now_s if now_s is not None else time.time()
        if last_cmd_ts <= 0.0 or (ts - last_cmd_ts) > LAST_CMD_TTL_SEC:
            return sleeps, "", 0.0
        return sleeps, last_cmd, last_cmd_ts
    except Exception:
        return [], "", 0.0


def _save_streak_state(
    state_dir: Path,
    session_id: str,
    sleeps: list[tuple[float, float]],
    last_cmd: str,
    now_s: float,
    last_cmd_ts: float = 0.0,
) -> None:
    try:
        safe_id = re.sub(r"[^A-Za-z0-9_.-]", "_", session_id or "unknown")
        sdir = state_dir / "streaks"
        sdir.mkdir(parents=True, exist_ok=True)
        cutoff = now_s - STREAK_WINDOW_SEC
        pruned = [[round(t, 2), round(s, 2)] for (t, s) in sleeps if t >= cutoff][-20:]
        payload = json.dumps({
            "sleeps": pruned,
            "last_cmd": last_cmd[:400],
            "last_cmd_ts": round(last_cmd_ts, 2),
        })
        fd, tmp = tempfile.mkstemp(prefix=f".{safe_id}.", dir=str(sdir))
        try:
            os.write(fd, payload.encode("utf-8"))
        finally:
            os.close(fd)
        os.replace(tmp, str(sdir / f"{safe_id}.json"))
    except Exception:
        pass


def _clear_streak_state(state_dir: Path, session_id: str) -> None:
    try:
        safe_id = re.sub(r"[^A-Za-z0-9_.-]", "_", session_id or "unknown")
        p = state_dir / "streaks" / f"{safe_id}.json"
        p.unlink(missing_ok=True)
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

    event = str(payload.get("event") or "")
    if event in ("Stop", "SessionStart"):
        session_id = str(payload.get("session_id") or "")
        if session_id:
            _clear_streak_state(state_dir, session_id)
        return 0, ""
    if event == "UserPromptSubmit":
        return 0, ""
    if event and event != "PreToolUse":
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

    skip_reason, program = check_session_exempt(
        session_id,
        working_dir,
        state_dir,
        _tags_db_path(),
        sessions_db=_sessions_db_path(),
        honk_sessions_dir=_honk_sessions_dir(),
    )
    if skip_reason is not None:
        return 0, ""

    sleeps_hist, last_cmd, last_cmd_ts = _load_streak_state(state_dir, session_id, now_s=ts)
    cls = classify_command(
        command,
        allow_tmp_script_read=True,
        now_s=ts,
        streak_history=sleeps_hist,
        recent_context=last_cmd,
    )

    if cls.has_any_sleep and cls.sleep_sec >= STREAK_MIN_SLEEP_SEC:
        sleeps_hist.append((ts, cls.sleep_sec))
        _save_streak_state(state_dir, session_id, sleeps_hist, last_cmd, ts, last_cmd_ts=last_cmd_ts)
    elif not cls.has_any_sleep:
        clean_cmd = split_heredocs(command)[0][:400]
        _save_streak_state(state_dir, session_id, sleeps_hist, clean_cmd, ts, last_cmd_ts=ts)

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
        return 0


if __name__ == "__main__":
    sys.exit(main())
