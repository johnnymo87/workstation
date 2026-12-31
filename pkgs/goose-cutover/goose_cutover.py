#!/usr/bin/env python3
"""goose-cutover: safe cutover for goose pin updates (workstation-6w7i.27.3)."""

from contextlib import contextmanager
import fcntl
import json
import re
import os
import signal
import subprocess
import sys
import tempfile
import time
from typing import Any, Optional


STATE_PATH = "/var/lib/goose-cutover/state.json"
SYNC_STATE_PATH = "/var/lib/goose-cutover/sync-state.json"
DEPLOYED_PATH = "/var/lib/goose-cutover/deployed.json"
RUN_LOCK_PATH = "/var/lib/goose-cutover/run.lock"

# The environment dev's commands run with, PATH in goose-serve's order. The
# unit's own PATH is only the package's runtimeInputs plus the NixOS service
# default, which has neither node (the probe's pigeon checks) nor bash: goose
# picks its shell by `which bash` (it ignores $SHELL), so without bash on PATH
# it renders "Commands run under `sh`" into the shell tool and the probe's
# rendered-surface check reports a schema change for an unchanged binary.
DEV_ENV = [
    "HOME=/home/dev",
    "USER=dev",
    "LOGNAME=dev",
    "SHELL=/run/current-system/sw/bin/bash",
    "XDG_RUNTIME_DIR=/run/user/1000",
    "PATH=/run/wrappers/bin:/run/current-system/sw/bin:/home/dev/.nix-profile/bin:"
    "/etc/profiles/per-user/dev/bin:/home/dev/.local/bin",
]
DEFAULT_HOST_REPORTS_DIR = "/var/lib/goose-cutover/host-reports"
DEFAULT_CUTOVER_HOSTS = "devbox,mac"
BACKUPS_DIR = "/var/lib/goose-cutover/backups"
GCROOTS_DIR = "/var/lib/goose-cutover/gcroots"
# Retention: keep current + 1 prior PR's gcroots (deployed/in-flight PRs are
# always protected; /var/lib/goose/{current,previous,recovery} also have their
# own direct Nix GC roots in /nix/var/nix/gcroots/goose-*). Keep newest 2
# sessions.db backups (~1.4 GiB each) instead of 5.
GCROOTS_KEEP_PRS = 2
BACKUPS_KEEP = 2
GCROOT_ENTRY_RE = re.compile(r"^(candidate|toplevel|hm)-(\d+)$")
BACKUP_ENTRY_RE = re.compile(r"^sessions-(\d+)-pr(\d+)\.db$")
SYNC_BACKUP_ENTRY_RE = re.compile(r"^sessions-(\d+)-sync\.db$")
WORKSTATION_PATH = "/home/dev/projects/workstation"
WORKSTATION_REPO = "johnnymo87/workstation"

_SECRETS: set[str] = set()


def register_secret(secret: str) -> None:
    if secret and len(secret) >= 4:
        _SECRETS.add(secret)


def redact(text: str) -> str:
    res = str(text)
    for sec in sorted(_SECRETS, key=len, reverse=True):
        if sec and len(sec) >= 4:
            res = res.replace(sec, "[REDACTED]")
    return res


def format_error(argv: list[str], rc: int, stderr: str) -> str:
    prog = argv[0] if argv else "command"
    clean_err = redact(stderr.strip())
    if len(clean_err) > 1000:
        clean_err = clean_err[-1000:]
    return f"{prog} failed (exit {rc}): {clean_err}"


def parse_version(v: str) -> tuple[int, ...]:
    cleaned = v.strip().split("-")[0].lstrip("v")
    parts = []
    for p in cleaned.split("."):
        num = "".join(c for c in p if c.isdigit())
        parts.append(int(num) if num else 0)
    return tuple(parts)


class SigtermException(Exception):
    pass


class RunResult:
    def __init__(self, rc: int, stdout: str = "", stderr: str = ""):
        self.rc = rc
        self.stdout = stdout
        self.stderr = stderr

    def __iter__(self):
        return iter((self.rc, self.stdout, self.stderr))


class Runner:
    """Base Runner interface for dependency injection."""

    def run(
        self,
        argv: list[str],
        user: Optional[str] = None,
        env: Optional[dict[str, str]] = None,
        check: bool = True,
        timeout: Optional[float] = None,
        cwd: Optional[str] = None,
    ) -> RunResult:
        raise NotImplementedError

    def read_file(self, path: str) -> str:
        raise NotImplementedError

    def write_file(self, path: str, content: str) -> None:
        raise NotImplementedError

    def exists(self, path: str) -> bool:
        raise NotImplementedError

    def readlink(self, path: str) -> str:
        raise NotImplementedError

    def replace_link(self, src: str, dst: str) -> None:
        raise NotImplementedError

    def unlink(self, path: str) -> None:
        raise NotImplementedError

    def listdir(self, path: str) -> list[str]:
        raise NotImplementedError

    def now(self) -> float:
        raise NotImplementedError

    def sleep(self, seconds: float) -> None:
        raise NotImplementedError

    def flock(self, path: str, shared: bool = False, nonblocking: bool = True):
        raise NotImplementedError

    def hold_dev_lock(self, path: str):
        raise NotImplementedError

    def get_env(self, key: str, default: Optional[str] = None) -> Optional[str]:
        raise NotImplementedError


class RealRunner(Runner):
    """Production implementation of Runner using system primitives."""

    def run(
        self,
        argv: list[str],
        user: Optional[str] = None,
        env: Optional[dict[str, str]] = None,
        check: bool = True,
        timeout: Optional[float] = None,
        cwd: Optional[str] = None,
    ) -> RunResult:
        full_argv = list(argv)
        run_env = os.environ.copy()
        if env:
            run_env.update(env)

        if user == "dev":
            gh_token = ""
            token_path = "/run/secrets/github_api_token"
            if os.path.exists(token_path):
                try:
                    with open(token_path, "r", encoding="utf-8") as f:
                        gh_token = f.read().strip()
                except OSError:
                    pass
            if not gh_token:
                gh_token = os.environ.get("GH_TOKEN", "")

            if gh_token:
                register_secret(gh_token)
                run_env["GH_TOKEN"] = gh_token

            full_argv = [
                "runuser",
                "--whitelist-environment=GH_TOKEN",
                "-u",
                "dev",
                "--",
                "env",
            ] + DEV_ENV + argv

        proc = subprocess.run(
            full_argv,
            env=run_env,
            cwd=cwd,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            timeout=timeout,
        )
        res = RunResult(proc.returncode, proc.stdout, proc.stderr)
        if check and res.rc != 0:
            raise RuntimeError(format_error(argv, res.rc, res.stderr))
        return res

    def read_file(self, path: str) -> str:
        with open(path, "r", encoding="utf-8") as f:
            return f.read()

    def write_file(self, path: str, content: str) -> None:
        parent = os.path.dirname(os.path.abspath(path))
        os.makedirs(parent, exist_ok=True)
        tmp = f"{path}.tmp.{os.getpid()}"
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(content)
        os.replace(tmp, path)

    def exists(self, path: str) -> bool:
        return os.path.exists(path) or os.path.islink(path)

    def readlink(self, path: str) -> str:
        return os.readlink(path)

    def replace_link(self, src: str, dst: str) -> None:
        os.replace(src, dst)

    def unlink(self, path: str) -> None:
        try:
            os.unlink(path)
        except FileNotFoundError:
            pass

    def listdir(self, path: str) -> list[str]:
        if not os.path.exists(path):
            return []
        return os.listdir(path)

    def now(self) -> float:
        return time.time()

    def sleep(self, seconds: float) -> None:
        time.sleep(seconds)

    @contextmanager
    def flock(self, path: str, shared: bool = False, nonblocking: bool = True):
        parent = os.path.dirname(os.path.abspath(path))
        os.makedirs(parent, exist_ok=True)
        flags = fcntl.LOCK_SH if shared else fcntl.LOCK_EX
        if nonblocking:
            flags |= fcntl.LOCK_NB
        if shared:
            try:
                f = open(path, "r")
            except FileNotFoundError:
                try:
                    fd = os.open(path, os.O_RDONLY | os.O_CREAT, 0o644)
                    f = os.fdopen(fd, "r")
                except PermissionError:
                    f = open(path, "r")
        else:
            f = open(path, "a+")
        try:
            fcntl.flock(f.fileno(), flags)
            yield f
        finally:
            try:
                fcntl.flock(f.fileno(), fcntl.LOCK_UN)
            except OSError:
                pass
            f.close()

    @contextmanager
    def hold_dev_lock(self, path: str):
        cmd = [
            "runuser",
            "-u",
            "dev",
            "--",
            "env",
        ] + DEV_ENV + [
            "flock",
            "-n",
            "-o",
            path,
            "sh",
            "-c",
            "echo locked; exec sleep infinity",
        ]
        proc = subprocess.Popen(
            cmd,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            start_new_session=True,
        )
        try:
            start = time.time()
            acquired = False
            while time.time() - start < 10:
                if proc.poll() is not None:
                    err = proc.stderr.read() if proc.stderr else ""
                    # flock -n exits 1 only when the lock is held. Anything else
                    # (e.g. 69: could not exec the command) is a real error, not
                    # "busy" -- treating it as busy hid a missing `sh` for 2 h.
                    # runuser also exits 1 on its own errors (PAM, unknown user);
                    # flock -n reports a held lock silently, so busy = rc 1 and no stderr.
                    if proc.returncode == 1 and not err.strip():
                        raise BlockingIOError(f"Dev lock {path} busy: {err.strip()}")
                    raise RuntimeError(f"Dev lock {path} helper failed (rc={proc.returncode}): {err.strip()[:300]}")
                line = proc.stdout.readline() if proc.stdout else ""
                if "locked" in line:
                    acquired = True
                    break
                time.sleep(0.05)
            if not acquired:
                raise BlockingIOError(f"Dev lock {path} timed out waiting for locked signal")
            yield proc
        finally:
            if proc.poll() is None:
                try:
                    os.killpg(os.getpgid(proc.pid), signal.SIGTERM)
                except OSError:
                    pass
                try:
                    proc.wait(timeout=2)
                except subprocess.TimeoutExpired:
                    try:
                        os.killpg(os.getpgid(proc.pid), signal.SIGKILL)
                    except OSError:
                        pass

    def get_env(self, key: str, default: Optional[str] = None) -> Optional[str]:
        return os.environ.get(key, default)



def seed_cfp(runner: "Runner", flake: str) -> None:
    """Seed the private cfp release assets before building the cloudbox toplevel.

    The nix-daemon carries no GitHub credential (bead eternal-machinery-9zwwd),
    so the claude-failover-proxy FOD cannot fetch itself; cfp-prefetch fetches
    it as dev (GH_TOKEN from /run/secrets) and adds it to the store under the
    path the build expects. A no-op when already seeded.
    """
    runner.run(["cfp-prefetch", "--flake", flake], user="dev", check=True)

def log(step: str, msg: str) -> None:
    print(f"goose-cutover: {step}: {redact(msg)}", file=sys.stderr, flush=True)


def notify(
    runner: Runner,
    level: str,
    msg: str,
    instance: Optional[str] = None,
    event: Optional[str] = None,
) -> None:
    redacted_msg = redact(msg)
    log("notify", f"[{level}] {redacted_msg}")
    state_file = f"/var/lib/goose-cutover/alert-{level}.state"
    inst = instance or "cutover"
    ev = event or level
    sig = f"goose-cutover:{inst}:{ev}:{int(runner.now())}"
    alert_bin = runner.get_env("GOOSE_CUTOVER_ALERT") or "opencode-drift-alert"
    try:
        runner.run([alert_bin, state_file, sig, f"[{level.upper()}] {redacted_msg}", "0"], check=False)
    except Exception as e:
        log("notify", f"opencode-drift-alert could not be run: {e}")


def get_probe_model(runner: Runner) -> str:
    return runner.get_env("GOOSE_CUTOVER_PROBE_MODEL") or "claude-haiku-4-5@20251001"


def get_candidate_upstream_version(candidate_path: str) -> str:
    basename = candidate_path.rstrip("/").split("/")[-1]
    if "-goose-" in basename:
        ver = basename.split("-goose-", 1)[1]
    elif basename.startswith("goose-"):
        ver = basename.split("goose-", 1)[1]
    else:
        ver = basename
    upstream = ver.split("-patched")[0]
    return upstream


