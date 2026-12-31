"""Strict tests for goose-cutover (L3a, bead workstation-6w7i.27.3)."""

from contextlib import contextmanager
import fcntl
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch
from typing import Any, Callable, Optional

sys.path.insert(0, str(Path(__file__).resolve().parent))
import goose_cutover


class RunResult:
    def __init__(self, rc: int, stdout: str = "", stderr: str = ""):
        self.rc = rc
        self.stdout = stdout
        self.stderr = stderr

    def __iter__(self):
        return iter((self.rc, self.stdout, self.stderr))


class FakeFlockContext:
    def __init__(self, runner: "FakeRunner", path: str, shared: bool, nonblocking: bool):
        self.runner = runner
        self.path = path
        self.shared = shared
        self.nonblocking = nonblocking

    def __enter__(self):
        if self.path in self.runner.flock_busy:
            raise BlockingIOError(f"Resource temporarily unavailable: {self.path}")
        if self.path in self.runner.locks_held and not self.shared:
            raise BlockingIOError(f"Resource locked: {self.path}")
        self.runner.locks_held.add(self.path)
        self.runner.lock_events.append(("acquire", self.path))
        return self

    def __exit__(self, exc_type, exc_val, exc_tb):
        if self.path in self.runner.locks_held:
            self.runner.locks_held.remove(self.path)
        self.runner.lock_events.append(("release", self.path))


class FakeRunner(goose_cutover.Runner):
    """STRICT FakeRunner: raises AssertionError on unexpected commands."""

    def __init__(self):
        self.files: dict[str, str] = {}
        self.links: dict[str, str] = {}
        self.env: dict[str, str] = {}
        self.calls: list[dict[str, Any]] = []
        self.cmd_handlers: list[
            tuple[
                Callable[[list[str], Optional[str], Optional[str]], bool],
                Callable[[list[str], Optional[str], Optional[dict[str, str]], Optional[str]], RunResult],
            ]
        ] = []
        self.sleep_calls: list[float] = []
        self.current_time: float = 1700000000.0
        self.locks_held: set[str] = set()
        self.flock_busy: set[str] = set()
        self.lock_events: list[tuple[str, str]] = []
        self.current_link_target = "/nix/store/old-goose"
        self.pr_state = "OPEN"
        self.honkd_pid = "777"
        self.goose_pid = "555"

    def run(
        self,
        argv: list[str],
        user: Optional[str] = None,
        env: Optional[dict[str, str]] = None,
        check: bool = True,
        timeout: Optional[float] = None,
        cwd: Optional[str] = None,
    ) -> RunResult:
        self.calls.append({
            "argv": list(argv),
            "user": user,
            "env": dict(env) if env else None,
            "check": check,
            "timeout": timeout,
            "cwd": cwd,
        })
        for pred, handler in self.cmd_handlers:
            if pred(argv, user, cwd):
                res = handler(argv, user, env, cwd)
                if check and res.rc != 0:
                    prog = argv[0] if argv else "command"
                    raise RuntimeError(f"{prog} failed (exit {res.rc}): {res.stderr.strip()[:1000]}")
                return res
        raise AssertionError(f"FakeRunner: unexpected command: {argv!r} (user={user}, cwd={cwd})")

    def read_file(self, path: str) -> str:
        if path not in self.files:
            raise FileNotFoundError(f"No such file: {path}")
        return self.files[path]

    def write_file(self, path: str, content: str) -> None:
        self.files[path] = content

    def exists(self, path: str) -> bool:
        return path in self.files or path in self.links

    def readlink(self, path: str) -> str:
        if path not in self.links:
            raise FileNotFoundError(f"No such link: {path}")
        return self.links[path]

    def replace_link(self, src: str, dst: str) -> None:
        if src not in self.links:
            raise FileNotFoundError(f"No such link: {src}")
        self.links[dst] = self.links.pop(src)

    def unlink(self, path: str) -> None:
        self.links.pop(path, None)
        self.files.pop(path, None)

    def listdir(self, path: str) -> list[str]:
        prefix = path.rstrip("/") + "/"
        entries = set()
        for p in list(self.files.keys()) + list(self.links.keys()):
            if p.startswith(prefix):
                rest = p[len(prefix):]
                name = rest.split("/")[0]
                entries.add(name)
        return sorted(list(entries))

    def now(self) -> float:
        return self.current_time

    def sleep(self, seconds: float) -> None:
        self.sleep_calls.append(seconds)
        self.current_time += seconds

    def flock(self, path: str, shared: bool = False, nonblocking: bool = True):
        return FakeFlockContext(self, path, shared, nonblocking)

    @contextmanager
    def hold_dev_lock(self, path: str):
        if path in self.flock_busy or path in self.locks_held:
            raise BlockingIOError(f"Dev lock {path} busy")
        self.locks_held.add(path)
        self.lock_events.append(("acquire_dev", path))
        try:
            yield
        finally:
            if path in self.locks_held:
                self.locks_held.remove(path)
            self.lock_events.append(("release_dev", path))

    def get_env(self, key: str, default: Optional[str] = None) -> Optional[str]:
        return self.env.get(key, default)


def setup_standard_runner() -> FakeRunner:
    runner = FakeRunner()
    runner.files["/proc/self/cgroup"] = "0::/system.slice/goose-cutover@prepare-902.service\n"
    runner.files["/proc/sys/kernel/hostname"] = "cloudbox\n"
    runner.env["INVOCATION_ID"] = "test-invocation-123"
    runner.env["GOOSE_HOST_REPORTS_DIR"] = "/var/lib/goose-cutover/host-reports"
    runner.env["GOOSE_CUTOVER_HOSTS"] = "devbox,mac"
    runner.env["HONK_BIN"] = "/home/dev/.nix-profile/bin/honk"
    runner.files["/run/secrets/github_api_token"] = "gh-secret-token\n"
    runner.files["/run/secrets/pigeon_goose_acp_token"] = "acp-secret-token\n"
    runner.files["/home/dev/.nix-profile/bin/goose-upgrade-probe"] = "binary"
    runner.files["/home/dev/.nix-profile/bin/honk"] = "binary"

    runner.files["/proc/555/cmdline"] = "/var/lib/goose/current/bin/goose\0"
    runner.links["/proc/555/exe"] = "/nix/store/cand-goose-1.54.0-patched.19/bin/goose"
    runner.links["/proc/777/exe"] = "/nix/store/cand-goose-1.54.0-patched.19/bin/goose"

    # Host reports
    runner.files["/var/lib/goose-cutover/host-reports/devbox.json"] = json.dumps({
        "host": "devbox",
        "ts": runner.current_time - 3600,
        "link_current": "/nix/store/devbox-goose",
        "honk_version": "0.5.0",
    })
    runner.files["/var/lib/goose-cutover/host-reports/mac.json"] = json.dumps({
        "host": "mac",
        "ts": runner.current_time - 3600,
        "link_current": "/nix/store/mac-goose",
        "honk_version": "0.5.0",
    })

    # Standard handlers
    def std_handler(argv: list[str], user: Optional[str], env: Optional[dict[str, str]], cwd: Optional[str]) -> RunResult:
        cmd = argv[0]

        if cmd == "goose-link":
            sub = argv[1]
            if sub == "status":
                return RunResult(0, f"current={runner.current_link_target}\nprevious=<none>\npinned=/nix/store/old-goose\npinned_is_current=yes\n")
            if sub == "set":
                runner.current_link_target = argv[2]
                return RunResult(0, f"goose-link: current={runner.current_link_target}\n")

        if cmd == "gh":
            if argv[1:3] == ["pr", "view"]:
                return RunResult(0, json.dumps({
                    "state": runner.pr_state,
                    "baseRefName": "main",
                    "labels": [{"name": "goose-upgrade"}],
                    "headRefOid": "headsha123",
                    "mergeable": "MERGEABLE",
                    "files": [{"path": "pkgs/goose/default.nix"}],
                    "statusCheckRollup": [{"name": "ci", "conclusion": "SUCCESS"}],
                    "mergeCommit": ({"oid": getattr(runner, "merge_commit", "mergesha123")}
                                    if getattr(runner, "merge_commit", "mergesha123") else None),
                }))
            if argv[1:3] == ["pr", "merge"]:
                runner.pr_state = "MERGED"
                return RunResult(0, "Merged\n")
            if argv[1:3] == ["pr", "edit"]:
                return RunResult(0, "Updated\n")
            if argv[1:3] == ["pr", "create"]:
                return RunResult(0, "https://github.com/johnnymo87/workstation/pull/999\n")

        if cmd == "git":
            if "rev-parse" in argv:
                if "origin/main" in argv:
                    return RunResult(0, "mainsha123\n")
                if "refs/remotes/origin/pr/902/merge^1" in argv:
                    return RunResult(0, "mainsha123\n")
            if "fetch" in argv:
                return RunResult(0, "")
            if "worktree" in argv:
                return RunResult(0, "")
            if "revert" in argv or "push" in argv:
                return RunResult(0, "")

        if cmd == "nix":
            if argv[1] == "build":
                for i, a in enumerate(argv):
                    if a == "--out-link":
                        target = argv[i + 1]
                        if "candidate" in target:
                            runner.links[target] = "/nix/store/cand-goose-1.54.0-patched.19"
                        elif "toplevel" in target:
                            runner.links[target] = "/nix/store/toplevel-123"
                        elif "hm" in target:
                            runner.links[target] = "/nix/store/hm-123"
                return RunResult(0, "")

        if cmd == "cfp-prefetch":
            runner.cfp_seeded = argv[1:]
            return RunResult(0, "cfp-prefetch: already seeded\n")

        if "goose-upgrade-probe" in cmd:
            return RunResult(0, "All probe checks passed\n")

        honk_bin = runner.get_env("HONK_BIN") or "/home/dev/.nix-profile/bin/honk"
        if cmd == honk_bin:
            if argv[1:3] == ["list", "--json"]:
                return RunResult(0, json.dumps([]))
            if argv[1] == "launch":
                return RunResult(0, "native=sess_123 gse=123 tag=goose-upgrade prompt=PONG\n")
            if argv[1] == "--version":
                return RunResult(0, "honk 0.5.0\n")

        if cmd == "timeout":
            if any(honk_bin in a for a in argv) and "tail" in argv:
                return RunResult(0, "Turn complete: PONG\n")

        if cmd == "sqlite3":
            if "SELECT max(id)" in " ".join(argv):
                return RunResult(0, "100\n")
            if ".backup" in " ".join(argv):
                for a in argv:
                    if a.startswith(".backup "):
                        runner.files[a.split(" ", 1)[1]] = "sqlite-backup"
                return RunResult(0, "")

        if cmd == "journalctl":
            if "stall-watch" in " ".join(argv):
                ts_ms = int(runner.current_time * 1000)
                return RunResult(0, json.dumps({"ts": ts_ms, "ok": True, "runs": 0, "coordinator": {"runs": 0}}) + "\n")
            if "honkd" in " ".join(argv):
                return RunResult(0, "Upstream control connection re-initialized successfully\n")

        if cmd == "curl":
            if "/status" in argv[-1]:
                return RunResult(0, '{"status":"ok"}\n')
            if any("/acp" in a for a in argv):
                return RunResult(0, json.dumps({
                    "id": 1,
                    "jsonrpc": "2.0",
                    "result": {"agentInfo": {"name": "goose", "version": "1.54.0"}}
                }))

        if cmd == "systemctl":
            if "is-active" in argv:
                return RunResult(3, "inactive\n")
            if "show" in argv:
                full = " ".join(argv)
                if "ExecMainStartTimestampMonotonic" in full:
                    return RunResult(0, "ExecMainStartTimestampMonotonic=1000\n")
                if "MainPID" in full:
                    if "honkd" in full:
                        return RunResult(0, "MainPID=777\n")
                    return RunResult(0, "MainPID=555\n")
                if "ExecStart" in full:
                    return RunResult(0, "ExecStart={ path=/nix/store/cand-goose-1.54.0-patched.19/bin/goose ; argv_0=goose }\n")
            if argv[1] == "start":
                return RunResult(0, "")
            if argv[1] == "stop":
                return RunResult(0, "")
            if argv[1] == "restart":
                return RunResult(0, "")
            if argv[1:3] == ["--user", "stop"]:
                return RunResult(0, "")
            if argv[1:3] == ["--user", "start"]:
                return RunResult(0, "")
            if argv[1:3] == ["--user", "restart"]:
                return RunResult(0, "")

        if cmd == "sudo":
            if argv[1:3] == ["systemctl", "start"]:
                return RunResult(0, "")

        if cmd == "flock":
            if argv[1:3] == ["-n", "/var/lib/goose-cutover/run.lock"]:
                return RunResult(0, "")

        if cmd == "readlink":
            if argv[-1] == "/nix/var/nix/profiles/system":
                return RunResult(0, "/nix/store/old-system-toplevel\n")
            if argv[-1] == "/proc/555/exe":
                return RunResult(0, "/nix/store/cand-goose-1.54.0-patched.19/bin/goose\n")
            if argv[-1] == "/proc/777/exe":
                return RunResult(0, "/nix/store/cand-goose-1.54.0-patched.19/bin/goose\n")

        if "switch-to-configuration" in cmd:
            return RunResult(0, "")

        if cmd == "nix-env":
            return RunResult(0, "")

        if "activate" in cmd:
            return RunResult(0, "")

        if "opencode-drift-alert" in cmd:
            return RunResult(0, "")

        if cmd == "rm":
            for target in argv[1:]:
                if not target.startswith("-"):
                    runner.files.pop(target, None)
                    runner.links.pop(target, None)
            return RunResult(0, "")

        raise AssertionError(f"Unhandled command in std_handler: {argv!r}")

    runner.cmd_handlers.append((lambda a, u, c: True, std_handler))
    return runner


