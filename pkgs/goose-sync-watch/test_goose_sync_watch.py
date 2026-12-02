#!/usr/bin/env python3
"""Unit tests for goose-sync-watch (bead workstation-6w7i.27.19)."""

import datetime
import json
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent))
import goose_sync_watch as gsw


def make_run(
    run_id: int,
    *,
    conclusion: str | None = "success",
    status: str = "completed",
    event: str = "schedule",
    created_at: str = "2026-12-02T10:34:23Z",
    updated_at: str | None = None,
    display_title: str = "Upstream sync",
    head_branch: str = "fork-main",
    run_number: int = 17,
    run_attempt: int = 1,
) -> dict:
    return {
        "id": run_id,
        "run_number": run_number,
        "run_attempt": run_attempt,
        "status": status,
        "conclusion": conclusion,
        "event": event,
        "display_title": display_title,
        "name": "Upstream sync",
        "head_branch": head_branch,
        "created_at": created_at,
        "updated_at": updated_at or created_at,
        "html_url": f"https://github.com/johnnymo87/goose/actions/runs/{run_id}",
    }


NOW = datetime.datetime(2026, 12, 2, 18, 0, 0, tzinfo=datetime.timezone.utc)


class TestRehearsalDetection(unittest.TestCase):
    def test_normal_run_not_rehearsal(self):
        self.assertFalse(gsw.is_rehearsal_run(make_run(1)))

    def test_title_with_test_prefix_is_rehearsal(self):
        self.assertTrue(gsw.is_rehearsal_run(make_run(1, display_title="[test-l1] Upstream sync")))
        self.assertTrue(gsw.is_rehearsal_run(make_run(2, display_title="Upstream sync (test-foo/)")))
        self.assertTrue(gsw.is_rehearsal_run(make_run(3, display_title="test-rehearsal")))

    def test_head_branch_with_test_prefix_is_rehearsal(self):
        self.assertTrue(gsw.is_rehearsal_run(make_run(1, head_branch="test-l1/v1.61.0")))

    def test_word_containing_test_hyphen_in_middle_not_false_positive(self):
        self.assertFalse(gsw.is_rehearsal_run(make_run(1, display_title="latest-release sync")))


class TestSelectFailedRuns(unittest.TestCase):
    def test_recent_schedule_failure_selected(self):
        runs = [
            make_run(101, conclusion="failure", created_at="2026-12-02T10:30:00Z"),
            make_run(100, conclusion="success", created_at="2026-12-01T10:30:00Z"),
        ]
        got = gsw.select_failed_runs(
            runs, now=NOW, alerted_keys=set(), max_age_hours=48, include_dispatch=False
        )
        self.assertEqual([r["id"] for r in got], [101])

    def test_deduped_by_run_id_and_attempt(self):
        runs = [
            make_run(101, run_attempt=1, conclusion="failure", created_at="2026-12-02T10:30:00Z"),
        ]
        got = gsw.select_failed_runs(
            runs, now=NOW, alerted_keys={"101:1"}, max_age_hours=48, include_dispatch=False
        )
        self.assertEqual(got, [])

        # A failed re-run (attempt 2) of the same run id alerts again.
        rerun = [
            make_run(101, run_attempt=2, conclusion="failure", created_at="2026-12-02T10:30:00Z", updated_at="2026-12-02T12:00:00Z"),
        ]
        got2 = gsw.select_failed_runs(
            rerun, now=NOW, alerted_keys={"101:1"}, max_age_hours=48, include_dispatch=False
        )
        self.assertEqual([gsw.run_dedup_key(r) for r in got2], ["101:2"])

    def test_superseded_by_newer_schedule_success_ignored(self):
        runs = [
            make_run(102, conclusion="success", created_at="2026-12-02T10:30:00Z"),
            make_run(101, conclusion="failure", created_at="2026-12-01T10:30:00Z"),
        ]
        got = gsw.select_failed_runs(
            runs, now=NOW, alerted_keys=set(), max_age_hours=48, include_dispatch=False
        )
        self.assertEqual(got, [])

    def test_workflow_dispatch_success_does_not_supersede_schedule_failure(self):
        runs = [
            make_run(102, event="workflow_dispatch", conclusion="success", created_at="2026-12-02T12:00:00Z"),
            make_run(101, event="schedule", conclusion="failure", created_at="2026-12-02T10:30:00Z"),
        ]
        got = gsw.select_failed_runs(
            runs, now=NOW, alerted_keys=set(), max_age_hours=48, include_dispatch=False
        )
        self.assertEqual([r["id"] for r in got], [101])

    def test_old_failures_outside_max_age_ignored(self):
        runs = [make_run(101, conclusion="failure", created_at="2026-11-29T10:30:00Z")]
        got = gsw.select_failed_runs(
            runs, now=NOW, alerted_keys=set(), max_age_hours=48, include_dispatch=False
        )
        self.assertEqual(got, [])

    def test_workflow_dispatch_failure_ignored_by_default_and_included_when_enabled(self):
        runs = [
            make_run(201, event="workflow_dispatch", conclusion="failure", created_at="2026-12-02T15:00:00Z"),
            make_run(202, event="workflow_dispatch", conclusion="failure", display_title="[test-l1] sync", created_at="2026-12-02T16:00:00Z"),
        ]
        self.assertEqual(
            gsw.select_failed_runs(runs, now=NOW, alerted_keys=set(), max_age_hours=48, include_dispatch=False),
            [],
        )
        got = gsw.select_failed_runs(runs, now=NOW, alerted_keys=set(), max_age_hours=48, include_dispatch=True)
        self.assertEqual([r["id"] for r in got], [201])

    def test_in_progress_ignored_cancelled_schedule_and_timed_out_alerted(self):
        runs = [
            make_run(301, status="in_progress", conclusion=None, created_at="2026-12-02T17:50:00Z"),
            make_run(302, status="completed", event="schedule", conclusion="cancelled", created_at="2026-12-02T14:00:00Z"),
            make_run(303, status="completed", event="schedule", conclusion="timed_out", created_at="2026-12-02T10:30:00Z"),
            make_run(304, status="completed", event="workflow_dispatch", conclusion="cancelled", created_at="2026-12-02T15:00:00Z"),
        ]
        got = gsw.select_failed_runs(
            runs, now=NOW, alerted_keys=set(), max_age_hours=48, include_dispatch=True
        )
        self.assertEqual([r["id"] for r in got], [303, 302])

    def test_future_runs_after_now_hidden_for_time_travel_replay(self):
        runs = [
            make_run(402, conclusion="success", created_at="2026-12-01T10:30:00Z"),
            make_run(401, conclusion="failure", created_at="2026-11-30T10:30:00Z"),
        ]
        past_now = datetime.datetime(2026, 11, 30, 12, 0, 0, tzinfo=datetime.timezone.utc)
        got = gsw.select_failed_runs(
            runs, now=past_now, alerted_keys=set(), max_age_hours=48, include_dispatch=False
        )
        self.assertEqual([r["id"] for r in got], [401])


