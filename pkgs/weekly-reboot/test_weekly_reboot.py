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
        self.unit_states: dict[str, str] = {}
        self.dev_user_unit_results: dict[str, str] = {}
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
            if argv[1:5] == ["show", "-p", "ActiveState", "--value"]:
                unit = argv[5]
                if unit in self.unit_states:
                    return wr.RunResult(0, self.unit_states[unit] + "\n", "")
                return wr.RunResult(0, ("active" if unit in self.active_units else "inactive") + "\n", "")
            if argv[1:3] == ["stop", "--no-block"]:
                self.active_units.discard(argv[3])
                self.unit_states.pop(argv[3], None)
                return wr.RunResult(0, "", "")
            if argv[1:3] == ["start", "--no-block"]:
                self.active_units.add(argv[3])
                self.unit_states[argv[3]] = "active"
                return wr.RunResult(0, "", "")
            if argv[1] == "start":
                self.active_units.add(argv[2])
                self.unit_states[argv[2]] = "active"
                return wr.RunResult(0, "", "")
            if argv[1] == "--failed":
                return wr.RunResult(0, self.failed_units, "")
            if argv[1] == "list-timers":
                return wr.RunResult(0, "NEXT LEFT UNIT\nTue 2027-01-05 weekly-reboot-run.timer", "")

        # dev user systemctl
        if argv[:4] == ["runuser", "-u", "dev", "--"] and "systemctl" in argv:
            if "--failed" in argv:
                return wr.RunResult(0, self.dev_failed_user_units, "")
            if "show" in argv and "Result" in argv:
                unit = argv[-1]
                return wr.RunResult(0, self.dev_user_unit_results.get(unit, "success") + "\n", "")
            if "stop" in argv or "reset-failed" in argv:
                return wr.RunResult(0, "", "")

        # runuser -u dev -- git mock
        if argv[:5] == ["runuser", "-u", "dev", "--", "git"]:
            if "log" in argv:
                return wr.RunResult(0, "", "")
            if "merge-base" in argv:
                return wr.RunResult(0, "", "")
            return wr.RunResult(0, "", "")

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

    def which(self, cmd: str) -> Optional[str]:
        return f"/run/current-system/sw/bin/{cmd}"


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
    week = wr.iso_week(now)
    runner.links[cfg.target_link_for(host)] = NEW_GEN
    runner.set_text(
        cfg.target_meta_for(host),
        json.dumps({"week": week, "rev": TEST_SHA, "path": NEW_GEN}),
    )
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
        self.assertEqual(runner.links[cfg.target_link_for("cloudbox")], NEW_GEN)
        meta = json.loads(runner.read_file(cfg.target_meta_for("cloudbox")))
        self.assertEqual(meta, {"week": "2026-W53", "rev": TEST_SHA, "path": NEW_GEN})

        # Mark NEW_GEN bad -> refuses
        runner.set_text(cfg.bad_gens_file, json.dumps([NEW_GEN]))
        self.assertEqual(orch.cmd_pre_build("cloudbox"), 1)
        self.assertEqual(host_state(runner, "cloudbox")["reason"], "known_bad_generation")
        self.assertEqual(len(http.requests), 1)

    def test_pre_build_clears_stale_target_before_failing(self):
        cfg, runner, clock, http, orch = make_env("cloudbox")
        runner.links[cfg.target_link_for("cloudbox")] = OLD_GEN
        runner.set_text(
            cfg.target_meta_for("cloudbox"),
            json.dumps({"week": "2026-W52", "rev": "b" * 40, "path": OLD_GEN}),
        )

        def h(argv, env, inp):
            if argv[:2] == ["nix", "build"]:
                return wr.RunResult(1, "", "build boom")
            return None

        runner.handler = h
        self.assertEqual(orch.cmd_pre_build("cloudbox"), 1)
        self.assertFalse(runner.exists(cfg.target_link_for("cloudbox")))
        self.assertFalse(runner.exists(cfg.target_meta_for("cloudbox")))
        self.assertEqual(host_state(runner, "cloudbox")["reason"], "pre_build_failed")

    def test_pre_build_seeds_with_the_seeder_from_the_flake_being_built(self):
        # The installed cfp-prefetch may predate the flake being built (it would
        # not know the source trees), so the seeder must come from that flake.
        cfg, runner, clock, http, orch = make_env("cloudbox")
        seen: list[list[str]] = []

        def h(argv, env, inp):
            if argv[:4] == ["runuser", "-u", "dev", "--"] and ("cfp-prefetch" in " ".join(argv)):
                seen.append(argv)
            return None

        runner.handler = h
        self.assertEqual(orch.cmd_pre_build("cloudbox"), 0)
        self.assertEqual(len(seen), 1)
        flake = f"github:{cfg.repo}/{'a' * 40}"
        argv = seen[0]
        self.assertNotEqual(argv[4], "cfp-prefetch")  # not the installed copy
        self.assertEqual(argv[4:7], ["nix", "run", f"{flake}#cfp-prefetch"])
        self.assertEqual(argv[7:], ["--", "--flake", flake])

    def test_pre_build_seeder_failure_still_fails_the_build(self):
        cfg, runner, clock, http, orch = make_env("cloudbox")

        def h(argv, env, inp):
            if argv[:4] == ["runuser", "-u", "dev", "--"] and "cfp-prefetch" in " ".join(argv):
                return wr.RunResult(1, "", "no token")
            return None

        runner.handler = h
        self.assertEqual(orch.cmd_pre_build("cloudbox"), 1)
        self.assertEqual(host_state(runner, "cloudbox")["reason"], "pre_build_failed")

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
                if "--apply" in argv:
                    return wr.RunResult(0, "null", "")  # flake without privateTrees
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
                if "sudo rm -f " in argv[-1]:
                    return wr.RunResult(0, "", "")
                if "nix path-info" in argv[-1]:
                    return wr.RunResult(1, "", "not found")
                copied.append(argv)
                return wr.RunResult(0, "", "")
            if argv[:3] == ["nix", "eval", "--json"]:
                if "--apply" in argv:
                    return wr.RunResult(0, "null", "")  # flake without privateTrees
                return wr.RunResult(0, json.dumps(src_list), "")
            if argv[:2] == ["gh", "api"] and "releases/assets/1" in argv[2]:
                return wr.RunResult(0, "", "", stdout_bytes=b"tampered")
            return None

        runner.handler = h
        self.assertEqual(orch.cmd_pre_build("gamebox"), 1)
        self.assertFalse(copied)
        self.assertEqual(len(alert_posts(http)), 1)


TREE_PATH = "/nix/store/44444444444444444444444444444444-source"
TREE = {
    "name": "teamclaude-src-" + "b" * 40,
    "owner": "johnnymo87",
    "repo": "teamclaude-private",
    "rev": "b" * 40,
    "outputHash": "sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
    "storePath": TREE_PATH,
}


class TestGameboxPrivateTrees(unittest.TestCase):
    """`_seed_gamebox_cfp_assets` also seeds passthru.privateTrees on gamebox."""

    TARBALL = b"\x1f\x8bfake-tarball-bytes"

    def _run(
        self,
        trees_json: str,
        valid_on_gamebox: bool = False,
        add_path: str = TREE_PATH,
        download_rc: int = 0,
        download_rc_by_repo: Optional[dict[str, int]] = None,
        pin_rc: int = 0,
    ):
        cfg, runner, clock, http, orch = make_env("devbox")
        ssh: list[dict[str, Any]] = []
        downloads: list[list[str]] = []
        evals: list[list[str]] = []

        def h(argv, env, inp):
            if argv[:5] == ["runuser", "-u", "dev", "--", "ssh"]:
                ssh.append({"argv": argv, "env": env, "input": inp})
                last = argv[-1]
                if "nix path-info" in last:
                    return wr.RunResult(0 if valid_on_gamebox else 1, "", "")
                if "nix store add --mode nar" in last:
                    return wr.RunResult(0, add_path + "\n", "")
                if "readlink -f" in last:
                    return wr.RunResult(0, NEW_GEN + "\n", "")
                if "nix-store --add-root" in last and "/cfp-prefetch/" in last:
                    return wr.RunResult(pin_rc, "", "pin boom" if pin_rc else "")
                return wr.RunResult(0, "", "")
            if argv[:3] == ["nix", "eval", "--json"]:
                evals.append(argv)
                if "--apply" in argv:
                    return wr.RunResult(0, trees_json, "")
                return wr.RunResult(0, "[]", "")  # no flat assets
            if argv[:3] == ["nix", "eval", "--raw"]:
                return wr.RunResult(0, "/nix/store/aaa.drv\n", "")
            if argv[:6] == ["runuser", "-u", "dev", "--", "nix", "copy"]:
                return wr.RunResult(0, "", "")
            if argv[:2] == ["gh", "api"] and "tarball" in argv[2]:
                downloads.append(argv)
                rc_dl = download_rc
                for repo, code in (download_rc_by_repo or {}).items():
                    if f"/{repo}/" in argv[2]:
                        rc_dl = code
                if rc_dl:
                    return wr.RunResult(rc_dl, "", "HTTP 404")
                return wr.RunResult(0, "", "", stdout_bytes=self.TARBALL)
            return None

        runner.handler = h
        rc = orch.cmd_pre_build("gamebox")
        return rc, ssh, downloads, evals, http

    def _no_token_over_ssh(self, ssh):
        self.assertTrue(ssh)
        for cmd in ssh:
            self.assertNotIn("GH_TOKEN", cmd["env"] or {})
            self.assertNotIn("ghp_testtoken", " ".join(cmd["argv"]))

    def test_already_seeded_is_pinned_and_not_downloaded(self):
        rc, ssh, downloads, _, _ = self._run(json.dumps([TREE]), valid_on_gamebox=True)
        self.assertEqual(rc, 0)
        self.assertEqual(downloads, [])
        joined = [c["argv"][-1] for c in ssh]
        self.assertFalse(any("nix store add" in j for j in joined))
        self.assertTrue(any("nix-store --add-root" in j and TREE["name"] in j for j in joined))
        self._no_token_over_ssh(ssh)

    def test_fresh_tree_downloaded_on_devbox_and_unpacked_on_gamebox(self):
        rc, ssh, downloads, _, _ = self._run(json.dumps([TREE]))
        self.assertEqual(rc, 0)
        self.assertEqual(len(downloads), 1)
        self.assertEqual(downloads[0][2], f"repos/johnnymo87/teamclaude-private/tarball/{'b' * 40}")
        # the bytes (not a token) cross ssh
        self.assertTrue(any(c["input"] == self.TARBALL for c in ssh))
        add = [c["argv"][-1] for c in ssh if "nix store add --mode nar --name source" in c["argv"][-1]]
        self.assertEqual(len(add), 1)
        self.assertIn("tar xzf", add[0])
        self.assertIn("--strip-components=1", add[0])
        # pinned after the verified add
        self.assertTrue(any("nix-store --add-root" in c["argv"][-1] and TREE["name"] in c["argv"][-1] for c in ssh))
        self._no_token_over_ssh(ssh)

    def test_store_path_mismatch_warns_continues_and_does_not_pin(self):
        # A tree is used only by gamebox's home-manager closure, so a failure
        # seeding it must not stop the fleet reboot: warn and carry on.
        wrong = "/nix/store/55555555555555555555555555555555-source"
        rc, ssh, downloads, _, http = self._run(json.dumps([TREE]), add_path=wrong)
        self.assertEqual(rc, 0)
        self.assertEqual(len(downloads), 1)
        self.assertFalse(any("nix-store --add-root" in c["argv"][-1] and TREE["name"] in c["argv"][-1] for c in ssh))
        self.assertEqual(len(alert_posts(http)), 1)
        body = json.dumps(alert_posts(http)[0])
        self.assertIn("warning", body)
        self.assertIn(TREE["name"], body)

    def test_tree_download_failure_warns_and_continues(self):
        rc, ssh, downloads, _, http = self._run(json.dumps([TREE]), download_rc=1)
        self.assertEqual(rc, 0)
        self.assertEqual(len(downloads), 1)
        self.assertFalse(any("nix store add" in c["argv"][-1] for c in ssh))
        self.assertEqual(len(alert_posts(http)), 1)
        self.assertIn(TREE["name"], json.dumps(alert_posts(http)[0]))

    def test_failed_pin_of_a_seeded_tree_is_alerted_not_ignored(self):
        rc, ssh, downloads, _, http = self._run(json.dumps([TREE]), valid_on_gamebox=True, pin_rc=1)
        self.assertEqual(rc, 0)
        self.assertEqual(downloads, [])
        self.assertEqual(len(alert_posts(http)), 1)
        body = json.dumps(alert_posts(http)[0])
        self.assertIn("warning", body)
        self.assertIn(TREE["name"], body)

    def test_one_failing_tree_does_not_stop_the_next(self):
        other = dict(TREE, name="ask-question-src-" + "c" * 40, repo="chatgpt-relay", rev="c" * 40)
        rc, ssh, downloads, _, http = self._run(
            json.dumps([TREE, other]), download_rc_by_repo={"teamclaude-private": 1}
        )
        self.assertEqual(rc, 0)
        self.assertEqual(len(downloads), 2)
        self.assertTrue(any("nix store add --mode nar" in c["argv"][-1] for c in ssh))
        self.assertEqual(len(alert_posts(http)), 1)

    def test_rev_without_privatetrees_attribute_is_tolerated(self):
        rc, ssh, downloads, evals, _ = self._run("null")
        self.assertEqual(rc, 0)
        self.assertEqual(downloads, [])
        self.assertTrue(any("p ? privateTrees" in " ".join(e) for e in evals))
        self.assertFalse(any("nix store add" in c["argv"][-1] for c in ssh))


