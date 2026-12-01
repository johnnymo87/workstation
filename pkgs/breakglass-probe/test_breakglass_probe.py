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
            host="cloudbox",
            goose_bin="goose-bg",
            claude_bin="claude-bg",
            goose_model="claude-sonnet-4-5@20250929",
            claude_model="claude-sonnet-4-5@20250929",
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
            host="cloudbox",
            goose_bin="goose-bg",
            claude_bin="claude-bg",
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
            host="cloudbox",
            goose_bin="goose-bg",
            claude_bin="claude-bg",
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
            claude_bin="claude-bg",
            goose_model="",
            claude_model="",
            alert_bin="",
            state_dir=self.state_dir,
            runner=fake_runner,
            nonce="tok-4",
        )
        self.assertEqual(rc, 1)
        self.assertIn("nonce missing", outcomes[0].detail)


if __name__ == "__main__":
    unittest.main(verbosity=2)