def get_acp_version(runner: Runner, port: int = 4080, secret_file: str = "/run/secrets/pigeon_goose_acp_token") -> str:
    token = ""
    if runner.exists(secret_file):
        token = runner.read_file(secret_file).strip()
        register_secret(token)

    hdr_file = f"/var/lib/goose-cutover/acp-header-{int(runner.now())}-{os.getpid()}.txt"
    runner.write_file(hdr_file, f"X-Secret-Key: {token}\n")

    try:
        payload = json.dumps({
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": {"protocolVersion": 1, "clientCapabilities": {}},
        })
        cmd = [
            "curl",
            "-sS",
            "-f",
            "-X",
            "POST",
            f"http://127.0.0.1:{port}/acp",
            "-H",
            "Content-Type: application/json",
            "-H",
            f"@{hdr_file}",
            "-d",
            payload,
        ]
        res = runner.run(cmd, check=True, timeout=15)
        data = json.loads(res.stdout)
        return data.get("result", {}).get("agentInfo", {}).get("version", "")
    finally:
        try:
            runner.run(["rm", "-f", hdr_file], check=False)
        except Exception:
            pass


def quiet_reason_kind(reason: str) -> str:
    """Collapse a check_quiet reason to its signal, dropping ids and counts."""
    return re.sub(r"\s+", " ", re.sub(r"[0-9_]+|\(.*?\)|=\S+", "", reason.split(":")[0])).strip()


# stall-watch's coordinators (and anything they delegate) run every few minutes around the clock,
# so their writes would keep the quiet window from ever forming (workstation-6w7i.27.17). Their
# automated prompts (stall-watch wakes, swarm mail) are not counted; a human typing to a coordinator
# still is, as is every other session. A turn in flight is caught by the stall-watch.service and
# honk checks, and D3 repeats them after stopping stall-watch.
COORD_SESSIONS_DIR = "/home/dev/.local/state/stall-watch/coord-sessions/"
_TEXT_PREFIX = '[{"type":"text","text":"'
NON_COORDINATOR_MAX_ID_SQL = (
    "WITH RECURSIVE exempt(id) AS ("
    f" SELECT id FROM sessions WHERE working_dir LIKE '{COORD_SESSIONS_DIR}%'"
    " UNION SELECT s.id FROM sessions s JOIN exempt e ON s.parent_session_id = e.id"
    ") SELECT max(id) FROM messages WHERE session_id NOT IN (SELECT id FROM exempt)"
    " OR (session_id IN (SELECT id FROM sessions"
    f" WHERE working_dir LIKE '{COORD_SESSIONS_DIR}%' AND parent_session_id IS NULL)"
    f" AND role = 'user' AND content_json LIKE '{_TEXT_PREFIX}%'"
    f" AND content_json NOT LIKE '{_TEXT_PREFIX}[sw wake run=%'"
    f" AND content_json NOT LIKE '{_TEXT_PREFIX}<swarm_message%');"
)


# goose's per-command tool scopes (workstation-6w7i.7; slice name in
# lib/goose-agent.nix, a child of goose.slice under dev's user manager).
GOOSE_AGENT_SLICE_CGROUP = (
    "/sys/fs/cgroup/user.slice/user-1000.slice/user@1000.service/goose.slice/goose-agent.slice"
)


def check_quiet(runner: Runner, script_start_time: Optional[float] = None) -> tuple[bool, str]:
    if script_start_time is not None:
        if runner.now() - script_start_time > 14400:
            return False, "less than 60 min of TimeoutStartSec remaining"

    if not hasattr(runner, "_observation_state"):
        setattr(runner, "_observation_state", {"last_id": None, "unchanged_since": None})
    obs = getattr(runner, "_observation_state")

    # 1. Stall watch check
    try:
        res = runner.run(
            ["journalctl", "_SYSTEMD_USER_UNIT=stall-watch.service", "_UID=1000", "--since", "-15min", "-o", "cat"],
            check=False,
        )
        last_json = None
        for line in res.stdout.splitlines():
            line = line.strip()
            if line.startswith('{"ts"'):
                try:
                    last_json = json.loads(line)
                except Exception:
                    pass
        if last_json is None:
            return False, "no stall-watch tick found in last 15m"
    except Exception as e:
        return False, f"failed checking stall-watch journal: {e}"

    res = runner.run(["systemctl", "--user", "is-active", "stall-watch.service"], user="dev", check=False)
    status = res.stdout.strip()
    if status in ("active", "activating", "reloading"):
        return False, f"stall-watch.service is {status}"

    # 2. Sessions.db max(id) outside stall-watch's coordinator sessions unchanged >= 10 min
    try:
        db_path = "file:/home/dev/.local/share/goose/sessions/sessions.db?mode=ro"
        res = runner.run(["sqlite3", db_path, NON_COORDINATOR_MAX_ID_SQL], check=False)
        curr_id = res.stdout.strip()
        if res.rc != 0 or not curr_id.isdigit():
            return False, f"sessions.db query failed (rc={res.rc}): {res.stderr.strip()[:200]}"
        now = runner.now()
        if obs["last_id"] is None or curr_id != obs["last_id"]:
            obs["last_id"] = curr_id
            obs["unchanged_since"] = now
            return False, f"sessions.db max(id) recorded baseline {curr_id}"
        elapsed = now - obs["unchanged_since"]
        if elapsed < 600:
            return False, f"sessions.db max(id)={curr_id} unchanged for only {elapsed:.0f}s < 600s"
    except Exception as e:
        return False, f"failed querying sessions.db: {e}"

    # 3. goose-serve cgroup oom_score_adj < 500
    cgroup_procs_path = "/sys/fs/cgroup/system.slice/goose-serve.service/cgroup.procs"
    if runner.exists(cgroup_procs_path):
        try:
            procs = runner.read_file(cgroup_procs_path).splitlines()
            for pid_str in procs:
                pid = pid_str.strip()
                if not pid:
                    continue
                score_file = f"/proc/{pid}/oom_score_adj"
                if runner.exists(score_file):
                    score = int(runner.read_file(score_file).strip())
                    if score >= 500:
                        return False, f"goose-serve PID {pid} has oom_score_adj={score} >= 500"
        except Exception as e:
            return False, f"failed checking goose-serve cgroup procs: {e}"

    # 3b. goose tool commands in their own scopes (workstation-6w7i.7). Since
    # then they no longer live in goose-serve's cgroup, so 3 alone would pass
    # with a command (or something it backgrounded) still running, and D7's
    # restart would kill it (goose-serve's ExecStopPost stops these scopes).
    # Every process in a goose-agent scope is a tool command: any pid = busy.
    agent_slice = runner.get_env("GOOSE_AGENT_SLICE_CGROUP") or GOOSE_AGENT_SLICE_CGROUP
    try:
        for scope in runner.listdir(agent_slice):
            if not scope.endswith(".scope"):
                continue
            procs_path = f"{agent_slice}/{scope}/cgroup.procs"
            if not runner.exists(procs_path):
                continue
            pids = [p.strip() for p in runner.read_file(procs_path).splitlines() if p.strip()]
            if pids:
                return False, f"goose tool command still running in {scope} (PID {pids[0]})"
    except Exception as e:
        return False, f"failed checking goose-agent scopes: {e}"

    # 4. honk list --json via HONK_BIN
    honk_bin = runner.get_env("HONK_BIN") or "/home/dev/.nix-profile/bin/honk"
    try:
        res = runner.run([honk_bin, "list", "--json"], user="dev", check=False)
        try:
            sessions = json.loads(res.stdout)
            if not isinstance(sessions, list):
                return False, f"honk list output unknown shape (expected list, got {type(sessions)})"
            for sess in sessions:
                if not isinstance(sess, dict):
                    return False, "honk list item unknown shape (expected dict)"
                if sess.get("running") is True:
                    return False, f"honk session {sess.get('sessionId')} is busy (running=True)"
                if sess.get("pendingRequests", 0) > 0:
                    return False, f"honk session {sess.get('sessionId')} is busy (pendingRequests={sess.get('pendingRequests')})"
        except Exception as e:
            log("quiet", f"honk list output unknown shape: {res.stdout[:200]}")
            return False, f"honk list output unknown shape: {e}"
    except Exception as e:
        return False, f"failed running honk list: {e}"

    return True, "quiet"


def _read_pr_from_json(runner: Runner, path: str) -> Optional[int]:
    if not runner.exists(path):
        return None
    try:
        data = json.loads(runner.read_file(path))
        if not isinstance(data, dict):
            return None
        pr = data.get("pr")
        if pr is not None and not isinstance(pr, bool):
            return int(pr)
    except Exception:
        pass
    return None


def prune_gcroots(
    runner: Runner,
    keep_prs: int = GCROOTS_KEEP_PRS,
    extra_keep_prs: Optional[list[Optional[int]]] = None,
) -> list[str]:
    """Prune old PR symlinks in GCROOTS_DIR, keeping protected PRs plus up to keep_prs total.

    Protected PRs (state.json, deployed.json, and extra_keep_prs) are never removed.
    Remaining slots up to keep_prs prefer complete triplets (candidate+toplevel+hm)
    over partial dry-run/failed-probe leftovers, breaking ties by newest PR number.
    Best-effort: never raises.
    """
    try:
        entries = runner.listdir(GCROOTS_DIR)

        by_pr: dict[int, list[str]] = {}
        kinds_by_pr: dict[int, set[str]] = {}
        for entry in entries:
            m = GCROOT_ENTRY_RE.match(entry)
            if not m:
                continue
            kind, pr_str = m.group(1), m.group(2)
            pr_num = int(pr_str)
            by_pr.setdefault(pr_num, []).append(entry)
            kinds_by_pr.setdefault(pr_num, set()).add(kind)

        if not by_pr:
            return []

        protected_prs: set[int] = set()
        for p in (
            _read_pr_from_json(runner, STATE_PATH),
            _read_pr_from_json(runner, DEPLOYED_PATH),
            *(extra_keep_prs or []),
        ):
            if p is not None and not isinstance(p, bool):
                try:
                    protected_prs.add(int(p))
                except (ValueError, TypeError):
                    pass

        keep_set: set[int] = set(protected_prs)
        remaining_slots = max(0, keep_prs - len(keep_set))
        if remaining_slots > 0:
            candidates = [p for p in by_pr if p not in keep_set]
            candidates.sort(
                key=lambda p: ({"candidate", "toplevel", "hm"}.issubset(kinds_by_pr[p]), p),
                reverse=True,
            )
            keep_set.update(candidates[:remaining_slots])

        to_remove: list[str] = []
        for pr_num in sorted(by_pr):
            if pr_num not in keep_set:
                to_remove.extend(sorted(by_pr[pr_num]))

        removed: list[str] = []
        for entry in to_remove:
            path = f"{GCROOTS_DIR}/{entry}"
            try:
                res = runner.run(["rm", "-f", path], check=False)
                if res.rc == 0:
                    removed.append(entry)
                else:
                    log("prune", f"failed to remove gcroot {path} (exit {res.rc})")
            except Exception as e:
                log("prune", f"failed to remove gcroot {path}: {e}")

        if removed:
            kept_present = sorted(keep_set & set(by_pr))
            log("prune", f"removed {len(removed)} old gcroot(s): {', '.join(removed)} (kept PRs: {kept_present})")
        return removed
    except Exception as e:
        log("prune", f"gcroot pruning failed unexpectedly: {e}")
        return []


