#!/usr/bin/env python3
"""Unit tests for cf-quota-watch (bead pigeon-0i5z)."""

from __future__ import annotations

import io
import json
import os
import tempfile
import unittest
from datetime import datetime, timezone
from pathlib import Path
from unittest import mock

import cf_quota_watch as mod


class FakePoster:
    def __init__(self, fail: bool = False) -> None:
        self.fail = fail
        self.posts: list[tuple[str, str]] = []

    def __call__(self, text: str, severity: str) -> bool:
        if self.fail:
            return False
        self.posts.append((severity, text))
        return True


def make_usage(
    workers: dict[str, int] | None = None,
    d1_read: dict[str, int] | None = None,
    d1_written: dict[str, int] | None = None,
) -> mod.AccountUsage:
    w = workers if workers is not None else {"ccr-router": 20_000, "my-podcasts-serve": 200}
    dr = d1_read if d1_read is not None else {"pigeon-router": 800_000}
    dw = d1_written if d1_written is not None else {"pigeon-router": 20_000}
    return mod.AccountUsage(
        worker_requests_by_script=w,
        d1_rows_read_by_db=dr,
        d1_rows_written_by_db=dw,
    )


class TestResetFormatting(unittest.TestCase):
    def test_et_reset_winter_est(self) -> None:
        # 2027-01-01 18:45 UTC -> next reset 2027-01-02 00:00 UTC = 7:00 PM EST (in 5h 15m)
        now = datetime(2027, 1, 1, 18, 45, tzinfo=timezone.utc)
        s = mod.format_reset_et(now)
        self.assertIn("7:00 PM EST", s)
        self.assertIn("5h 15m", s)

    def test_et_reset_summer_edt(self) -> None:
        # 2027-07-01 20:30 UTC -> next reset 2027-07-02 00:00 UTC = 8:00 PM EDT (in 3h 30m)
        now = datetime(2027, 7, 1, 20, 30, tzinfo=timezone.utc)
        s = mod.format_reset_et(now)
        self.assertIn("8:00 PM EDT", s)
        self.assertIn("3h 30m", s)


