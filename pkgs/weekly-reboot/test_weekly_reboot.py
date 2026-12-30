#!/usr/bin/env python3
"""Hermetic unit tests for pkgs/weekly-reboot/weekly_reboot.py."""

from __future__ import annotations

import datetime as dt
import io
import json
import os
import sys
import unittest
from contextlib import redirect_stdout
from typing import Any, Callable, Optional

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import weekly_reboot as wr  # noqa: E402


TEST_SHA = "a" * 40
OLD_GEN = "/nix/store/11111111111111111111111111111111-nixos-system-old"
NEW_GEN = "/nix/store/22222222222222222222222222222222-nixos-system-new"

# Tuesday 2026-12-29 08:30:00 UTC (ISO week 2026-W53)
TUE_0830_UTC = dt.datetime(2026, 12, 29, 8, 30, 0, tzinfo=dt.timezone.utc).timestamp()
TUE_0959_UTC = dt.datetime(2026, 12, 29, 9, 59, 0, tzinfo=dt.timezone.utc).timestamp()
TUE_1000_UTC = dt.datetime(2026, 12, 29, 10, 0, 0, tzinfo=dt.timezone.utc).timestamp()
MON_1200_UTC = dt.datetime(2026, 12, 28, 12, 0, 0, tzinfo=dt.timezone.utc).timestamp()
WED_1200_UTC = dt.datetime(2026, 12, 30, 12, 0, 0, tzinfo=dt.timezone.utc).timestamp()
NEXT_WEEK_TUE = dt.datetime(2027, 1, 5, 8, 30, 0, tzinfo=dt.timezone.utc).timestamp()


class FakeClock(wr.Clock):
    def __init__(self, start: float = TUE_0830_UTC):
        self.t = start
        self.sleeps: list[float] = []

    def now(self) -> float:
        return self.t

    def sleep(self, seconds: float) -> None:
        self.sleeps.append(seconds)
        self.t += seconds


class FakeHttp(wr.HttpClient):
    def __init__(self, handler: Optional[Callable[..., Any]] = None):
        self.handler = handler
        self.requests: list[dict[str, Any]] = []

    def request(
        self,
        method: str,
        url: str,
        headers: Optional[dict[str, str]] = None,
        json_body: Optional[dict[str, Any]] = None,
        timeout: float = 10.0,
    ) -> tuple[int, str]:
        rec = {
            "method": method,
            "url": url,
            "headers": dict(headers or {}),
            "json_body": json_body,
            "timeout": timeout,
        }
        self.requests.append(rec)
        if self.handler is not None:
            return self.handler(rec)
        if "/stats" in url or "/api/health" in url:
            return 200, "ok"
        if "/actuator/health" in url:
            return 200, '{"status":"UP"}'
        return 200, "{}"