class TestDeadman(unittest.TestCase):
    def test_fresh_schedule_success_is_ok(self):
        runs = [make_run(10, conclusion="success", created_at="2026-12-01T10:30:00Z")]
        status, msg, latest = gsw.evaluate_deadman(
            runs, now=NOW, deadman_days=3.0, last_alert_at=None, cooldown_hours=24.0
        )
        self.assertEqual(status, "ok")
        self.assertIsNone(msg)
        self.assertEqual(latest["id"], 10)

    def test_successful_rerun_uses_updated_at_to_reset_deadman(self):
        runs = [
            make_run(
                10,
                run_attempt=2,
                conclusion="success",
                created_at="2026-11-28T10:30:00Z",
                updated_at="2026-12-02T11:00:00Z",
            )
        ]
        status, msg, _ = gsw.evaluate_deadman(
            runs, now=NOW, deadman_days=3.0, last_alert_at=None, cooldown_hours=24.0
        )
        self.assertEqual(status, "ok")
        self.assertIsNone(msg)

    def test_stale_schedule_success_alerts(self):
        runs = [
            make_run(12, event="workflow_dispatch", conclusion="success", created_at="2026-12-02T17:00:00Z"),
            make_run(10, event="schedule", conclusion="success", created_at="2026-11-28T10:30:00Z"),
        ]
        status, msg, latest = gsw.evaluate_deadman(
            runs, now=NOW, deadman_days=3.0, last_alert_at=None, cooldown_hours=24.0
        )
        self.assertEqual(status, "alert")
        self.assertIn("dead-man", msg)
        self.assertIn("10", msg)
        self.assertEqual(latest["id"], 10)

    def test_deadman_respects_cooldown(self):
        runs = [make_run(10, event="schedule", conclusion="success", created_at="2026-11-28T10:30:00Z")]
        recent_alert = NOW - datetime.timedelta(hours=6)
        status, msg, _ = gsw.evaluate_deadman(
            runs, now=NOW, deadman_days=3.0, last_alert_at=recent_alert, cooldown_hours=24.0
        )
        self.assertEqual(status, "suppressed")
        self.assertIsNone(msg)

    def test_no_schedule_success_at_all_alerts(self):
        runs = [make_run(11, event="schedule", conclusion="failure", created_at="2026-12-02T10:30:00Z")]
        status, msg, latest = gsw.evaluate_deadman(
            runs, now=NOW, deadman_days=3.0, last_alert_at=None, cooldown_hours=24.0
        )
        self.assertEqual(status, "alert")
        self.assertIn("none", msg.lower())
        self.assertIsNone(latest)


