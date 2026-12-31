#!/usr/bin/env python3
"""weekly-reboot: unattended weekly NixOS switch & reboot orchestrator (workstation-aty9.10).

Design: docs/plans/2026-12-29-weekly-auto-reboot-design.md

Subcommands (weekly-reboot):
  pre-pin
  pre-build --host <gamebox|devbox|cloudbox>
  run --host <gamebox|devbox|cloudbox> [--dry-run] [--em-hook-enabled]
  verify --host <cloudbox|devbox>
  watch-peer --peer <cloudbox|devbox>

Control CLI (weekly-reboot-ctl, or `weekly-reboot ctl`):
  status
  skip [all|gamebox|devbox|cloudbox]
  pause
  resume
"""

from __future__ import annotations

import argparse
import base64
from dataclasses import dataclass, field
import datetime as dt
import fcntl
import hashlib
import json
import os
import re
import shlex
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time
from typing import Any, Optional
import urllib.error
import urllib.request


# ---------------------------------------------------------------------------
# Constants & Defaults
# ---------------------------------------------------------------------------

DEFAULT_REPO = "johnnymo87/workstation"
DEFAULT_STATE_DIR = "/var/lib/weekly-reboot"
DEFAULT_BAD_GENS_FILE = "/var/lib/weekly-reboot/bad-generations.json"
DEFAULT_ALERTS_DIR = "/var/lib/weekly-reboot/alerts"
DEFAULT_UNDELIVERED_DIR = "/var/lib/weekly-reboot/undelivered-alerts"
DEFAULT_SKIP_WEEK_FILE = "/var/lib/weekly-reboot/skip-week"
DEFAULT_LGTM_HOLD_FILE = "/run/weekly-reboot-lgtm-hold"

DEFAULT_PIGEON_URL = "http://127.0.0.1:4731/alert"
DEFAULT_PIGEON_TOKEN_FILE = "/run/secrets/pigeon_daemon_auth_token"
DEFAULT_SLACK_WEBHOOK_FILE = "/run/secrets/pigeon_slack_alarm_webhook"
DEFAULT_GH_TOKEN_FILE = "/run/secrets/github_api_token"
DEFAULT_SECRETS_REPO = "/var/lib/workstation-secrets"
DEFAULT_EM_HOST_REBOOT_BIN = "/home/dev/projects/eternal-machinery/bin/host-reboot"
DEFAULT_GOOSE_CUTOVER_STATE = "/var/lib/goose-cutover/state.json"
DEFAULT_WORKSTATION_ROOT = "/home/dev/projects/workstation"
DEFAULT_HM_DEPLOY_REV = "/home/dev/.local/state/hm-deploy-rev"
DEFAULT_RESET_LOCK = "/tmp/reset-workspace.lock"
DEFAULT_PULL_LOCK = "/run/user/1000/pull-workstation.lock"
DEFAULT_CUTOVER_LOCK = "/var/lib/goose-cutover/run.lock"

HOSTS = ("gamebox", "devbox", "cloudbox")
VAR_TARGET = "WEEKLY_REBOOT_TARGET"
VAR_PAUSE = "WEEKLY_REBOOT_PAUSE"
VAR_SKIP = "WEEKLY_REBOOT_SKIP"

HOST_VARS = {
    "gamebox": "WEEKLY_REBOOT_GAMEBOX",
    "devbox": "WEEKLY_REBOOT_DEVBOX",
    "cloudbox": "WEEKLY_REBOOT_CLOUDBOX",
}

MIN_DISK_FREE_GIB = {
    "cloudbox": 15,
    "devbox": 15,
    "gamebox": 10,
}

SWITCH_LOCK_MAX_WAIT = 300.0
SWITCH_LOCK_RETRY_DELAY = 5.0

PERSISTENT_DOCKER_CONTAINERS = {
    "cloudbox": ("dev-gateway-1", "dev-redis-1", "dev-postgres-1"),
    "devbox": ("coffee-journal-selfhost-app-1", "coffee-journal-selfhost-db-1"),
    "gamebox": (),
}

CI_REPOS_BY_HOST = {
    "cloudbox": (
        "johnnymo87/eternal-machinery",
        "johnnymo87/eng-agent-platform",
        "johnnymo87/claude-failover-proxy",
    ),
    "devbox": ("johnnymo87/eternal-machinery",),
    "gamebox": ("johnnymo87/eternal-machinery",),
}

# Sunshine video stream port (base 47989 + 9 = 47998 = 0xBB7E)
GAMEBOX_VIDEO_PORT_HEX = "BB7E"
GAMEBOX_GAME_PATTERN = "SteamLaunch AppId=|[Rr]yujinx|[Cc]emu"

GAMEBOX_OK_STATUSES = ("ok", "noop", "skipped_manual")
DEVBOX_OK_STATUSES_FOR_CLOUDBOX = (
    "ok",
    "noop",
    "skipped_manual",
    "skipped_unwired",
    "skipped_game_stack",
)
IN_FLIGHT_STATUSES = ("preparing", "switching", "rebooting")

DEVBOX_PODCAST_UNITS = (
    "fp-digest.service",
    "the-rundown.service",
    "sync-sources.service",
)

STALENESS_LIMIT_S = 15 * 86400
REBOOT_DEADMAN_S = 1800
GAMEBOX_REBOOT_ALERT_S = 900
PENDING_MAX_AGE_S = 86400

POLL_GATE_INTERVAL_S = 30
DEVBOX_GATE_WAIT_S = 20 * 60
CLOUDBOX_GATE_WAIT_S = 25 * 60
WATCH_POLL_INTERVAL_S = 60
WATCH_PRE_WAIT_S = 40 * 60
DRAIN_WAIT_S = 15 * 60
HEALTH_SWITCH_WAIT_S = 90
HEALTH_BOOT_WAIT_S = 180
DOCKER_RECONCILE_WAIT_S = 60
GAMEBOX_SSH_RETURN_WAIT_S = 15 * 60
DEFAULT_SOFT_DEADLINE_S = 75 * 60
OK_STATE_RETRY_BACKOFFS = (5.0, 15.0)

HEX_SHA_RE = re.compile(r"^[0-9a-f]{40}$")
SAFE_KEY_RE = re.compile(r"[^A-Za-z0-9._-]+")

RECOVERY_HINTS = {
    "cloudbox": (
        "Out-of-band recovery: `gcloud compute instances reset cloudbox` "
        "or check GCP serial console."
    ),
    "devbox": (
        "Out-of-band recovery: `hcloud server reset devbox` "
        "or check Hetzner VNC console."
    ),
    "gamebox": (
        "Out-of-band recovery: inspect physical console / power-cycle gamebox "
        "(iTCO_wdt should reboot within 5 min if kernel hung)."
    ),
}


# ---------------------------------------------------------------------------
# Errors & Small Types
# ---------------------------------------------------------------------------

class GitHubApiError(RuntimeError):
    """Raised when a GitHub API/CLI call fails (distinct from 404/absent)."""


class RebootError(RuntimeError):
    """Raised on fatal orchestrator errors."""


class TerminatedError(BaseException):
    """Raised by the SIGTERM handler so try/finally unwind always runs."""


@dataclass
class RunResult:
    rc: int
    stdout: str = ""
    stderr: str = ""
    stdout_bytes: bytes = b""


@dataclass
class Config:
    repo: str = DEFAULT_REPO
    state_dir: str = DEFAULT_STATE_DIR
    target_link: str = ""
    pending_file: str = ""
    bad_gens_file: str = DEFAULT_BAD_GENS_FILE
    alerts_dir: str = DEFAULT_ALERTS_DIR
    undelivered_dir: str = DEFAULT_UNDELIVERED_DIR
    skip_week_file: str = DEFAULT_SKIP_WEEK_FILE
    lgtm_hold_file: str = DEFAULT_LGTM_HOLD_FILE
    soft_deadline_s: int = DEFAULT_SOFT_DEADLINE_S
    pigeon_url: str = DEFAULT_PIGEON_URL
    pigeon_token_file: str = DEFAULT_PIGEON_TOKEN_FILE
    slack_webhook_file: str = DEFAULT_SLACK_WEBHOOK_FILE
    gh_token_file: str = DEFAULT_GH_TOKEN_FILE
    secrets_repo: str = DEFAULT_SECRETS_REPO
    em_host_reboot_bin: str = DEFAULT_EM_HOST_REBOOT_BIN
    goose_cutover_state: str = DEFAULT_GOOSE_CUTOVER_STATE
    workstation_root: str = DEFAULT_WORKSTATION_ROOT
    hm_deploy_rev_file: str = DEFAULT_HM_DEPLOY_REV
    reset_lock: str = DEFAULT_RESET_LOCK
    pull_lock: str = DEFAULT_PULL_LOCK
    cutover_lock: str = DEFAULT_CUTOVER_LOCK
    gamebox_ssh_host: str = "gamebox"
    local_host: str = field(default_factory=lambda: socket.gethostname().split(".")[0] or "unknown")
    boot_id_path: str = "/proc/sys/kernel/random/boot_id"
    booted_system_path: str = "/run/booted-system"
    current_system_path: str = "/run/current-system"
    system_profile_path: str = "/nix/var/nix/profiles/system"
    loader_conf_path: str = "/boot/loader/loader.conf"
    loader_entries_dir: str = "/boot/loader/entries"
    alert_prefix: str = ""

    def target_link_for(self, host: str) -> str:
        return self.target_link or os.path.join(self.state_dir, f"target-{host}")

    def target_home_link_for(self, host: str) -> str:
        return self.target_link_for(host) + "-home"

    def target_meta_for(self, host: str) -> str:
        return self.target_link_for(host) + ".meta.json"

    def pending_file_for(self, host: str) -> str:
        return self.pending_file or os.path.join(self.state_dir, f"pending-{host}.json")

    @classmethod
    def from_env(cls) -> "Config":
        state_dir = os.environ.get("WEEKLY_REBOOT_STATE_DIR", DEFAULT_STATE_DIR)
        soft_raw = os.environ.get("WEEKLY_REBOOT_SOFT_DEADLINE_S", "")
        soft_deadline_s = int(soft_raw) if soft_raw.strip().isdigit() else DEFAULT_SOFT_DEADLINE_S
        return cls(
            repo=os.environ.get("WEEKLY_REBOOT_REPO", DEFAULT_REPO),
            state_dir=state_dir,
            target_link=os.environ.get("WEEKLY_REBOOT_TARGET_LINK", ""),
            pending_file=os.environ.get("WEEKLY_REBOOT_PENDING_FILE", ""),
            bad_gens_file=os.environ.get("WEEKLY_REBOOT_BAD_GENS_FILE", os.path.join(state_dir, "bad-generations.json")),
            alerts_dir=os.environ.get("WEEKLY_REBOOT_ALERTS_DIR", os.path.join(state_dir, "alerts")),
            undelivered_dir=os.environ.get("WEEKLY_REBOOT_UNDELIVERED_DIR", os.path.join(state_dir, "undelivered-alerts")),
            skip_week_file=os.environ.get("WEEKLY_REBOOT_SKIP_WEEK_FILE", os.path.join(state_dir, "skip-week")),
            lgtm_hold_file=os.environ.get("WEEKLY_REBOOT_LGTM_HOLD_FILE", DEFAULT_LGTM_HOLD_FILE),
            soft_deadline_s=soft_deadline_s,
            pigeon_url=os.environ.get("WEEKLY_REBOOT_PIGEON_URL", DEFAULT_PIGEON_URL),
            pigeon_token_file=os.environ.get("WEEKLY_REBOOT_PIGEON_TOKEN_FILE", DEFAULT_PIGEON_TOKEN_FILE),
            slack_webhook_file=os.environ.get("WEEKLY_REBOOT_SLACK_WEBHOOK_FILE", DEFAULT_SLACK_WEBHOOK_FILE),
            gh_token_file=os.environ.get("WEEKLY_REBOOT_GH_TOKEN_FILE", DEFAULT_GH_TOKEN_FILE),
            secrets_repo=os.environ.get("WEEKLY_REBOOT_SECRETS_REPO", DEFAULT_SECRETS_REPO),
            em_host_reboot_bin=os.environ.get("WEEKLY_REBOOT_EM_HOST_REBOOT_BIN", DEFAULT_EM_HOST_REBOOT_BIN),
            goose_cutover_state=os.environ.get("WEEKLY_REBOOT_GOOSE_CUTOVER_STATE", DEFAULT_GOOSE_CUTOVER_STATE),
            workstation_root=os.environ.get("WEEKLY_REBOOT_WORKSTATION_ROOT", DEFAULT_WORKSTATION_ROOT),
            hm_deploy_rev_file=os.environ.get("WEEKLY_REBOOT_HM_DEPLOY_REV_FILE", DEFAULT_HM_DEPLOY_REV),
            reset_lock=os.environ.get("WEEKLY_REBOOT_RESET_LOCK", DEFAULT_RESET_LOCK),
            pull_lock=os.environ.get("WEEKLY_REBOOT_PULL_LOCK", DEFAULT_PULL_LOCK),
            cutover_lock=os.environ.get("WEEKLY_REBOOT_CUTOVER_LOCK", DEFAULT_CUTOVER_LOCK),
            gamebox_ssh_host=os.environ.get("WEEKLY_REBOOT_GAMEBOX_SSH_HOST", "gamebox"),
            local_host=os.environ.get(
                "WEEKLY_REBOOT_LOCAL_HOST",
                socket.gethostname().split(".")[0] or "unknown",
            ),
            alert_prefix=os.environ.get("WEEKLY_REBOOT_ALERT_PREFIX", ""),
        )


# ---------------------------------------------------------------------------
# Dependency Injection Interfaces & Real Implementations
# ---------------------------------------------------------------------------

class Clock:
    def now(self) -> float:
        return time.time()

    def sleep(self, seconds: float) -> None:
        time.sleep(seconds)


class HttpClient:
    def request(
        self,
        method: str,
        url: str,
        headers: Optional[dict[str, str]] = None,
        json_body: Optional[dict[str, Any]] = None,
        timeout: float = 10.0,
    ) -> tuple[int, str]:
        data = None
        req_headers = dict(headers or {})
        if json_body is not None:
            data = json.dumps(json_body).encode("utf-8")
            req_headers.setdefault("Content-Type", "application/json")
        req = urllib.request.Request(url, data=data, headers=req_headers, method=method)
        try:
            with urllib.request.urlopen(req, timeout=timeout) as resp:
                return int(resp.status), resp.read().decode("utf-8", errors="replace")
        except urllib.error.HTTPError as exc:
            body = exc.read().decode("utf-8", errors="replace") if exc.fp else ""
            return int(exc.code), body


