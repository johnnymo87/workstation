#!/usr/bin/env python3
"""ro-shell: stdio MCP server with one `shell` tool for goose's read-only roles.

Runs `bash -c <command>` with the ro-git shim first on PATH, so every git the
command reaches -- directly, via sh -c, xargs, find -exec, scripts -- is
filtered to read-only subcommands. check_command() refuses the few forms that
would skip the shim (git by absolute path, PATH rewrites, `command -p`).
Broad matching of paths ending in `/git` (including arguments like `cd /srv/git`)
is a deliberate fail-closed policy: the refusal tells the agent to use plain git.

An accident guard with parity to opencode's denylist, not a sandbox: `sed -i`
and `echo >` still write.

The first refused git call ends the whole command (see stop_command in ro_git.py):
with a step missing, the steps after it may run in the wrong directory or report a
wrong answer. Env (set by the Nix wrapper): RO_SHELL_SHIM_DIR,
RO_SHELL_REAL_GIT, RO_SHELL_BASH.
"""
import ctypes
import os
import re
import select
import shutil
import signal
import subprocess
import sys
import tempfile
import threading

# 50 KB inline cap (25 KB head + 25 KB tail, matching goose shell's 50 KB knee).
# Widened from 24 KB after 48h telemetry showed 35.2% (25/71) spill re-read rate
# at 24 KB (44% in 24-32 KB, 41% in 32-40 KB) vs 7.1% (1/14) at 50 KB.
MAX_OUTPUT = 51_200
HEAD_BYTES = 25_600
TAIL_BYTES = 25_600
MAX_SPILL_BYTES = 10 * 1024 * 1024
DEFAULT_TIMEOUT = 300
# Goose extension timeout is 600s (gen_goose_roles.py ro_extensions).
# Clamp tool timeout to at most 540s so commands timeout before goose aborts the extension.
MAX_TIMEOUT = 540

SCRATCH_BASE = os.environ.get("RO_SHELL_SCRATCH_BASE", "/tmp")
try:
    _SCRATCH_DIR = tempfile.mkdtemp(prefix="ro-shell-", dir=SCRATCH_BASE)
except Exception:
    _SCRATCH_DIR = None


def _truncate_and_spill(text: str) -> str:
    """If text exceeds MAX_OUTPUT UTF-8 bytes, keep head+tail and spill full output to _SCRATCH_DIR."""
    encoded = text.encode("utf-8")
    total_bytes = len(encoded)
    if total_bytes <= MAX_OUTPUT:
        return text

    total_lines = text.count("\n") + (0 if text.endswith("\n") else 1)
    head = encoded[:HEAD_BYTES].decode("utf-8", "ignore")
    tail = encoded[-TAIL_BYTES:].decode("utf-8", "ignore")

    spill_path = None
    spill_err = None
    spill_capped = False
    try:
        if not _SCRATCH_DIR:
            raise OSError("scratch directory unavailable")
        os.makedirs(_SCRATCH_DIR, mode=0o700, exist_ok=True)
        fd, spill_path = tempfile.mkstemp(dir=_SCRATCH_DIR, prefix="output-", suffix=".txt")
        try:
            with os.fdopen(fd, "wb") as fh:
                if total_bytes > MAX_SPILL_BYTES:
                    fh.write(encoded[:MAX_SPILL_BYTES])
                    fh.write(
                        f"\n[ro-shell: spill truncated at {MAX_SPILL_BYTES} of {total_bytes} bytes]\n".encode("utf-8")
                    )
                    spill_capped = True
                else:
                    fh.write(encoded)
        except Exception:
            try:
                os.unlink(spill_path)
            except OSError:
                pass
            raise
    except OSError as exc:
        spill_path = None
        spill_err = exc

    if spill_path:
        cap_note = f" (capped at {MAX_SPILL_BYTES} bytes)" if spill_capped else ""
        notice = (
            f"\n[ro-shell: output exceeded {MAX_OUTPUT} byte limit "
            f"({total_bytes} bytes, {total_lines} lines total; "
            f"showing first {HEAD_BYTES} + last {TAIL_BYTES} bytes). "
            f"Full output saved to {spill_path}{cap_note}. "
            f"Read it with `head`, `tail`, or `sed -n '100,200p'`.]\n"
        )
    else:
        notice = (
            f"\n[ro-shell: output exceeded {MAX_OUTPUT} byte limit "
            f"({total_bytes} bytes, {total_lines} lines total; "
            f"showing first {HEAD_BYTES} + last {TAIL_BYTES} bytes; "
            f"spill write failed: {spill_err}).]\n"
        )
    return head + notice + tail