def prune_backups(
    runner: Runner,
    keep: int = BACKUPS_KEEP,
    protected_files: Optional[set[str]] = None,
    current_pr: Optional[int] = None,
) -> list[str]:
    """Prune old sessions.db backups in BACKUPS_DIR, keeping the newest `keep` managed files.

    Only filenames matching `sessions-<ts>-pr<N>.db` are managed (hand-made backups
    are never touched). Any filename in protected_files (e.g. the backup just taken
    in D4) and, when current_pr is set, the earliest backup for current_pr (the clean
    pre-cutover snapshot before the candidate goose first opened sessions.db) are
    never removed. Best-effort: never raises.
    """
    try:
        existing = runner.listdir(BACKUPS_DIR)

        parsed: list[tuple[int, int, str]] = []
        for f in existing:
            m = BACKUP_ENTRY_RE.match(f)
            if m:
                parsed.append((int(m.group(1)), int(m.group(2)), f))
        if not parsed:
            return []

        parsed.sort(key=lambda item: (item[0], item[2]))
        db_backups = [item[2] for item in parsed]

        protected = set(protected_files or set()) & set(db_backups)
        if current_pr is not None and not isinstance(current_pr, bool):
            for _ts, pr_num, fname in parsed:
                if pr_num == int(current_pr):
                    protected.add(fname)
                    break

        keep_set = set(protected)
        remaining_slots = max(0, keep - len(keep_set))
        if remaining_slots > 0:
            unprotected = [f for f in db_backups if f not in keep_set]
            keep_set.update(unprotected[-remaining_slots:])

        to_remove = [f for f in db_backups if f not in keep_set]
        removed: list[str] = []
        for old_b in to_remove:
            path = f"{BACKUPS_DIR}/{old_b}"
            try:
                res = runner.run(["rm", "-f", path], check=False)
                if res.rc == 0:
                    removed.append(old_b)
                else:
                    log("prune", f"failed to remove backup {path} (exit {res.rc})")
            except Exception as e:
                log("prune", f"failed to remove backup {path}: {e}")

        if removed:
            log("prune", f"removed {len(removed)} old backup(s): {', '.join(removed)}")
        return removed
    except Exception as e:
        log("prune", f"backup pruning failed unexpectedly: {e}")
        return []


def prune_sync_backups(
    runner: Runner,
    keep: int = BACKUPS_KEEP,
    protected_files: Optional[set[str]] = None,
) -> list[str]:
    """Prune old sync sessions.db backups in BACKUPS_DIR, keeping newest `keep` files."""
    try:
        existing = runner.listdir(BACKUPS_DIR)
        parsed: list[tuple[int, str]] = []
        for f in existing:
            m = SYNC_BACKUP_ENTRY_RE.match(f)
            if m:
                parsed.append((int(m.group(1)), f))
        if not parsed:
            return []

        parsed.sort(key=lambda item: (item[0], item[1]))
        db_backups = [item[1] for item in parsed]

        protected = set(protected_files or set()) & set(db_backups)
        keep_set = set(protected)
        remaining_slots = max(0, keep - len(keep_set))
        if remaining_slots > 0:
            unprotected = [f for f in db_backups if f not in keep_set]
            keep_set.update(unprotected[-remaining_slots:])

        to_remove = [f for f in db_backups if f not in keep_set]
        removed: list[str] = []
        for old_b in to_remove:
            path = f"{BACKUPS_DIR}/{old_b}"
            try:
                res = runner.run(["rm", "-f", path], check=False)
                if res.rc == 0:
                    removed.append(old_b)
                else:
                    log("prune", f"failed to remove sync backup {path} (exit {res.rc})")
            except Exception as e:
                log("prune", f"failed to remove sync backup {path}: {e}")

        if removed:
            log("prune", f"removed {len(removed)} old sync backup(s): {', '.join(removed)}")
        return removed
    except Exception as e:
        log("prune", f"sync backup pruning failed unexpectedly: {e}")
        return []


def _flip_goose_link(runner: Runner, target: str) -> None:
    runner.run(["goose-link", "set", target], check=True)
    res = runner.run(["goose-link", "status"], check=True)
    cur = ""
    for line in res.stdout.splitlines():
        if line.startswith("current="):
            cur = line.split("current=", 1)[1].strip()
    if cur != target:
        raise RuntimeError(f"goose-link flip failed: current={cur} != {target}")


def _snapshot_turn_cut(runner: Runner, turn_cut_bin: Optional[str], ts: float) -> Optional[str]:
    if not turn_cut_bin:
        return None
    snap_candidate = f"/tmp/goose-cutover-turn-cut-{int(ts)}.json"
    try:
        res_s = runner.run(
            ["timeout", "30", turn_cut_bin, "snapshot-goose", "--out", snap_candidate],
            user="dev",
            check=False,
        )
        if res_s.rc == 0:
            return snap_candidate
        log("turn-cut", f"snapshot-goose exited {res_s.rc} (non-fatal)")
    except Exception as ex:
        log("turn-cut", f"snapshot-goose failed (non-fatal): {ex}")
    return None


def _send_turn_cut_notices(runner: Runner, turn_cut_bin: Optional[str], turn_cut_snap: Optional[str]) -> None:
    if not turn_cut_snap or not turn_cut_bin:
        return
    try:
        res_n = runner.run(
            ["timeout", "180", turn_cut_bin, "notify", "--snapshot", turn_cut_snap],
            user="dev",
            check=False,
        )
        if res_n.rc != 0:
            log("turn-cut", f"notify exited {res_n.rc} (non-fatal)")
    except Exception as ex:
        log("turn-cut", f"notify failed (non-fatal): {ex}")
    finally:
        runner.run(["rm", "-f", turn_cut_snap], user="dev", check=False)


def _restart_and_verify_goose_serve(
    runner: Runner,
    target: str,
    *,
    check_acp_version: bool = True,
    check_monotonic: bool = True,
) -> float:
    old_mono = 0
    if check_monotonic:
        res = runner.run(["systemctl", "show", "-p", "ExecMainStartTimestampMonotonic", "goose-serve"], check=True)
        for line in res.stdout.splitlines():
            if "ExecMainStartTimestampMonotonic=" in line:
                old_mono = int(line.split("=", 1)[1].strip())

    restarted_goose_time = runner.now()
    runner.run(["systemctl", "restart", "goose-serve"], check=True)

    # Poll curl /status up to 60s
    ok_status = False
    for _ in range(60):
        res = runner.run(["curl", "-sf", "http://127.0.0.1:4080/status"], check=False)
        if res.rc == 0:
            ok_status = True
            break
        runner.sleep(1)
    if not ok_status:
        raise RuntimeError("goose-serve failed to answer /status after restart")

    if check_monotonic:
        res = runner.run(["systemctl", "show", "-p", "ExecMainStartTimestampMonotonic", "goose-serve"], check=True)
        new_mono = 0
        for line in res.stdout.splitlines():
            if "ExecMainStartTimestampMonotonic=" in line:
                new_mono = int(line.split("=", 1)[1].strip())
        if new_mono <= old_mono:
            raise RuntimeError(f"goose-serve ExecMainStartTimestampMonotonic did not increase ({new_mono} <= {old_mono})")

    res = runner.run(["systemctl", "show", "-p", "MainPID", "goose-serve"], check=True)
    main_pid = res.stdout.split("=", 1)[1].strip()

    cmdline = runner.read_file(f"/proc/{main_pid}/cmdline")
    argv0 = cmdline.split("\0")[0]
    if argv0 != "/var/lib/goose/current/bin/goose":
        raise RuntimeError(f"MainPID {main_pid} argv0={argv0} != /var/lib/goose/current/bin/goose")

    exe = runner.readlink(f"/proc/{main_pid}/exe")
    if exe != f"{target}/bin/goose":
        raise RuntimeError(f"MainPID {main_pid} exe={exe} != {target}/bin/goose")

    if check_acp_version:
        acp_ver = get_acp_version(runner)
        expected_ver = get_candidate_upstream_version(target)
        if acp_ver != expected_ver:
            raise RuntimeError(f"ACP version {acp_ver} != expected upstream version {expected_ver}")

    return restarted_goose_time


def _check_or_restart_honkd(runner: Runner) -> bool:
    """Restart honkd only if its unit ExecStart differs from running exe; wait for readiness."""
    res = runner.run(["systemctl", "--user", "show", "-p", "ExecStart", "honkd"], user="dev", check=False)
    exec_path = ""
    for part in res.stdout.split():
        if part.startswith("path="):
            exec_path = part.split("path=", 1)[1]
    res_pid = runner.run(["systemctl", "--user", "show", "-p", "MainPID", "honkd"], user="dev", check=False)
    honkd_pid = res_pid.stdout.split("=", 1)[1].strip() if "=" in res_pid.stdout else ""
    running_honkd_exe = runner.readlink(f"/proc/{honkd_pid}/exe") if honkd_pid and runner.exists(f"/proc/{honkd_pid}/exe") else ""

    if exec_path and running_honkd_exe and exec_path != running_honkd_exe:
        runner.run(["systemctl", "--user", "restart", "honkd"], user="dev", check=True)
        for _ in range(15):
            res_j = runner.run(["journalctl", "--user-unit=honkd.service", "--since", "-30s", "-n", "20"], user="dev", check=False)
            if "listening" in res_j.stdout:
                break
            runner.sleep(2)
        return True

    for _ in range(15):
        res_j = runner.run(["journalctl", "--user-unit=honkd.service", "--since", "-30s", "-n", "20"], user="dev", check=False)
        if "Upstream control connection re-initialized successfully" in res_j.stdout:
            break
        runner.sleep(2)
    return False


def _run_pong_probe(runner: Runner, *, step_label: str = "D8", poll: bool = True, max_polls: int = 100) -> None:
    honk_bin = runner.get_env("HONK_BIN") or "/home/dev/.nix-profile/bin/honk"
    probe_model = get_probe_model(runner)
    res = runner.run([
        honk_bin,
        "launch",
        "--tag",
        "goose-upgrade",
        "--no-attach",
        "--title",
        "goose-cutover-probe",
        "--model",
        probe_model,
        "--effort",
        "off",
        "/tmp",
        "Reply with exactly: PONG",
    ], user="dev", check=True, timeout=60)

    sess_id = ""
    for part in res.stdout.split():
        if part.startswith("native="):
            sess_id = part.split("native=", 1)[1]
    if not sess_id:
        raise RuntimeError(f"Could not parse native=<id> from honk launch: {res.stdout}")

    if poll:
        log(step_label, f"Launched probe session {sess_id}, polling for turn completion")
        for _ in range(max_polls):
            res_l = runner.run([honk_bin, "list", "--json"], user="dev", check=False, timeout=30)
            try:
                s_list = json.loads(res_l.stdout)
                target_sess = next((s for s in s_list if s.get("sessionId") == sess_id), None)
                if target_sess and not target_sess.get("running") and target_sess.get("pendingRequests", 0) == 0:
                    break
            except Exception:
                pass
            runner.sleep(3)

    res_t = runner.run(["timeout", "30", honk_bin, "tail", "--text-only", sess_id], user="dev", check=False)
    if "PONG" not in res_t.stdout:
        raise RuntimeError(f"PONG not in honk output: {res_t.stdout}")


def _stall_watch_enabled(runner: Runner) -> bool:
    """sync only: GOOSE_CUTOVER_STALL_WATCH=0 on a host with no stall-watch units (gamebox)."""
    return runner.get_env("GOOSE_CUTOVER_STALL_WATCH") != "0"


def _stop_stall_watch(runner: Runner) -> bool:
    """Stop stall-watch and wait up to 10 min for its service to go idle; False if it never did."""
    runner.run(["systemctl", "--user", "stop", "stall-watch.timer", "stall-watch-wake.path"], user="dev", check=True)
    for _ in range(300):
        res = runner.run(["systemctl", "--user", "is-active", "stall-watch.service"], user="dev", check=False)
        if res.stdout.strip() not in ("active", "activating", "reloading"):
            return True
        runner.sleep(2)
    return False


def _start_stall_watch(runner: Runner) -> None:
    runner.run(["systemctl", "--user", "start", "stall-watch.timer", "stall-watch-wake.path"], user="dev", check=False)


def _wait_for_stall_watch_tick(runner: Runner, goose_restart_time: float, *, step_label: str = "D8") -> None:
    runner.run(["systemctl", "--user", "start", "stall-watch.timer", "stall-watch-wake.path"], user="dev", check=True)

    goose_restart_ms = int(goose_restart_time * 1000)
    tick_found = False
    start_sw_wait = runner.now()
    while runner.now() - start_sw_wait <= 600:
        res_j = runner.run(
            ["journalctl", "_SYSTEMD_USER_UNIT=stall-watch.service", "_UID=1000", "--since", "-10min", "-o", "cat"],
            check=False,
        )
        for line in res_j.stdout.splitlines():
            line = line.strip()
            if line.startswith('{"ts"'):
                try:
                    data = json.loads(line)
                    ts = data.get("ts", 0)
                    if ts > goose_restart_ms:
                        if not data.get("ok"):
                            raise RuntimeError(f"stall-watch tick after restart reported ok=false: {line}")
                        coord_runs = data.get("coordinator", {}).get("runs", 0)
                        log(step_label, f"stall-watch post-restart tick ok=true (coordinator.runs={coord_runs})")
                        tick_found = True
                        break
                except json.JSONDecodeError:
                    pass
        if tick_found:
            break
        runner.sleep(3)

    if not tick_found:
        raise RuntimeError("timed out waiting for stall-watch tick after goose restart")


