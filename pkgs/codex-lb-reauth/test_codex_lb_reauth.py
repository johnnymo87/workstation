#!/usr/bin/env python3
"""Unit + loopback integration tests for codex-lb-reauth."""

from __future__ import annotations

import http.server
import json
import os
import subprocess
import sys
import threading
import unittest

BIN = os.environ.get(
    "CODEX_LB_REAUTH_BIN",
    os.path.join(os.path.dirname(os.path.abspath(__file__)), "codex_lb_reauth.py"),
)


class StubState:
    def __init__(self) -> None:
        self.accounts: list[dict] = []
        self.oauth_start_requests: list[dict] = []
        self.manual_callbacks: list[dict] = []
        self.oauth_status: str = "pending"
        self.raise_requests: list[dict] = []
        self.tabs_sequence: list[list[dict]] = []
        self.tabs_poll_count: int = 0
        self.closed_tabs: list[str] = []


class StubHandler(http.server.BaseHTTPRequestHandler):
    state: StubState

    def log_message(self, format, *args):  # noqa: A002
        pass

    def _send_json(self, obj: object, code: int = 200) -> None:
        raw = json.dumps(obj).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def _read_json(self) -> dict:
        n = int(self.headers.get("Content-Length", "0"))
        return json.loads(self.rfile.read(n).decode("utf-8")) if n else {}

    def do_GET(self) -> None:  # noqa: N802
        if self.path == "/api/accounts":
            self._send_json({"accounts": self.state.accounts})
        elif self.path.startswith("/api/oauth/status"):
            self._send_json({"status": self.state.oauth_status, "errorMessage": None})
        elif self.path == "/json/list":
            idx = min(self.state.tabs_poll_count, max(0, len(self.state.tabs_sequence) - 1))
            self.state.tabs_poll_count += 1
            tabs = self.state.tabs_sequence[idx] if self.state.tabs_sequence else []
            self._send_json(tabs)
        elif self.path.startswith("/json/close/"):
            tab_id = self.path.split("/json/close/", 1)[1]
            self.state.closed_tabs.append(tab_id)
            self.send_response(200)
            self.end_headers()
            self.wfile.write(b"Target is closing")
        else:
            self.send_response(404)
            self.end_headers()

    def do_POST(self) -> None:  # noqa: N802
        body = self._read_json()
        if self.path == "/api/oauth/start":
            self.state.oauth_start_requests.append(body)
            self._send_json({
                "flowId": "flow-123",
                "method": "browser",
                "authorizationUrl": "https://auth.openai.com/oauth/authorize?state=SECRET_STATE",
                "callbackUrl": "http://localhost:1455/auth/callback",
            })
        elif self.path == "/api/oauth/manual-callback":
            self.state.manual_callbacks.append(body)
            cb_url = body.get("callbackUrl", "")
            if "state=SECRET_STATE" not in cb_url:
                self._send_json({"status": "error", "errorMessage": "Invalid OAuth callback: state mismatch"})
                return
            self.state.oauth_status = "success"
            self._send_json({"status": "success", "errorMessage": None})
        elif self.path == "/_proxy/raise":
            self.state.raise_requests.append(body)
            self._send_json({"ok": True, "targetId": "TAB-1", "url": body.get("url", ""), "title": ""})
        else:
            self.send_response(404)
            self.end_headers()