SHELL_DOCSTRING = (
    "Run a bash command in the working directory and return combined stdout/stderr "
    "and the exit code. timeout_secs is clamped to 1..540s (so ro-shell cleanly "
    "times out before goose's 600s extension ceiling). Use $TMPDIR for throwaway "
    "repos; git is unrestricted only inside it. git is limited to read-only "
    "subcommands (status, diff, log, show, blame, grep, rev-parse, ls-files, "
    "list forms of branch/tag/worktree/stash; throwaway repos under $TMPDIR are "
    "unrestricted, except pushing to non-local remotes); anything else is refused, and "
    "a refusal stops the whole command: no later step runs, even after `;` or `||`. "
    "Use rg/cat/sed -n for reading files."
)

try:
    try:
        _LIBC = ctypes.CDLL(None)
    except Exception:
        _LIBC = ctypes.CDLL("libc.so.6")
except Exception:
    _LIBC = None

_ACTIVE_PGIDS = set()
_ACTIVE_STOP_DIRS = set()
_PGIDS_LOCK = threading.RLock()


def _preexec_child():
    if _LIBC is not None:
        try:
            _LIBC.prctl(1, signal.SIGKILL, 0, 0, 0)
        except Exception:
            pass


def cleanup_active_process_groups():
    with _PGIDS_LOCK:
        pgids = list(_ACTIVE_PGIDS)
        _ACTIVE_PGIDS.clear()
    for pgid in pgids:
        try:
            os.killpg(pgid, signal.SIGKILL)
        except (ProcessLookupError, OSError):
            pass


def cleanup_server():
    cleanup_active_process_groups()
    for stop_dir in list(_ACTIVE_STOP_DIRS):
        shutil.rmtree(stop_dir, ignore_errors=True)
    if _SCRATCH_DIR and os.path.exists(_SCRATCH_DIR):
        shutil.rmtree(_SCRATCH_DIR, ignore_errors=True)


def _handle_signal(signum, frame):
    cleanup_server()
    sys.exit(128 + signum)


def _watch_stdin(stdin_fd):
    p = select.poll()
    try:
        p.register(stdin_fd, select.POLLHUP | select.POLLERR)
    except Exception as exc:
        sys.stderr.write(f"ro-shell: failed to register stdin with poll: {exc}\n")
        return
    while True:
        try:
            events = p.poll(250)
            for fd, ev in events:
                if ev & (select.POLLHUP | select.POLLERR):
                    cleanup_server()
                    os._exit(0)
        except Exception as exc:
            sys.stderr.write(f"ro-shell: stdin watcher error: {exc}\n")
            return


_SEP = r"(?:^|[\s;&|(`'\"=])"
ABS_GIT = re.compile(_SEP + r"[^\s;&|()`'\"]*/git(?=$|[\s;&|)`'\"])")
PATH_ASSIGN = re.compile(r"(?:^|[\s;&|(`])(?:export\s+)?PATH\+?=")
COMMAND_P = re.compile(r"\bcommand\s+-p\b")
TMP_ROOTS_ASSIGN = re.compile(r"(?:^|[\s;&|(`])(?:export\s+)?RO_SHELL_TMP_ROOTS\+?=")
ENV_CLEAR_PATH = re.compile(
    _SEP + r"env\s+(?:[^\s;&|(`'\"]+\s+)*(?:-[a-zA-Z0-9]*i[a-zA-Z0-9]*|--ignore-environment|-u\s*PATH|--unset(?:=|\s+)PATH)(?=$|[\s;&|)`'\"])"
)
LOGIN_SHELL = re.compile(
    r"(?:^|[\s;&|(`'\"])(?:[^\s;&|()`'\"]*/)?(?:bash|sh|zsh|dash)"
    r"(?:\s+-[a-bd-zA-BD-Z0-9]+)*"
    r"\s+(?:--login|--interactive|-[a-zA-Z]*[li][a-zA-Z]*)"
    r"(?=$|[\s;&|)`'\"])"
)


