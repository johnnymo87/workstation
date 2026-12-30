#!/usr/bin/env python3
"""Hermetic tests for turn-cut-notice: a fake `honk` on disk and a fake pigeon (no sockets)."""

import io
import json
import os
import stat
import sys
import tempfile
import unittest
from unittest import mock

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import turn_cut_notice as tcn  # noqa: E402

NOW = 1_795_500_000  # seconds


class FakePigeon(tcn.Pigeon):
    def __init__(self, sessions=None, fail_sessions=False, fail_to=()):
        super().__init__("http://pigeon.invalid", None)
        self.sessions = sessions or []
        self.fail_sessions = fail_sessions
        self.fail_to = set(fail_to)
        self.sent = []

    def _req(self, method, path, body=None):
        if path == "/sessions":
            if self.fail_sessions:
                raise OSError("connection refused")
            return 200, {"ok": True, "sessions": self.sessions}
        if path == "/swarm/send":
            if body["to"] in self.fail_to:
                return 409, {"error": "nope"}
            self.sent.append(body)
            return 202, {"accepted": True, "msg_id": f"msg_{len(self.sent)}"}
        raise AssertionError(path)


def goose_row(native, gse, kind="goose-acp"):
    return {"session_id": gse, "backend_session_id": native, "backend_kind": kind}


class Notify(unittest.TestCase):
    def test_goose_session_mapped_to_pigeon_id(self):
        snap = {"harness": "goose", "taken_at": NOW,
                "sessions": [{"native_id": "20261124_2", "title": "w", "pending_requests": 1}]}
        p = FakePigeon(sessions=[goose_row("20261124_2", "gse_x"),
                                 {"session_id": "ses_y", "backend_session_id": "20261124_2",
                                  "backend_kind": "opencode-plugin-direct"}])
        with mock.patch("sys.stderr", io.StringIO()):
            self.assertEqual(tcn.notify([snap], p, 30), 0)
        self.assertEqual([b["to"] for b in p.sent], ["gse_x"])
        self.assertIn("goose-serve", p.sent[0]["payload"])
        self.assertIn("permission or input request", p.sent[0]["payload"])

    def test_unknown_goose_session_is_skipped_not_failed(self):
        snap = {"harness": "goose", "taken_at": NOW, "sessions": [{"native_id": "20261124_9"}]}
        p = FakePigeon(sessions=[])
        err = io.StringIO()
        with mock.patch("sys.stderr", err):
            self.assertEqual(tcn.notify([snap], p, 30), 0)
        self.assertEqual(p.sent, [])
        self.assertIn("pigeon does not know", err.getvalue())

    def test_send_failure_is_reported_and_others_still_go(self):
        snap = {"harness": "goose", "taken_at": NOW, "sessions": [
            {"native_id": "g1", "title": "w1"},
            {"native_id": "g2", "title": "w2"},
        ]}
        p = FakePigeon(sessions=[goose_row("g1", "gse_1"), goose_row("g2", "gse_2")], fail_to={"gse_1"})
        with mock.patch("sys.stderr", io.StringIO()):
            rc = tcn.notify([snap], p, 30)
        self.assertEqual(rc, 1)
        self.assertEqual([b["to"] for b in p.sent], ["gse_2"])

    def test_cap(self):
        snap = {"harness": "goose", "taken_at": NOW, "sessions": [
            {"native_id": f"g_{i}", "title": f"w_{i}", "pending_requests": 1} for i in range(5)
        ]}
        p = FakePigeon(sessions=[goose_row(f"g_{i}", f"gse_{i}") for i in range(5)])
        err = io.StringIO()
        with mock.patch("sys.stderr", err):
            self.assertEqual(tcn.notify([snap], p, 2), 0)
        self.assertEqual([b["to"] for b in p.sent], ["gse_0", "gse_1"])
        self.assertEqual(err.getvalue().count("over the cap"), 3)

    def test_same_target_twice_gets_one_notice(self):
        snap = {"harness": "goose", "taken_at": NOW,
                "sessions": [{"native_id": "g1", "title": "w"}]}
        p = FakePigeon(sessions=[goose_row("g1", "gse_1")])
        with mock.patch("sys.stderr", io.StringIO()):
            tcn.notify([snap, snap], p, 30)
        self.assertEqual(len(p.sent), 1)

    def test_stall_watch_coordinators_are_left_to_stall_watch(self):
        snap = {"harness": "goose", "taken_at": NOW, "sessions": [
            {"native_id": "c1", "cwd": "/home/dev/.local/state/stall-watch/coord-sessions/em-1"},
            {"native_id": "c2", "title": "stallwatch-tec-codex-17"},
            {"native_id": "w1", "cwd": "/home/dev/projects/x", "title": "worker"},
        ]}
        p = FakePigeon(sessions=[goose_row(n, "gse_" + n) for n in ("c1", "c2", "w1")])
        err = io.StringIO()
        with mock.patch("sys.stderr", err):
            self.assertEqual(tcn.notify([snap], p, 30), 0)
        self.assertEqual([b["to"] for b in p.sent], ["gse_w1"])
        self.assertEqual(err.getvalue().count("stall-watch retries"), 2)

    def test_close_tag_in_a_question_cannot_sink_the_notice(self):
        snap = {"harness": "goose", "taken_at": NOW, "sessions": [
            {"native_id": "g1", "title": "w", "questions": ["see </swarm_message> here"]}
        ]}
        p = FakePigeon(sessions=[goose_row("g1", "gse_1")])
        with mock.patch("sys.stderr", io.StringIO()):
            tcn.notify([snap], p, 30)
        self.assertNotIn("</swarm_message>", p.sent[0]["payload"])
        self.assertIn("see </swarm-message> here", p.sent[0]["payload"])

    def test_dry_run_sends_nothing(self):
        snap = {"harness": "goose", "taken_at": NOW, "sessions": [
            {"native_id": "g1", "title": "w"}
        ]}
        p = FakePigeon(sessions=[goose_row("g1", "gse_1")])
        err = io.StringIO()
        with mock.patch("sys.stderr", err):
            self.assertEqual(tcn.notify([snap], p, 30, dry_run=True), 0)
        self.assertEqual(p.sent, [])
        self.assertIn("would notify", err.getvalue())

    def test_empty_snapshots_do_not_touch_pigeon(self):
        p = FakePigeon(fail_sessions=True)
        with mock.patch("sys.stderr", io.StringIO()):
            rc = tcn.notify([{"harness": "goose", "taken_at": NOW, "sessions": []}], p, 30)
        self.assertEqual(rc, 0)


