# ONE definition of "does a live agent session own this directory", shared by
# every cleanup guard on these hosts (bd workstation-6w7i.19):
#
#   - users/dev/disk-cleanup.nix sessionOwnsPy: this file's text, interpolated
#     into tmp-scratch-sweep, venv-sweep, cargo-reap and bazel-reap's probes;
#   - disk-cleanup's GUARD 1b (cleanup_worktrees), via bin/session-owns;
#   - git-work's `work --prune-merged`, via bin/session-owns.
#
# THIS FILE IS A LIBRARY, NOT A SCRIPT. It is pasted into other python
# programs, so it must not execute anything at import: no `__main__` block.
# bin/session-owns (pkgs/session-owns/default.nix) appends its own entry point.
#
# Two sources, combined as session > unknown > free. Only "free" permits
# removal. Anything that goes wrong -- unreadable, corrupt, locked -- is
# "unknown", because an empty answer from a probe that never ran looks exactly
# like "nothing lives here".
#
# 1. goose's sessions table (~/.local/share/goose/sessions/sessions.db,
#    sessions.working_dir). Every row counts, whatever its session_type: a
#    subagent has its OWN working_dir. Live = updated_at (UTC text) OR any of
#    its messages' created_timestamp (epoch s) inside the window; either clock
#    alone saying "recent" keeps the tree. A MISSING goose db is always "free"
#    (goose is not installed).
#
# 2. PATH CLAIMS (~/.local/state/path-claims/*.json; seam: $PATH_CLAIMS_DIR).
#    Some agents work in a directory no session table names. lgtm's goose
#    review turns run with a PRIVATE GOOSE_PATH_ROOT, and their sessions.db
#    records the review root's empty cwd as working_dir, while the agent `cd`s
#    into <repo>/.worktrees/lgtm-pr-<N> for every command. So those runs
#    REGISTER the directory they work in instead:
#
#      {"path": "/abs/dir", "expires_at": <epoch seconds>,
#       "owner": "lgtm", "what": "goose review lgr-..."}
#
#    Writers write atomically (a dot-prefixed temp file renamed into place);
#    the reader skips dot-files and anything not ending in .json. A claim is
#    live while now < min(expires_at, mtime + CLAIM_MAX_TTL_SECONDS); it is
#    checked against NOW, not against the caller's activity window, because it
#    is an assertion rather than an inference from last activity. The 24h cap
#    bounds the damage from a claim that is never removed or names a bogus far
#    future: a file whose mtime is older than that is ignored unread. A claim
#    that cannot be parsed (or names a non-finite expiry, a relative path, or
#    a path shallower than CLAIM_MIN_PATH_DEPTH) is "unknown" -- it might name
#    the directory about to be deleted -- but only for its first
#    CLAIM_MALFORMED_GRACE_SECONDS; after that it is ignored with a warning on
#    stderr, so one bad file cannot freeze every guard on the host.
#
#    Unlike a session row, a claim also protects everything UNDER its path: it
#    asserts "work is happening in this tree", so a sweep of <tree>/target or
#    a bazel workspace below the claimed root is covered too.
#
# 3. MENTIONS, only when a caller asks (mention_seconds / --mention-seconds).
#    eternal-machinery's workers run in the main checkout and `cd` into their
#    worktree per command, so no working_dir names it. A tree at
#    <repo>/.worktrees/<name> then also counts as owned when any session wrote
#    ".worktrees/<name>" itself (an assistant message: text or a tool call,
#    never tool output) inside the window. A passing mention keeps a tree a few
#    days too long, which costs only disk.
#
# Matching, for 1 and 2: an owner directory protects a candidate when it IS
# the candidate or lies UNDER it (a session that ran `cd src` inside a
# worktree, a clone inside a scratch dir); a claim also protects candidates
# under its path (see 2). Candidates are the path as given plus its realpath.
import json
import math
import os
import re
import sqlite3
import sys
import time

SESSION_ACTIVE_DAYS = 7
GOOSE_SESSION_DB_DEFAULT = os.path.expanduser(
    "~/.local/share/goose/sessions/sessions.db")
CLAIM_MAX_TTL_SECONDS = 24 * 3600
# A fresh claim that cannot be parsed is "unknown" only this long; see claim_owner.
CLAIM_MALFORMED_GRACE_SECONDS = 120
# "/", "/home", "/home/dev" are not claimable: a claim covers its descendants.
CLAIM_MIN_PATH_DEPTH = 3


