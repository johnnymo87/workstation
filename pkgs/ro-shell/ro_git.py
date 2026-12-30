#!/usr/bin/env python3
"""ro-shell's git shim. Installed as `git` FIRST on the PATH of every command
ro-shell runs, so only read-only git reaches the real binary.

Allowlist, not denylist: anything not known read-only is refused, including
unknown subcommands, aliases to them, and `!` shell aliases. Aliases are
resolved because this host's global config has co=checkout, ci=commit.

A refusal ends the WHOLE shell command, not just this git call. Refusing one step
of `git archive X | tar -x -C "$d" && cd "$d"; cp a b` used to let the rest run, in
the caller's checkout instead of the scratch copy.

An accident guard (parity with opencode's permission denylist), not a sandbox.
"""
import os
import shlex
import signal
import subprocess
import sys
import time

REFUSED = 3
REAL_GIT_BAKED = "@realGit@"
TMP_ROOTS_BAKED = "@tmpRoots@"

READ_ONLY = {
    "status", "diff", "log", "show", "blame", "annotate", "rev-parse", "rev-list",
    "ls-files", "ls-tree", "grep", "cat-file", "merge-base", "for-each-ref",
    "describe", "shortlog", "name-rev", "show-ref", "diff-tree", "diff-files",
    "diff-index", "range-diff", "whatchanged", "count-objects", "check-ignore",
    "check-attr", "var", "help", "version", "cherry",
}
# Subcommands allowed only in list/show forms (see sub_ok).
CONDITIONAL = {"branch", "tag", "worktree", "stash", "reflog", "config", "remote", "notes", "submodule", "init", "clone",
               "archive", "merge-tree", "ls-remote", "fetch", "symbolic-ref"}
DISABLING_ENV_VARS = {"GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_INDEX_FILE", "GIT_OBJECT_DIRECTORY"}
CLONE_WITH_ARG = {
    "-b", "--branch", "-o", "--origin", "-u", "--upload-pack",
    "--reference", "--reference-if-able", "--depth", "--shallow-since",
    "--shallow-exclude", "-c", "--config", "-j", "--jobs", "--filter"
}

GLOBAL_FLAGS = {"--no-pager", "-P", "--paginate", "-p", "--no-replace-objects",
                "--literal-pathspecs", "--no-optional-locks", "--version", "-v", "--help", "-h"}
GLOBAL_WITH_ARG = {"-C"}
# `-c key=value`: exact keys that cannot name a program to run. None = any value.
FALSE_VALUES = {"false", "no", "off", "0"}
SAFE_CONFIG = {
    "user.name": None, "user.email": None, "core.quotepath": None, "color.ui": None,
    "init.defaultbranch": None, "advice.detachedhead": None, "diff.renames": None,
    "merge.renames": None, "merge.conflictstyle": None,
    "commit.gpgsign": FALSE_VALUES, "tag.gpgsign": FALSE_VALUES,
    "core.fsmonitor": FALSE_VALUES, "core.hookspath": {"/dev/null"},
}
# With --git-dir only subcommands that read. (`init` and `clone` would act on that
# directory whatever destination they are given.)
GIT_DIR_OK = READ_ONLY | {"branch", "tag", "stash", "reflog", "config", "remote", "notes",
                          "archive", "merge-tree", "ls-remote", "symbolic-ref"}
# Flag allowlists. Allowlists also catch git's abbreviations (`--out=x`, `--upload=x`).
ARCHIVE_FLAGS = {"-v", "--verbose", "-l", "--list", "--worktree-attributes"}
LS_REMOTE_FLAGS = {"-h", "--heads", "-b", "--branches", "-t", "--tags", "--refs", "-q", "--quiet",
                   "--exit-code", "--get-url", "--symref"}
FETCH_FLAGS = {"--dry-run", "-q", "--quiet", "-v", "--verbose", "-p", "--prune", "-t", "--tags",
               "--no-tags", "--all", "-f", "--force", "--progress", "--no-progress"}
SYMBOLIC_REF_FLAGS = {"-q", "--quiet", "--short", "--recurse", "--no-recurse"}
CONFIG_SINGLE_KEY_FLAGS = {"--local", "--global", "--system", "--worktree", "--bool", "--int", "--path",
                           "--type", "-z", "--null", "--show-origin", "--show-scope"}