class FakeRunner(wr.Runner):
    def __init__(self):
        self.files: dict[str, bytes] = {}
        self.executables: set[str] = set()
        self.links: dict[str, str] = {}
        self.env: dict[str, str] = {"GH_TOKEN": "ghp_testtoken"}
        self.commands: list[dict[str, Any]] = []
        self.gh_vars: dict[str, str] = {}
        self.gh_fail: Optional[str] = None
        self.disk_free: int = 50 * (1024 ** 3)
        self.ports: set[tuple[str, int]] = {("127.0.0.1", 3456), ("127.0.0.1", 3457)}
        self.locks_held: list[str] = []
        self.dev_locks_held: list[str] = []
        self.busy_locks: set[str] = set()
        self.handler: Optional[Callable[..., Optional[wr.RunResult]]] = None
        self.active_units: set[str] = {
            "docker.service",
            "lgtm-mono.service",
            "goose-serve.service",
            "pigeon-daemon.service",
            "container@em-ci-1.service",
            "container@em-ci-2.service",
            "container@em-ci-3.service",
            "container@em-ci-4.service",
            "container@pci-cfp.service",
            "container@pci-eap.service",
            "container@pci-eap2.service",
            "em-ci-failover.timer",
            "em-ci-pending-restart.timer",
            "sshd.service",
            "tailscaled.service",
            "NetworkManager.service",
            "display-manager.service",
            "systemd-bless-boot.service",
            "sunshine.service",
        }
        self.failed_units: str = ""
        self.dev_failed_user_units: str = ""
        self.docker_running: list[str] = [
            "dev-gateway-1",
            "dev-redis-1",
            "dev-postgres-1",
            "coffee-journal-selfhost-app-1",
            "coffee-journal-selfhost-db-1",
        ]
        self.gh_runs: dict[str, list[dict[str, Any]]] = {}
        self.gh_run_status: dict[tuple[str, int], dict[str, Any]] = {}
        self.gh_reruns: list[tuple[str, int, str]] = []
        self.open_prs: list[dict[str, Any]] = []
        self.main_sha: str = TEST_SHA

    def set_text(self, path: str, text: str) -> None:
        self.files[path] = text.encode("utf-8")

    def set_bytes(self, path: str, data: bytes) -> None:
        self.files[path] = data

    def run(
        self,
        argv: list[str],
        env: Optional[dict[str, str]] = None,
        input_bytes: Optional[bytes] = None,
        timeout: Optional[float] = None,
        binary_stdout: bool = False,
    ) -> wr.RunResult:
        rec = {
            "argv": list(argv),
            "env": dict(env) if env is not None else None,
            "input_bytes": input_bytes,
            "timeout": timeout,
        }
        self.commands.append(rec)

        if self.handler is not None:
            custom = self.handler(argv, env, input_bytes)
            if custom is not None:
                return custom

        # Built-in GitHub CLI mock
        if argv[0] == "gh":
            if self.gh_fail:
                return wr.RunResult(1, "", self.gh_fail)
            if argv[1:3] == ["pr", "list"]:
                return wr.RunResult(0, json.dumps(self.open_prs), "")
            if argv[1] == "api":
                return self._handle_gh_api(argv, input_bytes)

        # Systemctl local mock
        if argv[0] == "systemctl":
            if argv[1:3] == ["is-active", "--quiet"]:
                unit = argv[3]
                return wr.RunResult(0 if unit in self.active_units else 3, "", "")
            if argv[1:3] == ["stop", "--no-block"]:
                self.active_units.discard(argv[3])
                return wr.RunResult(0, "", "")
            if argv[1:3] == ["start", "--no-block"]:
                self.active_units.add(argv[3])
                return wr.RunResult(0, "", "")
            if argv[1] == "start":
                self.active_units.add(argv[2])
                return wr.RunResult(0, "", "")
            if argv[1:3] == ["mask", "--runtime"]:
                self.active_units.discard(argv[3])
                return wr.RunResult(0, "", "")
            if argv[1:3] == ["unmask", "--runtime"]:
                return wr.RunResult(0, "", "")
            if argv[1] == "--failed":
                return wr.RunResult(0, self.failed_units, "")
            if argv[1] == "list-timers":
                return wr.RunResult(0, "NEXT LEFT UNIT\nTue 2027-01-05 weekly-reboot-run.timer", "")

        # dev user systemctl
        if argv[:4] == ["runuser", "-u", "dev", "--"] and "systemctl" in argv and "--failed" in argv:
            return wr.RunResult(0, self.dev_failed_user_units, "")

        # docker mock
        if argv[:2] == ["docker", "info"]:
            return wr.RunResult(0, "Server Version: 27.0", "")
        if argv[:3] == ["docker", "ps", "--format"]:
            return wr.RunResult(0, "\n".join(self.docker_running), "")
        if argv[:2] == ["docker", "start"]:
            name = argv[2]
            if name not in self.docker_running:
                self.docker_running.append(name)
            return wr.RunResult(0, name, "")

        # nix-env / switch-to-configuration
        if argv[0] == "nix-env":
            if "--set" in argv:
                idx = argv.index("--set")
                self.links[argv[argv.index("-p") + 1]] = argv[idx + 1]
            return wr.RunResult(0, "", "")
        if argv[0].endswith("/bin/switch-to-configuration"):
            gen = argv[0].rsplit("/bin/", 1)[0]
            self.links["/run/current-system"] = gen
            return wr.RunResult(0, "", "")

        # nix build
        if argv[:2] == ["nix", "build"]:
            out_link = argv[argv.index("--out-link") + 1]
            self.links[out_link] = NEW_GEN
            return wr.RunResult(0, "", "")

        # git / pgrep / runuser defaults
        if argv[0] == "git" and "rev-list" in argv:
            return wr.RunResult(0, "0\n", "")
        if argv[0] == "git" and "merge-base" in argv:
            return wr.RunResult(0, "", "")
        if argv[0] == "pgrep":
            return wr.RunResult(1, "", "")
        if argv[:3] == ["runuser", "-u", "dev"]:
            return wr.RunResult(0, "", "")
        if argv[0] == "systemd-run":
            return wr.RunResult(0, "", "")
        return wr.RunResult(0, "", "")

    def _handle_gh_api(self, argv: list[str], input_bytes: Optional[bytes]) -> wr.RunResult:
        # Find endpoint (first non-flag arg after "api")
        method = "GET"
        i = 2
        endpoint = ""
        while i < len(argv):
            if argv[i] == "-X" and i + 1 < len(argv):
                method = argv[i + 1].upper()
                i += 2
            elif argv[i] in ("--input", "--jq", "-H") and i + 1 < len(argv):
                i += 2
            elif argv[i].startswith("-"):
                i += 1
            else:
                endpoint = argv[i]
                i += 1

        if endpoint.endswith("/commits/main"):
            return wr.RunResult(0, self.main_sha + "\n", "")

        if "/actions/variables/" in endpoint:
            name = endpoint.rsplit("/", 1)[1]
            if method == "GET":
                if name not in self.gh_vars:
                    return wr.RunResult(1, "", f"gh: Not Found (HTTP 404)")
                return wr.RunResult(0, json.dumps({"name": name, "value": self.gh_vars[name]}), "")
            if method == "PATCH":
                if name not in self.gh_vars:
                    return wr.RunResult(1, "", "gh: Not Found (HTTP 404)")
                obj = json.loads((input_bytes or b"{}").decode("utf-8"))
                self.gh_vars[name] = str(obj["value"])
                return wr.RunResult(0, "{}", "")

        if endpoint.endswith("/actions/variables") and method == "POST":
            obj = json.loads((input_bytes or b"{}").decode("utf-8"))
            self.gh_vars[obj["name"]] = str(obj["value"])
            return wr.RunResult(0, "{}", "")

        if "/actions/runs?status=in_progress" in endpoint:
            repo = endpoint.split("repos/", 1)[1].split("/actions/", 1)[0]
            return wr.RunResult(0, json.dumps({"workflow_runs": self.gh_runs.get(repo, [])}), "")

        if "/actions/runs/" in endpoint and endpoint.endswith("/rerun-failed-jobs") and method == "POST":
            repo = endpoint.split("repos/", 1)[1].split("/actions/", 1)[0]
            run_id = int(endpoint.split("/runs/", 1)[1].split("/", 1)[0])
            self.gh_reruns.append((repo, run_id, "failed_only"))
            return wr.RunResult(0, "{}", "")

        if "/actions/runs/" in endpoint and endpoint.endswith("/rerun") and method == "POST":
            repo = endpoint.split("repos/", 1)[1].split("/actions/", 1)[0]
            run_id = int(endpoint.split("/runs/", 1)[1].split("/", 1)[0])
            self.gh_reruns.append((repo, run_id, "full"))
            return wr.RunResult(0, "{}", "")

        if "/actions/runs/" in endpoint and method == "GET":
            repo = endpoint.split("repos/", 1)[1].split("/actions/", 1)[0]
            run_id = int(endpoint.split("/runs/", 1)[1].split("?", 1)[0])
            info = self.gh_run_status.get((repo, run_id), {"id": run_id, "status": "completed", "conclusion": "success"})
            return wr.RunResult(0, json.dumps(info), "")

        return wr.RunResult(0, "{}", "")

    def exists(self, path: str) -> bool:
        return path in self.files or path in self.links

    def is_executable(self, path: str) -> bool:
        return path in self.executables

    def read_file(self, path: str) -> str:
        if path not in self.files:
            raise FileNotFoundError(path)
        return self.files[path].decode("utf-8")

    def read_bytes(self, path: str) -> bytes:
        if path not in self.files:
            raise FileNotFoundError(path)
        return self.files[path]

    def write_file_atomic(self, path: str, content: str) -> None:
        self.files[path] = content.encode("utf-8")

    def makedirs(self, path: str) -> None:
        pass

    def remove(self, path: str) -> None:
        self.files.pop(path, None)
        self.links.pop(path, None)

    def listdir(self, path: str) -> list[str]:
        prefix = path.rstrip("/") + "/"
        names = set()
        for k in self.files:
            if k.startswith(prefix):
                rest = k[len(prefix):]
                if "/" not in rest:
                    names.add(rest)
        return sorted(names)

    def realpath(self, path: str) -> str:
        return self.links.get(path, path)

    def disk_free_bytes(self, path: str) -> int:
        return self.disk_free

    def flock_acquire(self, path: str, exclusive: bool = True, nonblocking: bool = True) -> Any:
        if path in self.busy_locks:
            raise BlockingIOError(f"busy: {path}")
        self.locks_held.append(path)
        return ("flock", path)

    def flock_release(self, handle: Any) -> None:
        if handle and handle[1] in self.locks_held:
            self.locks_held.remove(handle[1])

    def hold_dev_lock(self, path: str) -> Any:
        if path in self.busy_locks:
            raise BlockingIOError(f"busy: {path}")
        self.dev_locks_held.append(path)
        return ("devlock", path)

    def release_dev_lock(self, handle: Any) -> None:
        if handle and handle[1] in self.dev_locks_held:
            self.dev_locks_held.remove(handle[1])

    def tcp_listening(self, host: str, port: int, timeout: float = 2.0) -> bool:
        return (host, port) in self.ports

    def get_env(self, name: str) -> Optional[str]:
        return self.env.get(name)