class TestQuotaEvaluation(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.state_path = Path(self.tmp.name) / "state.json"

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def test_under_threshold_posts_nothing(self) -> None:
        poster = FakePoster()
        now = datetime(2027, 1, 1, 12, 0, tzinfo=timezone.utc)
        rc = mod.run_check(
            fetch_usage=lambda: make_usage(),
            post_alert=poster,
            state_path=self.state_path,
            now=now,
        )
        self.assertEqual(rc, 0)
        self.assertEqual(poster.posts, [])
        state = json.loads(self.state_path.read_text())
        self.assertEqual(state["day"], "2027-01-01")
        self.assertEqual(state["consecutive_failures"], 0)
        self.assertFalse(state["failure_alerted"])

    def test_80_then_repeat_then_95_dedup(self) -> None:
        poster = FakePoster()
        t1 = datetime(2027, 1, 1, 15, 0, tzinfo=timezone.utc)
        mod.run_check(
            fetch_usage=lambda: make_usage(workers={"ccr-router": 81_000, "my-podcasts-serve": 500}),
            post_alert=poster,
            state_path=self.state_path,
            now=t1,
        )
        self.assertEqual(len(poster.posts), 1)
        sev, msg = poster.posts[0]
        self.assertEqual(sev, "warning")
        self.assertIn("Worker requests", msg)
        self.assertIn("81,500 / 100,000", msg)
        self.assertIn("81.5%", msg)
        self.assertIn("7:00 PM EST", msg)
        self.assertIn("ccr-router", msg)
        self.assertIn("blocks all Worker requests", msg)

        # Next hour still at 85% -> no repeat
        t2 = datetime(2027, 1, 1, 16, 0, tzinfo=timezone.utc)
        mod.run_check(
            fetch_usage=lambda: make_usage(workers={"ccr-router": 85_000, "my-podcasts-serve": 500}),
            post_alert=poster,
            state_path=self.state_path,
            now=t2,
        )
        self.assertEqual(len(poster.posts), 1)

        # Next hour hits 95.2% -> one error alert
        t3 = datetime(2027, 1, 1, 17, 0, tzinfo=timezone.utc)
        mod.run_check(
            fetch_usage=lambda: make_usage(workers={"ccr-router": 94_700, "my-podcasts-serve": 500}),
            post_alert=poster,
            state_path=self.state_path,
            now=t3,
        )
        self.assertEqual(len(poster.posts), 2)
        self.assertEqual(poster.posts[1][0], "error")
        self.assertIn("95.2%", poster.posts[1][1])

        # Next hour at 97% -> no repeat
        t4 = datetime(2027, 1, 1, 18, 0, tzinfo=timezone.utc)
        mod.run_check(
            fetch_usage=lambda: make_usage(workers={"ccr-router": 96_500, "my-podcasts-serve": 500}),
            post_alert=poster,
            state_path=self.state_path,
            now=t4,
        )
        self.assertEqual(len(poster.posts), 2)

    def test_spike_straight_to_95_posts_only_95(self) -> None:
        poster = FakePoster()
        now = datetime(2027, 1, 1, 14, 0, tzinfo=timezone.utc)
        mod.run_check(
            fetch_usage=lambda: make_usage(d1_written={"pigeon-router": 96_000}),
            post_alert=poster,
            state_path=self.state_path,
            now=now,
        )
        self.assertEqual(len(poster.posts), 1)
        self.assertEqual(poster.posts[0][0], "error")
        self.assertIn("D1 rows written", poster.posts[0][1])
        self.assertIn("pigeon-router", poster.posts[0][1])
        state = json.loads(self.state_path.read_text())
        self.assertEqual(set(state["alerted"]["d1_rows_written"]), {"pace", "80", "95"})

    def test_d1_rows_read_alert(self) -> None:
        poster = FakePoster()
        now = datetime(2027, 1, 1, 16, 0, tzinfo=timezone.utc)
        mod.run_check(
            fetch_usage=lambda: make_usage(d1_read={"pigeon-router": 4_100_000}),
            post_alert=poster,
            state_path=self.state_path,
            now=now,
        )
        self.assertEqual(len(poster.posts), 1)
        self.assertEqual(poster.posts[0][0], "warning")
        self.assertIn("D1 rows read", poster.posts[0][1])
        self.assertIn("4,100,000 / 5,000,000", poster.posts[0][1])
        self.assertIn("pigeon-router", poster.posts[0][1])

    def test_pacing_respects_guards_and_escalates_to_80(self) -> None:
        poster = FakePoster()
        # Too early (03:00 UTC, 20% used, pacing 160%) -> suppressed
        mod.run_check(
            fetch_usage=lambda: make_usage(workers={"ccr-router": 20_000}),
            post_alert=poster,
            state_path=self.state_path,
            now=datetime(2027, 1, 1, 3, 0, tzinfo=timezone.utc),
        )
        self.assertEqual(poster.posts, [])

        # Past 6h (07:00 UTC) but below 35% used (32%, pacing 109%) -> suppressed
        mod.run_check(
            fetch_usage=lambda: make_usage(workers={"ccr-router": 32_000}),
            post_alert=poster,
            state_path=self.state_path,
            now=datetime(2027, 1, 1, 7, 0, tzinfo=timezone.utc),
        )
        self.assertEqual(poster.posts, [])

        # Past 6h (10:00 UTC) and >= 35% used (45%, pacing 108,000/day) -> pace warning fires once
        mod.run_check(
            fetch_usage=lambda: make_usage(workers={"ccr-router": 45_000}),
            post_alert=poster,
            state_path=self.state_path,
            now=datetime(2027, 1, 1, 10, 0, tzinfo=timezone.utc),
        )
        self.assertEqual(len(poster.posts), 1)
        self.assertEqual(poster.posts[0][0], "warning")
        self.assertIn("on pace", poster.posts[0][1].lower())
        self.assertIn("108,000", poster.posts[0][1])

        # Next hour still pacing at 50% -> no repeat
        mod.run_check(
            fetch_usage=lambda: make_usage(workers={"ccr-router": 50_000}),
            post_alert=poster,
            state_path=self.state_path,
            now=datetime(2027, 1, 1, 11, 0, tzinfo=timezone.utc),
        )
        self.assertEqual(len(poster.posts), 1)

        # Later crosses 80% -> 80% alert still fires once
        mod.run_check(
            fetch_usage=lambda: make_usage(workers={"ccr-router": 80_500}),
            post_alert=poster,
            state_path=self.state_path,
            now=datetime(2027, 1, 1, 18, 0, tzinfo=timezone.utc),
        )
        self.assertEqual(len(poster.posts), 2)
        self.assertIn("80.5%", poster.posts[1][1])

    def test_utc_day_rollover_resets_alerted(self) -> None:
        poster = FakePoster()
        mod.run_check(
            fetch_usage=lambda: make_usage(workers={"ccr-router": 82_000}),
            post_alert=poster,
            state_path=self.state_path,
            now=datetime(2027, 1, 1, 22, 0, tzinfo=timezone.utc),
        )
        self.assertEqual(len(poster.posts), 1)

        # Next UTC day -> can alert again
        mod.run_check(
            fetch_usage=lambda: make_usage(workers={"ccr-router": 82_000}),
            post_alert=poster,
            state_path=self.state_path,
            now=datetime(2027, 1, 2, 18, 0, tzinfo=timezone.utc),
        )
        self.assertEqual(len(poster.posts), 2)

    def test_alert_post_failure_does_not_mark_alerted(self) -> None:
        failing_poster = FakePoster(fail=True)
        now = datetime(2027, 1, 1, 18, 0, tzinfo=timezone.utc)
        rc = mod.run_check(
            fetch_usage=lambda: make_usage(workers={"ccr-router": 82_000}),
            post_alert=failing_poster,
            state_path=self.state_path,
            now=now,
        )
        self.assertNotEqual(rc, 0)
        state = json.loads(self.state_path.read_text())
        self.assertEqual(state["alerted"].get("worker_requests", []), [])

        # Retry succeeds and records alerted
        ok_poster = FakePoster()
        rc2 = mod.run_check(
            fetch_usage=lambda: make_usage(workers={"ccr-router": 82_000}),
            post_alert=ok_poster,
            state_path=self.state_path,
            now=now,
        )
        self.assertEqual(rc2, 0)
        self.assertEqual(len(ok_poster.posts), 1)


class TestFailureAlerting(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.state_path = Path(self.tmp.name) / "state.json"

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def test_alerts_once_after_three_consecutive_failures_and_resets_on_recovery(self) -> None:
        poster = FakePoster()
        secret = "cf_super_secret_token_value_12345"

        def boom() -> mod.AccountUsage:
            raise mod.QuotaCheckError(f"Cloudflare API HTTP 401 Unauthorized (token={secret})")

        # Failures 1 & 2: silent, exit 0 (handled cleanly so OnFailure doesn't page on #1)
        for h in (1, 2):
            rc = mod.run_check(
                fetch_usage=boom,
                post_alert=poster,
                state_path=self.state_path,
                now=datetime(2027, 1, 1, h, 0, tzinfo=timezone.utc),
                redact_secrets=[secret],
            )
            self.assertEqual(rc, 0)
            self.assertEqual(poster.posts, [])

        # Failure 3: posts one error alert, with secret redacted, exits 0
        rc = mod.run_check(
            fetch_usage=boom,
            post_alert=poster,
            state_path=self.state_path,
            now=datetime(2027, 1, 1, 3, 0, tzinfo=timezone.utc),
            redact_secrets=[secret],
        )
        self.assertEqual(rc, 0)
        self.assertEqual(len(poster.posts), 1)
        sev, msg = poster.posts[0]
        self.assertEqual(sev, "error")
        self.assertIn("3 checks in a row", msg)
        self.assertNotIn(secret, msg)

        # Failure 4 (even across UTC midnight!): no repeat, still exits 0
        rc = mod.run_check(
            fetch_usage=boom,
            post_alert=poster,
            state_path=self.state_path,
            now=datetime(2027, 1, 2, 0, 10, tzinfo=timezone.utc),
            redact_secrets=[secret],
        )
        self.assertEqual(rc, 0)
        self.assertEqual(len(poster.posts), 1)

        # Recovery resets counter and re-arms
        rc = mod.run_check(
            fetch_usage=lambda: make_usage(),
            post_alert=poster,
            state_path=self.state_path,
            now=datetime(2027, 1, 2, 1, 0, tzinfo=timezone.utc),
            redact_secrets=[secret],
        )
        self.assertEqual(rc, 0)
        state = json.loads(self.state_path.read_text())
        self.assertEqual(state["consecutive_failures"], 0)
        self.assertFalse(state["failure_alerted"])

    def test_failed_failure_alert_retries_next_run(self) -> None:
        def boom() -> mod.AccountUsage:
            raise mod.QuotaCheckError("timeout")

        failing = FakePoster(fail=True)
        for h in (1, 2, 3):
            mod.run_check(
                fetch_usage=boom,
                post_alert=failing,
                state_path=self.state_path,
                now=datetime(2027, 1, 1, h, 0, tzinfo=timezone.utc),
            )
        state = json.loads(self.state_path.read_text())
        self.assertFalse(state["failure_alerted"])

        ok = FakePoster()
        rc = mod.run_check(
            fetch_usage=boom,
            post_alert=ok,
            state_path=self.state_path,
            now=datetime(2027, 1, 1, 4, 0, tzinfo=timezone.utc),
        )
        self.assertEqual(rc, 0)
        self.assertEqual(len(ok.posts), 1)
        state2 = json.loads(self.state_path.read_text())
        self.assertTrue(state2["failure_alerted"])

    def test_empty_dataset_after_1h_counts_as_failure_but_midnight_is_ok(self) -> None:
        poster = FakePoster()
        empty = lambda: make_usage(workers={}, d1_read={}, d1_written={})

        # 00:15 UTC: empty analytics is normal right after midnight
        rc0 = mod.run_check(
            fetch_usage=empty,
            post_alert=poster,
            state_path=self.state_path,
            now=datetime(2027, 1, 1, 0, 15, tzinfo=timezone.utc),
        )
        self.assertEqual(rc0, 0)
        self.assertEqual(poster.posts, [])
        self.assertEqual(json.loads(self.state_path.read_text())["consecutive_failures"], 0)

        # After 01:00 UTC: empty analytics counts as failure and alerts on 3rd strike
        for h in (2, 3, 4):
            mod.run_check(
                fetch_usage=empty,
                post_alert=poster,
                state_path=self.state_path,
                now=datetime(2027, 1, 1, h, 0, tzinfo=timezone.utc),
            )
        self.assertEqual(len(poster.posts), 1)
        self.assertEqual(poster.posts[0][0], "error")
        self.assertIn("missing/empty usage data", poster.posts[0][1])

    def test_unwritable_state_returns_nonzero(self) -> None:
        poster = FakePoster()
        # Point state_path inside a regular file so mkdir/write fails with OSError
        blocker = Path(self.tmp.name) / "not-a-dir"
        blocker.write_text("x")
        rc = mod.run_check(
            fetch_usage=lambda: make_usage(),
            post_alert=poster,
            state_path=blocker / "state.json",
            now=datetime(2027, 1, 1, 12, 0, tzinfo=timezone.utc),
        )
        self.assertEqual(rc, 1)

    def test_malformed_token_rejected_without_leaking_value(self) -> None:
        bad_tok = "FAKEAAA\nFAKEBBB"
        with self.assertRaises(mod.QuotaCheckError) as ctx:
            mod.fetch_cloudflare_usage(bad_tok, "acct1", "2027-01-01")
        self.assertNotIn("FAKEAAA", str(ctx.exception))
        self.assertNotIn("FAKEBBB", str(ctx.exception))


class TestCloudflareClientParsing(unittest.TestCase):
    def test_graphql_error_raises(self) -> None:
        payload = json.dumps({"errors": [{"message": "not authorized"}]}).encode()
        resp = mock.MagicMock()
        resp.__enter__.return_value.read.return_value = payload
        with mock.patch("urllib.request.urlopen", return_value=resp):
            with self.assertRaises(mod.QuotaCheckError):
                mod.fetch_cloudflare_usage("tok", "acct1", "2027-01-01")

    def test_d1_name_resolution_and_fallback(self) -> None:
        gql_payload = json.dumps({
            "data": {
                "viewer": {
                    "accounts": [{
                        "workers": [
                            {"dimensions": {"scriptName": "ccr-router"}, "sum": {"requests": 5000}},
                            {"dimensions": {"scriptName": "my-podcasts-serve"}, "sum": {"requests": 100}},
                        ],
                        "d1": [
                            {"dimensions": {"databaseId": "uuid-1"}, "sum": {"rowsRead": 1200, "rowsWritten": 30}},
                        ],
                    }]
                }
            }
        }).encode()
        d1_list_payload = json.dumps({
            "success": True,
            "result": [{"uuid": "uuid-1", "name": "pigeon-router"}],
        }).encode()

        r1 = mock.MagicMock()
        r1.__enter__.return_value.read.return_value = gql_payload
        r2 = mock.MagicMock()
        r2.__enter__.return_value.read.return_value = d1_list_payload

        with mock.patch("urllib.request.urlopen", side_effect=[r1, r2]):
            usage = mod.fetch_cloudflare_usage("tok", "acct1", "2027-01-01")
        self.assertEqual(usage.worker_requests_by_script, {"ccr-router": 5000, "my-podcasts-serve": 100})
        self.assertEqual(usage.d1_rows_read_by_db, {"pigeon-router": 1200})
        self.assertEqual(usage.d1_rows_written_by_db, {"pigeon-router": 30})

        # If D1 list fails, falls back to UUID cleanly
        r1b = mock.MagicMock()
        r1b.__enter__.return_value.read.return_value = gql_payload
        with mock.patch("urllib.request.urlopen", side_effect=[r1b, OSError("network")]):
            usage2 = mod.fetch_cloudflare_usage("tok", "acct1", "2027-01-01")
        self.assertEqual(usage2.d1_rows_read_by_db, {"uuid-1": 1200})

    def test_test_label_prefixed_to_alert(self) -> None:
        poster = FakePoster()
        tmp = tempfile.TemporaryDirectory()
        try:
            mod.run_check(
                fetch_usage=lambda: make_usage(workers={"ccr-router": 25_000}, d1_written={"pigeon-router": 5_000}),
                post_alert=poster,
                state_path=Path(tmp.name) / "state.json",
                now=datetime(2027, 1, 1, 12, 0, tzinfo=timezone.utc),
                warn_pct=20.0,
                crit_pct=95.0,
                test_label="[TEST]",
            )
            self.assertEqual(len(poster.posts), 1)
            self.assertTrue(poster.posts[0][1].startswith("[TEST] "))
            self.assertIn("(20% warning)", poster.posts[0][1])
        finally:
            tmp.cleanup()


if __name__ == "__main__":
    unittest.main()