SHELL_GUARD_REFUSAL_CODE = 86


def _resolve_shell_guard():
    """Prefer hot-updatable profile binary; fall back to RO_SHELL_GUARD."""
    home = os.environ.get("HOME", "")
    if home:
        prof = os.path.join(home, ".nix-profile", "bin", "goose-shell-guard")
        if os.path.isfile(prof) and os.access(prof, os.X_OK):
            return prof
    env_bin = os.environ.get("RO_SHELL_GUARD", "")
    if env_bin and os.path.isfile(env_bin) and os.access(env_bin, os.X_OK):
        return env_bin
    return None


def check_shell_guard(command: str):
    """Run goose-shell-guard on command. Fail-open on everything except exit 86."""
    guard = _resolve_shell_guard()
    if not guard:
        return None
    try:
        res = subprocess.run(
            [guard, "check-cmd", command],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.PIPE,
            timeout=5,
            check=False,
        )
    except (OSError, subprocess.TimeoutExpired):
        return None
    if res.returncode == SHELL_GUARD_REFUSAL_CODE:
        msg = res.stderr.decode("utf-8", "replace").strip()
        return msg or "goose-shell-guard: refused"
    return None


def check_command(command: str):
    """Return a refusal message, or None if the command may run."""
    if ABS_GIT.search(command):
        return "ro-shell: refused: git by path bypasses the read-only git shim; call plain `git`."
    if PATH_ASSIGN.search(command) or COMMAND_P.search(command) or TMP_ROOTS_ASSIGN.search(command):
        return "ro-shell: refused: changing PATH (or `command -p` or RO_SHELL_TMP_ROOTS) bypasses the read-only git shim."
    if ENV_CLEAR_PATH.search(command):
        return "ro-shell: refused: clearing or unsetting PATH in env bypasses the read-only git shim."
    if LOGIN_SHELL.search(command):
        return "ro-shell: refused: login shell options bypass the read-only git shim via /etc/profile; run plain commands or non-login subshells."
    guard_refusal = check_shell_guard(command)
    if guard_refusal:
        return guard_refusal
    return None


def _refusal_text(why: str) -> str:
    return (
        f"ro-shell: refused: {why}\n"
        "ro-shell stopped the whole command at that step (exit code 3). Steps before it ran; "
        "steps after it did not, nor did exit traps, and anything running alongside it was killed "
        "(except a job the command had already detached). "
        "Check for half-finished work before you retry.\n"
        "This is a read-only role: git is limited to read-only subcommands (status, diff, log, show, "
        "blame, grep, rev-parse, ls-files, archive, merge-tree, ls-remote, fetch --dry-run, ... and list "
        "forms of branch/tag/worktree/stash; throwaway repos under $TMPDIR are unrestricted, except "
        "pushing to non-local remotes). To work with commits this checkout does not have, clone into "
        "$TMPDIR. Report what you need instead.\n"
    )


# Tells the git shim which process is the root of the command, then becomes that command.
_LAUNCH = 'export RO_SHELL_ROOT_PID=$$; exec "$0" -c "$1"'


def run_command(command: str, cwd: str, timeout: int):
    refusal = check_command(command)
    if refusal:
        return 3, refusal + "\n"
    env = dict(os.environ)
    env.pop("RO_SHELL_REAL_GIT", None)
    env.pop("RO_SHELL_TMP_ROOTS", None)
    env.pop("RO_SHELL_STOP_DIR", None)
    # Exists only while the command runs: the shim records a refusal here, and a process that
    # outlives the command finds it gone and so has nothing to stop.
    try:
        stop_dir = tempfile.mkdtemp(prefix="ro-stop-", dir=SCRATCH_BASE)
    except OSError as exc:
        return 3, f"ro-shell: could not create a control directory, so nothing was run: {exc}\n"
    _ACTIVE_STOP_DIRS.add(stop_dir)
    env["RO_SHELL_STOP_DIR"] = stop_dir
    if _SCRATCH_DIR:
        env["TMPDIR"] = _SCRATCH_DIR
    env["PATH"] = os.environ["RO_SHELL_SHIM_DIR"] + os.pathsep + env.get("PATH", "")
    env.update(
        GIT_PAGER="cat",
        PAGER="cat",
        GIT_TERMINAL_PROMPT="0",
        GIT_OPTIONAL_LOCKS="0",
        __ETC_PROFILE_DONE="1",
        __NIXOS_SET_ENVIRONMENT_DONE="1",
        __HM_SESS_VARS_SOURCED="1",
    )
    bash = os.environ.get("RO_SHELL_BASH", "bash")
    try:
        return _run_bash(bash, command, cwd, env, timeout, stop_dir)
    finally:
        shutil.rmtree(stop_dir, ignore_errors=True)
        _ACTIVE_STOP_DIRS.discard(stop_dir)


