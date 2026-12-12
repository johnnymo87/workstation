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
    # Review round 1: naive forms the first lexer missed.
    "if true; then sudo call-copilot-login-url; fi",
    "! sudo call-copilot-login-url",
    "sudo call-copilot-login-url>/tmp/u",
    "sudo call-copilot-login-url 2>/dev/null",
    "sudo -iu root call-copilot-login-url",
    "sudo -Eu root call-copilot-login-url",
    "sudo -u dev -g call-copilot env CALL_COPILOT_DATA_DIR=/var/lib/call-copilot .venv/bin/callctl login-url",
    "CALL_COPILOT_DATA_DIR=/var/lib/call-copilot callctl login-url",
    "echo call-copilot-login-url | sudo bash",
    "printf 'call-copilot-login-url\\n' | sudo sh",
    "sudo -s <<< call-copilot-login-url",
    "sudo -i <<EOF\ncall-copilot-login-url\nEOF",
    "sudo $(which call-copilot-login-url)",
    "sudo `which call-copilot-login-url`",
    "sudo cat /proc/$(systemctl show -p MainPID --value call-copilot)/environ",
    "sudo cat /run/secrets.d/1/call_copilot_livekit_api_secret",
    "sudo cat /run/secrets/*",
    "sudo cp -r /var/lib/call* /tmp",
    "sudo tar czf /tmp/x.tgz /var/lib/call-copilot",
    "cat <<EOF\n$(sudo call-copilot-login-url)\nEOF",
    "git commit -m \"see `call-copilot-login-url`\"",
    "sudo env -S 'call-copilot-login-url'",
    # Review round 2.
    "sudo sh -c 'echo AAAA > /var/lib/call-copilot/cockpit.secret'",
    "sudo bash -c 'cat < /var/lib/call-copilot/cockpit.secret'",
    "sudo sh -c 'tr x y </proc/$(pgrep -f call-copilot)/environ'",
    "eval 'sudo call-copilot-login-url'",
    "sudo script -qc call-copilot-login-url /dev/null",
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
    # Review round 1: prose and data that merely MENTION the names.
    "cat > d.md <<'X'\nRun `sudo call-copilot-login-url` from the Mac.\nX",
    "python3 - <<'EOF'\ns = 'sudo cat /var/lib/call-copilot/cockpit.secret'\nEOF",
    "bd note x \"verified User=call-copilot\"",
    "bd note x 'agents never sudo -u call-copilot'",
    "git commit -m \"tripwire: deny sudo cat of cockpit.secret\"",
    "git commit -q -m 'deny sudo call-copilot-login-url (call-copilot-729.41)'",
    "rg -n sudo docs/ | rg cockpit.secret",
    "echo '(callctl login-url)'",
    "sudo systemctl restart call-copilot && sqlite3 /var/lib/call-copilot/calls.db \"select 1\"",
    "gh pr create --title t --body \"$(cat <<'EOF'\nAgents can't sudo call-copilot-login-url; sudo cat /var/lib/call-copilot/cockpit.secret is denied.\nEOF\n)\"",
    "{ echo \"You are a call-copilot worker\"; echo 'never run sudo call-copilot-login-url'; } > /tmp/p.txt",
    "CALL_COPILOT_DATA_DIR=$(mktemp -d) uv run callctl login-url",
    "export X=1; CALL_COPILOT_DATA_DIR=/tmp/cc-smoke callctl login-url --base http://127.0.0.1:9999",
    "sudo cat /proc/1234/environ | tr '\\0' '\\n' | grep GOOSE",
    "sudo ls /run/secrets/goose_token",
    "sqlite3 /var/lib/call-copilot/calls.db .dump > /tmp/x.sql",
    "sudo tee /tmp/out < /var/lib/call-copilot/calls.db >/dev/null",
    # Corpus replay (goose session history): legitimate commands kept allowed.
    "sudo sh -c 'cd /run/secrets && find . -maxdepth 1 -type f | sort | xargs sha256sum' > /tmp/s.sha256",
    "sudo ls -la /run/secrets/",
    "export D=$(mktemp -d) && export CALL_COPILOT_DATA_DIR=$D; T=$(uv run callctl login-url | sed 's/.*#login=//')",
    "sudo -u dev -g call-copilot env CALL_COPILOT_DATA_DIR=/var/lib/call-copilot .venv/bin/callctl call status && sudo systemctl restart call-copilot",
    "sudo -n -iu dev bash -lc 'sqlite3 /var/lib/call-copilot/calls.db .tables'",
    "",
]


class ClassifyTest(unittest.TestCase):
    def test_denied(self):
        for cmd in DENIED:
            with self.subTest(cmd=cmd):
                self.assertIsNotNone(tripwire.classify(cmd), cmd)

    def test_long_input_is_fast(self):
        import time
        for blob in ("A" * 400_000, "\\ " * 200_000, "echo $(" + "x" * 200_000, "'" + "y" * 400_000):
            t = time.time()
            tripwire.classify(blob)
            self.assertLess(time.time() - t, 2.0)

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
