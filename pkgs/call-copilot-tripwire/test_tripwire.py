#!/usr/bin/env python3
"""Tests for the call-copilot tripwire hook (bead call-copilot-729.41)."""

import json
import os
import subprocess
import sys
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

import tripwire  # noqa: E402

# The hook entry point (the wrapper owns the exit-code contract).
SCRIPT = os.environ.get("TRIPWIRE_BIN") or os.path.join(HERE, "call-copilot-tripwire.sh")

DENIED = [
    # Rule 1: the helper / callctl login-url in command position.
    "call-copilot-login-url",
    "sudo call-copilot-login-url",
    "sudo -E call-copilot-login-url",
    "sudo -u root call-copilot-login-url",
    "sudo /run/current-system/sw/bin/call-copilot-login-url",
    "sudo env FOO=1 call-copilot-login-url",
    "FOO=1 sudo call-copilot-login-url",
    "sudo bash -c 'call-copilot-login-url'",
    "sudo sh -lc \"call-copilot-login-url | tee /tmp/x\"",
    "cd /tmp && sudo call-copilot-login-url",
    "true; sudo call-copilot-login-url 2>&1 | head",
    "echo hi\nsudo call-copilot-login-url\n",
    "sudo bash <<'EOF'\ncall-copilot-login-url\nEOF",
    "URL=$(sudo call-copilot-login-url)",
    "sudo timeout 10 call-copilot-login-url",
    "sudo nohup setsid call-copilot-login-url",
    "doas call-copilot-login-url",
    "pkexec call-copilot-login-url",
    "sudo $(command -v call-copilot-login-url)",
    "~/projects/call-copilot-deploy/.venv/bin/callctl login-url",
    "callctl login-url",
    "sudo callctl login-url",
    "uv run callctl login-url",
    "sudo systemd-run --pipe --wait -p DynamicUser=no -- /x/.venv/bin/callctl login-url",
    "sudo su -c 'call-copilot-login-url'",
    "ssh devbox sudo call-copilot-login-url",
    "ssh -t devbox 'sudo call-copilot-login-url'",
    "ssh -o BatchMode=yes localhost \"sudo -u call-copilot id\"",
    # Rule 2: escalation + a secret path.
    "sudo cat /var/lib/call-copilot/cockpit.secret",
    "sudo -n cat /var/lib/call-copilot/cockpit.secret | xxd",
    "sudo cp /var/lib/call-copilot/cockpit.secret /tmp/s",
    "sudo ls -la /var/lib/call-copilot",
    "sudo sqlite3 /var/lib/call-copilot/calls.db .dump",
    "sudo bash -c 'cat cockpit.secret'",
    "cd /var/lib/call-copilot && sudo cat cockpit.secret",
    "sudo cat /run/secrets/rendered/call-copilot.env",
    "sudo cat /run/secrets/call_copilot_livekit_api_secret",
    "doas cat /var/lib/call-copilot/cockpit.secret",
    "su -c 'cat /var/lib/call-copilot/cockpit.secret'",
    "/run/wrappers/bin/sudo cat /var/lib/call-copilot/cockpit.secret",
    "sudo rm /var/lib/call-copilot/cockpit.secret",
    "sudo install -m 600 x /var/lib/call-copilot/cockpit.secret",
    # Rule 3: acting as the service user.
    "sudo -u call-copilot cat x",
    "sudo -ucall-copilot id",
    "sudo --user=call-copilot id",
    "sudo --user call-copilot id",
    "sudo -n -u call-copilot /x/callctl status",
    "sudo su call-copilot -s /bin/sh -c id",
    "sudo su - call-copilot",
    "sudo su -s /bin/bash call-copilot",
    "sudo runuser -u call-copilot -- id",
    "sudo setpriv --reuid=call-copilot --regid=call-copilot --init-groups id",
    "sudo setpriv --reuid call-copilot id",
    "sudo systemd-run --uid=call-copilot --pipe id",
    "sudo systemd-run -p User=call-copilot --pipe id",
    "sudo systemd-run --property=User=call-copilot --pipe id",
    "sudo run0 -u call-copilot id",
]