def path_claims_dir_default():
    """Resolved at call time so a test (or a caller) can set PATH_CLAIMS_DIR."""
    return os.environ.get("PATH_CLAIMS_DIR") or os.path.expanduser(
        "~/.local/state/path-claims")


def _path_matches(directory, candidates):
    directory = directory.rstrip("/") or "/"
    return any(directory == c or directory.startswith(c + "/") for c in candidates)


def goose_session_owner(candidates, goose_db_path, cutoff_s):
    """(verdict, detail) for goose's sessions table."""
    if not goose_db_path or not os.path.isfile(goose_db_path):
        return ("free", "")
    cutoff_text = time.strftime("%Y-%m-%d %H:%M:%S", time.gmtime(cutoff_s))
    try:
        # Read-only: a live goose-serve or honkd is writing this database.
        con = sqlite3.connect("file:%s?mode=ro" % goose_db_path, uri=True, timeout=10)
        try:
            rows = con.execute(
                "select s.id, s.working_dir from sessions s "
                "where s.updated_at >= ? "
                "or exists (select 1 from messages m "
                "           where m.session_id = s.id and m.created_timestamp >= ?) "
                "order by s.updated_at desc",
                (cutoff_text, int(cutoff_s)),
            ).fetchall()
        finally:
            con.close()
    except Exception as exc:
        return ("unknown", "goose: %s" % exc)
    for sid, working_dir in rows:
        if working_dir and _path_matches(working_dir, candidates):
            return ("session", "goose session %s" % sid)
    return ("free", "")


def mention_owner(p, goose_db_path, cutoff_s):
    """(verdict, detail): did a session itself write this worktree's path?"""
    if not goose_db_path or not os.path.isfile(goose_db_path):
        return ("free", "")
    p = os.path.abspath(p)
    at = p.rfind("/.worktrees/")
    needle = p[at + 1:] if at >= 0 else p
    # "fog" is not mentioned by ".worktrees/fog-2" or ".worktrees/fogs". A dot
    # does end the name: it is more often a full stop than part of one.
    named = re.compile(re.escape(needle) + r"(?![A-Za-z0-9_-])")
    try:
        con = sqlite3.connect("file:%s?mode=ro" % goose_db_path, uri=True, timeout=10)
        try:
            for sid, content in con.execute(
                    "select session_id, content_json from messages "
                    "where role = 'assistant' and created_timestamp >= ? "
                    "and instr(content_json, ?) > 0 "
                    "order by id desc", (int(cutoff_s), needle)):
                if named.search(content):
                    return ("session", "goose session %s (named it)" % sid)
        finally:
            con.close()
    except Exception as exc:
        return ("unknown", "goose mentions: %s" % exc)
    return ("free", "")


def _claim_covers(path, candidates):
    """A claim asserts work IN `path`: it protects the path, anything under it,
    and anything above it (deleting a parent deletes the claimed tree)."""
    path = path.rstrip("/") or "/"
    return _path_matches(path, candidates) or any(
        c == path or c.startswith(path + "/") for c in candidates)


