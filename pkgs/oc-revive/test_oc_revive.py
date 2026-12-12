import io
import json
import os
import re
import shlex
import sqlite3
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock

# Ensure pkgs/oc-revive is in sys.path
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import oc_revive


def init_git_repo(path: str) -> str:
    os.makedirs(path, exist_ok=True)
    subprocess.run(["git", "init", "-b", "main"], cwd=path, check=True, capture_output=True)
    subprocess.run(["git", "config", "user.email", "test@example.com"], cwd=path, check=True, capture_output=True)
    subprocess.run(["git", "config", "user.name", "Test User"], cwd=path, check=True, capture_output=True)
    with open(os.path.join(path, "README.md"), "w") as f:
        f.write("# Test\n")
    subprocess.run(["git", "add", "README.md"], cwd=path, check=True, capture_output=True)
    subprocess.run(["git", "commit", "-m", "Initial commit"], cwd=path, check=True, capture_output=True)
    return path


def init_goose_test_db(db_path: str) -> sqlite3.Connection:
    conn = sqlite3.connect(db_path)
    cur = conn.cursor()
    cur.execute("PRAGMA journal_mode=WAL;")
    cur.execute("""
        CREATE TABLE sessions (
            id TEXT PRIMARY KEY,
            session_type TEXT NOT NULL,
            working_dir TEXT,
            parent_session_id TEXT,
            archived_at TEXT,
            updated_at TEXT,
            name TEXT
        );
    """)
    cur.execute("""
        CREATE TABLE messages (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            session_id TEXT NOT NULL,
            role TEXT NOT NULL,
            content_json TEXT NOT NULL
        );
    """)
    conn.commit()
    return conn


def add_goose_session(
    conn: sqlite3.Connection,
    native_id: str,
    working_dir: str | None,
    session_type: str = "acp",
    parent_session_id: str | None = None,
    archived_at: str | None = None,
) -> None:
    cur = conn.cursor()
    cur.execute(
        "INSERT INTO sessions (id, session_type, working_dir, parent_session_id, archived_at) VALUES (?, ?, ?, ?, ?)",
        (native_id, session_type, working_dir, parent_session_id, archived_at),
    )
    conn.commit()


def add_goose_tool_response(conn: sqlite3.Connection, native_id: str, output_text: str) -> None:
    cur = conn.cursor()
    payload = [
        {
            "type": "toolResponse",
            "toolResult": {
                "value": {
                    "content": [
                        {
                            "type": "text",
                            "text": output_text,
                        }
                    ]
                }
            },
        }
    ]
    cur.execute(
        "INSERT INTO messages (session_id, role, content_json) VALUES (?, 'user', ?)",
        (native_id, json.dumps(payload)),
    )
    conn.commit()


class TestSlugSanitization(unittest.TestCase):
    def test_sanitize_slug(self):
        self.assertEqual(oc_revive.sanitize_slug("foo/bar_baz.1"), "foo/bar_baz.1")
        self.assertEqual(oc_revive.sanitize_slug("foo@bar#baz"), "foo-bar-baz")
        self.assertEqual(oc_revive.sanitize_slug("my feature branch!"), "my-feature-branch-")


class TestCommitEvidenceExtraction(unittest.TestCase):
    def test_last_commit_evidence_extracted(self):
        outputs = [
            "some random output",
            "[feature-x 1234567] Commit subject",
            "other command output",
            "[feature-y aabbccd] Later commit",
        ]
        ev = oc_revive.last_commit_evidence(outputs)
        self.assertEqual(ev, ("feature-y", "aabbccd"))

    def test_last_commit_evidence_skips_detached_head(self):
        outputs = [
            "[feature-a 1111111] Valid commit",
            "[detached HEAD 2222222] Detached commit",
        ]
        ev = oc_revive.last_commit_evidence(outputs)
        self.assertEqual(ev, ("feature-a", "1111111"))

    def test_last_commit_evidence_empty_or_none(self):
        self.assertIsNone(oc_revive.last_commit_evidence([]))
        self.assertIsNone(oc_revive.last_commit_evidence(["no commit pattern here"]))

    def test_goose_tool_outputs_skips_malformed_items(self):
        conn = sqlite3.connect(":memory:")
        cur = conn.cursor()
        cur.execute("""
            CREATE TABLE messages (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                session_id TEXT NOT NULL,
                role TEXT NOT NULL,
                content_json TEXT NOT NULL
            );
        """)
        sid = "20261104_12"
        cur.execute("INSERT INTO messages (session_id, role, content_json) VALUES (?, 'user', ?)", (sid, "NOT JSON {"))
        cur.execute("INSERT INTO messages (session_id, role, content_json) VALUES (?, 'user', ?)", (sid, json.dumps({"type": "toolResponse"})))
        cur.execute("INSERT INTO messages (session_id, role, content_json) VALUES (?, 'user', ?)", (sid, json.dumps(["string item", {"type": "notToolResponse"}])))
        cur.execute("INSERT INTO messages (session_id, role, content_json) VALUES (?, 'user', ?)", (sid, json.dumps([{"type": "toolResponse"}])))
        cur.execute("INSERT INTO messages (session_id, role, content_json) VALUES (?, 'user', ?)", (sid, json.dumps([{"type": "toolResponse", "toolResult": "not_dict"}])))
        cur.execute("INSERT INTO messages (session_id, role, content_json) VALUES (?, 'user', ?)", (sid, json.dumps([{"type": "toolResponse", "toolResult": {"value": "not_dict"}}])))
        cur.execute("INSERT INTO messages (session_id, role, content_json) VALUES (?, 'user', ?)", (sid, json.dumps([{"type": "toolResponse", "toolResult": {"value": {"content": "not_list"}}}])))
        cur.execute("INSERT INTO messages (session_id, role, content_json) VALUES (?, 'user', ?)", (sid, json.dumps([{"type": "toolResponse", "toolResult": {"value": {"content": [{"type": "image"}, {"type": "text", "text": 123}]}}}])))
        cur.execute("INSERT INTO messages (session_id, role, content_json) VALUES (?, 'user', ?)", (sid, json.dumps([{"type": "toolResponse", "toolResult": {"value": {"content": [{"type": "text", "text": "valid output"}]}}}])))
        conn.commit()

        outputs = oc_revive.goose_tool_outputs(conn, sid)
        self.assertEqual(outputs, ["valid output"])
        conn.close()