class TestCloudboxLgtmMono(unittest.TestCase):
    def test_lgtm_mono_held_and_drained_through_switch_and_reboot_command(self):
        cfg, runner, clock, http, orch = make_env("cloudbox")
        events: list[str] = []
        reboot_argv: list[str] = []

        def h(argv, env, inp):
            if argv[:3] == ["systemctl", "stop", "--no-block"] and argv[3] == "lgtm-mono.service":
                # Hold flag MUST already exist before stop!
                self.assertTrue(runner.exists(cfg.lgtm_hold_file))
                events.append("stop")
                runner.unit_states["lgtm-mono.service"] = "deactivating"
                return wr.RunResult(0, "", "")
            if argv[:5] == ["systemctl", "show", "-p", "ActiveState", "--value"] and argv[5] == "lgtm-mono.service":
                # First poll sees deactivating, then inactive
                st = runner.unit_states.get("lgtm-mono.service", "inactive")
                if st == "deactivating":
                    events.append("poll_deactivating")
                    runner.unit_states["lgtm-mono.service"] = "inactive"
                    return wr.RunResult(0, "deactivating\n", "")
                return wr.RunResult(0, st + "\n", "")
            if argv[0].endswith("/bin/switch-to-configuration"):
                self.assertTrue(runner.exists(cfg.lgtm_hold_file))
                events.append("switch")
                runner.links[cfg.current_system_path] = NEW_GEN
                return wr.RunResult(0, "", "")
            if argv[0] == "systemd-run" and "--no-block" in argv:
                reboot_argv.extend(argv)
                events.append("reboot")
                return wr.RunResult(0, "", "")
            return None

        runner.handler = h
        self.assertEqual(orch.cmd_run("cloudbox"), 0)
        self.assertEqual(events, ["stop", "poll_deactivating", "switch", "reboot"])
        # Blocker 1: systemd-run --no-block --on-active=3 --timer-property=AccuracySec=100ms <abs_systemctl> reboot
        self.assertEqual(
            reboot_argv,
            [
                "systemd-run",
                "--no-block",
                "--on-active=3",
                "--timer-property=AccuracySec=100ms",
                "/run/current-system/sw/bin/systemctl",
                "reboot",
            ],
        )
        # Hold file stays on disk for reboot (clears automatically on /run tmpfs reboot)
        self.assertTrue(runner.exists(cfg.lgtm_hold_file))
        self.assertEqual(host_state(runner, "cloudbox")["status"], "rebooting")
        self.assertFalse(runner.exists(cfg.target_link_for("cloudbox")))
        self.assertFalse(runner.exists(cfg.target_meta_for("cloudbox")))
        pending_file = cfg.pending_file_for("cloudbox")
        self.assertTrue(runner.exists(pending_file))
        pending = json.loads(runner.read_file(pending_file))
        self.assertEqual(
            pending["goose_snap_path"],
            os.path.join(cfg.state_dir, "snapshots", "goose-snap-2026-W53.json"),
        )

    def test_reboot_launch_failure_unwinds_and_clears_pending(self):
        cfg, runner, clock, http, orch = make_env("cloudbox")
        started = []

        def h(argv, env, inp):
            if argv[:3] == ["systemctl", "stop", "--no-block"] and argv[3] == "lgtm-mono.service":
                runner.active_units.discard("lgtm-mono.service")
                runner.unit_states["lgtm-mono.service"] = "inactive"
                return wr.RunResult(0, "", "")
            if argv[:3] == ["systemctl", "start", "--no-block"] and argv[3] == "lgtm-mono.service":
                started.append(True)
                return wr.RunResult(0, "", "")
            if argv[0] == "systemd-run" and "--no-block" in argv:
                return wr.RunResult(1, "", "Failed to start transient timer")
            return None

        runner.handler = h
        self.assertEqual(orch.cmd_run("cloudbox"), 1)
        self.assertFalse(runner.exists(cfg.pending_file_for("cloudbox")))
        self.assertFalse(runner.exists(cfg.lgtm_hold_file))
        self.assertTrue(started)
        st = host_state(runner, "cloudbox")
        self.assertEqual(st["status"], "failed")
        self.assertIn("reboot_launch_failed", st["reason"])
        self.assertEqual(len(alert_posts(http)), 1)

    def test_lgtm_drain_timeout_restarts_and_aborts(self):
        cfg, runner, clock, http, orch = make_env("cloudbox")
        restarted = []

        def h(argv, env, inp):
            if argv[:3] == ["systemctl", "stop", "--no-block"]:
                # Keep lgtm-mono deactivating to simulate drain hang
                runner.unit_states["lgtm-mono.service"] = "deactivating"
                return wr.RunResult(0, "", "")
            if argv[:3] == ["systemctl", "start", "--no-block"] and argv[3] == "lgtm-mono.service":
                restarted.append(True)
                return wr.RunResult(0, "", "")
            return None

        runner.handler = h
        self.assertEqual(orch.cmd_run("cloudbox"), 1)
        self.assertTrue(restarted)
        self.assertFalse(runner.exists(cfg.lgtm_hold_file))
        self.assertEqual(host_state(runner, "cloudbox")["reason"], "lgtm_drain_timeout")
        self.assertEqual(len(http.requests), 1)

    def test_switch_failure_rolls_back_and_releases_lgtm_hold(self):
        cfg, runner, clock, http, orch = make_env("cloudbox")
        started = []
        reboots = []

        def h(argv, env, inp):
            if argv[:3] == ["systemctl", "stop", "--no-block"] and argv[3] == "lgtm-mono.service":
                runner.active_units.discard("lgtm-mono.service")
                runner.unit_states["lgtm-mono.service"] = "inactive"
                return wr.RunResult(0, "", "")
            if argv[:3] == ["systemctl", "start", "--no-block"] and argv[3] == "lgtm-mono.service":
                started.append(True)
                return wr.RunResult(0, "", "")
            if argv[0].startswith(NEW_GEN) and argv[0].endswith("/bin/switch-to-configuration"):
                return wr.RunResult(4, "", "unit failed")
            if argv[0].startswith(OLD_GEN) and argv[0].endswith("/bin/switch-to-configuration"):
                return wr.RunResult(0, "", "")
            if argv[0] == "systemd-run" and "--no-block" in argv:
                reboots.append(True)
                return wr.RunResult(0, "", "")
            return None

        runner.handler = h
        self.assertEqual(orch.cmd_run("cloudbox"), 1)
        self.assertFalse(runner.exists(cfg.lgtm_hold_file))
        self.assertTrue(started)
        self.assertFalse(reboots)
        self.assertEqual(runner.links["/nix/var/nix/profiles/system"], OLD_GEN)
        self.assertIn("switch_rolled_back", host_state(runner, "cloudbox")["reason"])

    def test_lgtm_active_after_switch_triggers_rollback(self):
        cfg, runner, clock, http, orch = make_env("cloudbox")
        started = []
        reboots = []

        def h(argv, env, inp):
            if argv[:3] == ["systemctl", "stop", "--no-block"] and argv[3] == "lgtm-mono.service":
                runner.active_units.discard("lgtm-mono.service")
                runner.unit_states["lgtm-mono.service"] = "inactive"
                return wr.RunResult(0, "", "")
            if argv[:3] == ["systemctl", "start", "--no-block"] and argv[3] == "lgtm-mono.service":
                started.append(True)
                return wr.RunResult(0, "", "")
            if argv[0].startswith(NEW_GEN) and argv[0].endswith("/bin/switch-to-configuration"):
                # Simulate lgtm-mono somehow coming back activating during switch
                runner.links["/run/current-system"] = NEW_GEN
                runner.unit_states["lgtm-mono.service"] = "activating"
                return wr.RunResult(0, "", "")
            if argv[0] == "systemd-run" and "--no-block" in argv:
                reboots.append(True)
                return wr.RunResult(0, "", "")
            return None

        runner.handler = h
        self.assertEqual(orch.cmd_run("cloudbox"), 1)
        self.assertFalse(runner.exists(cfg.lgtm_hold_file))
        self.assertTrue(started)
        self.assertFalse(reboots)
        self.assertEqual(runner.links["/nix/var/nix/profiles/system"], OLD_GEN)
        self.assertIn("lgtm-mono", host_state(runner, "cloudbox")["reason"])

    def test_sigterm_mid_switch_unwinds_lgtm_and_releases_locks(self):
        cfg, runner, clock, http, orch = make_env("cloudbox")
        started = []

        def h(argv, env, inp):
            if argv[:3] == ["systemctl", "stop", "--no-block"] and argv[3] == "lgtm-mono.service":
                runner.active_units.discard("lgtm-mono.service")
                runner.unit_states["lgtm-mono.service"] = "inactive"
                return wr.RunResult(0, "", "")
            if argv[:3] == ["systemctl", "start", "--no-block"] and argv[3] == "lgtm-mono.service":
                started.append(True)
                return wr.RunResult(0, "", "")
            if argv[0].startswith(NEW_GEN) and argv[0].endswith("/bin/switch-to-configuration"):
                raise wr.TerminatedError("received signal 15")
            return None

        runner.handler = h
        self.assertEqual(orch.cmd_run("cloudbox"), 143)
        self.assertFalse(runner.exists(cfg.lgtm_hold_file))
        self.assertTrue(started)
        self.assertEqual(runner.locks_held, [])
        self.assertEqual(runner.dev_locks_held, [])
        # System profile is reset back to OLD_GEN on mid-switch SIGTERM
        profile_sets = [
            c["argv"] for c in runner.commands
            if c["argv"][:4] == ["nix-env", "-p", cfg.system_profile_path, "--set"]
        ]
        self.assertEqual(profile_sets[-1][-1], OLD_GEN)
        st = host_state(runner, "cloudbox")
        self.assertEqual(st["status"], "failed")
        self.assertIn("TerminatedError", st["reason"])
        self.assertEqual(len(alert_posts(http)), 1)

    def test_reset_workspace_lock_uses_hold_dev_lock(self):
        cfg, runner, clock, http, orch = make_env("cloudbox")
        dev_locked: list[str] = []
        root_locked: list[str] = []
        orig_hold_dev = runner.hold_dev_lock
        orig_flock = runner.flock_acquire

        def track_dev(path):
            dev_locked.append(path)
            return orig_hold_dev(path)

        def track_flock(path, exclusive=True, nonblocking=True):
            root_locked.append(path)
            return orig_flock(path, exclusive, nonblocking)

        runner.hold_dev_lock = track_dev
        runner.flock_acquire = track_flock
        self.assertEqual(orch.cmd_run("cloudbox"), 0)
        self.assertIn(cfg.reset_lock, dev_locked)
        self.assertIn(cfg.pull_lock, dev_locked)
        self.assertNotIn(cfg.reset_lock, root_locked)
        self.assertIn(cfg.cutover_lock, root_locked)

    def test_preflight_git_errors_as_dev_fail_explicitly(self):
        cfg, runner, clock, http, orch = make_env("cloudbox")
        runner.set_text(cfg.workstation_root, "")
        runner.set_text(cfg.hm_deploy_rev_file, "c" * 40 + "\n")

        def h_log_fail(argv, env, inp):
            if argv[:5] == ["runuser", "-u", "dev", "--", "git"] and "log" in argv:
                return wr.RunResult(128, "", "fatal: dubious ownership")
            return None

        runner.handler = h_log_fail
        issues = orch._preflight_issues("cloudbox", TEST_SHA)
        self.assertTrue(any("git log failed (rc=128)" in i and "dubious ownership" in i for i in issues))

        def h_mb_1(argv, env, inp):
            if argv[:5] == ["runuser", "-u", "dev", "--", "git"] and "merge-base" in argv:
                return wr.RunResult(1, "", "")
            return None

        runner.handler = h_mb_1
        issues = orch._preflight_issues("cloudbox", TEST_SHA)
        self.assertTrue(any("not an ancestor of origin/main" in i for i in issues))

        def h_mb_128(argv, env, inp):
            if argv[:5] == ["runuser", "-u", "dev", "--", "git"] and "merge-base" in argv:
                return wr.RunResult(128, "", "bad object")
            return None

        runner.handler = h_mb_128
        issues = orch._preflight_issues("cloudbox", TEST_SHA)
        self.assertTrue(any("git merge-base failed (rc=128)" in i and "bad object" in i for i in issues))

    def test_stale_target_without_matching_meta_rebuilds_and_missing_var_fails_closed(self):
        cfg, runner, clock, http, orch = make_env("cloudbox")
        # Stale meta from previous week -> run rebuilds
        runner.set_text(
            cfg.target_meta_for("cloudbox"),
            json.dumps({"week": "2026-W52", "rev": TEST_SHA, "path": NEW_GEN}),
        )
        rebuilt = []

        def h(argv, env, inp):
            if argv[:2] == ["nix", "build"]:
                rebuilt.append(argv)
                runner.links[cfg.target_link_for("cloudbox")] = NEW_GEN
                return wr.RunResult(0, "", "")
            return None

        runner.handler = h
        self.assertEqual(orch.cmd_run("cloudbox"), 0)
        self.assertEqual(len(rebuilt), 1)

        # Missing WEEKLY_REBOOT_TARGET fails closed even if target symlink exists
        cfg2, runner2, clock2, http2, orch2 = make_env("cloudbox")
        del runner2.gh_vars[wr.VAR_TARGET]
        self.assertEqual(orch2.cmd_run("cloudbox"), 1)
        self.assertEqual(host_state(runner2, "cloudbox")["reason"], "missing_target")
        self.assertEqual(len(alert_posts(http2)), 1)

    def test_soft_deadline_aborts_and_unwinds_lgtm(self):
        cfg, runner, clock, http, orch = make_env("cloudbox")
        cfg.soft_deadline_s = 30
        started = []

        def h(argv, env, inp):
            if argv[:3] == ["systemctl", "stop", "--no-block"] and argv[3] == "lgtm-mono.service":
                runner.unit_states["lgtm-mono.service"] = "deactivating"
                return wr.RunResult(0, "", "")
            if argv[:3] == ["systemctl", "start", "--no-block"] and argv[3] == "lgtm-mono.service":
                started.append(True)
                return wr.RunResult(0, "", "")
            return None

        runner.handler = h
        self.assertEqual(orch.cmd_run("cloudbox"), 1)
        self.assertTrue(started)
        self.assertFalse(runner.exists(cfg.lgtm_hold_file))
        self.assertEqual(host_state(runner, "cloudbox")["reason"], "lgtm_drain_timeout")
        # Stopped at soft deadline (30s), NOT full 15 min (900s)!
        self.assertLess(sum(clock.sleeps), 120)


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
        run_argvs: list[list[str]] = []
        runner.dev_user_unit_results["em-host-reboot-pre"] = "exit-code"

        def h(argv, env, inp):
            if argv[0] == "runuser" and cfg.em_host_reboot_bin in argv:
                run_argvs.append(list(argv))
                action = argv[-1]
                calls.append(action)
                if action == "pre":
                    return wr.RunResult(1, "", "live window active")
                return wr.RunResult(0, "", "")
            return None

        runner.handler = h
        self.assertEqual(orch.cmd_run("devbox", em_hook_enabled=True), 0)
        self.assertEqual(calls, ["pre", "post"])
        # Non-blocking 7: --pipe --quiet passed and --collect omitted so Result is readable
        self.assertIn("--pipe", run_argvs[0])
        self.assertIn("--quiet", run_argvs[0])
        self.assertNotIn("--collect", run_argvs[0])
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
        # Even if exit code is 1, Result=timeout classifies it as timeout/failed!
        runner.dev_user_unit_results["em-host-reboot-pre"] = "timeout"

        def h(argv, env, inp):
            if argv[0] == "runuser" and cfg.em_host_reboot_bin in argv:
                action = argv[-1]
                calls.append(action)
                if action == "pre":
                    return wr.RunResult(1, "", "timed out")
                return wr.RunResult(0, "", "")
            return None

        runner.handler = h
        self.assertEqual(orch.cmd_run("devbox", em_hook_enabled=True), 1)
        self.assertEqual(calls, ["pre", "post"])
        self.assertEqual(host_state(runner, "devbox")["status"], "failed")
        self.assertIn("host_reboot_pre_timeout", host_state(runner, "devbox")["reason"])
        self.assertEqual(len(http.requests), 1)

    def test_podcast_wait_blocks_while_activating(self):
        cfg, runner, clock, http, orch = make_env("devbox")
        polls = {"n": 0}

        def h(argv, env, inp):
            if argv[:5] == ["systemctl", "show", "-p", "ActiveState", "--value"] and argv[5] == "fp-digest.service":
                polls["n"] += 1
                if polls["n"] < 3:
                    return wr.RunResult(0, "activating\n", "")
                return wr.RunResult(0, "inactive\n", "")
            return None

        runner.handler = h
        self.assertTrue(orch._wait_for_devbox_podcasts())
        self.assertEqual(polls["n"], 3)
        self.assertEqual(len(clock.sleeps), 2)

    def test_devbox_sigterm_after_pre_calls_post(self):
        cfg, runner, clock, http, orch = make_env("devbox")
        runner.executables.add(cfg.em_host_reboot_bin)
        calls: list[str] = []

        def h(argv, env, inp):
            if argv[0] == "runuser" and cfg.em_host_reboot_bin in argv:
                calls.append(argv[-1])
                return wr.RunResult(0, "", "")
            if argv[0].startswith(NEW_GEN) and argv[0].endswith("/bin/switch-to-configuration"):
                raise wr.TerminatedError("received signal 15")
            return None

        runner.handler = h
        self.assertEqual(orch.cmd_run("devbox", em_hook_enabled=True), 143)
        self.assertEqual(calls, ["pre", "post"])
        self.assertEqual(runner.locks_held, [])
        self.assertEqual(runner.dev_locks_held, [])

    def test_devbox_sigterm_during_pre_stops_pre_and_calls_post(self):
        cfg, runner, clock, http, orch = make_env("devbox")
        runner.executables.add(cfg.em_host_reboot_bin)
        events: list[str] = []

        def h(argv, env, inp):
            if argv[0] == "runuser" and cfg.em_host_reboot_bin in argv:
                mode = argv[-1]
                events.append(mode)
                if mode == "pre":
                    raise wr.TerminatedError("received signal 15 during pre")
                return wr.RunResult(0, "", "")
            if argv[0] == "runuser" and "stop" in argv and "em-host-reboot-pre" in argv:
                events.append("stop_pre")
                return wr.RunResult(0, "", "")
            return None

        runner.handler = h
        self.assertEqual(orch.cmd_run("devbox", em_hook_enabled=True), 143)
        self.assertEqual(events, ["stop_pre", "pre", "stop_pre", "post"])
        self.assertEqual(runner.locks_held, [])
        self.assertEqual(runner.dev_locks_held, [])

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
        pending_file = cfg.pending_file_for("cloudbox")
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
        runner.set_text(pending_file, json.dumps(pending))
        self.assertEqual(orch.cmd_verify("cloudbox"), 1)
        self.assertFalse(runner.exists(pending_file))
        self.assertEqual(len(http.requests), 1)
        self.assertEqual(host_state(runner, "cloudbox")["reason"], "stale_pending")

    def test_verify_rejects_mismatched_pending_host(self):
        cfg, runner, clock, http, orch = make_env("cloudbox")
        pending_file = cfg.pending_file_for("cloudbox")
        pending = {
            "week": "2026-W53",
            "host": "devbox",  # wrong host!
            "rev": TEST_SHA,
            "target_gen": NEW_GEN,
            "prev_gen": OLD_GEN,
            "reboot_ts": int(clock.t - 120),
            "boot_id": "boot-0",
            "baseline_failed": [],
            "pre_hook_ran": False,
        }
        runner.set_text(pending_file, json.dumps(pending))
        self.assertEqual(orch.cmd_verify("cloudbox"), 1)
        self.assertEqual(len(alert_posts(http)), 1)

    def test_verify_stale_age_over_24h_alerts(self):
        cfg, runner, clock, http, orch = make_env("cloudbox")
        pending_file = cfg.pending_file_for("cloudbox")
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
        runner.set_text(pending_file, json.dumps(pending))
        self.assertEqual(orch.cmd_verify("cloudbox"), 1)
        self.assertFalse(runner.exists(pending_file))
        self.assertEqual(host_state(runner, "cloudbox")["reason"], "stale_pending")
        self.assertEqual(len(alert_posts(http)), 1)

    def test_verify_boot_fallback_resets_profile_records_bad_gen_and_runs_recovery(self):
        cfg, runner, clock, http, orch = make_env("devbox")
        pending_file = cfg.pending_file_for("devbox")
        inv_path = os.path.join(cfg.state_dir, "inventory-2026-W53.json")
        snap_path = os.path.join(cfg.state_dir, "snapshots", "goose-snap-2026-W53.json")
        runner.executables.add(cfg.em_host_reboot_bin)
        runner.set_text(
            inv_path,
            json.dumps(
                {
                    "persistent_docker_running": ["coffee-journal-selfhost-app-1"],
                    "in_progress_ci_runs": [{"repo": "johnnymo87/eternal-machinery", "run_id": 202}],
                }
            ),
        )
        runner.set_text(snap_path, json.dumps({"sessions": []}))
        runner.docker_running = []
        runner.gh_run_status = {
            ("johnnymo87/eternal-machinery", 202): {"status": "completed", "conclusion": "cancelled"},
        }
        post_called = []

        def h(argv, env, inp):
            if argv[0] == "runuser" and cfg.em_host_reboot_bin in argv and argv[-1] == "post":
                post_called.append(True)
                return wr.RunResult(0, "", "")
            if "merge-snapshot" in argv:
                return wr.RunResult(2, "", "merge oops")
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
            "inventory_path": inv_path,
            "goose_snap_path": snap_path,
            "baseline_failed": [],
            "pre_hook_ran": True,
        }
        runner.set_text(pending_file, json.dumps(pending))
        runner.set_text(cfg.boot_id_path, "boot-new")
        runner.links[cfg.booted_system_path] = OLD_GEN  # fell back!

        self.assertEqual(orch.cmd_verify("devbox"), 1)
        self.assertEqual(runner.links["/nix/var/nix/profiles/system"], OLD_GEN)
        self.assertIn(NEW_GEN, wr.load_bad_generations(runner, cfg.bad_gens_file))
        self.assertTrue(post_called)
        # Non-blocking 9: docker, CI, and merge-snapshot all ran even on boot_fallback!
        self.assertIn("coffee-journal-selfhost-app-1", runner.docker_running)
        self.assertEqual(runner.gh_reruns, [("johnnymo87/eternal-machinery", 202, "full")])
        self.assertEqual(host_state(runner, "devbox")["reason"], "boot_fallback")
        # Two alerts: merge-snapshot failure warning + boot_fallback error
        texts = [p["json_body"]["text"] for p in alert_posts(http)]
        self.assertTrue(any("merge-snapshot failed" in t for t in texts))
        self.assertTrue(any("boot fell back" in t for t in texts))

    def test_verify_ok_write_retries_with_backoff_and_alerts_if_all_fail(self):
        cfg, runner, clock, http, orch = make_env("cloudbox")
        pending_file = cfg.pending_file_for("cloudbox")
        runner.set_text(cfg.boot_id_path, "boot-2")
        runner.links[cfg.booted_system_path] = NEW_GEN
        runner.set_text(
            pending_file,
            json.dumps(
                {
                    "week": "2026-W53",
                    "host": "cloudbox",
                    "rev": TEST_SHA,
                    "target_gen": NEW_GEN,
                    "prev_gen": OLD_GEN,
                    "reboot_ts": int(clock.t - 120),
                    "boot_id": "boot-1",
                    "baseline_failed": [],
                    "pre_hook_ran": False,
                }
            ),
        )
        attempts = {"n": 0}
        orig_write = orch.store.write_host_state

        def flaky_write(*args, **kwargs):
            attempts["n"] += 1
            if attempts["n"] < 3:
                raise wr.GitHubApiError("502 Bad Gateway")
            return orig_write(*args, **kwargs)

        orch.store.write_host_state = flaky_write
        self.assertEqual(orch.cmd_verify("cloudbox"), 0)
        self.assertEqual(attempts["n"], 3)
        self.assertIn(5.0, clock.sleeps)
        self.assertIn(15.0, clock.sleeps)
        self.assertEqual(len(alert_posts(http)), 0)

        # Now fail ALL 3 attempts -> local alert + return 1
        cfg2, runner2, clock2, http2, orch2 = make_env("cloudbox")
        runner2.set_text(cfg2.boot_id_path, "boot-2")
        runner2.links[cfg2.booted_system_path] = NEW_GEN
        runner2.set_text(
            cfg2.pending_file_for("cloudbox"),
            json.dumps(
                {
                    "week": "2026-W53",
                    "host": "cloudbox",
                    "rev": TEST_SHA,
                    "target_gen": NEW_GEN,
                    "prev_gen": OLD_GEN,
                    "reboot_ts": int(clock2.t - 120),
                    "boot_id": "boot-1",
                    "baseline_failed": [],
                    "pre_hook_ran": False,
                }
            ),
        )
        attempts2 = {"n": 0}

        def always_fail(*args, **kwargs):
            attempts2["n"] += 1
            raise wr.GitHubApiError("still 502")

        orch2.store.write_host_state = always_fail
        self.assertEqual(orch2.cmd_verify("cloudbox"), 1)
        self.assertEqual(attempts2["n"], 3)
        self.assertEqual(len(alert_posts(http2)), 1)
        self.assertIn("peer may page", alert_posts(http2)[0]["json_body"]["text"])

    def test_verify_happy_path_reconciles_persistent_docker_ci_and_goose_quietly(self):
        cfg, runner, clock, http, orch = make_env("cloudbox")
        pending_file = cfg.pending_file_for("cloudbox")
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
            pending_file,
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

    def test_staleness_guard_alerts_when_last_ok_ts_none_and_ts_old_and_runs_from_cloudbox(self):
        cfg, runner, clock, http, orch = make_env("cloudbox")
        week = wr.iso_week(clock.t)
        stale_ts = int(clock.t - 20 * 86400)
        # gamebox is ok this week (so peer gate passes), with last_ok_ts=None and old ts
        runner.gh_vars[wr.HOST_VARS["gamebox"]] = json.dumps(
            {"week": week, "host": "gamebox", "status": "ok", "ts": stale_ts, "last_ok_ts": None}
        )
        # devbox is skipped_unwired with last_ok_ts=None and old ts -> exempt!
        runner.gh_vars[wr.HOST_VARS["devbox"]] = json.dumps(
            {"week": week, "host": "devbox", "status": "skipped_unwired", "ts": stale_ts, "last_ok_ts": None}
        )
        self.assertEqual(orch.cmd_run("cloudbox"), 0)
        texts = [p["json_body"]["text"] for p in alert_posts(http)]
        self.assertEqual(len(texts), 1)
        self.assertIn("gamebox", texts[0])
        self.assertIn("last_ok_ts missing", texts[0])

    def test_staleness_guard_uses_first_seen_ts_across_repeated_writes(self):
        cfg, runner, clock, http, orch = make_env("devbox")
        # Initial failed write sets first_seen_ts = t0
        t0 = int(clock.t)
        orch.store.write_host_state("cloudbox", "2026-W50", "failed", reason="fail1")
        # Advance 20 days and write again -> ts refreshes, first_seen_ts stays t0!
        clock.t = float(t0 + 20 * 86400)
        week = wr.iso_week(clock.t)
        st = orch.store.write_host_state("cloudbox", week, "failed", reason="fail2")
        self.assertEqual(st["first_seen_ts"], t0)
        self.assertIsNone(st["last_ok_ts"])
        # Watch peer triggers staleness alert because first_seen_ts is 20 days old
        runner.gh_vars[wr.HOST_VARS["gamebox"]] = json.dumps(
            {"week": week, "host": "gamebox", "status": "ok", "ts": int(clock.t), "last_ok_ts": int(clock.t)}
        )
        runner.gh_vars[wr.HOST_VARS["devbox"]] = json.dumps(
            {"week": week, "host": "devbox", "status": "ok", "ts": int(clock.t), "last_ok_ts": int(clock.t)}
        )
        orch.cmd_watch_peer("cloudbox")
        texts = [p["json_body"]["text"] for p in alert_posts(http)]
        self.assertTrue(any("cloudbox" in t and "first seen 20 days ago" in t for t in texts), texts)