class Runner:
    def run(
        self,
        argv: list[str],
        env: Optional[dict[str, str]] = None,
        input_bytes: Optional[bytes] = None,
        timeout: Optional[float] = None,
        binary_stdout: bool = False,
    ) -> RunResult:
        full_env = os.environ.copy()
        if env is not None:
            full_env.update(env)
        try:
            proc = subprocess.run(
                argv,
                input=input_bytes,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                env=full_env,
                timeout=timeout,
            )
        except subprocess.TimeoutExpired as exc:
            out_b = exc.stdout or b""
            err_b = exc.stderr or b""
            return RunResult(
                rc=124,
                stdout="" if binary_stdout else out_b.decode("utf-8", errors="replace"),
                stderr=err_b.decode("utf-8", errors="replace"),
                stdout_bytes=out_b if binary_stdout else b"",
            )
        if binary_stdout:
            return RunResult(
                rc=proc.returncode,
                stdout="",
                stderr=proc.stderr.decode("utf-8", errors="replace"),
                stdout_bytes=proc.stdout,
            )
        return RunResult(
            rc=proc.returncode,
            stdout=proc.stdout.decode("utf-8", errors="replace"),
            stderr=proc.stderr.decode("utf-8", errors="replace"),
        )

    def exists(self, path: str) -> bool:
        return os.path.exists(path)

    def is_executable(self, path: str) -> bool:
        return os.path.isfile(path) and os.access(path, os.X_OK)

    def read_file(self, path: str) -> str:
        with open(path, "r", encoding="utf-8") as fh:
            return fh.read()

    def read_bytes(self, path: str) -> bytes:
        with open(path, "rb") as fh:
            return fh.read()

    def write_file_atomic(self, path: str, content: str) -> None:
        parent = os.path.dirname(path)
        if parent:
            os.makedirs(parent, exist_ok=True)
        fd, tmp_path = tempfile.mkstemp(dir=parent or ".", prefix=".tmp-")
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as fh:
                fh.write(content)
                fh.flush()
                os.fsync(fh.fileno())
            os.replace(tmp_path, path)
        except BaseException:
            try:
                os.unlink(tmp_path)
            except OSError:
                pass
            raise

    def makedirs(self, path: str) -> None:
        os.makedirs(path, exist_ok=True)

    def remove(self, path: str) -> None:
        try:
            os.unlink(path)
        except FileNotFoundError:
            pass

    def listdir(self, path: str) -> list[str]:
        if not os.path.isdir(path):
            return []
        return sorted(os.listdir(path))

    def realpath(self, path: str) -> str:
        return os.path.realpath(path)

    def disk_free_bytes(self, path: str) -> int:
        return shutil.disk_usage(path).free

    def flock_acquire(self, path: str, exclusive: bool = True, nonblocking: bool = True) -> Any:
        parent = os.path.dirname(path)
        if parent:
            os.makedirs(parent, exist_ok=True)
        fh = open(path, "a+")
        flags = fcntl.LOCK_EX if exclusive else fcntl.LOCK_SH
        if nonblocking:
            flags |= fcntl.LOCK_NB
        try:
            fcntl.flock(fh.fileno(), flags)
        except BaseException:
            fh.close()
            raise
        return fh

    def flock_release(self, handle: Any) -> None:
        if handle is None:
            return
        try:
            fcntl.flock(handle.fileno(), fcntl.LOCK_UN)
        finally:
            handle.close()

    def hold_dev_lock(self, path: str) -> Any:
        """Hold a dev-owned lock file via `runuser -u dev -- flock` so root never owns it."""
        proc = subprocess.Popen(
            [
                "runuser",
                "-u",
                "dev",
                "--",
                "flock",
                "-n",
                "-x",
                path,
                "sh",
                "-c",
                "echo LOCKED; read _",
            ],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        assert proc.stdout is not None
        line = proc.stdout.readline().decode("utf-8", errors="replace").strip()
        if line != "LOCKED":
            proc.terminate()
            try:
                proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()
            raise BlockingIOError(f"Could not acquire dev lock {path}")
        return proc

    def release_dev_lock(self, handle: Any) -> None:
        if handle is None:
            return
        try:
            if handle.stdin:
                handle.stdin.write(b"\n")
                handle.stdin.flush()
                handle.stdin.close()
        except OSError:
            pass
        try:
            handle.wait(timeout=5)
        except subprocess.TimeoutExpired:
            handle.terminate()
            handle.wait(timeout=3)

    def tcp_listening(self, host: str, port: int, timeout: float = 2.0) -> bool:
        try:
            with socket.create_connection((host, port), timeout=timeout):
                return True
        except OSError:
            return False

    def get_env(self, name: str) -> Optional[str]:
        return os.environ.get(name)

    def which(self, cmd: str) -> Optional[str]:
        return shutil.which(cmd)


# ---------------------------------------------------------------------------
# Helpers: ISO Week, Skip/Pause, Bad Generations, SRI Hash
# ---------------------------------------------------------------------------

def iso_week(ts: float) -> str:
    d = dt.datetime.fromtimestamp(ts, tz=dt.timezone.utc).date()
    iso = d.isocalendar()
    return f"{iso.year:04d}-W{iso.week:02d}"


def next_tuesday_iso_week(ts: float) -> str:
    """ISO week for the upcoming Tuesday slot.

    If called on or after Tuesday 10:00 UTC, targets *next* week's Tuesday.
    """
    now_dt = dt.datetime.fromtimestamp(ts, tz=dt.timezone.utc)
    wd = now_dt.weekday()  # Mon=0, Tue=1, ..., Sun=6
    if wd == 0:
        days_ahead = 1
    elif wd == 1:
        days_ahead = 0 if now_dt.hour < 10 else 7
    else:
        days_ahead = (8 - wd)
    target_date = now_dt.date() + dt.timedelta(days=days_ahead)
    iso = target_date.isocalendar()
    return f"{iso.year:04d}-W{iso.week:02d}"


def is_paused(pause_val: Optional[str]) -> bool:
    if pause_val is None:
        return False
    return pause_val.strip().lower() in ("1", "true", "yes")


def parse_skip_tokens(skip_val: Optional[str]) -> list[str]:
    if not skip_val:
        return []
    return [tok.strip() for tok in skip_val.split(",") if tok.strip()]


def is_host_skipped(
    skip_val: Optional[str],
    week: str,
    host: str,
    local_skip_content: Optional[str] = None,
) -> bool:
    tokens = parse_skip_tokens(skip_val)
    if local_skip_content:
        tokens.extend(parse_skip_tokens(local_skip_content.replace("\n", ",")))
    return (
        week in tokens
        or f"{week}:all" in tokens
        or f"{week}:{host}" in tokens
    )


def compute_sri_sha256(data: bytes) -> str:
    digest = hashlib.sha256(data).digest()
    return "sha256-" + base64.b64encode(digest).decode("ascii")


def sanitize_key(key: str) -> str:
    return SAFE_KEY_RE.sub("_", key).strip("_") or "alert"


def normalize_severity(severity: str) -> str:
    # Pigeon's /alert coerces anything outside info|warning|error to info!
    if severity in ("info", "warning", "error"):
        return severity
    if severity in ("critical", "fatal", "err"):
        return "error"
    return "warning"


def parse_failed_units(output: str) -> set[str]:
    units: set[str] = set()
    for line in output.splitlines():
        line = line.strip()
        if not line:
            continue
        first = line.split()[0]
        if first and first != "●":
            units.add(first)
        elif first == "●" and len(line.split()) > 1:
            units.add(line.split()[1])
    return units


def parse_moonlight_streaming(proc_udp: str, proc_udp6: str = "", port_hex: str = GAMEBOX_VIDEO_PORT_HEX) -> bool:
    pattern = re.compile(rf"^\s*[0-9]+:\s+[0-9A-Fa-f]+:{re.escape(port_hex)}\s", re.MULTILINE)
    return bool(pattern.search(proc_udp) or pattern.search(proc_udp6))


def first_reason_line(stdout: str, stderr: str, default: str = "no reason given") -> str:
    for text in (stderr, stdout):
        for line in text.splitlines():
            stripped = line.strip()
            if stripped:
                return stripped[:240]
    return default


def load_bad_generations(runner: Runner, path: str) -> list[str]:
    if not runner.exists(path):
        return []
    try:
        data = json.loads(runner.read_file(path))
        if isinstance(data, list):
            return [str(x) for x in data]
        if isinstance(data, dict) and isinstance(data.get("bad"), list):
            return [str(x) for x in data["bad"]]
    except (OSError, ValueError):
        pass
    return []


def record_bad_generation(runner: Runner, path: str, gen: str) -> None:
    gens = load_bad_generations(runner, path)
    if gen not in gens:
        gens.append(gen)
    runner.write_file_atomic(path, json.dumps(gens, indent=2) + "\n")


# ---------------------------------------------------------------------------
# AlertManager
# ---------------------------------------------------------------------------

class AlertManager:
    """Direct Pigeon /alert + Slack webhook fallback with local dedup & undelivered queue."""

    def __init__(self, cfg: Config, runner: Runner, clock: Clock, http: HttpClient):
        self.cfg = cfg
        self.runner = runner
        self.clock = clock
        self.http = http

    def _marker_path(self, key: str) -> str:
        return os.path.join(self.cfg.alerts_dir, sanitize_key(key))

    def _undelivered_path(self, key: str) -> str:
        return os.path.join(self.cfg.undelivered_dir, sanitize_key(key) + ".json")

    def _deliver(self, text: str, severity: str) -> bool:
        sev = normalize_severity(severity)
        formatted = f"{self.cfg.alert_prefix}[{self.cfg.local_host}] {text}"

        # 1. Primary: Pigeon /alert with Bearer token (must return HTTP 2xx)
        token = ""
        if self.runner.exists(self.cfg.pigeon_token_file):
            try:
                token = self.runner.read_file(self.cfg.pigeon_token_file).strip()
            except OSError:
                token = ""
        if token:
            headers = {
                "Content-Type": "application/json",
                "Authorization": f"Bearer {token}",
            }
            try:
                status, _ = self.http.request(
                    "POST",
                    self.cfg.pigeon_url,
                    headers=headers,
                    json_body={"text": formatted, "severity": sev},
                    timeout=10.0,
                )
                if 200 <= status < 300:
                    return True
            except (OSError, TimeoutError, urllib.error.URLError):
                pass

        # 2. Fallback: direct Slack alarm webhook (must return HTTP 2xx)
        webhook_url = ""
        if self.runner.exists(self.cfg.slack_webhook_file):
            try:
                webhook_url = self.runner.read_file(self.cfg.slack_webhook_file).strip()
            except OSError:
                webhook_url = ""
        if webhook_url:
            try:
                status, _ = self.http.request(
                    "POST",
                    webhook_url,
                    headers={"Content-Type": "application/json"},
                    json_body={"text": formatted},
                    timeout=10.0,
                )
                if 200 <= status < 300:
                    return True
            except (OSError, TimeoutError, urllib.error.URLError):
                pass

        return False

    def send(self, key: str, text: str, severity: str = "warning") -> bool:
        sev = normalize_severity(severity)
        # Prefixed (test) alerts exercise the real delivery path without
        # touching production dedup markers or the undelivered retry queue.
        if self.cfg.alert_prefix:
            ok = self._deliver(text, sev)
            print(f"[alert-prefix] key={key} delivered={ok}")
            return ok

        marker = self._marker_path(key)
        if self.runner.exists(marker):
            return True

        if self._deliver(text, sev):
            self.runner.write_file_atomic(
                marker,
                json.dumps({"key": key, "severity": sev, "ts": int(self.clock.now())}) + "\n",
            )
            self.runner.remove(self._undelivered_path(key))
            return True

        self.runner.write_file_atomic(
            self._undelivered_path(key),
            json.dumps(
                {
                    "key": key,
                    "text": text,
                    "severity": sev,
                    "ts": int(self.clock.now()),
                },
                indent=2,
            )
            + "\n",
        )
        return False

    def retry_undelivered(self) -> tuple[int, int]:
        if self.cfg.alert_prefix:
            return 0, 0
        delivered = 0
        remaining = 0
        for name in self.runner.listdir(self.cfg.undelivered_dir):
            if not name.endswith(".json"):
                continue
            path = os.path.join(self.cfg.undelivered_dir, name)
            try:
                payload = json.loads(self.runner.read_file(path))
            except (OSError, ValueError):
                remaining += 1
                continue
            key = str(payload.get("key") or name[:-5])
            text = str(payload.get("text") or "")
            sev = normalize_severity(str(payload.get("severity") or "warning"))
            marker = self._marker_path(key)
            if self.runner.exists(marker):
                self.runner.remove(path)
                delivered += 1
                continue
            if self._deliver(text, sev):
                self.runner.write_file_atomic(
                    marker,
                    json.dumps({"key": key, "severity": sev, "ts": int(self.clock.now())}) + "\n",
                )
                self.runner.remove(path)
                delivered += 1
            else:
                remaining += 1
        return delivered, remaining


# ---------------------------------------------------------------------------
# GitHubVarStore
# ---------------------------------------------------------------------------

def _is_not_found(res: RunResult) -> bool:
    combined = (res.stderr + "\n" + res.stdout).lower()
    return "http 404" in combined or "404" in combined and "not found" in combined


class GitHubVarStore:
    def __init__(self, cfg: Config, runner: Runner, clock: Clock):
        self.cfg = cfg
        self.runner = runner
        self.clock = clock

    def get_token(self) -> str:
        tok = self.runner.get_env("GH_TOKEN") or self.runner.get_env("GITHUB_TOKEN") or ""
        if tok.strip():
            return tok.strip()
        if self.runner.exists(self.cfg.gh_token_file):
            try:
                return self.runner.read_file(self.cfg.gh_token_file).strip()
            except OSError:
                pass
        return ""

    def _gh_env(self) -> dict[str, str]:
        tok = self.get_token()
        return {"GH_TOKEN": tok} if tok else {}

    def get_var(self, name: str) -> Optional[str]:
        res = self.runner.run(
            ["gh", "api", f"repos/{self.cfg.repo}/actions/variables/{name}"],
            env=self._gh_env(),
            timeout=30.0,
        )
        if res.rc != 0:
            if _is_not_found(res):
                return None
            raise GitHubApiError(f"gh api GET variable {name} failed (rc={res.rc}): {res.stderr.strip()}")
        try:
            data = json.loads(res.stdout)
        except ValueError as exc:
            raise GitHubApiError(f"Invalid JSON for variable {name}: {exc}") from exc
        if not isinstance(data, dict) or "value" not in data:
            raise GitHubApiError(f"Unexpected payload for variable {name}: {res.stdout[:200]}")
        return str(data["value"])

    def set_var(self, name: str, value: str) -> None:
        payload = json.dumps({"name": name, "value": value}).encode("utf-8")
        res = self.runner.run(
            [
                "gh",
                "api",
                "-X",
                "PATCH",
                f"repos/{self.cfg.repo}/actions/variables/{name}",
                "--input",
                "-",
            ],
            env=self._gh_env(),
            input_bytes=payload,
            timeout=30.0,
        )
        if res.rc == 0:
            return
        if not _is_not_found(res):
            raise GitHubApiError(f"gh api PATCH variable {name} failed (rc={res.rc}): {res.stderr.strip()}")
        # Variable does not exist yet: create it with POST
        res_create = self.runner.run(
            [
                "gh",
                "api",
                "-X",
                "POST",
                f"repos/{self.cfg.repo}/actions/variables",
                "--input",
                "-",
            ],
            env=self._gh_env(),
            input_bytes=payload,
            timeout=30.0,
        )
        if res_create.rc != 0:
            raise GitHubApiError(
                f"gh api POST variable {name} failed (rc={res_create.rc}): {res_create.stderr.strip()}"
            )

    def get_json_var(self, name: str) -> Optional[dict[str, Any]]:
        raw = self.get_var(name)
        if raw is None or not raw.strip():
            return None
        try:
            obj = json.loads(raw)
        except ValueError as exc:
            raise GitHubApiError(f"Variable {name} is not valid JSON: {exc}") from exc
        if not isinstance(obj, dict):
            raise GitHubApiError(f"Variable {name} expected JSON object, got {type(obj).__name__}")
        return obj

    def set_json_var(self, name: str, obj: dict[str, Any]) -> None:
        self.set_var(name, json.dumps(obj, separators=(",", ":")))

    def get_main_sha(self) -> str:
        res = self.runner.run(
            ["gh", "api", f"repos/{self.cfg.repo}/commits/main", "--jq", ".sha"],
            env=self._gh_env(),
            timeout=30.0,
        )
        if res.rc != 0:
            raise GitHubApiError(f"Failed to resolve main SHA (rc={res.rc}): {res.stderr.strip()}")
        sha = res.stdout.strip()
        if not HEX_SHA_RE.match(sha):
            raise GitHubApiError(f"Invalid main SHA returned: {sha!r}")
        return sha

    def find_open_flake_lock_pr(self) -> Optional[dict[str, Any]]:
        res = self.runner.run(
            [
                "gh",
                "pr",
                "list",
                "--repo",
                self.cfg.repo,
                "--head",
                "auto/update-flake-lock",
                "--state",
                "open",
                "--json",
                "number,url",
            ],
            env=self._gh_env(),
            timeout=30.0,
        )
        if res.rc != 0:
            raise GitHubApiError(f"gh pr list failed (rc={res.rc}): {res.stderr.strip()}")
        try:
            prs = json.loads(res.stdout)
        except ValueError as exc:
            raise GitHubApiError(f"Invalid JSON from gh pr list: {exc}") from exc
        if isinstance(prs, list) and prs:
            return prs[0]
        return None

    def list_in_progress_runs(self, repo: str) -> list[dict[str, Any]]:
        res = self.runner.run(
            ["gh", "api", f"repos/{repo}/actions/runs?status=in_progress&per_page=100"],
            env=self._gh_env(),
            timeout=30.0,
        )
        if res.rc != 0:
            raise GitHubApiError(f"list_in_progress_runs({repo}) failed: {res.stderr.strip()}")
        try:
            data = json.loads(res.stdout)
        except ValueError as exc:
            raise GitHubApiError(f"Invalid JSON for runs({repo}): {exc}") from exc
        runs = data.get("workflow_runs", []) if isinstance(data, dict) else []
        return runs if isinstance(runs, list) else []

    def get_run_status(self, repo: str, run_id: int) -> dict[str, Any]:
        res = self.runner.run(
            ["gh", "api", f"repos/{repo}/actions/runs/{run_id}"],
            env=self._gh_env(),
            timeout=30.0,
        )
        if res.rc != 0:
            raise GitHubApiError(f"get_run_status({repo}, {run_id}) failed: {res.stderr.strip()}")
        try:
            data = json.loads(res.stdout)
        except ValueError as exc:
            raise GitHubApiError(f"Invalid JSON for run {run_id}: {exc}") from exc
        if not isinstance(data, dict):
            raise GitHubApiError(f"Expected dict for run {run_id}")
        return data

    def rerun_run(self, repo: str, run_id: int, failed_only: bool) -> None:
        endpoint = "rerun-failed-jobs" if failed_only else "rerun"
        res = self.runner.run(
            ["gh", "api", "-X", "POST", f"repos/{repo}/actions/runs/{run_id}/{endpoint}"],
            env=self._gh_env(),
            timeout=30.0,
        )
        if res.rc != 0:
            raise GitHubApiError(f"rerun_run({repo}, {run_id}) failed: {res.stderr.strip()}")

    def write_host_state(
        self,
        host: str,
        week: str,
        status: str,
        *,
        rev: str = "",
        prev_gen: str = "",
        target_gen: str = "",
        booted_gen: str = "",
        reason: str = "",
        preserve_last_ok: bool = True,
    ) -> dict[str, Any]:
        var_name = HOST_VARS[host]
        now = int(self.clock.now())
        last_ok_ts: Optional[int] = None
        first_seen_ts: int = now
        if preserve_last_ok:
            prev = self.get_json_var(var_name)
            if prev:
                if isinstance(prev.get("last_ok_ts"), (int, float)):
                    last_ok_ts = int(prev["last_ok_ts"])
                if isinstance(prev.get("first_seen_ts"), (int, float)):
                    first_seen_ts = int(prev["first_seen_ts"])
                elif isinstance(prev.get("ts"), (int, float)):
                    first_seen_ts = int(prev["ts"])
        if status in ("ok", "noop"):
            last_ok_ts = now
        state: dict[str, Any] = {
            "week": week,
            "host": host,
            "status": status,
            "rev": rev,
            "prev_gen": prev_gen,
            "target_gen": target_gen,
            "booted_gen": booted_gen,
            "ts": now,
            "first_seen_ts": first_seen_ts,
            "last_ok_ts": last_ok_ts,
            "reason": reason,
        }
        self.set_json_var(var_name, state)
        return state


# ---------------------------------------------------------------------------
# Orchestrator
# ---------------------------------------------------------------------------

class WeeklyReboot:
    def __init__(
        self,
        cfg: Config,
        runner: Runner,
        clock: Clock,
        http: HttpClient,
        store: Optional[GitHubVarStore] = None,
        alerts: Optional[AlertManager] = None,
    ):
        self.cfg = cfg
        self.runner = runner
        self.clock = clock
        self.http = http
        self.store = store or GitHubVarStore(cfg, runner, clock)
        self.alerts = alerts or AlertManager(cfg, runner, clock, http)

    # -- Local helpers -------------------------------------------------------

    def _local_skip_content(self) -> Optional[str]:
        if not self.runner.exists(self.cfg.skip_week_file):
            return None
        try:
            return self.runner.read_file(self.cfg.skip_week_file)
        except OSError:
            return None

    def _is_skipped(self, week: str, host: str) -> tuple[bool, str]:
        pause_val = self.store.get_var(VAR_PAUSE)
        if is_paused(pause_val):
            return True, "paused"
        skip_val = self.store.get_var(VAR_SKIP)
        if is_host_skipped(skip_val, week, host, self._local_skip_content()):
            return True, "skipped"
        return False, ""

    def _ssh_cmd(self, remote_argv: list[str], input_bytes: Optional[bytes] = None, timeout: float = 120.0) -> RunResult:
        # Deliberately pass minimal env without GH_TOKEN/GITHUB_TOKEN!
        # Run as dev so root-owned weekly-reboot uses dev's ~/.ssh config,
        # known_hosts, and id_mldsa44_ed25519_gamebox key.
        # Use shlex.join so remote SSH preserves argument boundaries verbatim.
        return self.runner.run(
            [
                "runuser",
                "-u",
                "dev",
                "--",
                "ssh",
                "-o",
                "BatchMode=yes",
                "-o",
                "ConnectTimeout=15",
                self.cfg.gamebox_ssh_host,
                shlex.join(remote_argv),
            ],
            input_bytes=input_bytes,
            timeout=timeout,
        )

    def _read_boot_id(self, host: str) -> str:
        if host == "gamebox":
            res = self._ssh_cmd(["cat", self.cfg.boot_id_path], timeout=20.0)
            return res.stdout.strip() if res.rc == 0 else ""
        if self.runner.exists(self.cfg.boot_id_path):
            return self.runner.read_file(self.cfg.boot_id_path).strip()
        return ""

    def _read_link_target(self, host: str, path: str) -> str:
        if host == "gamebox":
            res = self._ssh_cmd(["readlink", "-f", path], timeout=20.0)
            return res.stdout.strip() if res.rc == 0 else ""
        return self.runner.realpath(path) if self.runner.exists(path) else ""

    def _read_failed_units(self, host: str) -> set[str]:
        cmd = ["systemctl", "--failed", "--plain", "--no-legend"]
        res = self._ssh_cmd(cmd, timeout=20.0) if host == "gamebox" else self.runner.run(cmd, timeout=20.0)
        return parse_failed_units(res.stdout) if res.rc == 0 else set()

    def _read_dev_failed_user_units(self, host: str = "local") -> set[str]:
        if host == "gamebox":
            res = self._ssh_cmd(
                [
                    "env",
                    "XDG_RUNTIME_DIR=/run/user/1000",
                    "systemctl",
                    "--user",
                    "--failed",
                    "--plain",
                    "--no-legend",
                ],
                timeout=20.0,
            )
            return parse_failed_units(res.stdout) if res.rc == 0 else set()
        res = self.runner.run(
            [
                "runuser",
                "-u",
                "dev",
                "--",
                "env",
                "XDG_RUNTIME_DIR=/run/user/1000",
                "systemctl",
                "--user",
                "--failed",
                "--plain",
                "--no-legend",
            ],
            timeout=20.0,
        )
        return parse_failed_units(res.stdout) if res.rc == 0 else set()

    def _unit_active(self, host: str, unit: str) -> bool:
        cmd = ["systemctl", "is-active", "--quiet", unit]
        res = self._ssh_cmd(cmd, timeout=15.0) if host == "gamebox" else self.runner.run(cmd, timeout=15.0)
        return res.rc == 0

    def _unit_active_state(self, host: str, unit: str) -> str:
        cmd = ["systemctl", "show", "-p", "ActiveState", "--value", unit]
        res = self._ssh_cmd(cmd, timeout=15.0) if host == "gamebox" else self.runner.run(cmd, timeout=15.0)
        if res.rc != 0:
            return "unknown"
        return res.stdout.strip() or "unknown"

    def _user_unit_active(self, host: str, user: str, unit: str) -> bool:
        uid = "1000" if user == "dev" else "1001"
        cmd = [
            "runuser",
            "-u",
            user,
            "--",
            "env",
            f"XDG_RUNTIME_DIR=/run/user/{uid}",
            "systemctl",
            "--user",
            "is-active",
            "--quiet",
            unit,
        ]
        res = self._ssh_cmd(["sudo", *cmd], timeout=15.0) if host == "gamebox" else self.runner.run(cmd, timeout=15.0)
        return res.rc == 0

    def _http_ok(self, url: str, expect_substring: Optional[str] = None, timeout: float = 5.0) -> bool:
        try:
            status, body = self.http.request("GET", url, timeout=timeout)
        except (OSError, TimeoutError, urllib.error.URLError):
            return False
        if not (200 <= status < 300):
            return False
        if expect_substring is not None and expect_substring not in body:
            return False
        return True

    def _docker_info_ok(self) -> bool:
        res = self.runner.run(["docker", "info"], timeout=15.0)
        return res.rc == 0

    def _running_docker_containers(self) -> list[str]:
        res = self.runner.run(["docker", "ps", "--format", "{{.Names}}"], timeout=15.0)
        if res.rc != 0:
            return []
        return [
            line.strip()
            for line in res.stdout.splitlines()
            if line.strip() and line.strip() != "lgtm-mono"
        ]

    def _dev_user_unit_cmd(self, *args: str) -> list[str]:
        return [
            "runuser",
            "-u",
            "dev",
            "--",
            "env",
            "XDG_RUNTIME_DIR=/run/user/1000",
            *args,
        ]

    def _dev_user_unit_result(self, unit: str) -> str:
        res = self.runner.run(
            self._dev_user_unit_cmd("systemctl", "--user", "show", "-p", "Result", "--value", unit),
            timeout=15.0,
        )
        return res.stdout.strip() if res.rc == 0 else ""

    def _dev_user_unit_reset_failed(self, unit: str) -> None:
        self.runner.run(
            self._dev_user_unit_cmd("systemctl", "--user", "reset-failed", unit),
            timeout=15.0,
        )

    def _call_devbox_host_reboot(self, action: str, runtime_max: str = "20min") -> RunResult:
        unit = f"em-host-reboot-{action}"
        # Omit --collect so `systemctl --user show -p Result` can inspect
        # whether a non-zero exit was timeout/signal/oom-kill/watchdog vs exit-code.
        # Clear any leftover state before starting and reset-failed after inspecting.
        self.runner.run(
            self._dev_user_unit_cmd("systemctl", "--user", "stop", unit),
            timeout=15.0,
        )
        self._dev_user_unit_reset_failed(unit)
        return self.runner.run(
            self._dev_user_unit_cmd(
                "systemd-run",
                "--user",
                "--wait",
                "--pipe",
                "--quiet",
                f"--unit={unit}",
                "-p",
                f"RuntimeMaxSec={runtime_max}",
                "-p",
                "MemoryMax=4G",
                "-p",
                "MemorySwapMax=0",
                "--expand-environment=no",
                self.cfg.em_host_reboot_bin,
                action,
            ),
            timeout=1500.0 if action == "pre" else 660.0,
        )

    def _wait_for_devbox_podcasts(self, max_wait_s: int = DRAIN_WAIT_S, soft_deadline: Optional[float] = None) -> bool:
        deadline = self.clock.now() + max_wait_s
        if soft_deadline is not None:
            deadline = min(deadline, soft_deadline)
        while True:
            active = [
                u for u in DEVBOX_PODCAST_UNITS
                if self._unit_active_state("devbox", u) not in ("inactive", "failed")
            ]
            if not active:
                return True
            if self.clock.now() >= deadline:
                return False
            self.clock.sleep(15)

    def _remove_target_artifacts(self, host: str) -> None:
        link_path = self.cfg.target_link_for(host)
        meta_path = self.cfg.target_meta_for(host)
        if host == "gamebox":
            home_link_path = self.cfg.target_home_link_for(host)
            self._ssh_cmd(["sudo", "rm", "-f", link_path, home_link_path], timeout=15.0)
        else:
            self.runner.remove(link_path)
        self.runner.remove(meta_path)

    def _read_valid_target_gen(self, host: str, week: str, rev: str) -> str:
        if not rev:
            return ""
        link_path = self.cfg.target_link_for(host)
        meta_path = self.cfg.target_meta_for(host)
        if not self.runner.exists(meta_path):
            return ""
        try:
            meta = json.loads(self.runner.read_file(meta_path))
        except (OSError, ValueError):
            return ""
        if not isinstance(meta, dict):
            return ""
        if meta.get("week") != week or meta.get("rev") != rev:
            return ""
        expected_path = str(meta.get("path") or "")
        if not expected_path:
            return ""
        actual_path = self._read_link_target(host, link_path)
        if not actual_path or actual_path != expected_path:
            return ""
        return actual_path

    def _read_valid_gamebox_home_gen(self, week: str, rev: str) -> str:
        if not rev:
            return ""
        home_link_path = self.cfg.target_home_link_for("gamebox")
        meta_path = self.cfg.target_meta_for("gamebox")
        if not self.runner.exists(meta_path):
            return ""
        try:
            meta = json.loads(self.runner.read_file(meta_path))
        except (OSError, ValueError):
            return ""
        if not isinstance(meta, dict):
            return ""
        if meta.get("week") != week or meta.get("rev") != rev:
            return ""
        expected_home = str(meta.get("home_path") or "")
        if not expected_home:
            return ""
        actual_home = self._read_link_target("gamebox", home_link_path)
        if not actual_home or actual_home != expected_home:
            return ""
        return actual_home

    def _activate_gamebox_home(self, week: str, home_gen: str) -> bool:
        """Activate a pre-built home-manager generation on gamebox as dev."""
        if not home_gen:
            return True
        res = self._ssh_cmd(
            [
                "env",
                "XDG_RUNTIME_DIR=/run/user/1000",
                "DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus",
                f"{home_gen}/activate",
            ],
            timeout=300.0,
        )
        if res.rc != 0:
            self.alerts.send(
                f"{week}-gamebox-home_activate_failed",
                f"gamebox home-manager activate failed for {home_gen} (rc={res.rc}): "
                f"{first_reason_line(res.stdout, res.stderr)}",
                severity="warning",
            )
            return False
        return True

    def _sync_gamebox_goose_link(self, week: str) -> bool:
        """Point gamebox /var/lib/goose/current at /etc/goose/pinned when safe.

        No-ops if already synced, respects a human rollback (previous == pinned),
        and takes an online sqlite3 backup of sessions.db before flipping.
        """
        st_res = self._ssh_cmd(
            ["sudo", "/run/current-system/sw/bin/goose-link", "status"],
            timeout=30.0,
        )
        if st_res.rc != 0:
            self.alerts.send(
                f"{week}-gamebox-goose_link_failed",
                f"gamebox goose-link status failed (rc={st_res.rc}): "
                f"{first_reason_line(st_res.stdout, st_res.stderr)}",
                severity="warning",
            )
            return False
        status: dict[str, str] = {}
        for line in st_res.stdout.splitlines():
            if "=" in line:
                k, v = line.split("=", 1)
                status[k.strip()] = v.strip()
        cur = status.get("current", "")
        prev = status.get("previous", "")
        pinned = status.get("pinned", "")
        if status.get("pinned_is_current") == "yes" or (cur and cur == pinned):
            return True
        if prev and pinned and prev == pinned:
            self.alerts.send(
                f"{week}-gamebox-goose_link_skipped_rollback",
                f"gamebox goose-link skipped: pinned ({pinned}) matches previous (human rollback in effect)",
                severity="warning",
            )
            return False

        sessions_db = "/home/dev/.local/share/goose/sessions/sessions.db"
        has_db = self._ssh_cmd(["test", "-f", sessions_db], timeout=15.0)
        if has_db.rc == 0:
            backup_path = os.path.join(
                self.cfg.state_dir,
                "snapshots",
                f"sessions.db.pre-goose-{week}.bak",
            )
            bak_res = self._ssh_cmd(
                [
                    "/run/current-system/sw/bin/sqlite3",
                    sessions_db,
                    f".backup {backup_path}",
                ],
                timeout=120.0,
            )
            if bak_res.rc != 0:
                self.alerts.send(
                    f"{week}-gamebox-goose_db_backup_failed",
                    f"gamebox sessions.db backup failed before goose-link flip (rc={bak_res.rc}): "
                    f"{first_reason_line(bak_res.stdout, bak_res.stderr)}; skipping flip",
                    severity="warning",
                )
                return False

        res = self._ssh_cmd(["sudo", "/run/current-system/sw/bin/goose-link", "pinned"], timeout=30.0)
        if res.rc != 0:
            self.alerts.send(
                f"{week}-gamebox-goose_link_failed",
                f"gamebox goose-link pinned failed (rc={res.rc}): "
                f"{first_reason_line(res.stdout, res.stderr)}",
                severity="warning",
            )
            return False
        return True

    def _write_host_state_with_retry(
        self,
        host: str,
        week: str,
        status: str,
        *,
        rev: str = "",
        prev_gen: str = "",
        target_gen: str = "",
        booted_gen: str = "",
        reason: str = "",
        backoffs: tuple[float, ...] = OK_STATE_RETRY_BACKOFFS,
    ) -> bool:
        attempts = len(backoffs) + 1
        last_exc: Optional[Exception] = None
        for i in range(attempts):
            try:
                self.store.write_host_state(
                    host,
                    week,
                    status,
                    rev=rev,
                    prev_gen=prev_gen,
                    target_gen=target_gen,
                    booted_gen=booted_gen,
                    reason=reason,
                )
                return True
            except GitHubApiError as exc:
                last_exc = exc
                if i < len(backoffs):
                    self.clock.sleep(backoffs[i])
        self.alerts.send(
            f"{week}-{host}-{status}_state_write_failed",
            f"{host} came back healthy, but failed to update {HOST_VARS[host]} to {status} "
            f"after {attempts} attempts (peer may page): {last_exc}",
            severity="error",
        )
        return False

    def _merge_goose_snapshot(self, host: str, week: str, goose_snap_path: str, reboot_ts: int) -> None:
        if not goose_snap_path:
            return
        if host == "gamebox":
            if self._ssh_cmd(["test", "-f", goose_snap_path], timeout=15.0).rc != 0:
                return
            res = self._ssh_cmd(
                [
                    "/run/current-system/sw/bin/turn-cut-notice",
                    "merge-snapshot",
                    "--snapshot",
                    goose_snap_path,
                    "--at",
                    str(reboot_ts),
                ],
                timeout=60.0,
            )
        else:
            if not self.runner.exists(goose_snap_path):
                return
            res = self.runner.run(
                [
                    "runuser",
                    "-u",
                    "dev",
                    "--",
                    "turn-cut-notice",
                    "merge-snapshot",
                    "--snapshot",
                    goose_snap_path,
                    "--at",
                    str(reboot_ts),
                ],
                timeout=60.0,
            )
        if res.rc != 0:
            self.alerts.send(
                f"{week}-{host}-merge_snapshot_failed",
                f"{host} turn-cut-notice merge-snapshot failed (rc={res.rc}): "
                f"{first_reason_line(res.stdout, res.stderr)}",
                severity="warning",
            )

    def _check_staleness(
        self,
        now: float,
        week: str,
        states: Optional[dict[str, Optional[dict[str, Any]]]] = None,
    ) -> dict[str, Optional[dict[str, Any]]]:
        if states is None:
            states = {}
            for h in HOSTS:
                states[h] = self.store.get_json_var(HOST_VARS[h])
        for h in HOSTS:
            st = states.get(h)
            if not st:
                continue
            if st.get("status") == "skipped_unwired":
                continue
            last_ok = st.get("last_ok_ts")
            if isinstance(last_ok, (int, float)):
                age = now - float(last_ok)
                if age > STALENESS_LIMIT_S:
                    days = int(age / 86400)
                    self.alerts.send(
                        f"{week}-{h}-stale_15d",
                        f"{h} has not had a successful weekly reboot/noop in {days} days (last_ok_ts={int(last_ok)})",
                        severity="warning",
                    )
            else:
                first_seen = st.get("first_seen_ts")
                if not isinstance(first_seen, (int, float)):
                    first_seen = st.get("ts")
                if isinstance(first_seen, (int, float)):
                    age = now - float(first_seen)
                    if age > STALENESS_LIMIT_S:
                        days = int(age / 86400)
                        self.alerts.send(
                            f"{week}-{h}-stale_15d",
                            f"{h} has never recorded a successful weekly reboot/noop "
                            f"(last_ok_ts missing, first seen {days} days ago)",
                            severity="warning",
                        )
                else:
                    self.alerts.send(
                        f"{week}-{h}-stale_15d",
                        f"{h} has no last_ok_ts or first_seen_ts recorded in {HOST_VARS[h]}",
                        severity="warning",
                    )
        return states

    def _seed_gamebox_cfp_assets(self, rev: str) -> None:
        """Download x86_64 cfp-shaper assets locally on devbox and stream bytes to gamebox.

        Then the same for every private source tree (passthru.privateTrees:
        the unpacked repos behind ask-question and teamclaude). Never forwards
        GH_TOKEN over SSH.
        """
        eval_res = self.runner.run(
            [
                "nix",
                "eval",
                "--json",
                f"github:{self.cfg.repo}/{rev}#packages.x86_64-linux.cfp-shaper.passthru.privateSources",
            ],
            timeout=180.0,
        )
        if eval_res.rc != 0:
            raise RebootError(f"Failed to eval gamebox privateSources: {eval_res.stderr.strip()}")
        sources = json.loads(eval_res.stdout)
        gh_env = self.store._gh_env()
        for src in sources:
            name = src["name"]
            url = src["url"]
            want_hash = src["outputHash"]
            want_path = src["storePath"]
            check_res = self._ssh_cmd(["nix", "path-info", want_path], timeout=30.0)
            if check_res.rc == 0:
                self._pin_gamebox_root(name, want_path)
                continue
            dl = self.runner.run(
                ["gh", "api", url, "-H", "Accept: application/octet-stream"],
                env=gh_env,
                timeout=300.0,
                binary_stdout=True,
            )
            if dl.rc != 0:
                raise RebootError(f"Failed to download {name} on devbox: {dl.stderr.strip()}")
            got_hash = compute_sri_sha256(dl.stdout_bytes)
            if got_hash != want_hash:
                raise RebootError(f"Hash mismatch for {name}: want {want_hash}, got {got_hash}")
            remote_tmp = f"/tmp/cfp-seed-{name}"
            put_res = self._ssh_cmd(
                ["sh", "-c", f"cat > {shlex.quote(remote_tmp)}"],
                input_bytes=dl.stdout_bytes,
                timeout=300.0,
            )
            if put_res.rc != 0:
                raise RebootError(f"Failed to copy {name} to gamebox: {put_res.stderr.strip()}")
            add_res = self._ssh_cmd(
                [
                    "sudo",
                    "sh",
                    "-c",
                    f"got=$(nix store add --mode flat --name {shlex.quote(name)} {shlex.quote(remote_tmp)}) && "
                    f"rm -f {shlex.quote(remote_tmp)} && printf '%s\\n' \"$got\"",
                ],
                timeout=120.0,
            )
            if add_res.rc != 0:
                raise RebootError(f"Failed to add {name} to gamebox store: {add_res.stderr.strip()}")
            got_path = add_res.stdout.strip().splitlines()[-1] if add_res.stdout.strip() else ""
            if got_path != want_path:
                raise RebootError(f"gamebox store path mismatch for {name}: want {want_path}, got {got_path}")
            self._pin_gamebox_root(name, want_path)

        self._seed_gamebox_private_trees(rev, gh_env)

        # Sync gamebox.yaml from workstation-secrets if present and changed
        local_gb_secret = os.path.join(self.cfg.secrets_repo, "gamebox.yaml")
        if self.runner.exists(local_gb_secret):
            data = self.runner.read_bytes(local_gb_secret)
            local_sha = hashlib.sha256(data).hexdigest()
            remote_sha_res = self._ssh_cmd(
                ["sudo", "sha256sum", "/var/lib/workstation-secrets/gamebox.yaml"],
                timeout=20.0,
            )
            remote_sha = remote_sha_res.stdout.strip().split()[0] if remote_sha_res.rc == 0 and remote_sha_res.stdout.strip() else ""
            if remote_sha != local_sha:
                self._ssh_cmd(
                    [
                        "sudo",
                        "sh",
                        "-c",
                        "mkdir -p /var/lib/workstation-secrets && umask 077 && cat > /var/lib/workstation-secrets/gamebox.yaml",
                    ],
                    input_bytes=data,
                    timeout=30.0,
                )

    def _pin_gamebox_root(self, name: str, store_path: str) -> bool:
        """Pin `store_path` on gamebox with a GC root; a failed pin is alerted.

        A path that is valid but unrooted can be collected before the build
        that needs it, so a pin that did not take is worth a warning. It does
        not stop the reboot (the path is still valid right now).
        """
        res = self._ssh_cmd(
            [
                "sudo",
                "sh",
                "-c",
                "mkdir -p /var/lib/weekly-reboot/cfp-prefetch && "
                f"nix-store --add-root {shlex.quote('/var/lib/weekly-reboot/cfp-prefetch/' + name)} --realise {shlex.quote(store_path)} >/dev/null",
            ],
            timeout=60.0,
        )
        if res.rc == 0:
            return True
        detail = res.stderr.strip()
        print(f"weekly-reboot: could not pin {name} ({store_path}) on gamebox: {detail}", file=sys.stderr)
        self.alerts.send(
            f"{iso_week(self.clock.now())}-gamebox-pin-{name}",
            f"weekly-reboot could not pin {name} ({store_path}) with a GC root on gamebox; "
            f"a GC before the switch could collect it: {detail}",
            severity="warning",
        )
        return False

    def _seed_gamebox_private_trees(self, rev: str, gh_env: dict[str, str]) -> None:
        """Seed the unpacked source trees of private repos into gamebox's store.

        The tarball is downloaded on devbox with devbox's token and only the
        bytes cross ssh; gamebox unpacks it and `nix store add --mode nar
        --name source` lands on the path fetchFromGitHub's output hash names.
        A flake at `rev` that predates `privateTrees` has nothing to seed; any
        other eval failure is an error.

        A tree is used only by gamebox's home-manager closure, not by the
        system it boots into, so a failure seeding one is a warning and the
        fleet reboot goes on (unlike the flat assets, which the system build
        needs). A tree that stays unseeded fails gamebox's next home-manager
        switch loudly instead.
        """
        eval_res = self.runner.run(
            [
                "nix",
                "eval",
                "--json",
                f"github:{self.cfg.repo}/{rev}#packages.x86_64-linux.cfp-shaper.passthru",
                "--apply",
                "p: if p ? privateTrees then p.privateTrees else null",
            ],
            timeout=180.0,
        )
        if eval_res.rc != 0:
            raise RebootError(f"Failed to eval gamebox privateTrees: {eval_res.stderr.strip()}")
        trees = json.loads(eval_res.stdout)
        if trees is None:
            return
        for tree in trees:
            try:
                self._seed_gamebox_tree(tree, gh_env)
            except RebootError as exc:
                name = tree["name"]
                print(f"weekly-reboot: seeding source tree {name} on gamebox failed: {exc}", file=sys.stderr)
                self.alerts.send(
                    f"{iso_week(self.clock.now())}-gamebox-tree-{name}",
                    f"weekly-reboot could not seed source tree {name} on gamebox ({exc}); "
                    "continuing the reboot. gamebox's next home-manager switch cannot build "
                    "what uses this tree until it is seeded: run cfp-prefetch there with a token in the environment, or let the next weekly pre-build retry.",
                    severity="warning",
                )

    def _seed_gamebox_tree(self, tree: dict[str, Any], gh_env: dict[str, str]) -> None:
        name = tree["name"]
        want_path = tree["storePath"]
        tarball = f"repos/{tree['owner']}/{tree['repo']}/tarball/{tree['rev']}"
        check_res = self._ssh_cmd(["nix", "path-info", want_path], timeout=30.0)
        if check_res.rc == 0:
            self._pin_gamebox_root(name, want_path)
            return
        dl = self.runner.run(
            ["gh", "api", tarball],
            env=gh_env,
            timeout=300.0,
            binary_stdout=True,
        )
        if dl.rc != 0:
            raise RebootError(f"Failed to download source tree {name} on devbox: {dl.stderr.strip()}")
        remote_tmp = f"/tmp/cfp-tree-{name}.tar.gz"
        put_res = self._ssh_cmd(
            ["sh", "-c", f"cat > {shlex.quote(remote_tmp)}"],
            input_bytes=dl.stdout_bytes,
            timeout=300.0,
        )
        if put_res.rc != 0:
            raise RebootError(f"Failed to copy source tree {name} to gamebox: {put_res.stderr.strip()}")
        add_res = self._ssh_cmd(
            [
                "sudo",
                "sh",
                "-c",
                f"set -e; d=$(mktemp -d); trap 'rm -rf \"$d\" {shlex.quote(remote_tmp)}' EXIT; "
                f"tar xzf {shlex.quote(remote_tmp)} -C \"$d\" --strip-components=1 --no-same-owner; "
                'nix store add --mode nar --name source "$d"',
            ],
            timeout=300.0,
        )
        if add_res.rc != 0:
            raise RebootError(f"Failed to add source tree {name} to gamebox store: {add_res.stderr.strip()}")
        got_path = add_res.stdout.strip().splitlines()[-1] if add_res.stdout.strip() else ""
        if got_path != want_path:
            raise RebootError(f"gamebox store path mismatch for source tree {name}: want {want_path}, got {got_path}")
        self._pin_gamebox_root(name, want_path)

    # -- Subcommand: pre-pin -------------------------------------------------

    def cmd_pre_pin(self) -> int:
        self.alerts.retry_undelivered()
        now = self.clock.now()
        week = iso_week(now)
        try:
            pause_val = self.store.get_var(VAR_PAUSE)
            if is_paused(pause_val):
                return 0
            skip_val = self.store.get_var(VAR_SKIP)
            if all(is_host_skipped(skip_val, week, h) for h in HOSTS):
                return 0
            sha = self.store.get_main_sha()
            self.store.set_json_var(VAR_TARGET, {"week": week, "rev": sha, "ts": int(now)})
            open_pr = self.store.find_open_flake_lock_pr()
        except GitHubApiError as exc:
            self.alerts.send(
                f"{week}-pre-pin-github_api_error",
                f"weekly-reboot pre-pin failed (GitHub API error): {exc}",
                severity="error",
            )
            return 1

        if open_pr:
            num = open_pr.get("number", "?")
            url = open_pr.get("url", "")
            self.alerts.send(
                f"{week}-flake-lock-open",
                f"Monday's auto/update-flake-lock PR #{num} has not merged yet — "
                f"weekly reboot is proceeding against current origin/main ({sha[:12]}). {url}".strip(),
                severity="warning",
            )
        return 0

    # -- Subcommand: pre-build -----------------------------------------------

    def cmd_pre_build(self, host: str) -> int:
        self.alerts.retry_undelivered()
        week = iso_week(self.clock.now())
        try:
            skipped, _ = self._is_skipped(week, host)
            if skipped:
                return 0
            target_obj = self.store.get_json_var(VAR_TARGET)
        except GitHubApiError as exc:
            self.alerts.send(
                f"{week}-{host}-pre-build-github_api_error",
                f"weekly-reboot pre-build for {host} failed (GitHub API error): {exc}",
                severity="error",
            )
            return 1

        if not target_obj or target_obj.get("week") != week or not HEX_SHA_RE.match(str(target_obj.get("rev", ""))):
            msg = f"WEEKLY_REBOOT_TARGET missing or stale for {week} (got {target_obj})"
            try:
                self.store.write_host_state(host, week, "failed", reason="missing_target")
            except GitHubApiError:
                pass
            self.alerts.send(f"{week}-{host}-missing_target", msg, severity="error")
            return 1

        rev = str(target_obj["rev"])
        try:
            built_gen = self._build_target(host, rev, week)
        except RebootError as exc:
            try:
                self.store.write_host_state(host, week, "failed", rev=rev, reason="pre_build_failed")
            except GitHubApiError:
                pass
            self.alerts.send(
                f"{week}-{host}-pre_build_failed",
                f"weekly-reboot pre-build failed for {host} at {rev[:12]}: {exc}",
                severity="error",
            )
            return 1

        bad_gens = load_bad_generations(self.runner, self.cfg.bad_gens_file)
        if built_gen in bad_gens:
            try:
                self.store.write_host_state(
                    host,
                    week,
                    "failed",
                    rev=rev,
                    target_gen=built_gen,
                    reason="known_bad_generation",
                )
            except GitHubApiError:
                pass
            self.alerts.send(
                f"{week}-{host}-known_bad_generation",
                f"Refusing to reboot {host} into known bad generation {built_gen}",
                severity="error",
            )
            return 1

        return 0

    def _build_target(self, host: str, rev: str, week: str) -> str:
        link_path = self.cfg.target_link_for(host)
        meta_path = self.cfg.target_meta_for(host)
        # Clear any prior GC root and sidecar before building so a failed
        # pre-build never leaves last week's closure behind.
        self._remove_target_artifacts(host)

        # Pull /var/lib/workstation-secrets if present
        if self.runner.exists(self.cfg.secrets_repo):
            pull = self.runner.run(
                ["runuser", "-u", "dev", "--", "git", "-C", self.cfg.secrets_repo, "pull", "--ff-only"],
                timeout=60.0,
            )
            if pull.rc != 0:
                raise RebootError(f"git pull secrets failed: {pull.stderr.strip()}")

        if host == "gamebox":
            self._seed_gamebox_cfp_assets(rev)
            eval_drv = self.runner.run(
                [
                    "nix",
                    "eval",
                    "--raw",
                    "--option",
                    "always-allow-substitutes",
                    "true",
                    f"github:{self.cfg.repo}/{rev}#nixosConfigurations.gamebox.config.system.build.toplevel.drvPath",
                ],
                timeout=600.0,
            )
            if eval_drv.rc != 0:
                raise RebootError(f"nix eval gamebox drv failed: {eval_drv.stderr.strip()}")
            drv_path = eval_drv.stdout.strip()
            copy_res = self.runner.run(
                [
                    "runuser",
                    "-u",
                    "dev",
                    "--",
                    "nix",
                    "copy",
                    "--derivation",
                    "--to",
                    f"ssh://{self.cfg.gamebox_ssh_host}",
                    drv_path,
                ],
                timeout=300.0,
            )
            if copy_res.rc != 0:
                raise RebootError(f"nix copy gamebox drv failed: {copy_res.stderr.strip()}")
            build_res = self._ssh_cmd(
                [
                    "sudo",
                    "nix-store",
                    "-r",
                    "--add-root",
                    link_path,
                    drv_path,
                ],
                timeout=1800.0,
            )
            if build_res.rc != 0:
                raise RebootError(f"gamebox remote build failed: {build_res.stderr.strip()}")
            target_gen = self._read_link_target("gamebox", link_path)
            if not target_gen:
                raise RebootError("gamebox target symlink empty after build")

            # Write system meta immediately so an HM timeout or overlap never
            # loses the built system generation; home_path is filled in below
            # if the optional home-manager pre-build succeeds.
            self.runner.write_file_atomic(
                meta_path,
                json.dumps(
                    {"week": week, "rev": rev, "path": target_gen, "home_path": ""},
                    indent=2,
                )
                + "\n",
            )

            # Also pre-build gamebox's standalone home-manager activationPackage
            # (gamebox has no pull-workstation timer, so weekly-reboot activates it).
            # Failures here are non-fatal warnings so a private-tree or HM issue
            # never cancels gamebox's system reboot or gates the fleet.
            home_link_path = self.cfg.target_home_link_for("gamebox")
            home_gen = ""
            hm_err = ""
            eval_hm = self.runner.run(
                [
                    "nix",
                    "eval",
                    "--raw",
                    "--option",
                    "always-allow-substitutes",
                    "true",
                    f"github:{self.cfg.repo}/{rev}#homeConfigurations.gamebox.activationPackage.drvPath",
                ],
                timeout=600.0,
            )
            if eval_hm.rc != 0:
                hm_err = f"nix eval gamebox home drv failed: {eval_hm.stderr.strip()}"
            else:
                hm_drv = eval_hm.stdout.strip()
                copy_hm = self.runner.run(
                    [
                        "runuser",
                        "-u",
                        "dev",
                        "--",
                        "nix",
                        "copy",
                        "--derivation",
                        "--to",
                        f"ssh://{self.cfg.gamebox_ssh_host}",
                        hm_drv,
                    ],
                    timeout=300.0,
                )
                if copy_hm.rc != 0:
                    hm_err = f"nix copy gamebox home drv failed: {copy_hm.stderr.strip()}"
                else:
                    build_hm = self._ssh_cmd(
                        [
                            "sudo",
                            "nix-store",
                            "-r",
                            "--add-root",
                            home_link_path,
                            hm_drv,
                        ],
                        timeout=1800.0,
                    )
                    if build_hm.rc != 0:
                        hm_err = f"gamebox home remote build failed: {build_hm.stderr.strip()}"
                    else:
                        home_gen = self._read_link_target("gamebox", home_link_path)
                        if not home_gen:
                            hm_err = "gamebox home target symlink empty after build"

            if hm_err:
                self._ssh_cmd(["sudo", "rm", "-f", home_link_path], timeout=15.0)
                self.alerts.send(
                    f"{week}-gamebox-home_build_failed",
                    f"gamebox home-manager pre-build failed (continuing system reboot): {hm_err}",
                    severity="warning",
                )
            else:
                self.runner.write_file_atomic(
                    meta_path,
                    json.dumps(
                        {"week": week, "rev": rev, "path": target_gen, "home_path": home_gen},
                        indent=2,
                    )
                    + "\n",
                )
            return target_gen

        # cloudbox / devbox
        # Seed with the seeder FROM THE FLAKE BEING BUILT, not the installed
        # cfp-prefetch: the installed copy may predate this rev and not know
        # every private path it needs (e.g. the source trees). Building the
        # seeder itself needs no private source.
        pref = self.runner.run(
            [
                "runuser",
                "-u",
                "dev",
                "--",
                "nix",
                "run",
                f"github:{self.cfg.repo}/{rev}#cfp-prefetch",
                "--",
                "--flake",
                f"github:{self.cfg.repo}/{rev}",
            ],
            timeout=900.0,
        )
        if pref.rc != 0:
            raise RebootError(f"cfp-prefetch failed: {pref.stderr.strip()}")

        self.runner.makedirs(os.path.dirname(link_path))
        build_res = self.runner.run(
            [
                "nix",
                "build",
                "--out-link",
                link_path,
                f"github:{self.cfg.repo}/{rev}#nixosConfigurations.{host}.config.system.build.toplevel",
            ],
            timeout=1800.0,
        )
        if build_res.rc != 0:
            raise RebootError(f"nix build failed for {host}: {build_res.stderr.strip()}")
        target_gen = self.runner.realpath(link_path)
        self.runner.write_file_atomic(
            meta_path,
            json.dumps({"week": week, "rev": rev, "path": target_gen}, indent=2) + "\n",
        )
        return target_gen

    # -- Peer gate -----------------------------------------------------------

    def _check_peer_gate(
        self,
        host: str,
        week: str,
        dry_run: bool = False,
        soft_deadline: Optional[float] = None,
    ) -> tuple[bool, str, str, bool]:
        """Return (allowed, reason, alert_text, should_alert)."""
        if host == "gamebox":
            return True, "", "", False

        if host == "devbox":
            deadline = self.clock.now() + DEVBOX_GATE_WAIT_S
            if soft_deadline is not None:
                deadline = min(deadline, soft_deadline)
            while True:
                gb = self.store.get_json_var(HOST_VARS["gamebox"])
                if not gb or gb.get("week") != week:
                    return (
                        False,
                        "gamebox_missing",
                        f"gamebox WEEKLY_REBOOT_GAMEBOX missing for {week}; devbox skipped. "
                        + RECOVERY_HINTS["gamebox"],
                        True,
                    )
                st = str(gb.get("status", ""))
                if st in GAMEBOX_OK_STATUSES:
                    return True, "", "", False
                if st in IN_FLIGHT_STATUSES:
                    if dry_run:
                        return False, f"gamebox_{st}", f"gamebox is currently {st}", False
                    ts = float(gb.get("ts") or 0)
                    if st == "rebooting" and ts > 0 and (self.clock.now() - ts) > GAMEBOX_REBOOT_ALERT_S:
                        return (
                            False,
                            "gamebox_did_not_return",
                            f"gamebox stuck in rebooting > {GAMEBOX_REBOOT_ALERT_S // 60} min; devbox skipped. "
                            + RECOVERY_HINTS["gamebox"],
                            True,
                        )
                    if self.clock.now() >= deadline:
                        should_alert = st == "rebooting"
                        return (
                            False,
                            "gamebox_timeout",
                            f"gamebox stayed {st} past gate wait; devbox skipped. "
                            + RECOVERY_HINTS["gamebox"],
                            should_alert,
                        )
                    self.clock.sleep(POLL_GATE_INTERVAL_S)
                    continue
                return (
                    False,
                    f"gamebox_{st}",
                    f"gamebox ended with {st}; devbox skipped",
                    False,
                )

        # cloudbox gates on both gamebox and devbox
        deadline = self.clock.now() + CLOUDBOX_GATE_WAIT_S
        if soft_deadline is not None:
            deadline = min(deadline, soft_deadline)
        while True:
            gb = self.store.get_json_var(HOST_VARS["gamebox"])
            db = self.store.get_json_var(HOST_VARS["devbox"])

            if not gb or gb.get("week") != week:
                return (
                    False,
                    "gamebox_missing",
                    f"WEEKLY_REBOOT_GAMEBOX missing for {week}; cloudbox skipped. "
                    + RECOVERY_HINTS["gamebox"],
                    True,
                )
            if not db or db.get("week") != week:
                return (
                    False,
                    "devbox_missing",
                    f"WEEKLY_REBOOT_DEVBOX missing for {week}; cloudbox skipped. "
                    + RECOVERY_HINTS["devbox"],
                    True,
                )

            gb_st = str(gb.get("status", ""))
            db_st = str(db.get("status", ""))

            # Terminal failures block immediately
            if gb_st not in GAMEBOX_OK_STATUSES and gb_st not in IN_FLIGHT_STATUSES:
                return False, f"gamebox_{gb_st}", "", False
            if db_st not in DEVBOX_OK_STATUSES_FOR_CLOUDBOX and db_st not in IN_FLIGHT_STATUSES:
                return False, f"devbox_{db_st}", "", False

            gb_ok = gb_st in GAMEBOX_OK_STATUSES
            db_ok = db_st in DEVBOX_OK_STATUSES_FOR_CLOUDBOX
            if gb_ok and db_ok:
                return True, "", "", False

            if dry_run:
                return False, f"in_flight(gamebox={gb_st},devbox={db_st})", "", False

            # Age-based deadman when devbox is rebooting
            if db_st == "rebooting":
                db_ts = float(db.get("ts") or 0)
                if db_ts > 0 and (self.clock.now() - db_ts) > REBOOT_DEADMAN_S:
                    return (
                        False,
                        "devbox_did_not_return",
                        "devbox did not return from weekly reboot (>30 min); cloudbox skipped. "
                        + RECOVERY_HINTS["devbox"],
                        True,
                    )
                if soft_deadline is not None and self.clock.now() >= soft_deadline:
                    return (
                        False,
                        "devbox_reboot_soft_deadline",
                        "soft deadline reached while waiting for devbox reboot; cloudbox skipped. "
                        + RECOVERY_HINTS["devbox"],
                        True,
                    )
                self.clock.sleep(POLL_GATE_INTERVAL_S)
                continue

            if self.clock.now() >= deadline:
                if db_st in ("preparing", "switching"):
                    return (
                        False,
                        "devbox_late",
                        f"devbox still {db_st}; cloudbox skipped this week",
                        True,
                    )
                return (
                    False,
                    f"gamebox_{gb_st}_timeout",
                    f"gamebox still {gb_st}; cloudbox skipped this week",
                    True,
                )
            self.clock.sleep(POLL_GATE_INTERVAL_S)

    # -- Pre-flight checks ---------------------------------------------------

    def _preflight_issues(self, host: str, target_rev: str) -> list[str]:
        issues: list[str] = []
        min_gib = MIN_DISK_FREE_GIB[host]
        if host == "gamebox":
            df_res = self._ssh_cmd(["df", "-PB1", "/"], timeout=15.0)
            if df_res.rc == 0:
                lines = [ln for ln in df_res.stdout.splitlines() if ln.strip()]
                if len(lines) >= 2:
                    parts = lines[1].split()
                    if len(parts) >= 4 and parts[3].isdigit():
                        free_gib = int(parts[3]) / (1024 ** 3)
                        if free_gib < min_gib:
                            issues.append(f"disk free {free_gib:.1f} GiB < {min_gib} GiB")
            else:
                issues.append("failed to check gamebox disk space")
            return issues

        free_gib = self.runner.disk_free_bytes("/") / (1024 ** 3)
        if free_gib < min_gib:
            issues.append(f"disk free {free_gib:.1f} GiB < {min_gib} GiB")

        if self.runner.exists(self.cfg.goose_cutover_state):
            try:
                gc_state = json.loads(self.runner.read_file(self.cfg.goose_cutover_state))
                phase = str(gc_state.get("phase", ""))
                if phase in ("prepared", "deploying"):
                    issues.append(f"goose-cutover state phase is {phase!r}")
            except (OSError, ValueError) as exc:
                issues.append(f"unreadable goose-cutover state: {exc}")

        if self.runner.exists(self.cfg.workstation_root):
            log_res = self.runner.run(
                ["runuser", "-u", "dev", "--", "git", "-C", self.cfg.workstation_root, "log", "--oneline", "origin/main..HEAD"],
                timeout=15.0,
            )
            if log_res.rc != 0:
                err = first_reason_line(log_res.stdout, log_res.stderr, f"rc={log_res.rc}")
                issues.append(f"git log failed (rc={log_res.rc}): {err}")
            else:
                commits = [ln for ln in log_res.stdout.splitlines() if ln.strip()]
                if commits:
                    issues.append(f"{self.cfg.workstation_root} has {len(commits)} unpushed commit(s)")

        if self.runner.exists(self.cfg.hm_deploy_rev_file):
            hm_rev = self.runner.read_file(self.cfg.hm_deploy_rev_file).strip()
            if "-dirty" in hm_rev:
                issues.append(f"hm-deploy-rev is dirty ({hm_rev})")
            elif hm_rev and target_rev and self.runner.exists(self.cfg.workstation_root):
                anc = self.runner.run(
                    ["runuser", "-u", "dev", "--", "git", "-C", self.cfg.workstation_root, "merge-base", "--is-ancestor", hm_rev, "origin/main"],
                    timeout=15.0,
                )
                if anc.rc == 0:
                    pass
                elif anc.rc == 1:
                    issues.append(f"hm-deploy-rev {hm_rev[:12]} is not an ancestor of origin/main")
                else:
                    err = first_reason_line(anc.stdout, anc.stderr, f"rc={anc.rc}")
                    issues.append(f"git merge-base failed (rc={anc.rc}): {err}")

        return issues

    # -- Health checks -------------------------------------------------------

    def _read_gamebox_active_agent_units(self) -> set[str]:
        """Record which gamebox agent units are active before system switch."""
        active: set[str] = set()
        for u in ("cfp-shaper.service", "goose-serve.service", "pigeon-daemon.service"):
            if self._unit_active("gamebox", u):
                active.add(u)
        for u in ("honkd.service", "teamclaude.service"):
            if self._user_unit_active("gamebox", "dev", u):
                active.add(f"dev:{u}")
        return active

    def _check_switch_health(
        self,
        host: str,
        active_before: Optional[set[str]] = None,
    ) -> list[str]:
        issues: list[str] = []
        if host == "cloudbox":
            if not self._http_ok("http://127.0.0.1:8789/stats"):
                issues.append("claude-failover-proxy :8789/stats not 200")
            if not self.runner.tcp_listening("127.0.0.1", 3456):
                issues.append("teamclaude :3456 not listening")
            if not self._docker_info_ok():
                self.runner.run(["systemctl", "start", "docker.service"], timeout=30.0)
                if not self._docker_info_ok():
                    issues.append("docker info failed")
            if self._unit_active_state("cloudbox", "lgtm-mono.service") not in ("inactive", "failed"):
                issues.append("lgtm-mono.service restarted during switch (should stay held/inactive)")
        elif host == "devbox":
            if not self.runner.tcp_listening("127.0.0.1", 3457):
                issues.append("cfp-shaper :3457 not listening")
            if not self.runner.tcp_listening("127.0.0.1", 3456):
                issues.append("teamclaude :3456 not listening")
            if not self._docker_info_ok():
                self.runner.run(["systemctl", "start", "docker.service"], timeout=30.0)
                if not self._docker_info_ok():
                    issues.append("docker info failed")
        elif host == "gamebox":
            for u in ("sshd.service", "tailscaled.service"):
                if not self._unit_active("gamebox", u):
                    issues.append(f"{u} inactive")
            # For agent units, fail switch health only on an active->inactive
            # regression so an already-down unit never triggers a rollback that
            # cancels the reboot. Post-boot health enforces the full strict list.
            for u in ("cfp-shaper.service", "goose-serve.service", "pigeon-daemon.service"):
                if (active_before is None or u in active_before) and not self._unit_active("gamebox", u):
                    issues.append(f"{u} inactive")
            for u in ("honkd.service", "teamclaude.service"):
                key = f"dev:{u}"
                if (active_before is None or key in active_before) and not self._user_unit_active("gamebox", "dev", u):
                    issues.append(f"dev {u} inactive")
            lc_res = self._ssh_cmd(["cat", self.cfg.loader_conf_path], timeout=15.0)
            if lc_res.rc != 0:
                issues.append("cannot read loader.conf")
            else:
                text = lc_res.stdout
                if "preferred" not in text:
                    issues.append("loader.conf missing preferred")
                if not re.search(r"^default\s+nixos-", text, re.MULTILINE):
                    issues.append("loader.conf missing default nixos-*")
            ent_res = self._ssh_cmd(["ls", "-1", self.cfg.loader_entries_dir], timeout=15.0)
            if ent_res.rc != 0:
                issues.append("cannot list loader entries")
            else:
                entries = ent_res.stdout
                if "+3" not in entries:
                    issues.append("missing +3 boot-counting loader entry")
                if "last-booted" not in entries:
                    issues.append("missing [last-booted] loader entry")
        return issues

    def _wait_switch_health(
        self,
        host: str,
        soft_deadline: Optional[float] = None,
        active_before: Optional[set[str]] = None,
    ) -> list[str]:
        deadline = self.clock.now() + HEALTH_SWITCH_WAIT_S
        if soft_deadline is not None:
            deadline = min(deadline, soft_deadline)
        while True:
            issues = self._check_switch_health(host, active_before=active_before)
            if not issues:
                return []
            if self.clock.now() >= deadline:
                return issues
            self.clock.sleep(5)

    @staticmethod
    def _is_switch_lock_error(res: RunResult) -> bool:
        # switch-to-configuration-ng exits with errno EAGAIN (11) when it fails
        # to acquire /run/nixos/switch-to-configuration.lock. Do not match
        # output text: on rc 4, unit journal lines can mention "lock" and a
        # retry on an already-activated broken generation could return 0.
        return res.rc == 11

    def _run_switch_to_configuration(
        self,
        host: str,
        gen_path: str,
        *,
        soft_deadline: Optional[float] = None,
        max_wait: float = SWITCH_LOCK_MAX_WAIT,
    ) -> RunResult:
        """Run `switch-to-configuration switch`, retrying a briefly held lock.

        switch-to-configuration-ng exits 11 ("Could not acquire lock") when
        another switch (e.g. em-ci-pending-restart or a concurrent rebuild)
        holds /run/nixos/switch-to-configuration.lock. Retrying up to
        `max_wait` seconds (also bounded by `soft_deadline` on forward switch)
        absorbs transient contention without abandoning the weekly reboot.
        """
        argv = [f"{gen_path}/bin/switch-to-configuration", "switch"]
        lock_deadline = self.clock.now() + max_wait
        if soft_deadline is not None:
            lock_deadline = min(lock_deadline, soft_deadline)
        last = RunResult(rc=1, stdout="", stderr="")
        while True:
            if host == "gamebox":
                last = self._ssh_cmd(["sudo", *argv], timeout=600.0)
            else:
                last = self.runner.run(argv, timeout=600.0)
            if last.rc == 0 or not self._is_switch_lock_error(last):
                return last
            if self.clock.now() + SWITCH_LOCK_RETRY_DELAY >= lock_deadline:
                return last
            self.clock.sleep(SWITCH_LOCK_RETRY_DELAY)

    def _verify_switched_gen(self, host: str, expected_gen: str) -> tuple[bool, str, str]:
        """Verify both the system profile and /run/current-system point to expected_gen."""
        profile_gen = self._read_link_target(host, self.cfg.system_profile_path)
        running_gen = self._read_link_target(host, self.cfg.current_system_path)
        return (profile_gen == expected_gen and running_gen == expected_gen, profile_gen, running_gen)

    def _check_post_boot_health(self, host: str, baseline_failed: set[str]) -> list[str]:
        issues: list[str] = []
        new_failed = sorted(self._read_failed_units(host) - baseline_failed)
        if new_failed:
            issues.append(f"new failed system unit(s): {', '.join(new_failed)}")

        user_failed = sorted(self._read_dev_failed_user_units(host))
        if user_failed:
            issues.append(f"failed dev user unit(s): {', '.join(user_failed)}")

        if host == "cloudbox":
            if not self._http_ok("http://127.0.0.1:8789/stats"):
                issues.append("claude-failover-proxy :8789/stats not 200")
            if not self.runner.tcp_listening("127.0.0.1", 3456):
                issues.append("teamclaude :3456 not listening")
            if not self._unit_active("cloudbox", "docker.service"):
                issues.append("docker.service inactive")
            if not self._unit_active("cloudbox", "lgtm-mono.service"):
                issues.append("lgtm-mono.service inactive")
            if not self._http_ok("http://127.0.0.1:8080/actuator/health", expect_substring="UP"):
                issues.append("aigateway :8080/actuator/health not UP")
            if not self._http_ok("http://127.0.0.1:3000/api/health"):
                issues.append("grafana :3000/api/health not 200")
            for u in (
                "goose-serve.service",
                "pigeon-daemon.service",
                "container@em-ci-1.service",
                "container@em-ci-2.service",
                "container@em-ci-3.service",
                "container@em-ci-4.service",
                "container@pci-cfp.service",
                "container@pci-eap.service",
                "container@pci-eap2.service",
            ):
                if not self._unit_active("cloudbox", u):
                    issues.append(f"{u} inactive")

        elif host == "devbox":
            if not self.runner.tcp_listening("127.0.0.1", 3457):
                issues.append("cfp-shaper :3457 not listening")
            if not self.runner.tcp_listening("127.0.0.1", 3456):
                issues.append("teamclaude :3456 not listening")
            if not self._unit_active("devbox", "docker.service"):
                issues.append("docker.service inactive")
            running_docker = set(self._running_docker_containers())
            for c in PERSISTENT_DOCKER_CONTAINERS["devbox"]:
                if c not in running_docker:
                    issues.append(f"container {c} not running")
            for u in (
                "goose-serve.service",
                "pigeon-daemon.service",
                "em-ci-failover.timer",
                "em-ci-pending-restart.timer",
                "container@em-ci-1.service",
                "container@em-ci-2.service",
                "container@em-ci-3.service",
            ):
                if not self._unit_active("devbox", u):
                    issues.append(f"{u} inactive")

        elif host == "gamebox":
            for u in (
                "sshd.service",
                "tailscaled.service",
                "NetworkManager.service",
                "display-manager.service",
                "cfp-shaper.service",
                "goose-serve.service",
                "pigeon-daemon.service",
                "container@em-ci-1.service",
                "container@em-ci-2.service",
                "container@em-ci-3.service",
                "systemd-bless-boot.service",
            ):
                if not self._unit_active("gamebox", u):
                    issues.append(f"{u} inactive")
            if not self._user_unit_active("gamebox", "gamer", "sunshine.service"):
                issues.append("gamer sunshine.service inactive")
            for u in ("honkd.service", "teamclaude.service"):
                if not self._user_unit_active("gamebox", "dev", u):
                    issues.append(f"dev {u} inactive")
            if self._ssh_cmd(["nvidia-smi"], timeout=15.0).rc != 0:
                issues.append("nvidia-smi failed")
            if self._ssh_cmd(["pgrep", "-f", "bin/plasmashell"], timeout=10.0).rc != 0:
                issues.append("plasmashell not running")
            if self._ssh_cmd(["pgrep", "-f", "bin/kwin_wayland"], timeout=10.0).rc != 0:
                issues.append("kwin_wayland not running")
            wd = self._ssh_cmd(["systemctl", "show", "-p", "RuntimeWatchdogUSec", "--value"], timeout=10.0)
            if wd.rc != 0 or "5min" not in wd.stdout:
                issues.append(f"RuntimeWatchdogUSec not 5min (got {wd.stdout.strip()!r})")
            booted = self._read_link_target("gamebox", self.cfg.booted_system_path)
            last_booted = self._read_link_target("gamebox", "/nix/var/nix/profiles/system-profiles/last-booted")
            if not last_booted or last_booted != booted:
                issues.append(f"last-booted ({last_booted}) != booted ({booted})")

        return issues

    def _wait_post_boot_health(self, host: str, baseline_failed: set[str]) -> list[str]:
        deadline = self.clock.now() + HEALTH_BOOT_WAIT_S
        while True:
            issues = self._check_post_boot_health(host, baseline_failed)
            if not issues:
                return []
            if self.clock.now() >= deadline:
                return issues
            self.clock.sleep(10)

    # -- Inventory & Reconcile -----------------------------------------------

    def _capture_inventory(self, host: str) -> dict[str, Any]:
        inv: dict[str, Any] = {
            "host": host,
            "ts": int(self.clock.now()),
            "running_docker_containers": [],
            "persistent_docker_running": [],
            "runner_worker_active": False,
            "in_progress_ci_runs": [],
        }
        if host in ("cloudbox", "devbox"):
            running = self._running_docker_containers()
            inv["running_docker_containers"] = running
            persistent = set(PERSISTENT_DOCKER_CONTAINERS[host])
            inv["persistent_docker_running"] = [c for c in running if c in persistent]
            rw = self.runner.run(["pgrep", "-f", "Runner.Worker"], timeout=10.0)
            inv["runner_worker_active"] = rw.rc == 0
        else:
            who_res = self._ssh_cmd(["who"], timeout=10.0)
            inv["who"] = who_res.stdout.strip() if who_res.rc == 0 else ""
            rw = self._ssh_cmd(["pgrep", "-f", "Runner.Worker"], timeout=10.0)
            inv["runner_worker_active"] = rw.rc == 0
            udp_res = self._ssh_cmd(["cat", "/proc/net/udp"], timeout=10.0)
            udp6_res = self._ssh_cmd(["cat", "/proc/net/udp6"], timeout=10.0)
            inv["moonlight_streaming"] = parse_moonlight_streaming(
                udp_res.stdout if udp_res.rc == 0 else "",
                udp6_res.stdout if udp6_res.rc == 0 else "",
            )
            game_res = self._ssh_cmd(["pgrep", "-u", "gamer", "-f", GAMEBOX_GAME_PATTERN], timeout=10.0)
            inv["game_running"] = game_res.rc == 0

        runs: list[dict[str, Any]] = []
        for repo in CI_REPOS_BY_HOST[host]:
            try:
                for run in self.store.list_in_progress_runs(repo):
                    if isinstance(run.get("id"), int):
                        runs.append({"repo": repo, "run_id": run["id"]})
            except GitHubApiError:
                pass
        inv["in_progress_ci_runs"] = runs
        return inv

    def _reconcile_docker(self, host: str, inventory: dict[str, Any]) -> None:
        expected = [
            c
            for c in inventory.get("persistent_docker_running", [])
            if c in PERSISTENT_DOCKER_CONTAINERS[host]
        ]
        if not expected:
            return
        deadline = self.clock.now() + DOCKER_RECONCILE_WAIT_S
        missing = list(expected)
        while missing:
            running = set(self._running_docker_containers())
            missing = [c for c in expected if c not in running]
            if not missing or self.clock.now() >= deadline:
                break
            self.clock.sleep(10)
        for c in missing:
            self.runner.run(["docker", "start", c], timeout=30.0)

    def _reconcile_ci_runs(self, inventory: dict[str, Any]) -> None:
        for entry in inventory.get("in_progress_ci_runs", []):
            repo = entry.get("repo")
            run_id = entry.get("run_id")
            if not repo or not isinstance(run_id, int):
                continue
            try:
                info = self.store.get_run_status(repo, run_id)
                status = str(info.get("status", ""))
                conclusion = str(info.get("conclusion") or "")
                if status == "completed" and conclusion in ("failure", "cancelled"):
                    self.store.rerun_run(repo, run_id, failed_only=(conclusion == "failure"))
            except GitHubApiError:
                pass

    # -- Subcommand: run -----------------------------------------------------

    def cmd_run(self, host: str, dry_run: bool = False, em_hook_enabled: bool = False) -> int:
        self.alerts.retry_undelivered()
        now = self.clock.now()
        week = iso_week(now)
        soft_deadline = now + self.cfg.soft_deadline_s
        link_path = self.cfg.target_link_for(host)
        pending_file = self.cfg.pending_file_for(host)

        # 1. Mark preparing immediately (unless dry-run)
        if not dry_run:
            try:
                self.store.write_host_state(host, week, "preparing")
            except GitHubApiError as exc:
                self.alerts.send(
                    f"{week}-{host}-github_api_error",
                    f"weekly-reboot {host} aborting (GitHub API error): {exc}",
                    severity="error",
                )
                return 1

        # 2. Check PAUSE / SKIP
        try:
            skipped, skip_reason = self._is_skipped(week, host)
        except GitHubApiError as exc:
            self.alerts.send(
                f"{week}-{host}-github_api_error",
                f"weekly-reboot {host} aborting (GitHub API error reading PAUSE/SKIP): {exc}",
                severity="error",
            )
            return 1
        if skipped:
            if dry_run:
                print(f"[dry-run] {host} {week}: would skip ({skip_reason})")
                return 0
            try:
                self.store.write_host_state(host, week, "skipped_manual", reason=skip_reason)
            except GitHubApiError:
                pass
            return 0

        # 3. Peer gate (always before locks)
        try:
            allowed, gate_reason, gate_alert, should_alert = self._check_peer_gate(
                host, week, dry_run=dry_run, soft_deadline=soft_deadline
            )
        except GitHubApiError as exc:
            self.alerts.send(
                f"{week}-{host}-github_api_error",
                f"weekly-reboot {host} peer gate failed (GitHub API error): {exc}",
                severity="error",
            )
            return 1
        if not allowed:
            if dry_run:
                print(f"[dry-run] {host} {week}: peer gate blocked ({gate_reason})")
            else:
                try:
                    self.store.write_host_state(host, week, "skipped_gate", reason=gate_reason)
                except GitHubApiError:
                    pass
                if should_alert and gate_alert:
                    self.alerts.send(f"{week}-{host}-{gate_reason}", gate_alert, severity="error")
                return 0

        # Also check 15-day staleness from cloudbox (mirrors devbox's watch-peer)
        if host == "cloudbox" and not dry_run:
            try:
                self._check_staleness(self.clock.now(), week)
            except GitHubApiError:
                pass

        # 4. Resolve target gen (must have matching WEEKLY_REBOOT_TARGET for this week)
        try:
            target_obj = self.store.get_json_var(VAR_TARGET)
        except GitHubApiError as exc:
            if not dry_run:
                self.alerts.send(
                    f"{week}-{host}-github_api_error",
                    f"weekly-reboot {host} failed reading WEEKLY_REBOOT_TARGET: {exc}",
                    severity="error",
                )
            return 1
        rev = str(target_obj.get("rev", "")) if target_obj and target_obj.get("week") == week else ""

        if not rev and not dry_run:
            try:
                self.store.write_host_state(host, week, "failed", reason="missing_target")
            except GitHubApiError:
                pass
            self.alerts.send(
                f"{week}-{host}-missing_target",
                f"weekly-reboot {host} has no WEEKLY_REBOOT_TARGET for {week}",
                severity="error",
            )
            return 1

        target_gen = self._read_valid_target_gen(host, week, rev) if rev else ""
        if not target_gen and not dry_run:
            try:
                target_gen = self._build_target(host, rev, week)
            except RebootError as exc:
                try:
                    self.store.write_host_state(host, week, "failed", rev=rev, reason="build_failed")
                except GitHubApiError:
                    pass
                self.alerts.send(
                    f"{week}-{host}-build_failed",
                    f"weekly-reboot {host} build failed: {exc}",
                    severity="error",
                )
                return 1

        # Refuse known bad generation
        if target_gen and target_gen in load_bad_generations(self.runner, self.cfg.bad_gens_file):
            if dry_run:
                print(f"[dry-run] {host} {week}: target {target_gen} is in bad-generations.json (would refuse)")
                return 0
            try:
                self.store.write_host_state(
                    host,
                    week,
                    "failed",
                    rev=rev,
                    target_gen=target_gen,
                    reason="known_bad_generation",
                )
            except GitHubApiError:
                pass
            self.alerts.send(
                f"{week}-{host}-known_bad_generation",
                f"Refusing to reboot {host} into known bad generation {target_gen}",
                severity="error",
            )
            return 1

        booted_gen = self._read_link_target(host, self.cfg.booted_system_path)
        current_gen = self._read_link_target(host, self.cfg.current_system_path)
        target_home_gen = self._read_valid_gamebox_home_gen(week, rev) if (host == "gamebox" and rev) else ""

        # 5. Noop check
        if target_gen and target_gen == booted_gen == current_gen:
            if dry_run:
                print(f"[dry-run] {host} {week}: noop (target == booted == current == {target_gen})")
                return 0
            # gamebox has no pull-workstation timer: still apply an updated
            # home-manager generation on a system-noop week without rebooting.
            if host == "gamebox" and target_home_gen:
                cur_home = self._read_link_target("gamebox", "/home/dev/.local/state/nix/profiles/home-manager")
                if target_home_gen != cur_home:
                    self._activate_gamebox_home(week, target_home_gen)
            self._remove_target_artifacts(host)
            try:
                self.store.write_host_state(
                    host,
                    week,
                    "noop",
                    rev=rev,
                    prev_gen=current_gen,
                    target_gen=target_gen,
                    booted_gen=booted_gen,
                )
            except GitHubApiError:
                pass
            return 0

        # 6. Pre-flight checks
        pf_issues = self._preflight_issues(host, rev)
        if dry_run:
            inv = self._capture_inventory(host)
            em_bin_exec = self.runner.is_executable(self.cfg.em_host_reboot_bin)
            devbox_unwired = host == "devbox" and (not em_hook_enabled or not em_bin_exec)
            if not (allowed and not pf_issues and target_gen):
                dry_action = "blocked"
            elif devbox_unwired:
                dry_action = "skipped_unwired"
            else:
                dry_action = "switch_and_reboot"
            summary = {
                "host": host,
                "week": week,
                "rev": rev,
                "target_link": link_path,
                "target_gen": target_gen,
                "booted_gen": booted_gen,
                "current_gen": current_gen,
                "peer_gate_allowed": allowed,
                "peer_gate_reason": gate_reason,
                "preflight_issues": pf_issues,
                "em_hook_enabled": em_hook_enabled,
                "em_host_reboot_executable": em_bin_exec,
                "inventory": inv,
                "action": dry_action,
            }
            if host == "gamebox":
                summary["target_home_gen"] = target_home_gen
            print(json.dumps(summary, indent=2))
            return 0

        if pf_issues:
            reason = "; ".join(pf_issues)
            try:
                self.store.write_host_state(
                    host,
                    week,
                    "failed",
                    rev=rev,
                    prev_gen=current_gen,
                    target_gen=target_gen,
                    reason=f"preflight_failed: {reason}",
                )
            except GitHubApiError:
                pass
            self.alerts.send(
                f"{week}-{host}-preflight_failed",
                f"weekly-reboot {host} aborted (pre-flight): {reason}",
                severity="error",
            )
            return 1

        # 7–12. Single try/except BaseException/finally unwind block covering
        # locks, pre-switch prep, switch, pending write, and reboot launch.
        reset_lh = None
        pull_lh = None
        cutover_lh = None
        lgtm_held = False
        pre_hook_ran = False
        profile_switched = False
        reboot_launched = False
        unwound = False
        wrote_terminal_state = False
        pending_written = False
        pending: Optional[dict[str, Any]] = None
        inventory: dict[str, Any] = {}

        def do_unwind() -> None:
            nonlocal unwound
            if unwound:
                return
            unwound = True
            self._abort_unwind(host, lgtm_held, pre_hook_ran, week)

        try:
            # 7. Acquire concurrency locks (cloudbox/devbox)
            if host in ("cloudbox", "devbox"):
                try:
                    # Both /tmp/reset-workspace.lock and pull-workstation.lock are dev-owned;
                    # hold them via runuser -u dev -- flock to avoid fs.protected_regular EACCES.
                    reset_lh = self.runner.hold_dev_lock(self.cfg.reset_lock)
                    pull_lh = self.runner.hold_dev_lock(self.cfg.pull_lock)
                    cutover_lh = self.runner.flock_acquire(self.cfg.cutover_lock, exclusive=True, nonblocking=True)
                except (BlockingIOError, OSError) as exc:
                    try:
                        self.store.write_host_state(host, week, "failed", rev=rev, reason="lock_busy")
                    except GitHubApiError:
                        pass
                    wrote_terminal_state = True
                    self.alerts.send(
                        f"{week}-{host}-lock_busy",
                        f"weekly-reboot {host} aborted (lock busy): {exc}",
                        severity="warning",
                    )
                    return 1

            # 8. Host-specific pre-switch prep
            if host == "devbox":
                if not em_hook_enabled or not self.runner.is_executable(self.cfg.em_host_reboot_bin):
                    try:
                        self.store.write_host_state(
                            host,
                            week,
                            "skipped_unwired",
                            rev=rev,
                            reason="em_host_reboot_unwired",
                        )
                    except GitHubApiError:
                        pass
                    wrote_terminal_state = True
                    # Non-week-scoped dedup key: alert Jonathan ONCE until enabled!
                    self.alerts.send(
                        "devbox-skipped_unwired",
                        "devbox weekly reboot is skipped_unwired until eternal-machinery bin/host-reboot "
                        "is installed and --em-hook-enabled is set. cloudbox is not blocked.",
                        severity="warning",
                    )
                    return 0

                if not self._wait_for_devbox_podcasts(soft_deadline=soft_deadline):
                    try:
                        self.store.write_host_state(host, week, "failed", rev=rev, reason="podcast_timeout")
                    except GitHubApiError:
                        pass
                    wrote_terminal_state = True
                    self.alerts.send(
                        f"{week}-devbox-podcast_timeout",
                        "devbox podcast jobs (fp-digest/the-rundown/sync-sources) still active after 15 min",
                        severity="warning",
                    )
                    return 1

                pre_hook_ran = True
                pre_res = self._call_devbox_host_reboot("pre", runtime_max="20min")
                if pre_res.rc != 0:
                    pre_reason = first_reason_line(pre_res.stdout, pre_res.stderr, f"rc={pre_res.rc}")
                    unit_result = self._dev_user_unit_result("em-host-reboot-pre")
                    self._dev_user_unit_reset_failed("em-host-reboot-pre")
                    # Unconditional immediate post after every failed/timed-out pre!
                    post_res = self._call_devbox_host_reboot("post", runtime_max="10min")
                    self._dev_user_unit_reset_failed("em-host-reboot-post")
                    pre_hook_ran = False
                    if post_res.rc != 0:
                        self.alerts.send(
                            f"{week}-devbox-host_reboot_post_failed",
                            f"devbox bin/host-reboot post failed after pre failure (rc={post_res.rc}): "
                            f"{first_reason_line(post_res.stdout, post_res.stderr)}",
                            severity="error",
                        )
                    timed_out = (
                        unit_result in ("timeout", "signal", "oom-kill", "watchdog")
                        or (unit_result == "" and pre_res.rc in (124, 137, 143))
                    )
                    if timed_out:
                        try:
                            self.store.write_host_state(
                                host,
                                week,
                                "failed",
                                rev=rev,
                                reason=f"host_reboot_pre_timeout: {pre_reason}",
                            )
                        except GitHubApiError:
                            pass
                        wrote_terminal_state = True
                        self.alerts.send(
                            f"{week}-devbox-host_reboot_pre_timeout",
                            f"devbox bin/host-reboot pre timed out/killed "
                            f"(result={unit_result or 'unknown'}, rc={pre_res.rc}): {pre_reason}",
                            severity="error",
                        )
                        return 1
                    try:
                        self.store.write_host_state(
                            host,
                            week,
                            "skipped_game_stack",
                            rev=rev,
                            reason=pre_reason,
                        )
                    except GitHubApiError:
                        pass
                    wrote_terminal_state = True
                    self.alerts.send(
                        f"{week}-devbox-skipped_game_stack",
                        f"devbox weekly reboot skipped by bin/host-reboot pre: {pre_reason}",
                        severity="warning",
                    )
                    return 0

            elif host == "cloudbox":
                # Write /run hold flag BEFORE stopping so ConditionPathExists blocks
                # restarts during drain, switch, and docker restart. Clears on reboot.
                self.runner.write_file_atomic(self.cfg.lgtm_hold_file, f"{week}\n")
                lgtm_held = True
                self.runner.run(["systemctl", "stop", "--no-block", "lgtm-mono.service"], timeout=15.0)
                drain_deadline = min(self.clock.now() + DRAIN_WAIT_S, soft_deadline)
                while self._unit_active_state("cloudbox", "lgtm-mono.service") not in ("inactive", "failed"):
                    if self.clock.now() >= drain_deadline:
                        do_unwind()
                        try:
                            self.store.write_host_state(host, week, "failed", rev=rev, reason="lgtm_drain_timeout")
                        except GitHubApiError:
                            pass
                        wrote_terminal_state = True
                        self.alerts.send(
                            f"{week}-cloudbox-lgtm_drain_timeout",
                            "lgtm-mono.service failed to drain within 15 min; restarted and aborted reboot",
                            severity="error",
                        )
                        return 1
                    self.clock.sleep(10)

            # Check soft deadline before mutating system profile
            if self.clock.now() >= soft_deadline:
                raise RebootError("soft deadline reached before switch")

            # 9. Record baseline failed units & mark switching
            baseline_failed = sorted(self._read_failed_units(host))
            try:
                self.store.write_host_state(
                    host,
                    week,
                    "switching",
                    rev=rev,
                    prev_gen=current_gen,
                    target_gen=target_gen,
                )
            except GitHubApiError as exc:
                do_unwind()
                wrote_terminal_state = True
                self.alerts.send(
                    f"{week}-{host}-github_api_error",
                    f"weekly-reboot {host} aborted before switch (GitHub API error): {exc}",
                    severity="error",
                )
                return 1

            # 10. Switch + 90s critical health check + auto-rollback
            gamebox_active_before = self._read_gamebox_active_agent_units() if host == "gamebox" else None
            profile_switched = True
            if host == "gamebox":
                set_res = self._ssh_cmd(
                    ["sudo", "nix-env", "-p", self.cfg.system_profile_path, "--set", target_gen],
                    timeout=60.0,
                )
            else:
                set_res = self.runner.run(
                    ["nix-env", "-p", self.cfg.system_profile_path, "--set", target_gen],
                    timeout=60.0,
                )
            sw_res = (
                self._run_switch_to_configuration(host, target_gen, soft_deadline=soft_deadline)
                if set_res.rc == 0
                else set_res
            )

            if sw_res.rc == 0:
                sw_ok, sw_prof, sw_curr = self._verify_switched_gen(host, target_gen)
                if not sw_ok:
                    health_issues = [
                        f"post-switch readback mismatch: profile={sw_prof or '<empty>'}, "
                        f"current={sw_curr or '<empty>'}, want={target_gen}"
                    ]
                else:
                    health_issues = self._wait_switch_health(
                        host,
                        soft_deadline=soft_deadline,
                        active_before=gamebox_active_before,
                    )
            else:
                health_issues = [
                    f"switch-to-configuration rc={sw_res.rc}: {first_reason_line(sw_res.stdout, sw_res.stderr)}"
                ]

            if sw_res.rc != 0 or health_issues:
                # Auto-rollback to PREV_GEN (or restore profile to live /run/current-system
                # if the forward switch never acquired the lock, since nothing was
                # activated and the bootloader was not touched).
                forward_never_locked = set_res.rc == 0 and self._is_switch_lock_error(sw_res)
                if forward_never_locked:
                    rb_target = self._read_link_target(host, self.cfg.current_system_path) or current_gen
                    if host == "gamebox":
                        rb_set = self._ssh_cmd(
                            ["sudo", "nix-env", "-p", self.cfg.system_profile_path, "--set", rb_target],
                            timeout=60.0,
                        )
                    else:
                        rb_set = self.runner.run(
                            ["nix-env", "-p", self.cfg.system_profile_path, "--set", rb_target],
                            timeout=60.0,
                        )
                    rb_sw = rb_set
                else:
                    rb_target = current_gen
                    if host == "gamebox":
                        rb_set = self._ssh_cmd(
                            ["sudo", "nix-env", "-p", self.cfg.system_profile_path, "--set", rb_target],
                            timeout=60.0,
                        )
                    else:
                        rb_set = self.runner.run(
                            ["nix-env", "-p", self.cfg.system_profile_path, "--set", rb_target],
                            timeout=60.0,
                        )
                    rb_sw = (
                        self._run_switch_to_configuration(host, rb_target)
                        if rb_set.rc == 0
                        else rb_set
                    )

                rb_verified, rb_prof, rb_curr = self._verify_switched_gen(host, rb_target)
                rb_complete = rb_set.rc == 0 and rb_sw.rc == 0 and rb_verified
                profile_switched = False
                self._remove_target_artifacts(host)
                do_unwind()
                detail = "; ".join(health_issues)
                if rb_complete:
                    reason = f"switch_rolled_back: {detail}"
                    alert_key = f"{week}-{host}-switch_rolled_back"
                    alert_msg = f"weekly-reboot {host} rolled back to {rb_target}: {detail}"
                else:
                    manual_cmd = (
                        f"sudo nix-env -p {self.cfg.system_profile_path} --set {rb_target} && "
                        f"sudo {rb_target}/bin/switch-to-configuration switch"
                    )
                    rb_detail = (
                        f"rb_set_rc={rb_set.rc}, rb_sw_rc={rb_sw.rc}, "
                        f"profile={rb_prof or '<empty>'}, current={rb_curr or '<empty>'}, want={rb_target}"
                    )
                    reason = f"rollback_incomplete: {rb_detail}; trigger={detail}"
                    alert_key = f"{week}-{host}-rollback_incomplete"
                    alert_msg = (
                        f"weekly-reboot {host} ROLLBACK INCOMPLETE ({rb_detail}; trigger: {detail}). "
                        f"Manual fix: {manual_cmd}"
                    )
                try:
                    self.store.write_host_state(
                        host,
                        week,
                        "failed",
                        rev=rev,
                        prev_gen=current_gen,
                        target_gen=target_gen,
                        reason=reason,
                    )
                except GitHubApiError:
                    pass
                wrote_terminal_state = True
                self.alerts.send(alert_key, alert_msg, severity="error")
                return 1

            profile_switched = False
            # 10b. gamebox has no pull-workstation: activate its pre-built
            # home-manager config now (after system switch passed health;
            # honkd/teamclaude/goose-agent use keep-old so live turns survive
            # until the reboot). goose-link is flipped right before reboot so
            # an abort writing `rebooting` never leaves the binary split.
            if host == "gamebox" and target_home_gen:
                self._activate_gamebox_home(week, target_home_gen)

            # 11. Final pre-reboot inventory & goose snapshot (immediately before reboot)
            inventory = self._capture_inventory(host)
            inventory_path = os.path.join(self.cfg.state_dir, f"inventory-{week}.json")
            self.runner.write_file_atomic(inventory_path, json.dumps(inventory, indent=2) + "\n")

            snapshots_dir = os.path.join(self.cfg.state_dir, "snapshots")
            goose_snap_path = os.path.join(snapshots_dir, f"goose-snap-{week}.json")
            if host == "gamebox":
                self._ssh_cmd(["rm", "-f", goose_snap_path], timeout=15.0)
                snap_res = self._ssh_cmd(
                    [
                        "/run/current-system/sw/bin/turn-cut-notice",
                        "snapshot-goose",
                        "--honk",
                        "/home/dev/.nix-profile/bin/honk",
                        "--out",
                        goose_snap_path,
                    ],
                    timeout=60.0,
                )
            else:
                self.runner.makedirs(snapshots_dir)
                self.runner.remove(goose_snap_path)
                snap_res = self.runner.run(
                    ["runuser", "-u", "dev", "--", "turn-cut-notice", "snapshot-goose", "--out", goose_snap_path],
                    timeout=60.0,
                )
            if snap_res.rc != 0:
                if host == "gamebox":
                    self._ssh_cmd(["rm", "-f", goose_snap_path], timeout=15.0)
                else:
                    self.runner.remove(goose_snap_path)
                self.alerts.send(
                    f"{week}-{host}-goose_snapshot_failed",
                    f"weekly-reboot {host} turn-cut-notice snapshot-goose failed (rc={snap_res.rc}): "
                    f"{first_reason_line(snap_res.stdout, snap_res.stderr)}",
                    severity="warning",
                )
                goose_snap_path = ""

            reboot_ts = int(self.clock.now())
            boot_id = self._read_boot_id(host)
            pending = {
                "week": week,
                "host": host,
                "rev": rev,
                "target_gen": target_gen,
                "prev_gen": current_gen,
                "reboot_ts": reboot_ts,
                "boot_id": boot_id,
                "inventory_path": inventory_path,
                "goose_snap_path": goose_snap_path,
                "baseline_failed": baseline_failed,
                "pre_hook_ran": pre_hook_ran,
            }
            self.runner.write_file_atomic(pending_file, json.dumps(pending, indent=2) + "\n")
            pending_written = True

            # Remove GC root & sidecar now that system profile pins it
            self._remove_target_artifacts(host)

            try:
                self.store.write_host_state(
                    host,
                    week,
                    "rebooting",
                    rev=rev,
                    prev_gen=current_gen,
                    target_gen=target_gen,
                )
            except GitHubApiError as exc:
                self.runner.remove(pending_file)
                pending_written = False
                do_unwind()
                wrote_terminal_state = True
                self.alerts.send(
                    f"{week}-{host}-github_api_error",
                    f"weekly-reboot {host} aborted before reboot (failed to write rebooting): {exc}",
                    severity="error",
                )
                return 1

            if host == "gamebox":
                # Flip /var/lib/goose/current to /etc/goose/pinned immediately
                # before reboot (after `rebooting` is committed) so an earlier
                # abort cannot leave CLI and running goose-serve split.
                self._sync_gamebox_goose_link(week)
                reboot_launched = True
                self._ssh_cmd(["sudo", "systemctl", "reboot"], timeout=20.0)
            else:
                # cloudbox / devbox: detached timer-based reboot in 3s so this unit exits cleanly
                systemctl_bin = self.runner.which("systemctl") or "/run/current-system/sw/bin/systemctl"
                reb_res = self.runner.run(
                    [
                        "systemd-run",
                        "--no-block",
                        "--on-active=3",
                        "--timer-property=AccuracySec=100ms",
                        systemctl_bin,
                        "reboot",
                    ],
                    timeout=15.0,
                )
                if reb_res.rc != 0:
                    self.runner.remove(pending_file)
                    pending_written = False
                    do_unwind()
                    detail = first_reason_line(reb_res.stdout, reb_res.stderr, f"rc={reb_res.rc}")
                    try:
                        self.store.write_host_state(
                            host,
                            week,
                            "failed",
                            rev=rev,
                            prev_gen=current_gen,
                            target_gen=target_gen,
                            reason=f"reboot_launch_failed: {detail}",
                        )
                    except GitHubApiError:
                        pass
                    wrote_terminal_state = True
                    self.alerts.send(
                        f"{week}-{host}-reboot_launch_failed",
                        f"weekly-reboot {host} failed to launch reboot ({systemctl_bin}): {detail}",
                        severity="error",
                    )
                    return 1
                reboot_launched = True
                return 0
        except BaseException as exc:
            if not reboot_launched:
                if profile_switched and current_gen:
                    try:
                        if host == "gamebox":
                            self._ssh_cmd(
                                ["sudo", "nix-env", "-p", self.cfg.system_profile_path, "--set", current_gen],
                                timeout=60.0,
                            )
                        else:
                            self.runner.run(
                                ["nix-env", "-p", self.cfg.system_profile_path, "--set", current_gen],
                                timeout=60.0,
                            )
                    except Exception:
                        pass
                if pending_written:
                    try:
                        self.runner.remove(pending_file)
                    except Exception:
                        pass
                do_unwind()
                if not wrote_terminal_state:
                    reason = f"aborted_{type(exc).__name__}: {str(exc)[:180]}"
                    try:
                        self.store.write_host_state(
                            host,
                            week,
                            "failed",
                            rev=rev,
                            prev_gen=current_gen,
                            target_gen=target_gen,
                            reason=reason,
                        )
                    except Exception:
                        pass
                    try:
                        self.alerts.send(
                            f"{week}-{host}-aborted",
                            f"weekly-reboot {host} aborted unexpectedly: {reason}",
                            severity="error",
                        )
                    except Exception:
                        pass
                return 143 if isinstance(exc, (TerminatedError, KeyboardInterrupt)) else 1
            raise
        finally:
            if cutover_lh is not None:
                self.runner.flock_release(cutover_lh)
            if pull_lh is not None:
                self.runner.release_dev_lock(pull_lh)
            if reset_lh is not None:
                self.runner.release_dev_lock(reset_lh)
            if not reboot_launched and not unwound and (lgtm_held or pre_hook_ran):
                do_unwind()

        assert pending is not None
        return self._finish_gamebox_reboot(pending, inventory)

    def _abort_unwind(self, host: str, lgtm_held: bool, pre_hook_ran: bool, week: str) -> None:
        if host == "cloudbox" and lgtm_held:
            self.runner.remove(self.cfg.lgtm_hold_file)
            self.runner.run(["systemctl", "start", "--no-block", "lgtm-mono.service"], timeout=15.0)
        if host == "devbox" and pre_hook_ran:
            # Ensure an in-flight pre unit is stopped before running post so they never overlap.
            self.runner.run(
                [
                    "runuser",
                    "-u",
                    "dev",
                    "--",
                    "env",
                    "XDG_RUNTIME_DIR=/run/user/1000",
                    "systemctl",
                    "--user",
                    "stop",
                    "em-host-reboot-pre",
                ],
                timeout=30.0,
            )
            post_res = self._call_devbox_host_reboot("post", runtime_max="10min")
            self._dev_user_unit_reset_failed("em-host-reboot-post")
            if post_res.rc != 0:
                self.alerts.send(
                    f"{week}-devbox-host_reboot_post_failed",
                    f"devbox bin/host-reboot post failed during abort unwind (rc={post_res.rc}): "
                    f"{first_reason_line(post_res.stdout, post_res.stderr)}",
                    severity="error",
                )

    def _finish_gamebox_reboot(self, pending: dict[str, Any], inventory: dict[str, Any]) -> int:
        week = str(pending["week"])
        rev = str(pending["rev"])
        prev_gen = str(pending["prev_gen"])
        target_gen = str(pending["target_gen"])
        old_boot_id = str(pending["boot_id"])
        reboot_ts = int(pending.get("reboot_ts") or int(self.clock.now()))
        goose_snap_path = str(pending.get("goose_snap_path") or "")
        baseline_failed = set(pending.get("baseline_failed") or [])
        pending_file = self.cfg.pending_file_for("gamebox")

        # Poll SSH until gamebox returns with a NEW boot_id
        deadline = self.clock.now() + GAMEBOX_SSH_RETURN_WAIT_S
        returned = False
        while self.clock.now() <= deadline:
            new_boot_id = self._read_boot_id("gamebox")
            if new_boot_id and new_boot_id != old_boot_id:
                returned = True
                break
            self.clock.sleep(15)

        if not returned:
            self.runner.remove(pending_file)
            try:
                self.store.write_host_state(
                    "gamebox",
                    week,
                    "failed",
                    rev=rev,
                    prev_gen=prev_gen,
                    target_gen=target_gen,
                    reason="did_not_return",
                )
            except GitHubApiError:
                pass
            self.alerts.send(
                f"{week}-gamebox-did_not_return",
                "gamebox did not return from weekly reboot within 15 min. " + RECOVERY_HINTS["gamebox"],
                severity="error",
            )
            return 1

        booted_gen = self._read_link_target("gamebox", self.cfg.booted_system_path)
        if booted_gen != target_gen:
            self._ssh_cmd(
                ["sudo", "nix-env", "-p", self.cfg.system_profile_path, "--set", booted_gen],
                timeout=60.0,
            )
            # Do NOT flip /var/lib/goose/current back here: goose-serve already
            # started on the flipped binary (which is GC-rooted by its link), so
            # pointing current at the old /etc/goose/pinned without restarting
            # goose-serve would split CLI and serve over the shared sessions.db.
            record_bad_generation(self.runner, self.cfg.bad_gens_file, target_gen)
            self._reconcile_ci_runs(inventory)
            self._merge_goose_snapshot("gamebox", week, goose_snap_path, reboot_ts)
            self.runner.remove(pending_file)
            try:
                self.store.write_host_state(
                    "gamebox",
                    week,
                    "failed",
                    rev=rev,
                    prev_gen=prev_gen,
                    target_gen=target_gen,
                    booted_gen=booted_gen,
                    reason="boot_fallback",
                )
            except GitHubApiError:
                pass
            self.alerts.send(
                f"{week}-gamebox-boot_fallback",
                f"gamebox boot fell back to {booted_gen} instead of {target_gen}; added to bad-generations.json",
                severity="error",
            )
            return 1

        issues = self._wait_post_boot_health("gamebox", baseline_failed)
        self._reconcile_ci_runs(inventory)
        self._merge_goose_snapshot("gamebox", week, goose_snap_path, reboot_ts)
        self.runner.remove(pending_file)

        if issues:
            reason = "; ".join(issues)
            try:
                self.store.write_host_state(
                    "gamebox",
                    week,
                    "failed",
                    rev=rev,
                    prev_gen=prev_gen,
                    target_gen=target_gen,
                    booted_gen=booted_gen,
                    reason=f"post_boot_failed: {reason}",
                )
            except GitHubApiError:
                pass
            self.alerts.send(
                f"{week}-gamebox-post_boot_failed",
                f"gamebox post-boot verification failed: {reason}",
                severity="error",
            )
            return 1

        ok = self._write_host_state_with_retry(
            "gamebox",
            week,
            "ok",
            rev=rev,
            prev_gen=prev_gen,
            target_gen=target_gen,
            booted_gen=booted_gen,
        )
        return 0 if ok else 1

    # -- Subcommand: verify --------------------------------------------------

    def cmd_verify(self, host: str) -> int:
        self.alerts.retry_undelivered()
        pending_file = self.cfg.pending_file_for(host)
        if not self.runner.exists(pending_file):
            return 0
        try:
            pending = json.loads(self.runner.read_file(pending_file))
        except (OSError, ValueError) as exc:
            self.alerts.send(
                f"{iso_week(self.clock.now())}-{host}-corrupt_pending",
                f"Unreadable {os.path.basename(pending_file)} on {host}: {exc}",
                severity="error",
            )
            return 1

        pending_host = str(pending.get("host") or "")
        if pending_host != host:
            self.alerts.send(
                f"{iso_week(self.clock.now())}-{host}-pending_host_mismatch",
                f"{pending_file} has host={pending_host!r}, expected {host!r}",
                severity="error",
            )
            return 1

        week = str(pending.get("week") or iso_week(self.clock.now()))
        rev = str(pending.get("rev") or "")
        prev_gen = str(pending.get("prev_gen") or "")
        target_gen = str(pending.get("target_gen") or "")
        old_boot_id = str(pending.get("boot_id") or "")
        reboot_ts = int(pending.get("reboot_ts") or 0)
        pre_hook_ran = bool(pending.get("pre_hook_ran"))
        baseline_failed = set(pending.get("baseline_failed") or [])
        inventory_path = str(pending.get("inventory_path") or "")
        goose_snap_path = str(pending.get("goose_snap_path") or "")

        # 1. Verify boot_id changed and pending-<host>.json is not stale (>24h)
        cur_boot_id = self._read_boot_id(host)
        age = self.clock.now() - reboot_ts if reboot_ts else 0
        if (old_boot_id and cur_boot_id == old_boot_id) or age > PENDING_MAX_AGE_S:
            self.runner.remove(pending_file)
            msg = (
                f"stale {os.path.basename(pending_file)} found on {host} without reboot "
                f"(boot_id unchanged={cur_boot_id == old_boot_id}, age={int(age)}s)"
            )
            try:
                self.store.write_host_state(
                    host,
                    week,
                    "failed",
                    rev=rev,
                    prev_gen=prev_gen,
                    target_gen=target_gen,
                    reason="stale_pending",
                )
            except GitHubApiError:
                pass
            self.alerts.send(f"{week}-{host}-stale_pending", msg, severity="error")
            return 1

        # Load inventory before boot_fallback check so recovery runs in both paths
        inventory: dict[str, Any] = {}
        if inventory_path and self.runner.exists(inventory_path):
            try:
                inventory = json.loads(self.runner.read_file(inventory_path))
            except (OSError, ValueError):
                inventory = {}

        # 2. Boot fallback check
        booted_gen = self._read_link_target(host, self.cfg.booted_system_path)
        if target_gen and booted_gen != target_gen:
            self.runner.run(
                ["nix-env", "-p", self.cfg.system_profile_path, "--set", booted_gen],
                timeout=60.0,
            )
            record_bad_generation(self.runner, self.cfg.bad_gens_file, target_gen)
            self._reconcile_docker(host, inventory)
            self._reconcile_ci_runs(inventory)
            if host == "devbox" and pre_hook_ran:
                self._wait_and_call_devbox_post(week)
            self._merge_goose_snapshot(host, week, goose_snap_path, reboot_ts)
            self.runner.remove(pending_file)
            try:
                self.store.write_host_state(
                    host,
                    week,
                    "failed",
                    rev=rev,
                    prev_gen=prev_gen,
                    target_gen=target_gen,
                    booted_gen=booted_gen,
                    reason="boot_fallback",
                )
            except GitHubApiError:
                pass
            self.alerts.send(
                f"{week}-{host}-boot_fallback",
                f"{host} boot fell back to {booted_gen} instead of {target_gen}; "
                "reset system profile and added target to bad-generations.json",
                severity="error",
            )
            return 1

        # 3. Post-boot health checks (poll up to 3 min)
        issues = self._wait_post_boot_health(host, baseline_failed)

        # 4. Reconcile
        self._reconcile_docker(host, inventory)
        self._reconcile_ci_runs(inventory)

        post_failed_msg = ""
        if host == "devbox" and pre_hook_ran:
            post_res = self._wait_and_call_devbox_post(week)
            if post_res.rc != 0:
                post_failed_msg = f"host-reboot post failed (rc={post_res.rc}): {first_reason_line(post_res.stdout, post_res.stderr)}"
                issues.append(post_failed_msg)

        self._merge_goose_snapshot(host, week, goose_snap_path, reboot_ts)

        self.runner.remove(pending_file)

        if issues:
            reason = "; ".join(issues)
            try:
                self.store.write_host_state(
                    host,
                    week,
                    "failed",
                    rev=rev,
                    prev_gen=prev_gen,
                    target_gen=target_gen,
                    booted_gen=booted_gen,
                    reason=f"post_boot_failed: {reason}",
                )
            except GitHubApiError:
                pass
            self.alerts.send(
                f"{week}-{host}-post_boot_failed",
                f"{host} post-boot verification failed: {reason}",
                severity="error",
            )
            return 1

        ok = self._write_host_state_with_retry(
            host,
            week,
            "ok",
            rev=rev,
            prev_gen=prev_gen,
            target_gen=target_gen,
            booted_gen=booted_gen,
        )
        return 0 if ok else 1

    def _wait_and_call_devbox_post(self, week: str) -> RunResult:
        deadline = self.clock.now() + HEALTH_BOOT_WAIT_S
        while self.clock.now() < deadline:
            if self._unit_active("devbox", "goose-serve.service") and self._unit_active("devbox", "pigeon-daemon.service"):
                break
            self.clock.sleep(10)
        res = self._call_devbox_host_reboot("post", runtime_max="10min")
        self._dev_user_unit_reset_failed("em-host-reboot-post")
        if res.rc != 0:
            self.alerts.send(
                f"{week}-devbox-host_reboot_post_failed",
                f"devbox bin/host-reboot post failed (rc={res.rc}): {first_reason_line(res.stdout, res.stderr)}",
                severity="error",
            )
        return res

    # -- Subcommand: watch-peer ----------------------------------------------

    def cmd_watch_peer(self, peer: str) -> int:
        self.alerts.retry_undelivered()
        now = self.clock.now()
        week = iso_week(now)
        alerted = False

        # 1. 15-day staleness guard across all hosts (exempting skipped_unwired)
        try:
            states = self._check_staleness(now, week)
        except GitHubApiError as exc:
            self.alerts.send(
                f"{week}-watch-{peer}-github_api_error",
                f"watch-peer({peer}) failed reading host states: {exc}",
                severity="error",
            )
            return 1

        # 2. Watch peer for current week
        deadline_pre = self.clock.now() + WATCH_PRE_WAIT_S
        while True:
            try:
                peer_state = self.store.get_json_var(HOST_VARS[peer])
            except GitHubApiError as exc:
                self.alerts.send(
                    f"{week}-watch-{peer}-github_api_error",
                    f"watch-peer({peer}) failed reading state: {exc}",
                    severity="error",
                )
                return 1

            if not peer_state or peer_state.get("week") != week:
                upstream_green = self._upstream_hosts_green(peer, week, states)
                if upstream_green:
                    self.alerts.send(
                        f"{week}-{peer}-missing_run",
                        f"{peer} has no WEEKLY_REBOOT_{peer.upper()} entry for {week} even though upstream hosts were green. "
                        + RECOVERY_HINTS[peer],
                        severity="error",
                    )
                    alerted = True
                return 1 if alerted else 0

            st = str(peer_state.get("status", ""))
            if st in ("preparing", "switching"):
                if self.clock.now() >= deadline_pre:
                    self.alerts.send(
                        f"{week}-{peer}-stuck_{st}",
                        f"{peer} stayed in {st} past watch deadline. " + RECOVERY_HINTS[peer],
                        severity="error",
                    )
                    return 1
                self.clock.sleep(WATCH_POLL_INTERVAL_S)
                continue

            if st == "rebooting":
                reboot_ts = float(peer_state.get("ts") or 0)
                if reboot_ts > 0 and (self.clock.now() - reboot_ts) > REBOOT_DEADMAN_S:
                    self.alerts.send(
                        f"{week}-{peer}-did_not_return",
                        f"{peer} did not return from weekly reboot (>30 min). " + RECOVERY_HINTS[peer],
                        severity="error",
                    )
                    return 1
                self.clock.sleep(WATCH_POLL_INTERVAL_S)
                continue

            # Terminal state reached
            return 0

    def _upstream_hosts_green(self, peer: str, week: str, states: dict[str, Optional[dict[str, Any]]]) -> bool:
        gb = states.get("gamebox")
        gb_ok = bool(gb and gb.get("week") == week and gb.get("status") in GAMEBOX_OK_STATUSES)
        if peer == "devbox":
            return gb_ok
        db = states.get("devbox")
        db_ok = bool(db and db.get("week") == week and db.get("status") in DEVBOX_OK_STATUSES_FOR_CLOUDBOX)
        return gb_ok and db_ok

    # -- Control CLI (weekly-reboot-ctl) -------------------------------------

    def ctl_status(self) -> int:
        print("=== Weekly Reboot Status ===")
        for var_name in (VAR_TARGET, VAR_PAUSE, VAR_SKIP, *HOST_VARS.values()):
            try:
                val = self.store.get_var(var_name)
                print(f"{var_name}: {val if val is not None else '(unset)'}")
            except GitHubApiError as exc:
                print(f"{var_name}: ERROR ({exc})")
        timers = self.runner.run(["systemctl", "list-timers", "weekly-reboot*", "--no-pager"], timeout=10.0)
        if timers.rc == 0 and timers.stdout.strip():
            print("\n=== Timers ===")
            print(timers.stdout.strip())
        return 0

    def ctl_skip(self, target: str) -> int:
        if target not in ("all", *HOSTS):
            print(f"Invalid skip target: {target} (expected all|gamebox|devbox|cloudbox)", file=sys.stderr)
            return 2
        week = next_tuesday_iso_week(self.clock.now())
        if target == "all":
            new_val = week
        else:
            existing = self.store.get_var(VAR_SKIP)
            tokens = parse_skip_tokens(existing)
            tok = f"{week}:{target}"
            if tok not in tokens and week not in tokens:
                tokens.append(tok)
            new_val = ",".join(tokens)
        self.store.set_var(VAR_SKIP, new_val)
        print(f"Set {VAR_SKIP}={new_val}")
        return 0

    def ctl_pause(self) -> int:
        self.store.set_var(VAR_PAUSE, "1")
        print(f"Set {VAR_PAUSE}=1 (all weekly reboots paused)")
        return 0

    def ctl_resume(self) -> int:
        self.store.set_var(VAR_PAUSE, "0")
        print(f"Set {VAR_PAUSE}=0 (weekly reboots resumed)")
        return 0


# ---------------------------------------------------------------------------
# CLI Entrypoint
# ---------------------------------------------------------------------------

def main_ctl(argv: list[str], orch: WeeklyReboot) -> int:
    ap = argparse.ArgumentParser(prog="weekly-reboot-ctl", description="Control weekly-reboot")
    sub = ap.add_subparsers(dest="cmd", required=True)
    sub.add_parser("status")
    sp_skip = sub.add_parser("skip")
    sp_skip.add_argument("target", nargs="?", default="all", choices=("all", *HOSTS))
    sub.add_parser("pause")
    sub.add_parser("resume")
    args = ap.parse_args(argv)
    if args.cmd == "status":
        return orch.ctl_status()
    if args.cmd == "skip":
        return orch.ctl_skip(args.target)
    if args.cmd == "pause":
        return orch.ctl_pause()
    if args.cmd == "resume":
        return orch.ctl_resume()
    return 2


def main(argv: Optional[list[str]] = None) -> int:
    def _handle_sigterm(signum: int, _frame: Any) -> None:
        raise TerminatedError(f"received signal {signum}")

    prev_handler = signal.getsignal(signal.SIGTERM)
    signal.signal(signal.SIGTERM, _handle_sigterm)
    try:
        raw_argv = sys.argv[1:] if argv is None else list(argv)
        prog = os.path.basename(sys.argv[0]) if sys.argv else "weekly-reboot"
        cfg = Config.from_env()
        runner = Runner()
        clock = Clock()
        http = HttpClient()
        orch = WeeklyReboot(cfg, runner, clock, http)

        if prog == "weekly-reboot-ctl":
            return main_ctl(raw_argv, orch)
        if raw_argv and raw_argv[0] == "ctl":
            return main_ctl(raw_argv[1:], orch)

        ap = argparse.ArgumentParser(prog="weekly-reboot", description="Weekly NixOS switch & reboot orchestrator")
        sub = ap.add_subparsers(dest="cmd", required=True)

        sub.add_parser("pre-pin")

        pb = sub.add_parser("pre-build")
        pb.add_argument("--host", required=True, choices=HOSTS)

        rn = sub.add_parser("run")
        rn.add_argument("--host", required=True, choices=HOSTS)
        rn.add_argument("--dry-run", action="store_true")
        rn.add_argument("--em-hook-enabled", action="store_true")

        vf = sub.add_parser("verify")
        vf.add_argument("--host", required=True, choices=("cloudbox", "devbox"))

        wp = sub.add_parser("watch-peer")
        wp.add_argument("--peer", required=True, choices=("cloudbox", "devbox"))
        wp.add_argument("--alert-prefix", default="", help="Optional prefix for alert text (e.g. '[TEST] ')")

        args = ap.parse_args(raw_argv)
        if args.cmd == "pre-pin":
            return orch.cmd_pre_pin()
        if args.cmd == "pre-build":
            return orch.cmd_pre_build(args.host)
        if args.cmd == "run":
            return orch.cmd_run(args.host, dry_run=args.dry_run, em_hook_enabled=args.em_hook_enabled)
        if args.cmd == "verify":
            return orch.cmd_verify(args.host)
        if args.cmd == "watch-peer":
            if args.alert_prefix:
                cfg.alert_prefix = args.alert_prefix
            return orch.cmd_watch_peer(args.peer)
        return 2
    finally:
        signal.signal(signal.SIGTERM, prev_handler)


if __name__ == "__main__":
    sys.exit(main())