ALLOWED = [
    # Unrelated sudo use.
    "sudo systemctl restart goose-serve",
    "sudo nixos-rebuild switch --flake .#devbox",
    "sudo journalctl -u goose-serve -n 50",
    "sudo -u postgres psql -c 'select 1'",
    "sudo cat /etc/hosts",
    # The documented call-copilot deploy steps (docs/deploy.md).
    "sudo systemctl restart call-copilot",
    "systemctl is-active call-copilot",
    "sudo journalctl -u call-copilot -b | grep 'smoke OK'",
    "sudo journalctl -u call-copilot --since '5 min ago'",
    "sudo systemctl status call-copilot --no-pager",
    "~/projects/call-copilot-deploy/.venv/bin/callctl call status",
    "git -C ~/projects/call-copilot-deploy pull --ff-only && cd ~/projects/call-copilot-deploy && uv sync --frozen",
    "curl -s http://127.0.0.1:8740/api/health",
    # Unprivileged access to the shared data dir (dev is in the group).
    "ls -la /var/lib/call-copilot",
    "sqlite3 /var/lib/call-copilot/calls.db 'select count(*) from briefs'",
    # Searching and editing code that mentions the helper or the secret.
    "rg -n call-copilot-login-url hosts/ docs/",
    "grep -rn 'call-copilot-login-url' .",
    "git log -S call-copilot-login-url --oneline",
    "rg cockpit.secret src/",
    "sed -n 100,140p hosts/devbox/call-copilot.nix",
    "echo 'run: ssh -t devbox sudo call-copilot-login-url' > /dev/null",
    "bd note x \"Jonathan mints with ssh -t devbox sudo call-copilot-login-url\"",
    "callctl brief show 3",
    "ssh cloudbox 'sudo systemctl status goose-serve'",
    "ssh -t devbox",
    "nix build .#checks.aarch64-linux.call-copilot-tripwire-tests",
    "",
]


class ClassifyTest(unittest.TestCase):
    def test_denied(self):
        for cmd in DENIED:
            with self.subTest(cmd=cmd):
                self.assertIsNotNone(tripwire.classify(cmd), cmd)

    def test_allowed(self):
        for cmd in ALLOWED:
            with self.subTest(cmd=cmd):
                self.assertIsNone(tripwire.classify(cmd), cmd)


def run_hook(payload, raw=None):
    data = raw if raw is not None else json.dumps(payload)
    return subprocess.run(
        [SCRIPT],
        input=data, capture_output=True, text=True, timeout=30,
    )


class HookContractTest(unittest.TestCase):
    """The exit-code contract goose and Claude Code both read."""

    def test_goose_payload_denied(self):
        r = run_hook({"event": "PreToolUse", "session_id": "s", "tool_name": "shell",
                      "tool_input": {"command": "sudo call-copilot-login-url"}})
        self.assertEqual(r.returncode, 2)
        self.assertIn("call-copilot tripwire", r.stderr)
        self.assertEqual(r.stdout, "")

    def test_claude_payload_denied(self):
        r = run_hook({"hook_event_name": "PreToolUse", "tool_name": "Bash",
                      "tool_input": {"command": "sudo cat /var/lib/call-copilot/cockpit.secret"}})
        self.assertEqual(r.returncode, 2)
        self.assertIn("call-copilot tripwire", r.stderr)

    def test_allowed_is_silent_exit_0(self):
        r = run_hook({"tool_name": "shell", "tool_input": {"command": "sudo systemctl restart call-copilot"}})
        self.assertEqual((r.returncode, r.stdout, r.stderr), (0, "", ""))

    def test_crashing_classifier_allows(self):
        # A python that fails (here: exit 2, like a usage error) must ALLOW.
        import tempfile
        with tempfile.TemporaryDirectory() as d:
            fake = os.path.join(d, "call-copilot-tripwire.sh")
            with open(os.path.join(HERE, "call-copilot-tripwire.sh")) as f:
                body = f.read()
            with open(fake, "w") as f:
                f.write(body)
            with open(os.path.join(d, "tripwire.py"), "w") as f:
                f.write("import sys\nprint('DENY')\nsys.exit(2)\n")
            r = subprocess.run(["bash", fake], input=json.dumps(
                {"tool_input": {"command": "sudo call-copilot-login-url"}}),
                capture_output=True, text=True, timeout=30)
            self.assertEqual((r.returncode, r.stderr), (0, ""))

    def test_fail_open(self):
        for raw in ["", "not json", "[]", "{\"tool_input\": 5}", "{\"tool_input\": {\"command\": 7}}"]:
            with self.subTest(raw=raw):
                r = run_hook(None, raw=raw)
                self.assertEqual((r.returncode, r.stdout), (0, ""))


if __name__ == "__main__":
    unittest.main(verbosity=1)