def make_env(host: str = "cloudbox", now: float = TUE_0830_UTC):
    cfg = wr.Config(local_host=host)
    runner = FakeRunner()
    clock = FakeClock(now)
    http = FakeHttp()
    runner.set_text(cfg.pigeon_token_file, "pigeon-secret-token")
    runner.set_text(cfg.slack_webhook_file, "https://hooks.slack.test/services/T/B/X")
    runner.set_text(cfg.boot_id_path, "boot-1")
    runner.links[cfg.booted_system_path] = OLD_GEN
    runner.links[cfg.current_system_path] = OLD_GEN
    runner.links[cfg.target_link] = NEW_GEN
    week = wr.iso_week(now)
    runner.gh_vars[wr.VAR_TARGET] = json.dumps({"week": week, "rev": TEST_SHA, "ts": int(now)})
    # Default upstream green so cloudbox/devbox tests focus on the thing under test
    runner.gh_vars[wr.HOST_VARS["gamebox"]] = json.dumps(
        {"week": week, "host": "gamebox", "status": "ok", "ts": int(now), "last_ok_ts": int(now)}
    )
    if host == "cloudbox":
        runner.gh_vars[wr.HOST_VARS["devbox"]] = json.dumps(
            {"week": week, "host": "devbox", "status": "ok", "ts": int(now), "last_ok_ts": int(now)}
        )
    orch = wr.WeeklyReboot(cfg, runner, clock, http)
    return cfg, runner, clock, http, orch


def host_state(runner: FakeRunner, host: str) -> dict[str, Any]:
    return json.loads(runner.gh_vars[wr.HOST_VARS[host]])


def alert_posts(http: FakeHttp) -> list[dict[str, Any]]:
    return [r for r in http.requests if r["method"] == "POST"]


class TestIsoWeekHelpers(unittest.TestCase):
    def test_next_tuesday_iso_week_windows(self):
        self.assertEqual(wr.iso_week(TUE_0830_UTC), "2026-W53")
        self.assertEqual(wr.next_tuesday_iso_week(MON_1200_UTC), "2026-W53")
        self.assertEqual(wr.next_tuesday_iso_week(TUE_0959_UTC), "2026-W53")
        # At or after Tuesday 10:00 UTC -> next week!
        self.assertEqual(wr.next_tuesday_iso_week(TUE_1000_UTC), "2027-W01")
        self.assertEqual(wr.next_tuesday_iso_week(WED_1200_UTC), "2027-W01")


class TestAlertManager(unittest.TestCase):
    def test_pigeon_2xx_succeeds_without_webhook(self):
        cfg, runner, clock, http, orch = make_env()
        ok = orch.alerts.send("2026-W53-cloudbox-test", "hello", severity="critical")
        self.assertTrue(ok)
        self.assertEqual(len(http.requests), 1)
        self.assertEqual(http.requests[0]["url"], cfg.pigeon_url)
        self.assertEqual(http.requests[0]["headers"]["Authorization"], "Bearer pigeon-secret-token")
        # Critical normalized to error so pigeon doesn't downgrade to info!
        self.assertEqual(http.requests[0]["json_body"]["severity"], "error")
        self.assertTrue(runner.exists(os.path.join(cfg.alerts_dir, "2026-W53-cloudbox-test")))

    def test_pigeon_down_falls_back_to_slack(self):
        def h(req):
            if req["url"].startswith("http://127.0.0.1"):
                raise OSError("connection refused")
            return 200, "ok"

        cfg, runner, clock, http, orch = make_env()
        http.handler = h
        self.assertTrue(orch.alerts.send("k1", "pigeon down"))
        self.assertEqual(len(http.requests), 2)
        self.assertIn("hooks.slack.test", http.requests[1]["url"])

    def test_pigeon_401_falls_back_to_slack(self):
        def h(req):
            if req["url"].startswith("http://127.0.0.1"):
                return 401, "unauthorized"
            return 200, "ok"

        cfg, runner, clock, http, orch = make_env()
        http.handler = h
        self.assertTrue(orch.alerts.send("k2", "bad token"))
        self.assertEqual(len(http.requests), 2)
        self.assertIn("hooks.slack.test", http.requests[1]["url"])

    def test_both_fail_queues_undelivered_and_retry_delivers(self):
        cfg, runner, clock, http, orch = make_env()
        http.handler = lambda req: (503, "down")
        self.assertFalse(orch.alerts.send("k3", "all down"))
        undel = os.path.join(cfg.undelivered_dir, "k3.json")
        self.assertTrue(runner.exists(undel))
        self.assertFalse(runner.exists(os.path.join(cfg.alerts_dir, "k3")))

        # Later pigeon recovers -> retry delivers and deletes undelivered file
        http.handler = lambda req: (200, "ok")
        delivered, remaining = orch.alerts.retry_undelivered()
        self.assertEqual((delivered, remaining), (1, 0))
        self.assertFalse(runner.exists(undel))
        self.assertTrue(runner.exists(os.path.join(cfg.alerts_dir, "k3")))

    def test_dedup_non_week_scoped_vs_per_week(self):
        cfg, runner, clock, http, orch = make_env()
        # Non-week-scoped key alerts only once even across weeks
        orch.alerts.send("devbox-skipped_unwired", "unwired 1")
        orch.alerts.send("devbox-skipped_unwired", "unwired 2")
        self.assertEqual(len(http.requests), 1)
        # Per-week key alerts again in a new week
        orch.alerts.send("2026-W53-devbox-fail", "fail w53")
        orch.alerts.send("2026-W53-devbox-fail", "fail w53 dup")
        orch.alerts.send("2027-W01-devbox-fail", "fail w01")
        self.assertEqual(len(http.requests), 3)