def run_prepare(
    runner: Runner,
    pr: int,
    dry_run: bool = False,
    allow_noop: bool = False,
    resume_merged: bool = False,
) -> int:
    log("P1", f"Checking preconditions for PR #{pr}")

    # P1.1 Hostname cloudbox from /proc/sys/kernel/hostname
    hostname = runner.read_file("/proc/sys/kernel/hostname").strip()
    if hostname != "cloudbox":
        raise RuntimeError(f"Precondition failed: hostname must be cloudbox, got {hostname}")

    # P1.2 goose-link status exit 0
    res = runner.run(["goose-link", "status"], check=False)
    if res.rc != 0:
        raise RuntimeError(f"Precondition failed: goose-link status exited {res.rc}")
    current_link = "<none>"
    for line in res.stdout.splitlines():
        if line.startswith("current="):
            current_link = line.split("current=", 1)[1].strip()
    if current_link == "<none>":
        raise RuntimeError("Precondition failed: goose-link current is <none>")

    # P1.3 State file check
    if runner.exists(STATE_PATH):
        try:
            st = json.loads(runner.read_file(STATE_PATH))
            phase = st.get("phase")
            step = st.get("step")
            if resume_merged:
                if phase == "failed" and step != "merged-mismatch":
                    raise RuntimeError(f"Precondition failed: state.json is failed at {step}, not merged-mismatch")
                elif phase in ("deploying",):
                    raise RuntimeError(f"Precondition failed: state.json already in phase {phase}")
            else:
                if phase in ("prepared", "deploying", "failed"):
                    raise RuntimeError(f"Precondition failed: state.json already in phase {phase}")
        except json.JSONDecodeError:
            pass

    # P1.4 PR checks
    res = runner.run([
        "gh",
        "pr",
        "view",
        str(pr),
        "-R",
        WORKSTATION_REPO,
        "--json",
        "state,baseRefName,labels,headRefOid,files,statusCheckRollup,mergeable,mergeCommit",
    ], user="dev", check=True)
    pr_data = json.loads(res.stdout)

    pr_state = pr_data.get("state")
    if resume_merged:
        if pr_state != "MERGED":
            raise RuntimeError(f"PR state is {pr_state}, expected MERGED for --resume-merged")
    else:
        if pr_state != "OPEN":
            raise RuntimeError(f"PR state is {pr_state}, expected OPEN")

    if pr_data.get("baseRefName") != "main":
        raise RuntimeError(f"PR base is {pr_data.get('baseRefName')}, expected main")

    labels = [l.get("name") if isinstance(l, dict) else str(l) for l in pr_data.get("labels", [])]
    if "goose-upgrade" not in labels:
        raise RuntimeError("PR missing required label goose-upgrade")

    if "goose-major" in labels and "goose-major-ok" not in labels:
        raise RuntimeError("PR has label goose-major but missing goose-major-ok")

    files = [str(f.get("path") if isinstance(f, dict) else f) for f in pr_data.get("files", [])]
    non_pkgs_goose = [f for f in files if not f.startswith("pkgs/goose/")]
    if non_pkgs_goose and "goose-config-ok" not in labels:
        raise RuntimeError(f"PR changes files outside pkgs/goose/** without goose-config-ok: {non_pkgs_goose}")

    if pr_data.get("mergeable") == "CONFLICTING":
        raise RuntimeError("PR has merge conflicts (mergeable=CONFLICTING)")

    # Status checks: empty statusCheckRollup fails
    checks = pr_data.get("statusCheckRollup", [])
    if not checks:
        raise RuntimeError("PR has no status checks (statusCheckRollup is empty)")
    for check in checks:
        concl = check.get("conclusion") or check.get("state")
        status = check.get("status")
        if status in ("IN_PROGRESS", "QUEUED", "PENDING"):
            raise RuntimeError(f"PR check {check.get('name')} is pending/in-progress")
        if concl not in ("SUCCESS", "NEUTRAL", "SKIPPED"):
            raise RuntimeError(f"PR check {check.get('name')} has conclusion {concl}")

    # P1.5 Mechanical hosts-ready check
    reports_dir = runner.get_env("GOOSE_HOST_REPORTS_DIR") or DEFAULT_HOST_REPORTS_DIR
    hosts_str = runner.get_env("GOOSE_CUTOVER_HOSTS") or DEFAULT_CUTOVER_HOSTS
    hosts = [h.strip() for h in hosts_str.split(",") if h.strip()]

    # Cloudbox local check
    honk_bin = runner.get_env("HONK_BIN") or "/home/dev/.nix-profile/bin/honk"
    if not runner.exists(honk_bin):
        raise RuntimeError(f"honk binary missing at {honk_bin}")
    res = runner.run([honk_bin, "--version"], user="dev", check=False)
    if res.rc != 0:
        raise RuntimeError("cloudbox local honk --version failed")

    # Probe binary check
    probe_bin = runner.get_env("GOOSE_UPGRADE_PROBE") or "/home/dev/.nix-profile/bin/goose-upgrade-probe"
    if not runner.exists(probe_bin):
        raise RuntimeError(f"goose-upgrade-probe missing at {probe_bin}")

    # Remote reports
    now_ts = runner.now()
    min_honk_version = runner.get_env("GOOSE_MIN_HONK_VERSION")
    for host in hosts:
        report_path = f"{reports_dir}/{host}.json"
        if not runner.exists(report_path):
            raise RuntimeError(f"hosts-not-ready: {host} (report missing at {report_path})")
        try:
            rep = json.loads(runner.read_file(report_path))
        except Exception as e:
            raise RuntimeError(f"hosts-not-ready: {host} (malformed json: {e})")

        ts = rep.get("ts", 0)
        age = now_ts - ts
        if age > 26 * 3600:
            raise RuntimeError(f"hosts-not-ready: {host} (stale report: {age / 3600:.1f}h > 26h)")

        link = rep.get("link_current")
        if not link or link == "<none>":
            raise RuntimeError(f"hosts-not-ready: {host} (missing link_current)")

        honk_ver = rep.get("honk_version")
        if not honk_ver:
            raise RuntimeError(f"hosts-not-ready: {host} (missing honk_version)")
        if min_honk_version:
            if parse_version(honk_ver) < parse_version(min_honk_version):
                raise RuntimeError(f"hosts-not-ready: {host} (honk_version {honk_ver} < {min_honk_version})")

    # All hosts ready: apply label (only if not dry_run)
    if not dry_run:
        runner.run(["gh", "pr", "edit", str(pr), "-R", WORKSTATION_REPO, "--add-label", "goose-hosts-ready"], user="dev", check=True)
    else:
        log("P1", "dry-run: would apply label goose-hosts-ready")

    head_sha = pr_data.get("headRefOid", "")
    cand_link = f"{GCROOTS_DIR}/candidate-{pr}"
    top_link = f"{GCROOTS_DIR}/toplevel-{pr}"
    hm_link = f"{GCROOTS_DIR}/hm-{pr}"

    if resume_merged:
        log("P2", "Resuming merged PR: building candidate + toplevel + HM from origin/main")
        runner.run(["git", "-C", WORKSTATION_PATH, "fetch", "origin", "+refs/heads/main:refs/remotes/origin/main"], user="dev", check=True)
        new_main_sha = runner.run(["git", "-C", WORKSTATION_PATH, "rev-parse", "origin/main"], user="dev", check=True).stdout.strip()
        merge_sha = (pr_data.get("mergeCommit") or {}).get("oid") or ""
        if not merge_sha:
            raise RuntimeError("PR has no mergeCommit oid; refusing to guess the pin commit")

        wt_main = f"/tmp/goose-cutover-resume-{pr}-{int(runner.now())}"
        runner.run(["git", "-C", WORKSTATION_PATH, "worktree", "add", "--detach", wt_main, "origin/main"], user="dev", check=True)
        try:
            runner.run([
                "nix",
                "build",
                f"{wt_main}#nixosConfigurations.cloudbox.config.environment.etc.\"goose/pinned\".source",
                "--out-link",
                cand_link,
            ], user="dev", check=True)
            seed_cfp(runner, wt_main)
            runner.run([
                "nix",
                "build",
                f"{wt_main}#nixosConfigurations.cloudbox.config.system.build.toplevel",
                "--out-link",
                top_link,
            ], user="dev", check=True)
            runner.run([
                "nix",
                "build",
                f"{wt_main}#homeConfigurations.cloudbox.activationPackage",
                "--out-link",
                hm_link,
            ], user="dev", check=True)

            candidate_path = runner.readlink(cand_link)
            toplevel_path = runner.readlink(top_link)
            hm_package = runner.readlink(hm_link)
        finally:
            runner.run(["git", "-C", WORKSTATION_PATH, "worktree", "remove", "--force", wt_main], user="dev", check=False)

        # Probe candidate built from origin/main
        log("P3", "Running goose-upgrade-probe against candidate")
        res = runner.run([
            probe_bin,
            f"{candidate_path}/bin/goose",
            "--old-bin",
            "/var/lib/goose/current/bin/goose",
        ], user="dev", check=False)
        if res.rc != 0:
            lines = (res.stdout + "\n" + res.stderr).splitlines()[-40:]
            log("P3", f"Probe failed (exit {res.rc}):\n" + "\n".join(lines))
            raise RuntimeError(f"probe failed (exit {res.rc})")

        # P5 Persist
        state_data = {
            "phase": "prepared",
            "pr": pr,
            "head_sha": head_sha,
            "merge_sha": merge_sha,
            "built_from": new_main_sha,
            "old_target": current_link,
            "candidate": candidate_path,
            "toplevel": toplevel_path,
            "hm_package": hm_package,
            "old_system": "",
            "started_at": int(runner.now()),
            "step": "prepared",
        }
        runner.write_file(STATE_PATH, json.dumps(state_data))
        if not dry_run:
            prune_gcroots(runner, extra_keep_prs=[pr])
        notify(runner, "info", f"goose-cutover: PR #{pr} resumed and prepared; deploy pending", instance=f"prepare-{pr}", event="prepared")
        return 0

    # Normal Prepare:
    # P2. Candidate - Build ONLY candidate goose from merge ref for probe
    log("P2", "Fetching candidate from merge ref")
    runner.run([
        "git",
        "-C",
        WORKSTATION_PATH,
        "fetch",
        "origin",
        f"+refs/pull/{pr}/merge:refs/remotes/origin/pr/{pr}/merge",
        "+refs/heads/main:refs/remotes/origin/main",
    ], user="dev", check=True)

    parent1 = runner.run([
        "git",
        "-C",
        WORKSTATION_PATH,
        "rev-parse",
        f"refs/remotes/origin/pr/{pr}/merge^1",
    ], user="dev", check=True).stdout.strip()
    main_sha = runner.run([
        "git",
        "-C",
        WORKSTATION_PATH,
        "rev-parse",
        "origin/main",
    ], user="dev", check=True).stdout.strip()
    if parent1 != main_sha:
        raise RuntimeError(f"stale-merge-ref: merge ref parent {parent1} != origin/main {main_sha}")

    wt_dir = f"/tmp/goose-cutover-worktree-{pr}-{int(runner.now())}"
    runner.run([
        "git",
        "-C",
        WORKSTATION_PATH,
        "worktree",
        "add",
        "--detach",
        wt_dir,
        f"refs/remotes/origin/pr/{pr}/merge",
    ], user="dev", check=True)

    candidate_path = ""
    try:
        runner.run([
            "nix",
            "build",
            f"{wt_dir}#nixosConfigurations.cloudbox.config.environment.etc.\"goose/pinned\".source",
            "--out-link",
            cand_link,
        ], user="dev", check=True)
        candidate_path = runner.readlink(cand_link)
    finally:
        runner.run(["git", "-C", WORKSTATION_PATH, "worktree", "remove", "--force", wt_dir], user="dev", check=False)

    if candidate_path == current_link and not allow_noop:
        raise RuntimeError(f"noop candidate == current ({candidate_path}); use --allow-noop to proceed")

    # P3. Probe
    log("P3", "Running goose-upgrade-probe")
    res = runner.run([
        probe_bin,
        f"{candidate_path}/bin/goose",
        "--old-bin",
        "/var/lib/goose/current/bin/goose",
    ], user="dev", check=False)
    if res.rc != 0:
        lines = (res.stdout + "\n" + res.stderr).splitlines()[-40:]
        log("P3", f"Probe failed (exit {res.rc}):\n" + "\n".join(lines))
        raise RuntimeError(f"probe failed (exit {res.rc})")

    # P4. Merge & Build from origin/main
    if dry_run:
        log("P4", f"dry-run: prepare succeeded up to P3; would merge PR #{pr} and build from origin/main")
        return 0

    log("P4", f"Merging PR #{pr}")
    runner.run(["gh", "pr", "merge", str(pr), "-R", WORKSTATION_REPO, "--squash", "--match-head-commit", head_sha], user="dev", check=True)

    # Poll until MERGED
    merged = False
    for _ in range(60):
        res = runner.run(["gh", "pr", "view", str(pr), "-R", WORKSTATION_REPO, "--json", "state"], user="dev", check=True)
        if json.loads(res.stdout).get("state") == "MERGED":
            merged = True
            break
        runner.sleep(5)
    if not merged:
        raise RuntimeError(f"Timed out waiting for PR #{pr} to be MERGED")

    # Fetch mergeCommit oid
    res = runner.run(["gh", "pr", "view", str(pr), "-R", WORKSTATION_REPO, "--json", "mergeCommit"], user="dev", check=True)
    merge_sha = (json.loads(res.stdout).get("mergeCommit") or {}).get("oid") or ""

    # Fetch origin/main
    runner.run(["git", "-C", WORKSTATION_PATH, "fetch", "origin", "+refs/heads/main:refs/remotes/origin/main"], user="dev", check=True)
    new_main_sha = runner.run(["git", "-C", WORKSTATION_PATH, "rev-parse", "origin/main"], user="dev", check=True).stdout.strip()
    if not merge_sha:
        raise RuntimeError("PR has no mergeCommit oid after merge; refusing to guess the pin commit")

    # Build candidate, toplevel, HM from origin/main
    log("P4", "Building candidate + toplevel + HM from origin/main")
    wt_main = f"/tmp/goose-cutover-main-{pr}-{int(runner.now())}"
    runner.run(["git", "-C", WORKSTATION_PATH, "worktree", "add", "--detach", wt_main, "origin/main"], user="dev", check=True)

    try:
        runner.run([
            "nix",
            "build",
            f"{wt_main}#nixosConfigurations.cloudbox.config.environment.etc.\"goose/pinned\".source",
            "--out-link",
            cand_link,
        ], user="dev", check=True)
        seed_cfp(runner, wt_main)
        runner.run([
            "nix",
            "build",
            f"{wt_main}#nixosConfigurations.cloudbox.config.system.build.toplevel",
            "--out-link",
            top_link,
        ], user="dev", check=True)
        runner.run([
            "nix",
            "build",
            f"{wt_main}#homeConfigurations.cloudbox.activationPackage",
            "--out-link",
            hm_link,
        ], user="dev", check=True)

        built_candidate = runner.readlink(cand_link)
        toplevel_path = runner.readlink(top_link)
        hm_package = runner.readlink(hm_link)
    finally:
        runner.run(["git", "-C", WORKSTATION_PATH, "worktree", "remove", "--force", wt_main], user="dev", check=False)

    if built_candidate != candidate_path:
        state_data = {
            "phase": "failed",
            "step": "merged-mismatch",
            "pr": pr,
            "candidate": built_candidate,
            "toplevel": toplevel_path,
            "hm_package": hm_package,
        }
        runner.write_file(STATE_PATH, json.dumps(state_data))
        raise RuntimeError("merged-mismatch: rebuilt candidate on origin/main differs from probed candidate")

    # P5. Persist state
    log("P5", "Writing state.json")
    state_data = {
        "phase": "prepared",
        "pr": pr,
        "head_sha": head_sha,
        "merge_sha": merge_sha,
        "built_from": new_main_sha,
        "old_target": current_link,
        "candidate": candidate_path,
        "toplevel": toplevel_path,
        "hm_package": hm_package,
        "old_system": "",
        "started_at": int(runner.now()),
        "step": "prepared",
    }
    runner.write_file(STATE_PATH, json.dumps(state_data))
    prune_gcroots(runner, extra_keep_prs=[pr])
    notify(runner, "info", f"goose-cutover: PR #{pr} merged and prepared; deploy pending", instance=f"prepare-{pr}", event="prepared")
    return 0