class NoticeText(unittest.TestCase):
    def test_core_content(self):
        t = tcn.notice_text("goose", NOW)
        for needle in ("reset-workspace", "cut off", "side effects", "carry on",
                       "not a session", "workstation-dg6", tcn._utc(NOW)):
            self.assertIn(needle, t)
        self.assertNotIn("ask it again", t)

    def test_question_wins_over_pending_request(self):
        t = tcn.notice_text("goose", NOW, questions=["Q1"], pending_requests=2)
        self.assertIn("  - Q1", t)
        self.assertIn("ask it again", t)
        self.assertNotIn("permission or input request", t)


class PigeonHttp(unittest.TestCase):
    def test_send_shape_and_bearer_token(self):
        with tempfile.NamedTemporaryFile("w", delete=False) as f:
            f.write("tok123\n")
        captured = {}

        class Resp(io.BytesIO):
            status = 202

            def __enter__(self):
                return self

            def __exit__(self, *a):
                return False

        def fake_urlopen(req, timeout):
            captured["url"] = req.full_url
            captured["auth"] = req.get_header("Authorization")
            captured["body"] = json.loads(req.data)
            captured["timeout"] = timeout
            return Resp(b'{"accepted": true, "msg_id": "msg_1"}')

        try:
            p = tcn.Pigeon("http://127.0.0.1:4731/", f.name)
            with mock.patch("urllib.request.urlopen", fake_urlopen):
                self.assertEqual(p.send("gse_x", "hello"), "msg_1")
        finally:
            os.unlink(f.name)
        self.assertEqual(captured["url"], "http://127.0.0.1:4731/swarm/send")
        self.assertEqual(captured["auth"], "Bearer tok123")
        self.assertEqual(captured["body"]["from"], "reset-workspace")
        self.assertEqual(captured["body"]["payload"], "hello")
        self.assertLessEqual(captured["timeout"], 10)

    def test_missing_token_file_sends_no_auth(self):
        p = tcn.Pigeon("http://x", "/nonexistent/token")
        self.assertIsNone(p.token)