class TestGitHubVarStore(unittest.TestCase):
    def test_404_vs_api_error(self):
        cfg, runner, clock, http, orch = make_env()
        self.assertIsNone(orch.store.get_var("DOES_NOT_EXIST"))
        runner.gh_fail = "HTTP 502 Bad Gateway"
        with self.assertRaises(wr.GitHubApiError):
            orch.store.get_var("DOES_NOT_EXIST")

    def test_set_var_creates_on_404_and_updates_on_existing(self):
        cfg, runner, clock, http, orch = make_env()
        orch.store.set_var("WEEKLY_REBOOT_PAUSE", "1")
        self.assertEqual(runner.gh_vars["WEEKLY_REBOOT_PAUSE"], "1")
        orch.store.set_var("WEEKLY_REBOOT_PAUSE", "0")
        self.assertEqual(runner.gh_vars["WEEKLY_REBOOT_PAUSE"], "0")

    def test_write_host_state_preserves_last_ok_ts(self):
        cfg, runner, clock, http, orch = make_env()
        orch.store.write_host_state("cloudbox", "2026-W53", "ok")
        ok_ts = host_state(runner, "cloudbox")["last_ok_ts"]
        clock.t += 3600
        orch.store.write_host_state("cloudbox", "2026-W53", "failed", reason="boom")
        st = host_state(runner, "cloudbox")
        self.assertEqual(st["last_ok_ts"], ok_ts)
        self.assertEqual(st["status"], "failed")


class TestPrePinAndPreBuild(unittest.TestCase):
    def test_pre_pin_alerts_once_when_flake_lock_pr_open(self):
        cfg, runner, clock, http, orch = make_env("devbox")
        runner.open_prs = [{"number": 1234, "url": "https://github.com/johnnymo87/workstation/pull/1234"}]
        self.assertEqual(orch.cmd_pre_pin(), 0)
        target = json.loads(runner.gh_vars[wr.VAR_TARGET])
        self.assertEqual(target["rev"], TEST_SHA)
        self.assertEqual(len(http.requests), 1)
        self.assertIn("#1234", http.requests[0]["json_body"]["text"])
        # Re-running same week deduplicates the warning
        self.assertEqual(orch.cmd_pre_pin(), 0)
        self.assertEqual(len(http.requests), 1)

    def test_pre_pin_silent_when_merged(self):
        cfg, runner, clock, http, orch = make_env("devbox")
        runner.open_prs = []
        self.assertEqual(orch.cmd_pre_pin(), 0)
        self.assertEqual(len(http.requests), 0)

    def test_pre_pin_fail_closed_on_github_error(self):
        cfg, runner, clock, http, orch = make_env("devbox")
        runner.gh_fail = "network unreachable"
        self.assertEqual(orch.cmd_pre_pin(), 1)
        self.assertEqual(len(http.requests), 1)

    def test_pre_build_creates_gc_root_and_refuses_bad_gen(self):
        cfg, runner, clock, http, orch = make_env("cloudbox")
        self.assertEqual(orch.cmd_pre_build("cloudbox"), 0)
        self.assertEqual(runner.links[cfg.target_link], NEW_GEN)

        # Mark NEW_GEN bad -> refuses
        runner.set_text(cfg.bad_gens_file, json.dumps([NEW_GEN]))
        self.assertEqual(orch.cmd_pre_build("cloudbox"), 1)
        self.assertEqual(host_state(runner, "cloudbox")["reason"], "known_bad_generation")
        self.assertEqual(len(http.requests), 1)

    def test_pre_build_gamebox_fetches_asset_locally_without_gh_token_over_ssh(self):
        cfg, runner, clock, http, orch = make_env("devbox")
        payload = b"binary-cfp-shaper"
        sri = wr.compute_sri_sha256(payload)
        want_path = "/nix/store/33333333333333333333333333333333-cfp-shaper-x86_64"
        src_list = [{"name": "cfp-shaper", "url": "repos/x/y/releases/assets/1", "outputHash": sri, "storePath": want_path}]
        ssh_cmds: list[dict[str, Any]] = []

        def h(argv, env, inp):
            if argv[:5] == ["runuser", "-u", "dev", "--", "ssh"]:
                ssh_cmds.append({"argv": argv, "env": env})
                joined = " ".join(argv)
                if "nix path-info" in joined:
                    return wr.RunResult(1, "", "not found")
                if "nix store add" in joined:
                    return wr.RunResult(0, want_path + "\n", "")
                if "readlink -f" in joined:
                    return wr.RunResult(0, NEW_GEN + "\n", "")
                return wr.RunResult(0, "", "")
            if argv[:3] == ["nix", "eval", "--json"]:
                return wr.RunResult(0, json.dumps(src_list), "")
            if argv[:3] == ["nix", "eval", "--raw"]:
                return wr.RunResult(0, "/nix/store/aaa.drv\n", "")
            if argv[:6] == ["runuser", "-u", "dev", "--", "nix", "copy"]:
                return wr.RunResult(0, "", "")
            if argv[:2] == ["gh", "api"] and "releases/assets/1" in argv[2]:
                return wr.RunResult(0, "", "", stdout_bytes=payload)
            return None

        runner.handler = h
        self.assertEqual(orch.cmd_pre_build("gamebox"), 0)
        self.assertTrue(ssh_cmds)
        for cmd in ssh_cmds:
            self.assertNotIn("GH_TOKEN", cmd["env"] or {})
            self.assertNotIn("ghp_testtoken", " ".join(cmd["argv"]))

    def test_pre_build_gamebox_rejects_hash_mismatch(self):
        cfg, runner, clock, http, orch = make_env("devbox")
        bad_sri = "sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="
        want_path = "/nix/store/33333333333333333333333333333333-cfp-shaper-x86_64"
        src_list = [{"name": "cfp-shaper", "url": "repos/x/y/releases/assets/1", "outputHash": bad_sri, "storePath": want_path}]
        copied = []

        def h(argv, env, inp):
            if argv[:5] == ["runuser", "-u", "dev", "--", "ssh"]:
                if "nix path-info" in argv[-1]:
                    return wr.RunResult(1, "", "not found")
                copied.append(argv)
                return wr.RunResult(0, "", "")
            if argv[:3] == ["nix", "eval", "--json"]:
                return wr.RunResult(0, json.dumps(src_list), "")
            if argv[:2] == ["gh", "api"] and "releases/assets/1" in argv[2]:
                return wr.RunResult(0, "", "", stdout_bytes=b"tampered")
            return None

        runner.handler = h
        self.assertEqual(orch.cmd_pre_build("gamebox"), 1)
        self.assertFalse(copied)
        self.assertEqual(len(alert_posts(http)), 1)