def run_deploy(runner: Runner, dry_run: bool = False, recover: bool = False, skip_quiet: bool = False) -> int:
    unit_start = float(runner.get_env("GOOSE_CUTOVER_START_TIME") or runner.now())
    notify_instance = "deploy-nightly-1" if skip_quiet else "deploy-1"
    log("D1", "Loading state.json")
    if not runner.exists(STATE_PATH):
        raise RuntimeError(f"State file {STATE_PATH} does not exist")

    state = json.loads(runner.read_file(STATE_PATH))
    phase = state.get("phase")

    if phase == "failed":
        log("D1", f"refusing deploy: state phase is failed (requires --recover or human intervention)")
        return 1

    if recover:
        if phase != "deploying":
            raise RuntimeError(f"cannot recover: state phase is {phase}, expected deploying")
        log("recover", "Running rollback for recovering deployment")
        with runner.flock("/tmp/reset-workspace.lock", shared=True, nonblocking=True):
            return run_rollback(runner, state, "recover", "deploy --recover requested", restarted_goose=True)

    if phase != "prepared":
        raise RuntimeError(f"cannot deploy: state phase is {phase}, expected prepared (crashed run may need --recover)")

    cand = state["candidate"]
    top = state["toplevel"]
    hm = state["hm_package"]
    pr_num = state["pr"]
    for p in (cand, top, hm):
        if not p or not runner.exists(p):
            raise RuntimeError(f"GC-rooted path missing: {p}")

    # D2. Quiet window
    if skip_quiet:
        log("D2", "Skipping quiet window (nightly reset)")
    else:
        log("D2", "Checking quiet window")
    if dry_run:
        if skip_quiet:
            log("D2", "dry-run: skipping quiet check (nightly)")
        else:
            q, reason = check_quiet(runner, unit_start)
            log("D2", f"dry-run quiet check: {q} ({reason})")
        res = runner.run([f"{top}/bin/switch-to-configuration", "dry-activate"], check=False)
        log("D4", f"dry-run dry-activate exit={res.rc}")
        log("deploy", "dry-run: would acquire locks, activate, flip, restart, post-check, and persist")
        return 0

    start_wait = runner.now()
    wait_limit = 600 if skip_quiet else 7200
    restarted_goose = False
    restarted_honkd = False

    def handle_sigterm_signal(signum, frame):
        raise SigtermException("SIGTERM received during cutover")

    old_sigterm = signal.signal(signal.SIGTERM, handle_sigterm_signal)

    # Main quiet & lock acquisition loop
    try:
        blockers: dict[str, int] = {}
        last_kind = None
        while True:
            if runner.now() - start_wait > wait_limit:
                summary = ", ".join(f"{k}: {v}" for k, v in sorted(blockers.items(), key=lambda kv: -kv[1])) or "none"
                if skip_quiet:
                    log("D3", f"nightly deploy timed out waiting for locks after 10m; blockers: {summary}")
                    notify(runner, "warning", f"goose-cutover: nightly deploy timed out waiting for locks after 10m; deploy remains prepared (blockers: {summary})", instance=notify_instance, event="lock-timeout")
                else:
                    log("D2", f"quiet window timed out after 2h; blocking polls by reason: {summary}")
                    notify(runner, "warning", f"goose-cutover: quiet window timed out after 2h; deploy remains prepared (blockers: {summary})", instance=notify_instance, event="quiet-timeout")
                return 0

            if not skip_quiet:
                q, reason = check_quiet(runner, unit_start)
                if not q:
                    kind = quiet_reason_kind(reason)
                    blockers[kind] = blockers.get(kind, 0) + 1
                    if kind != last_kind:
                        log("D2", f"not quiet: {reason}")
                        last_kind = kind
                    if "less than 60 min of TimeoutStartSec remaining" in reason:
                        log("D2", f"refusing deploy: {reason}")
                        notify(runner, "warning", f"goose-cutover: {reason}; deploy remains prepared", instance=notify_instance, event="timeout-refusal")
                        return 0
                    runner.sleep(30)
                    continue

            # Attempt D3 locks
            try:
                with runner.flock("/tmp/reset-workspace.lock", shared=True, nonblocking=True):
                    try:
                        with runner.hold_dev_lock("/run/user/1000/pull-workstation.lock"):
                            try:
                                runner.run(["systemctl", "--user", "stop", "stall-watch.timer", "stall-watch-wake.path"], user="dev", check=True)

                                # Wait until inactive (fails if active/activating/reloading after 10 min)
                                stopped = False
                                for _ in range(300):
                                    res = runner.run(["systemctl", "--user", "is-active", "stall-watch.service"], user="dev", check=False)
                                    if res.stdout.strip() not in ("active", "activating", "reloading"):
                                        stopped = True
                                        break
                                    runner.sleep(2)

                                if not stopped:
                                    log("D3", "stall-watch.service failed to stop within 10 min; pre-D5 clean refusal")
                                    notify(runner, "warning", "goose-cutover: stall-watch failed to stop; deploy remains prepared", instance=notify_instance, event="stall-watch-timeout")
                                    return 0

                                # D3 Reconcile main
                                runner.run([
                                    "git",
                                    "-C",
                                    WORKSTATION_PATH,
                                    "fetch",
                                    "origin",
                                    "+refs/heads/main:refs/remotes/origin/main",
                                ], user="dev", check=True)
                                current_main = runner.run(["git", "-C", WORKSTATION_PATH, "rev-parse", "origin/main"], user="dev", check=True).stdout.strip()
                                built_from = state.get("built_from") or state.get("merge_sha")
                                if current_main != built_from:
                                    log("D3", f"origin/main moved ({built_from} -> {current_main}), rebuilding at origin/main")
                                    wt_main = f"/tmp/goose-cutover-deploy-{pr_num}-{int(runner.now())}"
                                    runner.run(["git", "-C", WORKSTATION_PATH, "worktree", "add", "--detach", wt_main, "origin/main"], user="dev", check=True)
                                    cand_link = f"{GCROOTS_DIR}/candidate-{pr_num}"
                                    top_link = f"{GCROOTS_DIR}/toplevel-{pr_num}"
                                    hm_link = f"{GCROOTS_DIR}/hm-{pr_num}"
                                    cand_tmp = f"{cand_link}.reconcile"
                                    top_tmp = f"{top_link}.reconcile"
                                    hm_tmp = f"{hm_link}.reconcile"
                                    try:
                                        try:
                                            runner.run([
                                                "nix",
                                                "build",
                                                f"{wt_main}#nixosConfigurations.cloudbox.config.environment.etc.\"goose/pinned\".source",
                                                "--out-link",
                                                cand_tmp,
                                            ], user="dev", check=True)
                                            seed_cfp(runner, wt_main)
                                            runner.run([
                                                "nix",
                                                "build",
                                                f"{wt_main}#nixosConfigurations.cloudbox.config.system.build.toplevel",
                                                "--out-link",
                                                top_tmp,
                                            ], user="dev", check=True)
                                            runner.run([
                                                "nix",
                                                "build",
                                                f"{wt_main}#homeConfigurations.cloudbox.activationPackage",
                                                "--out-link",
                                                hm_tmp,
                                            ], user="dev", check=True)
                                            new_cand = runner.readlink(cand_tmp)
                                            new_top = runner.readlink(top_tmp)
                                            new_hm = runner.readlink(hm_tmp)
                                        finally:
                                            runner.run(["git", "-C", WORKSTATION_PATH, "worktree", "remove", "--force", wt_main], user="dev", check=False)

                                        if new_cand != cand:
                                            non_goose_only = False
                                            if built_from:
                                                diff_res = runner.run([
                                                    "git",
                                                    "-C",
                                                    WORKSTATION_PATH,
                                                    "diff",
                                                    "--no-renames",
                                                    "-z",
                                                    "--name-only",
                                                    f"{built_from}..{current_main}",
                                                ], user="dev", check=False)
                                                if diff_res.rc == 0:
                                                    changed_files = [f for f in diff_res.stdout.split("\0") if f]
                                                    non_goose_only = len(changed_files) > 0 and all(not f.startswith("pkgs/goose/") for f in changed_files)

                                            if not non_goose_only:
                                                log("D3", f"origin/main candidate changed ({cand} -> {new_cand}); setting phase=failed step=merged-mismatch")
                                                state["phase"] = "failed"
                                                state["step"] = "merged-mismatch"
                                                runner.write_file(STATE_PATH, json.dumps(state))
                                                notify(runner, "error", f"goose-cutover: candidate changed on origin/main; deploy aborted (use prepare --resume-merged)", instance=notify_instance, event="merged-mismatch")
                                                return 1

                                            log("D3", f"origin/main candidate changed ({cand} -> {new_cand}) with no pkgs/goose/** changes; re-running goose-upgrade-probe")
                                            probe_bin = runner.get_env("GOOSE_UPGRADE_PROBE") or "/home/dev/.nix-profile/bin/goose-upgrade-probe"
                                            if not runner.exists(probe_bin):
                                                raise RuntimeError(f"goose-upgrade-probe missing at {probe_bin}")
                                            res_probe = runner.run([
                                                probe_bin,
                                                f"{new_cand}/bin/goose",
                                                "--old-bin",
                                                "/var/lib/goose/current/bin/goose",
                                            ], user="dev", check=False)
                                            if res_probe.rc != 0:
                                                lines = (res_probe.stdout + "\n" + res_probe.stderr).splitlines()[-40:]
                                                log("D3", f"Re-probe failed (exit {res_probe.rc}):\n" + "\n".join(lines))
                                                raise RuntimeError(f"D3 re-probe failed after non-goose main drift (exit {res_probe.rc})")
                                            state["candidate"] = new_cand
                                            cand = new_cand

                                        runner.replace_link(cand_tmp, cand_link)
                                        runner.replace_link(top_tmp, top_link)
                                        runner.replace_link(hm_tmp, hm_link)
                                        state["toplevel"] = new_top
                                        state["hm_package"] = new_hm
                                        state["built_from"] = current_main
                                        top = new_top
                                        hm = new_hm
                                        runner.write_file(STATE_PATH, json.dumps(state))
                                    finally:
                                        for tmp_link in (cand_tmp, top_tmp, hm_tmp):
                                            runner.unlink(tmp_link)

                                if not skip_quiet:
                                    q, reason = check_quiet(runner, unit_start)
                                    if not q:
                                        log("D3", f"quiet re-check failed after locking ({reason}); returning to D2 polling")
                                        runner.sleep(30)
                                        continue

                                # D4. Gate + backup
                                log("D4", "Gate + backup")
                                res = runner.run([f"{top}/bin/switch-to-configuration", "dry-activate"], check=True)
                                out_text = f"{res.stdout}\n{res.stderr}"
                                for line in out_text.splitlines():
                                    if "would stop" in line or "would restart" in line:
                                        for unit in line.split()[5:]:
                                            u = unit.strip(",.")
                                            if u and u not in ("systemd-tmpfiles-resetup.service", "systemd-tmpfiles-setup.service"):
                                                if u == "lgtm-run.service":
                                                    for _ in range(150):
                                                        c = runner.run(["systemctl", "is-active", "lgtm-run.service"], check=False)
                                                        if c.stdout.strip() not in ("active", "activating", "reloading"):
                                                            break
                                                        runner.sleep(2)
                                                else:
                                                    log("D4", f"dry-activate would stop/restart unallowed unit: {u}; pre-D5 refusal")
                                                    notify(runner, "warning", f"goose-cutover: dry-activate refused unit {u}; deploy remains prepared", instance=notify_instance, event="gate-refusal")
                                                    return 0

                                # Backup sessions.db
                                utc_ts = int(runner.now())
                                backup_file = f"{BACKUPS_DIR}/sessions-{utc_ts}-pr{pr_num}.db"
                                try:
                                    runner.run(["sqlite3", "/home/dev/.local/share/goose/sessions/sessions.db", f".backup {backup_file}"], check=True)
                                except Exception as e:
                                    log("D4", f"backup failed: {e}; pre-D5 refusal")
                                    notify(runner, "warning", "goose-cutover: sessions.db backup failed; deploy remains prepared", instance=notify_instance, event="backup-failed")
                                    return 0

                                # Keep newest BACKUPS_KEEP (plus earliest snapshot for this PR on retries)
                                prune_backups(runner, protected_files={os.path.basename(backup_file)}, current_pr=pr_num)

                                old_sys = runner.run(["readlink", "-f", "/nix/var/nix/profiles/system"], check=True).stdout.strip()
                                state["old_system"] = old_sys
                                runner.write_file(STATE_PATH, json.dumps(state))

                                if skip_quiet and runner.now() - start_wait > 2700:
                                    log("D4", "nightly deploy exceeded 45m pre-D5 budget; deferring so nightly reset can run")
                                    notify(runner, "warning", "goose-cutover: nightly deploy exceeded 45m pre-D5 budget; deploy remains prepared", instance=notify_instance, event="nightly-budget-exceeded")
                                    return 0

                            except (Exception, SigtermException) as e:
                                log("D3/D4", f"pre-D5 failure: {e}; restoring prepared state")
                                state["phase"] = "prepared"
                                runner.write_file(STATE_PATH, json.dumps(state))
                                notify(runner, "warning", f"goose-cutover: pre-D5 failure ({e}); deploy remains prepared", instance=notify_instance, event="pre-d5-failure")
                                return 0

                            # Immediately before D5: write phase=deploying
                            state["phase"] = "deploying"
                            state["step"] = "deploying"
                            runner.write_file(STATE_PATH, json.dumps(state))

                            turn_cut_snap: Optional[str] = None
                            turn_cut_bin = runner.get_env("GOOSE_CUTOVER_TURN_CUT_NOTICE") if skip_quiet else None

                            def send_turn_cut_notices() -> None:
                                _send_turn_cut_notices(runner, turn_cut_bin, turn_cut_snap)

                            # Execution D5-D8 (any failure past this point triggers rollback)
                            try:
                                # D5. Activate
                                log("D5", "Activating new system and home-manager")
                                state["step"] = "activate"
                                runner.write_file(STATE_PATH, json.dumps(state))
                                runner.run(["nix-env", "-p", "/nix/var/nix/profiles/system", "--set", top], check=True)
                                runner.run([f"{top}/bin/switch-to-configuration", "switch"], check=True)
                                runner.run([f"{hm}/activate"], user="dev", check=True)

                                # D6. Flip
                                log("D6", "Flipping goose-link")
                                state["step"] = "flip"
                                runner.write_file(STATE_PATH, json.dumps(state))
                                _flip_goose_link(runner, cand)

                                # D7. Restart
                                log("D7", "Restarting goose-serve")
                                state["step"] = "restart"
                                runner.write_file(STATE_PATH, json.dumps(state))

                                restarted_goose = True
                                turn_cut_snap = _snapshot_turn_cut(runner, turn_cut_bin, runner.now())
                                restarted_goose_time = _restart_and_verify_goose_serve(runner, cand)
                                expected_ver = get_candidate_upstream_version(cand)

                                if _check_or_restart_honkd(runner):
                                    restarted_honkd = True

                                # D8. Post-checks
                                log("D8", "Running post-checks")
                                state["step"] = "post-checks"
                                runner.write_file(STATE_PATH, json.dumps(state))

                                _run_pong_probe(runner, step_label="D8", poll=True)
                                _wait_for_stall_watch_tick(runner, restarted_goose_time, step_label="D8")

                                # D9. Success
                                log("D9", "Cutover successful")
                                prev_deployed_pr = _read_pr_from_json(runner, DEPLOYED_PATH)
                                state["phase"] = "deployed"
                                state["step"] = "deployed"
                                runner.write_file(STATE_PATH, json.dumps(state))

                                deployed_data = {
                                    "pr": state["pr"],
                                    "merge_sha": state["merge_sha"],
                                    "store_path": cand,
                                    "version": expected_ver,
                                    "ts": int(runner.now()),
                                }
                                runner.write_file(DEPLOYED_PATH, json.dumps(deployed_data))
                                prune_gcroots(runner, extra_keep_prs=[state["pr"], prev_deployed_pr])
                                send_turn_cut_notices()
                                notify(runner, "info", f"goose-cutover: PR #{state['pr']} live: {state['old_target']} -> {cand}", instance=notify_instance, event="deployed")
                                return 0

                            except (Exception, SigtermException) as e:
                                log("deploy", f"Deploy failed during {state.get('step')}: {e}")
                                rb_rc = run_rollback(runner, state, state.get("step", "unknown"), str(e), restarted_goose, restarted_honkd)
                                send_turn_cut_notices()
                                return rb_rc

                    except BlockingIOError:
                        log("D3", "pull-workstation.lock busy; retrying")
                        blockers["pull-workstation.lock busy"] = blockers.get("pull-workstation.lock busy", 0) + 1
                        runner.run(["systemctl", "--user", "start", "stall-watch.timer", "stall-watch-wake.path"], user="dev", check=False)
                        runner.sleep(30)
                        continue
                    finally:
                        runner.run(["systemctl", "--user", "start", "stall-watch.timer", "stall-watch-wake.path"], user="dev", check=False)

            except BlockingIOError:
                log("D3", "reset-workspace.lock busy; retrying")
                blockers["reset-workspace.lock busy"] = blockers.get("reset-workspace.lock busy", 0) + 1
                runner.sleep(30)
                continue

    finally:
        signal.signal(signal.SIGTERM, old_sigterm)