class TestGoosePlan(unittest.TestCase):
    def setUp(self):
        self.tmpdir = tempfile.TemporaryDirectory()
        self.repo = init_git_repo(os.path.join(self.tmpdir.name, "repo"))
        self.worktrees_dir = os.path.join(self.repo, ".worktrees")
        os.makedirs(self.worktrees_dir, exist_ok=True)
        self.goose_db_path = os.path.join(self.tmpdir.name, "goose_sessions.db")
        self.goose_conn = init_goose_test_db(self.goose_db_path)

    def tearDown(self):
        self.goose_conn.close()
        self.tmpdir.cleanup()

    def _commit_branch(self, branch_name: str) -> str:
        subprocess.run(["git", "branch", branch_name, "main"], cwd=self.repo, check=True, capture_output=True)
        wt = os.path.join(self.tmpdir.name, f"wt_{branch_name}")
        subprocess.run(["git", "worktree", "add", wt, branch_name], cwd=self.repo, check=True, capture_output=True)
        with open(os.path.join(wt, f"{branch_name}.txt"), "w") as f:
            f.write(f"content {branch_name}\n")
        subprocess.run(["git", "add", "."], cwd=wt, check=True, capture_output=True)
        subprocess.run(["git", "commit", "-m", f"Commit on {branch_name}"], cwd=wt, check=True, capture_output=True)
        res = subprocess.run(["git", "rev-parse", "HEAD"], cwd=wt, check=True, capture_output=True, text=True)
        tip_sha = res.stdout.strip()
        subprocess.run(["git", "worktree", "remove", "--force", wt], cwd=self.repo, check=True, capture_output=True)
        return tip_sha

    def test_plan_goose_revivable_slug_branch(self):
        native_id = "20261104_12"
        sid = f"goose:{native_id}"
        slug = "probe"
        dead_dir = os.path.join(self.worktrees_dir, slug)
        tip_sha = self._commit_branch(slug)
        add_goose_session(self.goose_conn, native_id, dead_dir, session_type="acp")

        plan = oc_revive.plan_revive(sid, goose_db_path=self.goose_db_path)
        self.assertTrue(plan["revivable"])
        self.assertEqual(plan["harness"], "goose")
        self.assertEqual(plan["sid"], sid)
        self.assertIsNone(plan["snapshot"])
        self.assertEqual(plan["dead_dir"], dead_dir)
        self.assertEqual(plan["repo"], self.repo)
        self.assertEqual(len(plan["candidates"]), 1)
        cand = plan["candidates"][0]
        self.assertEqual(cand["action"], "recreate")
        self.assertEqual(cand["path"], dead_dir)
        self.assertEqual(cand["branch"], slug)
        self.assertEqual(cand["source"], "slug")
        self.assertEqual(cand["tip"], tip_sha)
        self.assertEqual(cand["tip_short"], tip_sha[:7])
        self.assertFalse(cand["merged"])

    def test_plan_goose_commit_evidence_disagreeing(self):
        native_id = "20261104_12"
        sid = f"goose:{native_id}"
        dead_dir = os.path.join(self.worktrees_dir, "slug-feat")
        slug_tip = self._commit_branch("slug-feat")
        bash_tip = self._commit_branch("bash-feat")
        add_goose_session(self.goose_conn, native_id, dead_dir, session_type="user")
        add_goose_tool_response(self.goose_conn, native_id, f"/tmp/probe\n[bash-feat {bash_tip[:7]}] Commit message")

        plan = oc_revive.plan_revive(sid, goose_db_path=self.goose_db_path)
        self.assertTrue(plan["revivable"])
        self.assertEqual(len(plan["candidates"]), 2)
        by_source = {c["source"]: c for c in plan["candidates"]}
        self.assertIn("slug", by_source)
        self.assertIn("bash-evidence", by_source)
        self.assertEqual(by_source["slug"]["branch"], "slug-feat")
        self.assertEqual(by_source["slug"]["action"], "recreate")
        self.assertEqual(by_source["slug"]["path"], dead_dir)
        self.assertEqual(by_source["bash-evidence"]["branch"], "bash-feat")

    def test_plan_goose_both_agreeing(self):
        native_id = "20261104_12"
        sid = f"goose:{native_id}"
        dead_dir = os.path.join(self.worktrees_dir, "agree-feat")
        tip = self._commit_branch("agree-feat")
        add_goose_session(self.goose_conn, native_id, dead_dir, session_type="acp")
        add_goose_tool_response(self.goose_conn, native_id, f"[agree-feat {tip[:7]}] Commit message")

        plan = oc_revive.plan_revive(sid, goose_db_path=self.goose_db_path)
        self.assertTrue(plan["revivable"])
        self.assertEqual(len(plan["candidates"]), 1)
        cand = plan["candidates"][0]
        self.assertEqual(cand["source"], "both")
        self.assertEqual(cand["branch"], "agree-feat")

    def test_plan_goose_refusal_session_not_found(self):
        sid = "goose:20261104_99"
        plan = oc_revive.plan_revive(sid, goose_db_path=self.goose_db_path)
        self.assertFalse(plan["revivable"])
        self.assertEqual(plan["reason"], f"session_not_found: session '{sid}' not found in database")
        self.assertIsNone(plan["dead_dir"])

    def test_plan_goose_refusal_malformed_id(self):
        for bad_sid in ("goose:not_an_id", "goose:123", "goose:123_abc", "goose:"):
            plan = oc_revive.plan_revive(bad_sid, goose_db_path=self.goose_db_path)
            self.assertFalse(plan["revivable"])
            self.assertTrue(plan["reason"].startswith("invalid_session_id"))

    def test_plan_goose_refusal_child_session(self):
        native_id = "20261104_12"
        sid = f"goose:{native_id}"
        dead_dir = os.path.join(self.worktrees_dir, "child-feat")
        add_goose_session(self.goose_conn, native_id, dead_dir, parent_session_id="20261104_11")

        plan = oc_revive.plan_revive(sid, goose_db_path=self.goose_db_path)
        self.assertFalse(plan["revivable"])
        self.assertEqual(plan["reason"], f"child_session: session '{sid}' is a child session (parent_session_id=20261104_11)")

    def test_plan_goose_refusal_unsupported_session_type(self):
        native_id = "20261104_12"
        sid = f"goose:{native_id}"
        dead_dir = os.path.join(self.worktrees_dir, "unsup-feat")
        add_goose_session(self.goose_conn, native_id, dead_dir, session_type="cron")

        plan = oc_revive.plan_revive(sid, goose_db_path=self.goose_db_path)
        self.assertFalse(plan["revivable"])
        self.assertEqual(plan["reason"], f"unsupported_session_type: session '{sid}' has unsupported type 'cron'")

    def test_plan_goose_refusal_archived_session(self):
        native_id = "20261104_12"
        sid = f"goose:{native_id}"
        dead_dir = os.path.join(self.worktrees_dir, "arch-feat")
        add_goose_session(self.goose_conn, native_id, dead_dir, archived_at="2026-11-04T12:00:00Z")

        plan = oc_revive.plan_revive(sid, goose_db_path=self.goose_db_path)
        self.assertFalse(plan["revivable"])
        self.assertEqual(plan["reason"], f"archived_session: session '{sid}' is archived")

    def test_plan_goose_refusal_directory_exists(self):
        native_id = "20261104_12"
        sid = f"goose:{native_id}"
        live_dir = os.path.join(self.worktrees_dir, "live-feat")
        os.makedirs(live_dir, exist_ok=True)
        add_goose_session(self.goose_conn, native_id, live_dir)

        plan = oc_revive.plan_revive(sid, goose_db_path=self.goose_db_path)
        self.assertFalse(plan["revivable"])
        self.assertEqual(plan["reason"], f"directory_exists: directory '{live_dir}' still exists on disk")

    def test_plan_goose_refusal_invalid_directory_shape(self):
        native_id = "20261104_12"
        sid = f"goose:{native_id}"
        bad_dir = "/tmp/random/dir"
        add_goose_session(self.goose_conn, native_id, bad_dir)

        plan = oc_revive.plan_revive(sid, goose_db_path=self.goose_db_path)
        self.assertFalse(plan["revivable"])
        self.assertTrue(plan["reason"].startswith("invalid_directory_shape"))

    def test_plan_goose_refusal_not_a_git_repo(self):
        native_id = "20261104_12"
        sid = f"goose:{native_id}"
        not_repo_wt = os.path.join(self.tmpdir.name, "not_repo", ".worktrees", "some-feat")
        add_goose_session(self.goose_conn, native_id, not_repo_wt)

        plan = oc_revive.plan_revive(sid, goose_db_path=self.goose_db_path)
        self.assertFalse(plan["revivable"])
        self.assertTrue(plan["reason"].startswith("not_a_git_repo"))

    def test_plan_goose_refusal_no_candidates(self):
        native_id = "20261104_12"
        sid = f"goose:{native_id}"
        dead_dir = os.path.join(self.worktrees_dir, "no-branch-feat")
        add_goose_session(self.goose_conn, native_id, dead_dir)

        plan = oc_revive.plan_revive(sid, goose_db_path=self.goose_db_path)
        self.assertFalse(plan["revivable"])
        self.assertTrue(plan["reason"].startswith("no_candidates"))

    def test_plan_goose_refusal_no_candidates_checked_out_elsewhere(self):
        native_id = "20261104_12"
        sid = f"goose:{native_id}"
        slug = "busy-branch"
        dead_dir = os.path.join(self.worktrees_dir, slug)
        subprocess.run(["git", "branch", slug, "main"], cwd=self.repo, check=True, capture_output=True)
        other_wt = os.path.join(self.worktrees_dir, "other_checkout")
        subprocess.run(["git", "worktree", "add", other_wt, slug], cwd=self.repo, check=True, capture_output=True)
        add_goose_session(self.goose_conn, native_id, dead_dir)

        plan = oc_revive.plan_revive(sid, goose_db_path=self.goose_db_path)
        self.assertFalse(plan["revivable"])
        self.assertTrue(plan["reason"].startswith("no_candidates"))

    def test_plan_goose_refusal_no_candidates_trunk(self):
        native_id = "20261104_12"
        sid = f"goose:{native_id}"
        dead_dir = os.path.join(self.worktrees_dir, "main")
        add_goose_session(self.goose_conn, native_id, dead_dir)

        plan = oc_revive.plan_revive(sid, goose_db_path=self.goose_db_path)
        self.assertFalse(plan["revivable"])
        self.assertTrue(plan["reason"].startswith("no_candidates"))

    def test_plan_goose_other_goose_session_at_same_path_allowed(self):
        native_id_1 = "20261104_12"
        native_id_2 = "20261104_13"
        dead_dir = os.path.join(self.worktrees_dir, "shared-feat")
        self._commit_branch("shared-feat")
        add_goose_session(self.goose_conn, native_id_1, dead_dir)
        add_goose_session(self.goose_conn, native_id_2, dead_dir)

        plan = oc_revive.plan_revive(f"goose:{native_id_1}", goose_db_path=self.goose_db_path)
        self.assertTrue(plan["revivable"])