class TestCloudboxLgtmMono(unittest.TestCase):
    def test_lgtm_mono_drained_and_masked_through_switch(self):
        cfg, runner, clock, http, orch = make_env("cloudbox")
        events: list[str] = []

        def h(argv, env, inp):
            if argv[:3] == ["systemctl", "stop", "--no-block"] and argv[3] == "lgtm-mono.service":
                events.append("stop")
                runner.active_units.discard("lgtm-mono.service")
                return wr.RunResult(0, "", "")
            if argv[:3] == ["systemctl", "mask", "--runtime"] and argv[3] == "lgtm-mono.service":
                events.append("mask")
                return wr.RunResult(0, "", "")
            if argv[0].endswith("/bin/switch-to-configuration"):
                events.append("switch")
                runner.links[cfg.current_system_path] = NEW_GEN
                return wr.RunResult(0, "", "")
            if argv[0] == "systemd-run" and "--no-block" in argv:
                events.append("reboot")
                return wr.RunResult(0, "", "")
            return None

        runner.handler = h
        self.assertEqual(orch.cmd_run("cloudbox"), 0)
        self.assertEqual(events, ["stop", "mask", "switch", "reboot"])
        self.assertEqual(host_state(runner, "cloudbox")["status"], "rebooting")
        self.assertFalse(runner.exists(cfg.target_link))
        self.assertTrue(runner.exists(cfg.pending_file))
        pending = json.loads(runner.read_file(cfg.pending_file))
        self.assertEqual(
            pending["goose_snap_path"],
            os.path.join(cfg.state_dir, "snapshots", "goose-snap-2026-W53.json"),
        )

    def test_lgtm_drain_timeout_restarts_and_aborts(self):
        cfg, runner, clock, http, orch = make_env("cloudbox")
        restarted = []

        def h(argv, env, inp):
            if argv[:3] == ["systemctl", "stop", "--no-block"]:
                # Keep lgtm-mono active to simulate drain hang
                return wr.RunResult(0, "", "")
            if argv[:3] == ["systemctl", "start", "--no-block"] and argv[3] == "lgtm-mono.service":
                restarted.append(True)
                return wr.RunResult(0, "", "")
            return None

        runner.handler = h
        self.assertEqual(orch.cmd_run("cloudbox"), 1)
        self.assertTrue(restarted)
        self.assertEqual(host_state(runner, "cloudbox")["reason"], "lgtm_drain_timeout")
        self.assertEqual(len(http.requests), 1)

    def test_switch_failure_rolls_back_and_unmasks_lgtm(self):
        cfg, runner, clock, http, orch = make_env("cloudbox")
        unmasked = []
        started = []
        reboots = []

        def h(argv, env, inp):
            if argv[:3] == ["systemctl", "unmask", "--runtime"]:
                unmasked.append(argv[3])
            if argv[:3] == ["systemctl", "start", "--no-block"] and argv[3] == "lgtm-mono.service":
                started.append(True)
            if argv[0].startswith(NEW_GEN) and argv[0].endswith("/bin/switch-to-configuration"):
                return wr.RunResult(4, "", "unit failed")
            if argv[0].startswith(OLD_GEN) and argv[0].endswith("/bin/switch-to-configuration"):
                return wr.RunResult(0, "", "")
            if argv[0] == "systemd-run" and "--no-block" in argv:
                reboots.append(True)
            return None

        runner.handler = h
        self.assertEqual(orch.cmd_run("cloudbox"), 1)
        self.assertEqual(unmasked, ["lgtm-mono.service"])
        self.assertTrue(started)
        self.assertFalse(reboots)
        self.assertEqual(runner.links["/nix/var/nix/profiles/system"], OLD_GEN)
        self.assertIn("switch_rolled_back", host_state(runner, "cloudbox")["reason"])

    def test_lgtm_active_after_switch_triggers_rollback(self):
        cfg, runner, clock, http, orch = make_env("cloudbox")
        unmasked = []
        reboots = []

        def h(argv, env, inp):
            if argv[:3] == ["systemctl", "stop", "--no-block"] and argv[3] == "lgtm-mono.service":
                runner.active_units.discard("lgtm-mono.service")
                return wr.RunResult(0, "", "")
            if argv[:3] == ["systemctl", "unmask", "--runtime"]:
                unmasked.append(argv[3])
            if argv[0].startswith(NEW_GEN) and argv[0].endswith("/bin/switch-to-configuration"):
                # Simulate lgtm-mono somehow coming back active during switch
                runner.active_units.add("lgtm-mono.service")
                return wr.RunResult(0, "", "")
            if argv[0] == "systemd-run" and "--no-block" in argv:
                reboots.append(True)
            return None

        runner.handler = h
        self.assertEqual(orch.cmd_run("cloudbox"), 1)
        self.assertEqual(unmasked, ["lgtm-mono.service"])
        self.assertFalse(reboots)
        self.assertEqual(runner.links["/nix/var/nix/profiles/system"], OLD_GEN)
        self.assertIn("lgtm-mono", host_state(runner, "cloudbox")["reason"])