class TestGooseCutover(unittest.TestCase):
    def test_strict_fakerunner_raises_on_unhandled_command(self):
        runner = FakeRunner()
        with self.assertRaises(AssertionError) as cm:
            runner.run(["unhandled-command", "foo"])
        self.assertIn("unhandled-command", str(cm.exception))

    def test_launcher_refuses_in_goose_serve_cgroup(self):
        runner = setup_standard_runner()
        runner.files["/proc/self/cgroup"] = "0::/system.slice/goose-serve.service\n"
        rc = goose_cutover.main(["prepare", "902"], runner=runner)
        self.assertEqual(rc, 2)
        self.assertFalse(any("systemctl" in c["argv"] for c in runner.calls))

    def test_launcher_refuses_in_goose_agent_scope(self):
        runner = setup_standard_runner()
        runner.files["/proc/self/cgroup"] = (
            "0::/user.slice/user-1000.slice/user@1000.service/goose.slice/"
            "goose-agent.slice/goose-agent-12-34.scope\n")
        rc = goose_cutover.main(["prepare", "902"], runner=runner)
        self.assertEqual(rc, 2)
        self.assertFalse(any("systemctl" in c["argv"] for c in runner.calls))

    def test_launcher_refuses_when_run_lock_busy(self):
        runner = setup_standard_runner()
        runner.cmd_handlers.insert(0, (
            lambda a, u, c: a[:3] == ["flock", "-n", "/var/lib/goose-cutover/run.lock"],
            lambda a, u, e, c: RunResult(1, "", "resource busy")
        ))
        rc = goose_cutover.main(["prepare", "902"], runner=runner)
        self.assertEqual(rc, 2)
        self.assertFalse(any("systemctl" in c["argv"] for c in runner.calls))

    def test_launcher_proceeds_when_run_lock_unopenable(self):
        # Fresh host: run.lock absent and not creatable by the caller (flock rc 66).
        runner = setup_standard_runner()
        runner.files["/proc/self/cgroup"] = "0::/user.slice/user-1000.slice/session-1.scope\n"
        runner.cmd_handlers.insert(0, (
            lambda a, u, c: a[:3] == ["flock", "-n", "/var/lib/goose-cutover/run.lock"],
            lambda a, u, e, c: RunResult(66, "", "cannot open lock file: Permission denied")
        ))
        rc = goose_cutover.main(["prepare", "902", "--dry-run", "--allow-noop"], runner=runner)
        self.assertEqual(rc, 0)
        self.assertTrue(any("systemctl" in c["argv"] for c in runner.calls))

    def test_launcher_starts_systemd_unit(self):
        runner = setup_standard_runner()
        runner.files["/proc/self/cgroup"] = "0::/user.slice/user-1000.slice/session-1.scope\n"
        rc = goose_cutover.main(["prepare", "902", "--dry-run", "--allow-noop"], runner=runner)
        self.assertEqual(rc, 0)
        started = [c["argv"] for c in runner.calls if "systemctl" in c["argv"]]
        self.assertTrue(any("goose-cutover@prepare-dry-noop-902.service" in " ".join(cmd) for cmd in started))

    def test_run_refuses_outside_unit_missing_invocation_id(self):
        runner = setup_standard_runner()
        runner.env.pop("INVOCATION_ID", None)
        rc = goose_cutover.main(["--run", "prepare-902"], runner=runner)
        self.assertEqual(rc, 2)

    def test_run_refuses_outside_unit_wrong_cgroup(self):
        runner = setup_standard_runner()
        runner.files["/proc/self/cgroup"] = "0::/user.slice/user-1000.slice/session-1.scope\n"
        rc = goose_cutover.main(["--run", "prepare-902"], runner=runner)
        self.assertEqual(rc, 2)

    def test_run_global_lock_busy(self):
        runner = setup_standard_runner()
        runner.flock_busy.add("/var/lib/goose-cutover/run.lock")
        rc = goose_cutover.main(["--run", "prepare-902"], runner=runner)
        self.assertEqual(rc, 1)

    def test_p1_hostname_not_cloudbox_fails(self):
        runner = setup_standard_runner()
        runner.files["/proc/sys/kernel/hostname"] = "devbox\n"
        rc = goose_cutover.main(["--run", "prepare-902"], runner=runner)
        self.assertNotEqual(rc, 0)

    def test_p1_goose_link_status_fails(self):
        runner = setup_standard_runner()
        runner.cmd_handlers.insert(0, (
            lambda a, u, c: a[:2] == ["goose-link", "status"],
            lambda a, u, e, c: RunResult(1, "", "failed")
        ))
        rc = goose_cutover.main(["--run", "prepare-902"], runner=runner)
        self.assertNotEqual(rc, 0)

    def test_p1_state_already_prepared_fails(self):
        runner = setup_standard_runner()
        runner.files["/var/lib/goose-cutover/state.json"] = json.dumps({"phase": "prepared", "pr": 901})
        rc = goose_cutover.main(["--run", "prepare-902"], runner=runner)
        self.assertNotEqual(rc, 0)

    def test_p1_state_already_deploying_fails(self):
        runner = setup_standard_runner()
        runner.files["/var/lib/goose-cutover/state.json"] = json.dumps({"phase": "deploying", "pr": 901})
        rc = goose_cutover.main(["--run", "prepare-902"], runner=runner)
        self.assertNotEqual(rc, 0)

    def test_p1_state_already_failed_refuses(self):
        runner = setup_standard_runner()
        runner.files["/var/lib/goose-cutover/state.json"] = json.dumps({"phase": "failed", "pr": 901, "step": "probe"})
        rc = goose_cutover.main(["--run", "prepare-902"], runner=runner)
        self.assertNotEqual(rc, 0)

    def test_p1_pr_not_open_fails(self):
        runner = setup_standard_runner()
        runner.cmd_handlers.insert(0, (
            lambda a, u, c: a[:3] == ["gh", "pr", "view"],
            lambda a, u, e, c: RunResult(0, json.dumps({
                "state": "CLOSED",
                "baseRefName": "main",
                "labels": [{"name": "goose-upgrade"}],
                "headRefOid": "h",
                "files": [{"path": "pkgs/goose/default.nix"}],
                "statusCheckRollup": [{"name": "ci", "conclusion": "SUCCESS"}],
            }))
        ))
        rc = goose_cutover.main(["--run", "prepare-902"], runner=runner)
        self.assertNotEqual(rc, 0)

    def test_p1_pr_base_not_main_fails(self):
        runner = setup_standard_runner()
        runner.cmd_handlers.insert(0, (
            lambda a, u, c: a[:3] == ["gh", "pr", "view"],
            lambda a, u, e, c: RunResult(0, json.dumps({
                "state": "OPEN",
                "baseRefName": "feature-branch",
                "labels": [{"name": "goose-upgrade"}],
                "headRefOid": "h",
                "files": [{"path": "pkgs/goose/default.nix"}],
                "statusCheckRollup": [{"name": "ci", "conclusion": "SUCCESS"}],
            }))
        ))
        rc = goose_cutover.main(["--run", "prepare-902"], runner=runner)
        self.assertNotEqual(rc, 0)

    def test_p1_pr_missing_goose_upgrade_label_fails(self):
        runner = setup_standard_runner()
        runner.cmd_handlers.insert(0, (
            lambda a, u, c: a[:3] == ["gh", "pr", "view"],
            lambda a, u, e, c: RunResult(0, json.dumps({
                "state": "OPEN",
                "baseRefName": "main",
                "labels": [{"name": "other-label"}],
                "headRefOid": "h",
                "files": [{"path": "pkgs/goose/default.nix"}],
                "statusCheckRollup": [{"name": "ci", "conclusion": "SUCCESS"}],
            }))
        ))
        rc = goose_cutover.main(["--run", "prepare-902"], runner=runner)
        self.assertNotEqual(rc, 0)

    def test_p1_goose_major_without_major_ok_fails(self):
        runner = setup_standard_runner()
        runner.cmd_handlers.insert(0, (
            lambda a, u, c: a[:3] == ["gh", "pr", "view"],
            lambda a, u, e, c: RunResult(0, json.dumps({
                "state": "OPEN",
                "baseRefName": "main",
                "labels": [{"name": "goose-upgrade"}, {"name": "goose-major"}],
                "headRefOid": "h",
                "files": [{"path": "pkgs/goose/default.nix"}],
                "statusCheckRollup": [{"name": "ci", "conclusion": "SUCCESS"}],
            }))
        ))
        rc = goose_cutover.main(["--run", "prepare-902"], runner=runner)
        self.assertNotEqual(rc, 0)

    def test_p1_goose_major_with_major_ok_passes(self):
        runner = setup_standard_runner()
        runner.cmd_handlers.insert(0, (
            lambda a, u, c: a[:3] == ["gh", "pr", "view"],
            lambda a, u, e, c: RunResult(0, json.dumps({
                "state": "OPEN",
                "baseRefName": "main",
                "labels": [{"name": "goose-upgrade"}, {"name": "goose-major"}, {"name": "goose-major-ok"}],
                "headRefOid": "headsha123",
                "mergeable": "MERGEABLE",
                "files": [{"path": "pkgs/goose/default.nix"}],
                "statusCheckRollup": [{"name": "ci", "conclusion": "SUCCESS"}],
                "mergeCommit": {"oid": "mergesha123"},
            }))
        ))
        rc = goose_cutover.main(["--run", "prepare-dry-902"], runner=runner)
        self.assertEqual(rc, 0)

    def test_p1_files_outside_pkgs_goose_without_config_ok_fails(self):
        runner = setup_standard_runner()
        runner.cmd_handlers.insert(0, (
            lambda a, u, c: a[:3] == ["gh", "pr", "view"],
            lambda a, u, e, c: RunResult(0, json.dumps({
                "state": "OPEN",
                "baseRefName": "main",
                "labels": [{"name": "goose-upgrade"}],
                "headRefOid": "h",
                "files": [{"path": "pkgs/goose/default.nix"}, {"path": "modules/goose-cutover.nix"}],
                "statusCheckRollup": [{"name": "ci", "conclusion": "SUCCESS"}],
            }))
        ))
        rc = goose_cutover.main(["--run", "prepare-902"], runner=runner)
        self.assertNotEqual(rc, 0)

    def test_p1_files_outside_pkgs_goose_with_config_ok_passes(self):
        runner = setup_standard_runner()
        runner.cmd_handlers.insert(0, (
            lambda a, u, c: a[:3] == ["gh", "pr", "view"],
            lambda a, u, e, c: RunResult(0, json.dumps({
                "state": "OPEN",
                "baseRefName": "main",
                "labels": [{"name": "goose-upgrade"}, {"name": "goose-config-ok"}],
                "headRefOid": "headsha123",
                "mergeable": "MERGEABLE",
                "files": [{"path": "pkgs/goose/default.nix"}, {"path": "modules/goose-cutover.nix"}],
                "statusCheckRollup": [{"name": "ci", "conclusion": "SUCCESS"}],
                "mergeCommit": {"oid": "mergesha123"},
            }))
        ))
        rc = goose_cutover.main(["--run", "prepare-dry-902"], runner=runner)
        self.assertEqual(rc, 0)

    def test_p1_empty_status_check_rollup_fails(self):
        runner = setup_standard_runner()
        runner.cmd_handlers.insert(0, (
            lambda a, u, c: a[:3] == ["gh", "pr", "view"],
            lambda a, u, e, c: RunResult(0, json.dumps({
                "state": "OPEN",
                "baseRefName": "main",
                "labels": [{"name": "goose-upgrade"}],
                "headRefOid": "h",
                "files": [{"path": "pkgs/goose/default.nix"}],
                "statusCheckRollup": [],
            }))
        ))
        rc = goose_cutover.main(["--run", "prepare-902"], runner=runner)
        self.assertNotEqual(rc, 0)

    def test_p1_checks_pending_or_failed_fails(self):
        runner = setup_standard_runner()
        runner.cmd_handlers.insert(0, (
            lambda a, u, c: a[:3] == ["gh", "pr", "view"],
            lambda a, u, e, c: RunResult(0, json.dumps({
                "state": "OPEN",
                "baseRefName": "main",
                "labels": [{"name": "goose-upgrade"}],
                "headRefOid": "h",
                "files": [{"path": "pkgs/goose/default.nix"}],
                "statusCheckRollup": [{"name": "ci", "conclusion": "FAILURE"}],
            }))
        ))
        rc = goose_cutover.main(["--run", "prepare-902"], runner=runner)
        self.assertNotEqual(rc, 0)

    def test_p1_hosts_ready_missing_report_fails_closed(self):
        runner = setup_standard_runner()
        runner.files.pop("/var/lib/goose-cutover/host-reports/devbox.json")
        rc = goose_cutover.main(["--run", "prepare-902"], runner=runner)
        self.assertNotEqual(rc, 0)

    def test_p1_hosts_ready_stale_report_fails_closed(self):
        runner = setup_standard_runner()
        runner.files["/var/lib/goose-cutover/host-reports/devbox.json"] = json.dumps({
            "host": "devbox",
            "ts": runner.current_time - (27 * 3600),
            "link_current": "/nix/store/devbox-goose",
            "honk_version": "0.5.0",
        })
        rc = goose_cutover.main(["--run", "prepare-902"], runner=runner)
        self.assertNotEqual(rc, 0)

    def test_p1_hosts_ready_old_consumer_report_fails_closed(self):
        runner = setup_standard_runner()
        runner.files["/var/lib/goose-cutover/host-reports/devbox.json"] = json.dumps({
            "host": "devbox",
            "ts": runner.current_time - 1000,
            "link_current": "<none>",
            "honk_version": "0.5.0",
        })
        rc = goose_cutover.main(["--run", "prepare-902"], runner=runner)
        self.assertNotEqual(rc, 0)

    def test_p1_hosts_ready_version_below_min_fails_closed(self):
        runner = setup_standard_runner()
        runner.env["GOOSE_MIN_HONK_VERSION"] = "0.6.0"
        rc = goose_cutover.main(["--run", "prepare-902"], runner=runner)
        self.assertNotEqual(rc, 0)

    def test_p1_hosts_ready_pass_applies_label_in_normal_run(self):
        runner = setup_standard_runner()
        rc = goose_cutover.main(["--run", "prepare-902"], runner=runner)
        self.assertEqual(rc, 0)
        label_calls = [c["argv"] for c in runner.calls if "pr" in c["argv"] and "edit" in c["argv"]]
        self.assertTrue(any("goose-hosts-ready" in cmd for cmd in label_calls))

    def test_p1_hosts_ready_pass_dry_run_does_not_apply_label(self):
        runner = setup_standard_runner()
        rc = goose_cutover.main(["--run", "prepare-dry-902"], runner=runner)
        self.assertEqual(rc, 0)
        label_calls = [c["argv"] for c in runner.calls if "pr" in c["argv"] and "edit" in c["argv"]]
        self.assertEqual(len(label_calls), 0)

    def test_p2_stale_merge_ref_fails(self):
        runner = setup_standard_runner()
        runner.cmd_handlers.insert(0, (
            lambda a, u, c: "refs/remotes/origin/pr/902/merge^1" in a,
            lambda a, u, e, c: RunResult(0, "oldparentsha\n")
        ))
        rc = goose_cutover.main(["--run", "prepare-902"], runner=runner)
        self.assertNotEqual(rc, 0)

    def test_p2_noop_refused_without_allow_noop(self):
        runner = setup_standard_runner()
        runner.current_link_target = "/nix/store/cand-goose-1.54.0-patched.19"
        rc = goose_cutover.main(["--run", "prepare-902"], runner=runner)
        self.assertNotEqual(rc, 0)

    def test_p2_noop_allowed_with_allow_noop(self):
        runner = setup_standard_runner()
        runner.current_link_target = "/nix/store/cand-goose-1.54.0-patched.19"
        rc = goose_cutover.main(["--run", "prepare-dry-noop-902"], runner=runner)
        self.assertEqual(rc, 0)

    def test_p3_probe_fail_stops_before_merge(self):
        runner = setup_standard_runner()
        runner.cmd_handlers.insert(0, (
            lambda a, u, c: "goose-upgrade-probe" in a[0],
            lambda a, u, e, c: RunResult(1, "", "probe failed badly")
        ))
        rc = goose_cutover.main(["--run", "prepare-902"], runner=runner)
        self.assertNotEqual(rc, 0)
        self.assertFalse(any("merge" in c["argv"] for c in runner.calls))

    def test_p4_merged_mismatch_fails(self):
        runner = setup_standard_runner()
        build_count = 0
        def nix_handler(a, u, e, c):
            nonlocal build_count
            if a[:2] == ["nix", "build"]:
                build_count += 1
                for i, arg in enumerate(a):
                    if arg == "--out-link":
                        link = a[i + 1]
                        if "candidate" in link:
                            if build_count > 1:
                                runner.links[link] = "/nix/store/different-candidate"
                            else:
                                runner.links[link] = "/nix/store/cand-goose-1.54.0-patched.19"
                        elif "toplevel" in link:
                            runner.links[link] = "/nix/store/toplevel-123"
                        elif "hm" in link:
                            runner.links[link] = "/nix/store/hm-123"
                return RunResult(0, "")
            raise AssertionError(f"unexpected nix command: {a}")
        runner.cmd_handlers.insert(0, (lambda a, u, c: a[:2] == ["nix", "build"], nix_handler))

        rc = goose_cutover.main(["--run", "prepare-902"], runner=runner)
        self.assertNotEqual(rc, 0)
        state = json.loads(runner.files.get("/var/lib/goose-cutover/state.json", "{}"))
        self.assertEqual(state.get("phase"), "failed")
        self.assertEqual(state.get("step"), "merged-mismatch")

    def test_resume_merged_on_merged_mismatch(self):
        runner = setup_standard_runner()
        runner.pr_state = "MERGED"
        runner.files["/var/lib/goose-cutover/state.json"] = json.dumps({
            "phase": "failed", "step": "merged-mismatch", "pr": 902,
        })
        rc = goose_cutover.main(["--run", "prepare-resume-902"], runner=runner)
        self.assertEqual(rc, 0)
        state = json.loads(runner.files["/var/lib/goose-cutover/state.json"])
        self.assertEqual(state["phase"], "prepared")
        self.assertEqual(state["merge_sha"], "mergesha123")
        self.assertFalse(any("pr" in c["argv"] and "merge" in c["argv"] for c in runner.calls))

    def test_resume_merged_refuses_without_merge_commit(self):
        runner = setup_standard_runner()
        runner.pr_state = "MERGED"
        runner.merge_commit = None
        rc = goose_cutover.main(["--run", "prepare-resume-902"], runner=runner)
        self.assertNotEqual(rc, 0)
        state = json.loads(runner.files.get("/var/lib/goose-cutover/state.json") or "{}")
        self.assertNotEqual(state.get("phase"), "prepared")

    def test_resume_merged_refuses_if_failed_step_not_merged_mismatch(self):
        runner = setup_standard_runner()
        runner.pr_state = "MERGED"
        runner.files["/var/lib/goose-cutover/state.json"] = json.dumps({
            "phase": "failed", "step": "probe", "pr": 902,
        })
        rc = goose_cutover.main(["--run", "prepare-resume-902"], runner=runner)
        self.assertNotEqual(rc, 0)

    def test_prepare_dry_run_issues_no_mutations(self):
        runner = setup_standard_runner()
        rc = goose_cutover.main(["--run", "prepare-dry-902"], runner=runner)
        self.assertEqual(rc, 0)
        for c in runner.calls:
            cmd_str = " ".join(c["argv"])
            self.assertFalse("gh pr merge" in cmd_str)
            self.assertFalse("switch-to-configuration switch" in cmd_str)
            self.assertFalse("nix-env" in cmd_str and "--set" in cmd_str)
            self.assertFalse("goose-link set" in cmd_str)
            self.assertFalse("systemctl restart" in cmd_str)
            self.assertFalse("systemctl stop" in cmd_str)
            self.assertFalse("gh pr edit" in cmd_str)

    def test_prepare_success_persists_state_and_notifies(self):
        runner = setup_standard_runner()
        rc = goose_cutover.main(["--run", "prepare-902"], runner=runner)
        self.assertEqual(rc, 0)
        state_content = runner.files.get("/var/lib/goose-cutover/state.json")
        self.assertIsNotNone(state_content)
        state = json.loads(state_content or "{}")
        self.assertEqual(state["phase"], "prepared")
        self.assertEqual(state["pr"], 902)
        self.assertEqual(state["candidate"], "/nix/store/cand-goose-1.54.0-patched.19")
        self.assertEqual(state["merge_sha"], "mergesha123")
        self.assertEqual(state["built_from"], "mainsha123")

    def test_prepare_seeds_cfp_as_dev_before_building_toplevel(self):
        # The nix-daemon carries no GitHub token (eternal-machinery-9zwwd): the
        # private cfp asset must be seeded, from the same tree, before the build.
        runner = setup_standard_runner()
        rc = goose_cutover.main(["--run", "prepare-902"], runner=runner)
        self.assertEqual(rc, 0)
        argvs = [c["argv"] for c in runner.calls]
        seed = [i for i, a in enumerate(argvs) if a and a[0] == "cfp-prefetch"]
        top = [i for i, a in enumerate(argvs) if a and a[0] == "nix" and any("system.build.toplevel" in x for x in a)]
        self.assertTrue(seed and top)
        self.assertLess(seed[0], top[0])
        s = argvs[seed[0]]
        self.assertEqual(s[1], "--flake")
        self.assertIn(s[2], argvs[top[0]][2])
        self.assertEqual(runner.calls[seed[0]].get("user"), "dev")

    def test_d1_refuses_if_phase_failed(self):
        runner = setup_standard_runner()
        runner.files["/var/lib/goose-cutover/state.json"] = json.dumps({
            "phase": "failed", "pr": 902,
        })
        rc = goose_cutover.main(["--run", "deploy-1"], runner=runner)
        self.assertNotEqual(rc, 0)

    def test_d3_reconcile_rebuilds_when_main_moved(self):
        runner = setup_standard_runner()
        runner.files["/var/lib/goose-cutover/state.json"] = json.dumps({
            "phase": "prepared", "pr": 902, "candidate": "/nix/store/cand-goose-1.54.0-patched.19",
            "toplevel": "/nix/store/top-old", "hm_package": "/nix/store/hm-old",
            "old_target": "/nix/store/old-goose", "merge_sha": "mergesha123", "built_from": "oldmainsha", "head_sha": "hsha",
        })
        runner.files["/nix/store/cand-goose-1.54.0-patched.19"] = "cand"
        runner.files["/nix/store/top-old"] = "top"
        runner.files["/nix/store/hm-old"] = "hm"

        def git_handler(a, u, e, c):
            if "rev-parse" in a:
                return RunResult(0, "newmainsha\n")
            if "fetch" in a or "worktree" in a:
                return RunResult(0, "")
            raise AssertionError(f"unexpected git command: {a}")
        runner.cmd_handlers.insert(0, (lambda a, u, c: a[0] == "git", git_handler))

        def nix_handler(a, u, e, c):
            if a[:2] == ["nix", "build"]:
                for i, arg in enumerate(a):
                    if arg == "--out-link":
                        link = a[i + 1]
                        if "candidate" in link:
                            runner.links[link] = "/nix/store/cand-goose-1.54.0-patched.19"
                        elif "toplevel" in link:
                            runner.links[link] = "/nix/store/top-new"
                        elif "hm" in link:
                            runner.links[link] = "/nix/store/hm-new"
                return RunResult(0, "")
            raise AssertionError(f"unexpected nix command: {a}")
        runner.cmd_handlers.insert(0, (lambda a, u, c: a[0] == "nix", nix_handler))

        ts_count = 1000
        def sys_handler(a, u, e, c):
            nonlocal ts_count
            if "ExecMainStartTimestampMonotonic" in " ".join(a):
                ts_count += 50
                return RunResult(0, f"ExecMainStartTimestampMonotonic={ts_count}\n")
            if "MainPID" in " ".join(a):
                if "honkd" in " ".join(a):
                    return RunResult(0, "MainPID=777\n")
                return RunResult(0, "MainPID=555\n")
            if "ExecStart" in " ".join(a):
                return RunResult(0, "ExecStart={ path=/nix/store/cand-goose-1.54.0-patched.19/bin/goose ; argv_0=goose }\n")
            if "is-active" in a:
                return RunResult(3, "inactive\n")
            return RunResult(0, "")
        runner.cmd_handlers.insert(0, (lambda a, u, c: a[0] == "systemctl", sys_handler))

        goose_cutover.check_quiet(runner)
        runner.current_time += 650

        rc = goose_cutover.main(["--run", "deploy-1"], runner=runner)
        self.assertEqual(rc, 0)
        state = json.loads(runner.files["/var/lib/goose-cutover/state.json"])
        self.assertEqual(state["built_from"], "newmainsha")
        self.assertEqual(state["merge_sha"], "mergesha123")  # merge_sha never overwritten!
        self.assertEqual(state["toplevel"], "/nix/store/top-new")
        # D3 rebuilds from a fresh origin/main: the cfp seed must precede it.
        argvs = [c["argv"] for c in runner.calls]
        seed = [i for i, a in enumerate(argvs) if a and a[0] == "cfp-prefetch"]
        top = [i for i, a in enumerate(argvs) if a and a[0] == "nix" and any("system.build.toplevel" in x for x in a)]
        self.assertTrue(seed and top)
        self.assertLess(seed[-1], top[-1])
        self.assertEqual(argvs[seed[-1]][2], argvs[top[-1]][2].split("#")[0])

    def test_d3_reconcile_fails_if_candidate_changed(self):
        runner = setup_standard_runner()
        runner.files["/var/lib/goose-cutover/state.json"] = json.dumps({
            "phase": "prepared", "pr": 902, "candidate": "/nix/store/cand-goose-1.54.0-patched.19",
            "toplevel": "/nix/store/top-old", "hm_package": "/nix/store/hm-old",
            "old_target": "/nix/store/old-goose", "merge_sha": "mergesha123", "built_from": "oldmainsha", "head_sha": "hsha",
        })
        runner.files["/nix/store/cand-goose-1.54.0-patched.19"] = "cand"
        runner.files["/nix/store/top-old"] = "top"
        runner.files["/nix/store/hm-old"] = "hm"

        def git_handler(a, u, e, c):
            if "rev-parse" in a:
                return RunResult(0, "newmainsha\n")
            if "diff" in a:
                return RunResult(0, "pkgs/goose/default.nix\0")
            if "fetch" in a or "worktree" in a:
                return RunResult(0, "")
            raise AssertionError(f"unexpected git command: {a}")
        runner.cmd_handlers.insert(0, (lambda a, u, c: a[0] == "git", git_handler))

        def nix_handler(a, u, e, c):
            if a[:2] == ["nix", "build"]:
                for i, arg in enumerate(a):
                    if arg == "--out-link":
                        link = a[i + 1]
                        if "candidate" in link:
                            runner.links[link] = "/nix/store/cand-different"
                        elif "toplevel" in link:
                            runner.links[link] = "/nix/store/top-new"
                        elif "hm" in link:
                            runner.links[link] = "/nix/store/hm-new"
                return RunResult(0, "")
            raise AssertionError(f"unexpected nix command: {a}")
        runner.cmd_handlers.insert(0, (lambda a, u, c: a[0] == "nix", nix_handler))

        goose_cutover.check_quiet(runner)
        runner.current_time += 650

        rc = goose_cutover.main(["--run", "deploy-1"], runner=runner)
        self.assertEqual(rc, 1)  # candidate changed is fatal exit 1
        state = json.loads(runner.files["/var/lib/goose-cutover/state.json"])
        self.assertEqual(state["phase"], "failed")
        self.assertEqual(state["step"], "merged-mismatch")

    def test_d3_reconcile_accepts_non_goose_candidate_drift_after_reprobe(self):
        runner = setup_standard_runner()
        old_cand = "/nix/store/cand-goose-1.54.0-patched.19"
        new_cand = "/nix/store/cand-goose-1.54.0-patched.20"
        runner.files["/var/lib/goose-cutover/state.json"] = json.dumps({
            "phase": "prepared", "pr": 902, "candidate": old_cand,
            "toplevel": "/nix/store/top-old", "hm_package": "/nix/store/hm-old",
            "old_target": "/nix/store/old-goose", "merge_sha": "mergesha123", "built_from": "oldmainsha", "head_sha": "hsha",
        })
        runner.files[old_cand] = "cand"
        runner.files[new_cand] = "cand"
        runner.files["/nix/store/top-old"] = "top"
        runner.files["/nix/store/hm-old"] = "hm"
        runner.links["/proc/555/exe"] = f"{new_cand}/bin/goose"
        runner.links["/proc/777/exe"] = f"{new_cand}/bin/goose"

        def git_handler(a, u, e, c):
            if "rev-parse" in a:
                return RunResult(0, "newmainsha\n")
            if "diff" in a:
                self.assertIn("--no-renames", a)
                self.assertIn("-z", a)
                return RunResult(0, "flake.lock\0")
            if "fetch" in a or "worktree" in a:
                return RunResult(0, "")
            raise AssertionError(f"unexpected git command: {a}")
        runner.cmd_handlers.insert(0, (lambda a, u, c: a[0] == "git", git_handler))

        def nix_handler(a, u, e, c):
            if a[:2] == ["nix", "build"]:
                for i, arg in enumerate(a):
                    if arg == "--out-link":
                        link = a[i + 1]
                        if "candidate" in link:
                            runner.links[link] = new_cand
                        elif "toplevel" in link:
                            runner.links[link] = "/nix/store/top-new"
                        elif "hm" in link:
                            runner.links[link] = "/nix/store/hm-new"
                return RunResult(0, "")
            raise AssertionError(f"unexpected nix command: {a}")
        runner.cmd_handlers.insert(0, (lambda a, u, c: a[0] == "nix", nix_handler))

        ts_count = 1000
        def sys_handler(a, u, e, c):
            nonlocal ts_count
            if "ExecMainStartTimestampMonotonic" in " ".join(a):
                ts_count += 50
                return RunResult(0, f"ExecMainStartTimestampMonotonic={ts_count}\n")
            if "MainPID" in " ".join(a):
                if "honkd" in " ".join(a):
                    return RunResult(0, "MainPID=777\n")
                return RunResult(0, "MainPID=555\n")
            if "ExecStart" in " ".join(a):
                return RunResult(0, f"ExecStart={{ path={new_cand}/bin/goose ; argv_0=goose }}\n")
            if "is-active" in a:
                return RunResult(3, "inactive\n")
            return RunResult(0, "")
        runner.cmd_handlers.insert(0, (lambda a, u, c: a[0] == "systemctl", sys_handler))

        goose_cutover.check_quiet(runner)
        runner.current_time += 650

        rc = goose_cutover.main(["--run", "deploy-1"], runner=runner)
        self.assertEqual(rc, 0)
        state = json.loads(runner.files["/var/lib/goose-cutover/state.json"])
        self.assertEqual(state["phase"], "deployed")
        self.assertEqual(state["candidate"], new_cand)
        self.assertEqual(state["built_from"], "newmainsha")

        # Probe invoked with new_cand/bin/goose --old-bin /var/lib/goose/current/bin/goose
        probe_calls = [c["argv"] for c in runner.calls if c["argv"] and "goose-upgrade-probe" in c["argv"][0]]
        self.assertTrue(any(
            c[1:] == [f"{new_cand}/bin/goose", "--old-bin", "/var/lib/goose/current/bin/goose"]
            for c in probe_calls
        ))

        # goose-link set called with new_cand
        goose_link_calls = [c["argv"] for c in runner.calls if c["argv"] and c["argv"][:2] == ["goose-link", "set"]]
        self.assertTrue(any(a[2] == new_cand for a in goose_link_calls))
        self.assertEqual(runner.current_link_target, new_cand)

        # deployed.json has store_path == new_cand
        deployed = json.loads(runner.files["/var/lib/goose-cutover/deployed.json"])
        self.assertEqual(deployed["store_path"], new_cand)

    def test_d3_reconcile_non_goose_drift_reprobe_failure_stays_prepared(self):
        runner = setup_standard_runner()
        old_cand = "/nix/store/cand-goose-1.54.0-patched.19"
        new_cand = "/nix/store/cand-goose-1.54.0-patched.20"
        runner.files["/var/lib/goose-cutover/state.json"] = json.dumps({
            "phase": "prepared", "pr": 902, "candidate": old_cand,
            "toplevel": "/nix/store/top-old", "hm_package": "/nix/store/hm-old",
            "old_target": "/nix/store/old-goose", "merge_sha": "mergesha123", "built_from": "oldmainsha", "head_sha": "hsha",
        })
        runner.files[old_cand] = "cand"
        runner.files[new_cand] = "cand"
        runner.files["/nix/store/top-old"] = "top"
        runner.files["/nix/store/hm-old"] = "hm"
        runner.links[f"{goose_cutover.GCROOTS_DIR}/candidate-902"] = old_cand
        runner.links[f"{goose_cutover.GCROOTS_DIR}/toplevel-902"] = "/nix/store/top-old"
        runner.links[f"{goose_cutover.GCROOTS_DIR}/hm-902"] = "/nix/store/hm-old"

        def git_handler(a, u, e, c):
            if "rev-parse" in a:
                return RunResult(0, "newmainsha\n")
            if "diff" in a:
                return RunResult(0, "flake.lock\0")
            if "fetch" in a or "worktree" in a:
                return RunResult(0, "")
            raise AssertionError(f"unexpected git command: {a}")
        runner.cmd_handlers.insert(0, (lambda a, u, c: a[0] == "git", git_handler))

        def nix_handler(a, u, e, c):
            if a[:2] == ["nix", "build"]:
                for i, arg in enumerate(a):
                    if arg == "--out-link":
                        link = a[i + 1]
                        if "candidate" in link:
                            runner.links[link] = new_cand
                        elif "toplevel" in link:
                            runner.links[link] = "/nix/store/top-new"
                        elif "hm" in link:
                            runner.links[link] = "/nix/store/hm-new"
                return RunResult(0, "")
            raise AssertionError(f"unexpected nix command: {a}")
        runner.cmd_handlers.insert(0, (lambda a, u, c: a[0] == "nix", nix_handler))

        def probe_handler(a, u, e, c):
            return RunResult(1, "", "probe check failed\n")
        runner.cmd_handlers.insert(0, (lambda a, u, c: "goose-upgrade-probe" in a[0], probe_handler))

        goose_cutover.check_quiet(runner)
        runner.current_time += 650

        rc = goose_cutover.main(["--run", "deploy-1"], runner=runner)
        self.assertEqual(rc, 0)
        state = json.loads(runner.files["/var/lib/goose-cutover/state.json"])
        self.assertEqual(state["phase"], "prepared")
        self.assertEqual(state["candidate"], old_cand)
        # Original GC roots preserved and temporary reconcile links cleaned up
        self.assertEqual(runner.links[f"{goose_cutover.GCROOTS_DIR}/candidate-902"], old_cand)
        self.assertEqual(runner.links[f"{goose_cutover.GCROOTS_DIR}/toplevel-902"], "/nix/store/top-old")
        self.assertEqual(runner.links[f"{goose_cutover.GCROOTS_DIR}/hm-902"], "/nix/store/hm-old")
        self.assertFalse(any(k.endswith(".reconcile") for k in runner.links))

        goose_link_set_calls = [c["argv"] for c in runner.calls if c["argv"] and c["argv"][:2] == ["goose-link", "set"]]
        self.assertEqual(len(goose_link_set_calls), 0)

    def test_d3_reconcile_git_diff_failure_aborts_merged_mismatch(self):
        runner = setup_standard_runner()
        old_cand = "/nix/store/cand-goose-1.54.0-patched.19"
        new_cand = "/nix/store/cand-goose-1.54.0-patched.20"
        runner.files["/var/lib/goose-cutover/state.json"] = json.dumps({
            "phase": "prepared", "pr": 902, "candidate": old_cand,
            "toplevel": "/nix/store/top-old", "hm_package": "/nix/store/hm-old",
            "old_target": "/nix/store/old-goose", "merge_sha": "mergesha123", "built_from": "oldmainsha", "head_sha": "hsha",
        })
        runner.files[old_cand] = "cand"
        runner.files[new_cand] = "cand"
        runner.files["/nix/store/top-old"] = "top"
        runner.files["/nix/store/hm-old"] = "hm"

        def git_handler(a, u, e, c):
            if "rev-parse" in a:
                return RunResult(0, "newmainsha\n")
            if "diff" in a:
                return RunResult(128, "", "fatal: bad revision\n")
            if "fetch" in a or "worktree" in a:
                return RunResult(0, "")
            raise AssertionError(f"unexpected git command: {a}")
        runner.cmd_handlers.insert(0, (lambda a, u, c: a[0] == "git", git_handler))

        def nix_handler(a, u, e, c):
            if a[:2] == ["nix", "build"]:
                for i, arg in enumerate(a):
                    if arg == "--out-link":
                        link = a[i + 1]
                        if "candidate" in link:
                            runner.links[link] = new_cand
                        elif "toplevel" in link:
                            runner.links[link] = "/nix/store/top-new"
                        elif "hm" in link:
                            runner.links[link] = "/nix/store/hm-new"
                return RunResult(0, "")
            raise AssertionError(f"unexpected nix command: {a}")
        runner.cmd_handlers.insert(0, (lambda a, u, c: a[0] == "nix", nix_handler))

        goose_cutover.check_quiet(runner)
        runner.current_time += 650

        rc = goose_cutover.main(["--run", "deploy-1"], runner=runner)
        self.assertEqual(rc, 1)
        state = json.loads(runner.files["/var/lib/goose-cutover/state.json"])
        self.assertEqual(state["phase"], "failed")
        self.assertEqual(state["step"], "merged-mismatch")

    def test_d2_stall_watch_active_or_activating_blocks(self):
        runner = setup_standard_runner()
        runner.cmd_handlers.insert(0, (
            lambda a, u, c: a[:3] == ["systemctl", "--user", "is-active"],
            lambda a, u, e, c: RunResult(0, "activating\n")
        ))
        quiet, reason = goose_cutover.check_quiet(runner)
        self.assertFalse(quiet)
        self.assertIn("activating", reason)

    def test_d2_missing_stall_watch_tick_blocks(self):
        runner = setup_standard_runner()
        runner.cmd_handlers.insert(0, (
            lambda a, u, c: a[0] == "journalctl",
            lambda a, u, e, c: RunResult(0, "plain text without json\n")
        ))
        quiet, reason = goose_cutover.check_quiet(runner)
        self.assertFalse(quiet)
        self.assertIn("no stall-watch tick found", reason)

    def test_d2_coordinator_runs_in_last_tick_do_not_block(self):
        # A finished coordinator run is not activity; one in flight shows as stall-watch.service active.
        runner = setup_standard_runner()
        runner.cmd_handlers.insert(0, (
            lambda a, u, c: a[0] == "journalctl" and "stall-watch" in " ".join(a),
            lambda a, u, e, c: RunResult(0, json.dumps({"ts": int(runner.current_time * 1000), "runs": 3, "coordinator": {"runs": 2}}) + "\n")
        ))
        goose_cutover.check_quiet(runner)
        runner.current_time += 601
        quiet, reason = goose_cutover.check_quiet(runner)
        self.assertTrue(quiet, reason)

    def test_d2_sessions_query_ignores_coordinator_sessions_and_their_delegates(self):
        import sqlite3
        db = sqlite3.connect(":memory:")
        db.executescript(
            "CREATE TABLE sessions (id TEXT, working_dir TEXT, parent_session_id TEXT);"
            "CREATE TABLE messages (id INTEGER, session_id TEXT, role TEXT, content_json TEXT);"
        )
        coord = goose_cutover.COORD_SESSIONS_DIR + "goose-1792618687746"
        db.executemany("INSERT INTO sessions VALUES (?, ?, ?)", [
            ("worker", "/home/dev/projects/honk", None),
            ("worker-sub", "/home/dev/projects/honk", "worker"),
            ("coord", coord, None),
            ("coord-sub", "/home/dev/projects/x", "coord"),
            ("coord-sub-sub", "/home/dev/projects/x", "coord-sub"),
        ])
        q = lambda: db.execute(goose_cutover.NON_COORDINATOR_MAX_ID_SQL).fetchone()[0]
        text = lambda t: json.dumps([{"type": "text", "text": t}], separators=(",", ":"))
        tool = json.dumps([{"type": "toolResponse", "id": "t"}])
        add = lambda rows: db.executemany("INSERT INTO messages VALUES (?, ?, ?, ?)", rows)
        add([(1, "worker", "user", text("hi")), (2, "worker-sub", "assistant", text("ok"))])
        self.assertEqual(q(), 2)
        add([
            (3, "coord", "user", text("[sw wake run=abc] tick")),
            (4, "coord", "user", text('<swarm_message v="1" kind="chat">x</swarm_message>')),
            (5, "coord", "assistant", text("working")),
            (6, "coord", "user", tool),
            (7, "coord-sub", "user", text("delegated")),
            (8, "coord-sub-sub", "assistant", text("done")),
        ])
        self.assertEqual(q(), 2)
        add([(9, "coord", "user", text("Jonathan here: what's the state?"))])
        self.assertEqual(q(), 9)
        add([(10, "worker", "assistant", text("more"))])
        self.assertEqual(q(), 10)

    def test_d2_failed_sessions_query_blocks(self):
        runner = setup_standard_runner()
        runner.cmd_handlers.insert(0, (
            lambda a, u, c: a[0] == "sqlite3",
            lambda a, u, e, c: RunResult(1, "", "Error: no such column: working_dir"),
        ))
        goose_cutover.check_quiet(runner)
        runner.current_time += 601
        quiet, reason = goose_cutover.check_quiet(runner)
        self.assertFalse(quiet)
        self.assertIn("query failed", reason)

    def test_d2_sessions_db_changing_blocks(self):
        runner = setup_standard_runner()
        val = 100
        def sqlite_handler(a, u, e, c):
            nonlocal val
            val += 1
            return RunResult(0, f"{val}\n")
        runner.cmd_handlers.insert(0, (lambda a, u, c: a[0] == "sqlite3", sqlite_handler))
        quiet, reason = goose_cutover.check_quiet(runner)
        self.assertFalse(quiet)

    def test_d2_cgroup_oom_score_adj_blocks(self):
        runner = setup_standard_runner()
        goose_cutover.check_quiet(runner)
        runner.current_time += 601
        runner.files["/sys/fs/cgroup/system.slice/goose-serve.service/cgroup.procs"] = "1234\n"
        runner.files["/proc/1234/oom_score_adj"] = "600\n"
        quiet, reason = goose_cutover.check_quiet(runner)
        self.assertFalse(quiet)
        self.assertIn("oom_score_adj", reason)

    def test_d2_goose_agent_scope_blocks(self):
        runner = setup_standard_runner()
        goose_cutover.check_quiet(runner)
        runner.current_time += 601
        sl = goose_cutover.GOOSE_AGENT_SLICE_CGROUP
        runner.files[f"{sl}/goose-agent-77-1.scope/cgroup.procs"] = ""
        runner.files[f"{sl}/memory.max"] = "max\n"
        quiet, reason = goose_cutover.check_quiet(runner)
        self.assertNotIn("goose-agent", reason or "", "an EMPTY scope is not busy")
        runner.files[f"{sl}/goose-agent-78-2.scope/cgroup.procs"] = "4321\n"
        quiet, reason = goose_cutover.check_quiet(runner)
        self.assertFalse(quiet)
        self.assertIn("goose-agent-78-2.scope", reason)

    def test_d2_honk_running_blocks(self):
        runner = setup_standard_runner()
        goose_cutover.check_quiet(runner)
        runner.current_time += 601
        honk_bin = runner.get_env("HONK_BIN") or "/home/dev/.nix-profile/bin/honk"
        runner.cmd_handlers.insert(0, (
            lambda a, u, c: a[:3] == [honk_bin, "list", "--json"],
            lambda a, u, e, c: RunResult(0, json.dumps([{"sessionId": "s1", "running": True, "pendingRequests": 0}]))
        ))
        quiet, reason = goose_cutover.check_quiet(runner)
        self.assertFalse(quiet)
        self.assertIn("busy", reason)

    def test_d2_honk_pending_requests_blocks(self):
        runner = setup_standard_runner()
        goose_cutover.check_quiet(runner)
        runner.current_time += 601
        honk_bin = runner.get_env("HONK_BIN") or "/home/dev/.nix-profile/bin/honk"
        runner.cmd_handlers.insert(0, (
            lambda a, u, c: a[:3] == [honk_bin, "list", "--json"],
            lambda a, u, e, c: RunResult(0, json.dumps([{"sessionId": "s1", "running": False, "pendingRequests": 2}]))
        ))
        quiet, reason = goose_cutover.check_quiet(runner)
        self.assertFalse(quiet)
        self.assertIn("busy", reason)

    def test_d2_honk_unknown_shape_blocks(self):
        runner = setup_standard_runner()
        goose_cutover.check_quiet(runner)
        runner.current_time += 601
        honk_bin = runner.get_env("HONK_BIN") or "/home/dev/.nix-profile/bin/honk"
        runner.cmd_handlers.insert(0, (
            lambda a, u, c: a[:3] == [honk_bin, "list", "--json"],
            lambda a, u, e, c: RunResult(0, "Not JSON at all")
        ))
        quiet, reason = goose_cutover.check_quiet(runner)
        self.assertFalse(quiet)
        self.assertIn("unknown shape", reason)

    def test_d2_all_quiet_passes_after_10min(self):
        runner = setup_standard_runner()
        goose_cutover.check_quiet(runner)
        runner.current_time += 601
        quiet, reason = goose_cutover.check_quiet(runner)
        self.assertTrue(quiet, f"Expected quiet but got: {reason}")

    def test_d2_timeout_2h_keeps_prepared_and_exits_0(self):
        runner = setup_standard_runner()
        runner.files["/var/lib/goose-cutover/state.json"] = json.dumps({
            "phase": "prepared", "pr": 902, "candidate": "/nix/store/cand", "toplevel": "/nix/store/top", "hm_package": "/nix/store/hm",
            "old_target": "/nix/store/old-goose", "merge_sha": "mainsha123", "built_from": "mainsha123", "head_sha": "hsha",
        })
        runner.files["/nix/store/cand"] = "cand"
        runner.files["/nix/store/top"] = "top"
        runner.files["/nix/store/hm"] = "hm"
        runner.cmd_handlers.insert(0, (
            lambda a, u, c: a[:3] == ["systemctl", "--user", "is-active"],
            lambda a, u, e, c: RunResult(0, "active\n")
        ))
        rc = goose_cutover.main(["--run", "deploy-1"], runner=runner)
        self.assertEqual(rc, 0)
        state = json.loads(runner.files["/var/lib/goose-cutover/state.json"])
        self.assertEqual(state["phase"], "prepared")

    def test_d2_refuses_with_less_than_60min_left(self):
        runner = setup_standard_runner()
        runner.files["/var/lib/goose-cutover/state.json"] = json.dumps({
            "phase": "prepared", "pr": 902, "candidate": "/nix/store/cand", "toplevel": "/nix/store/top", "hm_package": "/nix/store/hm",
            "old_target": "/nix/store/old-goose", "merge_sha": "mainsha123", "built_from": "mainsha123", "head_sha": "hsha",
        })
        runner.files["/nix/store/cand"] = "cand"
        runner.files["/nix/store/top"] = "top"
        runner.files["/nix/store/hm"] = "hm"
        runner.env["GOOSE_CUTOVER_START_TIME"] = str(runner.now() - 4.5 * 3600)
        rc = goose_cutover.main(["--run", "deploy-1"], runner=runner)
        self.assertEqual(rc, 0)
        state = json.loads(runner.files["/var/lib/goose-cutover/state.json"])
        self.assertEqual(state["phase"], "prepared")

    def test_d3_lock_busy_returns_to_d2_polling(self):
        runner = setup_standard_runner()
        runner.files["/var/lib/goose-cutover/state.json"] = json.dumps({
            "phase": "prepared", "pr": 902, "candidate": "/nix/store/cand", "toplevel": "/nix/store/top", "hm_package": "/nix/store/hm",
            "old_target": "/nix/store/old-goose", "merge_sha": "mainsha123", "built_from": "mainsha123", "head_sha": "hsha",
        })
        runner.files["/nix/store/cand"] = "cand"
        runner.files["/nix/store/top"] = "top"
        runner.files["/nix/store/hm"] = "hm"
        goose_cutover.check_quiet(runner)
        runner.current_time += 650

        runner.flock_busy.add("/tmp/reset-workspace.lock")
        rc = goose_cutover.main(["--run", "deploy-1"], runner=runner)
        self.assertEqual(rc, 0)
        state = json.loads(runner.files["/var/lib/goose-cutover/state.json"])
        self.assertEqual(state["phase"], "prepared")
        self.assertFalse(any("revert" in c["argv"] for c in runner.calls))

    def test_d3_dev_lock_helper_error_fails_loud_and_stays_prepared(self):
        runner = setup_standard_runner()
        runner.files["/var/lib/goose-cutover/state.json"] = json.dumps({
            "phase": "prepared", "pr": 902, "candidate": "/nix/store/cand", "toplevel": "/nix/store/top", "hm_package": "/nix/store/hm",
            "old_target": "/nix/store/old-goose", "merge_sha": "mainsha123", "built_from": "mainsha123", "head_sha": "hsha",
        })
        for f in ("cand", "top", "hm"):
            runner.files[f"/nix/store/{f}"] = f
        goose_cutover.check_quiet(runner)
        runner.current_time += 650
        def broken(path):
            raise RuntimeError("Dev lock helper failed (rc=69): flock: failed to execute sh")
        runner.hold_dev_lock = broken
        rc = goose_cutover.main(["--run", "deploy-1"], runner=runner)
        self.assertNotEqual(rc, 0)
        state = json.loads(runner.files["/var/lib/goose-cutover/state.json"])
        self.assertEqual(state["phase"], "prepared")
        self.assertFalse(any(c["argv"][:2] == ["systemctl", "restart"] for c in runner.calls))
        self.assertFalse(any("revert" in c["argv"] for c in runner.calls))

    def test_quiet_reason_kind_drops_ids(self):
        k = goose_cutover.quiet_reason_kind
        self.assertEqual(k("honk session 20261122_12 is busy (running=True)"),
                         k("honk session 20261121_3 is busy (running=True)"))
        self.assertNotEqual(k("goose-serve PID 12 has oom_score_adj=500 >= 500"),
                            k("sessions.db max(id)=9 unchanged for only 30s < 600s"))

    def test_d3_stall_watch_wait_timeout_is_pre_d5_failure(self):
        runner = setup_standard_runner()
        runner.files["/var/lib/goose-cutover/state.json"] = json.dumps({
            "phase": "prepared", "pr": 902, "candidate": "/nix/store/cand", "toplevel": "/nix/store/top", "hm_package": "/nix/store/hm",
            "old_target": "/nix/store/old-goose", "merge_sha": "mainsha123", "built_from": "mainsha123", "head_sha": "hsha",
        })
        runner.files["/nix/store/cand"] = "cand"
        runner.files["/nix/store/top"] = "top"
        runner.files["/nix/store/hm"] = "hm"
        goose_cutover.check_quiet(runner)
        runner.current_time += 650

        active_calls = 0
        def act_handler(a, u, e, c):
            nonlocal active_calls
            active_calls += 1
            if active_calls > 1:
                return RunResult(0, "activating\n")
            return RunResult(3, "inactive\n")
        runner.cmd_handlers.insert(0, (lambda a, u, c: a[:3] == ["systemctl", "--user", "is-active"], act_handler))

        rc = goose_cutover.main(["--run", "deploy-1"], runner=runner)
        self.assertEqual(rc, 0)
        state = json.loads(runner.files["/var/lib/goose-cutover/state.json"])
        self.assertEqual(state["phase"], "prepared")
        self.assertFalse(any("revert" in c["argv"] for c in runner.calls))

    def test_d4_dry_activate_stderr_parsing(self):
        runner = setup_standard_runner()
        runner.files["/var/lib/goose-cutover/state.json"] = json.dumps({
            "phase": "prepared", "pr": 902, "candidate": "/nix/store/cand", "toplevel": "/nix/store/top", "hm_package": "/nix/store/hm",
            "old_target": "/nix/store/old-goose", "merge_sha": "mainsha123", "built_from": "mainsha123", "head_sha": "hsha",
        })
        runner.files["/nix/store/cand"] = "cand"
        runner.files["/nix/store/top"] = "top"
        runner.files["/nix/store/hm"] = "hm"
        goose_cutover.check_quiet(runner)
        runner.current_time += 650

        runner.cmd_handlers.insert(0, (
            lambda a, u, c: "switch-to-configuration" in a[0] and "dry-activate" in a,
            lambda a, u, e, c: RunResult(0, "", "would stop the following units: rogue.service\n")
        ))
        rc = goose_cutover.main(["--run", "deploy-1"], runner=runner)
        self.assertEqual(rc, 0)
        state = json.loads(runner.files["/var/lib/goose-cutover/state.json"])
        self.assertEqual(state["phase"], "prepared")
        self.assertFalse(any("revert" in c["argv"] for c in runner.calls))

    def test_d4_dry_activate_allowlist_refusal_exits_0_no_rollback(self):
        runner = setup_standard_runner()
        runner.files["/var/lib/goose-cutover/state.json"] = json.dumps({
            "phase": "prepared", "pr": 902, "candidate": "/nix/store/cand", "toplevel": "/nix/store/top", "hm_package": "/nix/store/hm",
            "old_target": "/nix/store/old-goose", "merge_sha": "mainsha123", "built_from": "mainsha123", "head_sha": "hsha",
        })
        runner.files["/nix/store/cand"] = "cand"
        runner.files["/nix/store/top"] = "top"
        runner.files["/nix/store/hm"] = "hm"
        goose_cutover.check_quiet(runner)
        runner.current_time += 650

        runner.cmd_handlers.insert(0, (
            lambda a, u, c: "switch-to-configuration" in a[0] and "dry-activate" in a,
            lambda a, u, e, c: RunResult(0, "would restart the following units: unexpected.service\n", "")
        ))
        rc = goose_cutover.main(["--run", "deploy-1"], runner=runner)
        self.assertEqual(rc, 0)
        state = json.loads(runner.files["/var/lib/goose-cutover/state.json"])
        self.assertEqual(state["phase"], "prepared")
        self.assertFalse(any("revert" in c["argv"] for c in runner.calls))

    def test_d4_backup_failure_is_fatal_pre_d5(self):
        runner = setup_standard_runner()
        runner.files["/var/lib/goose-cutover/state.json"] = json.dumps({
            "phase": "prepared", "pr": 902, "candidate": "/nix/store/cand", "toplevel": "/nix/store/top", "hm_package": "/nix/store/hm",
            "old_target": "/nix/store/old-goose", "merge_sha": "mainsha123", "built_from": "mainsha123", "head_sha": "hsha",
        })
        runner.files["/nix/store/cand"] = "cand"
        runner.files["/nix/store/top"] = "top"
        runner.files["/nix/store/hm"] = "hm"
        goose_cutover.check_quiet(runner)
        runner.current_time += 650

        runner.cmd_handlers.insert(0, (
            lambda a, u, c: a[0] == "sqlite3" and ".backup" in " ".join(a),
            lambda a, u, e, c: RunResult(1, "", "sqlite disk error")
        ))
        rc = goose_cutover.main(["--run", "deploy-1"], runner=runner)
        self.assertEqual(rc, 0)
        state = json.loads(runner.files["/var/lib/goose-cutover/state.json"])
        self.assertEqual(state["phase"], "prepared")
        self.assertFalse(any("revert" in c["argv"] for c in runner.calls))

    def test_deploy_dry_run_issues_no_mutating_commands(self):
        runner = setup_standard_runner()
        runner.files["/var/lib/goose-cutover/state.json"] = json.dumps({
            "phase": "prepared", "pr": 902, "candidate": "/nix/store/cand", "toplevel": "/nix/store/top", "hm_package": "/nix/store/hm",
            "old_target": "/nix/store/old-goose", "merge_sha": "mainsha123", "built_from": "mainsha123", "head_sha": "hsha",
        })
        runner.files["/nix/store/cand"] = "cand"
        runner.files["/nix/store/top"] = "top"
        runner.files["/nix/store/hm"] = "hm"
        rc = goose_cutover.main(["--run", "deploy-dry-1"], runner=runner)
        self.assertEqual(rc, 0)
        for c in runner.calls:
            cmd_str = " ".join(c["argv"])
            self.assertFalse("switch-to-configuration switch" in cmd_str)
            self.assertFalse("nix-env" in cmd_str and "--set" in cmd_str)
            self.assertFalse("goose-link set" in cmd_str)
            self.assertFalse("systemctl restart" in cmd_str)
            self.assertFalse("systemctl stop" in cmd_str)

    def test_deploy_success_writes_deployed_json_and_notifies(self):
        runner = setup_standard_runner()
        runner.files["/var/lib/goose-cutover/state.json"] = json.dumps({
            "phase": "prepared", "pr": 902, "candidate": "/nix/store/cand-goose-1.54.0-patched.19",
            "toplevel": "/nix/store/top", "hm_package": "/nix/store/hm",
            "old_target": "/nix/store/old-goose", "merge_sha": "mainsha123", "built_from": "mainsha123", "head_sha": "hsha",
        })
        runner.files["/nix/store/cand-goose-1.54.0-patched.19"] = "cand"
        runner.files["/nix/store/top"] = "top"
        runner.files["/nix/store/hm"] = "hm"

        goose_cutover.check_quiet(runner)
        runner.current_time += 650

        ts_count = 1000
        def sys_handler(a, u, e, c):
            nonlocal ts_count
            if "ExecMainStartTimestampMonotonic" in " ".join(a):
                ts_count += 50
                return RunResult(0, f"ExecMainStartTimestampMonotonic={ts_count}\n")
            if "MainPID" in " ".join(a):
                if "honkd" in " ".join(a):
                    return RunResult(0, "MainPID=777\n")
                return RunResult(0, "MainPID=555\n")
            if "ExecStart" in " ".join(a):
                return RunResult(0, "ExecStart={ path=/nix/store/cand-goose-1.54.0-patched.19/bin/goose ; argv_0=goose }\n")
            if "is-active" in a:
                return RunResult(3, "inactive\n")
            return RunResult(0, "")
        runner.cmd_handlers.insert(0, (lambda a, u, c: a[0] == "systemctl", sys_handler))

        rc = goose_cutover.main(["--run", "deploy-1"], runner=runner)
        self.assertEqual(rc, 0)
        deployed_content = runner.files.get("/var/lib/goose-cutover/deployed.json")
        self.assertIsNotNone(deployed_content)
        deployed = json.loads(deployed_content or "{}")
        self.assertEqual(deployed["pr"], 902)
        self.assertEqual(deployed["version"], "1.54.0")
        state = json.loads(runner.files["/var/lib/goose-cutover/state.json"])
        self.assertEqual(state["phase"], "deployed")

    def test_honkd_restart_when_binary_changed(self):
        runner = setup_standard_runner()
        runner.files["/var/lib/goose-cutover/state.json"] = json.dumps({
            "phase": "prepared", "pr": 902, "candidate": "/nix/store/cand-goose-1.54.0-patched.19",
            "toplevel": "/nix/store/top", "hm_package": "/nix/store/hm",
            "old_target": "/nix/store/old-goose", "merge_sha": "mainsha123", "built_from": "mainsha123", "head_sha": "hsha",
        })
        runner.files["/nix/store/cand-goose-1.54.0-patched.19"] = "cand"
        runner.files["/nix/store/top"] = "top"
        runner.files["/nix/store/hm"] = "hm"
        goose_cutover.check_quiet(runner)
        runner.current_time += 650

        runner.links["/proc/777/exe"] = "/nix/store/cand-old-goose/bin/goose"

        ts_count = 1000
        def sys_handler(a, u, e, c):
            nonlocal ts_count
            if "ExecMainStartTimestampMonotonic" in " ".join(a):
                ts_count += 50
                return RunResult(0, f"ExecMainStartTimestampMonotonic={ts_count}\n")
            if "MainPID" in " ".join(a):
                if "honkd" in " ".join(a):
                    return RunResult(0, "MainPID=777\n")
                return RunResult(0, "MainPID=555\n")
            if "ExecStart" in " ".join(a):
                return RunResult(0, "ExecStart={ path=/nix/store/cand-goose-1.54.0-patched.19/bin/goose ; argv_0=goose }\n")
            if "is-active" in a:
                return RunResult(3, "inactive\n")
            return RunResult(0, "")
        runner.cmd_handlers.insert(0, (lambda a, u, c: a[0] == "systemctl", sys_handler))

        def j_handler(a, u, e, c):
            if "honkd" in " ".join(a):
                return RunResult(0, "listening on :4081\n")
            if "stall-watch" in " ".join(a):
                return RunResult(0, json.dumps({"ts": int(runner.current_time * 1000), "ok": True, "runs": 0}) + "\n")
            return RunResult(0, "")
        runner.cmd_handlers.insert(0, (lambda a, u, c: a[0] == "journalctl", j_handler))

        rc = goose_cutover.main(["--run", "deploy-1"], runner=runner)
        self.assertEqual(rc, 0)
        honkd_restarts = [c["argv"] for c in runner.calls if "restart" in c["argv"] and "honkd" in c["argv"]]
        self.assertEqual(len(honkd_restarts), 1)

    def test_honkd_no_restart_when_same_binary(self):
        runner = setup_standard_runner()
        runner.files["/var/lib/goose-cutover/state.json"] = json.dumps({
            "phase": "prepared", "pr": 902, "candidate": "/nix/store/cand-goose-1.54.0-patched.19",
            "toplevel": "/nix/store/top", "hm_package": "/nix/store/hm",
            "old_target": "/nix/store/old-goose", "merge_sha": "mainsha123", "built_from": "mainsha123", "head_sha": "hsha",
        })
        runner.files["/nix/store/cand-goose-1.54.0-patched.19"] = "cand"
        runner.files["/nix/store/top"] = "top"
        runner.files["/nix/store/hm"] = "hm"
        goose_cutover.check_quiet(runner)
        runner.current_time += 650

        ts_count = 1000
        def sys_handler(a, u, e, c):
            nonlocal ts_count
            if "ExecMainStartTimestampMonotonic" in " ".join(a):
                ts_count += 50
                return RunResult(0, f"ExecMainStartTimestampMonotonic={ts_count}\n")
            if "MainPID" in " ".join(a):
                if "honkd" in " ".join(a):
                    return RunResult(0, "MainPID=777\n")
                return RunResult(0, "MainPID=555\n")
            if "ExecStart" in " ".join(a):
                return RunResult(0, "ExecStart={ path=/nix/store/cand-goose-1.54.0-patched.19/bin/goose ; argv_0=goose }\n")
            if "is-active" in a:
                return RunResult(3, "inactive\n")
            return RunResult(0, "")
        runner.cmd_handlers.insert(0, (lambda a, u, c: a[0] == "systemctl", sys_handler))

        rc = goose_cutover.main(["--run", "deploy-1"], runner=runner)
        self.assertEqual(rc, 0)
        honkd_restarts = [c["argv"] for c in runner.calls if "restart" in c["argv"] and "honkd" in c["argv"]]
        self.assertEqual(len(honkd_restarts), 0)

    def test_failure_at_d5_runs_rollback_set_to_old(self):
        runner = setup_standard_runner()
        runner.files["/var/lib/goose-cutover/state.json"] = json.dumps({
            "phase": "prepared", "pr": 902, "candidate": "/nix/store/cand-goose-1.54.0-patched.19",
            "toplevel": "/nix/store/top", "hm_package": "/nix/store/hm",
            "old_target": "/nix/store/old-goose", "merge_sha": "mergesha123", "built_from": "mainsha123", "head_sha": "hsha",
        })
        runner.files["/nix/store/cand-goose-1.54.0-patched.19"] = "cand"
        runner.files["/nix/store/top"] = "top"
        runner.files["/nix/store/hm"] = "hm"
        goose_cutover.check_quiet(runner)
        runner.current_time += 650

        runner.cmd_handlers.insert(0, (
            lambda a, u, c: "switch-to-configuration" in a[0] and "switch" in a,
            lambda a, u, e, c: RunResult(1, "", "switch failed")
        ))
        rc = goose_cutover.main(["--run", "deploy-1"], runner=runner)
        self.assertNotEqual(rc, 0)
        goose_link_calls = [c["argv"] for c in runner.calls if c["argv"][:2] == ["goose-link", "set"]]
        self.assertTrue(any("/nix/store/old-goose" in cmd for cmd in goose_link_calls))
        self.assertFalse(any(c["argv"][:2] == ["goose-link", "rollback"] for c in runner.calls))

    def test_failure_at_d6_runs_rollback_set_to_old(self):
        runner = setup_standard_runner()
        runner.files["/var/lib/goose-cutover/state.json"] = json.dumps({
            "phase": "prepared", "pr": 902, "candidate": "/nix/store/cand-goose-1.54.0-patched.19",
            "toplevel": "/nix/store/top", "hm_package": "/nix/store/hm",
            "old_target": "/nix/store/old-goose", "merge_sha": "mergesha123", "built_from": "mainsha123", "head_sha": "hsha",
        })
        runner.files["/nix/store/cand-goose-1.54.0-patched.19"] = "cand"
        runner.files["/nix/store/top"] = "top"
        runner.files["/nix/store/hm"] = "hm"
        goose_cutover.check_quiet(runner)
        runner.current_time += 650

        runner.cmd_handlers.insert(0, (
            lambda a, u, c: a[:2] == ["goose-link", "status"],
            lambda a, u, e, c: RunResult(0, "current=/nix/store/mismatched\nprevious=<none>\npinned=/nix/store/pinned\n")
        ))
        rc = goose_cutover.main(["--run", "deploy-1"], runner=runner)
        self.assertNotEqual(rc, 0)
        self.assertTrue(any(c["argv"][:3] == ["goose-link", "set", "/nix/store/old-goose"] for c in runner.calls))

    def test_failure_at_d7_runs_rollback_restarts_goose_serve_and_polls_status(self):
        runner = setup_standard_runner()
        runner.files["/var/lib/goose-cutover/state.json"] = json.dumps({
            "phase": "prepared", "pr": 902, "candidate": "/nix/store/cand-goose-1.54.0-patched.19",
            "toplevel": "/nix/store/top", "hm_package": "/nix/store/hm",
            "old_target": "/nix/store/old-goose", "merge_sha": "mergesha123", "built_from": "mainsha123", "head_sha": "hsha",
        })
        runner.files["/nix/store/cand-goose-1.54.0-patched.19"] = "cand"
        runner.files["/nix/store/top"] = "top"
        runner.files["/nix/store/hm"] = "hm"
        runner.links["/proc/555/exe"] = "/nix/store/old-goose/bin/goose"
        goose_cutover.check_quiet(runner)
        runner.current_time += 650

        # D7: restart curl fails on candidate, slow bind on rollback (fails twice then ok)
        curl_calls = 0
        def curl_handler(a, u, e, c):
            nonlocal curl_calls
            if "/status" in a[-1]:
                curl_calls += 1
                if curl_calls in (1, 2, 3):
                    return RunResult(1, "", "connection refused")
                return RunResult(0, '{"status":"ok"}\n')
            if any("/acp" in x for x in a):
                return RunResult(0, json.dumps({"id": 1, "jsonrpc": "2.0", "result": {"agentInfo": {"name": "goose", "version": "1.54.0"}}}))
            raise AssertionError(f"unexpected curl command: {a}")
        runner.cmd_handlers.insert(0, (lambda a, u, c: a[0] == "curl", curl_handler))

        rc = goose_cutover.main(["--run", "deploy-1"], runner=runner)
        self.assertNotEqual(rc, 0)
        restarts = [c["argv"] for c in runner.calls if c["argv"][:3] == ["systemctl", "restart", "goose-serve"]]
        self.assertGreaterEqual(len(restarts), 2)
        self.assertGreaterEqual(curl_calls, 4)

    def test_failure_at_d8_control_pong_fails_environmental(self):
        runner = setup_standard_runner()
        runner.files["/var/lib/goose-cutover/state.json"] = json.dumps({
            "phase": "prepared", "pr": 902, "candidate": "/nix/store/cand-goose-1.54.0-patched.19",
            "toplevel": "/nix/store/top", "hm_package": "/nix/store/hm",
            "old_target": "/nix/store/old-goose", "merge_sha": "mergesha123", "built_from": "mainsha123", "head_sha": "hsha",
        })
        runner.files["/nix/store/cand-goose-1.54.0-patched.19"] = "cand"
        runner.files["/nix/store/top"] = "top"
        runner.files["/nix/store/hm"] = "hm"
        runner.links["/proc/555/exe"] = "/nix/store/old-goose/bin/goose"
        goose_cutover.check_quiet(runner)
        runner.current_time += 650

        ts_count = 1000
        def sys_handler(a, u, e, c):
            nonlocal ts_count
            if "ExecMainStartTimestampMonotonic" in " ".join(a):
                ts_count += 50
                return RunResult(0, f"ExecMainStartTimestampMonotonic={ts_count}\n")
            if "MainPID" in " ".join(a):
                if "honkd" in " ".join(a):
                    return RunResult(0, "MainPID=777\n")
                return RunResult(0, "MainPID=555\n")
            if "ExecStart" in " ".join(a):
                return RunResult(0, "ExecStart={ path=/nix/store/cand-goose-1.54.0-patched.19/bin/goose ; argv_0=goose }\n")
            if "is-active" in a:
                return RunResult(3, "inactive\n")
            if "start" in a or "stop" in a or "restart" in a:
                return RunResult(0, "")
            raise AssertionError(f"unexpected systemctl: {a}")
        runner.cmd_handlers.insert(0, (lambda a, u, c: a[0] == "systemctl", sys_handler))

        # PONG always fails
        runner.cmd_handlers.insert(0, (
            lambda a, u, c: a[0] == "timeout" and "tail" in a,
            lambda a, u, e, c: RunResult(0, "ERROR: model timeout\n")
        ))
        rc = goose_cutover.main(["--run", "deploy-1"], runner=runner)
        self.assertNotEqual(rc, 0)
        self.assertFalse(any(c["argv"][:3] == ["gh", "pr", "create"] for c in runner.calls))
        state = json.loads(runner.files["/var/lib/goose-cutover/state.json"])
        self.assertEqual(state["phase"], "prepared")

    def test_merge_sha_never_overwritten_revert_uses_squash_sha(self):
        runner = setup_standard_runner()
        runner.files["/var/lib/goose-cutover/state.json"] = json.dumps({
            "phase": "prepared", "pr": 902, "candidate": "/nix/store/cand-goose-1.54.0-patched.19",
            "toplevel": "/nix/store/top", "hm_package": "/nix/store/hm",
            "old_target": "/nix/store/old-goose", "merge_sha": "pr_squash_commit_sha_999",
            "built_from": "oldmainsha", "head_sha": "hsha",
        })
        runner.files["/nix/store/cand-goose-1.54.0-patched.19"] = "cand"
        runner.files["/nix/store/top"] = "top"
        runner.files["/nix/store/hm"] = "hm"
        runner.links["/proc/555/exe"] = "/nix/store/cand-goose-1.54.0-patched.19/bin/goose"
        goose_cutover.check_quiet(runner)
        runner.current_time += 650

        # Main moved to futuremainsha
        def git_handler(a, u, e, c):
            if "rev-parse" in a:
                return RunResult(0, "futuremainsha\n")
            if "fetch" in a or "worktree" in a or "revert" in a or "push" in a:
                return RunResult(0, "")
            raise AssertionError(f"unexpected git command: {a}")
        runner.cmd_handlers.insert(0, (lambda a, u, c: a[0] == "git", git_handler))

        ts_count = 1000
        def sys_handler(a, u, e, c):
            nonlocal ts_count
            if "ExecMainStartTimestampMonotonic" in " ".join(a):
                ts_count += 50
                return RunResult(0, f"ExecMainStartTimestampMonotonic={ts_count}\n")
            if "MainPID" in " ".join(a):
                if "honkd" in " ".join(a):
                    return RunResult(0, "MainPID=777\n")
                return RunResult(0, "MainPID=555\n")
            if "ExecStart" in " ".join(a):
                return RunResult(0, "ExecStart={ path=/nix/store/cand-goose-1.54.0-patched.19/bin/goose ; argv_0=goose }\n")
            if "is-active" in a:
                return RunResult(3, "inactive\n")
            if a[:3] == ["systemctl", "restart", "goose-serve"]:
                runner.links["/proc/555/exe"] = runner.current_link_target + "/bin/goose"
                return RunResult(0, "")
            if "start" in a or "stop" in a or "restart" in a:
                return RunResult(0, "")
            raise AssertionError(f"unexpected systemctl: {a}")
        runner.cmd_handlers.insert(0, (lambda a, u, c: a[0] == "systemctl", sys_handler))

        # Candidate PONG fails, control PONG passes
        tail_count = 0
        def timeout_handler(a, u, e, c):
            nonlocal tail_count
            tail_count += 1
            if tail_count == 1:
                return RunResult(0, "CRASH\n")
            return RunResult(0, "PONG\n")
        runner.cmd_handlers.insert(0, (lambda a, u, c: a[0] == "timeout" and "tail" in a, timeout_handler))

        rc = goose_cutover.main(["--run", "deploy-1"], runner=runner)
        self.assertNotEqual(rc, 0)
        # Verify revert command specifically reverts the squash SHA, NOT futuremainsha
        revert_calls = [c["argv"] for c in runner.calls if "revert" in c["argv"]]
        self.assertEqual(len(revert_calls), 1)
        self.assertIn("pr_squash_commit_sha_999", revert_calls[0])
        self.assertNotIn("futuremainsha", revert_calls[0])

    def test_revert_pr_created_with_head_and_base_and_cwd(self):
        runner = setup_standard_runner()
        runner.files["/var/lib/goose-cutover/state.json"] = json.dumps({
            "phase": "prepared", "pr": 902, "candidate": "/nix/store/cand-goose-1.54.0-patched.19",
            "toplevel": "/nix/store/top", "hm_package": "/nix/store/hm",
            "old_target": "/nix/store/old-goose", "merge_sha": "mergesha123", "built_from": "mainsha123", "head_sha": "hsha",
        })
        runner.files["/nix/store/cand-goose-1.54.0-patched.19"] = "cand"
        runner.files["/nix/store/top"] = "top"
        runner.files["/nix/store/hm"] = "hm"
        runner.links["/proc/555/exe"] = "/nix/store/cand-goose-1.54.0-patched.19/bin/goose"
        goose_cutover.check_quiet(runner)
        runner.current_time += 650

        ts_count = 1000
        def sys_handler(a, u, e, c):
            nonlocal ts_count
            if "ExecMainStartTimestampMonotonic" in " ".join(a):
                ts_count += 50
                return RunResult(0, f"ExecMainStartTimestampMonotonic={ts_count}\n")
            if "MainPID" in " ".join(a):
                if "honkd" in " ".join(a):
                    return RunResult(0, "MainPID=777\n")
                return RunResult(0, "MainPID=555\n")
            if "ExecStart" in " ".join(a):
                return RunResult(0, "ExecStart={ path=/nix/store/cand-goose-1.54.0-patched.19/bin/goose ; argv_0=goose }\n")
            if "is-active" in a:
                return RunResult(3, "inactive\n")
            if a[:3] == ["systemctl", "restart", "goose-serve"]:
                runner.links["/proc/555/exe"] = runner.current_link_target + "/bin/goose"
                return RunResult(0, "")
            if "start" in a or "stop" in a or "restart" in a:
                return RunResult(0, "")
            raise AssertionError(f"unexpected systemctl: {a}")
        runner.cmd_handlers.insert(0, (lambda a, u, c: a[0] == "systemctl", sys_handler))

        tail_count = 0
        def timeout_handler(a, u, e, c):
            nonlocal tail_count
            tail_count += 1
            if tail_count == 1:
                return RunResult(0, "CRASH\n")
            return RunResult(0, "PONG\n")
        runner.cmd_handlers.insert(0, (lambda a, u, c: a[0] == "timeout" and "tail" in a, timeout_handler))

        rc = goose_cutover.main(["--run", "deploy-1"], runner=runner)
        self.assertNotEqual(rc, 0)
        pr_creates = [c for c in runner.calls if c["argv"][:3] == ["gh", "pr", "create"]]
        self.assertEqual(len(pr_creates), 1)
        pr_call = pr_creates[0]
        argv = pr_call["argv"]
        self.assertIn("--base", argv)
        self.assertIn("main", argv)
        self.assertIn("--head", argv)
        self.assertIn("goose-cutover-revert-902", argv)
        self.assertIsNotNone(pr_call["cwd"])
        self.assertIn("/tmp/goose-revert-worktree-902", pr_call["cwd"])

    def test_rollback_failure_exits_3(self):
        runner = setup_standard_runner()
        runner.files["/var/lib/goose-cutover/state.json"] = json.dumps({
            "phase": "prepared", "pr": 902, "candidate": "/nix/store/cand-goose-1.54.0-patched.19",
            "toplevel": "/nix/store/top", "hm_package": "/nix/store/hm",
            "old_target": "/nix/store/old-goose", "merge_sha": "mergesha123", "built_from": "mainsha123", "head_sha": "hsha",
        })
        runner.files["/nix/store/cand-goose-1.54.0-patched.19"] = "cand"
        runner.files["/nix/store/top"] = "top"
        runner.files["/nix/store/hm"] = "hm"
        goose_cutover.check_quiet(runner)
        runner.current_time += 650

        # D5 switch fails, triggering rollback
        runner.cmd_handlers.insert(0, (
            lambda a, u, c: "switch-to-configuration" in a[0] and "switch" in a,
            lambda a, u, e, c: RunResult(1, "", "switch failed")
        ))
        # Rollback goose-link set ALSO fails
        runner.cmd_handlers.insert(0, (
            lambda a, u, c: a[:2] == ["goose-link", "set"],
            lambda a, u, e, c: RunResult(1, "", "disk error")
        ))
        rc = goose_cutover.main(["--run", "deploy-1"], runner=runner)
        self.assertEqual(rc, 3)
        state = json.loads(runner.files["/var/lib/goose-cutover/state.json"])
        self.assertEqual(state["phase"], "failed")

    def test_deploy_recover_runs_rollback(self):
        runner = setup_standard_runner()
        runner.files["/var/lib/goose-cutover/state.json"] = json.dumps({
            "phase": "deploying", "pr": 902, "candidate": "/nix/store/cand-goose-1.54.0-patched.19",
            "toplevel": "/nix/store/top", "hm_package": "/nix/store/hm",
            "old_target": "/nix/store/old-goose", "merge_sha": "mergesha123", "built_from": "mainsha123", "head_sha": "hsha",
            "step": "restart"
        })
        runner.files["/nix/store/cand-goose-1.54.0-patched.19"] = "cand"
        runner.files["/nix/store/top"] = "top"
        runner.files["/nix/store/hm"] = "hm"
        runner.links["/proc/555/exe"] = "/nix/store/old-goose/bin/goose"

        rc = goose_cutover.main(["--run", "deploy-recover-1"], runner=runner)
        self.assertNotEqual(rc, 0)
        self.assertTrue(any(c["argv"][:3] == ["goose-link", "set", "/nix/store/old-goose"] for c in runner.calls))

    def test_secrets_never_in_argv_and_redacted(self):
        runner = setup_standard_runner()
        planted_token = "PLANTED_SUPER_SECRET_TOKEN_99999"
        runner.files["/run/secrets/github_api_token"] = f"{planted_token}\n"
        runner.files["/run/secrets/pigeon_goose_acp_token"] = f"{planted_token}\n"
        goose_cutover.register_secret(planted_token)

        rc = goose_cutover.main(["--run", "prepare-902"], runner=runner)
        self.assertEqual(rc, 0)

        for call in runner.calls:
            cmd_line = " ".join(call["argv"])
            self.assertNotIn(planted_token, cmd_line)

        state_text = runner.files.get("/var/lib/goose-cutover/state.json", "")
        self.assertNotIn(planted_token, state_text)

    def test_status_command(self):
        runner = setup_standard_runner()
        runner.files["/var/lib/goose-cutover/state.json"] = json.dumps({
            "phase": "prepared", "pr": 902, "candidate": "/nix/store/cand",
        })
        rc = goose_cutover.main(["status"], runner=runner)
        self.assertEqual(rc, 0)