class TestGooseApply(unittest.TestCase):
    def setUp(self):
        self.tmpdir = tempfile.TemporaryDirectory()
        self.repo = init_git_repo(os.path.join(self.tmpdir.name, "repo"))
        self.worktrees_dir = os.path.join(self.repo, ".worktrees")
        os.makedirs(self.worktrees_dir, exist_ok=True)
        self.goose_db_path = os.path.join(self.tmpdir.name, "goose_sessions.db")
        self.goose_conn = init_goose_test_db(self.goose_db_path)

    def tearDown(self):
        self.goose_conn.close()
        self.tmpdir.cleanup()

    def _commit_branch(self, branch_name: str) -> str:
        subprocess.run(["git", "branch", branch_name, "main"], cwd=self.repo, capture_output=True)
        wt = os.path.join(self.tmpdir.name, f"wt_{branch_name}_{time.time_ns()}")
        subprocess.run(["git", "worktree", "add", wt, branch_name], cwd=self.repo, check=True, capture_output=True)
        with open(os.path.join(wt, f"{branch_name}.txt"), "a") as f:
            f.write(f"content {time.time_ns()}\n")
        subprocess.run(["git", "add", "."], cwd=wt, check=True, capture_output=True)
        subprocess.run(["git", "commit", "-m", f"Commit on {branch_name}"], cwd=wt, check=True, capture_output=True)
        res = subprocess.run(["git", "rev-parse", "HEAD"], cwd=wt, check=True, capture_output=True, text=True)
        tip_sha = res.stdout.strip()
        subprocess.run(["git", "worktree", "remove", "--force", wt], cwd=self.repo, check=True, capture_output=True)
        return tip_sha

    def test_apply_goose_success(self):
        native_id = "20261104_12"
        sid = f"goose:{native_id}"
        branch = "feat-goose-apply"
        dead_dir = os.path.join(self.worktrees_dir, branch)
        tip = self._commit_branch(branch)
        add_goose_session(self.goose_conn, native_id, dead_dir)

        res = oc_revive.apply_goose_revive(
            sid=sid,
            branch=branch,
            path=dead_dir,
            action="recreate",
            expect_tip=tip,
            expect_old_dir=dead_dir,
            goose_db_path=self.goose_db_path,
        )

        self.assertTrue(res.get("ok"))
        self.assertEqual(res.get("harness"), "goose")
        self.assertEqual(res.get("path"), dead_dir)
        self.assertEqual(res.get("branch"), branch)
        self.assertEqual(res.get("tip"), tip)
        self.assertTrue(os.path.isdir(dead_dir))
        head_res = subprocess.run(
            ["git", "-C", dead_dir, "symbolic-ref", "--short", "HEAD"],
            capture_output=True,
            text=True,
            check=True,
        )
        self.assertEqual(head_res.stdout.strip(), branch)

    def test_cli_apply_goose_prints_pasteable_line(self):
        native_id = "20261104_12"
        sid = f"goose:{native_id}"
        branch = "feat-cli-apply"
        dead_dir = os.path.join(self.worktrees_dir, branch)
        tip = self._commit_branch(branch)
        add_goose_session(self.goose_conn, native_id, dead_dir)

        stdout = io.StringIO()
        stderr = io.StringIO()
        with mock.patch("sys.stdout", stdout), mock.patch("sys.stderr", stderr):
            rc = oc_revive.main([
                "apply",
                sid,
                "--branch", branch,
                "--path", dead_dir,
                "--action", "recreate",
                "--expect-tip", tip,
                "--expect-old-dir", dead_dir,
                "--goose-db", self.goose_db_path,
            ])
        self.assertEqual(rc, 0)
        self.assertIn(f"worktree recreated at {dead_dir} on {branch} @ {tip}", stdout.getvalue())
        self.assertIn("uncommitted work from before the deletion is gone", stdout.getvalue())

    def test_apply_goose_directory_mismatch_working_dir(self):
        native_id = "20261104_12"
        sid = f"goose:{native_id}"
        branch = "feat-mismatch"
        actual_dead = os.path.join(self.worktrees_dir, "actual-dead")
        other_dir = os.path.join(self.worktrees_dir, "other-dir")
        tip = self._commit_branch(branch)
        add_goose_session(self.goose_conn, native_id, actual_dead)

        with self.assertRaises(oc_revive.ReviveError) as ctx:
            oc_revive.apply_goose_revive(
                sid=sid,
                branch=branch,
                path=other_dir,
                action="recreate",
                expect_tip=tip,
                expect_old_dir=other_dir,
                goose_db_path=self.goose_db_path,
            )
        self.assertTrue(str(ctx.exception).startswith("directory-mismatch"))

    def test_apply_goose_path_mismatch_expect_old_dir(self):
        native_id = "20261104_12"
        sid = f"goose:{native_id}"
        branch = "feat-arg-mismatch"
        dir_a = os.path.join(self.worktrees_dir, "dir-a")
        dir_b = os.path.join(self.worktrees_dir, "dir-b")
        tip = self._commit_branch(branch)
        add_goose_session(self.goose_conn, native_id, dir_a)

        with self.assertRaises(oc_revive.ReviveError) as ctx:
            oc_revive.apply_goose_revive(
                sid=sid,
                branch=branch,
                path=dir_a,
                action="recreate",
                expect_tip=tip,
                expect_old_dir=dir_b,
                goose_db_path=self.goose_db_path,
            )
        self.assertTrue(str(ctx.exception).startswith("directory-mismatch"))

    def test_apply_goose_path_already_exists(self):
        native_id = "20261104_12"
        sid = f"goose:{native_id}"
        branch = "feat-exists"
        dead_dir = os.path.join(self.worktrees_dir, branch)
        os.makedirs(dead_dir, exist_ok=True)
        tip = self._commit_branch(branch)
        add_goose_session(self.goose_conn, native_id, dead_dir)

        with self.assertRaises(oc_revive.ReviveError) as ctx:
            oc_revive.apply_goose_revive(
                sid=sid,
                branch=branch,
                path=dead_dir,
                action="recreate",
                expect_tip=tip,
                expect_old_dir=dead_dir,
                goose_db_path=self.goose_db_path,
            )
        self.assertTrue(str(ctx.exception).startswith("plan-changed"))
        self.assertIn("already exists", str(ctx.exception))

    def test_apply_goose_tip_moved(self):
        native_id = "20261104_12"
        sid = f"goose:{native_id}"
        branch = "feat-tip-moved"
        dead_dir = os.path.join(self.worktrees_dir, branch)
        tip = self._commit_branch(branch)
        add_goose_session(self.goose_conn, native_id, dead_dir)

        wrong_tip = "0" * 40
        with self.assertRaises(oc_revive.ReviveError) as ctx:
            oc_revive.apply_goose_revive(
                sid=sid,
                branch=branch,
                path=dead_dir,
                action="recreate",
                expect_tip=wrong_tip,
                expect_old_dir=dead_dir,
                goose_db_path=self.goose_db_path,
            )
        self.assertTrue(str(ctx.exception).startswith("plan-changed"))
        self.assertIn("tip moved", str(ctx.exception))

    def test_apply_goose_branch_checked_out_in_live_worktree(self):
        native_id = "20261104_12"
        sid = f"goose:{native_id}"
        branch = "feat-live-wt"
        dead_dir = os.path.join(self.worktrees_dir, branch)
        tip = self._commit_branch(branch)
        other_wt = os.path.join(self.worktrees_dir, "other-checkout")
        subprocess.run(["git", "worktree", "add", other_wt, branch], cwd=self.repo, check=True, capture_output=True)
        add_goose_session(self.goose_conn, native_id, dead_dir)

        with self.assertRaises(oc_revive.ReviveError) as ctx:
            oc_revive.apply_goose_revive(
                sid=sid,
                branch=branch,
                path=dead_dir,
                action="recreate",
                expect_tip=tip,
                expect_old_dir=dead_dir,
                goose_db_path=self.goose_db_path,
            )
        self.assertTrue(str(ctx.exception).startswith("branch-checked-out"))

    def test_apply_goose_prunes_stale_worktree_entry(self):
        native_id = "20261104_12"
        sid = f"goose:{native_id}"
        branch = "feat-prune-stale"
        dead_dir = os.path.join(self.worktrees_dir, branch)
        subprocess.run(["git", "branch", branch, "main"], cwd=self.repo, check=True, capture_output=True)
        subprocess.run(["git", "worktree", "add", dead_dir, branch], cwd=self.repo, check=True, capture_output=True)
        res = subprocess.run(["git", "rev-parse", "HEAD"], cwd=dead_dir, check=True, capture_output=True, text=True)
        tip = res.stdout.strip()
        import shutil
        shutil.rmtree(dead_dir)
        add_goose_session(self.goose_conn, native_id, dead_dir)

        entries = oc_revive.get_worktree_entries(self.repo)
        prunable_paths = [e.get("path") for e in entries if e.get("prunable")]
        self.assertIn(dead_dir, prunable_paths)

        res = oc_revive.apply_goose_revive(
            sid=sid,
            branch=branch,
            path=dead_dir,
            action="recreate",
            expect_tip=tip,
            expect_old_dir=dead_dir,
            goose_db_path=self.goose_db_path,
        )
        self.assertTrue(res.get("ok"))
        self.assertTrue(os.path.isdir(dead_dir))

    def test_apply_goose_failing_post_checkout_hook(self):
        native_id = "20261104_12"
        sid = f"goose:{native_id}"
        branch = "feat-hook-fail"
        dead_dir = os.path.join(self.worktrees_dir, branch)
        tip = self._commit_branch(branch)
        add_goose_session(self.goose_conn, native_id, dead_dir)

        hooks_dir = os.path.join(self.repo, ".git", "hooks")
        os.makedirs(hooks_dir, exist_ok=True)
        hook_path = os.path.join(hooks_dir, "post-checkout")
        with open(hook_path, "w") as f:
            f.write("#!/bin/sh\nexit 1\n")
        os.chmod(hook_path, 0o755)

        res = oc_revive.apply_goose_revive(
            sid=sid,
            branch=branch,
            path=dead_dir,
            action="recreate",
            expect_tip=tip,
            expect_old_dir=dead_dir,
            goose_db_path=self.goose_db_path,
        )
        self.assertTrue(res.get("ok"))
        self.assertTrue(os.path.isdir(dead_dir))

    def test_cli_apply_goose_action_add_rejected(self):
        stdout = io.StringIO()
        stderr = io.StringIO()
        with mock.patch("sys.stdout", stdout), mock.patch("sys.stderr", stderr):
            rc = oc_revive.main([
                "apply",
                "goose:20261104_12",
                "--branch", "feat-add",
                "--path", "/tmp/p",
                "--action", "add",
                "--expect-tip", "1234567",
                "--expect-old-dir", "/tmp/old",
            ])
        self.assertEqual(rc, 2)
        self.assertIn("Error: --action recreate is required for goose sessions", stderr.getvalue())

    def test_cli_resume_goose_rejected(self):
        stdout = io.StringIO()
        stderr = io.StringIO()
        with mock.patch("sys.stdout", stdout), mock.patch("sys.stderr", stderr):
            rc = oc_revive.main([
                "resume",
                "goose:20261104_12",
                "--branch", "feat-resume",
                "--path", "/tmp/p",
                "--expect-tip", "1234567",
                "--expect-old-dir", "/tmp/old",
            ])
        self.assertEqual(rc, 2)
        self.assertIn("Error: session 'goose:20261104_12' is a goose session; goose revives have nothing to resume", stderr.getvalue())

    def test_cli_interactive_goose_applies(self):
        native_id = "20261104_12"
        sid = f"goose:{native_id}"
        branch = "feat-interactive"
        dead_dir = os.path.join(self.worktrees_dir, branch)
        tip = self._commit_branch(branch)
        add_goose_session(self.goose_conn, native_id, dead_dir)

        stdout = io.StringIO()
        with mock.patch("builtins.input", return_value="y"), mock.patch("sys.stdout", stdout):
            rc = oc_revive.main([sid, "--goose-db", self.goose_db_path])
        self.assertEqual(rc, 0)
        self.assertIn(f"worktree recreated at {dead_dir}", stdout.getvalue())
        self.assertTrue(os.path.isdir(dead_dir))

    def test_cli_apply_honours_goose_db_flag(self):
        custom_goose_db = os.path.join(self.tmpdir.name, "flag_goose.db")
        g_conn = init_goose_test_db(custom_goose_db)
        native_id = "20261104_99"
        sid = f"goose:{native_id}"
        branch = "feat-goose-flag"
        dead_dir = os.path.join(self.worktrees_dir, branch)
        tip = self._commit_branch(branch)
        add_goose_session(g_conn, native_id, dead_dir)
        g_conn.close()

        stdout = io.StringIO()
        with mock.patch("sys.stdout", stdout):
            rc = oc_revive.main([
                "apply",
                sid,
                "--branch", branch,
                "--path", dead_dir,
                "--action", "recreate",
                "--expect-tip", tip,
                "--expect-old-dir", dead_dir,
                "--goose-db", custom_goose_db,
            ])
        self.assertEqual(rc, 0)
        self.assertTrue(os.path.isdir(dead_dir))

    def test_apply_goose_toctou_path_appeared(self):
        native_id = "20261104_12"
        sid = f"goose:{native_id}"
        branch = "feat-toctou"
        dead_dir = os.path.join(self.worktrees_dir, branch)
        tip = self._commit_branch(branch)
        add_goose_session(self.goose_conn, native_id, dead_dir)

        real_exists = os.path.lexists

        def fake_exists(path):
            if path == dead_dir:
                return True
            return real_exists(path)

        with mock.patch("os.path.lexists", side_effect=fake_exists):
            with self.assertRaises(oc_revive.ReviveError) as ctx:
                oc_revive.apply_goose_revive(
                    sid=sid,
                    branch=branch,
                    path=dead_dir,
                    action="recreate",
                    expect_tip=tip,
                    expect_old_dir=dead_dir,
                    goose_db_path=self.goose_db_path,
                )
        self.assertTrue(str(ctx.exception).startswith("plan-changed"))
        self.assertIn("already exists", str(ctx.exception))

    def test_apply_goose_failed_add_foreign_worktree_survives(self):
        native_id = "20261104_12"
        sid = f"goose:{native_id}"
        branch = "feat-target"
        other_branch = "feat-foreign"
        dead_dir = os.path.join(self.worktrees_dir, branch)
        tip = self._commit_branch(branch)
        other_tip = self._commit_branch(other_branch)
        add_goose_session(self.goose_conn, native_id, dead_dir)

        # A concurrent work command registered a worktree at dead_dir on another branch
        original_run = subprocess.run
        def fake_run(cmd, *args, **kwargs):
            if isinstance(cmd, list) and len(cmd) >= 5 and cmd[:4] == ["git", "-C", self.repo, "worktree"] and cmd[4] == "add":
                # Create foreign worktree on other_branch
                original_run(["git", "-C", self.repo, "worktree", "add", dead_dir, other_branch], check=True, capture_output=True)
                with open(os.path.join(dead_dir, "sentinel.txt"), "w") as f:
                    f.write("sentinel data")
            return original_run(cmd, *args, **kwargs)

        with mock.patch("subprocess.run", side_effect=fake_run):
            with self.assertRaises(oc_revive.ReviveError) as ctx:
                oc_revive.apply_goose_revive(
                    sid=sid,
                    branch=branch,
                    path=dead_dir,
                    action="recreate",
                    expect_tip=tip,
                    expect_old_dir=dead_dir,
                    goose_db_path=self.goose_db_path,
                )
        err = str(ctx.exception)
        self.assertTrue(err.startswith("plan-changed: git worktree add failed (exit "), f"unexpected err: {err}")
        self.assertIn(f"; nothing was removed. Inspect {dead_dir} by hand.", err)
        # Foreign worktree and its contents survived untouched
        self.assertTrue(os.path.exists(os.path.join(dead_dir, "sentinel.txt")))
        entries = oc_revive.get_worktree_entries(self.repo)
        foreign_entries = [e for e in entries if e.get("path") == dead_dir]
        self.assertEqual(len(foreign_entries), 1)
        self.assertEqual(foreign_entries[0].get("branch"), other_branch)

    def test_cli_apply_goose_db_unreadable_exits_1(self):
        native_id = "20261104_12"
        sid = f"goose:{native_id}"
        branch = "feat-db-unreadable"
        dead_dir = os.path.join(self.worktrees_dir, branch)
        tip = self._commit_branch(branch)
        add_goose_session(self.goose_conn, native_id, dead_dir)

        self.goose_conn.close()
        with open(self.goose_db_path, "wb") as f:
            f.write(b"CORRUPT NOT SQLITE FILE")

        stderr = io.StringIO()
        with mock.patch("sys.stderr", stderr):
            rc = oc_revive.main([
                "apply",
                sid,
                "--branch", branch,
                "--path", dead_dir,
                "--action", "recreate",
                "--expect-tip", tip,
                "--expect-old-dir", dead_dir,
                "--goose-db", self.goose_db_path,
            ])
        self.assertEqual(rc, 1)
        self.assertIn("Error opening database:", stderr.getvalue())

    def test_cli_apply_non_goose_rejected(self):
        stdout = io.StringIO()
        stderr = io.StringIO()
        with mock.patch("sys.stdout", stdout), mock.patch("sys.stderr", stderr):
            rc = oc_revive.main([
                "apply",
                "ses_not_goose",
                "--branch", "feat-recreate",
                "--path", "/tmp/p",
                "--action", "recreate",
                "--expect-tip", "1234567",
                "--expect-old-dir", "/tmp/old",
            ])
        self.assertEqual(rc, 2)
        self.assertIn("Error: session 'ses_not_goose' is not a valid goose session id", stderr.getvalue())