class TestDevboxHostRebootHook(unittest.TestCase):
    def test_unwired_alerts_once_and_does_not_block_cloudbox(self):
        cfg, runner, clock, http, orch = make_env("devbox")
        self.assertEqual(orch.cmd_run("devbox", em_hook_enabled=False), 0)
        self.assertEqual(host_state(runner, "devbox")["status"], "skipped_unwired")
        self.assertEqual(len(http.requests), 1)

        # Next week: still unwired -> NO second alert (non-week-scoped dedup)!
        clock.t = NEXT_WEEK_TUE
        next_week = wr.iso_week(clock.t)
        runner.gh_vars[wr.VAR_TARGET] = json.dumps({"week": next_week, "rev": TEST_SHA, "ts": int(clock.t)})
        runner.gh_vars[wr.HOST_VARS["gamebox"]] = json.dumps(
            {"week": next_week, "host": "gamebox", "status": "ok", "ts": int(clock.t), "last_ok_ts": int(clock.t)}
        )
        self.assertEqual(orch.cmd_run("devbox", em_hook_enabled=False), 0)
        self.assertEqual(len(http.requests), 1)

        # Verify cloudbox is NOT blocked by devbox's skipped_unwired
        allowed, reason, _, _ = orch._check_peer_gate("cloudbox", next_week)
        self.assertTrue(allowed, reason)

    def test_pre_nonzero_calls_post_immediately_and_writes_skipped_game_stack(self):
        cfg, runner, clock, http, orch = make_env("devbox")
        runner.executables.add(cfg.em_host_reboot_bin)
        calls: list[str] = []

        def h(argv, env, inp):
            if argv[0] == "runuser" and cfg.em_host_reboot_bin in argv:
                action = argv[-1]
                calls.append(action)
                if action == "pre":
                    return wr.RunResult(1, "", "live window active")
                return wr.RunResult(0, "", "")
            return None

        runner.handler = h
        self.assertEqual(orch.cmd_run("devbox", em_hook_enabled=True), 0)
        self.assertEqual(calls, ["pre", "post"])
        st = host_state(runner, "devbox")
        self.assertEqual(st["status"], "skipped_game_stack")
        self.assertIn("live window active", st["reason"])
        self.assertEqual(len(http.requests), 1)
        # Does NOT block cloudbox
        allowed, _, _, _ = orch._check_peer_gate("cloudbox", wr.iso_week(clock.t))
        self.assertTrue(allowed)

    def test_pre_timeout_calls_post_immediately_and_writes_failed(self):
        cfg, runner, clock, http, orch = make_env("devbox")
        runner.executables.add(cfg.em_host_reboot_bin)
        calls: list[str] = []

        def h(argv, env, inp):
            if argv[0] == "runuser" and cfg.em_host_reboot_bin in argv:
                action = argv[-1]
                calls.append(action)
                if action == "pre":
                    return wr.RunResult(124, "", "timed out")
                return wr.RunResult(0, "", "")
            return None

        runner.handler = h
        self.assertEqual(orch.cmd_run("devbox", em_hook_enabled=True), 1)
        self.assertEqual(calls, ["pre", "post"])
        self.assertEqual(host_state(runner, "devbox")["status"], "failed")
        self.assertEqual(len(http.requests), 1)

    def test_pre_ok_switch_fails_rolls_back_and_calls_post(self):
        cfg, runner, clock, http, orch = make_env("devbox")
        runner.executables.add(cfg.em_host_reboot_bin)
        calls: list[str] = []

        def h(argv, env, inp):
            if argv[0] == "runuser" and cfg.em_host_reboot_bin in argv:
                calls.append(argv[-1])
                return wr.RunResult(0, "", "")
            if argv[0].startswith(NEW_GEN) and argv[0].endswith("/bin/switch-to-configuration"):
                return wr.RunResult(1, "", "boom")
            return None

        runner.handler = h
        self.assertEqual(orch.cmd_run("devbox", em_hook_enabled=True), 1)
        self.assertEqual(calls, ["pre", "post"])
        self.assertEqual(runner.links["/nix/var/nix/profiles/system"], OLD_GEN)

    def test_pre_ok_switch_ok_defers_post_to_verify(self):
        cfg, runner, clock, http, orch = make_env("devbox")
        runner.executables.add(cfg.em_host_reboot_bin)
        calls: list[str] = []

        def h(argv, env, inp):
            if argv[0] == "runuser" and cfg.em_host_reboot_bin in argv:
                calls.append(argv[-1])
                return wr.RunResult(0, "", "")
            return None

        runner.handler = h
        self.assertEqual(orch.cmd_run("devbox", em_hook_enabled=True), 0)
        self.assertEqual(calls, ["pre"])
        # Simulate reboot
        runner.set_text(cfg.boot_id_path, "boot-2")
        runner.links[cfg.booted_system_path] = NEW_GEN
        self.assertEqual(orch.cmd_verify("devbox"), 0)
        self.assertEqual(calls, ["pre", "post"])
        self.assertEqual(host_state(runner, "devbox")["status"], "ok")
        self.assertEqual(len(http.requests), 0)


class TestVerifyAndRollback(unittest.TestCase):
    def test_verify_stale_boot_id_alerts(self):
        cfg, runner, clock, http, orch = make_env("cloudbox")
        pending = {
            "week": "2026-W53",
            "host": "cloudbox",
            "rev": TEST_SHA,
            "target_gen": NEW_GEN,
            "prev_gen": OLD_GEN,
            "reboot_ts": int(clock.t - 120),
            "boot_id": "boot-1",  # unchanged!
            "baseline_failed": [],
            "pre_hook_ran": False,
        }
        runner.set_text(cfg.pending_file, json.dumps(pending))
        self.assertEqual(orch.cmd_verify("cloudbox"), 1)
        self.assertFalse(runner.exists(cfg.pending_file))
        self.assertEqual(len(http.requests), 1)
        self.assertEqual(host_state(runner, "cloudbox")["reason"], "stale_pending")

    def test_verify_stale_age_over_24h_alerts(self):
        cfg, runner, clock, http, orch = make_env("cloudbox")
        runner.set_text(cfg.boot_id_path, "boot-2")
        pending = {
            "week": "2026-W53",
            "host": "cloudbox",
            "rev": TEST_SHA,
            "target_gen": NEW_GEN,
            "prev_gen": OLD_GEN,
            "reboot_ts": int(clock.t - 90000),  # > 24h
            "boot_id": "boot-1",
            "baseline_failed": [],
            "pre_hook_ran": False,
        }
        runner.set_text(cfg.pending_file, json.dumps(pending))
        self.assertEqual(orch.cmd_verify("cloudbox"), 1)
        self.assertFalse(runner.exists(cfg.pending_file))
        self.assertEqual(host_state(runner, "cloudbox")["reason"], "stale_pending")
        self.assertEqual(len(alert_posts(http)), 1)

    def test_verify_boot_fallback_resets_profile_records_bad_gen_and_calls_post(self):
        cfg, runner, clock, http, orch = make_env("devbox")
        runner.executables.add(cfg.em_host_reboot_bin)
        post_called = []

        def h(argv, env, inp):
            if argv[0] == "runuser" and cfg.em_host_reboot_bin in argv and argv[-1] == "post":
                post_called.append(True)
                return wr.RunResult(0, "", "")
            return None

        runner.handler = h
        pending = {
            "week": "2026-W53",
            "host": "devbox",
            "rev": TEST_SHA,
            "target_gen": NEW_GEN,
            "prev_gen": OLD_GEN,
            "reboot_ts": int(clock.t - 120),
            "boot_id": "boot-0",
            "baseline_failed": [],
            "pre_hook_ran": True,
        }
        runner.set_text(cfg.pending_file, json.dumps(pending))
        runner.set_text(cfg.boot_id_path, "boot-new")
        runner.links[cfg.booted_system_path] = OLD_GEN  # fell back!

        self.assertEqual(orch.cmd_verify("devbox"), 1)
        self.assertEqual(runner.links["/nix/var/nix/profiles/system"], OLD_GEN)
        self.assertIn(NEW_GEN, wr.load_bad_generations(runner, cfg.bad_gens_file))
        self.assertTrue(post_called)
        self.assertEqual(host_state(runner, "devbox")["reason"], "boot_fallback")
        self.assertEqual(len(http.requests), 1)

    def test_verify_happy_path_reconciles_persistent_docker_ci_and_goose_quietly(self):
        cfg, runner, clock, http, orch = make_env("cloudbox")
        inv_path = os.path.join(cfg.state_dir, "inventory-2026-W53.json")
        snap_path = os.path.join(cfg.state_dir, "snapshots", "goose-snap-2026-W53.json")
        runner.set_text(
            inv_path,
            json.dumps(
                {
                    "persistent_docker_running": ["dev-gateway-1", "dev-redis-1", "lgtm-bench-test-999"],
                    "in_progress_ci_runs": [
                        {"repo": "johnnymo87/eternal-machinery", "run_id": 101},
                        {"repo": "johnnymo87/eternal-machinery", "run_id": 102},
                        {"repo": "johnnymo87/eternal-machinery", "run_id": 103},
                        {"repo": "johnnymo87/eternal-machinery", "run_id": 104},
                    ],
                }
            ),
        )
        runner.set_text(snap_path, json.dumps({"sessions": []}))
        runner.docker_running = ["dev-gateway-1"]  # dev-redis-1 stopped
        runner.gh_run_status = {
            ("johnnymo87/eternal-machinery", 101): {"status": "completed", "conclusion": "failure"},
            ("johnnymo87/eternal-machinery", 102): {"status": "completed", "conclusion": "cancelled"},
            ("johnnymo87/eternal-machinery", 103): {"status": "completed", "conclusion": "success"},
            ("johnnymo87/eternal-machinery", 104): {"status": "in_progress", "conclusion": None},
        }
        # Pre-existing baseline failed unit must NOT trigger failure
        runner.failed_units = "some-old-unit.service loaded failed failed Old"
        runner.set_text(cfg.boot_id_path, "boot-2")
        runner.links[cfg.booted_system_path] = NEW_GEN
        runner.set_text(
            cfg.pending_file,
            json.dumps(
                {
                    "week": "2026-W53",
                    "host": "cloudbox",
                    "rev": TEST_SHA,
                    "target_gen": NEW_GEN,
                    "prev_gen": OLD_GEN,
                    "reboot_ts": int(clock.t - 120),
                    "boot_id": "boot-1",
                    "inventory_path": inv_path,
                    "goose_snap_path": snap_path,
                    "baseline_failed": ["some-old-unit.service"],
                    "pre_hook_ran": False,
                }
            ),
        )
        self.assertEqual(orch.cmd_verify("cloudbox"), 0)
        # dev-redis-1 restarted, ephemeral container IGNORED!
        self.assertIn("dev-redis-1", runner.docker_running)
        self.assertNotIn("lgtm-bench-test-999", runner.docker_running)
        # Only failed (failed_only) and cancelled (full) rerun
        self.assertEqual(
            runner.gh_reruns,
            [
                ("johnnymo87/eternal-machinery", 101, "failed_only"),
                ("johnnymo87/eternal-machinery", 102, "full"),
            ],
        )
        # merge-snapshot invoked as dev
        merge_cmds = [c["argv"] for c in runner.commands if "merge-snapshot" in c["argv"]]
        self.assertEqual(len(merge_cmds), 1)
        self.assertEqual(merge_cmds[0][:4], ["runuser", "-u", "dev", "--"])
        # Quiet success: zero alerts!
        self.assertEqual(len(alert_posts(http)), 0)
        self.assertEqual(host_state(runner, "cloudbox")["status"], "ok")