class TestReplayAndFormatting(unittest.TestCase):
    def test_replay_failed_run_alerts(self):
        run = make_run(46400395457, conclusion="failure", created_at="2026-11-30T10:28:54Z", run_number=15)
        kind, _ = gsw.evaluate_replay_run(run)
        self.assertEqual(kind, "alert")

    def test_replay_success_run_is_quiet(self):
        run = make_run(46862528309, conclusion="success", created_at="2026-12-02T10:34:23Z", run_number=17)
        kind, detail = gsw.evaluate_replay_run(run)
        self.assertEqual(kind, "ok")
        self.assertIn("success", detail)

    def test_replay_rehearsal_is_skipped(self):
        run = make_run(999, conclusion="failure", display_title="[test-l1] Upstream sync")
        kind, _ = gsw.evaluate_replay_run(run)
        self.assertEqual(kind, "skip")

    def test_format_failure_alert_includes_jobs_attempt_and_dispatch_label(self):
        run = make_run(46400395457, event="workflow_dispatch", conclusion="failure", run_number=15, run_attempt=2)
        jobs = [
            {"name": "prepare", "conclusion": "success", "steps": []},
            {"name": "publish", "conclusion": "failure", "steps": [{"name": "Publish", "conclusion": "failure"}]},
        ]
        text = gsw.format_failure_alert("johnnymo87/goose", "upstream-sync.yml", run, failed_jobs=jobs)
        self.assertIn("46400395457", text)
        self.assertIn("attempt=2", text)
        self.assertIn("publish", text)
        self.assertIn("Publish", text)
        self.assertIn("workflow_dispatch", text)
        self.assertIn("gh run view 46400395457", text)


class TestCoordinatorAndState(unittest.TestCase):
    def test_parse_coordinator_id(self):
        out = "goose  to=gse_3b719e0e-d25d-4d0c-87d8-9f9e2ab0cacc  heartbeat=on\n"
        self.assertEqual(gsw.parse_coordinator_output(out), "gse_3b719e0e-d25d-4d0c-87d8-9f9e2ab0cacc")

    def test_parse_coordinator_id_missing_raises(self):
        with self.assertRaises(RuntimeError):
            gsw.parse_coordinator_output("no coordinator\n")

    def test_state_only_saved_after_delivery_success_and_touches_last_success(self):
        with tempfile.TemporaryDirectory() as td:
            state_path = Path(td) / "state.json"
            stamp_path = Path(td) / "last-success"
            runs = [
                make_run(500, conclusion="failure", created_at="2026-12-02T10:30:00Z"),
                make_run(499, conclusion="success", created_at="2026-12-01T10:30:00Z"),
            ]
            # Fail delivery -> state file and last-success must NOT be written
            with mock.patch.object(gsw, "fetch_workflow_runs", return_value=runs), \
                 mock.patch.object(gsw, "fetch_run_jobs", return_value=[]), \
                 mock.patch.object(gsw, "resolve_coordinator", return_value="gse_coord"), \
                 mock.patch.object(gsw, "send_swarm", side_effect=RuntimeError("pigeon down")):
                rc = gsw.main(["--state-file", str(state_path), "--now", NOW.isoformat()])
            self.assertEqual(rc, 1)
            self.assertFalse(state_path.exists())
            self.assertFalse(stamp_path.exists())

            # Succeed delivery -> state file records 500:1, last-success written; second tick is quiet
            sent = []
            with mock.patch.object(gsw, "fetch_workflow_runs", return_value=runs), \
                 mock.patch.object(gsw, "fetch_run_jobs", return_value=[]), \
                 mock.patch.object(gsw, "resolve_coordinator", return_value="gse_coord"), \
                 mock.patch.object(gsw, "send_swarm", side_effect=lambda *a, **kw: sent.append(a) or "msg_1"):
                rc1 = gsw.main(["--state-file", str(state_path), "--now", NOW.isoformat()])
                rc2 = gsw.main(["--state-file", str(state_path), "--now", NOW.isoformat()])
            self.assertEqual(rc1, 0)
            self.assertEqual(rc2, 0)
            self.assertEqual(len(sent), 1)
            saved = json.loads(state_path.read_text())
            self.assertIn("500:1", saved["alerted_run_keys"])
            self.assertEqual(stamp_path.read_text().strip(), "2026-12-02T18:00:00Z")


if __name__ == "__main__":
    unittest.main()