class TestCLI(unittest.TestCase):
    def setUp(self):
        self.tmpdir = tempfile.TemporaryDirectory()
        self.repo = init_git_repo(os.path.join(self.tmpdir.name, "repo"))
        self.worktrees_dir = os.path.join(self.repo, ".worktrees")
        os.makedirs(self.worktrees_dir, exist_ok=True)
        self.goose_db_path = os.path.join(self.tmpdir.name, "goose_sessions.db")
        self.goose_conn = init_goose_test_db(self.goose_db_path)

    def tearDown(self):
        self.goose_conn.close()
        self.tmpdir.cleanup()

    def _commit_branch(self, branch_name: str) -> str:
        subprocess.run(["git", "branch", branch_name, "main"], cwd=self.repo, capture_output=True)
        wt = os.path.join(self.tmpdir.name, f"wt_{branch_name}")
        subprocess.run(["git", "worktree", "add", wt, branch_name], cwd=self.repo, check=True, capture_output=True)
        with open(os.path.join(wt, f"{branch_name}.txt"), "w") as f:
            f.write(f"content\n")
        subprocess.run(["git", "add", "."], cwd=wt, check=True, capture_output=True)
        subprocess.run(["git", "commit", "-m", f"Commit on {branch_name}"], cwd=wt, check=True, capture_output=True)
        res = subprocess.run(["git", "rev-parse", "HEAD"], cwd=wt, check=True, capture_output=True, text=True)
        tip_sha = res.stdout.strip()
        subprocess.run(["git", "worktree", "remove", "--force", wt], cwd=self.repo, check=True, capture_output=True)
        return tip_sha

    def test_cli_plan_json_output(self):
        native_id = "20261104_12"
        sid = f"goose:{native_id}"
        slug = "cli-plan-test"
        dead_dir = os.path.join(self.worktrees_dir, slug)
        tip = self._commit_branch(slug)
        add_goose_session(self.goose_conn, native_id, dead_dir)

        stdout = io.StringIO()
        with mock.patch("sys.stdout", stdout):
            rc = oc_revive.main(["plan", sid, "--goose-db", self.goose_db_path])
        self.assertEqual(rc, 0)
        parsed = json.loads(stdout.getvalue())
        self.assertTrue(parsed["revivable"])
        self.assertEqual(parsed["harness"], "goose")
        self.assertEqual(parsed["sid"], sid)
        self.assertEqual(parsed["dead_dir"], dead_dir)
        self.assertEqual(len(parsed["candidates"]), 1)
        self.assertEqual(parsed["candidates"][0]["action"], "recreate")
        self.assertEqual(parsed["candidates"][0]["path"], dead_dir)

    def test_cli_plan_goose_db_flag(self):
        goose_db_path = os.path.join(self.tmpdir.name, "custom_goose.db")
        g_conn = init_goose_test_db(goose_db_path)
        native_id = "20261104_55"
        sid = f"goose:{native_id}"
        dead_dir = os.path.join(self.worktrees_dir, "cli-goose-feat")
        self._commit_branch("cli-goose-feat")
        add_goose_session(g_conn, native_id, dead_dir)
        g_conn.close()

        stdout = io.StringIO()
        with mock.patch("sys.stdout", stdout):
            rc = oc_revive.main(["plan", sid, "--goose-db", goose_db_path])
        self.assertEqual(rc, 0)
        parsed = json.loads(stdout.getvalue())
        self.assertTrue(parsed["revivable"])
        self.assertEqual(parsed["harness"], "goose")
        self.assertEqual(parsed["sid"], sid)
        self.assertEqual(parsed["candidates"][0]["action"], "recreate")

    def test_cli_plan_unopenable_db_exits_2(self):
        native_id = "20261104_12"
        sid = f"goose:{native_id}"
        self.goose_conn.close()
        with open(self.goose_db_path, "wb") as f:
            f.write(b"CORRUPT NOT SQLITE")

        stderr = io.StringIO()
        with mock.patch("sys.stderr", stderr):
            rc = oc_revive.main(["plan", sid, "--goose-db", self.goose_db_path])
        self.assertEqual(rc, 2)
        self.assertIn("Error opening database:", stderr.getvalue())

    def test_cli_plan_unrevivable_exits_0(self):
        sid = "goose:20261104_99"
        stdout = io.StringIO()
        with mock.patch("sys.stdout", stdout):
            rc = oc_revive.main([sid, "--goose-db", self.goose_db_path])
        self.assertEqual(rc, 0)
        self.assertIn("cannot be revived", stdout.getvalue())

    def test_cli_plan_non_goose_session_rejected(self):
        stdout = io.StringIO()
        with mock.patch("sys.stdout", stdout):
            rc = oc_revive.main(["plan", "ses_old_opencode", "--goose-db", self.goose_db_path])
        self.assertEqual(rc, 0)
        parsed = json.loads(stdout.getvalue())
        self.assertFalse(parsed["revivable"])
        self.assertIn("not a valid goose session id", parsed["reason"])

    def test_cli_plan_called_process_error_is_reported_not_raised(self):
        native_id = "20261104_12"
        sid = f"goose:{native_id}"
        add_goose_session(self.goose_conn, native_id, os.path.join(self.worktrees_dir, "x"))

        with mock.patch(
            "subprocess.run",
            side_effect=subprocess.CalledProcessError(returncode=128, cmd=["git"], output="", stderr="git error"),
        ):
            stderr = io.StringIO()
            with mock.patch("sys.stderr", stderr):
                rc = oc_revive.main(["plan", sid, "--goose-db", self.goose_db_path])
            self.assertEqual(rc, 2)
            self.assertIn("Error:", stderr.getvalue())

    def test_cli_interactive_declined(self):
        native_id = "20261104_12"
        sid = f"goose:{native_id}"
        slug = "declined-feat"
        dead_dir = os.path.join(self.worktrees_dir, slug)
        self._commit_branch(slug)
        add_goose_session(self.goose_conn, native_id, dead_dir)

        stdout = io.StringIO()
        with mock.patch("builtins.input", return_value="n"), mock.patch("sys.stdout", stdout):
            rc = oc_revive.main([sid, "--goose-db", self.goose_db_path])
        self.assertEqual(rc, 0)
        self.assertIn("Aborted.", stdout.getvalue())