class TestPeerGatesAndWatch(unittest.TestCase):
    def test_slow_but_healthy_devbox_allows_cloudbox(self):
        cfg, runner, clock, http, orch = make_env("cloudbox")
        week = wr.iso_week(clock.t)
        states = iter([
            {"week": week, "host": "devbox", "status": "preparing", "ts": int(clock.t)},
            {"week": week, "host": "devbox", "status": "switching", "ts": int(clock.t + 30)},
            {"week": week, "host": "devbox", "status": "ok", "ts": int(clock.t + 60)},
        ])
        orig_get = orch.store.get_json_var

        def fake_get(name):
            if name == wr.HOST_VARS["devbox"]:
                return next(states)
            return orig_get(name)

        orch.store.get_json_var = fake_get
        allowed, reason, _, should_alert = orch._check_peer_gate("cloudbox", week)
        self.assertTrue(allowed)
        self.assertFalse(should_alert)

    def test_devbox_stuck_rebooting_blocks_cloudbox_and_alerts_hcloud(self):
        cfg, runner, clock, http, orch = make_env("cloudbox")
        week = wr.iso_week(clock.t)
        runner.gh_vars[wr.HOST_VARS["devbox"]] = json.dumps(
            {"week": week, "host": "devbox", "status": "rebooting", "ts": int(clock.t - 1900)}
        )
        self.assertEqual(orch.cmd_run("cloudbox"), 0)
        self.assertEqual(host_state(runner, "cloudbox")["reason"], "devbox_did_not_return")
        self.assertEqual(len(http.requests), 1)
        self.assertIn("hcloud server reset devbox", http.requests[0]["json_body"]["text"])

    def test_missing_devbox_blocks_cloudbox_and_alerts(self):
        cfg, runner, clock, http, orch = make_env("cloudbox")
        del runner.gh_vars[wr.HOST_VARS["devbox"]]
        self.assertEqual(orch.cmd_run("cloudbox"), 0)
        self.assertEqual(host_state(runner, "cloudbox")["reason"], "devbox_missing")
        self.assertEqual(len(http.requests), 1)

    def test_watch_peer_cloudbox_stuck_rebooting_alerts_gcloud(self):
        cfg, runner, clock, http, orch = make_env("devbox")
        week = wr.iso_week(clock.t)
        runner.gh_vars[wr.HOST_VARS["devbox"]] = json.dumps(
            {"week": week, "host": "devbox", "status": "ok", "ts": int(clock.t), "last_ok_ts": int(clock.t)}
        )
        runner.gh_vars[wr.HOST_VARS["cloudbox"]] = json.dumps(
            {"week": week, "host": "cloudbox", "status": "rebooting", "ts": int(clock.t - 2000), "last_ok_ts": int(clock.t)}
        )
        self.assertEqual(orch.cmd_watch_peer("cloudbox"), 1)
        self.assertEqual(len(http.requests), 1)
        self.assertIn("gcloud compute instances reset cloudbox", http.requests[0]["json_body"]["text"])

    def test_watch_peer_missing_cloudbox_when_upstream_green_alerts(self):
        cfg, runner, clock, http, orch = make_env("devbox")
        week = wr.iso_week(clock.t)
        runner.gh_vars[wr.HOST_VARS["devbox"]] = json.dumps(
            {"week": week, "host": "devbox", "status": "ok", "ts": int(clock.t), "last_ok_ts": int(clock.t)}
        )
        # cloudbox has no entry for current week
        self.assertEqual(orch.cmd_watch_peer("cloudbox"), 1)
        self.assertEqual(len(alert_posts(http)), 1)
        self.assertIn("gcloud compute instances reset cloudbox", alert_posts(http)[0]["json_body"]["text"])

    def test_staleness_guard_alerts_on_stale_host_exempts_skipped_unwired(self):
        cfg, runner, clock, http, orch = make_env("devbox")
        week = wr.iso_week(clock.t)
        stale_ts = int(clock.t - 20 * 86400)
        runner.gh_vars[wr.HOST_VARS["gamebox"]] = json.dumps(
            {"week": week, "host": "gamebox", "status": "ok", "ts": int(clock.t), "last_ok_ts": stale_ts}
        )
        runner.gh_vars[wr.HOST_VARS["devbox"]] = json.dumps(
            {"week": week, "host": "devbox", "status": "skipped_unwired", "ts": int(clock.t), "last_ok_ts": stale_ts}
        )
        runner.gh_vars[wr.HOST_VARS["cloudbox"]] = json.dumps(
            {"week": week, "host": "cloudbox", "status": "ok", "ts": int(clock.t), "last_ok_ts": int(clock.t)}
        )
        self.assertEqual(orch.cmd_watch_peer("cloudbox"), 0)
        self.assertEqual(len(http.requests), 1)
        self.assertIn("gamebox", http.requests[0]["json_body"]["text"])