class CodexLbReauthTests(unittest.TestCase):
    def setUp(self) -> None:
        self.state = StubState()

        class BoundHandler(StubHandler):
            state = self.state

        self.server = http.server.HTTPServer(("127.0.0.1", 0), BoundHandler)
        self.port = self.server.server_address[1]
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()

    def tearDown(self) -> None:
        self.server.shutdown()
        self.server.server_close()

    def run_cli(self, *extra: str) -> subprocess.CompletedProcess:
        cmd = [
            BIN,
            "--codex-port", str(self.port),
            "--cdp-port", str(self.port),
            "--poll-interval", "0.05",
            "--timeout", "3",
            *extra,
        ]
        if BIN.endswith(".py"):
            cmd = [sys.executable, *cmd]
        return subprocess.run(cmd, capture_output=True, text=True, check=False)

    def test_reauth_captures_callback_and_redacts_secrets(self) -> None:
        self.state.accounts = [
            {"accountId": "acct-1", "email": "user@example.com", "status": "reauth_required"},
        ]
        self.state.tabs_sequence = [
            [{"id": "TAB-1", "type": "page", "title": "Sign in", "url": "https://auth.openai.com/login"}],
            [{"id": "TAB-1", "type": "page", "title": "localhost", "url": "http://localhost:1455/auth/callback?code=TOP_SECRET_CODE&state=SECRET_STATE"}],
        ]
        proc = self.run_cli()
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertEqual(self.state.oauth_start_requests, [{"forceMethod": "browser", "accountId": "acct-1"}])
        self.assertEqual(len(self.state.raise_requests), 1)
        self.assertTrue(self.state.raise_requests[0]["open"])
        self.assertEqual(len(self.state.manual_callbacks), 1)
        self.assertEqual(self.state.manual_callbacks[0]["flowId"], "flow-123")
        self.assertIn("TOP_SECRET_CODE", self.state.manual_callbacks[0]["callbackUrl"])
        self.assertEqual(self.state.closed_tabs, ["TAB-1"])
        combined = proc.stdout + proc.stderr
        self.assertNotIn("TOP_SECRET_CODE", combined)
        self.assertNotIn("SECRET_STATE", combined)

    def test_all_active_exits_zero_without_starting_oauth(self) -> None:
        self.state.accounts = [
            {"accountId": "acct-1", "email": "user@example.com", "status": "active"},
        ]
        proc = self.run_cli()
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertIn("already active", proc.stdout)
        self.assertEqual(self.state.oauth_start_requests, [])

    def test_matches_127_0_0_1_callback_variant(self) -> None:
        self.state.accounts = []
        self.state.tabs_sequence = [
            [{"id": "TAB-2", "type": "page", "title": "127.0.0.1", "url": "http://127.0.0.1:1455/auth/callback?code=CODE2&state=SECRET_STATE"}],
        ]
        proc = self.run_cli()
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertEqual(self.state.oauth_start_requests, [{"forceMethod": "browser"}])
        self.assertEqual(self.state.closed_tabs, ["TAB-2"])

    def test_ignores_stale_callback_tab_with_wrong_state(self) -> None:
        self.state.accounts = [
            {"accountId": "acct-1", "email": "user@example.com", "status": "reauth_required"},
            {"accountId": "acct-2", "email": "second@example.com", "status": "reauth_required"},
        ]
        stale = {"id": "STALE-TAB", "type": "page", "title": "localhost", "url": "http://localhost:1455/auth/callback?code=OLD&state=OLD_STATE"}
        self.state.tabs_sequence = [
            [stale, {"id": "TAB-1", "type": "page", "title": "Sign in", "url": "https://auth.openai.com/login"}],
            [stale, {"id": "TAB-1", "type": "page", "title": "localhost", "url": "http://localhost:1455/auth/callback?code=FRESH&state=SECRET_STATE"}],
        ]
        proc = self.run_cli()
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertIn("1 more need reauth", proc.stdout)
        self.assertEqual(len(self.state.manual_callbacks), 1)
        self.assertIn("FRESH", self.state.manual_callbacks[0]["callbackUrl"])
        self.assertEqual(self.state.closed_tabs, ["TAB-1"])

    def test_timeout_exits_nonzero(self) -> None:
        self.state.accounts = [
            {"accountId": "acct-1", "email": "user@example.com", "status": "reauth_required"},
        ]
        self.state.tabs_sequence = [
            [{"id": "TAB-1", "type": "page", "title": "Sign in", "url": "https://auth.openai.com/login"}],
        ]
        proc = self.run_cli("--timeout", "0.2")
        self.assertEqual(proc.returncode, 1)
        self.assertIn("timed out", proc.stderr)

    def test_invalid_port_exits_two(self) -> None:
        cmd = [BIN, "--codex-port", "not-a-port"]
        if BIN.endswith(".py"):
            cmd = [sys.executable, *cmd]
        proc = subprocess.run(cmd, capture_output=True, text=True, check=False)
        self.assertEqual(proc.returncode, 2)


if __name__ == "__main__":
    unittest.main(verbosity=2)
