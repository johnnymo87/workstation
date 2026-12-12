#!/usr/bin/env python3
"""oc-revive: revive a Goose session whose worktree directory was deleted."""

from __future__ import annotations

import argparse
import contextlib
import fcntl
import json
import os
import re
import sqlite3
import subprocess
import sys
import time
from typing import Any, Callable, Iterable

DEFAULT_GOOSE_DB_PATH = "~/.local/share/goose/sessions/sessions.db"
LOCK_TIMEOUT_SECONDS = 15


def get_lock_timeout_seconds() -> float:
    val = os.environ.get("OC_REVIVE_LOCK_TIMEOUT_SECONDS") or os.environ.get("OPENCODE_LOCK_TIMEOUT_SECONDS")
    if val:
        try:
            return float(val)
        except ValueError:
            pass
    return float(LOCK_TIMEOUT_SECONDS)


class ReviveError(Exception):
    """Raised when revival planning or application fails."""


def sanitize_slug(slug: str) -> str:
    """Sanitize slug per git-work's sanitize_branch rule: s/[^A-Za-z0-9._/-]/-/g."""
    return re.sub(r"[^A-Za-z0-9._/-]", "-", slug)


def get_worktree_entries(repo: str) -> list[dict[str, Any]]:
    """Parse git worktree list --porcelain into a list of entry dicts."""
    res = subprocess.run(
        ["git", "worktree", "list", "--porcelain"],
        cwd=repo,
        capture_output=True,
        text=True,
        check=True,
    )
    entries: list[dict[str, Any]] = []
    current: dict[str, Any] = {}
    for line in res.stdout.splitlines():
        line = line.strip()
        if not line:
            if current:
                entries.append(current)
                current = {}
            continue
        if line.startswith("worktree "):
            if current:
                entries.append(current)
                current = {}
            current["path"] = line[len("worktree ") :].strip()
            current["branch"] = None
            current["head"] = None
            current["prunable"] = False
            current["locked"] = False
        elif line.startswith("HEAD "):
            current["head"] = line[len("HEAD ") :].strip()
        elif line.startswith("branch refs/heads/"):
            current["branch"] = line[len("branch refs/heads/") :].strip()
        elif line.startswith("prunable"):
            current["prunable"] = True
        elif line.startswith("locked"):
            current["locked"] = True
    if current:
        entries.append(current)
    return entries


def get_checked_out_branches(repo: str) -> set[str]:
    """Return branch names currently checked out in any non-prunable worktree (including root)."""
    branches = set()
    for entry in get_worktree_entries(repo):
        if not entry.get("prunable") and entry.get("branch"):
            branches.add(entry["branch"])
    return branches


def get_branch_to_active_worktree(repo: str) -> dict[str, str]:
    """Return a mapping of branch name -> active (non-prunable) worktree path."""
    mapping: dict[str, str] = {}
    for entry in get_worktree_entries(repo):
        if not entry.get("prunable") and entry.get("branch") and entry.get("path"):
            mapping[entry["branch"]] = entry["path"]
    return mapping


def get_trunk_branch(repo: str) -> str | None:
    """Resolve the trunk branch (origin/HEAD short name, minus 'origin/'). Prints empty on failure."""
    res = subprocess.run(
        ["git", "symbolic-ref", "--short", "refs/remotes/origin/HEAD"],
        cwd=repo,
        capture_output=True,
        text=True,
    )
    if res.returncode == 0 and res.stdout.strip():
        out = res.stdout.strip()
        if out.startswith("origin/"):
            return out[len("origin/") :]
        return out
    # Fallback to local main / master if origin/HEAD is not configured
    for cand in ("main", "master"):
        check = subprocess.run(
            ["git", "rev-parse", "--verify", "--quiet", f"refs/heads/{cand}"],
            cwd=repo,
            capture_output=True,
        )
        if check.returncode == 0:
            return cand
    return None


def get_primary_root_branch(repo: str) -> str | None:
    """Return the branch currently checked out in the primary root repo."""
    res = subprocess.run(
        ["git", "symbolic-ref", "--short", "HEAD"],
        cwd=repo,
        capture_output=True,
        text=True,
    )
    if res.returncode == 0 and res.stdout.strip():
        return res.stdout.strip()
    return None