BRANCH_MUTATING = {"-d", "-D", "--delete", "-m", "-M", "--move", "-c", "-C", "--copy",
                   "-f", "--force", "-u", "--set-upstream-to", "--unset-upstream",
                   "--edit-description", "-t", "--track", "--no-track"}
BRANCH_LISTING = {"--list", "-l", "--contains", "--no-contains", "--merged", "--no-merged", "--points-at"}
TAG_MUTATING = {"-d", "--delete", "-f", "--force", "-a", "--annotate", "-s", "--sign",
                "-u", "--local-user", "-m", "--message", "-F", "--file", "-e", "--edit"}
TAG_LISTING = {"-l", "--list", "--contains", "--no-contains", "--merged", "--no-merged", "--points-at", "-n"}
CONFIG_READ = {"--get", "--get-all", "--get-regexp", "--get-urlmatch", "--list", "-l", "get", "list"}
CONFIG_WRITE = {"--unset", "--unset-all", "--add", "--replace-all", "--rename-section",
                "--remove-section", "-e", "--edit", "set", "unset", "rename-section",
                "remove-section", "edit"}
REFLOG_MUTATING = {"delete", "drop", "expire", "write"}


def get_real_git():
    if not REAL_GIT_BAKED.startswith("@"):
        return REAL_GIT_BAKED
    real_git = os.environ.get("RO_SHELL_REAL_GIT", "")
    if not real_git or not os.path.isabs(real_git):
        refuse("RO_SHELL_REAL_GIT is not set to an absolute path (misconfigured ro-shell)")
    return real_git


def get_temp_roots():
    if not TMP_ROOTS_BAKED.startswith("@"):
        return [p for p in TMP_ROOTS_BAKED.split(":") if p]
    if "RO_SHELL_TMP_ROOTS" in os.environ:
        return [p for p in os.environ["RO_SHELL_TMP_ROOTS"].split(":") if p]
    return ["/tmp/ro-shell-"]


def under_root(path, prefixes):
    real_path = os.path.realpath(path)
    for p in prefixes:
        parent = os.path.realpath(os.path.dirname(p))
        name_prefix = os.path.basename(p)
        if real_path == parent:
            continue
        parent_prefix = parent if parent == "/" else parent.rstrip(os.sep) + os.sep
        if not real_path.startswith(parent_prefix):
            continue
        rel = real_path[len(parent_prefix):]
        top_comp = rel.split(os.sep, 1)[0]
        if top_comp.startswith(name_prefix):
            return True
    return False


GUIDANCE = (
    "This is a read-only role: git is limited to read-only subcommands "
    "(status, diff, log, show, blame, grep, rev-parse, ls-files, archive, merge-tree, "
    "ls-remote, fetch --dry-run, ... and list forms of branch/tag/worktree/stash; "
    "throwaway repos under $TMPDIR are unrestricted, except pushing to non-local remotes). "
    "To work with commits this checkout does not have, clone into $TMPDIR. "
    "Report what you need instead.\n"
)


def process_table():
    """[(pid, parent pid, process group)] of every process we can see."""
    if os.path.isdir("/proc/self") and "RO_SHELL_TEST_PS" not in os.environ:
        rows = []
        for name in os.listdir("/proc"):
            if name.isdigit():
                try:
                    with open(f"/proc/{name}/stat") as fh:
                        fields = fh.read().rsplit(")", 1)[1].split()
                except (OSError, IndexError):
                    continue
                rows.append((int(name), int(fields[1]), int(fields[2])))
        return rows
    ps = os.environ.get("RO_SHELL_TEST_PS", "/bin/ps")  # macOS has no /proc
    proc = subprocess.Popen([ps, "-axo", "pid=,ppid=,pgid="], stdout=subprocess.PIPE, text=True)
    rows = [tuple(map(int, line.split())) for line in proc.communicate()[0].splitlines()]
    # ps lists itself; the caller, who looks until it finds nothing new, would never finish.
    return [row for row in rows if row[0] != proc.pid]


def command_processes(root, me):
    """Every process of the command: root's descendants (whatever group or session they
    moved to) and root's own process group, but never root or this process. This process may
    BE root (bash execs its last step) and then has the command's background jobs as children."""
    table = process_table()
    children = {}
    for pid, ppid, _ in table:
        children.setdefault(ppid, []).append(pid)
    found, todo = set(), [root]
    while todo:
        for child in children.get(todo.pop(), []):
            if child not in found:
                found.add(child)
                todo.append(child)
    found |= {pid for pid, _, pgid in table if pgid == root}
    return found - {root, me}