class RealRunnerDevEnvTest(unittest.TestCase):
    def test_dev_commands_get_login_shell_and_system_path(self):
        import subprocess as sp
        seen = {}
        orig = sp.run
        def fake_run(argv, **kw):
            seen["argv"] = argv
            return sp.CompletedProcess(argv, 0, "", "")
        sp.run = fake_run
        try:
            goose_cutover.RealRunner().run(["goose-upgrade-probe", "x"], user="dev", check=False)
        finally:
            sp.run = orig
        argv = seen["argv"]
        self.assertEqual(argv[:5], ["runuser", "--whitelist-environment=GH_TOKEN", "-u", "dev", "--"])
        path = [a for a in argv if a.startswith("PATH=")]
        self.assertEqual(len(path), 1)
        # bash (goose's shell choice) and node (pigeon probes) live in the system profile.
        self.assertIn("/run/current-system/sw/bin", path[0].split("=", 1)[1].split(":"))
        self.assertEqual(argv[-2:], ["goose-upgrade-probe", "x"])


class RealRunnerHoldDevLockTest(unittest.TestCase):
    def _popen(self, rc, out, err):
        import io
        class P:
            def __init__(self, argv, **kw):
                self.argv = argv; self.returncode = rc; self.pid = 0
                self.stdout = io.StringIO(out); self.stderr = io.StringIO(err)
                RealRunnerHoldDevLockTest.seen = argv
            def poll(self):
                return self.returncode
            def wait(self, timeout=None):
                return self.returncode
        return P

    def _hold(self, rc, err):
        import subprocess as sp
        orig = sp.Popen
        sp.Popen = self._popen(rc, "", err)
        try:
            with goose_cutover.RealRunner().hold_dev_lock("/run/user/1000/pull-workstation.lock"):
                pass
        finally:
            sp.Popen = orig

    def test_helper_runs_with_dev_path(self):
        with self.assertRaises(BlockingIOError):
            self._hold(1, "")
        argv = RealRunnerHoldDevLockTest.seen
        self.assertEqual(argv[:6], ["runuser", "-u", "dev", "--", "env", "HOME=/home/dev"])
        self.assertTrue(any(a.startswith("PATH=") and "/run/current-system/sw/bin" in a for a in argv))

    def test_runuser_error_rc1_is_not_busy(self):
        with self.assertRaises(RuntimeError) as cm:
            self._hold(1, "runuser: user dev does not exist")
        self.assertNotIsInstance(cm.exception, BlockingIOError)

    def test_exec_failure_is_not_busy(self):
        with self.assertRaises(RuntimeError) as cm:
            self._hold(69, "flock: failed to execute sh: No such file or directory")
        self.assertNotIsInstance(cm.exception, BlockingIOError)
        self.assertIn("rc=69", str(cm.exception))