def run_rollback(
    runner: Runner,
    state: dict[str, Any],
    failing_step: str,
    detail: str,
    restarted_goose: bool = False,
    restarted_honkd: bool = False,
) -> int:
    log("rollback", f"Rolling back to old target {state.get('old_target')}")
    old_target = state.get("old_target")
    pr = state.get("pr")
    merge_sha = state.get("merge_sha")

    try:
        # 1. goose-link set <old_target>
        if not old_target:
            raise RuntimeError("old_target missing from state")
        runner.run(["goose-link", "set", old_target], check=True)

        # 2. Restart goose-serve if needed
        if restarted_goose:
            restarted_goose = True
            runner.run(["systemctl", "restart", "goose-serve"], check=True)
            # Poll /status up to 60s
            ok_status = False
            for _ in range(60):
                res = runner.run(["curl", "-sf", "http://127.0.0.1:4080/status"], check=False)
                if res.rc == 0:
                    ok_status = True
                    break
                runner.sleep(1)
            if not ok_status:
                raise RuntimeError("goose-serve failed to answer /status after rollback restart")

            # Verify MainPID argv0 and exe link
            res_pid = runner.run(["systemctl", "show", "-p", "MainPID", "goose-serve"], check=True)
            main_pid = res_pid.stdout.split("=", 1)[1].strip()
            cmdline = runner.read_file(f"/proc/{main_pid}/cmdline")
            argv0 = cmdline.split("\0")[0]
            if argv0 != "/var/lib/goose/current/bin/goose":
                raise RuntimeError(f"MainPID {main_pid} argv0={argv0} != /var/lib/goose/current/bin/goose")
            exe = runner.readlink(f"/proc/{main_pid}/exe")
            if exe != f"{old_target}/bin/goose":
                raise RuntimeError(f"MainPID {main_pid} exe={exe} != {old_target}/bin/goose")

        if restarted_honkd:
            runner.run(["systemctl", "--user", "restart", "honkd"], user="dev", check=False)

        # 4. Control check: run D8(a) PONG against old binary
        control_passed = False
        try:
            honk_bin = runner.get_env("HONK_BIN") or "/home/dev/.nix-profile/bin/honk"
            res = runner.run([
                honk_bin,
                "launch",
                "--tag",
                "goose-upgrade",
                "--no-attach",
                "--title",
                "goose-cutover-probe",
                "--model",
                get_probe_model(runner),
                "--effort",
                "off",
                "/tmp",
                "Reply with exactly: PONG",
            ], user="dev", check=True)
            sess_id = ""
            for part in res.stdout.split():
                if part.startswith("native="):
                    sess_id = part.split("native=", 1)[1]
            if sess_id:
                res_t = runner.run(["timeout", "30", honk_bin, "tail", "--text-only", sess_id], user="dev", check=False)
                if "PONG" in res_t.stdout:
                    control_passed = True
        except Exception as e:
            log("rollback", f"Control check failed: {e}")

        if not control_passed:
            log("rollback", "Control check failed; failure appears environmental")
            notify(
                runner,
                "warning",
                f"goose-cutover: rolled back, failure looks environmental ({failing_step}: {detail}); pin left merged; rerun deploy",
                instance=f"deploy-{pr}",
                event="environmental-rollback",
            )
            state["phase"] = "prepared"
            state["step"] = "prepared"
            runner.write_file(STATE_PATH, json.dumps(state))
            return 1

        # 5. Control passed -> open revert PR
        log("rollback", "Control check passed; opening revert PR")
        wt_dir = f"/tmp/goose-revert-worktree-{pr}-{int(runner.now())}"
        runner.run(["git", "-C", WORKSTATION_PATH, "worktree", "add", "--detach", wt_dir, "origin/main"], user="dev", check=True)
        revert_url = ""
        try:
            runner.run(["git", "-C", wt_dir, "revert", "--no-edit", str(merge_sha)], user="dev", check=True)
            branch = f"goose-cutover-revert-{pr}"
            runner.run(["git", "-C", wt_dir, "push", "origin", f"HEAD:refs/heads/{branch}"], user="dev", check=True)
            body = f"Failing step: {failing_step}\nDetail: {redact(detail)}"
            res = runner.run([
                "gh",
                "pr",
                "create",
                "-R",
                WORKSTATION_REPO,
                "--base",
                "main",
                "--head",
                branch,
                "--label",
                "goose-revert",
                "--title",
                f"Revert PR #{pr}",
                "--body",
                body,
            ], user="dev", check=True, cwd=wt_dir)
            revert_url = res.stdout.strip()
        finally:
            runner.run(["git", "-C", WORKSTATION_PATH, "worktree", "remove", "--force", wt_dir], user="dev", check=False)

        state["phase"] = "rolled-back"
        state["step"] = "rolled-back"
        runner.write_file(STATE_PATH, json.dumps(state))
        notify(
            runner,
            "error",
            f"goose-cutover: deploy failed at {failing_step}; rolled back and opened revert PR: {revert_url}",
            instance=f"deploy-{pr}",
            event="rolled-back",
        )
        return 1

    except Exception as e:
        log("rollback", f"Rollback step failed: {e}")
        notify(runner, "error", f"ROLLBACK FAILED at {failing_step}; goose-serve state unknown", instance=f"deploy-{pr}", event="rollback-failed")
        state["phase"] = "failed"
        state["step"] = f"rollback-failed-{failing_step}"
        runner.write_file(STATE_PATH, json.dumps(state))
        return 3