def signal_all(pids, sig):
    for pid in pids:
        try:
            os.kill(pid, sig)
        except OSError:
            pass


def stop_command(why):
    """Kill the whole shell command this git call belongs to. Returns only if there is no
    command to stop (ro-shell's directory for it is gone, or we were not run by ro-shell).

    Everything is frozen before anything is killed: a child whose parent dies first is
    re-parented and can no longer be found, and bash must not reach its next step.
    Nothing may interrupt us once we have started, or bash would run on or stay frozen.
    """
    stop_dir, root = os.environ.get("RO_SHELL_STOP_DIR", ""), os.environ.get("RO_SHELL_ROOT_PID", "")
    if not stop_dir or not root.isdigit() or int(root) <= 1:
        return
    # An enclosing `timeout` may expire while we work, and the kernel sends SIGHUP to a process group
    # that is orphaned while it has frozen members, as ours can be once we start killing.
    for sig in (signal.SIGHUP, signal.SIGTERM, signal.SIGINT):
        signal.signal(sig, signal.SIG_IGN)
    try:
        fd = os.open(os.path.join(stop_dir, "refused"), os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    except FileExistsError:
        # Another git call of this command was refused first and is stopping it, us included.
        # Two of us freezing each other would hang the command.
        time.sleep(10)
        return
    except OSError:
        return
    try:
        with os.fdopen(fd, "w", encoding="utf-8", errors="backslashreplace") as fh:
            fh.write(why)
    except OSError:  # a full disk loses the reason, not the stop
        pass
    me, root = os.getpid(), int(root)
    if root != me:
        signal_all([root], signal.SIGSTOP)
    frozen = set()
    while True:
        new = command_processes(root, me) - frozen
        if not new:
            break
        signal_all(new, signal.SIGSTOP)
        frozen |= new
    signal_all(frozen, signal.SIGKILL)
    signal_all([root, me], signal.SIGKILL)


def refuse(why: str) -> "NoReturn":
    stop_command(why)
    sys.stderr.write(f"ro-shell: refused: {why}\n{GUIDANCE}")
    sys.exit(REFUSED)


def is_non_local_url(url: str) -> bool:
    if any(url.startswith(prefix) for prefix in ("http://", "https://", "ssh://", "git://", "ftp://", "ftps://")):
        return True
    if "@" in url and ":" in url and not url.startswith("/"):
        return True
    return False


def check_push_allowed(rest, effective_cwd, roots, real_git, globals_):
    i = 0
    dest = None
    PUSH_WITH_ARG = {"--repo", "--receive-pack", "--exec", "-o", "--push-option"}
    while i < len(rest):
        a = rest[i]
        if a.startswith("--repo="):
            dest = a.split("=", 1)[1]
            i += 1
            continue
        if a in PUSH_WITH_ARG:
            if a == "--repo" and i + 1 < len(rest):
                dest = rest[i + 1]
            i += 2
            continue
        if a.startswith("-"):
            i += 1
            continue
        if dest is None:
            dest = a
        i += 1

    if dest is None:
        r = subprocess.run([real_git, *globals_, "rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{upstream}"],
                           capture_output=True, text=True)
        upstream_remote = None
        if r.returncode == 0:
            upstream = r.stdout.strip()
            if "/" in upstream:
                upstream_remote = upstream.split("/", 1)[0]
        dest = upstream_remote or "origin"

    if is_non_local_url(dest):
        return False

    if dest.startswith("/") or dest.startswith("."):
        real_dest = os.path.realpath(os.path.join(effective_cwd, dest))
        return under_root(real_dest, roots)

    r = subprocess.run([real_git, *globals_, "remote", "get-url", "--push", dest],
                       capture_output=True, text=True)
    if r.returncode != 0:
        return False
    url = r.stdout.strip()
    if is_non_local_url(url):
        return False
    if url.startswith("file://"):
        url = url[len("file://"):]
    real_dest = os.path.realpath(os.path.join(effective_cwd, url)) if not os.path.isabs(url) else os.path.realpath(url)
    return under_root(real_dest, roots)


def check_remote_allowed(rest, effective_cwd, roots):
    if not rest:
        return True
    action = rest[0]
    if action in ("add", "set-url"):
        args = rest[1:]
        pos = [a for a in args if not a.startswith("-")]
        if len(pos) < 2:
            return False
        url = pos[-1]
        if is_non_local_url(url):
            return False
        if url.startswith("file://"):
            url = url[len("file://"):]
        real_url = os.path.realpath(os.path.join(effective_cwd, url)) if not os.path.isabs(url) else os.path.realpath(url)
        return under_root(real_url, roots)
    return True


def check_submodule_allowed(rest, effective_cwd, roots):
    if not rest:
        return True
    if rest[0] == "add":
        args = rest[1:]
        pos = [a for a in args if not a.startswith("-")]
        if not pos:
            return False
        url = pos[0]
        if is_non_local_url(url):
            return False
        if url.startswith("file://"):
            url = url[len("file://"):]
        real_url = os.path.realpath(os.path.join(effective_cwd, url)) if not os.path.isabs(url) else os.path.realpath(url)
        return under_root(real_url, roots)
    return True


def flags(args):
    return {a.split("=", 1)[0] for a in args if a.startswith("-")}


def positionals(args):
    return [a for a in args if not a.startswith("-")]


def config_override_ok(setting):
    key, eq, value = setting.partition("=")
    key = key.lower()
    if not eq or key not in SAFE_CONFIG:
        return False
    return SAFE_CONFIG[key] is None or value.lower() in SAFE_CONFIG[key]


def archive_ok(rest, effective_cwd, roots):
    """To stdout, or to a file under $TMPDIR. No --remote/--exec. `--prefix x` and `--format x`
    are refused (use `=`): git's first pass over the options reads that x as an option."""
    i = 0
    while i < len(rest):
        a = rest[i]
        if a == "--":
            return True
        out = None
        if a in ("-o", "--output"):
            out = rest[i + 1] if i + 1 < len(rest) else ""
            i += 1
        elif a.startswith("--output="):
            out = a.split("=", 1)[1]
        elif a.startswith("-o"):
            out = a[2:]
        elif a.startswith("-") and not (a in ARCHIVE_FLAGS or a.startswith(("--format=", "--prefix="))
                                        or a[1:].isdigit()):
            return False
        if out is not None and not (out and under_root(os.path.join(effective_cwd, out), roots)):
            return False
        i += 1
    return True


def remote_read_ok(rest, allowed):
    """ls-remote / fetch: known flags only (so no --upload-pack, --exec), and no
    `helper::address` remote, which can run a command (`ext::`)."""
    return flags(rest) <= allowed and not any("::" in a for a in positionals(rest))


def sub_ok(sub, rest, effective_cwd, roots, real_git, globals_):
    f = flags(rest)
    if sub == "archive":
        return archive_ok(rest, effective_cwd, roots)
    if any(a == "--output" or a.startswith("--output=") for a in rest):
        return False
    if sub == "grep" and any(a == "-O" or a.startswith("-O") or a.startswith("--open-files-in-pager") for a in rest):
        return False
    if sub == "help" and bool(set(rest) & {"-w", "--web"} or any(a == "-w" or a.startswith("-w") for a in rest)):
        return False
    if sub in READ_ONLY:
        return True
    if sub == "branch":
        return not (f & BRANCH_MUTATING) and (not positionals(rest) or bool(f & BRANCH_LISTING))
    if sub == "tag":
        return not (f & TAG_MUTATING) and (not positionals(rest) or bool(f & TAG_LISTING))
    if sub == "worktree":
        if rest[:1] == ["list"]:
            return True
        if rest[:1] == ["add"]:
            args = rest[1:]
            has_detach = False
            path = None
            i = 0
            while i < len(args):
                a = args[i]
                if a in ("-b", "-B") or a.startswith("-b") or a.startswith("-B") or a == "--orphan" or a.startswith("--orphan="):
                    return False
                if a == "--reason":
                    i += 2
                    continue
                if a.startswith("--reason="):
                    i += 1
                    continue
                if a in ("-d", "--detach") or (a.startswith("-") and not a.startswith("--") and "d" in a):
                    has_detach = True
                    i += 1
                    continue
                if a.startswith("-"):
                    i += 1
                    continue
                if path is None:
                    path = a
                i += 1
            if not has_detach or not path:
                return False
            real_path = os.path.realpath(os.path.join(effective_cwd, path)) if not os.path.isabs(path) else os.path.realpath(path)
            return under_root(real_path, roots)
        if rest[:1] == ["remove"]:
            args = rest[1:]
            target = None
            for a in args:
                if a in ("-f", "--force"):
                    continue
                if a.startswith("-"):
                    return False
                if target is not None:
                    return False
                target = a
            if not target:
                return False
            r = subprocess.run([real_git, *globals_, "worktree", "list", "--porcelain"],
                               capture_output=True, text=True)
            if r.returncode != 0:
                return False
            registered = []
            for line in r.stdout.splitlines():
                if line.startswith("worktree "):
                    registered.append(line.split(" ", 1)[1].strip())
            target_real = os.path.realpath(os.path.join(effective_cwd, target)) if not os.path.isabs(target) else os.path.realpath(target)
            matched = None
            for rp in registered:
                if os.path.realpath(rp) == target_real or os.path.basename(rp) == target:
                    matched = os.path.realpath(rp)
                    break
            if not matched:
                return False
            return under_root(matched, roots)
        return False
    if sub == "init":
        target_dir = None
        i = 0
        while i < len(rest):
            a = rest[i]
            if a in ("--separate-git-dir", "--template", "--shared", "-s") or \
               a.startswith("--separate-git-dir=") or a.startswith("--template=") or \
               a.startswith("--shared="):
                return False
            if a in ("-b", "--initial-branch"):
                i += 2
                continue
            if a.startswith("--initial-branch="):
                i += 1
                continue
            if a.startswith("-"):
                i += 1
                continue
            if target_dir is None:
                target_dir = a
            i += 1
        dest = target_dir if target_dir is not None else effective_cwd
        dest_real = os.path.realpath(os.path.join(effective_cwd, dest)) if not os.path.isabs(dest) else os.path.realpath(dest)
        return under_root(dest_real, roots)
    if sub == "clone":
        pos = []
        i = 0
        while i < len(rest):
            a = rest[i]
            if a in ("--separate-git-dir", "--template") or \
               a.startswith("--separate-git-dir=") or a.startswith("--template="):
                return False
            if a in CLONE_WITH_ARG:
                i += 2
                continue
            if a.startswith("-"):
                i += 1
                continue
            pos.append(a)
            i += 1
        if len(pos) >= 2:
            dest = pos[1]
        else:
            dest = effective_cwd
        dest_real = os.path.realpath(os.path.join(effective_cwd, dest)) if not os.path.isabs(dest) else os.path.realpath(dest)
        return under_root(dest_real, roots)
    if sub == "merge-tree":
        return True
    if sub == "ls-remote":
        return remote_read_ok(rest, LS_REMOTE_FLAGS)
    if sub == "fetch":
        return "--dry-run" in rest and remote_read_ok(rest, FETCH_FLAGS)
    if sub == "symbolic-ref":
        return f <= SYMBOLIC_REF_FLAGS and len(positionals(rest)) == 1
    if sub == "stash":
        return rest[:1] in (["list"], ["show"])
    if sub == "reflog":
        return not bool(set(rest) & REFLOG_MUTATING)
    if sub == "config":
        pos = positionals(rest)
        if len(pos) == 1 and "." in pos[0] and f <= CONFIG_SINGLE_KEY_FLAGS:
            return True  # `git config some.key` prints the value
        return bool(f & CONFIG_READ or set(rest[:1]) & CONFIG_READ) and not (
            f & CONFIG_WRITE or set(rest[:1]) & CONFIG_WRITE)
    if sub == "remote":
        return not rest or set(rest) <= {"-v", "--verbose"} or rest[0] in ("get-url", "show")
    if sub == "notes":
        pos = positionals(rest)
        return not pos or pos[0] in ("list", "show")
    if sub == "submodule":
        pos = positionals(rest)
        return not pos or pos[0] in ("status", "summary")
    return False


def main(argv):
    real_git = get_real_git()

    globals_, i, has_git_dir = [], 0, False
    while i < len(argv):
        a = argv[i]
        if a in GLOBAL_WITH_ARG:
            if i + 1 >= len(argv):
                refuse(f"`git {a}` without an argument")
            globals_ += [a, argv[i + 1]]
            i += 2
        elif a == "-c" and i + 1 < len(argv) and config_override_ok(argv[i + 1]):
            globals_ += [a, argv[i + 1]]
            i += 2
        elif a == "--git-dir" and i + 1 < len(argv):
            globals_ += [a, argv[i + 1]]
            has_git_dir = True
            i += 2
        elif a.startswith("--git-dir="):
            globals_.append(a)
            has_git_dir = True
            i += 1
        elif a in GLOBAL_FLAGS:
            globals_.append(a)
            i += 1
        elif a.startswith("-"):
            shown = f"{a} {argv[i + 1]}" if a == "-c" and i + 1 < len(argv) else a
            refuse(f"git global option `{shown}` (only -C, --git-dir, --no-pager, -P, and "
                   "-c for a few harmless keys such as user.name, are allowed)")
        else:
            break
    rest = argv[i:]
    if not rest:
        os.execv(real_git, [real_git, *globals_])

    # Determine effective cwd for resolving relative paths and checking common dir
    cwd = os.getcwd()
    for idx, arg in enumerate(globals_):
        if arg == "-C" and idx + 1 < len(globals_):
            cwd = os.path.realpath(os.path.join(cwd, globals_[idx + 1]))

    roots = get_temp_roots()

    # Throwaway classification requires ALL of:
    # 1. No disabling environment variables set, and no --git-dir
    # 2. Common dir under a root
    # 3. Worktree toplevel (if repo has a work tree) under a root
    is_throwaway = False
    if not has_git_dir and not (DISABLING_ENV_VARS & set(os.environ.keys())):
        r_common = subprocess.run([real_git, *globals_, "rev-parse", "--path-format=absolute", "--git-common-dir"],
                                  capture_output=True, text=True)
        if r_common.returncode == 0:
            common_dir = r_common.stdout.strip()
            if under_root(common_dir, roots):
                r_top = subprocess.run([real_git, *globals_, "rev-parse", "--show-toplevel"],
                                       capture_output=True, text=True)
                if r_top.returncode == 0:
                    toplevel = r_top.stdout.strip()
                    if under_root(toplevel, roots):
                        is_throwaway = True
                else:
                    is_throwaway = True

    sub, rest = rest[0], rest[1:]
    for _ in range(5):  # alias chains
        if not is_throwaway and (sub in READ_ONLY or sub in CONDITIONAL):
            break
        r = subprocess.run([real_git, *globals_, "config", "--get", f"alias.{sub}"],
                           capture_output=True, text=True)
        if r.returncode != 0:
            if not is_throwaway:
                refuse(f"`git {sub}`")
            break
        expansion = r.stdout.strip()
        if expansion.startswith("!"):
            if not is_throwaway:
                refuse(f"shell alias `git {sub}`")
            break
        words = shlex.split(expansion)
        if not words:
            refuse(f"empty alias `git {sub}`")
        sub, rest = words[0], words[1:] + rest

    if is_throwaway:
        if sub == "push" and not check_push_allowed(rest, cwd, roots, real_git, globals_):
            refuse("pushing to non-local or non-throwaway destination")
        if sub == "remote" and not check_remote_allowed(rest, cwd, roots):
            refuse("remote URL must be a local path under $TMPDIR")
        if sub == "submodule" and not check_submodule_allowed(rest, cwd, roots):
            refuse("submodule URL must be a local path under $TMPDIR")
        os.environ.update(GIT_PAGER="cat", PAGER="cat", GIT_TERMINAL_PROMPT="0", GIT_OPTIONAL_LOCKS="0")
        os.execv(real_git, [real_git, *globals_, sub, *rest])

    if not sub_ok(sub, rest, cwd, roots, real_git, globals_) or (has_git_dir and sub not in GIT_DIR_OK):
        refuse(f"`{' '.join(['git', sub, *rest])}`")
    if sub == "fetch":  # even a dry run may start `git maintenance` in the shared repo
        rest = ["--no-auto-maintenance", *rest]

    os.environ.update(GIT_PAGER="cat", PAGER="cat", GIT_TERMINAL_PROMPT="0", GIT_OPTIONAL_LOCKS="0")
    os.execv(real_git, [real_git, *globals_, sub, *rest])


if __name__ == "__main__":
    main(sys.argv[1:])