class TestNoopSkipDryRunCtlAndGamebox(unittest.TestCase):
    def test_noop_removes_gc_root_and_is_silent(self):
        cfg, runner, clock, http, orch = make_env("cloudbox")
        runner.links[cfg.booted_system_path] = NEW_GEN
        runner.links[cfg.current_system_path] = NEW_GEN
        runner.links[cfg.target_link] = NEW_GEN
        self.assertEqual(orch.cmd_run("cloudbox"), 0)
        self.assertEqual(host_state(runner, "cloudbox")["status"], "noop")
        self.assertFalse(runner.exists(cfg.target_link))
        self.assertEqual(len(http.requests), 0)

    def test_pause_and_skip_write_skipped_manual_silently(self):
        cfg, runner, clock, http, orch = make_env("cloudbox")
        runner.gh_vars[wr.VAR_PAUSE] = "1"
        self.assertEqual(orch.cmd_run("cloudbox"), 0)
        self.assertEqual(host_state(runner, "cloudbox")["status"], "skipped_manual")
        self.assertEqual(len(http.requests), 0)

        # Per-host skip
        runner.gh_vars[wr.VAR_PAUSE] = "0"
        runner.gh_vars[wr.VAR_SKIP] = "2026-W53:cloudbox"
        self.assertEqual(orch.cmd_run("cloudbox"), 0)
        self.assertEqual(host_state(runner, "cloudbox")["status"], "skipped_manual")
        self.assertEqual(len(http.requests), 0)

    def test_dry_run_performs_no_disruptive_actions(self):
        cfg, runner, clock, http, orch = make_env("cloudbox")
        buf = io.StringIO()
        with redirect_stdout(buf):
            self.assertEqual(orch.cmd_run("cloudbox", dry_run=True), 0)
        out = json.loads(buf.getvalue())
        self.assertEqual(out["action"], "switch_and_reboot")
        self.assertEqual(runner.locks_held, [])
        self.assertEqual(runner.dev_locks_held, [])
        self.assertFalse(any("switch-to-configuration" in c["argv"][0] for c in runner.commands))
        self.assertFalse(any(c["argv"][0] == "systemd-run" for c in runner.commands))

    def test_ctl_skip_pause_resume_status(self):
        cfg, runner, clock, http, orch = make_env("devbox", now=TUE_0959_UTC)
        self.assertEqual(orch.ctl_skip("devbox"), 0)
        self.assertEqual(runner.gh_vars[wr.VAR_SKIP], "2026-W53:devbox")
        # After Tue 10:00Z -> next week!
        clock.t = TUE_1000_UTC
        self.assertEqual(orch.ctl_skip("cloudbox"), 0)
        self.assertEqual(runner.gh_vars[wr.VAR_SKIP], "2026-W53:devbox,2027-W01:cloudbox")
        self.assertEqual(orch.ctl_pause(), 0)
        self.assertEqual(runner.gh_vars[wr.VAR_PAUSE], "1")
        self.assertEqual(orch.ctl_resume(), 0)
        self.assertEqual(runner.gh_vars[wr.VAR_PAUSE], "0")
        buf = io.StringIO()
        with redirect_stdout(buf):
            self.assertEqual(orch.ctl_status(), 0)
        self.assertIn("WEEKLY_REBOOT_PAUSE", buf.getvalue())

    def test_gamebox_ssh_driver_records_moonlight_and_verifies_boot(self):
        cfg, runner, clock, http, orch = make_env("devbox")
        boot_calls = {"n": 0}

        def h(argv, env, inp):
            if argv[:5] != ["runuser", "-u", "dev", "--", "ssh"]:
                return None
            cmd = argv[-1]
            if f"readlink -f {cfg.target_link}" in cmd:
                return wr.RunResult(0, NEW_GEN + "\n", "")
            if f"readlink -f {cfg.booted_system_path}" in cmd:
                return wr.RunResult(0, (NEW_GEN if boot_calls["n"] >= 2 else OLD_GEN) + "\n", "")
            if f"readlink -f {cfg.current_system_path}" in cmd:
                return wr.RunResult(0, OLD_GEN + "\n", "")
            if "last-booted" in cmd and "readlink" in cmd:
                return wr.RunResult(0, NEW_GEN + "\n", "")
            if "df -PB1" in cmd:
                return wr.RunResult(0, "FS Size Used Avail Use% Mnt\n/dev/nvme 100 10 53687091200 10% /\n", "")
            if "loader.conf" in cmd:
                return wr.RunResult(0, "preferred nixos-1\ndefault nixos-*\n", "")
            if "ls -1 /boot/loader/entries" in cmd:
                return wr.RunResult(0, "nixos-1+3.conf\nnixos-last-booted.conf\n", "")
            if "/proc/net/udp6" in cmd:
                return wr.RunResult(0, "   1: 00000000000000000000000000000000:BB7E 00000000000000000000000000000000:0000 07\n", "")
            if "/proc/net/udp" in cmd:
                return wr.RunResult(0, "", "")
            if "pgrep -u gamer" in cmd:
                return wr.RunResult(0, "999\n", "")
            if "cat /proc/sys/kernel/random/boot_id" in cmd:
                boot_calls["n"] += 1
                return wr.RunResult(0, ("gb-boot-1" if boot_calls["n"] == 1 else "gb-boot-2") + "\n", "")
            if "RuntimeWatchdogUSec" in cmd:
                return wr.RunResult(0, "5min\n", "")
            if "systemctl --failed" in cmd:
                return wr.RunResult(0, "", "")
            return wr.RunResult(0, "", "")

        runner.handler = h
        self.assertEqual(orch.cmd_run("gamebox"), 0)
        self.assertEqual(host_state(runner, "gamebox")["status"], "ok")
        self.assertEqual(len(http.requests), 0)
        inv = json.loads(runner.read_file(os.path.join(cfg.state_dir, "inventory-2026-W53.json")))
        self.assertTrue(inv["moonlight_streaming"])
        self.assertTrue(inv["game_running"])


if __name__ == "__main__":
    unittest.main()
