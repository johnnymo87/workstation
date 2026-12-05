#!/usr/bin/env python3
"""Unit tests for breakglass_probe.py (wired into flake.nix checks)."""

import json
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import breakglass_probe as bp  # noqa: E402


class TestBreakglassProbe(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="test-bg-probe-"))
        self.state_dir = self.tmp / "state"

    def test_both_pass_and_clear_prior_alert_state(self) -> None:
        self.state_dir.mkdir(parents=True, exist_ok=True)
        (self.state_dir / "alert.state").write_text("old", encoding="utf-8")
        calls: list[list[str]] = []

        def fake_runner(cmd, timeout):
            calls.append(list(cmd))
            if cmd[0] == "goose-bg":
                return bp.RunResult(0, "nonce-xyz-123\n", "")
            if cmd[0] == "claude-bg":
                return bp.RunResult(0, json.dumps({"is_error": False, "result": "nonce-xyz-123"}), "")
            raise AssertionError(f"unexpected cmd: {cmd}")

        rc, outcomes = bp.run_probes(
            only="all",
            timeout=60,
            no_alert=False,
            host="devbox",
            goose_bin="goose-bg",
            claude_bin="claude-bg",
            secondary="claude",
            goose_model="claude-opus-5-5",
            claude_model="",
            alert_bin="/bin/alert",
            state_dir=self.state_dir,
            runner=fake_runner,
            nonce="nonce-xyz-123",
        )
        self.assertEqual(rc, 0)
        self.assertEqual([o.ok for o in outcomes], [True, True])
        self.assertEqual(len(calls), 2)
        self.assertIn("--model", calls[0])
        self.assertIn("--allowedTools", calls[1])
        self.assertFalse((self.state_dir / "alert.state").exists())

    def test_work_machine_goose_and_agy_both_pass(self) -> None:
        self.state_dir.mkdir(parents=True, exist_ok=True)
        (self.state_dir / "alert.state").write_text("old", encoding="utf-8")
        calls: list[list[str]] = []

        def fake_runner(cmd, timeout):
            calls.append(list(cmd))
            if cmd[0] == "goose-bg":
                return bp.RunResult(0, "nonce-agy-1\n", "")
            if cmd[0] == "agy-bg":
                return bp.RunResult(
                    0,
                    json.dumps({"status": "SUCCESS", "response": "nonce-agy-1\n"}),
                    "",
                )
            raise AssertionError(f"unexpected cmd: {cmd}")

        rc, outcomes = bp.run_probes(
            only="all",
            timeout=60,
            no_alert=False,
            host="cloudbox",
            goose_bin="goose-bg",
            agy_bin="agy-bg",
            secondary="agy",
            alert_bin="/bin/alert",
            state_dir=self.state_dir,
            runner=fake_runner,
            nonce="nonce-agy-1",
        )
        self.assertEqual(rc, 0)
        self.assertEqual([o.name for o in outcomes], ["goose-breakglass", "agy-breakglass"])
        self.assertEqual([o.ok for o in outcomes], [True, True])
        self.assertIn("--add-dir", calls[1])
        self.assertIn("--mode", calls[1])
        self.assertFalse((self.state_dir / "alert.state").exists())

    def test_agy_not_logged_in_emits_distinct_actionable_alert(self) -> None:
        alert_calls: list[list[str]] = []

        def fake_runner(cmd, timeout):
            if cmd[0] == "goose-bg":
                return bp.RunResult(0, "tok-login\n", "")
            if cmd[0] == "agy-bg":
                return bp.RunResult(
                    1,
                    json.dumps({
                        "status": "ERROR",
                        "response": "",
                        "error": "authentication failed or timed out",
                    }),
                    "Authentication required. Please visit the URL to log in:\n...",
                )
            if cmd[0] == "/bin/alert":
                alert_calls.append(list(cmd))
                return bp.RunResult(0, "", "")
            raise AssertionError(f"unexpected cmd: {cmd}")

        rc, outcomes = bp.run_probes(
            only="all",
            timeout=60,
            no_alert=False,
            host="cloudbox",
            goose_bin="goose-bg",
            agy_bin="agy-bg",
            secondary="agy",
            alert_bin="/bin/alert",
            state_dir=self.state_dir,
            runner=fake_runner,
            nonce="tok-login",
        )
        self.assertEqual(rc, 1)
        self.assertEqual([o.ok for o in outcomes], [True, False])
        self.assertTrue(outcomes[1].needs_login)
        self.assertEqual(len(alert_calls), 1)
        self.assertEqual(alert_calls[0][2], "breakglass-probe:cloudbox:agy-breakglass:needs-login")
        self.assertIn("[ACTION NEEDED]", alert_calls[0][3])
        self.assertIn("AGY_ADC_AUTH=true", alert_calls[0][3])
        self.assertEqual(alert_calls[0][4], "518400")

    def test_agy_success_ignores_stderr_auth_noise(self) -> None:
        calls: list[list[str]] = []

        def fake_runner(cmd, timeout):
            calls.append(list(cmd))
            return bp.RunResult(
                0,
                json.dumps({"status": "SUCCESS", "response": "ok-nonce\n"}),
                "Cache refresh: not logged into Antigravity (recovered)",
            )

        rc, outcomes = bp.run_probes(
            only="agy",
            timeout=60,
            no_alert=True,
            host="cloudbox",
            goose_bin="goose-bg",
            agy_bin="agy-bg",
            secondary="agy",
            state_dir=self.state_dir,
            runner=fake_runner,
            nonce="ok-nonce",
        )
        self.assertEqual(rc, 0)
        self.assertTrue(outcomes[0].ok)
        self.assertIn("50s", calls[0])

    def test_agy_real_failure_emits_warning_not_needs_login(self) -> None:
        alert_calls: list[list[str]] = []

        def fake_runner(cmd, timeout):
            if cmd[0] == "agy-bg":
                return bp.RunResult(
                    1,
                    json.dumps({
                        "status": "ERROR",
                        "response": "",
                        "error": "invalid model selection: unknown model",
                    }),
                    "",
                )
            if cmd[0] == "/bin/alert":
                alert_calls.append(list(cmd))
                return bp.RunResult(0, "", "")
            raise AssertionError(f"unexpected cmd: {cmd}")

        rc, outcomes = bp.run_probes(
            only="agy",
            timeout=60,
            no_alert=False,
            host="cloudbox",
            goose_bin="goose-bg",
            agy_bin="agy-bg",
            secondary="agy",
            alert_bin="/bin/alert",
            state_dir=self.state_dir,
            runner=fake_runner,
            nonce="tok-fail",
        )
        self.assertEqual(rc, 1)
        self.assertFalse(outcomes[0].ok)
        self.assertFalse(outcomes[0].needs_login)
        self.assertEqual(len(alert_calls), 1)
        self.assertEqual(alert_calls[0][2], "breakglass-probe:cloudbox:agy-breakglass")
        self.assertIn("[WARNING]", alert_calls[0][3])
        self.assertIn("invalid model selection", alert_calls[0][3])

    def test_agy_missing_nonce_fails(self) -> None:
        def fake_runner(cmd, timeout):
            return bp.RunResult(
                0,
                json.dumps({"status": "SUCCESS", "response": "wrong output"}),
                "",
            )

        rc, outcomes = bp.run_probes(
            only="agy",
            timeout=60,
            no_alert=True,
            host="cloudbox",
            goose_bin="goose-bg",
            agy_bin="agy-bg",
            secondary="agy",
            state_dir=self.state_dir,
            runner=fake_runner,
            nonce="expected-nonce",
        )
        self.assertEqual(rc, 1)
        self.assertFalse(outcomes[0].needs_login)
        self.assertIn("nonce missing", outcomes[0].detail)

    def test_goose_failure_triggers_alert(self) -> None:
        alert_calls: list[list[str]] = []

        def fake_runner(cmd, timeout):
            if cmd[0] == "goose-bg":
                return bp.RunResult(1, "", "ADC expired")
            if cmd[0] == "claude-bg":
                return bp.RunResult(0, json.dumps({"is_error": False, "result": "tok-1"}), "")
            if cmd[0] == "/bin/alert":
                alert_calls.append(list(cmd))
                return bp.RunResult(0, "", "")
            raise AssertionError(f"unexpected cmd: {cmd}")

        rc, outcomes = bp.run_probes(
            only="all",
            timeout=60,
            no_alert=False,
            host="devbox",
            goose_bin="goose-bg",
            claude_bin="claude-bg",
            secondary="claude",
            goose_model="",
            claude_model="",
            alert_bin="/bin/alert",
            state_dir=self.state_dir,
            runner=fake_runner,
            nonce="tok-1",
        )
        self.assertEqual(rc, 1)
        self.assertEqual([o.ok for o in outcomes], [False, True])
        self.assertEqual(len(alert_calls), 1)
        self.assertIn("goose-breakglass", alert_calls[0][2])
        self.assertIn("ADC expired", alert_calls[0][3])

    def test_claude_missing_nonce_fails(self) -> None:
        def fake_runner(cmd, timeout):
            return bp.RunResult(0, json.dumps({"is_error": False, "result": "wrong output"}), "")

        rc, outcomes = bp.run_probes(
            only="claude",
            timeout=60,
            no_alert=True,
            host="devbox",
            goose_bin="goose-bg",
            claude_bin="claude-bg",
            secondary="claude",
            goose_model="",
            claude_model="sonnet",
            alert_bin="/bin/alert",
            state_dir=self.state_dir,
            runner=fake_runner,
            nonce="expected-nonce",
        )
        self.assertEqual(rc, 1)
        self.assertEqual(len(outcomes), 1)
        self.assertFalse(outcomes[0].ok)
        self.assertIn("nonce missing", outcomes[0].detail)

    def test_claude_is_error_true_fails(self) -> None:
        def fake_runner(cmd, timeout):
            return bp.RunResult(0, json.dumps({"is_error": True, "result": "model gated"}), "")

        rc, outcomes = bp.run_probes(
            only="claude",
            timeout=60,
            no_alert=True,
            host="devbox",
            goose_bin="goose-bg",
            claude_bin="claude-bg",
            secondary="claude",
            goose_model="",
            claude_model="",
            alert_bin="",
            state_dir=self.state_dir,
            runner=fake_runner,
            nonce="tok-2",
        )
        self.assertEqual(rc, 1)
        self.assertIn("is_error=True", outcomes[0].detail)

    def test_claude_invalid_json_fails(self) -> None:
        def fake_runner(cmd, timeout):
            return bp.RunResult(0, "not json at all", "")

        rc, outcomes = bp.run_probes(
            only="claude",
            timeout=60,
            no_alert=True,
            host="devbox",
            goose_bin="goose-bg",
            claude_bin="claude-bg",
            secondary="claude",
            goose_model="",
            claude_model="",
            alert_bin="",
            state_dir=self.state_dir,
            runner=fake_runner,
            nonce="tok-3",
        )
        self.assertEqual(rc, 1)
        self.assertIn("invalid json", outcomes[0].detail)

    def test_goose_missing_nonce_fails(self) -> None:
        def fake_runner(cmd, timeout):
            return bp.RunResult(0, "I could not read the file", "")

        rc, outcomes = bp.run_probes(
            only="goose",
            timeout=60,
            no_alert=True,
            host="cloudbox",
            goose_bin="goose-bg",
            agy_bin="agy-bg",
            secondary="agy",
            goose_model="",
            alert_bin="",
            state_dir=self.state_dir,
            runner=fake_runner,
            nonce="tok-4",
        )
        self.assertEqual(rc, 1)
        self.assertIn("nonce missing", outcomes[0].detail)


if __name__ == "__main__":
    unittest.main(verbosity=2)