class TestSafetyGuards(unittest.TestCase):
    def test_no_direct_serve_addresses(self):
        src_path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "oc_revive.py")
        with open(src_path, "r", encoding="utf-8") as f:
            src = f.read()

        forbidden_pattern = re.compile(r"127\.0\.0\.1:409[6-9]|localhost:409[6-9]")
        self.assertIsNone(
            forbidden_pattern.search(src),
            "Shipped code must not address individual serves (127.0.0.1:4096-4099)",
        )

    def test_repo_lock_timeout(self):
        tmpdir = tempfile.TemporaryDirectory()
        repo = init_git_repo(os.path.join(tmpdir.name, "repo"))
        git_common = oc_revive.get_git_common_dir(repo)
        lock_path = os.path.join(git_common, "oc-revive.lock")

        # Hold the lock externally
        fd = os.open(lock_path, os.O_CREAT | os.O_RDWR)
        import fcntl
        fcntl.flock(fd, fcntl.LOCK_EX)

        try:
            with mock.patch.dict(os.environ, {"OC_REVIVE_LOCK_TIMEOUT_SECONDS": "0.1"}):
                with self.assertRaises(oc_revive.ReviveError) as ctx:
                    with oc_revive.repo_lock(repo):
                        pass
                self.assertIn("Timed out waiting for lock", str(ctx.exception))
        finally:
            fcntl.flock(fd, fcntl.LOCK_UN)
            os.close(fd)
            tmpdir.cleanup()


if __name__ == "__main__":
    unittest.main()