def run_sync_rollback(
    runner: Runner,
    old_target: str,
    cand: str,
    failing_step: str,
    detail: str,
    restarted_goose: bool,
    restarted_honkd: bool,
    sync_state: dict[str, Any],
    notify_instance: str,
    nightly: bool = False,
) -> int:
    host = runner.get_env("GOOSE_CUTOVER_HOST") or "host"
    log("sync-rollback", f"Rolling back to old target {old_target}")
    try:
        runner.run(["goose-link", "set", old_target], check=True)

        if restarted_goose:
            _restart_and_verify_goose_serve(
                runner,
                old_target,
                check_acp_version=False,
                check_monotonic=False,
            )

        if restarted_honkd:
            runner.run(["systemctl", "--user", "restart", "honkd"], user="dev", check=False)

        # During nightly sync, avoid a slow control-probe loop inside the reset
        # window: restore old_target immediately and abort-and-retry-next-night
        # on probe/stall-watch failures (blacklist only on hard flip/restart failures).
        if nightly:
            if failing_step in ("pong-probe", "stall-watch-check"):
                log("sync-rollback", f"Nightly {failing_step} failed; restored {old_target} and will retry next night")
                sync_state["phase"] = "probe-aborted"
                sync_state["step"] = failing_step
                sync_state["last_error"] = f"{failing_step}: {redact(detail)}"
                sync_state["ts"] = int(runner.now())
                runner.write_file(SYNC_STATE_PATH, json.dumps(sync_state))
                notify(
                    runner,
                    "warning",
                    f"goose-cutover sync ({host}): nightly {failing_step} failed ({detail}); restored {old_target}, will retry next night",
                    instance=notify_instance,
                    event="probe-aborted",
                )
                return 1

            log("sync-rollback", f"Nightly {failing_step} failed; restored {old_target} and marking candidate failed")
            sync_state["phase"] = "rolled-back"
            sync_state["step"] = failing_step
            sync_state["failed_candidate"] = cand
            sync_state["last_error"] = f"{failing_step}: {redact(detail)}"
            sync_state["ts"] = int(runner.now())
            runner.write_file(SYNC_STATE_PATH, json.dumps(sync_state))
            notify(
                runner,
                "error",
                f"goose-cutover sync ({host}): failed at {failing_step} ({detail}); rolled back to {old_target}; skipping {cand} until pin changes or --force",
                instance=notify_instance,
                event="rolled-back",
            )
            return 1

        control_passed = False
        try:
            _run_pong_probe(runner, step_label="sync-rollback", poll=True)
            control_passed = True
        except Exception as e:
            log("sync-rollback", f"Control check failed: {e}")

        if not control_passed or failing_step == "stall-watch-check":
            reason_note = (
                "stall-watch check failed (may be unrelated to goose)"
                if failing_step == "stall-watch-check"
                else "failure looks environmental"
            )
            log("sync-rollback", f"Treating rollback as environmental ({reason_note})")
            sync_state["phase"] = "environmental-rollback"
            sync_state["step"] = failing_step
            sync_state["last_error"] = f"{failing_step}: {redact(detail)}"
            sync_state["ts"] = int(runner.now())
            runner.write_file(SYNC_STATE_PATH, json.dumps(sync_state))
            notify(
                runner,
                "warning",
                f"goose-cutover sync ({host}): rolled back to {old_target}; {reason_note} ({failing_step}: {detail}); will retry next night",
                instance=notify_instance,
                event="environmental-rollback",
            )
            return 1

        log("sync-rollback", "Control check passed; marking candidate failed until pin changes or --force")
        sync_state["phase"] = "rolled-back"
        sync_state["step"] = failing_step
        sync_state["failed_candidate"] = cand
        sync_state["last_error"] = f"{failing_step}: {redact(detail)}"
        sync_state["ts"] = int(runner.now())
        runner.write_file(SYNC_STATE_PATH, json.dumps(sync_state))
        notify(
            runner,
            "error",
            f"goose-cutover sync ({host}): failed at {failing_step} ({detail}); rolled back to {old_target}; skipping {cand} until pin changes or --force",
            instance=notify_instance,
            event="rolled-back",
        )
        return 1

    except Exception as e:
        log("sync-rollback", f"Rollback step failed: {e}")
        sync_state["phase"] = "rollback-failed"
        sync_state["step"] = f"rollback-failed-{failing_step}"
        sync_state["last_error"] = redact(str(e))
        sync_state["ts"] = int(runner.now())
        runner.write_file(SYNC_STATE_PATH, json.dumps(sync_state))
        notify(
            runner,
            "error",
            f"goose-cutover sync ({host}): ROLLBACK FAILED at {failing_step}; goose-serve state unknown",
            instance=notify_instance,
            event="rollback-failed",
        )
        return 3