class RealRunnerFlockTest(unittest.TestCase):
    def test_real_runner_flock_shared_creates_missing_file(self):
        runner = goose_cutover.RealRunner()
        with tempfile.TemporaryDirectory() as tmpdir:
            missing_path = os.path.join(tmpdir, "missing.lock")
            self.assertFalse(os.path.exists(missing_path))
            with runner.flock(missing_path, shared=True, nonblocking=True) as f1:
                self.assertTrue(os.path.exists(missing_path))
                self.assertIsNotNone(f1)
                with runner.flock(missing_path, shared=True, nonblocking=True) as f2:
                    self.assertIsNotNone(f2)
                with self.assertRaises(BlockingIOError):
                    with runner.flock(missing_path, shared=False, nonblocking=True):
                        pass
            with runner.flock(missing_path, shared=False, nonblocking=True) as f3:
                self.assertIsNotNone(f3)

    def test_real_runner_flock_shared_existing_readonly_file(self):
        runner = goose_cutover.RealRunner()
        with tempfile.TemporaryDirectory() as tmpdir:
            path = os.path.join(tmpdir, "readonly.lock")
            with open(path, "w") as f:
                f.write("content")
            os.chmod(path, 0o444)
            with runner.flock(path, shared=True, nonblocking=True) as f:
                self.assertIsNotNone(f)

    def test_real_runner_flock_shared_race_permission_error_falls_back_to_read(self):
        runner = goose_cutover.RealRunner()
        with tempfile.TemporaryDirectory() as tmpdir:
            path = os.path.join(tmpdir, "race.lock")
            with open(path, "w") as f:
                f.write("content")

            real_open = open
            open_calls = 0

            def fake_open(p, *args, **kwargs):
                nonlocal open_calls
                if p == path:
                    open_calls += 1
                    if open_calls == 1:
                        raise FileNotFoundError("file does not exist yet")
                return real_open(p, *args, **kwargs)

            with patch("goose_cutover.open", side_effect=fake_open), \
                 patch("goose_cutover.os.open", side_effect=PermissionError("fs.protected_regular=1")):
                with runner.flock(path, shared=True, nonblocking=True) as f:
                    self.assertIsNotNone(f)
                    self.assertEqual(open_calls, 2)
                    with open(path, "w") as f_ex:
                        with self.assertRaises(BlockingIOError):
                            fcntl.flock(f_ex.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)

            with open(path, "w") as f_ex:
                fcntl.flock(f_ex.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
                fcntl.flock(f_ex.fileno(), fcntl.LOCK_UN)


class RetentionTest(unittest.TestCase):
    def _seed_pr(self, runner: FakeRunner, pr: int, kinds=("candidate", "toplevel", "hm")):
        for kind in kinds:
            runner.links[f"{goose_cutover.GCROOTS_DIR}/{kind}-{pr}"] = f"/nix/store/{kind}-{pr}"

    def test_prune_gcroots_keeps_protected_and_last_n(self):
        runner = setup_standard_runner()
        for pr in (908, 931, 954, 1082, 1098, 1122):
            self._seed_pr(runner, pr)
        runner.files[f"{goose_cutover.GCROOTS_DIR}/README"] = "ignore me"
        runner.files[goose_cutover.DEPLOYED_PATH] = json.dumps({"pr": 1098})
        runner.files[goose_cutover.STATE_PATH] = json.dumps({"phase": "prepared", "pr": 1122})

        removed = goose_cutover.prune_gcroots(runner)
        self.assertEqual(len(removed), 12)
        for pr in (908, 931, 954, 1082):
            for kind in ("candidate", "toplevel", "hm"):
                self.assertNotIn(f"{goose_cutover.GCROOTS_DIR}/{kind}-{pr}", runner.links)
        for pr in (1098, 1122):
            for kind in ("candidate", "toplevel", "hm"):
                self.assertIn(f"{goose_cutover.GCROOTS_DIR}/{kind}-{pr}", runner.links)
        self.assertIn(f"{goose_cutover.GCROOTS_DIR}/README", runner.files)

    def test_prune_gcroots_prefers_complete_triplets_over_stray_candidate(self):
        runner = setup_standard_runner()
        self._seed_pr(runner, 1098)
        self._seed_pr(runner, 1122)
        self._seed_pr(runner, 1125, kinds=("candidate",))
        runner.files[goose_cutover.DEPLOYED_PATH] = json.dumps({"pr": 1122})
        runner.files[goose_cutover.STATE_PATH] = json.dumps({"phase": "deployed", "pr": 1122})

        removed = goose_cutover.prune_gcroots(runner)
        self.assertEqual(removed, ["candidate-1125"])
        for kind in ("candidate", "toplevel", "hm"):
            self.assertIn(f"{goose_cutover.GCROOTS_DIR}/{kind}-1098", runner.links)
            self.assertIn(f"{goose_cutover.GCROOTS_DIR}/{kind}-1122", runner.links)

    def test_prune_gcroots_is_best_effort_on_rm_failure(self):
        runner = setup_standard_runner()
        for pr in (900, 901, 902):
            self._seed_pr(runner, pr)
        runner.files[goose_cutover.DEPLOYED_PATH] = json.dumps({"pr": 902})
        runner.cmd_handlers.insert(0, (
            lambda a, u, c: a[0] == "rm",
            lambda a, u, e, c: RunResult(1, "", "permission denied"),
        ))
        removed = goose_cutover.prune_gcroots(runner)
        self.assertEqual(removed, [])

    def test_prune_backups_numeric_sort_and_protects_current(self):
        runner = setup_standard_runner()
        # 9-digit vs 10-digit timestamp would sort wrong lexicographically; numeric sort fixes it.
        for name in (
            "sessions-900000000-pr100.db",
            "sessions-1700000100-pr101.db",
            "sessions-1700000200-pr102.db",
            "sessions-1700000300-pr103.db",
            "sessions-pre-fix.db",
        ):
            runner.files[f"{goose_cutover.BACKUPS_DIR}/{name}"] = "db"

        # Protect pr100 even though its timestamp is oldest (simulates clock skew on new backup).
        removed = goose_cutover.prune_backups(
            runner,
            keep=2,
            protected_files={"sessions-900000000-pr100.db"},
        )
        self.assertEqual(
            removed,
            ["sessions-1700000100-pr101.db", "sessions-1700000200-pr102.db"],
        )
        self.assertIn(f"{goose_cutover.BACKUPS_DIR}/sessions-900000000-pr100.db", runner.files)
        self.assertIn(f"{goose_cutover.BACKUPS_DIR}/sessions-1700000300-pr103.db", runner.files)
        # Hand-made backup outside the managed naming pattern is never deleted.
        self.assertIn(f"{goose_cutover.BACKUPS_DIR}/sessions-pre-fix.db", runner.files)

    def test_prune_backups_retries_keep_earliest_pre_cutover_snapshot(self):
        runner = setup_standard_runner()
        # Simulate PR 1122 after an environmental rollback + two retries:
        # pr1098 (prior deploy), pr1122 attempt 1 (clean pre-cutover), attempt 2, attempt 3 (just taken).
        for name in (
            "sessions-1700000000-pr1098.db",
            "sessions-1700001000-pr1122.db",
            "sessions-1700002000-pr1122.db",
            "sessions-1700003000-pr1122.db",
        ):
            runner.files[f"{goose_cutover.BACKUPS_DIR}/{name}"] = "db"

        removed = goose_cutover.prune_backups(
            runner,
            keep=2,
            protected_files={"sessions-1700003000-pr1122.db"},
            current_pr=1122,
        )
        self.assertEqual(
            removed,
            ["sessions-1700000000-pr1098.db", "sessions-1700002000-pr1122.db"],
        )
        # Earliest pre-candidate snapshot and just-taken snapshot survive.
        self.assertIn(f"{goose_cutover.BACKUPS_DIR}/sessions-1700001000-pr1122.db", runner.files)
        self.assertIn(f"{goose_cutover.BACKUPS_DIR}/sessions-1700003000-pr1122.db", runner.files)

    def test_prune_gcroots_survives_malformed_deployed_json(self):
        runner = setup_standard_runner()
        for pr in (900, 901, 902):
            self._seed_pr(runner, pr)
        # Valid JSON but not a dict: must never raise (e.g. at D9 inside rollback try block).
        runner.files[goose_cutover.DEPLOYED_PATH] = "[]"
        runner.files[goose_cutover.STATE_PATH] = "null"

        removed = goose_cutover.prune_gcroots(runner, extra_keep_prs=[902])
        self.assertEqual(removed, ["candidate-900", "hm-900", "toplevel-900"])

    def test_prepare_prunes_old_gcroots_and_keeps_prepared_plus_deployed(self):
        runner = setup_standard_runner()
        # Include a rolled-back higher-numbered PR (950) to prove deployed.json protection beats recency.
        for pr in (870, 880, 890, 950):
            self._seed_pr(runner, pr)
        runner.files[goose_cutover.DEPLOYED_PATH] = json.dumps({"pr": 890})

        rc = goose_cutover.main(["--run", "prepare-902"], runner=runner)
        self.assertEqual(rc, 0)
        for pr in (870, 880, 950):
            for kind in ("candidate", "toplevel", "hm"):
                self.assertNotIn(f"{goose_cutover.GCROOTS_DIR}/{kind}-{pr}", runner.links)
        for pr in (890, 902):
            for kind in ("candidate", "toplevel", "hm"):
                self.assertIn(f"{goose_cutover.GCROOTS_DIR}/{kind}-{pr}", runner.links)

    def test_deploy_prunes_old_gcroots_and_backups(self):
        runner = setup_standard_runner()
        # Include a rolled-back higher-numbered PR (950) to prove prev_deployed_pr protection beats recency.
        for pr in (870, 880, 890, 902, 950):
            self._seed_pr(runner, pr)
        runner.files[goose_cutover.DEPLOYED_PATH] = json.dumps({"pr": 890})
        runner.files[goose_cutover.STATE_PATH] = json.dumps({
            "phase": "prepared", "pr": 902,
            "candidate": "/nix/store/cand-goose-1.54.0-patched.19",
            "toplevel": "/nix/store/top", "hm_package": "/nix/store/hm",
            "old_target": "/nix/store/old-goose", "merge_sha": "mainsha123",
            "built_from": "mainsha123", "head_sha": "hsha",
        })
        runner.files["/nix/store/cand-goose-1.54.0-patched.19"] = "cand"
        runner.files["/nix/store/top"] = "top"
        runner.files["/nix/store/hm"] = "hm"
        for name in (
            "sessions-1699000100-pr870.db",
            "sessions-1699000200-pr880.db",
            "sessions-1699000300-pr890.db",
        ):
            runner.files[f"{goose_cutover.BACKUPS_DIR}/{name}"] = "db"

        goose_cutover.check_quiet(runner)
        runner.current_time += 650

        ts_count = 1000
        def sys_handler(a, u, e, c):
            nonlocal ts_count
            if "ExecMainStartTimestampMonotonic" in " ".join(a):
                ts_count += 50
                return RunResult(0, f"ExecMainStartTimestampMonotonic={ts_count}\n")
            if "MainPID" in " ".join(a):
                if "honkd" in " ".join(a):
                    return RunResult(0, "MainPID=777\n")
                return RunResult(0, "MainPID=555\n")
            if "ExecStart" in " ".join(a):
                return RunResult(0, "ExecStart={ path=/nix/store/cand-goose-1.54.0-patched.19/bin/goose ; argv_0=goose }\n")
            return RunResult(0, "")
        runner.cmd_handlers.insert(0, (lambda a, u, c: a[0] == "systemctl" and "show" in a, sys_handler))

        rc = goose_cutover.main(["--run", "deploy-1"], runner=runner)
        self.assertEqual(rc, 0)

        # Gcroots: keep current deployed (902) + previous deployed (890); prune 870, 880, and higher-numbered 950.
        for pr in (870, 880, 950):
            for kind in ("candidate", "toplevel", "hm"):
                self.assertNotIn(f"{goose_cutover.GCROOTS_DIR}/{kind}-{pr}", runner.links)
        for pr in (890, 902):
            for kind in ("candidate", "toplevel", "hm"):
                self.assertIn(f"{goose_cutover.GCROOTS_DIR}/{kind}-{pr}", runner.links)

        # Backups: keep newest 2 (new PR 902 snapshot + pr890); prune pr870 & pr880.
        remaining_backups = sorted(runner.listdir(goose_cutover.BACKUPS_DIR))
        self.assertEqual(len(remaining_backups), 2)
        self.assertIn("sessions-1699000300-pr890.db", remaining_backups)
        self.assertTrue(any(f.endswith("-pr902.db") for f in remaining_backups))


class NightlyDeployTest(unittest.TestCase):
    def test_deploy_nightly_skips_quiet_window_and_deploys_while_busy(self):
        runner = setup_standard_runner()
        runner.files[goose_cutover.STATE_PATH] = json.dumps({
            "phase": "prepared", "pr": 902,
            "candidate": "/nix/store/cand-goose-1.54.0-patched.19",
            "toplevel": "/nix/store/top", "hm_package": "/nix/store/hm",
            "old_target": "/nix/store/old-goose", "merge_sha": "mainsha123",
            "built_from": "mainsha123", "head_sha": "hsha",
        })
        runner.files["/nix/store/cand-goose-1.54.0-patched.19"] = "cand"
        runner.files["/nix/store/top"] = "top"
        runner.files["/nix/store/hm"] = "hm"

        # Make the host actively busy: running goose-agent scope AND active honk session.
        # Daytime deploy would block at D2; nightly deploy must proceed straight through D3-D9.
        runner.files["/sys/fs/cgroup/user.slice/user-1000.slice/user@1000.service/goose-agent.slice/goose-agent-999.scope/cgroup.procs"] = "999\n"
        honk_bin = runner.get_env("HONK_BIN") or "/home/dev/.nix-profile/bin/honk"
        honk_list_calls = 0
        def honk_list_handler(a, u, e, c):
            nonlocal honk_list_calls
            honk_list_calls += 1
            # Return busy for other sessions, idle for probe session so D8 completes
            return RunResult(0, json.dumps([
                {"sessionId": "active_work_sess", "running": True, "pendingRequests": 1},
                {"sessionId": "sess_123", "running": False, "pendingRequests": 0},
            ]))
        runner.cmd_handlers.insert(0, (lambda a, u, c: a[:3] == [honk_bin, "list", "--json"], honk_list_handler))

        ts_count = 1000
        def sys_handler(a, u, e, c):
            nonlocal ts_count
            if "ExecMainStartTimestampMonotonic" in " ".join(a):
                ts_count += 50
                return RunResult(0, f"ExecMainStartTimestampMonotonic={ts_count}\n")
            if "MainPID" in " ".join(a):
                if "honkd" in " ".join(a):
                    return RunResult(0, "MainPID=777\n")
                return RunResult(0, "MainPID=555\n")
            if "ExecStart" in " ".join(a):
                return RunResult(0, "ExecStart={ path=/nix/store/cand-goose-1.54.0-patched.19/bin/goose ; argv_0=goose }\n")
            return RunResult(0, "")
        runner.cmd_handlers.insert(0, (lambda a, u, c: a[0] == "systemctl" and "show" in a, sys_handler))

        start_t = runner.now()
        rc = goose_cutover.main(["--run", "deploy-nightly-1"], runner=runner)
        self.assertEqual(rc, 0)
        state = json.loads(runner.files[goose_cutover.STATE_PATH])
        self.assertEqual(state["phase"], "deployed")
        self.assertIn(goose_cutover.DEPLOYED_PATH, runner.files)
        self.assertEqual(runner.current_link_target, "/nix/store/cand-goose-1.54.0-patched.19")
        # Did not spend 10 minutes waiting for quiet window
        self.assertLess(runner.now() - start_t, 60)

    def test_deploy_nightly_still_enforces_d4_allowlist(self):
        runner = setup_standard_runner()
        runner.files[goose_cutover.STATE_PATH] = json.dumps({
            "phase": "prepared", "pr": 902,
            "candidate": "/nix/store/cand-goose-1.54.0-patched.19",
            "toplevel": "/nix/store/top", "hm_package": "/nix/store/hm",
            "old_target": "/nix/store/old-goose", "merge_sha": "mainsha123",
            "built_from": "mainsha123", "head_sha": "hsha",
        })
        runner.files["/nix/store/cand-goose-1.54.0-patched.19"] = "cand"
        runner.files["/nix/store/top"] = "top"
        runner.files["/nix/store/hm"] = "hm"

        runner.cmd_handlers.insert(0, (
            lambda a, u, c: a[0].endswith("switch-to-configuration") and "dry-activate" in a,
            lambda a, u, e, c: RunResult(0, "", "would restart the following units: nginx.service\n"),
        ))

        rc = goose_cutover.main(["--run", "deploy-nightly-1"], runner=runner)
        self.assertEqual(rc, 0)
        state = json.loads(runner.files[goose_cutover.STATE_PATH])
        self.assertEqual(state["phase"], "prepared")
        self.assertFalse(any(c["argv"][:2] == ["goose-link", "set"] for c in runner.calls))

    def test_deploy_nightly_rolls_back_on_post_check_failure(self):
        runner = setup_standard_runner()
        runner.files[goose_cutover.STATE_PATH] = json.dumps({
            "phase": "prepared", "pr": 902,
            "candidate": "/nix/store/cand-goose-1.54.0-patched.19",
            "toplevel": "/nix/store/top", "hm_package": "/nix/store/hm",
            "old_target": "/nix/store/old-goose", "merge_sha": "mainsha123",
            "built_from": "mainsha123", "head_sha": "hsha",
        })
        runner.files["/nix/store/cand-goose-1.54.0-patched.19"] = "cand"
        runner.files["/nix/store/top"] = "top"
        runner.files["/nix/store/hm"] = "hm"

        ts_count = 1000
        def sys_handler(a, u, e, c):
            nonlocal ts_count
            if "ExecMainStartTimestampMonotonic" in " ".join(a):
                ts_count += 50
                return RunResult(0, f"ExecMainStartTimestampMonotonic={ts_count}\n")
            if "MainPID" in " ".join(a):
                if "honkd" in " ".join(a):
                    return RunResult(0, "MainPID=777\n")
                return RunResult(0, "MainPID=555\n")
            if "ExecStart" in " ".join(a):
                return RunResult(0, "ExecStart={ path=/nix/store/cand-goose-1.54.0-patched.19/bin/goose ; argv_0=goose }\n")
            if "is-active" in a:
                return RunResult(3, "inactive\n")
            if a[:3] == ["systemctl", "restart", "goose-serve"]:
                runner.links["/proc/555/exe"] = runner.current_link_target + "/bin/goose"
                return RunResult(0, "")
            if "start" in a or "stop" in a or "restart" in a:
                return RunResult(0, "")
            return RunResult(0, "")
        runner.cmd_handlers.insert(0, (lambda a, u, c: a[0] == "systemctl", sys_handler))

        tail_calls = 0
        def tail_handler(a, u, e, c):
            nonlocal tail_calls
            tail_calls += 1
            # First tail (candidate probe) fails; second tail (rollback control) passes.
            if tail_calls == 1:
                return RunResult(0, "CRASH\n")
            return RunResult(0, "PONG\n")
        runner.cmd_handlers.insert(0, (lambda a, u, c: "tail" in a and "--text-only" in a, tail_handler))

        rc = goose_cutover.main(["--run", "deploy-nightly-1"], runner=runner)
        self.assertEqual(rc, 1)
        state = json.loads(runner.files[goose_cutover.STATE_PATH])
        self.assertEqual(state["phase"], "rolled-back")
        self.assertEqual(runner.current_link_target, "/nix/store/old-goose")

    def test_deploy_nightly_lock_timeout_10m_keeps_prepared(self):
        runner = setup_standard_runner()
        runner.files[goose_cutover.STATE_PATH] = json.dumps({
            "phase": "prepared", "pr": 902,
            "candidate": "/nix/store/cand", "toplevel": "/nix/store/top", "hm_package": "/nix/store/hm",
            "old_target": "/nix/store/old-goose", "merge_sha": "mainsha123",
            "built_from": "mainsha123", "head_sha": "hsha",
        })
        runner.files["/nix/store/cand"] = "cand"
        runner.files["/nix/store/top"] = "top"
        runner.files["/nix/store/hm"] = "hm"
        runner.flock_busy.add("/tmp/reset-workspace.lock")

        start_t = runner.now()
        rc = goose_cutover.main(["--run", "deploy-nightly-1"], runner=runner)
        elapsed = runner.now() - start_t
        self.assertEqual(rc, 0)
        self.assertGreater(elapsed, 600)
        self.assertLess(elapsed, 700)
        state = json.loads(runner.files[goose_cutover.STATE_PATH])
        self.assertEqual(state["phase"], "prepared")

    def test_deploy_nightly_launcher_starts_nightly_unit(self):
        runner = setup_standard_runner()
        runner.files["/proc/self/cgroup"] = "0::/user.slice/user-1000.slice/session-1.scope\n"
        rc = goose_cutover.main(["deploy", "--nightly"], runner=runner)
        self.assertEqual(rc, 0)
        started = [c["argv"] for c in runner.calls if "systemctl" in c["argv"] and "start" in c["argv"]]
        self.assertTrue(any("goose-cutover@deploy-nightly-1.service" in cmd for cmd in started))

        runner2 = setup_standard_runner()
        runner2.files["/proc/self/cgroup"] = "0::/user.slice/user-1000.slice/session-1.scope\n"
        rc2 = goose_cutover.main(["deploy", "--nightly", "--dry-run"], runner=runner2)
        self.assertEqual(rc2, 0)
        started2 = [c["argv"] for c in runner2.calls if "systemctl" in c["argv"] and "start" in c["argv"]]
        self.assertTrue(any("goose-cutover@deploy-dry-nightly-1.service" in cmd for cmd in started2))

    def test_deploy_nightly_dry_run_skips_quiet_check(self):
        runner = setup_standard_runner()
        runner.files[goose_cutover.STATE_PATH] = json.dumps({
            "phase": "prepared", "pr": 902,
            "candidate": "/nix/store/cand", "toplevel": "/nix/store/top", "hm_package": "/nix/store/hm",
            "old_target": "/nix/store/old-goose", "merge_sha": "mainsha123",
            "built_from": "mainsha123", "head_sha": "hsha",
        })
        runner.files["/nix/store/cand"] = "cand"
        runner.files["/nix/store/top"] = "top"
        runner.files["/nix/store/hm"] = "hm"
        honk_bin = runner.get_env("HONK_BIN") or "/home/dev/.nix-profile/bin/honk"
        rc = goose_cutover.main(["--run", "deploy-dry-nightly-1"], runner=runner)
        self.assertEqual(rc, 0)
        self.assertFalse(any(c["argv"][:3] == [honk_bin, "list", "--json"] for c in runner.calls))

    def test_deploy_nightly_rebuilds_when_origin_main_moved_and_sends_turn_cut_notices(self):
        runner = setup_standard_runner()
        cand = "/nix/store/cand-goose-1.54.0-patched.19"
        runner.files[goose_cutover.STATE_PATH] = json.dumps({
            "phase": "prepared", "pr": 902,
            "candidate": cand,
            "toplevel": "/nix/store/old-top", "hm_package": "/nix/store/old-hm",
            "old_target": "/nix/store/old-goose", "merge_sha": "oldsha",
            "built_from": "oldsha", "head_sha": "hsha",
        })
        runner.files[cand] = "cand"
        runner.files["/nix/store/old-top"] = "old-top"
        runner.files["/nix/store/old-hm"] = "old-hm"
        runner.env["GOOSE_CUTOVER_TURN_CUT_NOTICE"] = "/nix/store/fake-tcn/bin/turn-cut-notice"

        # origin/main moved to newsha; rebuild produces same candidate, new toplevel/hm
        runner.cmd_handlers.insert(0, (
            lambda a, u, c: a[:3] == ["git", "-C", goose_cutover.WORKSTATION_PATH] and "rev-parse" in a,
            lambda a, u, e, c: RunResult(0, "newsha456\n"),
        ))
        def nix_build_handler(a, u, e, c):
            out_idx = a.index("--out-link") + 1
            out_link = a[out_idx]
            if "candidate-" in out_link:
                runner.links[out_link] = cand
            elif "toplevel-" in out_link:
                runner.links[out_link] = "/nix/store/new-top"
                runner.files["/nix/store/new-top"] = "new-top"
            elif "hm-" in out_link:
                runner.links[out_link] = "/nix/store/new-hm"
                runner.files["/nix/store/new-hm"] = "new-hm"
            return RunResult(0, "")
        runner.cmd_handlers.insert(0, (lambda a, u, c: a[:2] == ["nix", "build"], nix_build_handler))
        runner.cmd_handlers.insert(0, (
            lambda a, u, c: len(a) >= 4 and a[0] == "timeout" and a[2] == "/nix/store/fake-tcn/bin/turn-cut-notice",
            lambda a, u, e, c: RunResult(0, ""),
        ))

        ts_count = 1000
        def sys_handler(a, u, e, c):
            nonlocal ts_count
            if "ExecMainStartTimestampMonotonic" in " ".join(a):
                ts_count += 50
                return RunResult(0, f"ExecMainStartTimestampMonotonic={ts_count}\n")
            if "MainPID" in " ".join(a):
                if "honkd" in " ".join(a):
                    return RunResult(0, "MainPID=777\n")
                return RunResult(0, "MainPID=555\n")
            if "ExecStart" in " ".join(a):
                return RunResult(0, f"ExecStart={{ path={cand}/bin/goose ; argv_0=goose }}\n")
            return RunResult(0, "")
        runner.cmd_handlers.insert(0, (lambda a, u, c: a[0] == "systemctl" and "show" in a, sys_handler))

        rc = goose_cutover.main(["--run", "deploy-nightly-1"], runner=runner)
        self.assertEqual(rc, 0)
        state = json.loads(runner.files[goose_cutover.STATE_PATH])
        self.assertEqual(state["phase"], "deployed")
        self.assertEqual(state["built_from"], "newsha456")
        self.assertEqual(state["toplevel"], "/nix/store/new-top")

        # Verify snapshot-goose ran before systemctl restart goose-serve, and notify ran after
        snap_idx = next(i for i, c in enumerate(runner.calls) if "snapshot-goose" in c["argv"])
        restart_idx = next(i for i, c in enumerate(runner.calls) if c["argv"][:3] == ["systemctl", "restart", "goose-serve"])
        notify_idx = next(i for i, c in enumerate(runner.calls) if "/nix/store/fake-tcn/bin/turn-cut-notice" in c["argv"] and "notify" in c["argv"])
        self.assertLess(snap_idx, restart_idx)
        self.assertLess(restart_idx, notify_idx)

    def test_deploy_nightly_pre_d5_budget_exceeded_defers_cleanly(self):
        runner = setup_standard_runner()
        runner.files[goose_cutover.STATE_PATH] = json.dumps({
            "phase": "prepared", "pr": 902,
            "candidate": "/nix/store/cand", "toplevel": "/nix/store/top", "hm_package": "/nix/store/hm",
            "old_target": "/nix/store/old-goose", "merge_sha": "mainsha123",
            "built_from": "mainsha123", "head_sha": "hsha",
        })
        runner.files["/nix/store/cand"] = "cand"
        runner.files["/nix/store/top"] = "top"
        runner.files["/nix/store/hm"] = "hm"

        # Simulate D3/D4 taking 46 minutes (e.g. slow nix build)
        def slow_dry_activate(a, u, e, c):
            runner.current_time += 2760
            return RunResult(0, "")
        runner.cmd_handlers.insert(0, (
            lambda a, u, c: a[0].endswith("switch-to-configuration") and "dry-activate" in a,
            slow_dry_activate,
        ))

        rc = goose_cutover.main(["--run", "deploy-nightly-1"], runner=runner)
        self.assertEqual(rc, 0)
        state = json.loads(runner.files[goose_cutover.STATE_PATH])
        self.assertEqual(state["phase"], "prepared")
        self.assertFalse(any(c["argv"][:2] == ["goose-link", "set"] for c in runner.calls))


class TestSyncNightly(unittest.TestCase):
    def _setup_sync_runner(self, *, old_target="/nix/store/old-goose-1.61.1-patched.3", cand="/nix/store/cand-goose-1.62.0-patched.1"):
        runner = setup_standard_runner()
        runner.env["GOOSE_CUTOVER_HOST"] = "devbox"
        runner.env["GOOSE_CUTOVER_PROBE_MODEL"] = "claude-haiku-5-5"
        runner.env["GOOSE_CUTOVER_TURN_CUT_NOTICE"] = "/nix/store/fake-tcn/bin/turn-cut-notice"
        runner.files["/home/dev/.local/share/goose/sessions/sessions.db"] = "sqlite-db"
        runner.files["/tmp/reset-workspace.lock"] = ""

        current_link = {"path": old_target, "prev": "/nix/store/prev"}

        def gl_handler(a, u, e, c):
            if a[1] == "status":
                return RunResult(0, f"current={current_link['path']}\nprevious={current_link['prev']}\npinned={cand}\n")
            if a[1] == "set":
                current_link["prev"] = current_link["path"]
                current_link["path"] = a[2]
                return RunResult(0, "")
            return RunResult(0, "")

        def nix_build_handler(a, u, e, c):
            out_idx = a.index("--out-link") + 1
            runner.links[a[out_idx]] = cand
            return RunResult(0, "")

        ts_count = 1000
        def sys_handler(a, u, e, c):
            nonlocal ts_count
            if "ExecMainStartTimestampMonotonic" in " ".join(a):
                ts_count += 50
                return RunResult(0, f"ExecMainStartTimestampMonotonic={ts_count}\n")
            if "MainPID" in " ".join(a):
                if "honkd" in " ".join(a):
                    return RunResult(0, "MainPID=777\n")
                return RunResult(0, "MainPID=555\n")
            if "ExecStart" in " ".join(a):
                return RunResult(0, "ExecStart={ path=/nix/store/honkd/bin/honkd ; argv_0=honkd }\n")
            return RunResult(0, "")

        # Update /proc/555/exe dynamically to match current_link on restart
        def restart_handler(a, u, e, c):
            runner.links["/proc/555/exe"] = f"{current_link['path']}/bin/goose"
            return RunResult(0, "")

        def acp_handler(a, u, e, c):
            ver = goose_cutover.get_candidate_upstream_version(current_link["path"])
            return RunResult(0, json.dumps({"result": {"agentInfo": {"version": ver}}}))

        runner.cmd_handlers.insert(0, (lambda a, u, c: a[0] == "goose-link", gl_handler))
        runner.cmd_handlers.insert(0, (lambda a, u, c: a[:2] == ["nix", "build"], nix_build_handler))
        runner.cmd_handlers.insert(0, (lambda a, u, c: a[0] == "systemctl" and "show" in a, sys_handler))
        runner.cmd_handlers.insert(0, (lambda a, u, c: a[:3] == ["systemctl", "restart", "goose-serve"], restart_handler))
        runner.cmd_handlers.insert(0, (lambda a, u, c: a[0] == "curl" and any("/acp" in x for x in a), acp_handler))
        runner.cmd_handlers.insert(0, (
            lambda a, u, c: len(a) >= 4 and a[0] == "timeout" and a[2] == "/nix/store/fake-tcn/bin/turn-cut-notice",
            lambda a, u, e, c: RunResult(0, ""),
        ))
        runner.links["/proc/555/exe"] = f"{old_target}/bin/goose"
        runner.links["/proc/777/exe"] = "/nix/store/honkd/bin/honkd"
        runner.files["/proc/777/exe"] = "honkd"
        return runner, old_target, cand

    def test_sync_launcher_starts_unit(self):
        runner = setup_standard_runner()
        runner.files["/proc/self/cgroup"] = "0::/user.slice/user-1000.slice/session-1.scope\n"
        rc = goose_cutover.main(["sync", "--nightly"], runner=runner)
        self.assertEqual(rc, 0)
        started = [c["argv"] for c in runner.calls if "systemctl" in c["argv"] and "start" in c["argv"]]
        self.assertTrue(any("goose-cutover@sync-nightly-1.service" in cmd for cmd in started))

        runner2 = setup_standard_runner()
        runner2.files["/proc/self/cgroup"] = "0::/user.slice/user-1000.slice/session-1.scope\n"
        rc2 = goose_cutover.main(["sync", "--dry-run", "--force"], runner=runner2)
        self.assertEqual(rc2, 0)
        started2 = [c["argv"] for c in runner2.calls if "systemctl" in c["argv"] and "start" in c["argv"]]
        self.assertTrue(any("goose-cutover@sync-dry-force-1.service" in cmd for cmd in started2))

    def test_sync_noop_when_already_on_pinned(self):
        same = "/nix/store/cand-goose-1.62.0-patched.1"
        runner, _, _ = self._setup_sync_runner(old_target=same, cand=same)
        rc = goose_cutover.main(["--run", "sync-nightly-1"], runner=runner)
        self.assertEqual(rc, 0)
        self.assertFalse(any(c["argv"][:2] == ["goose-link", "set"] for c in runner.calls))
        self.assertFalse(any(c["argv"][:3] == ["systemctl", "restart", "goose-serve"] for c in runner.calls))
        self.assertTrue(any("worktree" in c["argv"] and "remove" in c["argv"] for c in runner.calls))

    def test_sync_dry_run_reports_change_without_flipping(self):
        runner, _, _ = self._setup_sync_runner()
        rc = goose_cutover.main(["--run", "sync-dry-nightly-1"], runner=runner)
        self.assertEqual(rc, 0)
        self.assertFalse(any(c["argv"][:2] == ["goose-link", "set"] for c in runner.calls))
        self.assertFalse(any(c["argv"][:3] == ["systemctl", "restart", "goose-serve"] for c in runner.calls))

    def test_sync_nightly_happy_path_with_turn_cut_and_custom_probe_model(self):
        runner, old_target, cand = self._setup_sync_runner()
        for name in (
            "sessions-1699000100-sync.db",
            "sessions-1699000200-sync.db",
            "sessions-1699000300-sync.db",
        ):
            runner.files[f"{goose_cutover.BACKUPS_DIR}/{name}"] = "backup"
        rc = goose_cutover.main(["--run", "sync-nightly-1"], runner=runner)
        self.assertEqual(rc, 0)

        # Verify sync-state.json updated cleanly
        st = json.loads(runner.files[goose_cutover.SYNC_STATE_PATH])
        self.assertEqual(st["phase"], "synced")
        self.assertEqual(st["store_path"], cand)
        self.assertEqual(st["version"], "1.62.0")
        self.assertNotIn("failed_candidate", st)

        # Verify custom probe model used
        honk_launches = [c["argv"] for c in runner.calls if "launch" in c["argv"] and "--model" in c["argv"]]
        self.assertTrue(len(honk_launches) >= 1)
        self.assertIn("claude-haiku-5-5", honk_launches[0])

        # Verify turn-cut snapshot before restart and notify after
        snap_idx = next(i for i, c in enumerate(runner.calls) if "snapshot-goose" in c["argv"])
        restart_idx = next(i for i, c in enumerate(runner.calls) if c["argv"][:3] == ["systemctl", "restart", "goose-serve"])
        notify_idx = next(i for i, c in enumerate(runner.calls) if "/nix/store/fake-tcn/bin/turn-cut-notice" in c["argv"] and "notify" in c["argv"])
        self.assertLess(snap_idx, restart_idx)
        self.assertLess(restart_idx, notify_idx)

        # Verify old sync backups pruned
        rm_calls = [c["argv"] for c in runner.calls if c["argv"][:2] == ["rm", "-f"]]
        self.assertTrue(any("sessions-1699000100-sync.db" in " ".join(c) for c in rm_calls))

        # Verify no nixos-rebuild / switch-to-configuration was called
        self.assertFalse(any("switch-to-configuration" in " ".join(c["argv"]) for c in runner.calls))

    def test_sync_rollback_on_probe_failure_blacklists_candidate_no_revert_pr(self):
        # Manual sync (non-nightly) runs control PONG probe; passing control blacklists candidate
        runner, old_target, cand = self._setup_sync_runner()
        tail_calls = {"n": 0}
        def tail_handler(a, u, e, c):
            tail_calls["n"] += 1
            if tail_calls["n"] == 1:
                return RunResult(0, "CRASH\n")
            return RunResult(0, "PONG\n")
        runner.cmd_handlers.insert(0, (lambda a, u, c: "tail" in a and "--text-only" in a, tail_handler))

        rc = goose_cutover.main(["--run", "sync-1"], runner=runner)
        self.assertEqual(rc, 1)

        st = json.loads(runner.files[goose_cutover.SYNC_STATE_PATH])
        self.assertEqual(st["phase"], "rolled-back")
        self.assertEqual(st["failed_candidate"], cand)

        # Rolled back link to old_target
        set_calls = [c["argv"] for c in runner.calls if c["argv"][:2] == ["goose-link", "set"]]
        self.assertEqual(set_calls[0][2], cand)
        self.assertEqual(set_calls[-1][2], old_target)

        # Never opens a revert PR on main
        self.assertFalse(any(c["argv"][:3] == ["gh", "pr", "create"] for c in runner.calls))
        self.assertFalse(any("revert" in c["argv"] for c in runner.calls))

        # Error alert sent
        alerts = [c["argv"] for c in runner.calls if "opencode-drift-alert" in c["argv"][0]]
        self.assertTrue(any("[ERROR]" in " ".join(a) and "rolled back" in " ".join(a) for a in alerts))

    def test_sync_nightly_probe_failure_aborts_fast_and_retries_next_night(self):
        # Nightly sync skips slow control probe on rollback, restores old_target fast,
        # and leaves candidate un-blacklisted so next night retries.
        runner, old_target, cand = self._setup_sync_runner()
        runner.cmd_handlers.insert(0, (
            lambda a, u, c: "tail" in a and "--text-only" in a,
            lambda a, u, e, c: RunResult(0, "TIMEOUT\n"),
        ))
        rc = goose_cutover.main(["--run", "sync-nightly-1"], runner=runner)
        self.assertEqual(rc, 1)
        st = json.loads(runner.files[goose_cutover.SYNC_STATE_PATH])
        self.assertEqual(st["phase"], "probe-aborted")
        self.assertNotIn("failed_candidate", st)
        # Only ONE honk launch (the candidate probe, no second control probe during nightly rollback)
        honk_launches = [c["argv"] for c in runner.calls if "launch" in c["argv"] and "--model" in c["argv"]]
        self.assertEqual(len(honk_launches), 1)
        alerts = [c["argv"] for c in runner.calls if "opencode-drift-alert" in c["argv"][0]]
        self.assertTrue(any("[WARNING]" in " ".join(a) and "retry next night" in " ".join(a) for a in alerts))

    def test_sync_skips_failed_candidate_until_force(self):
        runner, old_target, cand = self._setup_sync_runner()
        runner.files[goose_cutover.SYNC_STATE_PATH] = json.dumps({
            "phase": "rolled-back",
            "failed_candidate": cand,
        })
        rc = goose_cutover.main(["--run", "sync-nightly-1"], runner=runner)
        self.assertEqual(rc, 0)
        self.assertFalse(any(c["argv"][:2] == ["goose-link", "set"] for c in runner.calls))

        # With --force, proceeds and clears failed_candidate
        rc2 = goose_cutover.main(["--run", "sync-nightly-force-1"], runner=runner)
        self.assertEqual(rc2, 0)
        st = json.loads(runner.files[goose_cutover.SYNC_STATE_PATH])
        self.assertEqual(st["phase"], "synced")
        self.assertNotIn("failed_candidate", st)

    def test_sync_environmental_rollback_does_not_blacklist_candidate(self):
        runner, old_target, cand = self._setup_sync_runner()
        runner.cmd_handlers.insert(0, (
            lambda a, u, c: "tail" in a and "--text-only" in a,
            lambda a, u, e, c: RunResult(0, "TIMEOUT\n"),
        ))
        rc = goose_cutover.main(["--run", "sync-1"], runner=runner)
        self.assertEqual(rc, 1)
        st = json.loads(runner.files[goose_cutover.SYNC_STATE_PATH])
        self.assertEqual(st["phase"], "environmental-rollback")
        self.assertNotIn("failed_candidate", st)
        alerts = [c["argv"] for c in runner.calls if "opencode-drift-alert" in c["argv"][0]]
        self.assertTrue(any("[WARNING]" in " ".join(a) and "environmental" in " ".join(a) for a in alerts))

    def test_sync_lock_timeout_defers_cleanly(self):
        runner, _, _ = self._setup_sync_runner()
        runner.flock_busy.add("/tmp/reset-workspace.lock")
        rc = goose_cutover.main(["--run", "sync-nightly-1"], runner=runner)
        self.assertEqual(rc, 0)
        self.assertFalse(any(c["argv"][:2] == ["goose-link", "set"] for c in runner.calls))
        alerts = [c["argv"] for c in runner.calls if "opencode-drift-alert" in c["argv"][0]]
        self.assertTrue(any("timed out waiting for locks" in " ".join(a) for a in alerts))

    def test_sync_rollback_failure_returns_3(self):
        runner, old_target, cand = self._setup_sync_runner()
        runner.cmd_handlers.insert(0, (
            lambda a, u, c: "tail" in a and "--text-only" in a,
            lambda a, u, e, c: RunResult(0, "CRASH\n"),
        ))
        set_count = {"n": 0}
        def failing_rollback_set(a, u, e, c):
            if a[1] == "set":
                set_count["n"] += 1
                if set_count["n"] == 2:
                    return RunResult(1, "", "disk error")
            if a[1] == "status":
                return RunResult(0, f"current={cand if set_count['n'] >= 1 else old_target}\n")
            return RunResult(0, "")
        runner.cmd_handlers.insert(0, (lambda a, u, c: a[0] == "goose-link", failing_rollback_set))

        rc = goose_cutover.main(["--run", "sync-nightly-1"], runner=runner)
        self.assertEqual(rc, 3)
        st = json.loads(runner.files[goose_cutover.SYNC_STATE_PATH])
        self.assertEqual(st["phase"], "rollback-failed")
        alerts = [c["argv"] for c in runner.calls if "opencode-drift-alert" in c["argv"][0]]
        self.assertTrue(any("ROLLBACK FAILED" in " ".join(a) for a in alerts))

    def test_status_reads_sync_state_when_state_json_absent(self):
        runner = setup_standard_runner()
        runner.files[goose_cutover.SYNC_STATE_PATH] = json.dumps({"phase": "synced", "version": "1.62.0"})
        rc = goose_cutover.main(["status"], runner=runner)
        self.assertEqual(rc, 0)

    def test_sync_skips_human_rolled_back_candidate_in_previous(self):
        runner, old_target, cand = self._setup_sync_runner()
        # Simulate human `sudo goose-link rollback`: previous == cand, no environmental-rollback state
        runner.cmd_handlers.insert(0, (
            lambda a, u, c: a == ["goose-link", "status"],
            lambda a, u, e, c: RunResult(0, f"current={old_target}\nprevious={cand}\npinned={cand}\n"),
        ))
        rc = goose_cutover.main(["--run", "sync-nightly-1"], runner=runner)
        self.assertEqual(rc, 0)
        self.assertFalse(any(c["argv"][:2] == ["goose-link", "set"] for c in runner.calls))

        # Environmental rollback for the same candidate DOES retry next night
        runner2, old_target2, cand2 = self._setup_sync_runner()
        runner2.files[goose_cutover.SYNC_STATE_PATH] = json.dumps({
            "phase": "environmental-rollback",
            "candidate": cand2,
        })
        orig_calls = {"set": 0}
        def gl_env_retry(a, u, e, c):
            if a[1] == "status":
                cur = cand2 if orig_calls["set"] >= 1 else old_target2
                prev = old_target2 if orig_calls["set"] >= 1 else cand2
                return RunResult(0, f"current={cur}\nprevious={prev}\npinned={cand2}\n")
            if a[1] == "set":
                orig_calls["set"] += 1
                runner2.links["/proc/555/exe"] = f"{a[2]}/bin/goose"
                return RunResult(0, "")
            return RunResult(0, "")
        runner2.cmd_handlers.insert(0, (lambda a, u, c: a[0] == "goose-link", gl_env_retry))
        runner2.cmd_handlers.insert(0, (
            lambda a, u, c: a[0] == "curl" and any("/acp" in x for x in a),
            lambda a, u, e, c: RunResult(0, json.dumps({"result": {"agentInfo": {"version": "1.62.0"}}})),
        ))
        runner2.cmd_handlers.insert(0, (
            lambda a, u, c: a[:3] == ["systemctl", "restart", "goose-serve"],
            lambda a, u, e, c: RunResult(0, ""),
        ))
        rc2 = goose_cutover.main(["--run", "sync-nightly-1"], runner=runner2)
        self.assertEqual(rc2, 0)
        self.assertEqual(orig_calls["set"], 1)

    def test_sync_stall_watch_failure_treated_as_environmental(self):
        runner, old_target, cand = self._setup_sync_runner()
        runner.cmd_handlers.insert(0, (
            lambda a, u, c: a[0] == "journalctl" and any("stall-watch.service" in x for x in a),
            lambda a, u, e, c: RunResult(0, json.dumps({"ts": int(runner.now() * 1000) + 5000, "ok": False}) + "\n"),
        ))
        rc = goose_cutover.main(["--run", "sync-nightly-1"], runner=runner)
        self.assertEqual(rc, 1)
        st = json.loads(runner.files[goose_cutover.SYNC_STATE_PATH])
        self.assertEqual(st["phase"], "probe-aborted")
        self.assertEqual(st["step"], "stall-watch-check")
        self.assertNotIn("failed_candidate", st)

    def test_sync_pre_flip_build_failure_records_phase_and_cleans_worktree(self):
        runner, old_target, cand = self._setup_sync_runner()
        runner.cmd_handlers.insert(0, (
            lambda a, u, c: a[:2] == ["nix", "build"],
            lambda a, u, e, c: RunResult(1, "", "build error"),
        ))
        rc = goose_cutover.main(["--run", "sync-nightly-1"], runner=runner)
        self.assertEqual(rc, 1)
        st = json.loads(runner.files[goose_cutover.SYNC_STATE_PATH])
        self.assertEqual(st["phase"], "pre-flip-failed")
        self.assertTrue(any("worktree" in c["argv"] and "remove" in c["argv"] for c in runner.calls))
        self.assertFalse(any(c["argv"][:2] == ["goose-link", "set"] for c in runner.calls))

    def test_sync_succeeds_when_reset_workspace_lock_absent(self):
        runner, old_target, cand = self._setup_sync_runner()
        del runner.files["/tmp/reset-workspace.lock"]
        rc = goose_cutover.main(["--run", "sync-nightly-1"], runner=runner)
        self.assertEqual(rc, 0)
        st = json.loads(runner.files[goose_cutover.SYNC_STATE_PATH])
        self.assertEqual(st["phase"], "synced")

    def _stall_watch_calls(self, runner):
        return [c["argv"] for c in runner.calls if any("stall-watch" in a for a in c["argv"])]

    def test_sync_default_uses_stall_watch(self):
        runner, old_target, cand = self._setup_sync_runner()
        rc = goose_cutover.main(["--run", "sync-nightly-1"], runner=runner)
        self.assertEqual(rc, 0)
        calls = self._stall_watch_calls(runner)
        self.assertTrue(any(c[:3] == ["systemctl", "--user", "stop"] for c in calls))
        self.assertTrue(any(c[:3] == ["systemctl", "--user", "start"] for c in calls))
        self.assertTrue(any(c[0] == "journalctl" for c in calls))

    def test_sync_without_stall_watch_issues_no_stall_watch_command(self):
        runner, old_target, cand = self._setup_sync_runner()
        runner.env["GOOSE_CUTOVER_STALL_WATCH"] = "0"
        rc = goose_cutover.main(["--run", "sync-nightly-1"], runner=runner)
        self.assertEqual(rc, 0)
        st = json.loads(runner.files[goose_cutover.SYNC_STATE_PATH])
        self.assertEqual(st["phase"], "synced")
        self.assertEqual(self._stall_watch_calls(runner), [])
        self.assertTrue(any(c["argv"][:3] == ["systemctl", "restart", "goose-serve"] for c in runner.calls))

    def test_sync_rollback_without_stall_watch_issues_no_stall_watch_command(self):
        for nightly in (False, True):
            runner, old_target, cand = self._setup_sync_runner()
            runner.env["GOOSE_CUTOVER_STALL_WATCH"] = "0"
            tail_calls = {"n": 0}

            def tail_handler(a, u, e, c, tail_calls=tail_calls):
                tail_calls["n"] += 1
                return RunResult(0, "CRASH\n" if tail_calls["n"] == 1 else "PONG\n")

            runner.cmd_handlers.insert(0, (lambda a, u, c: "tail" in a and "--text-only" in a, tail_handler))
            rc = goose_cutover.main(["--run", "sync-nightly-1" if nightly else "sync-1"], runner=runner)
            self.assertEqual(rc, 1)
            set_calls = [c["argv"] for c in runner.calls if c["argv"][:2] == ["goose-link", "set"]]
            self.assertEqual(set_calls[-1][2], old_target)
            self.assertEqual(self._stall_watch_calls(runner), [])

    def test_prepare_and_deploy_refused_on_non_cloudbox_host(self):
        runner = setup_standard_runner()
        runner.env["GOOSE_CUTOVER_HOST"] = "devbox"
        runner.files["/proc/self/cgroup"] = "0::/user.slice/user-1000.slice/session-1.scope\n"
        self.assertEqual(goose_cutover.main(["prepare", "902"], runner=runner), 2)
        self.assertEqual(goose_cutover.main(["deploy"], runner=runner), 2)
        runner.files["/proc/self/cgroup"] = "0::/system.slice/goose-cutover@deploy-1.service\n"
        self.assertEqual(goose_cutover.main(["--run", "deploy-1"], runner=runner), 2)


if __name__ == "__main__":
    unittest.main()