class TestNoopSkipDryRunCtlAndGamebox(unittest.TestCase):
    def test_noop_removes_gc_root_and_is_silent(self):
        cfg, runner, clock, http, orch = make_env("cloudbox")
        week = wr.iso_week(clock.t)
        runner.links[cfg.booted_system_path] = NEW_GEN
        runner.links[cfg.current_system_path] = NEW_GEN
        runner.links[cfg.target_link_for("cloudbox")] = NEW_GEN
        runner.set_text(
            cfg.target_meta_for("cloudbox"),
            json.dumps({"week": week, "rev": TEST_SHA, "path": NEW_GEN}),
        )
        self.assertEqual(orch.cmd_run("cloudbox"), 0)
        self.assertEqual(host_state(runner, "cloudbox")["status"], "noop")
        self.assertFalse(runner.exists(cfg.target_link_for("cloudbox")))
        self.assertFalse(runner.exists(cfg.target_meta_for("cloudbox")))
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
        week = wr.iso_week(clock.t)
        gb_link = cfg.target_link_for("gamebox")
        runner.set_text(
            cfg.target_meta_for("gamebox"),
            json.dumps({"week": week, "rev": TEST_SHA, "path": NEW_GEN}),
        )
        boot_calls = {"n": 0}
        ssh_cmds: list[str] = []
        gb_state = {"profile": OLD_GEN, "current": OLD_GEN}

        def h(argv, env, inp):
            if argv[:5] != ["runuser", "-u", "dev", "--", "ssh"]:
                return None
            cmd = argv[-1]
            ssh_cmds.append(cmd)
            if f"nix-env -p {cfg.system_profile_path} --set " in cmd:
                gb_state["profile"] = cmd.split("--set ", 1)[1].strip()
                return wr.RunResult(0, "", "")
            if "/bin/switch-to-configuration switch" in cmd:
                gb_state["current"] = cmd.split("sudo ", 1)[1].split("/bin/switch-to-configuration", 1)[0].strip()
                return wr.RunResult(0, "", "")
            if f"readlink -f {cfg.system_profile_path}" in cmd:
                return wr.RunResult(0, gb_state["profile"] + "\n", "")
            if f"readlink -f {gb_link}" in cmd:
                return wr.RunResult(0, NEW_GEN + "\n", "")
            if f"readlink -f {cfg.booted_system_path}" in cmd:
                return wr.RunResult(0, (NEW_GEN if boot_calls["n"] >= 2 else OLD_GEN) + "\n", "")
            if f"readlink -f {cfg.current_system_path}" in cmd:
                return wr.RunResult(0, gb_state["current"] + "\n", "")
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
        # Blocker 2c + 2d assertions: sudo before runuser -u gamer, and pgrep -f bin/...
        self.assertTrue(any(c.startswith("sudo runuser -u gamer -- ") and "sunshine.service" in c for c in ssh_cmds))
        self.assertTrue(any("pgrep -f bin/plasmashell" in c for c in ssh_cmds))
        self.assertTrue(any("pgrep -f bin/kwin_wayland" in c for c in ssh_cmds))
        inv = json.loads(runner.read_file(os.path.join(cfg.state_dir, "inventory-2026-W53.json")))
        self.assertTrue(inv["moonlight_streaming"])
        self.assertTrue(inv["game_running"])

    def test_gamebox_boot_fallback_reconciles_ci(self):
        cfg, runner, clock, http, orch = make_env("devbox")
        week = wr.iso_week(clock.t)
        runner.gh_run_status = {
            ("johnnymo87/eternal-machinery", 303): {"status": "completed", "conclusion": "cancelled"},
        }
        pending = {
            "week": week,
            "host": "gamebox",
            "rev": TEST_SHA,
            "prev_gen": OLD_GEN,
            "target_gen": NEW_GEN,
            "boot_id": "gb-boot-1",
            "baseline_failed": [],
        }
        inv = {"in_progress_ci_runs": [{"repo": "johnnymo87/eternal-machinery", "run_id": 303}]}

        def h(argv, env, inp):
            if argv[:5] != ["runuser", "-u", "dev", "--", "ssh"]:
                return None
            cmd = argv[-1]
            if "cat /proc/sys/kernel/random/boot_id" in cmd:
                return wr.RunResult(0, "gb-boot-2\n", "")
            if f"readlink -f {cfg.booted_system_path}" in cmd:
                return wr.RunResult(0, OLD_GEN + "\n", "")
            return wr.RunResult(0, "", "")

        runner.handler = h
        self.assertEqual(orch._finish_gamebox_reboot(pending, inv), 1)
        self.assertEqual(runner.gh_reruns, [("johnnymo87/eternal-machinery", 303, "full")])
        self.assertIn(NEW_GEN, wr.load_bad_generations(runner, cfg.bad_gens_file))
        self.assertEqual(host_state(runner, "gamebox")["reason"], "boot_fallback")

    def test_gamebox_ok_write_failure_retries_and_alerts(self):
        cfg, runner, clock, http, orch = make_env("devbox")
        week = wr.iso_week(clock.t)
        pending = {
            "week": week,
            "host": "gamebox",
            "rev": TEST_SHA,
            "prev_gen": OLD_GEN,
            "target_gen": NEW_GEN,
            "boot_id": "gb-boot-1",
            "baseline_failed": [],
        }

        def h(argv, env, inp):
            if argv[:5] != ["runuser", "-u", "dev", "--", "ssh"]:
                return None
            cmd = argv[-1]
            if "cat /proc/sys/kernel/random/boot_id" in cmd:
                return wr.RunResult(0, "gb-boot-2\n", "")
            if f"readlink -f {cfg.booted_system_path}" in cmd:
                return wr.RunResult(0, NEW_GEN + "\n", "")
            if "last-booted" in cmd and "readlink" in cmd:
                return wr.RunResult(0, NEW_GEN + "\n", "")
            if "RuntimeWatchdogUSec" in cmd:
                return wr.RunResult(0, "5min\n", "")
            if "systemctl --failed" in cmd:
                return wr.RunResult(0, "", "")
            return wr.RunResult(0, "", "")

        runner.handler = h
        attempts = {"n": 0}

        def always_fail(*args, **kwargs):
            attempts["n"] += 1
            raise wr.GitHubApiError("503 down")

        orch.store.write_host_state = always_fail
        self.assertEqual(orch._finish_gamebox_reboot(pending, {}), 1)
        self.assertEqual(attempts["n"], 3)
        self.assertEqual(len(alert_posts(http)), 1)
        self.assertIn("peer may page", alert_posts(http)[0]["json_body"]["text"])

    def test_devbox_dry_run_reports_skipped_unwired_when_em_hook_disabled_or_missing(self):
        cfg, runner, clock, http, orch = make_env("devbox")

        buf = io.StringIO()
        with redirect_stdout(buf):
            rc = orch.cmd_run("devbox", dry_run=True, em_hook_enabled=False)
        self.assertEqual(rc, 0)
        summary = json.loads(buf.getvalue())
        self.assertTrue(summary["peer_gate_allowed"])
        self.assertEqual(summary["preflight_issues"], [])
        self.assertEqual(summary["action"], "skipped_unwired")

        # Even with em_hook_enabled=True, missing bin/host-reboot still reports skipped_unwired
        buf2 = io.StringIO()
        with redirect_stdout(buf2):
            rc2 = orch.cmd_run("devbox", dry_run=True, em_hook_enabled=True)
        self.assertEqual(rc2, 0)
        summary2 = json.loads(buf2.getvalue())
        self.assertFalse(summary2["em_host_reboot_executable"])
        self.assertEqual(summary2["action"], "skipped_unwired")

        # Once bin/host-reboot is executable AND em_hook_enabled=True, dry-run reports switch_and_reboot
        runner.executables.add(cfg.em_host_reboot_bin)
        buf3 = io.StringIO()
        with redirect_stdout(buf3):
            rc3 = orch.cmd_run("devbox", dry_run=True, em_hook_enabled=True)
        self.assertEqual(rc3, 0)
        summary3 = json.loads(buf3.getvalue())
        self.assertTrue(summary3["em_host_reboot_executable"])
        self.assertEqual(summary3["action"], "switch_and_reboot")

    def test_watch_peer_alert_prefix_marks_test_alert(self):
        cfg, runner, clock, http, orch = make_env("devbox")
        cfg.alert_prefix = "[TEST — ignore] "
        week = wr.iso_week(clock.now())
        # Plant a real queued undelivered alert and confirm the prefixed test run
        # does NOT drain it, does NOT write a dedup marker, and does NOT queue on failure.
        real_queue_path = os.path.join(cfg.undelivered_dir, "real-alert.json")
        runner.set_text(
            real_queue_path,
            json.dumps({"key": "real-alert", "text": "REAL failure", "severity": "error", "ts": int(clock.now())}),
        )
        runner.gh_vars[wr.HOST_VARS["cloudbox"]] = json.dumps({
            "week": week,
            "host": "cloudbox",
            "status": "rebooting",
            "ts": int(clock.now()) - 2000,
            "first_seen_ts": int(clock.now()) - 2000,
            "last_ok_ts": int(clock.now()) - 2000,
        })
        buf = io.StringIO()
        with redirect_stdout(buf):
            rc = orch.cmd_watch_peer("cloudbox")
        self.assertEqual(rc, 1)
        posts = alert_posts(http)
        self.assertEqual(len(posts), 1)
        self.assertTrue(posts[0]["json_body"]["text"].startswith("[TEST — ignore] [devbox] cloudbox did not return"))
        self.assertIn("delivered=True", buf.getvalue())
        self.assertTrue(runner.exists(real_queue_path))
        self.assertEqual(runner.listdir(cfg.alerts_dir), [])

    def test_gamebox_pre_build_builds_system_and_home_and_warns_on_home_failure(self):
        cfg, runner, clock, http, orch = make_env("devbox")
        week = wr.iso_week(clock.now())
        gb_sys = "/nix/store/aaaa-nixos-system-gamebox-new"
        gb_home = "/nix/store/bbbb-home-manager-generation-gamebox"
        orch._seed_gamebox_cfp_assets = lambda rev: None

        def h(argv, env, inp):
            if argv[:2] == ["nix", "eval"]:
                target = argv[-1]
                if "nixosConfigurations.gamebox" in target:
                    return wr.RunResult(0, "/nix/store/sys.drv\n", "")
                if "homeConfigurations.gamebox" in target:
                    return wr.RunResult(0, "/nix/store/hm.drv\n", "")
            if argv[:5] == ["runuser", "-u", "dev", "--", "nix"] and "copy" in argv:
                return wr.RunResult(0, "", "")
            if argv[:5] == ["runuser", "-u", "dev", "--", "ssh"]:
                cmd = argv[-1]
                if "nix-store" in cmd:
                    return wr.RunResult(0, "", "")
                if f"readlink -f {cfg.target_home_link_for('gamebox')}" in cmd:
                    return wr.RunResult(0, gb_home + "\n", "")
                if f"readlink -f {cfg.target_link_for('gamebox')}" in cmd:
                    return wr.RunResult(0, gb_sys + "\n", "")
            return None

        runner.handler = h
        self.assertEqual(orch.cmd_pre_build("gamebox"), 0)
        meta = json.loads(runner.read_file(cfg.target_meta_for("gamebox")))
        self.assertEqual(meta["path"], gb_sys)
        self.assertEqual(meta["home_path"], gb_home)

        # Now fail the home-manager remote build -> pre-build must WARN and still
        # succeed with home_path == "" so the system reboot and fleet are not gated.
        def h_fail_hm(argv, env, inp):
            if argv[:5] == ["runuser", "-u", "dev", "--", "ssh"] and "/nix/store/hm.drv" in argv[-1]:
                return wr.RunResult(1, "", "home build error")
            return h(argv, env, inp)

        runner.handler = h_fail_hm
        self.assertEqual(orch.cmd_pre_build("gamebox"), 0)
        meta2 = json.loads(runner.read_file(cfg.target_meta_for("gamebox")))
        self.assertEqual(meta2["path"], gb_sys)
        self.assertEqual(meta2["home_path"], "")
        self.assertTrue(any("gamebox home-manager pre-build failed" in p["json_body"]["text"] for p in alert_posts(http)))

    def test_gamebox_switch_health_checks_agent_units_and_rolls_back(self):
        cfg, runner, clock, http, orch = make_env("devbox")
        week = wr.iso_week(clock.now())
        gb_old = "/nix/store/1111-nixos-system-gamebox-old"
        gb_new = "/nix/store/2222-nixos-system-gamebox-new"
        runner.set_text(
            cfg.target_meta_for("gamebox"),
            json.dumps({"week": week, "rev": TEST_SHA, "path": gb_new}),
        )
        switched = {"done": False}
        gb_state = {"profile": gb_old, "current": gb_old}

        # pigeon-daemon.service is active BEFORE switch and becomes inactive AFTER switch -> rollback
        def h(argv, env, inp):
            if argv[:5] != ["runuser", "-u", "dev", "--", "ssh"]:
                return None
            cmd = argv[-1]
            if f"nix-env -p {cfg.system_profile_path} --set " in cmd:
                gb_state["profile"] = cmd.split("--set ", 1)[1].strip()
                return wr.RunResult(0, "", "")
            if f"readlink -f {cfg.system_profile_path}" in cmd:
                return wr.RunResult(0, gb_state["profile"] + "\n", "")
            if f"readlink -f {cfg.target_link_for('gamebox')}" in cmd:
                return wr.RunResult(0, gb_new + "\n", "")
            if f"readlink -f {cfg.booted_system_path}" in cmd:
                return wr.RunResult(0, gb_old + "\n", "")
            if f"readlink -f {cfg.current_system_path}" in cmd:
                return wr.RunResult(0, gb_state["current"] + "\n", "")
            if "df -PB1 /" in cmd:
                return wr.RunResult(0, "Filesystem 1B-blocks Used Available Use% Mounted on\n/dev/nvme 100 10 50000000000 10% /\n", "")
            if f"{gb_new}/bin/switch-to-configuration switch" in cmd:
                switched["done"] = True
                gb_state["current"] = gb_new
                return wr.RunResult(0, "", "")
            if f"{gb_old}/bin/switch-to-configuration switch" in cmd:
                gb_state["current"] = gb_old
                return wr.RunResult(0, "", "")
            if "is-active --quiet pigeon-daemon.service" in cmd:
                return wr.RunResult(3 if switched["done"] else 0, "", "")
            if "is-active --quiet" in cmd:
                return wr.RunResult(0, "", "")
            if f"cat {cfg.loader_conf_path}" in cmd:
                return wr.RunResult(0, "timeout 5\npreferred nixos-gen.conf\ndefault nixos-*\n", "")
            if f"ls -1 {cfg.loader_entries_dir}" in cmd:
                return wr.RunResult(0, "nixos-gen+3.conf\nnixos-last-booted.conf\n", "")
            return wr.RunResult(0, "", "")

        runner.handler = h
        self.assertEqual(orch.cmd_run("gamebox"), 1)
        st = host_state(runner, "gamebox")
        self.assertEqual(st["status"], "failed")
        self.assertIn("switch_rolled_back", st["reason"])
        self.assertIn("pigeon-daemon.service inactive", st["reason"])
        # Must NOT have rebooted gamebox
        ssh_cmds = [c["argv"][-1] for c in runner.commands if c["argv"][:5] == ["runuser", "-u", "dev", "--", "ssh"]]
        self.assertFalse(any("systemctl reboot" in c for c in ssh_cmds))
        # Must have rolled back to gb_old
        self.assertTrue(any(f"{gb_old}/bin/switch-to-configuration switch" in c for c in ssh_cmds))

    def test_gamebox_switch_health_ignores_already_down_agent_unit(self):
        cfg, runner, clock, http, orch = make_env("devbox")

        def h(argv, env, inp):
            if argv[:5] != ["runuser", "-u", "dev", "--", "ssh"]:
                return None
            cmd = argv[-1]
            if "is-active --quiet honkd.service" in cmd:
                return wr.RunResult(3, "", "")
            if "is-active --quiet" in cmd:
                return wr.RunResult(0, "", "")
            if f"cat {cfg.loader_conf_path}" in cmd:
                return wr.RunResult(0, "timeout 5\npreferred nixos-gen.conf\ndefault nixos-*\n", "")
            if f"ls -1 {cfg.loader_entries_dir}" in cmd:
                return wr.RunResult(0, "nixos-gen+3.conf\nnixos-last-booted.conf\n", "")
            return wr.RunResult(0, "", "")

        runner.handler = h
        active_before = orch._read_gamebox_active_agent_units()
        self.assertNotIn("dev:honkd.service", active_before)
        # Already-down honkd before switch does NOT fail switch health
        self.assertEqual(orch._check_switch_health("gamebox", active_before=active_before), [])

    def test_gamebox_full_run_activates_home_links_goose_snapshots_and_merges(self):
        cfg, runner, clock, http, orch = make_env("devbox")
        week = wr.iso_week(clock.now())
        gb_old = "/nix/store/1111-nixos-system-gamebox-old"
        gb_new = "/nix/store/2222-nixos-system-gamebox-new"
        gb_home = "/nix/store/3333-home-manager-generation-gamebox"
        runner.set_text(
            cfg.target_meta_for("gamebox"),
            json.dumps({"week": week, "rev": TEST_SHA, "path": gb_new, "home_path": gb_home}),
        )
        rebooted = {"done": False}
        snap_taken = {"done": False}
        gb_state = {"profile": gb_old, "current": gb_old}

        def h(argv, env, inp):
            if argv[:5] != ["runuser", "-u", "dev", "--", "ssh"]:
                return None
            cmd = argv[-1]
            if f"nix-env -p {cfg.system_profile_path} --set " in cmd:
                gb_state["profile"] = cmd.split("--set ", 1)[1].strip()
                return wr.RunResult(0, "", "")
            if "/bin/switch-to-configuration switch" in cmd:
                gb_state["current"] = cmd.split("sudo ", 1)[1].split("/bin/switch-to-configuration", 1)[0].strip()
                return wr.RunResult(0, "", "")
            if f"readlink -f {cfg.system_profile_path}" in cmd:
                return wr.RunResult(0, gb_state["profile"] + "\n", "")
            if f"readlink -f {cfg.target_home_link_for('gamebox')}" in cmd:
                return wr.RunResult(0, gb_home + "\n", "")
            if f"readlink -f {cfg.target_link_for('gamebox')}" in cmd:
                return wr.RunResult(0, gb_new + "\n", "")
            if f"readlink -f {cfg.booted_system_path}" in cmd:
                return wr.RunResult(0, (gb_new if rebooted["done"] else gb_old) + "\n", "")
            if f"readlink -f {cfg.current_system_path}" in cmd:
                return wr.RunResult(0, gb_state["current"] + "\n", "")
            if "last-booted" in cmd and "readlink" in cmd:
                return wr.RunResult(0, gb_new + "\n", "")
            if "df -PB1 /" in cmd:
                return wr.RunResult(0, "Filesystem 1B-blocks Used Available Use% Mounted on\n/dev/nvme 100 10 50000000000 10% /\n", "")
            if f"cat {cfg.boot_id_path}" in cmd:
                return wr.RunResult(0, ("gb-boot-2" if rebooted["done"] else "gb-boot-1") + "\n", "")
            if "goose-link status" in cmd:
                return wr.RunResult(
                    0,
                    "current=/nix/store/old-goose\nprevious=/nix/store/older-goose\npinned=/nix/store/new-goose\npinned_is_current=no\n",
                    "",
                )
            if "systemctl reboot" in cmd:
                rebooted["done"] = True
                return wr.RunResult(0, "", "")
            if "snapshot-goose" in cmd:
                snap_taken["done"] = True
                return wr.RunResult(0, "", "")
            if "test -f " in cmd and "goose-snap-" in cmd:
                return wr.RunResult(0 if snap_taken["done"] else 1, "", "")
            if "merge-snapshot" in cmd:
                return wr.RunResult(0, "", "")
            if f"cat {cfg.loader_conf_path}" in cmd:
                return wr.RunResult(0, "timeout 5\npreferred nixos-gen.conf\ndefault nixos-*\n", "")
            if f"ls -1 {cfg.loader_entries_dir}" in cmd:
                return wr.RunResult(0, "nixos-gen+3.conf\nnixos-last-booted.conf\n", "")
            if "RuntimeWatchdogUSec" in cmd:
                return wr.RunResult(0, "5min\n", "")
            if "systemctl --failed" in cmd or "systemctl --user --failed" in cmd:
                return wr.RunResult(0, "", "")
            return wr.RunResult(0, "", "")

        runner.handler = h
        self.assertEqual(orch.cmd_run("gamebox"), 0)
        self.assertEqual(host_state(runner, "gamebox")["status"], "ok")
        ssh_cmds = [c["argv"][-1] for c in runner.commands if c["argv"][:5] == ["runuser", "-u", "dev", "--", "ssh"]]
        self.assertTrue(any(f"{gb_home}/activate" in c and "XDG_RUNTIME_DIR=/run/user/1000" in c for c in ssh_cmds))
        self.assertTrue(any("sqlite3 /home/dev/.local/share/goose/sessions/sessions.db" in c and ".backup" in c for c in ssh_cmds))
        self.assertTrue(any("goose-link pinned" in c for c in ssh_cmds))
        self.assertTrue(any("turn-cut-notice snapshot-goose --honk /home/dev/.nix-profile/bin/honk" in c for c in ssh_cmds))
        self.assertTrue(any("turn-cut-notice merge-snapshot" in c for c in ssh_cmds))
        # goose-link pinned must happen immediately before systemctl reboot (after snapshot)
        idx_snap = next(i for i, c in enumerate(ssh_cmds) if "snapshot-goose" in c)
        idx_link = next(i for i, c in enumerate(ssh_cmds) if "goose-link pinned" in c)
        idx_reb = next(i for i, c in enumerate(ssh_cmds) if "systemctl reboot" in c)
        self.assertLess(idx_snap, idx_link)
        self.assertLess(idx_link, idx_reb)
        # Verify post-boot checked goose-serve, pigeon-daemon, cfp-shaper, dev honkd, dev teamclaude
        self.assertTrue(any("is-active --quiet goose-serve.service" in c for c in ssh_cmds))
        self.assertTrue(any("is-active --quiet pigeon-daemon.service" in c for c in ssh_cmds))
        self.assertTrue(any("is-active --quiet cfp-shaper.service" in c for c in ssh_cmds))
        self.assertTrue(any("runuser -u dev" in c and "honkd.service" in c for c in ssh_cmds))
        self.assertTrue(any("runuser -u dev" in c and "teamclaude.service" in c for c in ssh_cmds))
        self.assertEqual(alert_posts(http), [])

    def test_gamebox_post_boot_fails_on_dead_agent_unit_or_failed_dev_user_unit(self):
        cfg, runner, clock, http, orch = make_env("devbox")
        week = wr.iso_week(clock.now())
        snap_path = os.path.join(cfg.state_dir, "snapshots", f"goose-snap-{week}.json")
        pending = {
            "week": week,
            "host": "gamebox",
            "rev": TEST_SHA,
            "target_gen": NEW_GEN,
            "prev_gen": OLD_GEN,
            "reboot_ts": int(clock.now()) - 60,
            "boot_id": "gb-boot-1",
            "goose_snap_path": snap_path,
            "baseline_failed": [],
        }

        def h(argv, env, inp):
            if argv[:5] != ["runuser", "-u", "dev", "--", "ssh"]:
                return None
            cmd = argv[-1]
            if f"cat {cfg.boot_id_path}" in cmd:
                return wr.RunResult(0, "gb-boot-2\n", "")
            if f"readlink -f {cfg.booted_system_path}" in cmd or "last-booted" in cmd:
                return wr.RunResult(0, NEW_GEN + "\n", "")
            if "RuntimeWatchdogUSec" in cmd:
                return wr.RunResult(0, "5min\n", "")
            if "systemctl --user --failed" in cmd:
                return wr.RunResult(0, "goose-canary.service loaded failed failed canary\n", "")
            if "is-active --quiet honkd.service" in cmd:
                return wr.RunResult(3, "", "")
            if "test -f " in cmd and snap_path in cmd:
                return wr.RunResult(0, "", "")
            return wr.RunResult(0, "", "")

        runner.handler = h
        self.assertEqual(orch._finish_gamebox_reboot(pending, {}), 1)
        st = host_state(runner, "gamebox")
        self.assertEqual(st["status"], "failed")
        self.assertIn("failed dev user unit(s): goose-canary.service", st["reason"])
        self.assertIn("dev honkd.service inactive", st["reason"])
        # Even on post_boot_failed, merge-snapshot must still run
        ssh_cmds = [c["argv"][-1] for c in runner.commands if c["argv"][:5] == ["runuser", "-u", "dev", "--", "ssh"]]
        self.assertTrue(any("turn-cut-notice merge-snapshot" in c for c in ssh_cmds))
        self.assertEqual(len(alert_posts(http)), 1)

    def test_gamebox_boot_fallback_keeps_goose_link_and_merges_snapshot(self):
        cfg, runner, clock, http, orch = make_env("devbox")
        week = wr.iso_week(clock.now())
        snap_path = os.path.join(cfg.state_dir, "snapshots", f"goose-snap-{week}.json")
        pending = {
            "week": week,
            "host": "gamebox",
            "rev": TEST_SHA,
            "target_gen": NEW_GEN,
            "prev_gen": OLD_GEN,
            "reboot_ts": int(clock.now()) - 60,
            "boot_id": "gb-boot-1",
            "goose_snap_path": snap_path,
            "baseline_failed": [],
        }

        def h(argv, env, inp):
            if argv[:5] != ["runuser", "-u", "dev", "--", "ssh"]:
                return None
            cmd = argv[-1]
            if f"cat {cfg.boot_id_path}" in cmd:
                return wr.RunResult(0, "gb-boot-2\n", "")
            if f"readlink -f {cfg.booted_system_path}" in cmd:
                return wr.RunResult(0, OLD_GEN + "\n", "")
            if "test -f " in cmd and snap_path in cmd:
                return wr.RunResult(0, "", "")
            return wr.RunResult(0, "", "")

        runner.handler = h
        self.assertEqual(orch._finish_gamebox_reboot(pending, {}), 1)
        self.assertEqual(host_state(runner, "gamebox")["reason"], "boot_fallback")
        self.assertIn(NEW_GEN, wr.load_bad_generations(runner, cfg.bad_gens_file))
        ssh_cmds = [c["argv"][-1] for c in runner.commands if c["argv"][:5] == ["runuser", "-u", "dev", "--", "ssh"]]
        # Must NOT flip goose-link back on fallback (goose-serve already started on new binary)
        self.assertFalse(any("goose-link pinned" in c for c in ssh_cmds))
        self.assertTrue(any("turn-cut-notice merge-snapshot" in c for c in ssh_cmds))

    def test_gamebox_goose_link_respects_rollback_and_backup_failure(self):
        cfg, runner, clock, http, orch = make_env("devbox")
        week = wr.iso_week(clock.now())

        # Case 1: human rolled back off pinned (previous == pinned) -> skip flip and warn
        def h_rollback(argv, env, inp):
            if argv[:5] == ["runuser", "-u", "dev", "--", "ssh"] and "goose-link status" in argv[-1]:
                return wr.RunResult(
                    0,
                    "current=/nix/store/good-goose\nprevious=/nix/store/bad-goose\npinned=/nix/store/bad-goose\npinned_is_current=no\n",
                    "",
                )
            return wr.RunResult(0, "", "")

        runner.handler = h_rollback
        self.assertFalse(orch._sync_gamebox_goose_link(week))
        ssh_cmds = [c["argv"][-1] for c in runner.commands if c["argv"][:5] == ["runuser", "-u", "dev", "--", "ssh"]]
        self.assertFalse(any("goose-link pinned" in c for c in ssh_cmds))
        self.assertTrue(any("human rollback in effect" in p["json_body"]["text"] for p in alert_posts(http)))

        # Case 2: sqlite3 .backup fails -> skip flip and warn
        runner.commands.clear()

        def h_backup_fail(argv, env, inp):
            if argv[:5] != ["runuser", "-u", "dev", "--", "ssh"]:
                return None
            cmd = argv[-1]
            if "goose-link status" in cmd:
                return wr.RunResult(
                    0,
                    "current=/nix/store/old-goose\nprevious=/nix/store/older-goose\npinned=/nix/store/new-goose\npinned_is_current=no\n",
                    "",
                )
            if "sqlite3" in cmd and ".backup" in cmd:
                return wr.RunResult(1, "", "disk full")
            return wr.RunResult(0, "", "")

        runner.handler = h_backup_fail
        self.assertFalse(orch._sync_gamebox_goose_link(week))
        ssh_cmds = [c["argv"][-1] for c in runner.commands if c["argv"][:5] == ["runuser", "-u", "dev", "--", "ssh"]]
        self.assertFalse(any("goose-link pinned" in c for c in ssh_cmds))
        self.assertTrue(any("sessions.db backup failed" in p["json_body"]["text"] for p in alert_posts(http)))

    def test_gamebox_snapshot_failure_clears_path_and_hm_activate_failure_warns(self):
        cfg, runner, clock, http, orch = make_env("devbox")
        week = wr.iso_week(clock.now())
        gb_old = "/nix/store/1111-nixos-system-gamebox-old"
        gb_new = "/nix/store/2222-nixos-system-gamebox-new"
        gb_home = "/nix/store/3333-home-manager-generation-gamebox"
        runner.set_text(
            cfg.target_meta_for("gamebox"),
            json.dumps({"week": week, "rev": TEST_SHA, "path": gb_new, "home_path": gb_home}),
        )
        rebooted = {"done": False}
        gb_state = {"profile": gb_old, "current": gb_old}

        def h(argv, env, inp):
            if argv[:5] != ["runuser", "-u", "dev", "--", "ssh"]:
                return None
            cmd = argv[-1]
            if f"nix-env -p {cfg.system_profile_path} --set " in cmd:
                gb_state["profile"] = cmd.split("--set ", 1)[1].strip()
                return wr.RunResult(0, "", "")
            if "/bin/switch-to-configuration switch" in cmd:
                gb_state["current"] = cmd.split("sudo ", 1)[1].split("/bin/switch-to-configuration", 1)[0].strip()
                return wr.RunResult(0, "", "")
            if f"readlink -f {cfg.system_profile_path}" in cmd:
                return wr.RunResult(0, gb_state["profile"] + "\n", "")
            if f"readlink -f {cfg.target_home_link_for('gamebox')}" in cmd:
                return wr.RunResult(0, gb_home + "\n", "")
            if f"readlink -f {cfg.target_link_for('gamebox')}" in cmd:
                return wr.RunResult(0, gb_new + "\n", "")
            if f"readlink -f {cfg.booted_system_path}" in cmd:
                return wr.RunResult(0, (gb_new if rebooted["done"] else gb_old) + "\n", "")
            if f"readlink -f {cfg.current_system_path}" in cmd:
                return wr.RunResult(0, gb_state["current"] + "\n", "")
            if "last-booted" in cmd and "readlink" in cmd:
                return wr.RunResult(0, gb_new + "\n", "")
            if "df -PB1 /" in cmd:
                return wr.RunResult(0, "Filesystem 1B-blocks Used Available Use% Mounted on\n/dev/nvme 100 10 50000000000 10% /\n", "")
            if f"cat {cfg.boot_id_path}" in cmd:
                return wr.RunResult(0, ("gb-boot-2" if rebooted["done"] else "gb-boot-1") + "\n", "")
            if f"{gb_home}/activate" in cmd:
                return wr.RunResult(1, "", "assertFreshDeploy refused")
            if "snapshot-goose" in cmd:
                return wr.RunResult(1, "", "honkd unreachable")
            if "goose-link status" in cmd:
                return wr.RunResult(0, "current=/nix/store/g\npinned=/nix/store/g\npinned_is_current=yes\n", "")
            if "systemctl reboot" in cmd:
                rebooted["done"] = True
                return wr.RunResult(0, "", "")
            if f"cat {cfg.loader_conf_path}" in cmd:
                return wr.RunResult(0, "timeout 5\npreferred nixos-gen.conf\ndefault nixos-*\n", "")
            if f"ls -1 {cfg.loader_entries_dir}" in cmd:
                return wr.RunResult(0, "nixos-gen+3.conf\nnixos-last-booted.conf\n", "")
            if "RuntimeWatchdogUSec" in cmd:
                return wr.RunResult(0, "5min\n", "")
            if "systemctl --failed" in cmd or "systemctl --user --failed" in cmd:
                return wr.RunResult(0, "", "")
            return wr.RunResult(0, "", "")

        runner.handler = h
        self.assertEqual(orch.cmd_run("gamebox"), 0)
        self.assertEqual(host_state(runner, "gamebox")["status"], "ok")
        ssh_cmds = [c["argv"][-1] for c in runner.commands if c["argv"][:5] == ["runuser", "-u", "dev", "--", "ssh"]]
        # Snapshot failed -> must NOT call merge-snapshot
        self.assertFalse(any("merge-snapshot" in c for c in ssh_cmds))
        texts = [p["json_body"]["text"] for p in alert_posts(http)]
        self.assertTrue(any("home-manager activate failed" in t for t in texts))
        self.assertTrue(any("snapshot-goose failed" in t for t in texts))

    def test_gamebox_rebooting_write_failure_aborts_before_goose_link(self):
        cfg, runner, clock, http, orch = make_env("devbox")
        week = wr.iso_week(clock.now())
        gb_old = "/nix/store/1111-nixos-system-gamebox-old"
        gb_new = "/nix/store/2222-nixos-system-gamebox-new"
        runner.set_text(
            cfg.target_meta_for("gamebox"),
            json.dumps({"week": week, "rev": TEST_SHA, "path": gb_new}),
        )

        orig_write = orch.store.write_host_state

        def fail_on_rebooting(host, wk, status, **kw):
            if host == "gamebox" and status == "rebooting":
                raise wr.GitHubApiError("simulated 500")
            return orig_write(host, wk, status, **kw)

        orch.store.write_host_state = fail_on_rebooting
        gb_state = {"profile": gb_old, "current": gb_old}

        def h(argv, env, inp):
            if argv[:5] != ["runuser", "-u", "dev", "--", "ssh"]:
                return None
            cmd = argv[-1]
            if f"nix-env -p {cfg.system_profile_path} --set " in cmd:
                gb_state["profile"] = cmd.split("--set ", 1)[1].strip()
                return wr.RunResult(0, "", "")
            if "/bin/switch-to-configuration switch" in cmd:
                gb_state["current"] = cmd.split("sudo ", 1)[1].split("/bin/switch-to-configuration", 1)[0].strip()
                return wr.RunResult(0, "", "")
            if f"readlink -f {cfg.system_profile_path}" in cmd:
                return wr.RunResult(0, gb_state["profile"] + "\n", "")
            if f"readlink -f {cfg.target_link_for('gamebox')}" in cmd:
                return wr.RunResult(0, gb_new + "\n", "")
            if f"readlink -f {cfg.booted_system_path}" in cmd:
                return wr.RunResult(0, gb_old + "\n", "")
            if f"readlink -f {cfg.current_system_path}" in cmd:
                return wr.RunResult(0, gb_state["current"] + "\n", "")
            if "df -PB1 /" in cmd:
                return wr.RunResult(0, "Filesystem 1B-blocks Used Available Use% Mounted on\n/dev/nvme 100 10 50000000000 10% /\n", "")
            if f"cat {cfg.loader_conf_path}" in cmd:
                return wr.RunResult(0, "timeout 5\npreferred nixos-gen.conf\ndefault nixos-*\n", "")
            if f"ls -1 {cfg.loader_entries_dir}" in cmd:
                return wr.RunResult(0, "nixos-gen+3.conf\nnixos-last-booted.conf\n", "")
            return wr.RunResult(0, "", "")

        runner.handler = h
        self.assertEqual(orch.cmd_run("gamebox"), 1)
        ssh_cmds = [c["argv"][-1] for c in runner.commands if c["argv"][:5] == ["runuser", "-u", "dev", "--", "ssh"]]
        self.assertFalse(any("goose-link" in c for c in ssh_cmds))
        self.assertFalse(any("systemctl reboot" in c for c in ssh_cmds))

    def test_gamebox_system_noop_activates_updated_home_without_reboot(self):
        cfg, runner, clock, http, orch = make_env("devbox")
        week = wr.iso_week(clock.now())
        gb_sys = "/nix/store/1111-nixos-system-gamebox-same"
        gb_home_old = "/nix/store/2222-home-manager-generation-old"
        gb_home_new = "/nix/store/3333-home-manager-generation-new"
        runner.set_text(
            cfg.target_meta_for("gamebox"),
            json.dumps({"week": week, "rev": TEST_SHA, "path": gb_sys, "home_path": gb_home_new}),
        )

        def h(argv, env, inp):
            if argv[:5] != ["runuser", "-u", "dev", "--", "ssh"]:
                return None
            cmd = argv[-1]
            if f"readlink -f {cfg.target_home_link_for('gamebox')}" in cmd:
                return wr.RunResult(0, gb_home_new + "\n", "")
            if f"readlink -f {cfg.target_link_for('gamebox')}" in cmd:
                return wr.RunResult(0, gb_sys + "\n", "")
            if f"readlink -f {cfg.booted_system_path}" in cmd or f"readlink -f {cfg.current_system_path}" in cmd:
                return wr.RunResult(0, gb_sys + "\n", "")
            if "readlink -f /home/dev/.local/state/nix/profiles/home-manager" in cmd:
                return wr.RunResult(0, gb_home_old + "\n", "")
            return wr.RunResult(0, "", "")

        runner.handler = h
        self.assertEqual(orch.cmd_run("gamebox"), 0)
        self.assertEqual(host_state(runner, "gamebox")["status"], "noop")
        ssh_cmds = [c["argv"][-1] for c in runner.commands if c["argv"][:5] == ["runuser", "-u", "dev", "--", "ssh"]]
        self.assertTrue(any(f"{gb_home_new}/activate" in c for c in ssh_cmds))
        self.assertFalse(any("systemctl reboot" in c for c in ssh_cmds))

    def test_switch_lock_transient_retry_succeeds_gamebox_and_local(self):
        # 1. Remote (gamebox): first two attempts fail with exit 11 / lock held,
        # third succeeds -> proceeds to reboot and finishes ok without rollback.
        cfg, runner, clock, http, orch = make_env("devbox")
        week = wr.iso_week(clock.now())
        gb_old = "/nix/store/1111-nixos-system-gamebox-old"
        gb_new = "/nix/store/2222-nixos-system-gamebox-new"
        runner.set_text(
            cfg.target_meta_for("gamebox"),
            json.dumps({"week": week, "rev": TEST_SHA, "path": gb_new, "home_path": ""}),
        )
        attempts = {"gb": 0}
        rebooted = {"done": False}
        gb_state = {"profile": gb_old, "current": gb_old}

        def h_gb(argv, env, inp):
            if argv[:5] != ["runuser", "-u", "dev", "--", "ssh"]:
                return None
            cmd = argv[-1]
            if f"nix-env -p {cfg.system_profile_path} --set " in cmd:
                gb_state["profile"] = cmd.split("--set ", 1)[1].strip()
                return wr.RunResult(0, "", "")
            if f"readlink -f {cfg.system_profile_path}" in cmd:
                return wr.RunResult(0, gb_state["profile"] + "\n", "")
            if f"readlink -f {cfg.target_link_for('gamebox')}" in cmd:
                return wr.RunResult(0, gb_new + "\n", "")
            if f"readlink -f {cfg.booted_system_path}" in cmd:
                return wr.RunResult(0, (gb_new if rebooted["done"] else gb_old) + "\n", "")
            if f"readlink -f {cfg.current_system_path}" in cmd:
                return wr.RunResult(0, gb_state["current"] + "\n", "")
            if "last-booted" in cmd and "readlink" in cmd:
                return wr.RunResult(0, gb_new + "\n", "")
            if "df -PB1 /" in cmd:
                return wr.RunResult(0, "Filesystem 1B-blocks Used Available Use% Mounted on\n/dev/nvme 100 10 50000000000 10% /\n", "")
            if f"cat {cfg.boot_id_path}" in cmd:
                return wr.RunResult(0, ("gb-boot-2" if rebooted["done"] else "gb-boot-1") + "\n", "")
            if f"cat {cfg.loader_conf_path}" in cmd:
                return wr.RunResult(0, "timeout 5\npreferred nixos-gen.conf\ndefault nixos-*\n", "")
            if f"ls -1 {cfg.loader_entries_dir}" in cmd:
                return wr.RunResult(0, "nixos-gen+3.conf\nnixos-last-booted.conf\n", "")
            if "RuntimeWatchdogUSec" in cmd:
                return wr.RunResult(0, "5min\n", "")
            if f"{gb_new}/bin/switch-to-configuration switch" in cmd:
                attempts["gb"] += 1
                if attempts["gb"] <= 2:
                    return wr.RunResult(11, "", "Could not acquire lock\n")
                gb_state["current"] = gb_new
                return wr.RunResult(0, "", "")
            if "goose-link status" in cmd:
                return wr.RunResult(0, "pinned_is_current=yes\n", "")
            if "systemctl reboot" in cmd:
                rebooted["done"] = True
                return wr.RunResult(0, "", "")
            return wr.RunResult(0, "", "")

        runner.handler = h_gb
        self.assertEqual(orch.cmd_run("gamebox"), 0)
        self.assertEqual(attempts["gb"], 3)
        self.assertEqual(host_state(runner, "gamebox")["status"], "ok")
        ssh_cmds = [c["argv"][-1] for c in runner.commands if c["argv"][:5] == ["runuser", "-u", "dev", "--", "ssh"]]
        self.assertFalse(any(f"{gb_old}/bin/switch-to-configuration" in c for c in ssh_cmds))

        # 2. Local (cloudbox): first attempt fails with exit 11, second succeeds.
        cfg2, runner2, clock2, http2, orch2 = make_env("cloudbox")
        week2 = wr.iso_week(clock2.now())
        orch2.store.write_host_state("gamebox", week2, "ok")
        orch2.store.write_host_state("devbox", week2, "ok")
        runner2.links[cfg2.target_link_for("cloudbox")] = NEW_GEN
        runner2.set_text(cfg2.target_meta_for("cloudbox"), json.dumps({"week": week2, "rev": TEST_SHA, "path": NEW_GEN}))
        attempts["local"] = 0

        def h_local(argv, env, inp):
            if argv[0] == f"{NEW_GEN}/bin/switch-to-configuration":
                attempts["local"] += 1
                if attempts["local"] == 1:
                    return wr.RunResult(11, "", "Could not acquire lock\n")
                runner2.links["/run/current-system"] = NEW_GEN
                return wr.RunResult(0, "", "")
            return None

        runner2.handler = h_local
        self.assertEqual(orch2.cmd_run("cloudbox"), 0)
        self.assertEqual(attempts["local"], 2)
        self.assertEqual(host_state(runner2, "cloudbox")["status"], "rebooting")

    def test_switch_lock_exhausted_restores_profile_without_stc(self):
        cfg, runner, clock, http, orch = make_env("devbox")
        week = wr.iso_week(clock.now())
        gb_old = "/nix/store/1111-nixos-system-gamebox-old"
        gb_new = "/nix/store/2222-nixos-system-gamebox-new"
        runner.set_text(
            cfg.target_meta_for("gamebox"),
            json.dumps({"week": week, "rev": TEST_SHA, "path": gb_new, "home_path": ""}),
        )
        attempts = {"fwd": 0}
        gb_state = {"profile": gb_old, "current": gb_old}

        def h(argv, env, inp):
            if argv[:5] != ["runuser", "-u", "dev", "--", "ssh"]:
                return None
            cmd = argv[-1]
            if f"nix-env -p {cfg.system_profile_path} --set " in cmd:
                gb_state["profile"] = cmd.split("--set ", 1)[1].strip()
                return wr.RunResult(0, "", "")
            if f"readlink -f {cfg.system_profile_path}" in cmd:
                return wr.RunResult(0, gb_state["profile"] + "\n", "")
            if f"readlink -f {cfg.target_link_for('gamebox')}" in cmd:
                return wr.RunResult(0, gb_new + "\n", "")
            if f"readlink -f {cfg.booted_system_path}" in cmd:
                return wr.RunResult(0, gb_old + "\n", "")
            if f"readlink -f {cfg.current_system_path}" in cmd:
                return wr.RunResult(0, gb_state["current"] + "\n", "")
            if "df -PB1 /" in cmd:
                return wr.RunResult(0, "Filesystem 1B-blocks Used Available Use% Mounted on\n/dev/nvme 100 10 50000000000 10% /\n", "")
            if f"cat {cfg.loader_conf_path}" in cmd:
                return wr.RunResult(0, "timeout 5\npreferred nixos-gen.conf\ndefault nixos-*\n", "")
            if f"ls -1 {cfg.loader_entries_dir}" in cmd:
                return wr.RunResult(0, "nixos-gen+3.conf\nnixos-last-booted.conf\n", "")
            if f"{gb_new}/bin/switch-to-configuration switch" in cmd:
                attempts["fwd"] += 1
                return wr.RunResult(11, "", "Could not acquire lock\n")
            return wr.RunResult(0, "", "")

        runner.handler = h
        self.assertEqual(orch.cmd_run("gamebox"), 1)
        self.assertGreaterEqual(attempts["fwd"], int(wr.SWITCH_LOCK_MAX_WAIT / wr.SWITCH_LOCK_RETRY_DELAY))
        st = host_state(runner, "gamebox")
        self.assertEqual(st["status"], "failed")
        self.assertIn("switch_rolled_back", st["reason"])
        self.assertEqual(gb_state["profile"], gb_old)
        ssh_cmds = [c["argv"][-1] for c in runner.commands if c["argv"][:5] == ["runuser", "-u", "dev", "--", "ssh"]]
        # Forward switch never got the lock, so rollback must NOT invoke switch-to-configuration.
        self.assertFalse(any(f"{gb_old}/bin/switch-to-configuration" in c for c in ssh_cmds))
        self.assertFalse(any("systemctl reboot" in c for c in ssh_cmds))

    def test_switch_rc4_with_lock_text_does_not_retry(self):
        cfg, runner, clock, http, orch = make_env("cloudbox")
        week = wr.iso_week(clock.now())
        orch.store.write_host_state("gamebox", week, "ok")
        orch.store.write_host_state("devbox", week, "ok")
        runner.links[cfg.target_link_for("cloudbox")] = NEW_GEN
        runner.set_text(cfg.target_meta_for("cloudbox"), json.dumps({"week": week, "rev": TEST_SHA, "path": NEW_GEN}))
        attempts = {"fwd": 0}

        def h(argv, env, inp):
            if argv[0] == f"{NEW_GEN}/bin/switch-to-configuration":
                attempts["fwd"] += 1
                # Unit journal output on rc=4 happens to mention "Could not acquire lock";
                # must NOT be mistaken for s-t-c lock contention (rc=11).
                return wr.RunResult(4, "", "foo.service: Could not acquire lock\n")
            return None

        runner.handler = h
        self.assertEqual(orch.cmd_run("cloudbox"), 1)
        self.assertEqual(attempts["fwd"], 1)
        self.assertIn("switch_rolled_back", host_state(runner, "cloudbox")["reason"])

    def test_rollback_lock_exhausted_reports_rollback_incomplete(self):
        cfg, runner, clock, http, orch = make_env("cloudbox")
        week = wr.iso_week(clock.now())
        orch.store.write_host_state("gamebox", week, "ok")
        orch.store.write_host_state("devbox", week, "ok")
        runner.links[cfg.target_link_for("cloudbox")] = NEW_GEN
        runner.set_text(cfg.target_meta_for("cloudbox"), json.dumps({"week": week, "rev": TEST_SHA, "path": NEW_GEN}))

        def h(argv, env, inp):
            if argv[0] == f"{NEW_GEN}/bin/switch-to-configuration":
                # Forward switch acquired the lock, activated NEW_GEN, then failed with rc=4.
                runner.links["/run/current-system"] = NEW_GEN
                return wr.RunResult(4, "", "unit failed\n")
            if argv[0] == f"{OLD_GEN}/bin/switch-to-configuration":
                # Rollback cannot acquire the lock.
                return wr.RunResult(11, "", "Could not acquire lock\n")
            return None

        runner.handler = h
        self.assertEqual(orch.cmd_run("cloudbox"), 1)
        st = host_state(runner, "cloudbox")
        self.assertEqual(st["status"], "failed")
        self.assertIn("rollback_incomplete", st["reason"])
        self.assertNotIn("switch_rolled_back", st["reason"])
        texts = [p["json_body"]["text"] for p in alert_posts(http)]
        self.assertTrue(any("ROLLBACK INCOMPLETE" in t and OLD_GEN in t and NEW_GEN in t for t in texts))

    def test_forward_switch_readback_mismatch_triggers_rollback(self):
        cfg, runner, clock, http, orch = make_env("cloudbox")
        week = wr.iso_week(clock.now())
        orch.store.write_host_state("gamebox", week, "ok")
        orch.store.write_host_state("devbox", week, "ok")
        runner.links[cfg.target_link_for("cloudbox")] = NEW_GEN
        runner.set_text(cfg.target_meta_for("cloudbox"), json.dumps({"week": week, "rev": TEST_SHA, "path": NEW_GEN}))
        other_gen = "/nix/store/99999999999999999999999999999999-nixos-system-other"

        def h(argv, env, inp):
            if argv[0] == f"{NEW_GEN}/bin/switch-to-configuration":
                # Simulate another switch overwriting the system profile concurrently.
                runner.links["/run/current-system"] = NEW_GEN
                runner.links[cfg.system_profile_path] = other_gen
                return wr.RunResult(0, "", "")
            return None

        runner.handler = h
        self.assertEqual(orch.cmd_run("cloudbox"), 1)
        st = host_state(runner, "cloudbox")
        self.assertEqual(st["status"], "failed")
        self.assertIn("post-switch readback mismatch", st["reason"])
        self.assertIn("switch_rolled_back", st["reason"])
        self.assertEqual(runner.links[cfg.system_profile_path], OLD_GEN)
        self.assertEqual(runner.links["/run/current-system"], OLD_GEN)


if __name__ == "__main__":
    unittest.main()