def get_git_common_dir(repo: str) -> str:
    """Return absolute path to git-common-dir for repo."""
    res = subprocess.run(
        ["git", "-C", repo, "rev-parse", "--git-common-dir"],
        capture_output=True,
        text=True,
        check=True,
    )
    git_common = res.stdout.strip()
    if not os.path.isabs(git_common):
        git_common = os.path.normpath(os.path.join(repo, git_common))
    return git_common


@contextlib.contextmanager
def repo_lock(repo: str) -> Any:
    """Acquire flock on <git-common-dir>/oc-revive.lock with timeout."""
    git_common = get_git_common_dir(repo)
    lock_path = os.path.join(git_common, "oc-revive.lock")

    lock_fd = os.open(lock_path, os.O_CREAT | os.O_RDWR)
    lock_timeout = get_lock_timeout_seconds()
    start_lock = time.time()
    locked = False
    try:
        while not locked:
            try:
                fcntl.flock(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                locked = True
            except (BlockingIOError, OSError):
                if time.time() - start_lock > lock_timeout:
                    raise ReviveError(f"Timed out waiting for lock on {lock_path}")
                time.sleep(0.05)
        yield
    finally:
        if locked:
            fcntl.flock(lock_fd, fcntl.LOCK_UN)
        os.close(lock_fd)


COMMIT_OUTPUT_RE = re.compile(
    r"\[(?:(detached HEAD)|([^\s\]]+)(?:\s+\(root-commit\))?)\s+([0-9a-fA-F]{7,40})\]"
)


def last_commit_evidence(outputs: Iterable[str]) -> tuple[str, str] | None:
    """Extract the LAST (branch, sha) from tool outputs, ignoring detached HEAD."""
    last_evidence = None
    for output in outputs:
        if not isinstance(output, str):
            continue
        for m in COMMIT_OUTPUT_RE.finditer(output):
            if m.group(1):  # detached HEAD
                continue
            branch = m.group(2)
            sha = m.group(3)
            if branch in ("detached", "HEAD"):
                continue
            last_evidence = (branch, sha)
    return last_evidence


def goose_tool_outputs(conn: sqlite3.Connection, native_id: str) -> list[str]:
    """Read tool output strings from a goose session's toolResponse messages."""
    cur = conn.cursor()
    cur.execute(
        "SELECT content_json FROM messages WHERE session_id = ? AND role = 'user' ORDER BY id ASC",
        (native_id,),
    )
    outputs: list[str] = []
    for (content_json_raw,) in cur:
        if not content_json_raw:
            continue
        try:
            items = json.loads(content_json_raw)
        except Exception:
            continue
        if not isinstance(items, list):
            continue
        for item in items:
            if not isinstance(item, dict):
                continue
            if item.get("type") != "toolResponse":
                continue
            tool_result = item.get("toolResult")
            if not isinstance(tool_result, dict):
                continue
            val = tool_result.get("value")
            if not isinstance(val, dict):
                continue
            content = val.get("content")
            if not isinstance(content, list):
                continue
            for elem in content:
                if isinstance(elem, dict) and elem.get("type") == "text":
                    txt = elem.get("text")
                    if isinstance(txt, str):
                        outputs.append(txt)
    return outputs


def is_branch_merged(repo: str, tip_sha: str, trunk: str | None) -> bool:
    """Check if tip_sha is an ancestor of origin/<trunk> or local trunk."""
    if not trunk:
        return False
    origin_trunk = f"origin/{trunk}"
    has_origin = subprocess.run(
        ["git", "rev-parse", "--verify", "--quiet", origin_trunk],
        cwd=repo,
        capture_output=True,
    ).returncode == 0
    ref_to_check = origin_trunk if has_origin else f"refs/heads/{trunk}"

    res = subprocess.run(
        ["git", "merge-base", "--is-ancestor", tip_sha, ref_to_check],
        cwd=repo,
        capture_output=True,
    )
    return res.returncode == 0


def branch_candidates(
    repo: str,
    dead_dir: str,
    evidence: tuple[str, str] | None,
    choose_path: Callable[[str], str],
    action: str,
) -> list[dict[str, Any]]:
    """Find and validate branch candidates for reviving dead_dir."""
    slug = os.path.basename(dead_dir)
    slug_branch = sanitize_slug(slug)

    # 1. Rule 1: slug-based branch
    slug_cand = None
    has_slug_branch = subprocess.run(
        ["git", "rev-parse", "--verify", "--quiet", f"refs/heads/{slug_branch}"],
        cwd=repo,
        capture_output=True,
    ).returncode == 0
    if has_slug_branch:
        slug_cand = slug_branch

    # 2. Rule 2: bash-evidence branch
    bash_cand = None
    if evidence:
        ev_branch, ev_sha = evidence
        has_ev_branch = subprocess.run(
            ["git", "rev-parse", "--verify", "--quiet", f"refs/heads/{ev_branch}"],
            cwd=repo,
            capture_output=True,
        ).returncode == 0
        if has_ev_branch:
            is_ancestor = subprocess.run(
                ["git", "merge-base", "--is-ancestor", ev_sha, f"refs/heads/{ev_branch}"],
                cwd=repo,
                capture_output=True,
            ).returncode == 0
            if is_ancestor:
                bash_cand = ev_branch

    # Union candidates
    raw_candidates: list[tuple[str, str]] = []  # (branch, source)
    if slug_cand and bash_cand:
        if slug_cand == bash_cand:
            raw_candidates.append((slug_cand, "both"))
        else:
            raw_candidates.append((slug_cand, "slug"))
            raw_candidates.append((bash_cand, "bash-evidence"))
    elif slug_cand:
        raw_candidates.append((slug_cand, "slug"))
    elif bash_cand:
        raw_candidates.append((bash_cand, "bash-evidence"))

    trunk = get_trunk_branch(repo)
    primary_root_branch = get_primary_root_branch(repo)
    checked_out_branches = get_checked_out_branches(repo)

    candidates: list[dict[str, Any]] = []
    for branch, source in raw_candidates:
        if trunk and branch == trunk:
            continue
        if primary_root_branch and branch == primary_root_branch:
            continue
        if branch in checked_out_branches:
            continue

        tip_res = subprocess.run(
            ["git", "rev-parse", f"refs/heads/{branch}"],
            cwd=repo,
            capture_output=True,
            text=True,
            check=True,
        )
        tip_sha = tip_res.stdout.strip()

        tip_short = subprocess.run(
            ["git", "log", "-1", "--format=%h", f"refs/heads/{branch}"],
            cwd=repo,
            capture_output=True,
            text=True,
            check=True,
        ).stdout.strip()

        subject = subprocess.run(
            ["git", "log", "-1", "--format=%s", f"refs/heads/{branch}"],
            cwd=repo,
            capture_output=True,
            text=True,
            check=True,
        ).stdout.strip()

        tip_ct = subprocess.run(
            ["git", "log", "-1", "--format=%cI", f"refs/heads/{branch}"],
            cwd=repo,
            capture_output=True,
            text=True,
            check=True,
        ).stdout.strip()

        merged = is_branch_merged(repo, tip_sha, trunk)
        revive_p = choose_path(branch)

        candidates.append({
            "branch": branch,
            "source": source,
            "tip": tip_sha,
            "tip_short": tip_short,
            "subject": subject,
            "tip_ct": tip_ct,
            "merged": merged,
            "action": action,
            "path": revive_p,
        })

    return candidates


def validate_directory_shape(dead_dir: str | None) -> tuple[str | None, str | None]:
    """Validate dead_dir shape as <repo>/.worktrees/<single-segment>.
    Returns (repo_dir, error_reason).
    """
    if not dead_dir:
        return None, "invalid_directory_shape: session directory is empty or null"

    norm_dead_dir = os.path.normpath(os.path.abspath(dead_dir))
    wt_parent = os.path.dirname(norm_dead_dir)
    repo_dir = os.path.dirname(wt_parent)
    single_segment = os.path.basename(norm_dead_dir)

    if (
        os.path.basename(wt_parent) != ".worktrees"
        or not single_segment
        or single_segment in (".", "..")
        or "/" in single_segment
        or os.path.join(repo_dir, ".worktrees", single_segment) != norm_dead_dir
    ):
        return repo_dir, f"invalid_directory_shape: directory '{dead_dir}' is not shaped as <repo>/.worktrees/<single-segment>"

    return repo_dir, None


def validate_git_repo(repo_dir: str) -> str | None:
    """Validate that repo_dir exists and is a git repository.
    Returns error_reason, or None if valid.
    """
    if not os.path.isdir(repo_dir):
        return f"not_a_git_repo: enclosing repository '{repo_dir}' does not exist"

    git_check = subprocess.run(
        ["git", "-C", repo_dir, "rev-parse", "--git-dir"],
        capture_output=True,
    )
    if git_check.returncode != 0:
        return f"not_a_git_repo: enclosing directory '{repo_dir}' is not a git repository"

    return None


def get_goose_db_connection(db_path: str | None = None) -> sqlite3.Connection:
    """Open goose sessions.db read-only with a 10s timeout."""
    path = db_path or os.environ.get("GOOSE_SESSION_DB", DEFAULT_GOOSE_DB_PATH)
    expanded = os.path.abspath(os.path.expanduser(path))
    conn = sqlite3.connect(f"file:{expanded}?mode=ro", uri=True, timeout=10)
    return conn


def _tail(text: str | bytes | None, lines: int = 5, limit: int = 600) -> str:
    """Last few lines of a subprocess stream, for operator-facing messages."""
    if text is None:
        return ""
    if isinstance(text, bytes):
        text = text.decode("utf-8", errors="replace")
    out = "\n".join(text.strip().splitlines()[-lines:])
    return out[-limit:]


def _cpe_message(e: subprocess.CalledProcessError) -> str:
    cmd = e.cmd if isinstance(e.cmd, str) else " ".join(str(c) for c in e.cmd)
    details = _tail(e.stderr) or _tail(e.output)
    return f"git command failed (exit {e.returncode}): {cmd}" + (f"\n  {details}" if details else "")


def plan_goose_revive(
    sid: str,
    goose_db_path: str | None = None,
    **_kwargs: Any,
) -> dict[str, Any]:
    """Plan revival of goose session sid (same-path recreation)."""
    def _refuse(reason: str, dead_dir: str | None = None, repo: str | None = None) -> dict[str, Any]:
        return {
            "revivable": False,
            "harness": "goose",
            "reason": reason,
            "sid": sid,
            "dead_dir": dead_dir,
            "repo": repo,
            "snapshot": None,
            "candidates": [],
        }

    if not sid.startswith("goose:"):
        return _refuse(f"invalid_session_id: session '{sid}' is not a valid goose session id")

    native_id = sid[len("goose:") :]
    if not re.match(r"^[0-9]+_[0-9]+$", native_id):
        return _refuse(f"invalid_session_id: session '{sid}' is not a valid goose session id")

    conn = get_goose_db_connection(goose_db_path)
    try:
        cur = conn.cursor()
        cur.execute(
            "SELECT id, session_type, working_dir, parent_session_id, archived_at FROM sessions WHERE id = ?",
            (native_id,),
        )
        row = cur.fetchone()
        if not row:
            return _refuse(f"session_not_found: session '{sid}' not found in database")

        _id, session_type, dead_dir, parent_session_id, archived_at = row

        if parent_session_id is not None:
            return _refuse(
                f"child_session: session '{sid}' is a child session (parent_session_id={parent_session_id})",
                dead_dir=dead_dir,
            )

        if session_type not in ("acp", "user"):
            return _refuse(
                f"unsupported_session_type: session '{sid}' has unsupported type '{session_type}'",
                dead_dir=dead_dir,
            )

        if archived_at is not None:
            return _refuse(f"archived_session: session '{sid}' is archived", dead_dir=dead_dir)

        if dead_dir and os.path.lexists(dead_dir):
            return _refuse(f"directory_exists: directory '{dead_dir}' still exists on disk", dead_dir=dead_dir)

        repo_dir, shape_err = validate_directory_shape(dead_dir)
        if shape_err:
            return _refuse(shape_err, dead_dir=dead_dir, repo=repo_dir)

        repo_err = validate_git_repo(repo_dir)
        if repo_err:
            return _refuse(repo_err, dead_dir=dead_dir, repo=repo_dir)

        evidence = last_commit_evidence(goose_tool_outputs(conn, native_id))
        candidates = branch_candidates(
            repo=repo_dir,
            dead_dir=dead_dir,
            evidence=evidence,
            choose_path=lambda b: dead_dir,
            action="recreate",
        )
        if not candidates:
            return _refuse(
                "no_candidates: zero branch candidates survive validation",
                dead_dir=dead_dir,
                repo=repo_dir,
            )

        return {
            "revivable": True,
            "harness": "goose",
            "reason": None,
            "sid": sid,
            "dead_dir": dead_dir,
            "repo": repo_dir,
            "snapshot": None,
            "candidates": candidates,
        }
    finally:
        conn.close()


def plan_revive(
    sid: str,
    db_path: str | None = None,
    goose_db_path: str | None = None,
) -> dict[str, Any]:
    """Plan revival of session sid. Returns plan dictionary."""
    effective_db = goose_db_path or db_path
    if sid.startswith("goose:"):
        return plan_goose_revive(sid, goose_db_path=effective_db)
    return {
        "revivable": False,
        "harness": "goose",
        "reason": f"invalid_session_id: session '{sid}' is not a valid goose session id (OpenCode sessions are retired)",
        "sid": sid,
        "dead_dir": None,
        "repo": None,
        "snapshot": None,
        "candidates": [],
    }


def apply_goose_revive(
    sid: str,
    branch: str,
    path: str,
    action: str,
    expect_tip: str,
    expect_old_dir: str,
    goose_db_path: str | None = None,
    **_kwargs: Any,
) -> dict[str, Any]:
    """Execute revival of goose session sid by recreating the worktree in place."""
    if action != "recreate":
        raise ReviveError(f"Action '{action}' not permitted for goose revive. Only 'recreate' is supported.")

    if not sid.startswith("goose:"):
        raise ReviveError(f"invalid_session_id: session '{sid}' is not a valid goose session id")

    native_id = sid[len("goose:") :]
    if not re.match(r"^[0-9]+_[0-9]+$", native_id):
        raise ReviveError(f"invalid_session_id: session '{sid}' is not a valid goose session id")

    target_p = os.path.normpath(os.path.abspath(path))
    expect_old_norm = os.path.normpath(os.path.abspath(expect_old_dir)) if expect_old_dir else ""
    if (
        not expect_old_dir
        or (target_p != expect_old_norm and os.path.realpath(target_p) != os.path.realpath(expect_old_dir))
    ):
        raise ReviveError(
            f"directory-mismatch: recreate needs --path == --expect-old-dir, got path='{path}' and expect-old-dir='{expect_old_dir}'"
        )

    repo_dir, shape_err = validate_directory_shape(target_p)
    if shape_err:
        raise ReviveError(shape_err)
    repo_err = validate_git_repo(repo_dir)
    if repo_err:
        raise ReviveError(repo_err)
    repo = repo_dir

    with repo_lock(repo):
        fresh_conn = get_goose_db_connection(goose_db_path)
        try:
            cur = fresh_conn.cursor()
            cur.execute(
                "SELECT id, session_type, working_dir, parent_session_id, archived_at FROM sessions WHERE id = ?",
                (native_id,),
            )
            row = cur.fetchone()
        finally:
            fresh_conn.close()

        if not row:
            raise ReviveError(f"session_not_found: session '{sid}' not found in database")

        _id, session_type, working_dir, parent_session_id, archived_at = row

        if parent_session_id is not None:
            raise ReviveError(f"child_session: session '{sid}' is a child session (parent_session_id={parent_session_id})")

        if session_type not in ("acp", "user"):
            raise ReviveError(f"unsupported_session_type: session '{sid}' has unsupported type '{session_type}'")

        if archived_at is not None:
            raise ReviveError(f"archived_session: session '{sid}' is archived")

        if not working_dir:
            raise ReviveError("invalid_directory_shape: session directory is empty or null")

        working_dir_norm = os.path.normpath(os.path.abspath(working_dir))
        if (
            working_dir != expect_old_dir
            and working_dir_norm != expect_old_norm
            and os.path.realpath(working_dir) != os.path.realpath(expect_old_dir)
        ):
            raise ReviveError(
                f"directory-mismatch: session '{sid}' working_dir is '{working_dir}', expected '{expect_old_dir}'"
            )

        if os.path.lexists(target_p):
            raise ReviveError(f"plan-changed: path '{target_p}' already exists on disk")

        tip_res = subprocess.run(
            ["git", "-C", repo, "rev-parse", f"refs/heads/{branch}"],
            capture_output=True,
            text=True,
        )
        if tip_res.returncode != 0:
            raise ReviveError(f"plan-changed: branch '{branch}' no longer exists in repository '{repo}'")
        current_tip = tip_res.stdout.strip()
        if current_tip != expect_tip:
            raise ReviveError(
                f"plan-changed: branch '{branch}' tip moved from {expect_tip} to {current_tip}"
            )

        # The prune runs before the active-worktree check so the dead path's stale entry is not mistaken for a live checkout.
        subprocess.run(["git", "-C", repo, "worktree", "prune"], check=True, capture_output=True)

        active_wt_map = get_branch_to_active_worktree(repo)
        if branch in active_wt_map:
            raise ReviveError(
                f"branch-checked-out: branch '{branch}' is already checked out at '{active_wt_map[branch]}'"
            )

        add_res = subprocess.run(
            ["git", "-C", repo, "worktree", "add", target_p, branch],
            capture_output=True,
            encoding="utf-8",
            errors="replace",
        )
        if add_res.returncode != 0:
            target_real = os.path.realpath(target_p)
            entry = None
            try:
                for e in get_worktree_entries(repo):
                    e_p = e.get("path")
                    if e_p and (e_p == target_p or os.path.realpath(e_p) == target_real):
                        entry = e
                        break
            except subprocess.CalledProcessError:
                entry = None

            raw_output = (add_res.stderr or "") + (add_res.stdout or "")
            tail = _tail(raw_output)

            if (
                add_res.returncode > 0
                and entry is not None
                and not entry.get("prunable")
                and not entry.get("locked")
                and entry.get("branch") == branch
                and entry.get("head") == expect_tip
                and os.path.isdir(target_p)
            ):
                print(
                    f"WARNING: git worktree add exited {add_res.returncode}, most likely a failing post-checkout hook, "
                    f"but the worktree at '{target_p}' is on '{branch}' at {expect_tip[:9]}; continuing.\n"
                    + (f"  Hook output (tail):\n    " + tail.replace("\n", "\n    ") + "\n" if tail else "")
                    + "  Any setup that hook does was skipped; run it inside the repo's dev shell if you need it.",
                    file=sys.stderr,
                    flush=True,
                )
            else:
                raise ReviveError(
                    f"plan-changed: git worktree add failed (exit {add_res.returncode}): {tail}; nothing was removed. Inspect {target_p} by hand."
                )

        if not os.path.isdir(target_p):
            raise ReviveError(f"worktree-creation-failed: directory '{target_p}' was not created")

        head_res = subprocess.run(
            ["git", "-C", target_p, "symbolic-ref", "--short", "HEAD"],
            capture_output=True,
            text=True,
        )
        if head_res.returncode != 0 or head_res.stdout.strip() != branch:
            raise ReviveError(
                f"worktree-creation-failed: worktree at '{target_p}' is not on expected branch '{branch}'"
            )

    return {
        "ok": True,
        "sid": sid,
        "path": target_p,
        "branch": branch,
        "tip": expect_tip,
        "harness": "goose",
    }


def apply_revive(
    sid: str,
    branch: str,
    path: str,
    action: str = "recreate",
    expect_tip: str = "",
    expect_old_dir: str = "",
    db_path: str | None = None,
    frontdoor_url: str | None = None,
    resume: bool = False,
    now: float | None = None,
    goose_db_path: str | None = None,
) -> dict[str, Any]:
    """Execute revival of session sid."""
    if not sid.startswith("goose:"):
        raise ReviveError(
            f"invalid_session_id: session '{sid}' is not a valid goose session id (OpenCode sessions are retired)"
        )
    effective_db = goose_db_path or db_path
    return apply_goose_revive(
        sid=sid,
        branch=branch,
        path=path,
        action=action,
        expect_tip=expect_tip,
        expect_old_dir=expect_old_dir,
        goose_db_path=effective_db,
    )


def main(argv: list[str] | None = None) -> int:
    """CLI entry point for oc-revive."""
    if argv is None:
        argv = sys.argv[1:]

    parser = argparse.ArgumentParser(
        prog="oc-revive",
        description="Revive Goose sessions whose git worktree directory was deleted.",
    )
    subparsers = parser.add_subparsers(dest="command")

    # plan subcommand
    plan_p = subparsers.add_parser("plan", help="Output revival plan as JSON")
    plan_p.add_argument("sid", help="Session ID")
    plan_p.add_argument("--db", help="Path to database (compatibility alias for --goose-db)")
    plan_p.add_argument("--goose-db", help="Path to goose sessions.db")

    # apply subcommand
    apply_p = subparsers.add_parser("apply", help="Apply revival plan")
    apply_p.add_argument("sid", help="Session ID")
    apply_p.add_argument("--branch", required=True, help="Branch name")
    apply_p.add_argument("--path", required=True, help="Worktree path")
    apply_p.add_argument(
        "--action",
        choices=["add", "recreate"],
        default="recreate",
        help="Action ('recreate' for goose)",
    )
    apply_p.add_argument("--expect-tip", required=True, help="Expected tip commit SHA")
    apply_p.add_argument("--expect-old-dir", required=True, help="Expected dead directory")
    apply_p.add_argument("--db", help=argparse.SUPPRESS)
    apply_p.add_argument("--goose-db", help="Path to goose sessions.db")
    apply_p.add_argument("--frontdoor-url", help=argparse.SUPPRESS)
    apply_p.add_argument("--resume", action="store_true", help=argparse.SUPPRESS)

    # resume subcommand (deprecated compatibility stub)
    resume_p = subparsers.add_parser("resume", help=argparse.SUPPRESS)
    resume_p.add_argument("sid", help="Session ID")
    resume_p.add_argument("--branch", required=True, help="Branch name")
    resume_p.add_argument("--path", required=True, help="Worktree path")
    resume_p.add_argument("--expect-tip", required=True, help="Expected tip commit SHA")
    resume_p.add_argument("--expect-old-dir", required=True, help="Expected dead directory")
    resume_p.add_argument("--db", help=argparse.SUPPRESS)
    resume_p.add_argument("--goose-db", help=argparse.SUPPRESS)
    resume_p.add_argument("--frontdoor-url", help=argparse.SUPPRESS)

    # If first argument is neither 'plan', 'apply', 'resume' nor a help flag:
    if argv and argv[0] not in ("plan", "apply", "resume", "-h", "--help"):
        # Interactive mode: oc-revive <sid>
        extra_parser = argparse.ArgumentParser(prog="oc-revive")
        extra_parser.add_argument("sid", help="Session ID")
        extra_parser.add_argument("--db", help="Path to database")
        extra_parser.add_argument("--goose-db", help="Path to goose sessions.db")
        extra_parser.add_argument("--frontdoor-url", help=argparse.SUPPRESS)
        try:
            extra_args = extra_parser.parse_args(argv)
        except SystemExit as e:
            return e.code if isinstance(e.code, int) else 2

        try:
            plan = plan_revive(extra_args.sid, db_path=extra_args.db, goose_db_path=extra_args.goose_db)
        except (sqlite3.Error, OSError) as e:
            print(f"Error opening database: {e}", file=sys.stderr)
            return 2
        except subprocess.CalledProcessError as e:
            print(f"Error: {_cpe_message(e)}", file=sys.stderr)
            return 1
        if not plan["revivable"]:
            print(f"Session '{extra_args.sid}' cannot be revived: {plan['reason']}")
            return 0

        # Human-readable plan
        print(f"Plan for session: {plan['sid']}")
        print(f"Dead directory:   {plan['dead_dir']}")
        print(f"Repository:       {plan['repo']}")

        cands = plan["candidates"]
        print(f"\nBranch candidates ({len(cands)}):")
        if len(cands) > 1:
            print("\n" + "=" * 60)
            print("WARNING: Multiple branch candidates discovered!")
            print("The slug rule and commit-evidence rule disagreed.")
            print("=" * 60 + "\n")

        for idx, c in enumerate(cands, 1):
            merged_info = ""
            if c.get("merged"):
                merged_info = " [MERGED - worktree will be swept ~7 days after session idles]"
            print(f"  [{idx}] Branch:  {c['branch']} (source: {c['source']})")
            print(f"      Tip:     {c['tip_short']} - {c['subject']} ({c['tip_ct']}){merged_info}")
            print(f"      Recreate at: {c['path']}")

        print("\nNote: Uncommitted files are NOT carried over; snapshot reference above.")

        chosen_cand = cands[0]
        if len(cands) > 1:
            choice = input(f"Select candidate [1-{len(cands)}]: ").strip()
            try:
                c_idx = int(choice) - 1
                if 0 <= c_idx < len(cands):
                    chosen_cand = cands[c_idx]
                else:
                    print("Invalid candidate selection. Aborted.")
                    return 0
            except ValueError:
                print("Invalid input. Aborted.")
                return 0

        confirm = input(f"Apply revival to {chosen_cand['path']}? [y/N]: ").strip().lower()
        if confirm not in ("y", "yes"):
            print("Aborted.")
            return 0

        try:
            res = apply_goose_revive(
                sid=extra_args.sid,
                branch=chosen_cand["branch"],
                path=chosen_cand["path"],
                action=chosen_cand["action"],
                expect_tip=chosen_cand["tip"],
                expect_old_dir=plan["dead_dir"],
                goose_db_path=extra_args.goose_db or extra_args.db,
            )
            print(
                f"worktree recreated at {res['path']} on {res['branch']} @ {res['tip']}; "
                f"uncommitted work from before the deletion is gone; verify HEAD before continuing."
            )
            return 0
        except (sqlite3.Error, OSError) as e:
            print(f"Error opening database: {e}", file=sys.stderr)
            return 1
        except ReviveError as e:
            print(f"Revival failed: {e}", file=sys.stderr)
            return 1
        except subprocess.CalledProcessError as e:
            print(f"Revival failed: {_cpe_message(e)}", file=sys.stderr)
            return 1

    try:
        args = parser.parse_args(argv)
    except SystemExit as e:
        return e.code if isinstance(e.code, int) else 2

    if args.command == "plan":
        try:
            plan = plan_revive(args.sid, db_path=args.db, goose_db_path=args.goose_db)
        except (sqlite3.Error, OSError) as e:
            print(f"Error opening database: {e}", file=sys.stderr)
            return 2
        except subprocess.CalledProcessError as e:
            print(f"Error: {_cpe_message(e)}", file=sys.stderr)
            return 2
        print(json.dumps(plan, indent=2))
        return 0

    if args.command in ("apply", "resume"):
        is_resume = getattr(args, "resume", False) or args.command == "resume"
        if not args.sid.startswith("goose:"):
            print(
                f"Error: session '{args.sid}' is not a valid goose session id (OpenCode sessions are retired)",
                file=sys.stderr,
            )
            return 2

        if is_resume:
            print(
                f"Error: session '{args.sid}' is a goose session; goose revives have nothing to resume",
                file=sys.stderr,
            )
            return 2

        action = getattr(args, "action", "recreate")
        if action != "recreate":
            print(
                f"Error: --action recreate is required for goose sessions (got '{action}')",
                file=sys.stderr,
            )
            return 2

        try:
            res = apply_goose_revive(
                sid=args.sid,
                branch=args.branch,
                path=args.path,
                action=action,
                expect_tip=args.expect_tip,
                expect_old_dir=args.expect_old_dir,
                goose_db_path=args.goose_db or args.db,
            )
            print(
                f"worktree recreated at {res['path']} on {res['branch']} @ {res['tip']}; "
                f"uncommitted work from before the deletion is gone; verify HEAD before continuing."
            )
            return 0
        except (sqlite3.Error, OSError) as e:
            print(f"Error opening database: {e}", file=sys.stderr)
            return 1
        except ReviveError as e:
            print(f"Error: {e}", file=sys.stderr)
            return 1
        except subprocess.CalledProcessError as e:
            print(f"Error: {_cpe_message(e)}", file=sys.stderr)
            return 1

    parser.print_help(sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main())