def _read_refusal(stop_dir):
    try:
        with open(os.path.join(stop_dir, "refused"), encoding="utf-8", errors="replace") as fh:
            return fh.read() or "a git call (the reason could not be recorded)"
    except OSError:
        return None


def _run_bash(bash, command, cwd, env, timeout, stop_dir):
    proc = subprocess.Popen([bash, "-c", _LAUNCH, bash, command], cwd=cwd, env=env, stdin=subprocess.DEVNULL,
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                            start_new_session=True, preexec_fn=_preexec_child)
    with _PGIDS_LOCK:
        _ACTIVE_PGIDS.add(proc.pid)
    try:
        out, _ = proc.communicate(timeout=timeout)
        code = proc.returncode
        text = out.decode("utf-8", "replace")
    except subprocess.TimeoutExpired:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except (ProcessLookupError, OSError):
            pass
        try:
            out, _ = proc.communicate(timeout=5)
        except subprocess.TimeoutExpired as exc:
            if proc.stdout:
                try:
                    proc.stdout.close()
                except OSError:
                    pass
            out = exc.stdout or b""
        code = -1
        text = out.decode("utf-8", "replace") + f"\n[ro-shell: timed out after {timeout}s]"
    finally:
        with _PGIDS_LOCK:
            _ACTIVE_PGIDS.discard(proc.pid)
    refusal = _read_refusal(stop_dir)
    if refusal is not None:
        code = 3
        text = (text.rstrip("\n") + "\n" if text else "") + _refusal_text(refusal)
    text = _truncate_and_spill(text)
    return code, text


def working_dir_from(ctx):
    """goose sends the subagent's working dir as _meta["agent-working-dir"] on each call."""
    try:
        meta = ctx.request_context.meta
    except Exception:
        return None
    if meta is None:
        return None
    if isinstance(meta, dict):
        wd = meta.get("agent-working-dir")
    else:
        extra = getattr(meta, "model_extra", None) or {}
        wd = extra.get("agent-working-dir")
    return wd if isinstance(wd, str) and os.path.isdir(wd) else None


def main():
    signal.signal(signal.SIGTERM, _handle_signal)
    signal.signal(signal.SIGHUP, _handle_signal)

    # Duplicate fd 0 before mcp.run() starts: mcp 2.x's stdio_server() moves the
    # wire stdin to a private fd and redirects fd 0 to /dev/null, so polling fd 0
    # directly would never observe client disconnect (POLLHUP). os.dup() sets
    # O_CLOEXEC (PEP 446), so child processes do not inherit this watcher fd.
    try:
        stdin_fd = os.dup(sys.stdin.fileno())
    except Exception as exc:
        sys.stderr.write(f"ro-shell: failed to dup stdin: {exc}\n")
        stdin_fd = None
    if stdin_fd is not None:
        threading.Thread(target=_watch_stdin, args=(stdin_fd,), daemon=True).start()

    try:
        from mcp.server.mcpserver import Context, MCPServer
    except ModuleNotFoundError:
        from mcp.server.fastmcp import Context, FastMCP as MCPServer

    mcp = MCPServer("ro-shell")

    @mcp.tool(description=SHELL_DOCSTRING)
    def shell(command: str, timeout_secs: int = DEFAULT_TIMEOUT, ctx: Context = None) -> str:
        refusal = check_command(command)
        if refusal:
            raise ValueError(refusal)
        cwd = working_dir_from(ctx) or os.getcwd()
        code, out = run_command(command, cwd, max(1, min(timeout_secs, MAX_TIMEOUT)))
        return f"{out.rstrip()}\n[exit code: {code}]"

    shell.__doc__ = SHELL_DOCSTRING

    try:
        mcp.run()  # stdio
    finally:
        cleanup_server()


if __name__ == "__main__":
    main()