def run_sync(
    runner: Runner,
    dry_run: bool = False,
    nightly: bool = False,
    force: bool = False,
) -> int:
    """Sync /var/lib/goose/current to the pinned goose on origin/main (for follower hosts like devbox).

    Realises packages.<system>.goose from a detached worktree at origin/main
    (no unattended nixos-rebuild), flips goose-link, restarts and verifies
    goose-serve, probes via honk and stall-watch, and rolls back automatically
    on failure without opening a revert PR.
    """
    notify_instance = "sync-nightly-1" if nightly else "sync-1"
    host = runner.get_env("GOOSE_CUTOVER_HOST") or "host"
    system = runner.get_env("GOOSE_CUTOVER_SYSTEM") or "aarch64-linux"
    start_wait = runner.now()
    stall_watch = _stall_watch_enabled(runner)
    if not stall_watch:
        log("S1", "GOOSE_CUTOVER_STALL_WATCH=0: no stall-watch on this host; not stopping, waiting for or checking it")

    log("S1", "Checking current goose-link target")
    res_status = runner.run(["goose-link", "status"], check=True)
    old_target = ""
    prev_target = ""
    for line in res_status.stdout.splitlines():
        if line.startswith("current="):
            old_target = line.split("current=", 1)[1].strip()
        elif line.startswith("previous="):
            prev_target = line.split("previous=", 1)[1].strip()
    if not old_target or old_target == "<none>":
        raise RuntimeError(f"goose-link status returned no current target: {res_status.stdout.strip()}")

    sync_state: dict[str, Any] = {}
    if runner.exists(SYNC_STATE_PATH):
        try:
            sync_state = json.loads(runner.read_file(SYNC_STATE_PATH))
        except Exception:
            sync_state = {}

    def handle_sigterm_signal(signum, frame):
        raise SigtermException("SIGTERM received during goose sync")

    old_sigterm = signal.signal(signal.SIGTERM, handle_sigterm_signal)
    wait_limit = 120 if nightly else 600
    build_timeout = 180 if nightly else 900
    pre_flip_budget = 300 if nightly else 2700
    restarted_goose = False
    restarted_honkd = False
    turn_cut_snap: Optional[str] = None
    turn_cut_bin = runner.get_env("GOOSE_CUTOVER_TURN_CUT_NOTICE")

    try:
        # Realise pinned goose from origin/main in a detached worktree
        log("S1", "Fetching origin/main and realising pinned goose")
        try:
            runner.run([
                "git",
                "-C",
                WORKSTATION_PATH,
                "fetch",
                "origin",
                "+refs/heads/main:refs/remotes/origin/main",
            ], user="dev", check=True, timeout=60)
            main_sha = runner.run(
                ["git", "-C", WORKSTATION_PATH, "rev-parse", "origin/main"],
                user="dev",
                check=True,
            ).stdout.strip()

            wt_sync = f"/tmp/goose-cutover-sync-{int(runner.now())}"
            sync_link = f"{GCROOTS_DIR}/sync-pinned"
            runner.run(
                ["git", "-C", WORKSTATION_PATH, "worktree", "add", "--detach", wt_sync, "origin/main"],
                user="dev",
                check=True,
            )
            try:
                runner.run([
                    "nix",
                    "build",
                    f"{wt_sync}#packages.{system}.goose",
                    "--out-link",
                    sync_link,
                ], user="dev", check=True, timeout=build_timeout)
                cand = runner.readlink(sync_link)
            finally:
                runner.run(["git", "-C", WORKSTATION_PATH, "worktree", "remove", "--force", wt_sync], user="dev", check=False)
        except (Exception, SigtermException) as e:
            log("S1", f"Failed to realise pinned goose: {e}")
            sync_state["phase"] = "pre-flip-failed"
            sync_state["step"] = "realise"
            sync_state["last_error"] = redact(str(e))
            sync_state["ts"] = int(runner.now())
            runner.write_file(SYNC_STATE_PATH, json.dumps(sync_state))
            notify(
                runner,
                "warning",
                f"goose-cutover sync ({host}): failed before flip while realising pin ({e}); running goose unchanged",
                instance=notify_instance,
                event="pre-flip-failed",
            )
            return 1

        if cand == old_target:
            log("S1", f"Already on pinned goose ({cand}); nothing to do")
            return 0

        if not force and sync_state.get("failed_candidate") == cand:
            log("S1", f"Skipping previously failed candidate {cand} (use --force to retry)")
            return 0

        is_env_retry = (
            sync_state.get("phase") in ("environmental-rollback", "probe-aborted")
            and sync_state.get("candidate") == cand
        )
        if not force and prev_target == cand and not is_env_retry:
            log("S1", f"Skipping candidate {cand} because goose-link previous points to it (rolled back); use --force to reinstall")
            return 0

        if dry_run:
            log("S1", f"dry-run: would sync goose {old_target} -> {cand} (origin/main={main_sha})")
            return 0

        lock_wait_start = runner.now()
        blockers: dict[str, int] = {}
        while True:
            if runner.now() - lock_wait_start > wait_limit:
                summary = ", ".join(f"{k}: {v}" for k, v in sorted(blockers.items(), key=lambda kv: -kv[1])) or "none"
                wait_mins = max(1, wait_limit // 60)
                log("S2", f"sync timed out waiting for locks after {wait_mins}m; blockers: {summary}")
                notify(
                    runner,
                    "warning",
                    f"goose-cutover sync ({host}): timed out waiting for locks after {wait_mins}m (blockers: {summary}); will retry next night",
                    instance=notify_instance,
                    event="lock-timeout",
                )
                return 0

            try:
                with runner.flock("/tmp/reset-workspace.lock", shared=True, nonblocking=True):
                    try:
                        with runner.hold_dev_lock("/run/user/1000/pull-workstation.lock"):
                            try:
                                stopped = _stop_stall_watch(runner) if stall_watch else True

                                if not stopped:
                                    log("S2", "stall-watch.service failed to stop within 10 min; pre-flip refusal")
                                    notify(
                                        runner,
                                        "warning",
                                        f"goose-cutover sync ({host}): stall-watch failed to stop; will retry next night",
                                        instance=notify_instance,
                                        event="stall-watch-timeout",
                                    )
                                    return 0

                                # S3. Backup sessions.db
                                sessions_db = "/home/dev/.local/share/goose/sessions/sessions.db"
                                if runner.exists(sessions_db):
                                    utc_ts = int(runner.now())
                                    backup_file = f"{BACKUPS_DIR}/sessions-{utc_ts}-sync.db"
                                    try:
                                        runner.run(["sqlite3", sessions_db, f".backup {backup_file}"], check=True)
                                    except Exception as e:
                                        log("S3", f"backup failed: {e}; pre-flip refusal")
                                        notify(
                                            runner,
                                            "warning",
                                            f"goose-cutover sync ({host}): sessions.db backup failed; will retry next night",
                                            instance=notify_instance,
                                            event="backup-failed",
                                        )
                                        return 0
                                    prune_sync_backups(runner, protected_files={os.path.basename(backup_file)})

                                if nightly and runner.now() - start_wait > pre_flip_budget:
                                    budget_mins = max(1, pre_flip_budget // 60)
                                    log("S3", f"nightly sync exceeded {budget_mins}m pre-flip budget; deferring so nightly reset can run")
                                    notify(
                                        runner,
                                        "warning",
                                        f"goose-cutover sync ({host}): exceeded {budget_mins}m pre-flip budget; will retry next night",
                                        instance=notify_instance,
                                        event="nightly-budget-exceeded",
                                    )
                                    return 0

                            except (Exception, SigtermException) as e:
                                log("S2/S3", f"pre-flip failure: {e}")
                                notify(
                                    runner,
                                    "warning",
                                    f"goose-cutover sync ({host}): pre-flip failure ({e}); will retry next night",
                                    instance=notify_instance,
                                    event="pre-flip-failure",
                                )
                                return 0

                            # S4. Flip, restart, verify, probe (any failure triggers rollback)
                            sync_state = {
                                "phase": "syncing",
                                "step": "flip",
                                "candidate": cand,
                                "old_target": old_target,
                                "main_sha": main_sha,
                                "ts": int(runner.now()),
                            }
                            runner.write_file(SYNC_STATE_PATH, json.dumps(sync_state))

                            try:
                                log("S4", f"Flipping goose-link to {cand}")
                                _flip_goose_link(runner, cand)

                                log("S4", "Restarting goose-serve")
                                sync_state["step"] = "restart"
                                runner.write_file(SYNC_STATE_PATH, json.dumps(sync_state))
                                restarted_goose = True
                                turn_cut_snap = _snapshot_turn_cut(runner, turn_cut_bin, runner.now())
                                restarted_goose_time = _restart_and_verify_goose_serve(runner, cand)
                                expected_ver = get_candidate_upstream_version(cand)

                                if _check_or_restart_honkd(runner):
                                    restarted_honkd = True

                                log("S4", "Running PONG probe")
                                sync_state["step"] = "pong-probe"
                                runner.write_file(SYNC_STATE_PATH, json.dumps(sync_state))
                                _run_pong_probe(runner, step_label="S4", poll=True, max_polls=20 if nightly else 100)

                                if stall_watch:
                                    log("S4", "Checking stall-watch post-restart tick")
                                    sync_state["step"] = "stall-watch-check"
                                    runner.write_file(SYNC_STATE_PATH, json.dumps(sync_state))
                                    _wait_for_stall_watch_tick(runner, restarted_goose_time, step_label="S4")

                                log("S4", "Sync successful")
                                sync_state = {
                                    "phase": "synced",
                                    "step": "synced",
                                    "store_path": cand,
                                    "old_target": old_target,
                                    "version": expected_ver,
                                    "main_sha": main_sha,
                                    "ts": int(runner.now()),
                                }
                                runner.write_file(SYNC_STATE_PATH, json.dumps(sync_state))
                                _send_turn_cut_notices(runner, turn_cut_bin, turn_cut_snap)
                                notify(
                                    runner,
                                    "info",
                                    f"goose-cutover sync ({host}): live: {old_target} -> {cand}",
                                    instance=notify_instance,
                                    event="synced",
                                )
                                return 0

                            except (Exception, SigtermException) as e:
                                log("sync", f"Sync failed during {sync_state.get('step')}: {e}")
                                rb_rc = run_sync_rollback(
                                    runner,
                                    old_target,
                                    cand,
                                    sync_state.get("step", "unknown"),
                                    str(e),
                                    restarted_goose,
                                    restarted_honkd,
                                    sync_state,
                                    notify_instance,
                                    nightly=nightly,
                                )
                                _send_turn_cut_notices(runner, turn_cut_bin, turn_cut_snap)
                                return rb_rc

                    except BlockingIOError:
                        log("S2", "pull-workstation.lock busy; retrying")
                        blockers["pull-workstation.lock busy"] = blockers.get("pull-workstation.lock busy", 0) + 1
                        if stall_watch:
                            _start_stall_watch(runner)
                        runner.sleep(30)
                        continue
                    finally:
                        if stall_watch:
                            _start_stall_watch(runner)

            except BlockingIOError:
                log("S2", "reset-workspace.lock busy; retrying")
                blockers["reset-workspace.lock busy"] = blockers.get("reset-workspace.lock busy", 0) + 1
                runner.sleep(30)
                continue

    finally:
        signal.signal(signal.SIGTERM, old_sigterm)


def main(argv: Optional[list[str]] = None, runner: Optional[Runner] = None) -> int:
    if argv is None:
        argv = sys.argv[1:]
    if runner is None:
        runner = RealRunner()

    if not argv:
        print("usage: goose-cutover prepare <pr> [--dry-run] [--allow-noop] [--resume-merged] | deploy [--dry-run] [--recover] [--nightly] | sync [--dry-run] [--nightly] [--force] | status | --run <instance>", file=sys.stderr)
        return 2

    cmd = argv[0]

    if cmd == "status":
        state_file = STATE_PATH if runner.exists(STATE_PATH) else (SYNC_STATE_PATH if runner.exists(SYNC_STATE_PATH) else None)
        if not state_file:
            print(f"no state file ({STATE_PATH})")
            return 0
        try:
            st = json.loads(runner.read_file(state_file))
            print(json.dumps(st, indent=2))
            return 0
        except Exception as e:
            print(f"failed reading state file: {e}", file=sys.stderr)
            return 1

    if cmd == "--run":
        if len(argv) < 2:
            print("usage: goose-cutover --run <instance>", file=sys.stderr)
            return 2
        instance = argv[1]

        # Guard: INVOCATION_ID must be set
        if not runner.get_env("INVOCATION_ID"):
            print("refusing: --run must be executed by systemd inside goose-cutover@ ($INVOCATION_ID missing)", file=sys.stderr)
            return 2

        # Guard: cgroup must name goose-cutover@
        try:
            cgroup = runner.read_file("/proc/self/cgroup")
            if "goose-cutover@" not in cgroup:
                print("refusing: --run must be executed by systemd inside goose-cutover@ (cgroup mismatch)", file=sys.stderr)
                return 2
        except Exception as e:
            print(f"refusing: could not read /proc/self/cgroup: {e}", file=sys.stderr)
            return 2

        tokens = instance.split("-")
        phase = tokens[0]

        try:
            with runner.flock(RUN_LOCK_PATH, shared=False, nonblocking=True):
                configured_host = runner.get_env("GOOSE_CUTOVER_HOST")
                if phase in ("prepare", "deploy") and configured_host and configured_host != "cloudbox":
                    print(f"refusing: {phase} only runs on cloudbox (this host is {configured_host}); use 'goose-cutover sync'", file=sys.stderr)
                    return 2
                if phase == "prepare":
                    pr = int(tokens[-1])
                    dry_run = "dry" in tokens
                    allow_noop = "noop" in tokens
                    resume_merged = "resume" in tokens
                    return run_prepare(runner, pr, dry_run=dry_run, allow_noop=allow_noop, resume_merged=resume_merged)
                elif phase == "deploy":
                    dry_run = "dry" in tokens
                    recover = "recover" in tokens
                    skip_quiet = "nightly" in tokens
                    return run_deploy(runner, dry_run=dry_run, recover=recover, skip_quiet=skip_quiet)
                elif phase == "sync":
                    dry_run = "dry" in tokens
                    nightly = "nightly" in tokens
                    force = "force" in tokens
                    return run_sync(runner, dry_run=dry_run, nightly=nightly, force=force)
                else:
                    print(f"unknown phase in instance: {phase}", file=sys.stderr)
                    return 2
        except BlockingIOError:
            log("lock", f"Global lock {RUN_LOCK_PATH} busy; cutover already running")
            notify(runner, "warning", "goose-cutover: global lock busy; another cutover is running", instance=instance, event="lock-busy")
            return 1
        except Exception as e:
            log("error", f"Cutover failed: {e}")
            return 1

    # Launcher commands: prepare, deploy, and sync without --run
    if cmd in ("prepare", "deploy", "sync"):
        configured_host = runner.get_env("GOOSE_CUTOVER_HOST")
        if cmd in ("prepare", "deploy") and configured_host and configured_host != "cloudbox":
            print(f"refusing: {cmd} only runs on cloudbox (this host is {configured_host}); use 'goose-cutover sync'", file=sys.stderr)
            return 2
        try:
            cgroup = runner.read_file("/proc/self/cgroup")
            # goose-agent: goose's tool commands run in their own scopes
            # since workstation-6w7i.7, so a goose agent's shell no longer
            # shows goose-serve here.
            if "goose-serve" in cgroup or "goose-agent" in cgroup:
                print("refusing: goose-cutover launcher cannot run inside goose-serve cgroup", file=sys.stderr)
                return 2
        except Exception as e:
            log("launcher", f"Note: could not read /proc/self/cgroup: {e}")

        # Check run.lock before starting unit
        # flock -n exits 1 only when the lock is held; any other non-zero
        # (e.g. the lock file cannot be opened yet) is not "a cutover is running".
        res_lock = runner.run(["flock", "-n", RUN_LOCK_PATH, "true"], check=False)
        if res_lock.rc == 1:
            print("refusing: a cutover is running (/var/lib/goose-cutover/run.lock busy)", file=sys.stderr)
            return 2
        if res_lock.rc != 0:
            log("launcher", f"Note: run.lock probe rc={res_lock.rc}; the unit takes the lock itself")

        if cmd == "prepare":
            if len(argv) < 2:
                print("usage: goose-cutover prepare <pr> [--dry-run] [--allow-noop] [--resume-merged]", file=sys.stderr)
                return 2
            pr = argv[1]
            dry_run = "--dry-run" in argv
            allow_noop = "--allow-noop" in argv
            resume_merged = "--resume-merged" in argv

            parts = ["prepare"]
            if dry_run:
                parts.append("dry")
            if allow_noop:
                parts.append("noop")
            if resume_merged:
                parts.append("resume")
            parts.append(str(pr))
            instance = "-".join(parts)

        elif cmd == "deploy":
            dry_run = "--dry-run" in argv
            recover = "--recover" in argv
            nightly = "--nightly" in argv

            parts = ["deploy"]
            if dry_run:
                parts.append("dry")
            if recover:
                parts.append("recover")
            if nightly:
                parts.append("nightly")
            parts.append("1")
            instance = "-".join(parts)

        else:  # sync
            dry_run = "--dry-run" in argv
            nightly = "--nightly" in argv
            force = "--force" in argv

            parts = ["sync"]
            if dry_run:
                parts.append("dry")
            if nightly:
                parts.append("nightly")
            if force:
                parts.append("force")
            parts.append("1")
            instance = "-".join(parts)

        unit = f"goose-cutover@{instance}.service"
        runner.run(["sudo", "systemctl", "start", "--no-block", unit], check=True)
        print(f"Started {unit}")
        print(f"Follow logs with: journalctl -fu {unit}")
        return 0

    print(f"unknown command: {cmd}", file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main())