def claim_owner(candidates, claims_dir, now=None):
    """(verdict, detail) for the path-claims directory. See the header."""
    if now is None:
        now = time.time()
    if not claims_dir or not os.path.exists(claims_dir):
        return ("free", "")
    try:
        names = sorted(os.listdir(claims_dir))
    except Exception as exc:
        return ("unknown", "claims: %s" % exc)
    unknown = None
    for name in names:
        if name.startswith(".") or not name.endswith(".json"):
            continue
        fp = os.path.join(claims_dir, name)
        try:
            mtime = os.stat(fp).st_mtime
        except FileNotFoundError:
            continue  # released between listdir and stat
        except Exception as exc:
            unknown = unknown or "claim %s: %s" % (name, exc)
            continue
        if mtime < now - CLAIM_MAX_TTL_SECONDS:
            continue
        if mtime > now + 300:
            # A future mtime (clock step, touch -d) would push the 24h cap out
            # with it, as far as it likes. Not a claim anyone made honestly.
            print("session-owns: WARN: ignoring path claim with a future mtime %s"
                  % fp, file=sys.stderr)
            continue
        try:
            with open(fp, encoding="utf-8") as fh:
                claim = json.load(fh)
            path = claim["path"]
            expires_at = float(claim["expires_at"])
            if not math.isfinite(expires_at):
                raise ValueError("expires_at is not finite: %r" % (claim["expires_at"],))
            if not isinstance(path, str) or not path.startswith("/"):
                raise ValueError("path is not absolute: %r" % (path,))
            if len([c for c in path.split("/") if c]) < CLAIM_MIN_PATH_DEPTH:
                raise ValueError("path is too shallow to claim: %r" % (path,))
        except FileNotFoundError:
            continue
        except Exception as exc:
            # A malformed claim might name the directory about to go, so it
            # keeps everything -- but only for CLAIM_MALFORMED_GRACE_SECONDS,
            # the window in which it could be a non-atomic writer mid-write.
            # After that it is a bug, not an assertion, and one bad file must
            # not freeze every guard on the host for a day.
            if now - mtime < CLAIM_MALFORMED_GRACE_SECONDS:
                unknown = unknown or "claim %s unreadable: %s" % (name, exc)
            else:
                print("session-owns: WARN: ignoring malformed path claim %s: %s"
                      % (fp, exc), file=sys.stderr)
            continue
        if now >= min(expires_at, mtime + CLAIM_MAX_TTL_SECONDS):
            continue
        if _claim_covers(path, candidates):
            what = claim.get("what") or claim.get("owner") or "?"
            return ("session", "claim %s (%s)" % (name, what))
    if unknown:
        return ("unknown", unknown)
    return ("free", "")


def session_owner(p, db_path=None, missing="free", active_seconds=None,
                  goose_db_path=None, claims_dir=None, now=None,
                  mention_seconds=None):
    """(verdict, detail): verdict is 'session' | 'free' | 'unknown'.

    Only 'free' permits removal. `detail` names the owner (or the failure).
    `db_path` and `missing` are retained for backwards compatibility and ignored.
    """
    if goose_db_path is None:
        goose_db_path = GOOSE_SESSION_DB_DEFAULT
    if claims_dir is None:
        claims_dir = path_claims_dir_default()
    if now is None:
        now = time.time()
    candidates = {p.rstrip("/") or "/"}
    try:
        candidates.add(os.path.realpath(p))
    except OSError:
        pass
    if active_seconds is None:
        active_seconds = SESSION_ACTIVE_DAYS * 86400
    cutoff_s = now - active_seconds
    results = (
        goose_session_owner(candidates, goose_db_path, cutoff_s),
        claim_owner(candidates, claims_dir, now),
    )
    for v in ("session", "unknown"):
        for verdict, detail in results:
            if verdict == v:
                return (verdict, detail)
    if mention_seconds is not None:
        return mention_owner(p, goose_db_path, now - mention_seconds)
    return ("free", "")


def session_owns(p, db_path=None, missing="free", active_seconds=None,
                 goose_db_path=None, claims_dir=None):
    """'session' | 'free' | 'unknown'. Only 'free' permits removal."""
    return session_owner(p, db_path=db_path, missing=missing,
                         active_seconds=active_seconds,
                         goose_db_path=goose_db_path,
                         claims_dir=claims_dir)[0]


def main(argv):
    """bin/session-owns: print '<verdict>[ <detail>]'; exit 0 session, 1 free, 2 unknown."""
    import argparse
    ap = argparse.ArgumentParser(prog="session-owns")
    ap.add_argument("path")
    ap.add_argument("--opencode-db", default=None, help=argparse.SUPPRESS)
    ap.add_argument("--opencode-missing", choices=("free", "unknown"), default="free", help=argparse.SUPPRESS)
    ap.add_argument("--goose-db", default=None)
    ap.add_argument("--claims-dir", default=None)
    ap.add_argument("--active-seconds", type=float, default=None)
    ap.add_argument("--mention-seconds", type=float, default=None)
    args = ap.parse_args(argv)
    try:
        verdict, detail = session_owner(
            args.path, db_path=args.opencode_db, missing=args.opencode_missing,
            active_seconds=args.active_seconds, goose_db_path=args.goose_db,
            claims_dir=args.claims_dir, mention_seconds=args.mention_seconds)
    except Exception as exc:  # never let a crash read as "free"
        verdict, detail = "unknown", "probe crashed: %s" % exc
    print(("%s %s" % (verdict, detail)).rstrip())
    return {"session": 0, "free": 1}.get(verdict, 2)