class GooseSnapshot(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()

    def tearDown(self):
        self.tmp.cleanup()

    def fake_honk(self, body, rc=0):
        path = os.path.join(self.tmp.name, "honk")
        with open(path, "w") as f:
            f.write("#!/bin/sh\n")
            f.write('[ "$1 $2" = "list --json" ] || exit 9\n')
            f.write(f"cat <<'EOF'\n{body}\nEOF\nexit {rc}\n")
        os.chmod(path, 0o755)
        return path

    def test_running_sessions_only(self):
        rows = [
            {"sessionId": "20261124_2", "running": True, "title": "w", "cwd": "/w",
             "pendingRequests": 0, "lastMessageAt": "2026-11-24T09:00:00Z"},
            {"sessionId": "20261124_3", "running": True, "lastMessageAt": "2026-11-24T09:05:00Z"},
            {"sessionId": "20261124_1", "running": False},
            {"running": True},
        ]
        s = tcn.snapshot_goose(self.fake_honk(json.dumps(rows)), now_s=NOW)
        self.assertEqual([e["native_id"] for e in s["sessions"]], ["20261124_3", "20261124_2"])
        self.assertEqual(s["harness"], "goose")

    def test_honk_failure_raises(self):
        with self.assertRaises(RuntimeError):
            tcn.snapshot_goose(self.fake_honk("boom", rc=3), now_s=NOW)

    def test_cli_failure_is_exit_1_not_a_crash(self):
        out = os.path.join(self.tmp.name, "g.json")
        with mock.patch("sys.stderr", io.StringIO()) as err:
            rc = tcn.main(["snapshot-goose", "--honk", "/nonexistent/honk", "--out", out])
        self.assertEqual(rc, 1)
        self.assertIn("WARNING", err.getvalue())
        self.assertFalse(os.path.exists(out))


def cut_row(sid, at, title="w", cwd="/w", running=False, message=None, kind="interrupted"):
    return {"sessionId": sid, "title": title, "cwd": cwd, "running": running,
            "lastError": {"kind": kind, "message": message or tcn.CUT_MESSAGE, "at": at}}


def plain_row(sid, title="w", cwd="/w", running=False):
    return {"sessionId": sid, "title": title, "cwd": cwd, "running": running, "lastError": None}


def journal_line(sid, at, cursor, message=None, kind="interrupted"):
    fields = {"message": f"Session {sid}: turn failed (kind={kind} ...): x", "sid": sid,
              "kind": kind, "error_message": message or tcn.CUT_MESSAGE}
    return json.dumps({"__CURSOR": cursor, "__REALTIME_TIMESTAMP": str(at * 1_000_000),
                       "MESSAGE": json.dumps({"level": "WARN", "fields": fields})})


class ResumeGoose(unittest.TestCase):
    """workstation-6w7i.16: resume turns cut by ANY goose-serve restart."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.state = os.path.join(self.tmp.name, "gtr", "state.json")

    def tearDown(self):
        self.tmp.cleanup()

    def run_(self, rows, pigeon, now=NOW + 60, max_n=30, dry=False, cuts=None, alert=None):
        if cuts is None:
            cuts = tcn.cut_turns_from_list(rows)
        err = io.StringIO()
        with mock.patch("sys.stderr", err):
            rc = tcn.resume_goose(cuts, rows, pigeon, self.state, max_n, dry, now_s=now,
                                  alert_cmd=alert)
        return rc, err.getvalue()

    def test_cut_turn_gets_a_resume_notice(self):
        p = FakePigeon(sessions=[goose_row("g1", "gse_1")])
        rc, _ = self.run_([cut_row("g1", NOW)], p)
        self.assertEqual(rc, 0)
        self.assertEqual(len(p.sent), 1)
        b = p.sent[0]
        self.assertEqual((b["from"], b["to"], b["kind"]), ("goose-turn-resume", "gse_1", "goose.turn_cut"))
        self.assertIn("goose-serve restarted", b["payload"])
        self.assertIn("carry on with the task", b["payload"])
        self.assertIn("state of the world", b["payload"])
        self.assertNotIn("reset-workspace (the workspace reset", b["payload"])

    def test_only_once_per_cut(self):
        p = FakePigeon(sessions=[goose_row("g1", "gse_1")])
        self.run_([cut_row("g1", NOW)], p)
        self.run_([cut_row("g1", NOW)], p, now=NOW + 120)
        self.assertEqual(len(p.sent), 1)

    def test_a_later_cut_of_the_same_session_is_told_again(self):
        p = FakePigeon(sessions=[goose_row("g1", "gse_1")])
        self.run_([cut_row("g1", NOW)], p)
        self.run_([cut_row("g1", NOW + 600)], p, now=NOW + 660)
        self.assertEqual(len(p.sent), 2)

    def test_running_again_is_still_resumed(self):
        # pigeon starts a queued message within a second of the cut; the earlier
        # task was still never resumed.
        p = FakePigeon(sessions=[goose_row("g1", "gse_1")])
        self.run_([cut_row("g1", NOW, running=True)], p)
        self.assertEqual(len(p.sent), 1)

    def test_cut_erased_from_honk_list_is_caught_from_the_journal(self):
        # The intervening turn ended cleanly and cleared lastError.
        p = FakePigeon(sessions=[goose_row("g1", "gse_1")])
        cuts, cursor = tcn.parse_honkd_journal([
            journal_line("g1", NOW, "c1"),
            journal_line("g2", NOW, "c2", message="honkd could not tell whether goose got the prompt"),
            json.dumps({"__CURSOR": "c3", "MESSAGE": "unrelated"}),
            "not json",
        ])
        self.assertEqual(cuts, [{"native_id": "g1", "at": NOW}])
        self.assertEqual(cursor, "c3")
        self.run_([plain_row("g1")], p, cuts=cuts)
        self.assertEqual(len(p.sent), 1)

    def test_journal_and_list_sightings_of_one_cut_send_one_notice(self):
        p = FakePigeon(sessions=[goose_row("g1", "gse_1")])
        rows = [cut_row("g1", NOW)]
        cuts = tcn.cut_turns_from_list(rows) + [{"native_id": "g1", "at": NOW + 1}]
        self.run_(rows, p, cuts=cuts)
        self.run_(rows, p, cuts=cuts, now=NOW + 120)
        self.assertEqual(len(p.sent), 1)

    def test_loop_guard_holds_alerts_once_and_releases(self):
        p = FakePigeon(sessions=[goose_row("g1", "gse_1")])
        alerts = os.path.join(self.tmp.name, "alerts")
        alert = os.path.join(self.tmp.name, "alert.sh")
        with open(alert, "w") as f:
            f.write(f'#!/bin/sh\necho "$2" >> {alerts}\n')
        os.chmod(alert, 0o755)
        for i in range(4):
            self.run_([cut_row("g1", NOW + i * 600)], p, now=NOW + i * 600 + 60, alert=alert)
        self.assertEqual(len(p.sent), tcn.RESUME_CAP)
        _, err = self.run_([cut_row("g1", NOW + 1800)], p, now=NOW + 1900, alert=alert)
        with open(alerts) as f:
            self.assertEqual(f.read().split(), ["resume-cap:g1"], "alerted once")
        later = NOW + tcn.RESUME_CAP_WINDOW_S + 1000
        self.run_([plain_row("g1")], p, now=later, cuts=[], alert=alert)
        self.assertEqual(len(p.sent), tcn.RESUME_CAP + 1, "held cut goes out once the window opens")

    def test_pacing_keeps_the_rest_pending_oldest_first(self):
        sids = [f"g{i}" for i in range(5)]
        p = FakePigeon(sessions=[goose_row(s, "gse_" + s) for s in sids])
        rows = [cut_row(s, NOW + i) for i, s in enumerate(sids)]
        _, err = self.run_(rows, p, max_n=2)
        self.assertEqual([b["to"] for b in p.sent], ["gse_g0", "gse_g1"])
        self.assertIn("3 pending", err)
        self.run_([plain_row(s) for s in sids], p, max_n=2, cuts=[], now=NOW + 120)
        self.assertEqual([b["to"] for b in p.sent][2:], ["gse_g2", "gse_g3"])

    def test_other_errors_and_delivery_unknown_are_ignored(self):
        p = FakePigeon(sessions=[goose_row(s, "gse_" + s) for s in ("a", "c", "d")])
        rows = [
            cut_row("a", NOW, kind="network", message="connection reset"),
            cut_row("c", NOW, message="honkd could not tell whether goose got the prompt"),
            plain_row("d"),
        ]
        self.run_(rows, p)
        self.assertEqual(p.sent, [])

    def test_stall_watch_coordinator_skipped_once_quietly(self):
        p = FakePigeon(sessions=[goose_row("g1", "gse_1")])
        row = cut_row("g1", NOW, cwd="/home/dev/.local/state/stall-watch/coord-sessions/x")
        _, err1 = self.run_([row], p)
        _, err2 = self.run_([row], p, now=NOW + 120)
        self.assertEqual(p.sent, [])
        self.assertIn("stall-watch coordinator", err1)
        self.assertEqual(err2, "")

    def test_unroutable_skipped_quietly_next_time(self):
        p = FakePigeon(sessions=[])
        _, err1 = self.run_([cut_row("g1", NOW)], p)
        _, err2 = self.run_([cut_row("g1", NOW)], p, now=NOW + 120)
        self.assertIn("pigeon does not know", err1)
        self.assertEqual(err2, "")

    def test_send_failure_is_retried_next_run(self):
        p = FakePigeon(sessions=[goose_row("g1", "gse_1")], fail_to={"gse_1"})
        rc, _ = self.run_([cut_row("g1", NOW)], p)
        self.assertEqual(rc, 1)
        p.fail_to = set()
        rc, _ = self.run_([plain_row("g1")], p, now=NOW + 120, cuts=[])
        self.assertEqual(rc, 0)
        self.assertEqual(len(p.sent), 1, "a cut seen once is kept pending")

    def test_pigeon_down_is_retried(self):
        p = FakePigeon(fail_sessions=True)
        rc, _ = self.run_([cut_row("g1", NOW)], p)
        self.assertEqual(rc, 1)
        p.fail_sessions = False
        p.sessions = [goose_row("g1", "gse_1")]
        self.run_([cut_row("g1", NOW)], p, now=NOW + 120)
        self.assertEqual(len(p.sent), 1)

    def test_reset_workspace_notice_suppresses_the_resumer(self):
        snap = {"harness": "goose", "taken_at": NOW - 30,
                "sessions": [{"native_id": "g1", "title": "w"}]}
        p = FakePigeon(sessions=[goose_row("g1", "gse_1")])
        with mock.patch("sys.stderr", io.StringIO()), mock.patch("time.time", return_value=NOW + 30):
            tcn.notify([snap], p, 30, resume_state=self.state)
        self.assertEqual(len(p.sent), 1)
        self.run_([cut_row("g1", NOW)], p, now=NOW + 90)
        self.assertEqual(len(p.sent), 1, "the reset already told it")

    def test_dry_run_sends_and_records_nothing(self):
        p = FakePigeon(sessions=[goose_row("g1", "gse_1")])
        self.run_([cut_row("g1", NOW)], p, dry=True)
        self.assertEqual(p.sent, [])
        self.assertFalse(os.path.exists(self.state))

    def test_cli_skips_while_reset_lock_held(self):
        lock = os.path.join(self.tmp.name, "lock")
        open(lock, "w").close()
        import fcntl
        with open(lock) as f:
            fcntl.flock(f, fcntl.LOCK_EX)
            err = io.StringIO()
            with mock.patch("sys.stderr", err):
                rc = tcn.main(["resume-goose", "--honk", "/nonexistent/honk",
                               "--reset-lock", lock, "--resume-state", self.state])
        self.assertEqual(rc, 0)
        self.assertIn("reset-workspace in progress", err.getvalue())

    def test_cli_holds_while_goose_just_started(self):
        err = io.StringIO()
        with mock.patch("sys.stderr", err), mock.patch.object(tcn, "goose_uptime_s", return_value=10.0):
            rc = tcn.main(["resume-goose", "--honk", "/nonexistent/honk",
                           "--reset-lock", "/nonexistent.lock", "--resume-state", self.state])
        self.assertEqual(rc, 0)
        self.assertIn("holding resumes", err.getvalue())

    def test_cli_honk_failure_is_exit_1(self):
        with mock.patch("sys.stderr", io.StringIO()), \
                mock.patch.object(tcn, "goose_uptime_s", return_value=None):
            rc = tcn.main(["resume-goose", "--honk", "/nonexistent/honk",
                           "--reset-lock", "/nonexistent.lock", "--resume-state", self.state])
        self.assertEqual(rc, 1)


class MergeSnapshot(unittest.TestCase):
    """workstation-aty9.10: hand pre-reboot goose sessions to goose-turn-resume."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.state = os.path.join(self.tmp.name, "gtr", "state.json")

    def tearDown(self):
        self.tmp.cleanup()

    def test_merges_goose_snapshot_and_resumes_without_honk_list_or_journal(self):
        snap = {
            "harness": "goose",
            "taken_at": NOW,
            "sessions": [
                {
                    "native_id": "g1",
                    "title": "worker-1",
                    "cwd": "/proj/w1",
                    "questions": ["Proceed with deploy?"],
                    "pending_requests": 1,
                }
            ],
        }
        err = io.StringIO()
        with mock.patch("sys.stderr", err):
            res = tcn.merge_snapshot(snap, self.state, at=NOW)
        self.assertEqual(res, (1, 0))
        self.assertIn("merged 1, skipped 0", err.getvalue())

        p = FakePigeon(sessions=[goose_row("g1", "gse_1")])
        with mock.patch("sys.stderr", io.StringIO()):
            rc = tcn.resume_goose([], [], p, self.state, max_n=tcn.DEFAULT_RESUME_MAX, now_s=NOW + 60)
        self.assertEqual(rc, 0)
        self.assertEqual(len(p.sent), 1)
        b = p.sent[0]
        self.assertEqual((b["from"], b["to"], b["kind"]), ("goose-turn-resume", "gse_1", "goose.turn_cut"))
        self.assertIn("Proceed with deploy?", b["payload"])

        # Subsequent resume_goose pass does not double-nudge.
        with mock.patch("sys.stderr", io.StringIO()):
            rc = tcn.resume_goose([], [], p, self.state, max_n=tcn.DEFAULT_RESUME_MAX, now_s=NOW + 120)
        self.assertEqual(rc, 0)
        self.assertEqual(len(p.sent), 1)

    def test_skips_stall_watch_coordinators(self):
        snap = {
            "harness": "goose",
            "taken_at": NOW,
            "sessions": [
                {"native_id": "c1", "cwd": "/home/dev/.local/state/stall-watch/coord-sessions/em-1"},
                {"native_id": "c2", "title": "stallwatch-tec-codex-17"},
                {"native_id": "w1", "cwd": "/proj/w1", "title": "worker"},
            ],
        }
        with mock.patch("sys.stderr", io.StringIO()):
            res = tcn.merge_snapshot(snap, self.state, at=NOW)
        self.assertEqual(res, (1, 2))
        st = tcn.load_resume_state(self.state)
        self.assertEqual(list(st["pending"].keys()), ["w1"])

    def test_skips_already_sent_at_or_after_reboot(self):
        os.makedirs(os.path.dirname(self.state), exist_ok=True)
        st = tcn.load_resume_state(self.state)
        st["sent"] = {"g1": [NOW], "g2": [NOW + 30]}
        tcn.save_resume_state(self.state, st)

        snap = {
            "harness": "goose",
            "taken_at": NOW,
            "sessions": [{"native_id": "g1", "title": "a"}, {"native_id": "g2", "title": "b"}],
        }
        with mock.patch("sys.stderr", io.StringIO()):
            res = tcn.merge_snapshot(snap, self.state, at=NOW)
        self.assertEqual(res, (0, 2))
        self.assertEqual(tcn.load_resume_state(self.state)["pending"], {})

    def test_does_not_skip_earlier_sent(self):
        os.makedirs(os.path.dirname(self.state), exist_ok=True)
        st = tcn.load_resume_state(self.state)
        st["sent"] = {"g1": [NOW - 3600]}
        tcn.save_resume_state(self.state, st)

        snap = {"harness": "goose", "taken_at": NOW, "sessions": [{"native_id": "g1", "title": "a"}]}
        with mock.patch("sys.stderr", io.StringIO()):
            res = tcn.merge_snapshot(snap, self.state, at=NOW)
        self.assertEqual(res, (1, 0))

        p = FakePigeon(sessions=[goose_row("g1", "gse_1")])
        with mock.patch("sys.stderr", io.StringIO()):
            tcn.resume_goose([], [], p, self.state, max_n=tcn.DEFAULT_RESUME_MAX, now_s=NOW + 60)
        self.assertEqual(len(p.sent), 1)

    def test_keeps_newer_at_and_preserves_metadata_across_journal_sighting(self):
        os.makedirs(os.path.dirname(self.state), exist_ok=True)
        st = tcn.load_resume_state(self.state)
        st["pending"]["g1"] = {"at": NOW + 50}
        tcn.save_resume_state(self.state, st)

        snap = {
            "harness": "goose",
            "taken_at": NOW,
            "sessions": [{"native_id": "g1", "title": "worker", "cwd": "/proj/w"}],
        }
        with mock.patch("sys.stderr", io.StringIO()):
            tcn.merge_snapshot(snap, self.state, at=NOW)
        p_entry = tcn.load_resume_state(self.state)["pending"]["g1"]
        self.assertEqual(p_entry["at"], NOW + 50)
        self.assertEqual(p_entry["title"], "worker")
        self.assertEqual(p_entry["cwd"], "/proj/w")
        self.assertTrue(p_entry["from_snapshot"])

        # Journal reports same cut slightly later with empty honk list: metadata stays intact.
        p = FakePigeon(sessions=[goose_row("g1", "gse_1")])
        with mock.patch("sys.stderr", io.StringIO()):
            tcn.resume_goose(
                [{"native_id": "g1", "at": NOW + 60}],
                [],
                p,
                self.state,
                max_n=tcn.DEFAULT_RESUME_MAX,
                now_s=NOW + 120,
            )
        self.assertEqual(len(p.sent), 1)

    def test_skips_missing_native_id_and_non_goose_harness(self):
        snap_bad = {
            "harness": "goose",
            "taken_at": NOW,
            "sessions": [{}, {"native_id": ""}, {"native_id": 123}, "not-a-dict"],
        }
        with mock.patch("sys.stderr", io.StringIO()):
            self.assertEqual(tcn.merge_snapshot(snap_bad, self.state, at=NOW), (0, 4))

        snap_other = {
            "harness": "opencode",
            "taken_at": NOW,
            "sessions": [{"native_id": "oc1", "title": "x"}],
        }
        with mock.patch("sys.stderr", io.StringIO()):
            self.assertEqual(tcn.merge_snapshot(snap_other, self.state, at=NOW), (0, 0))
        self.assertEqual(tcn.load_resume_state(self.state)["pending"], {})

    def test_pacing_over_8_sessions(self):
        snap = {
            "harness": "goose",
            "taken_at": NOW,
            "sessions": [{"native_id": f"g{i}", "title": f"w{i}", "cwd": "/w"} for i in range(10)],
        }
        with mock.patch("sys.stderr", io.StringIO()):
            self.assertEqual(tcn.merge_snapshot(snap, self.state, at=NOW), (10, 0))

        p = FakePigeon(sessions=[goose_row(f"g{i}", f"gse_{i}") for i in range(10)])
        with mock.patch("sys.stderr", io.StringIO()):
            self.assertEqual(tcn.resume_goose([], [], p, self.state, max_n=tcn.DEFAULT_RESUME_MAX, now_s=NOW + 60), 0)
        self.assertEqual(len(p.sent), 8)
        self.assertEqual(len(tcn.load_resume_state(self.state)["pending"]), 2)

        with mock.patch("sys.stderr", io.StringIO()):
            self.assertEqual(tcn.resume_goose([], [], p, self.state, max_n=tcn.DEFAULT_RESUME_MAX, now_s=NOW + 120), 0)
        self.assertEqual(len(p.sent), 10)
        self.assertEqual(len(tcn.load_resume_state(self.state)["pending"]), 0)

        with mock.patch("sys.stderr", io.StringIO()):
            self.assertEqual(tcn.resume_goose([], [], p, self.state, max_n=tcn.DEFAULT_RESUME_MAX, now_s=NOW + 180), 0)
        self.assertEqual(len(p.sent), 10)

    def test_dry_run_does_not_mutate_state(self):
        snap = {"harness": "goose", "taken_at": NOW, "sessions": [{"native_id": "g1", "title": "w"}]}
        with mock.patch("sys.stderr", io.StringIO()):
            self.assertEqual(tcn.merge_snapshot(snap, self.state, at=NOW, dry_run=True), (1, 0))
        self.assertFalse(os.path.exists(self.state))

        initial = {"sent": {"old": [NOW - 500]}, "decided": {}, "pending": {}, "capped": {}}
        tcn.save_resume_state(self.state, initial)
        with open(self.state, encoding="utf-8") as f:
            before = f.read()
        with mock.patch("sys.stderr", io.StringIO()):
            self.assertEqual(tcn.merge_snapshot(snap, self.state, at=NOW, dry_run=True), (1, 0))
        with open(self.state, encoding="utf-8") as f:
            after = f.read()
        self.assertEqual(before, after)

    def test_default_at_uses_snapshot_taken_at(self):
        snap = {"harness": "goose", "taken_at": NOW - 123, "sessions": [{"native_id": "g1"}]}
        with mock.patch("sys.stderr", io.StringIO()):
            self.assertEqual(tcn.merge_snapshot(snap, self.state), (1, 0))
        self.assertEqual(tcn.load_resume_state(self.state)["pending"]["g1"]["at"], NOW - 123)

    def test_loop_guard_applies_to_merged_snapshot(self):
        os.makedirs(os.path.dirname(self.state), exist_ok=True)
        st = tcn.load_resume_state(self.state)
        st["sent"] = {"g1": [NOW - 1800, NOW - 1200, NOW - 600]}
        tcn.save_resume_state(self.state, st)

        snap = {"harness": "goose", "taken_at": NOW, "sessions": [{"native_id": "g1", "title": "w"}]}
        with mock.patch("sys.stderr", io.StringIO()):
            self.assertEqual(tcn.merge_snapshot(snap, self.state, at=NOW), (1, 0))

        p = FakePigeon(sessions=[goose_row("g1", "gse_1")])
        err = io.StringIO()
        with mock.patch("sys.stderr", err):
            rc = tcn.resume_goose([], [], p, self.state, max_n=tcn.DEFAULT_RESUME_MAX, now_s=NOW + 60)
        self.assertEqual(rc, 0)
        self.assertEqual(p.sent, [])
        self.assertIn("hold goose g1", err.getvalue())
        self.assertIn("g1", tcn.load_resume_state(self.state)["pending"])

    def test_cli_merge_snapshot_ok_and_invalid_exit_1(self):
        snap_path = os.path.join(self.tmp.name, "snap.json")
        with open(snap_path, "w", encoding="utf-8") as f:
            json.dump({"harness": "goose", "taken_at": NOW, "sessions": [{"native_id": "g1", "title": "w"}]}, f)

        err = io.StringIO()
        with mock.patch("sys.stderr", err):
            rc = tcn.main([
                "merge-snapshot",
                "--snapshot", snap_path,
                "--at", str(NOW),
                "--resume-state", self.state,
            ])
        self.assertEqual(rc, 0)
        self.assertIn("merged 1, skipped 0", err.getvalue())
        self.assertEqual(tcn.load_resume_state(self.state)["pending"]["g1"]["at"], NOW)

        # Missing file -> exit 1
        err = io.StringIO()
        with mock.patch("sys.stderr", err):
            rc = tcn.main([
                "merge-snapshot",
                "--snapshot", os.path.join(self.tmp.name, "missing.json"),
                "--resume-state", self.state,
            ])
        self.assertEqual(rc, 1)
        self.assertIn("WARNING", err.getvalue())

        # Non-object JSON -> exit 1
        bad_path = os.path.join(self.tmp.name, "bad.json")
        with open(bad_path, "w", encoding="utf-8") as f:
            json.dump(["not", "an", "object"], f)
        err = io.StringIO()
        with mock.patch("sys.stderr", err):
            rc = tcn.main([
                "merge-snapshot",
                "--snapshot", bad_path,
                "--resume-state", self.state,
            ])
        self.assertEqual(rc, 1)
        self.assertIn("WARNING", err.getvalue())


class Cli(unittest.TestCase):
    def test_notify_unreadable_snapshot_is_exit_1(self):
        with mock.patch("sys.stderr", io.StringIO()):
            rc = tcn.main(["notify", "--snapshot", "/nonexistent.json", "--dry-run"])
        self.assertEqual(rc, 1)


if __name__ == "__main__":
    unittest.main(verbosity=1)
