# Disk hygiene for the NixOS hosts.
#
# FIVE SEPARATE THINGS LIVE HERE, with different host scopes:
#
#   disk-cleanup  CLOUDBOX ONLY. Auto-discovers repos with worktrees, cleans
#                 orphan Bazel output bases, prunes stale caches, runs nix GC.
#                 Devbox has no bazel and no mono, so it gets only the worktree
#                 part, as em-worktree-sweep.
#
#   em-worktree-  DEVBOX ONLY. disk-cleanup's worktree sweep in strict mode, for
#   sweep         ~/projects/eternal-machinery alone (2026-12-27, bead
#                 eternal-machinery-g0khi). Same code: worktreeGuardsSh and
#                 worktreeCleanupSh.
#
#   tmp-scratch-  DEVBOX AND GAMEBOX, and it is the ONE piece of disk-cleanup that
#   sweep         was worth porting on its own (2026-09-13, bd workstation-w31j;
#                 gamebox 2026-12-31, bd workstation-qay9.9).
#                 The sweep body is shared with cloudbox's cleanup_tmp_scratch
#                 via tmpScratchSweepPy; only the wrapper and schedule differ.
#                 Cloudbox reaches it through disk-cleanup, so it deliberately
#                 does NOT get a second unit. Nothing in it is devbox-specific
#                 (no /persist; goose's session table is read where it exists),
#                 which is why gamebox can take it as it is.
#
#   venv-sweep    DEVBOX ONLY. Nightly removal of idle git worktrees' devenv
#                 Python venvs (~0.95G each, nothing else ever removes them) and
#                 pruning of devenv's shell-*.sh caches (2026-10-01). Deletes
#                 ONE cache directory per worktree, never the worktree. It
#                 also unpins idle projects' devenv shells (the GC-root links
#                 that keep their /nix/store closures alive; 2026-12-01); the
#                 daily home-manager auto-expire GC (00:00) then frees the
#                 unpinned closures. It shares the /proc probe (pathsInUsePy)
#                 and the opencode-session probe (sessionOwnsPy) with
#                 tmp-scratch-sweep. Cloudbox has no devenv worktree population
#                 to speak of, so it gets no unit.
#
#   disk-watch    ALL THREE NixOS HOSTS. The between-cleanups threshold alarm. One
#                 implementation, instantiated per host with its own thresholds
#                 and remedy text -- see mkDiskWatch below. Devbox got this on
#                 2026-09-13 after its root filesystem filled on 2026-09-11/12
#                 and killed a dev Postgres with no warning of any kind.
#                 Gamebox got it with its own numbers and remedy text
#                 (2026-12-31).
{ config, pkgs, lib, isCloudbox, isDevbox, isGamebox, ... }:

let
  # Same shared alert helper the opencode canaries use, so disk pressure reaches
  # the same place their drift does rather than inventing a second channel.
  driftAlert = pkgs.callPackage ../../pkgs/opencode-drift-alert { };

  # ONE implementation of "is a live process inside this directory", shared by
  # both sweepers (cleanup_tmp_scratch and cleanup_worktrees) rather than
  # written twice and allowed to drift. Interpolated into each sweeper's
  # python heredoc.
  pathsInUsePy = ''
    def paths_in_use(paths, proc=None):
        """The subset of `paths` that a live process is inside.

        A path counts as in use when some process has it -- or anything under
        it -- as its cwd or its exe, or holds an open fd within it. That is
        the cheapest handle a working session is guaranteed to hold: an agent
        sitting in a worktree always has it as cwd even when idle.

        Raises OSError if /proc cannot be listed at all. Callers MUST treat
        that as "cannot tell" and keep the path. An empty result from a probe
        that never ran looks exactly like "nothing is using it", and acting on
        that difference is unrecoverable.

        `proc` exists so a test can point the probe at a directory that is not
        /proc and watch the caller fail safe. It is NOT a general knob: the
        default is the only value any shipped caller passes.
        """
        proc = proc or "/proc"
        paths = [p.rstrip("/") or "/" for p in paths]
        inuse = set()
        # Listing /proc is necessary but not sufficient: hidepid=2,
        # ProtectProc=, or a container namespace leaves the listing intact
        # while every readlink fails with EACCES, and the per-link handler
        # below swallows those individually. The result is an EMPTY answer from
        # a probe that saw nothing -- indistinguishable from "nothing is using
        # these", which is the exact confusion the docstring says is
        # unrecoverable. So prove the probe can read at least OUR OWN cwd,
        # which is the one link we are always entitled to.
        os.readlink(os.path.join(proc, "self", "cwd"))
        for pid in os.listdir(proc):
            if not pid.isdigit():
                continue
            base = os.path.join(proc, pid)
            links = [base + "/cwd", base + "/exe"]
            try:
                links += [base + "/fd/" + f for f in os.listdir(base + "/fd")]
            except OSError:
                pass
            for link in links:
                try:
                    real = os.readlink(link)
                except OSError:
                    continue
                for p in paths:
                    if real == p or real.startswith(p + "/"):
                        inuse.add(p)
        return inuse
  '';

  # ONE implementation of "does a live agent session own this directory":
  # pkgs/session-owns/session_owns.py, whose header explains the two sources
  # it consults (goose's sessions table and the path-claims directory that
  # lgtm's private-GOOSE_PATH_ROOT goose runs register in) and how each fails.
  # It is pasted in here, verbatim, so every python sweeper below shares it;
  # GUARD 1b and git-work --prune-merged call the same file as bin/session-owns
  # (sessionOwnsBin). One definition, because slightly different ones each
  # deleted what another kept (bd workstation-6w7i.19).
  #
  # Why the session tables are a guard at all: paths_in_use() above is true of
  # a shell or an nvim and FALSE of an agent session, whose working directory is
  # a row in sessions.db and not any process's cwd.
  sessionOwnsPy = builtins.readFile ../../pkgs/session-owns/session_owns.py;
  sessionOwnsBin = "${pkgs.callPackage ../../pkgs/session-owns { }}/bin/session-owns";

  # ONE implementation of the stale-/tmp-scratch sweep, shared by cloudbox's
  # nightly disk-cleanup (as cleanup_tmp_scratch) and devbox's standalone
  # tmp-scratch-sweep, for the same reason mkDiskWatch is a function: the guards
  # below are the expensive part, every one of them written after something was
  # deleted that should not have been, and two copies of them drift.
  #
  # Reads argv: <age_days> <min_mb> [root ...].
  # bazel-reap's python probes live in their OWN store files, not in heredocs
  # inside the script. A heredoc body must start at column 0, and a single
  # column-0 line inside a Nix '' string disables the string's indentation
  # stripping -- which indented bazel-reap's #! line and made every run since
  # #679 fail with "Exec format error" (2026-10-13..19, unnoticed for 6 days).
  bazelReapSessionPy = pkgs.writeText "bazel-reap-session.py" ''
    import os, sqlite3, sys, time

    ${sessionOwnsPy}

    ws = sys.argv[1]
    if len(sys.argv) > 4:
        active_sec = float(sys.argv[3])
        goose_db = sys.argv[4]
    else:
        active_sec = float(sys.argv[2])
        goose_db = sys.argv[3] if len(sys.argv) > 3 else GOOSE_SESSION_DB_DEFAULT
    print(session_owns(ws, missing="free", active_seconds=active_sec,
                       goose_db_path=goose_db))
  '';

  bazelReapInUsePy = pkgs.writeText "bazel-reap-in-use.py" ''
    import os, sys

    ${pathsInUsePy}

    proc = sys.argv[1]
    entry = sys.argv[2]
    paths = [entry]
    try:
        paths.append(os.path.realpath(entry))
    except OSError:
        pass

    try:
        in_use = paths_in_use(paths, proc=proc)
        if in_use:
            print("in_use")
        else:
            print("free")
    except Exception:
        print("error")
  '';

  cleanupTmpGcRootsPy = pkgs.writeText "cleanup-tmp-gcroots.py" ''
    import os, sqlite3, subprocess, time

    ${pathsInUsePy}

    ${sessionOwnsPy}

    now = time.time()
    cutoff = now - 14 * 86400
    uid = os.getuid()
    goose_db = GOOSE_SESSION_DB_DEFAULT

    try:
        roots = subprocess.check_output(
            ["nix-store", "--gc", "--print-roots"], text=True
        ).splitlines()
    except Exception:
        roots = []

    cands = []
    protected_parents = []
    for line in roots:
        if "/proc/" in line or " -> " not in line:
            continue
        lhs = line.split(" -> ", 1)[0].strip().strip('"')
        if not lhs.startswith("/tmp/"):
            continue
        try:
            st = os.lstat(lhs)
        except OSError:
            continue
        if st.st_uid == uid and os.path.islink(lhs) and st.st_mtime < cutoff:
            parent = os.path.dirname(lhs)
            # Protect links inside a nested scratch dir that is actively held
            # by a process or recent agent session (do not check /tmp or
            # /tmp/opencode container dirs themselves).
            guard_dir = parent if parent not in ("/tmp", "/tmp/opencode") else None
            cands.append((lhs, guard_dir))
            if guard_dir:
                protected_parents.append(guard_dir)

    inuse = set()
    if protected_parents:
        try:
            inuse = paths_in_use(protected_parents)
        except OSError:
            # Fail safe for nested links if /proc cannot be read.
            inuse = set(protected_parents)

    removed = 0
    for lhs, guard_dir in cands:
        if guard_dir:
            if guard_dir in inuse:
                continue
            if session_owns(guard_dir, goose_db_path=goose_db) != "free":
                continue
        try:
            os.unlink(lhs)
            removed += 1
        except OSError:
            pass

    if removed:
        print(f"[disk-cleanup] Unlinked {removed} stale /tmp nix GC-root symlinks (>14d)")
  '';

  tmpScratchSweepPy = ''
    import errno, os, shutil, sqlite3, stat, subprocess, sys, time

    ${pathsInUsePy}

    ${sessionOwnsPy}

    age_days, min_mb = int(sys.argv[1]), int(sys.argv[2])
    now = time.time()
    cutoff = now - age_days * 86400
    # Timestamps further than 24h in the future are synthetic archive mtimes
    # (e.g. Bazel's deterministic year-2036 zip timestamps, observed keeping
    # /tmp/bazel-review and /tmp/opencode/{bbtest,bzlcheck,bzprobe.*} pinned
    # forever with "touched -3591.4d ago"). Ignore them when computing newest
    # real activity so they cannot make abandoned scratch immortal.
    max_plausible_mtime = now + 86400
    roots = [r.rstrip("/") or "/" for r in sys.argv[3:]]
    # Test seam only; see paths_in_use.
    proc_dir = os.environ.get("TMP_SCRATCH_PROC") or "/proc"
    # Rehearsal mode: decide exactly as a real sweep would, delete nothing, and
    # say "would remove" instead of "removed". It exists because the FIRST run
    # on a new host is the one nobody can check afterwards -- on devbox it was
    # about to remove 3G of trees chosen by a rule (tree-walk mtime) that no
    # human has ever watched run there. Every guard is upstream of the rmtree,
    # so the rehearsal exercises all of them and only skips the irreversible
    # step.
    dry_run = bool(os.environ.get("TMP_SCRATCH_DRY_RUN"))

    # GUARD 4: the goose session table and path claims. Shared with venv-sweep,
    # see sessionOwnsPy for why it exists and how it fails. MISSING db is not an
    # error -- no goose, no sessions -- so this stays inert on a host that
    # never runs it. Unreadable or locked IS an error and keeps the tree.
    GOOSE_DB = os.environ.get("TMP_SCRATCH_GOOSE_DB") or GOOSE_SESSION_DB_DEFAULT

    def measure(p):
        """(megabytes, newest mtime anywhere in the tree).

        The newest mtime is the load-bearing half. A DIRECTORY's own mtime
        only moves when its top-level entries change -- writing to
        `<dir>/sub/file` does not touch `<dir>`. Long-running agent scratch is
        created once and then written through nested paths, so judging it by
        `os.lstat(dir).st_mtime` would read a tree that was active five
        minutes ago as untouched for a month, and delete it.

        The in-use check below does not cover that gap: it sees only
        processes holding a handle at the instant the sweep runs, and scratch
        written by a series of short-lived commands holds nothing in between.

        So "abandoned" has to mean "nothing ANYWHERE underneath has changed
        within the window". Walking is also cheaper than it looks -- it
        replaces the `du` subprocess rather than adding to it.

        O_NOATIME IS LOAD-BEARING (bead workstation-cvau). Plain os.walk opens
        every directory with normal flags, which under relatime bumps atime on
        every skipped small directory once a day. systemd-tmpfiles-clean ages
        /tmp on max(atime, mtime, ctime) with a 10-day window, so a nightly
        walk that bumps atime permanently prevented tmpfiles from reaping
        ~540,000 tiny /tmp/{lgtm,seam}-* test dirs (causing disk-cleanup to
        take 18 min and peak at 10.3 GiB RAM). Opening with O_NOATIME walks
        owned trees without touching atime or ctime.
        """
        total = 0
        newest = 0.0
        noatime_flag = getattr(os, "O_NOATIME", 0)
        dir_flags = os.O_RDONLY | getattr(os, "O_DIRECTORY", 0)

        def record_mtime(mt):
            nonlocal newest
            if mt <= max_plausible_mtime and mt > newest:
                newest = mt

        try:
            rst = os.lstat(p)
            record_mtime(rst.st_mtime)
            total += getattr(rst, "st_blocks", 0) * 512
        except OSError:
            pass

        stack = [p]
        while stack:
            dirpath = stack.pop()
            fd = None
            try:
                fd = os.open(dirpath, dir_flags | noatime_flag)
            except OSError as e:
                if noatime_flag and e.errno == errno.EPERM:
                    try:
                        fd = os.open(dirpath, dir_flags)
                    except OSError:
                        continue
                else:
                    continue
            try:
                with os.scandir(fd) as it:
                    for entry in it:
                        try:
                            st = entry.stat(follow_symlinks=False)
                        except OSError:
                            continue
                        record_mtime(st.st_mtime)
                        if not stat.S_ISLNK(st.st_mode):
                            total += getattr(st, "st_blocks", 0) * 512
                            if stat.S_ISDIR(st.st_mode):
                                stack.append(os.path.join(dirpath, entry.name))
            except OSError:
                pass
            finally:
                try:
                    os.close(fd)
                except OSError:
                    pass
        return total // (1024 * 1024), newest

    def classify(p):
        """'no-repo' | 'clean' | 'dirty' | 'unpushed'. Only the last two protect."""
        if not os.path.exists(os.path.join(p, ".git")):
            return "no-repo"
        if subprocess.run(["git", "-C", p, "rev-parse", "--git-dir"],
                          capture_output=True).returncode != 0:
            return "no-repo"          # stray or gutted .git, not a real repo
        st = subprocess.run(["git", "-C", p, "status", "--porcelain",
                             "--untracked-files=all"], capture_output=True, text=True)
        if st.returncode != 0 or st.stdout.strip():
            return "dirty"            # cannot tell counts as dirty
        # HEAD is listed explicitly: `--branches` does NOT include a detached
        # HEAD, and AGENTS.md's own throwaway-worktree recipe is
        # `git worktree add --detach "$(mktemp -d)"` -- i.e. detached, in /tmp,
        # which is exactly this sweeper's territory. Commits made there are on
        # no branch, so without HEAD they read as "clean" and the removal below
        # takes the reflog with it.
        up = subprocess.run(["git", "-C", p, "log", "HEAD", "--branches", "--not",
                             "--remotes", "--oneline"], capture_output=True, text=True)
        return "unpushed" if (up.returncode == 0 and up.stdout.strip()) else "clean"

    cands = []
    for root in roots:
        if not os.path.isdir(root): continue
        for name in sorted(os.listdir(root)):
            p = os.path.join(root, name)
            # A root nested inside another root is swept per-CHILD, never as one
            # object: /tmp/opencode is a container of scratch, not scratch.
            if p in roots: continue
            if not os.path.isdir(p) or os.path.islink(p): continue
            # A mount point under a root (a bind mount, a FUSE tree) is another
            # filesystem wearing a scratch directory's name. os.walk and rmtree
            # both cross it happily.
            if os.path.ismount(p): continue
            try: st = os.lstat(p)
            except OSError: continue
            if st.st_uid != os.getuid(): continue
            if cutoff <= st.st_mtime <= max_plausible_mtime: continue  # cheap reject first
            mb, newest = measure(p)                 # then the honest test
            if newest >= cutoff:
                print(f"  keep {mb}M {p} (touched {(time.time()-newest)/86400:.1f}d ago, nested)")
                continue
            if mb >= min_mb: cands.append((mb, p))

    inuse = paths_in_use([p for _, p in cands], proc_dir)

    freed = 0
    for mb, p in sorted(cands, reverse=True):
        if p in inuse:
            print(f"  keep {mb}M {p} (open by a live process)"); continue
        owner = session_owns(p, goose_db_path=GOOSE_DB)
        if owner != "free":
            print(f"  keep {mb}M {p} (recent agent session)" if owner == "session"
                  else f"  keep {mb}M {p} (session probe failed)")
            continue
        state = classify(p)
        if state in ("dirty", "unpushed"):
            print(f"  keep {mb}M {p} ({state})"); continue
        gitfile = os.path.join(p, ".git")
        if os.path.isfile(gitfile) and not dry_run:
            # A registered worktree: deregister so the parent repo does not
            # keep a dangling administrative entry.
            try:
                gitdir = open(gitfile).read().strip().split("gitdir:", 1)[1].strip()
                main = gitdir.split("/.git/worktrees/")[0]
                subprocess.run(["git", "-C", main, "worktree", "remove", "--force", p],
                               capture_output=True)
            except (IndexError, OSError):
                pass
        if dry_run:
            print(f"  would remove {mb}M {p} ({state})")
            freed += mb
            continue
        if os.path.exists(p):
            shutil.rmtree(p, ignore_errors=True)
        print(f"  removed {mb}M {p} ({state})")
        freed += mb
    verb = "would free" if dry_run else "freed"
    print(f"  /tmp scratch sweep {verb} {freed} MB")
  '';

  # The knobs, shared so the two hosts cannot quietly diverge on what "stale"
  # means. Both are env-overridable at the call sites below; nothing shipped
  # overrides them, the suite does.
  tmpScratchAgeDays = 7;
  tmpScratchMinMb = 100;
  tmpScratchRoots = "/tmp /tmp/opencode";

  # ONE implementation of the venv sweep. Reads its knobs from the environment
  # (the wrapper in the devbox block below supplies the shipped defaults), not
  # argv, so a root with a glob character in it is never re-split by a shell.
  #
  # WHAT THIS RECLAIMS, MEASURED ON DEVBOX 2026-10-01. Every
  # eternal-machinery worktree (~/projects/eternal-machinery/.worktrees/<slug>)
  # gets a devenv-built Python venv at <wt>/.devenv/state/venv: ~0.95G each, real
  # bytes (no hardlinks), and nothing on devbox ever removed one. A by-hand
  # cleanup that day took 14 of them out of idle worktrees for 12.9G on a 149G
  # root that disk-watch already treats as 84% full on an ordinary day.
  #
  # WHY IT IS SAFE TO DELETE AT ALL. devenv recreates the venv by itself on the
  # next `devenv shell` / direnv entry, so the price of a wrong deletion is one
  # rebuild, not lost work. That is why this sweeper deletes ONE directory per
  # worktree and nothing else, and why the guards below are about not breaking a
  # session that is USING the venv right now rather than about protecting data.
  # They are still written fail-safe: any "cannot tell" keeps the venv.
  #
  # THREE PHASES, IN THIS ORDER, and the order is load-bearing:
  #   1. venv decisions, for registered linked worktrees only;
  #   2. shell-*.sh cache pruning, for every .devenv dir;
  #   3. devenv GC-root pins: unpin the shells of idle projects (see the phase
  #      itself, below, for why and for the knobs).
  # Phase 2 unlinks files, which bumps the mtime of the .devenv directory --
  # and .devenv is INSIDE the worktree phase 1 judges for idleness. Pruned
  # first, a worktree would look touched this minute and keep its venv for
  # another night. The suite has a worktree with both and asserts the venv goes.
  #
  # Order protects only TONIGHT, though. Phase 2 also puts the directory's
  # times back after pruning (a cache prune is not activity); without that, a
  # worktree idling toward the window has its clock reset every night a prune
  # fires, and its venv goes at 5-6 days idle instead of 3.
  #
  # The same reasoning orders phase 3 after both: it judges idleness over the
  # whole project tree, .devenv included, so anything phases 1 and 2 do to that
  # tree must leave its times alone or a project would look touched tonight by
  # the sweep's own hand. Phase 1's rmtree of the venv bumps .devenv/state, so
  # it puts that directory's times back, exactly as phase 2 does for .devenv.
  #
  # Knobs, all environment, all supplied with shipped defaults by the wrapper:
  #   VENV_SWEEP_AGE_DAYS / _MIN_MB / _SHELL_AGE_DAYS   phases 1 and 2
  #   VENV_SWEEP_PIN_AGE_DAYS    (14)  phase 3: a project untouched this long
  #                                    loses its devenv pins
  #   VENV_SWEEP_PIN_ROOTS       ($HOME, space-separated) phase 3 only touches
  #                                    pins whose project lives under one
  #   VENV_SWEEP_GCROOTS_DIR     (/nix/var/nix/gcroots/auto) TEST SEAM: where
  #                                    phase 3 enumerates GC-root entries
  venvSweepPy = ''
    import fnmatch, os, re, shutil, sqlite3, stat, subprocess, time

    ${pathsInUsePy}

    ${sessionOwnsPy}

    age_days = int(os.environ["VENV_SWEEP_AGE_DAYS"])
    min_mb = int(os.environ["VENV_SWEEP_MIN_MB"])
    shell_age_days = int(os.environ["VENV_SWEEP_SHELL_AGE_DAYS"])
    pin_age_days = int(os.environ["VENV_SWEEP_PIN_AGE_DAYS"])
    pin_roots = [r.rstrip("/") or "/" for r in os.environ["VENV_SWEEP_PIN_ROOTS"].split()]
    GCROOTS_DIR = os.environ["VENV_SWEEP_GCROOTS_DIR"]
    roots = [r.rstrip("/") or "/" for r in os.environ["VENV_SWEEP_ROOTS"].split()]
    GOOSE_DB = os.environ.get("VENV_SWEEP_GOOSE_DB") or GOOSE_SESSION_DB_DEFAULT
    # Test seam only; see paths_in_use.
    proc_dir = os.environ.get("VENV_SWEEP_PROC") or "/proc"
    # Rehearsal mode: decide exactly as a real sweep would, delete nothing, and
    # say "would remove". Every guard is upstream of the rmtree/unlink, so the
    # rehearsal exercises all of them and only skips the irreversible step. The
    # first run on a host is the one nobody can check afterwards.
    dry_run = bool(os.environ.get("VENV_SWEEP_DRY_RUN"))

    now = time.time()
    cutoff = now - age_days * 86400
    shell_cutoff = now - shell_age_days * 86400
    pin_cutoff = now - pin_age_days * 86400
    uid = os.getuid()
    MB = 1024 * 1024
    VENV_REL = os.path.join(".devenv", "state", "venv")

    def real_dir(p):
        """A directory that is not a symlink. Never follows."""
        try:
            return stat.S_ISDIR(os.lstat(p).st_mode)
        except OSError:
            return False

    def list_dirs(parent):
        """Real (non-symlink) subdirectories of `parent`, sorted; [] if unreadable."""
        try:
            names = sorted(os.listdir(parent))
        except OSError:
            return []
        return [os.path.join(parent, n) for n in names
                if real_dir(os.path.join(parent, n))]

    def worktree_dirs(root):
        """Candidate worktree directories under `root`.

        Two shapes, because both exist: `root/*/.worktrees/*` (root is a
        projects directory holding repos) and `root/.worktrees/*` (root is
        itself a repo). Only the path SHAPE is judged here; whether the
        directory is really a linked worktree is the caller's .git-file test.
        """
        out = []
        for container in [root] + list_dirs(root):
            wts = os.path.join(container, ".worktrees")
            if real_dir(wts):
                out += list_dirs(wts)
        return out

    def venv_stats(p, dev):
        """(megabytes, crossed_mount) of REAL bytes under `p`.

        st_blocks, not st_size: the same measure tmp-scratch-sweep uses, and the
        one that agrees with what `df` will say afterwards. Symlinks are not
        counted and not followed (a venv's bin/python links into /nix/store, and
        following that would both overcount and walk the store). A subdirectory
        on another device is not descended into and is reported, because
        rmtree would walk straight through it.
        """
        total = 0
        crossed = False
        for dirpath, dirnames, filenames in os.walk(p, onerror=lambda e: None):
            descend = []
            for name in filenames + dirnames:
                try:
                    st = os.lstat(os.path.join(dirpath, name))
                except OSError:
                    continue
                if stat.S_ISLNK(st.st_mode):
                    continue
                if st.st_dev != dev:
                    crossed = True
                    continue
                total += getattr(st, "st_blocks", 0) * 512
                if name in dirnames:
                    descend.append(name)
            dirnames[:] = descend
        return total // MB, crossed

    def last_activity(root, skip, cutoff=cutoff):
        """(newest_mtime, path, complete) -- stops at the first entry newer than `cutoff`.

        `cutoff` defaults to the venv window (bound at definition, so phases 1
        and 2 are unchanged); phase 3 passes its own, longer, pin window rather
        than getting a second copy of this walk.

        "Idle" has to mean NOTHING ANYWHERE UNDER the worktree changed within
        the window. A directory's own mtime only moves when its top-level
        entries change, so judging the tree by lstat(root) would read a
        worktree that was edited five minutes ago, in a nested file, as
        untouched for a month. (Same reasoning as tmp-scratch-sweep's
        measure().) Hence the walk, which also notices a build, a test run, a
        __pycache__ write.

        `skip` is the one path not examined: the venv itself. devenv writes
        inside it on every entry and pip/uv write into it on every install, so
        counting it would make the venv's own churn the reason it is kept --
        exactly the case this sweeper exists for.

        Never follows symlinks, never descends into another filesystem.
        `complete` is False if any directory could not be read: an unreadable
        subtree is "cannot tell", and the caller keeps the venv.
        """
        errors = []
        newest, where = 0.0, root
        try:
            rst = os.lstat(root)
        except OSError:
            return newest, where, False
        newest = rst.st_mtime
        if newest >= cutoff:
            return newest, where, True
        for dirpath, dirnames, filenames in os.walk(root, onerror=errors.append):
            descend = []
            for name in filenames + dirnames:
                full = os.path.join(dirpath, name)
                if skip is not None and full == skip:
                    continue
                try:
                    st = os.lstat(full)
                except OSError:
                    errors.append(full)
                    continue
                if st.st_mtime > newest:
                    newest, where = st.st_mtime, full
                    if newest >= cutoff:
                        return newest, where, True
                if name in dirnames and not stat.S_ISLNK(st.st_mode) and st.st_dev == rst.st_dev:
                    descend.append(name)
            dirnames[:] = descend
        return newest, where, not errors

    def admin_gitdir(wt):
        """The worktree's admin gitdir (<main>/.git/worktrees/<name>), or None.

        Its HEAD, index and logs move on a commit, a checkout or a `git status`
        -- activity that touches NO file in the working tree. A session that
        committed an hour ago and has been reading code since looks idle to a
        worktree-only walk.
        """
        try:
            with open(os.path.join(wt, ".git")) as fh:
                line = fh.readline().strip()
        except (OSError, UnicodeDecodeError):
            return None
        if not line.startswith("gitdir:"):
            return None
        gd = line.split(":", 1)[1].strip()
        if not os.path.isabs(gd):
            gd = os.path.join(wt, gd)
        gd = os.path.normpath(gd)
        return gd if real_dir(gd) else None

    def ignore_status(wt):
        """0 = the venv is gitignored there, 1 = it is not, anything else = cannot tell.

        Why this is a guard at all: the venv is only a disposable cache if git
        agrees. A venv that is NOT ignored is either tracked or something
        somebody is about to commit; deleting it is not a cache eviction.
        GIT_DIR and friends are dropped from the environment: inherited from a
        hook or a wrapper they would point git at a DIFFERENT repository, whose
        ignore rules would then answer for this one.
        """
        env = {k: v for k, v in os.environ.items()
               if k not in ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR")}
        env["GIT_OPTIONAL_LOCKS"] = "0"
        try:
            r = subprocess.run(
                ["git", "--no-optional-locks", "-C", wt, "check-ignore", "-q", "--",
                 VENV_REL.replace(os.sep, "/")],
                capture_output=True, timeout=60, env=env)
        except Exception:
            return 128
        return r.returncode

    def env_in_use(paths, proc):
        """The subset of `paths` that a live process of OURS points into.

        paths_in_use sees cwd, exe and open fds. A python process running out of
        a venv has none of the three there: its exe resolves into /nix/store,
        its imports are mmaps rather than fds, and its cwd can be anywhere.
        What it does carry is the venv in its ENVIRONMENT -- VIRTUAL_ENV for an
        activated venv, DEVENV_ROOT for anything started from a devenv shell,
        which includes every tool launched out of a direnv terminal -- and, for
        a script run through the venv's interpreter, in argv[0].

        Only processes owned by this uid: /proc/<pid>/environ is unreadable to
        any other, and a process that is not ours is not one this sweeper's
        owner can have started in their worktree anyway. A pid whose entries
        cannot be read is skipped one at a time, as paths_in_use does.

        Raises OSError if `proc` cannot be listed. Callers MUST treat that as
        "cannot tell".
        """
        paths = [p.rstrip("/") or "/" for p in paths]
        hit = set()
        for pid in os.listdir(proc):
            if not pid.isdigit():
                continue
            base = os.path.join(proc, pid)
            try:
                if os.stat(base).st_uid != uid:
                    continue
            except OSError:
                continue
            values = []
            try:
                with open(base + "/environ", "rb") as fh:
                    raw = fh.read()
            except OSError:
                raw = b""
            for item in raw.split(b"\0"):
                for key in (b"VIRTUAL_ENV=", b"DEVENV_ROOT="):
                    if item.startswith(key):
                        values.append(item[len(key):])
            try:
                with open(base + "/cmdline", "rb") as fh:
                    argv0 = fh.read().split(b"\0", 1)[0]
            except OSError:
                argv0 = b""
            if argv0:
                values.append(argv0)
            for v in values:
                v = os.fsdecode(v).rstrip("/")
                for p in paths:
                    if v == p or v.startswith(p + "/"):
                        hit.add(p)
        return hit

    def keep(mb, path, why):
        size = "?M" if mb is None else "%dM" % mb
        print("  keep %s %s (%s)" % (size, path, why))

    # ---- phase 1: venvs ----------------------------------------------------

    cands = []
    seen = set()
    for root in roots:
        if not os.path.isdir(root):
            continue
        for wt in worktree_dirs(root):
            if wt in seen:
                continue
            seen.add(wt)
            # A mount point under a root is another filesystem wearing a
            # worktree's name.
            if os.path.ismount(wt):
                continue
            # ONLY a registered linked worktree: its .git is a FILE. A primary
            # checkout has a .git DIRECTORY, and a full clone dropped into
            # .worktrees/ has one too. Neither is ours to judge.
            try:
                if not stat.S_ISREG(os.lstat(os.path.join(wt, ".git")).st_mode):
                    continue
            except OSError:
                continue
            target = os.path.join(wt, VENV_REL)
            # Every component down to the venv must be a real directory.
            # lstat() of the last component alone would quietly follow a
            # symlinked .devenv or .devenv/state to wherever it points.
            parts = [os.path.join(wt, ".devenv"), os.path.join(wt, ".devenv", "state"), target]
            sts = []
            for part in parts:
                try:
                    sts.append(os.lstat(part))
                except OSError:
                    break
            if len(sts) < len(parts):
                continue                # no venv here: the common case, and silent
            if any(stat.S_ISLNK(s.st_mode) for s in sts):
                keep(None, target, "symlink in the path to the venv; never followed")
                continue
            tst = sts[-1]
            if not stat.S_ISDIR(tst.st_mode):
                continue
            try:
                same_fs = tst.st_dev == os.lstat(wt).st_dev
            except OSError:
                same_fs = False
            if os.path.ismount(target) or not same_fs:
                keep(None, target, "mount point or other filesystem")
                continue
            if tst.st_uid != uid:
                keep(None, target, "not owned by this user")
                continue

            mb, crossed = venv_stats(target, tst.st_dev)
            if crossed:
                keep(mb, target, "another filesystem is mounted inside the venv")
                continue
            if mb < min_mb:
                keep(mb, target, "below the size floor of %d MB" % min_mb)
                continue

            # GUARD: idle. The worktree, EXCLUDING the venv, and its admin
            # gitdir, must both be untouched for the whole window.
            newest, where, complete = last_activity(wt, target)
            if newest >= cutoff:
                keep(mb, target, "touched %.1fd ago: %s" % (
                    (now - newest) / 86400, os.path.relpath(where, wt)))
                continue
            if not complete:
                keep(mb, target, "could not read the whole worktree; cannot tell if idle")
                continue
            admin = admin_gitdir(wt)
            if admin is None:
                keep(mb, target, "admin gitdir missing or unreadable; cannot see commit activity")
                continue
            newest, where, complete = last_activity(admin, None)
            if newest >= cutoff:
                keep(mb, target, "git admin dir touched %.1fd ago: %s" % (
                    (now - newest) / 86400, os.path.relpath(where, admin)))
                continue
            if not complete:
                keep(mb, target, "could not read the admin gitdir; cannot tell if idle")
                continue
            cands.append((mb, wt, target))

    # GUARD: liveness, re-checked for EACH candidate immediately before its
    # rmtree rather than once up front. Phase 1 above is a walk of every
    # worktree plus a `git check-ignore` per candidate: minutes, on a box where
    # a session can start in any worktree at any moment. An answer taken before
    # the walk says nothing about the instant of deletion, and the cost of
    # asking again is one /proc listing per candidate.
    #
    # Three independent questions, any "yes" or "cannot tell" keeps the venv:
    #   1. paths_in_use: a process with cwd, exe or an open fd inside the
    #      WORKTREE, not merely the venv. A shell or `npm run dev` sitting in
    #      src/ never touches the venv path -- and it is the venv it imports
    #      from next. /proc links are already resolved, so the resolved form of
    #      the path is probed too: a worktree reached through a symlinked
    #      parent would otherwise never match.
    #   2. env_in_use: see below.
    #   3. session_owns: an opencode or goose session's directory is a row, not
    #      a handle.
    #
    # VENV_SWEEP_PRE_REMOVE_HOOK is a TEST SEAM and nothing shipped sets it: an
    # executable run with the venv path just before the probe, which is the only
    # way a suite can make something happen "between the walk and the delete"
    # deterministically.
    pre_hook = os.environ.get("VENV_SWEEP_PRE_REMOVE_HOOK")
    warned_proc = []

    def liveness_block(wt):
        """None if the directory is demonstrably unused, else the reason to keep it.

        Shared by phases 1 and 3: a worktree for its venv, a project for its pins.
        """
        paths = {wt: wt}
        try:
            paths[os.path.realpath(wt)] = wt
        except OSError:
            pass
        try:
            if paths_in_use(sorted(paths), proc_dir):
                return "live process inside the worktree"
            if env_in_use(sorted(paths), proc_dir):
                return "live process: environment or argv[0] points into the worktree"
        except OSError as exc:
            # "Could not look" is not "nothing is there". Keep every venv.
            if not warned_proc:
                warned_proc.append(1)
                print("  WARN: cannot read %s (%s); keeping every venv and devenv pin this run" % (proc_dir, exc))
            return "liveness probe failed"
        owner = session_owns(wt, missing="free", goose_db_path=GOOSE_DB)
        if owner == "session":
            return "recent agent session"
        if owner != "free":
            return "session probe failed"
        return None

    freed = 0
    for mb, wt, target in sorted(cands, reverse=True):
        rc = ignore_status(wt)
        if rc != 0:
            keep(mb, target, "not gitignored in this worktree" if rc == 1
                 else "git check-ignore failed, rc=%d" % rc)
            continue
        if pre_hook:
            try:
                subprocess.run([pre_hook, target], stdin=subprocess.DEVNULL,
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                               timeout=30)
            except Exception:
                pass
        why = liveness_block(wt)
        if why:
            keep(mb, target, why)
            continue
        # Said in the log because the worktree owner is not reading it tonight:
        # the next person to find a venv missing wants the one-line fix.
        rebuild = "rebuild: cd %s && devenv shell" % wt
        if dry_run:
            print("  would remove %dM %s (idle >%dd; %s)" % (mb, target, age_days, rebuild))
            freed += mb
            continue
        # rmtree bumps the mtime of the venv's parent, .devenv/state, which is
        # inside the tree phase 3 judges. Removing a venv is not activity (see
        # the phase 2 comment on the same trap), so put the times back; without
        # it a worktree whose venv goes tonight would look touched tonight and
        # keep its devenv pins for another pin window.
        parent = os.path.dirname(target)
        try:
            pst = os.lstat(parent)
        except OSError:
            pst = None
        try:
            shutil.rmtree(target)
        except OSError as exc:
            print("  WARN: could not fully remove %s: %s" % (target, exc))
            continue
        finally:
            if pst is not None:
                try:
                    os.utime(parent, ns=(pst.st_atime_ns, pst.st_mtime_ns))
                except OSError:
                    pass
        print("  removed %dM %s (idle >%dd; %s)" % (mb, target, age_days, rebuild))
        freed += mb
    print("  venv sweep %s %d MB" % ("would free" if dry_run else "freed", freed))

    # ---- phase 2: shell-*.sh caches ----------------------------------------
    #
    # devenv writes .devenv/shell-<hash>.sh on every environment change and
    # never prunes: 14k files, 1.6G across ~/projects on 2026-10-01. They are
    # pure caches (regenerated on the next entry), which is why this phase also
    # covers PRIMARY checkouts, unlike the venv phase.
    #
    # The newest is kept regardless of age: it is the one a live direnv session
    # is most likely to have sourced, and a lone old file in an idle checkout is
    # the cheapest thing in the world to leave alone.
    #
    # Only regular files owned by us. A symlink named shell-x.sh is not a cache
    # file and is neither deleted nor allowed to count as "the newest".
    devenv_dirs = {}
    for root in roots:
        if not os.path.isdir(root):
            continue
        for d in ([os.path.join(root, ".devenv")]
                  + [os.path.join(c, ".devenv") for c in list_dirs(root)]
                  + [os.path.join(w, ".devenv") for w in worktree_dirs(root)]):
            if real_dir(d):
                devenv_dirs[d] = True

    shell_files = 0
    shell_bytes = 0
    for d in sorted(devenv_dirs):
        try:
            names = os.listdir(d)
            dir_st = os.lstat(d)
        except OSError:
            continue
        found = []
        for n in names:
            if not fnmatch.fnmatchcase(n, "shell-*.sh"):
                continue
            p = os.path.join(d, n)
            try:
                st = os.lstat(p)
            except OSError:
                continue
            if stat.S_ISREG(st.st_mode):
                found.append((st.st_mtime, n, p, st))
        found.sort()
        pruned_here = False
        # found[-1] is the newest and always stays.
        for mtime, _n, p, st in found[:-1]:
            if mtime >= shell_cutoff or st.st_uid != uid:
                continue
            if not dry_run:
                try:
                    os.unlink(p)
                except OSError:
                    continue
                pruned_here = True
            shell_files += 1
            shell_bytes += getattr(st, "st_blocks", 0) * 512
        # A cache prune is not ACTIVITY, and unlinking bumped this directory's
        # mtime. For a worktree that matters: .devenv is inside the tree phase 1
        # judges for idleness, so every night a prune ran, the next night's
        # idle test would see "touched a day ago" and restart the clock -- a
        # venv meant to go at 3 days idle would go at 5 or 6. Put the times
        # back. Same-night ordering (venvs first) is not enough: it protects
        # tonight's decision and nothing after it.
        if pruned_here:
            try:
                os.utime(d, ns=(dir_st.st_atime_ns, dir_st.st_mtime_ns))
            except OSError:
                pass
    print("  shell cache prune: %s %d files (%.1f MB), older than %dd, newest per dir kept"
          % ("would remove" if dry_run else "removed", shell_files,
             shell_bytes / MB, shell_age_days))

    # ---- phase 3: devenv GC-root pins --------------------------------------
    #
    # WHY. devenv registers every shell it builds as a Nix GC root, a link in
    # <project>/.devenv/gc/ that the daemon also lists under
    # /nix/var/nix/gcroots/auto. Nothing ever drops them, so a project last
    # entered months ago still pins its whole shell closure: on 2026-12-01, 33
    # such links older than 14 days held ~19.7 GB that no other root did.
    # This phase only DROPS the roots; it frees nothing itself. The closures are
    # collected by the daily GC devbox already runs (home-manager's autoExpire,
    # users/dev/home.devbox.nix, store.cleanup = true, 00:00 daily), so what is
    # unpinned at 02:15 is freed at the next 00:00, within ~22 hours. The weekly
    # nix.gc and hosts/devbox/nix-gc-floor.nix remain as before.
    # Unpinning is safe for the same reason a venv removal is: the next
    # `devenv shell` / direnv entry re-evaluates and re-pins, costing a rebuild
    # (the log line says so). It is NOT safe to unpin under a live shell, whose
    # closure would then be collected from beneath it, hence the guards.
    #
    # WHAT IS UNLINKED. Only the project's own links in .devenv, by an
    # allowlist of the names devenv writes: gc/shell, gc/shell-<n>-link,
    # gc/task-config-*, gc/procfilescript, bash, bash-bash. Never
    # .devenv/profile, state/**/.python-gcroot or anything else, and never the
    # gcroots/auto entry (it dangles afterwards and nix drops it itself). And
    # never anything under ~/.local/share/devenv: it holds timestamped links
    # that are not GC roots, and is not this sweeper's to touch.
    #
    # WHAT COUNTS AS IDLE. The project tree walk of phase 1 (last_activity), over
    # the PIN window, with nothing skipped. The pin links and .devenv itself are
    # in that walk ON PURPOSE: devenv rewrites gc/shell on every shell entry, so
    # entering a project's shell keeps it pinned for pin_age_days more, which is
    # exactly "somebody still uses this". A linked worktree must also have an
    # idle admin gitdir; a primary checkout or a plain directory has no admin
    # check. Any "cannot tell" (unreadable subtree, missing admin gitdir) keeps.
    #
    # Decisions are per PROJECT, once, and the liveness probe is repeated
    # immediately before each project's unlink, as phase 1 does: the idleness
    # walks are minutes of work on a box where a shell can start anywhere.
    def pin_rel(p):
        """(project_dir, rel_to_.devenv) if `p` is a pin devenv writes, else None."""
        marker = os.sep + ".devenv" + os.sep
        start = 0
        while True:
            i = p.find(marker, start)
            if i < 0:
                return None
            rel = p[i + len(marker):]
            if PIN_REL_RE.match(rel):
                return p[:i], rel
            start = i + 1

    PIN_REL_RE = re.compile(
        r"^(gc/shell|gc/shell-[0-9]+-link|gc/task-config-[^/]+|gc/procfilescript|bash|bash-bash)$")

    def under_pin_root(p):
        return any(p == r or p.startswith(r.rstrip("/") + "/") for r in pin_roots)

    def pin_candidate(entry):
        """(project_dir, pin_path) for a gcroots entry that is one of OUR devenv pins, else None.

        Silent on every rejection: most of the gcroots dir is other people's
        roots, and a dangling entry is nix's to remove. Only readlink() of the
        entry and lstat() of the pin are used; nothing is followed.
        """
        try:
            if not stat.S_ISLNK(os.lstat(entry).st_mode):
                return None
            p = os.readlink(entry)
        except OSError:
            return None
        if not os.path.isabs(p) or os.path.normpath(p) != p:
            return None
        hit = pin_rel(p)
        if hit is None:
            return None
        d, rel = hit
        if not under_pin_root(d):
            return None
        try:
            pst = os.lstat(p)
            target = os.readlink(p)
        except OSError:
            return None
        if not stat.S_ISLNK(pst.st_mode) or pst.st_uid != uid or not target.startswith("/nix/store/"):
            return None
        # No symlink between D and the pin (and D itself a real directory):
        # lstat() of the pin alone would follow a symlinked .devenv or gc
        # straight out of the project.
        comps = [d, os.path.join(d, ".devenv")]
        if rel.startswith("gc/"):
            comps.append(os.path.join(d, ".devenv", "gc"))
        if not all(real_dir(c) for c in comps):
            return None
        return d, p

    pins = {}
    pins_scan_ok = True
    try:
        gc_entries = sorted(os.listdir(GCROOTS_DIR))
    except OSError as exc:
        pins_scan_ok = False
        gc_entries = []
        print("  WARN: cannot read gcroots dir %s (%s); skipping devenv pin prune" % (GCROOTS_DIR, exc))
    for name in gc_entries:
        hit = pin_candidate(os.path.join(GCROOTS_DIR, name))
        if hit is not None:
            pins.setdefault(hit[0], set()).add(hit[1])

    unpinned_links = 0
    unpinned_dirs = 0
    kept_dirs = 0
    ready = []                       # (project, links, idle_days) past the idleness test

    def pin_keep(d, links, why):
        """Count a kept project; log it only if it had a pin past the cutoff."""
        global kept_dirs
        kept_dirs += 1
        try:
            oldest = min(os.lstat(l).st_mtime for l in links)
        except (OSError, ValueError):
            oldest = None
        if oldest is not None and oldest < pin_cutoff:
            print("  keep pins %s (%s)" % (d, why))

    for d in sorted(pins):
        links = sorted(pins[d])
        newest, where, complete = last_activity(d, None, pin_cutoff)
        if newest >= pin_cutoff:
            pin_keep(d, links, "touched %.1fd ago: %s" % (
                (now - newest) / 86400, os.path.relpath(where, d)))
            continue
        if not complete:
            pin_keep(d, links, "could not read the whole project; cannot tell if idle")
            continue
        idle_days = (now - newest) / 86400
        # A linked worktree's commits and checkouts touch only its admin gitdir.
        try:
            gst = os.lstat(os.path.join(d, ".git"))
        except OSError:
            gst = None
        if gst is not None and stat.S_ISREG(gst.st_mode):
            admin = admin_gitdir(d)
            if admin is None:
                pin_keep(d, links, "admin gitdir missing or unreadable; cannot see commit activity")
                continue
            anewest, awhere, acomplete = last_activity(admin, None, pin_cutoff)
            if anewest >= pin_cutoff:
                pin_keep(d, links, "git admin dir touched %.1fd ago: %s" % (
                    (now - anewest) / 86400, os.path.relpath(awhere, admin)))
                continue
            if not acomplete:
                pin_keep(d, links, "could not read the admin gitdir; cannot tell if idle")
                continue
            idle_days = min(idle_days, (now - anewest) / 86400)
        ready.append((d, links, idle_days))

    for d, links, idle_days in ready:
        if pre_hook:
            try:
                subprocess.run([pre_hook, d], stdin=subprocess.DEVNULL,
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                               timeout=30)
            except Exception:
                pass
        why = liveness_block(d)
        if why:
            pin_keep(d, links, why)
            continue
        # An unpin is not activity either: unlinking bumps .devenv and .devenv/gc,
        # and both are inside the tree phase 1 and the next night's phase 3 judge.
        saved = []
        for dd in (os.path.join(d, ".devenv"), os.path.join(d, ".devenv", "gc")):
            try:
                saved.append((dd, os.lstat(dd)))
            except OSError:
                pass
        n = 0
        for p in links:
            try:
                st = os.lstat(p)
            except OSError:
                continue
            # Still a symlink, still ours, and STILL OLD: devenv rewrites a link
            # on every shell entry, so one whose mtime has moved past the cutoff
            # since the idleness walk was entered after it, and is in use.
            if (not stat.S_ISLNK(st.st_mode) or st.st_uid != uid
                    or st.st_mtime >= pin_cutoff):
                continue
            if not dry_run:
                try:
                    os.unlink(p)
                except OSError as exc:
                    print("  WARN: could not unpin %s: %s" % (p, exc))
                    continue
            n += 1
        if not dry_run:
            for dd, st in saved:
                try:
                    os.utime(dd, ns=(st.st_atime_ns, st.st_mtime_ns))
                except OSError:
                    pass
        if n:
            unpinned_links += n
            unpinned_dirs += 1
            print("  %s %s: %d links, idle %.1fd (rebuild: cd %s && devenv shell)" % (
                "would unpin" if dry_run else "unpinned", d, n, idle_days, d))
    if pins_scan_ok:
        print("  devenv pin prune: %s %d links in %d projects, kept %d projects" % (
            "would unpin" if dry_run else "unpinned", unpinned_links, unpinned_dirs, kept_dirs))
  '';

  venvSweepAgeDays = 3;
  venvSweepMinMb = 50;
  venvSweepShellAgeDays = 2;
  # Phase 3: a project untouched for this long loses its devenv GC-root pins
  # (Jonathan, 2026-12-01: "cleaning up shell pins older than N days"; N = 14).
  venvSweepPinAgeDays = 14;

  # ==========================================================================
  # cargoReapPy: daytime reaping of idle cargo target/ directories.
  # Reuses pathsInUsePy for /proc process in-use checks, and adds /proc/<pid>/maps
  # scanning for memory-mapped files (rust-analyzer proc-macro server dlopens).
  # Reuses sessionOwnsPy for opencode/goose session activity checks under pressure.
  # ==========================================================================
  cargoReapPy = ''
    import fnmatch, math, os, re, shutil, sqlite3, stat, sys, time

    ${pathsInUsePy}

    ${sessionOwnsPy}

    def log(msg):
        print(f"[cargo-reap] {msg}", flush=True)

    def mapped_paths_in_use(paths, proc=None):
        proc = proc or "/proc"
        paths = [p.rstrip("/") or "/" for p in paths]
        inuse = set()
        for pid in os.listdir(proc):
            if not pid.isdigit():
                continue
            maps_file = os.path.join(proc, pid, "maps")
            try:
                with open(maps_file, "r", errors="replace") as f:
                    for line in f:
                        parts = line.split(maxsplit=5)
                        if len(parts) >= 6:
                            mapped = parts[5].strip()
                            for p in paths:
                                if mapped == p or mapped.startswith(p + "/"):
                                    inuse.add(p)
            except OSError:
                continue
        return inuse

    def get_paths_in_use(paths, proc=None):
        path_map = {}
        for p in paths:
            path_map[p] = p
            try:
                real_p = os.path.realpath(p)
                path_map[real_p] = p
            except OSError:
                pass

        query_paths = sorted(path_map.keys())
        hits = paths_in_use(query_paths, proc=proc)
        hits.update(mapped_paths_in_use(query_paths, proc=proc))

        inuse = set()
        for hit in hits:
            if hit in path_map:
                inuse.add(path_map[hit])
        return inuse

    def is_real_dir(p):
        try:
            st = os.lstat(p)
            return stat.S_ISDIR(st.st_mode) and not stat.S_ISLNK(st.st_mode)
        except OSError:
            return False

    def is_candidate_target(p, uid):
        try:
            st = os.lstat(p)
            if not stat.S_ISDIR(st.st_mode) or stat.S_ISLNK(st.st_mode):
                return False
            if st.st_uid != uid:
                return False
            tag_path = os.path.join(p, "CACHEDIR.TAG")
            if not os.path.isfile(tag_path) or os.path.islink(tag_path):
                return False
            with open(tag_path, "r", errors="replace") as f:
                content = f.read(1024)
                return "created by cargo" in content
        except OSError:
            return False

    def find_targets(roots, uid):
        candidates = []
        for root in roots:
            root = os.path.normpath(root)
            if not os.path.isdir(root):
                continue
            queue = [(root, 0)]
            while queue:
                curr_dir, depth = queue.pop(0)
                try:
                    names = sorted(os.listdir(curr_dir))
                except OSError:
                    continue
                for name in names:
                    subpath = os.path.join(curr_dir, name)
                    if name == "target":
                        if is_candidate_target(subpath, uid):
                            candidates.append(subpath)
                        continue
                    if name in (".git", "node_modules"):
                        continue
                    if depth + 1 < 4 and is_real_dir(subpath):
                        queue.append((subpath, depth + 1))
        return candidates

    def get_idle_seconds(target, now):
        try:
            st = os.lstat(target)
            newest = st.st_mtime
            for name1 in os.listdir(target):
                p1 = os.path.join(target, name1)
                st1 = os.lstat(p1)
                if stat.S_ISLNK(st1.st_mode):
                    continue
                if stat.S_ISREG(st1.st_mode):
                    newest = max(newest, st1.st_mtime)
                elif stat.S_ISDIR(st1.st_mode):
                    newest = max(newest, st1.st_mtime)
                    for name2 in os.listdir(p1):
                        p2 = os.path.join(p1, name2)
                        st2 = os.lstat(p2)
                        if stat.S_ISDIR(st2.st_mode) and not stat.S_ISLNK(st2.st_mode):
                            newest = max(newest, st2.st_mtime)
                            for name3 in os.listdir(p2):
                                p3 = os.path.join(p2, name3)
                                st3 = os.lstat(p3)
                                if stat.S_ISDIR(st3.st_mode) and not stat.S_ISLNK(st3.st_mode):
                                    newest = max(newest, st3.st_mtime)
            return max(0.0, now - newest)
        except OSError:
            return 0.0

    def dir_size_mb(path):
        total = 0
        try:
            for dirpath, dirnames, filenames in os.walk(path):
                for name in filenames + dirnames:
                    try:
                        st = os.lstat(os.path.join(dirpath, name))
                        total += getattr(st, "st_blocks", 0) * 512
                    except OSError:
                        pass
        except OSError:
            pass
        return total // (1024 * 1024)

    def get_used_pct():
        override = os.environ.get("CARGO_REAP_USED_PCT")
        if override is not None and override != "":
            try:
                return int(override)
            except ValueError:
                pass
        try:
            st = os.statvfs("/")
            used_blocks = st.f_blocks - st.f_bfree
            total_blocks = used_blocks + st.f_bavail
            if total_blocks <= 0:
                return 0
            return int(math.ceil(100.0 * used_blocks / total_blocks))
        except OSError:
            return 0

    def make_tree_writable(path):
        """Ensure path and its non-symlink subdirectories are writable (0o700).

        Never chmods files or follows symlinks, preventing mutation of files
        outside the tree. Unlinking entries only requires write+search on the
        parent directory.
        """
        try:
            if not os.path.islink(path) and os.path.isdir(path):
                try:
                    os.chmod(path, 0o700)
                except OSError:
                    pass
                for root_dir, dirs, _ in os.walk(path, followlinks=False):
                    for d in dirs:
                        dp = os.path.join(root_dir, d)
                        if not os.path.islink(dp) and os.path.isdir(dp):
                            try:
                                os.chmod(dp, 0o700)
                            except OSError:
                                pass
        except OSError:
            pass

    def purge_trash(trash_dir):
        if not os.path.exists(trash_dir):
            return
        try:
            entries = sorted(os.listdir(trash_dir))
        except OSError:
            return
        for entry in entries:
            staged = os.path.join(trash_dir, entry)
            try:
                if os.path.islink(staged) or os.path.isfile(staged):
                    os.unlink(staged)
                    log(f"purged leftover {entry}")
                elif os.path.isdir(staged):
                    make_tree_writable(staged)
                    shutil.rmtree(staged)
                    log(f"purged leftover {entry}")
            except OSError as e:
                log(f"WARN: could not purge leftover {entry}: {e}")

    def main():
        roots_env = os.environ.get("CARGO_REAP_ROOTS")
        if roots_env is not None and roots_env.strip() != "":
            roots = [r.rstrip("/") or "/" for r in roots_env.split()]
        else:
            roots = [os.path.expanduser("~/projects")]

        idle_h_threshold = float(os.environ.get("CARGO_REAP_IDLE_H", 168))
        pressure_idle_h_threshold = float(os.environ.get("CARGO_REAP_PRESSURE_IDLE_H", 3))
        pressure_pct = float(os.environ.get("CARGO_REAP_PRESSURE_PCT", 80))
        max_per_pass = int(os.environ.get("CARGO_REAP_MAX", 3))
        trash_dir = os.environ.get("CARGO_REAP_TRASH") or os.path.expanduser("~/.cache/cargo-reap/trash")
        proc_dir = os.environ.get("CARGO_REAP_PROC") or "/proc"
        goose_db = os.environ.get("CARGO_REAP_GOOSE_DB") or GOOSE_SESSION_DB_DEFAULT
        dry_run = bool(os.environ.get("CARGO_REAP_DRY_RUN"))

        # Phase 0: purge leftovers in trash
        purge_trash(trash_dir)

        now = time.time()
        uid = os.getuid()
        used_pct = get_used_pct()
        under_pressure = (used_pct >= pressure_pct)

        # Discovery
        candidates = find_targets(roots, uid)
        if not candidates:
            return

        # In-use probe
        try:
            in_use_set = get_paths_in_use(candidates, proc=proc_dir)
        except OSError as e:
            log(f"probe error reading /proc ({e}); keeping all targets")
            for c in candidates:
                log(f"keep {c} (error reading /proc)")
            return

        reapable = []
        for target in candidates:
            if target in in_use_set:
                log(f"keep {target} (in use by live process)")
                continue

            idle_sec = get_idle_seconds(target, now)
            idle_h = idle_sec / 3600.0

            if idle_h >= idle_h_threshold:
                reapable.append((target, idle_sec, idle_h, f"idle {idle_h:.1f}h >= {idle_h_threshold:.0f}h"))
            elif under_pressure and idle_h >= pressure_idle_h_threshold:
                ws = os.path.dirname(target)
                active_sec = pressure_idle_h_threshold * 3600
                verdict = session_owns(ws, missing="free", active_seconds=active_sec,
                                       goose_db_path=goose_db)
                if verdict == "session":
                    log(f"keep {target} (agent session active in {ws} within {int(pressure_idle_h_threshold)}h)")
                    continue
                if verdict != "free":
                    log(f"keep {target} (session probe failed for {ws})")
                    continue
                reapable.append((target, idle_sec, idle_h, f"idle {idle_h:.1f}h >= {pressure_idle_h_threshold:.0f}h under pressure {used_pct}%"))
            else:
                if under_pressure:
                    log(f"keep {target} (idle {idle_h:.1f}h < {pressure_idle_h_threshold:.0f}h under pressure {used_pct}%)")
                else:
                    log(f"keep {target} (idle {idle_h:.1f}h < {idle_h_threshold:.0f}h, low pressure {used_pct}%)")

        reapable.sort(key=lambda item: item[1], reverse=True)

        reaped_count = 0
        freed_mb_total = 0

        for target, idle_sec, idle_h, reason in reapable:
            if reaped_count >= max_per_pass:
                log(f"rate limit reached ({max_per_pass} this pass); {target} waits for the next one")
                break

            if not os.path.exists(target):
                continue

            try:
                if get_paths_in_use([target], proc=proc_dir):
                    log(f"keep {target} (became in use before action)")
                    continue
            except OSError as e:
                log(f"keep {target} (probe error reading /proc before action: {e})")
                continue

            idle_now = get_idle_seconds(target, time.time())
            idle_h_now = idle_now / 3600.0
            recheck_ok = (idle_h_now >= idle_h_threshold) or (under_pressure and idle_h_now >= pressure_idle_h_threshold)
            if not recheck_ok:
                log(f"keep {target} (activity detected before action)")
                continue

            if "under pressure" in reason:
                ws = os.path.dirname(target)
                active_sec = pressure_idle_h_threshold * 3600
                verdict = session_owns(ws, missing="free", active_seconds=active_sec,
                                       goose_db_path=goose_db)
                if verdict == "session":
                    log(f"keep {target} (agent session became active before action: {ws})")
                    continue
                if verdict != "free":
                    log(f"keep {target} (session probe failed before action: {ws})")
                    continue

            if dry_run:
                size_mb = dir_size_mb(target)
                log(f"would reap {target} ({size_mb} MB, idle {idle_h_now:.1f}h)")
                reaped_count += 1
                freed_mb_total += size_mb
                continue

            try:
                os.makedirs(trash_dir, exist_ok=True)
                sanitized = re.sub(r'[^A-Za-z0-9_.-]', '_', target.lstrip('/'))
                staged = os.path.join(trash_dir, f"{sanitized}.{os.getpid()}.{time.time_ns()}")
                # Ensure target root is writable so os.rename across parent dirs succeeds
                # even if target directory itself was read-only (e.g. 0555).
                try:
                    if not os.path.islink(target) and os.path.isdir(target):
                        os.chmod(target, 0o700)
                except OSError:
                    pass
                os.rename(target, staged)
            except OSError as e:
                log(f"WARN: could not stage {target} for deletion: {e}")
                continue

            size_mb = dir_size_mb(staged)

            try:
                make_tree_writable(staged)
                shutil.rmtree(staged)
                reaped_count += 1
                freed_mb_total += size_mb
                log(f"reaped {target} ({size_mb} MB, idle {idle_h_now:.1f}h)")
            except OSError as e:
                log(f"WARN: staged {target} but could not fully delete it ({e}); will retry next pass")

        if reaped_count > 0:
            verb = "would free" if dry_run else "freed"
            log(f"{reaped_count} target(s), {verb} {freed_mb_total} MB")

    try:
        main()
    except Exception as e:
        log(f"ERROR: unexpected error during cargo reap: {e}")
  '';

  # --------------------------------------------------------------------------
  # disk-watch, the alarm BETWEEN cleanups -- ONE implementation, instantiated
  # per host.
  #
  # WHY A FUNCTION AND NOT A COPY. Devbox needed this alarm after 2026-09-11/12
  # (below), and the two hosts cannot share thresholds: cloudbox's 85% warn line
  # sits above its worst quiet-day peak, while devbox's ORDINARY baseline is 84%
  # on a 149G root. Shipping cloudbox's constants to devbox would page every
  # single day, which is the daily-wallpaper failure that makes an alarm worth
  # less than no alarm at all. Copying the script to retune two numbers would
  # fork ~60 lines of carefully-reviewed hysteresis and fail-safe logic into two
  # files that drift. So the LOGIC is shared and only the constants and the
  # remedy sentence vary.
  #
  # Cloudbox's instantiation below reproduces its previous thresholds and its
  # alert text byte-for-byte, deliberately: checks.disk-watch-tests pins that
  # script's behaviour at 18/0 and must not move as a side effect of adding a
  # host. (Only the in-script COMMENTS differ, since two hosts now share them.)
  mkDiskWatch = { warnPct, clearPct, remedy }: {
    executable = true;
    text = ''
      #!${pkgs.bash}/bin/bash
      # NOTE: `set -e` is deliberately absent. This script's whole job is to
      # report a problem, and a nonzero exit would put disk-watch.service into
      # `failed` -- a state nobody reads -- precisely when the disk is in
      # trouble. Every step below either succeeds or degrades to a log line.
      set -uo pipefail

      TARGET="''${DISK_WATCH_TARGET:-/}"
      STATE="''${DISK_WATCH_STATE:-''${XDG_STATE_HOME:-$HOME/.local/state}/disk-watch/alert}"
      # Same override seam as the opencode plugin canary: the tests point this at
      # a stub, the unit gets the real store path.
      ALERT="''${DISK_WATCH_ALERT:-${driftAlert}}"

      WARN_PCT=${toString warnPct}
      # Recovery floor. NOT the same as WARN_PCT: clearing the episode the moment
      # we drop below the warn line means a sawtooth across the boundary starts a
      # brand-new episode on every crossing, and the helper dedupes per episode --
      # so it would alert on each one, resetting the backoff counter every time.
      # That is the alert storm the helper exists to prevent. The gap between
      # CLEAR_PCT and WARN_PCT is the dead band.
      CLEAR_PCT=${toString clearPct}

      log() { printf '[disk-watch] %s\n' "$*" >&2; }

      # `df -P` guarantees the one-line-per-filesystem POSIX format, so the data
      # is on the LAST line; the first is the header, and parsing that yields the
      # literal string "Capacity" where a number belongs.
      LINE="$(df -P "$TARGET" 2>/dev/null | tail -1)"
      # Fields: filesystem blocks used available capacity mountpoint.
      PCT=""; AVAIL=""
      read -r _ _ _ AVAIL PCT _ <<< "$LINE"
      PCT="''${PCT%\%}"

      case "$PCT" in
        ""|*[!0-9]*)
          log "could not read a usage percentage for $TARGET from: $LINE"
          exit 0
          ;;
      esac

      if [ "$PCT" -ge "$WARN_PCT" ]; then
        case "$AVAIL" in ""|*[!0-9]*) AVAIL=0 ;; esac
        AVAIL_G=$(( AVAIL / 1048576 ))
        # NO $USER HERE. The unit sets only HOME and PATH, so $USER is unbound
        # under `set -u` and the script would abort BEFORE alerting -- putting
        # disk-watch.service into `failed` at exactly the moment the disk is
        # full, which is the one thing this script must never do. Caught by
        # running the suite under the unit's actual environment rather than an
        # interactive shell's; a glob needs no variable anyway.
        # No separator is inserted between the reading and the remedy: each
        # host's `remedy` supplies its own leading punctuation. That keeps
        # cloudbox's alert text identical to the pre-refactor byte sequence,
        # which checks.disk-watch-tests asserts on.
        TEXT="Disk $TARGET is $PCT% full (''${AVAIL_G}G free)${remedy}"
        mkdir -p "$(dirname "$STATE")" 2>/dev/null || true
        # 900s base, doubling, capped at 4h -- the house convention shared with
        # the auth-drift and plugin canaries.
        "$ALERT" "$STATE" "disk-warn" "$TEXT" 900 14400 \
          || log "alert helper failed (rc=$?); disk is at $PCT%"
      elif [ "$PCT" -lt "$CLEAR_PCT" ]; then
        # Episode over. Drop the helper's state so the next one starts at alert
        # #1 rather than inheriting a stale count and announcing itself as
        # "STILL UNRESOLVED: alert #7, first reported 400h ago".
        rm -f "$STATE" 2>/dev/null || true
      fi

      exit 0
    '';
  };

  # The units are identical on both hosts; only the script text differs.
  diskWatchFor = args: {
    home.file.".local/bin/disk-watch" = mkDiskWatch args;

    systemd.user.services.disk-watch = {
      Unit = {
        Description = "Disk usage threshold watch (warn only)";
      };
      Service = {
        Type = "oneshot";
        ExecStart = "%h/.local/bin/disk-watch";
        StandardOutput = "journal";
        StandardError = "journal";
        Nice = 19;
        IOSchedulingClass = "idle";
        Environment = [
          "HOME=%h"
          "PATH=/run/wrappers/bin:/run/current-system/sw/bin"
        ];
      };
    };

    systemd.user.timers.disk-watch = {
      Unit = {
        Description = "Disk usage threshold watch timer";
      };
      Timer = {
        # OnUnitActiveSec alone would never fire: it is measured from the last
        # activation, and a unit that has never run has none. OnStartupSec gives
        # it the first one. Persistent= is omitted deliberately -- it only applies
        # to OnCalendar timers, and replaying a missed disk poll is meaningless
        # anyway since the reading is only ever about right now.
        OnStartupSec = "5min";
        OnUnitActiveSec = "15min";
      };
      Install = {
        WantedBy = [ "timers.target" ];
      };
    };
  };
  # The worktree sweep, shared by cloudbox's nightly disk-cleanup (every repo)
  # and devbox's em-worktree-sweep (eternal-machinery, strict mode). Two pieces
  # because disk-cleanup has its nix step between them. The includer defines
  # log(), PROJECTS and the WORKTREE_* knobs first.
  worktreeGuardsSh = ''
      # --- worktree removal guards ---
      #
      # Two guards stand between "this worktree looks stale" and an
      # irreversible `worktree remove --force`.
      #
      # GUARD 1, LIVENESS. On 2026-09-01 03:08 this sweeper removed
      # eng-agent-platform/pigeon-goose-r2 -- about eight hours old, merged,
      # and clean -- which was the working directory of a RUNNING opencode
      # session. A session whose cwd disappears does not crash. Its turns
      # begin completing instantly with no output and it looks healthy from
      # outside; the only trace was a realPath ENOENT buried in a serve log,
      # which is why the same thing had already happened once before to the
      # same session under a different worktree name. See the
      # reviving-worktree-orphaned-sessions skill.
      #
      # This check is not new reasoning. cleanup_tmp_scratch below has had it
      # since it was written, and its header already states that this box is
      # shared by a dozen concurrent agent sessions and that one of them
      # deleting another's working tree is a real data-loss event. It was
      # simply never applied here. Both sweepers now call the same shared
      # paths_in_use() /proc walk, so there is one implementation to keep
      # honest rather than two that can disagree.
      #
      # GUARD 2, MINIMUM AGE. The old heuristic was inverted with respect to
      # good practice: protection required UNCOMMITTED CHANGES, so a session
      # that committed and pushed diligently was indistinguishable from an
      # abandoned worktree, while a session that left a mess was safe. In the
      # very run that caused the data loss, two log lines earlier,
      # eng-agent-platform/goose-v2-impact was KEPT "with uncommitted changes
      # (tree touched within 14d)" while the tidy worktree beside it was
      # destroyed. Nothing whose tree has been touched within
      # WORKTREE_MIN_AGE_DAYS is eligible now, dirty or clean.
      #
      # WHY 2 DAYS. The sweep runs nightly, so any floor >=2d guarantees a
      # worktree survives at least one sweep after the session that made it
      # has gone quiet -- an overnight session, or one left over a weekend
      # day, is never reaped out from under itself. It is also far below the
      # 14d window that governs stale dirty trees, so the piles this script
      # exists to reclaim (30+ merged worktrees in the 2026-08-28 disk-full
      # incident, none of them touched for weeks) still go.
      #
      # BOTH FAIL SAFE. A probe that errors, or cannot run at all, keeps the
      # worktree. A stale worktree costs disk, which this script runs again
      # tomorrow to reclaim; a deleted one costs somebody's work, permanently.

      # Verdict on a single path. 0 = a live process is inside it,
      # 1 = demonstrably unused, 2 = could not tell.
      worktree_in_use() {
        local path="$1" verdict=""

        verdict=$(python3 - "$path" <<'PYEOF' 2>/dev/null
      import os
      import sys

      ${pathsInUsePy}

      try:
          targets = []
          for arg in sys.argv[1:]:
              arg = arg.rstrip("/") or "/"
              targets.append(arg)
              # /proc links are already resolved, so compare against the resolved
              # form too -- a worktree reached through a symlinked parent would
              # otherwise never match the cwd of the process sitting in it.
              try:
                  resolved = os.path.realpath(arg)
              except OSError:
                  resolved = arg
              if resolved != arg:
                  targets.append(resolved)
          print("INUSE" if paths_in_use(targets) else "FREE")
      except Exception as exc:
          print("PROBE-FAILED: %s" % exc)
      PYEOF
      ) || verdict=""

        case "$verdict" in
          INUSE) return 0 ;;
          FREE)  session_owns_worktree "$path" ;;
          *)     return 2 ;;
        esac
      }

      # GUARD 1b: the session table.
      #
      # paths_in_use() says an agent "always has it as cwd even when idle".
      # That is true of a shell or an nvim, and FALSE of the thing this script
      # actually killed. A goose session's working directory is a row in
      # sessions.db, not any process's cwd: goose workers started with
      # `honk launch` have their worktree as `working_dir`.
      # Measured on cloudbox 2026-09-01 -- /proc showed nothing in
      # eng-agent-platform/.worktrees/pigeon-goose-r2 while a live session was
      # working there.
      #
      # The minimum-age floor covers the common case, because a session that
      # ran today has touched files today. It does not cover a session that is
      # alive but idle: parked on a scheduled wake, or waiting on a human who
      # went away for a long weekend. Its tree ages past the floor while the
      # session is still perfectly able to take a prompt -- and killing it is
      # silent, because a session whose directory vanished answers every
      # subsequent prompt with nothing at all and never errors.
      #
      # 0 = a recent session lives here, 1 = none does, 2 = could not tell.
      # A MISSING db is not an error: no opencode, no sessions, so removal
      # proceeds and this stays inert on hosts that never run it. An
      # unreadable or locked one IS an error and keeps the tree.
      #
      # SESSION_ACTIVE_DAYS is deliberately far below the 4456 stale rows this
      # host has accumulated. A session idle for a week is treated as gone;
      # keeping a tree for every session that ever named one would re-create
      # the disk-full incident this script exists to prevent.
      #
      # The probe is pkgs/session-owns (sessionOwnsBin), the SAME definition
      # every python sweeper here and git-work --prune-merged use: goose rows
      # (working_dir; updated_at or any message inside the window), and live
      # path claims (~/.local/state/path-claims), which is how lgtm's goose
      # review turns -- whose private sessions.db names an empty cwd, not the
      # lgtm-pr-<N> tree they work in -- become visible (bd workstation-6w7i.19).
      # Missing DBs answer no; an unreadable or locked one, or a fresh
      # unreadable claim, keeps the tree.
      GOOSE_SESSION_DB="$HOME/.local/share/goose/sessions/sessions.db"
      SESSION_ACTIVE_DAYS=7

      session_owns_worktree() {
        local path="$1" verdict="" rc=0

        # The probe reads a missing database as "goose is not installed". Where
        # strict mode runs, goose always is: it moved, or something is wrong.
        if [ "$WORKTREE_STRICT" != 0 ] && [ ! -f "$GOOSE_SESSION_DB" ]; then
          log "WARN: no session database at $GOOSE_SESSION_DB"
          return 0
        fi

        # stdout only: the verdict line. Its stderr (warnings, a traceback)
        # goes to the journal as-is.
        # Strict mode also asks whether a recent session's own commands name
        # the tree: eternal-machinery's workers sit in the main checkout and
        # `cd` into their worktree, so no working_dir names it.
        local -a mention=()
        [ "$WORKTREE_STRICT" = 0 ] || mention=(--mention-seconds "$((WORKTREE_MENTION_DAYS * 86400))")

        verdict=$(${sessionOwnsBin} --goose-db "$GOOSE_SESSION_DB" \
          --active-seconds "$((SESSION_ACTIVE_DAYS * 86400))" "''${mention[@]}" "$path") || rc=$?

        # Free ONLY when it says so: rc 1 is also a python crash before main().
        case "$rc:$verdict" in
          0:session*)
            [ "$WORKTREE_STRICT" = 0 ] || log "in use by $verdict: $path"
            return 0
            ;;
          1:free) return 1 ;;
          *)
            log "WARN: session probe for $path: ''${verdict:-no output (rc $rc)}"
            return 2
            ;;
        esac
      }

      # Should removal be skipped? 0 = yes, skip (in use, or unknown).
      # 1 = no, the tree is demonstrably unused. Logs its own reason.
      worktree_removal_blocked() {
        local wt_dir="$1" label="$2" what="$3" rc=0

        worktree_in_use "$wt_dir" || rc=$?
        case "$rc" in
          0)
            log "WARN: keeping $label, a live process or session is inside it: $what"
            return 0
            ;;
          1) return 1 ;;
          *)
            log "WARN: keeping $label, liveness probe could not run: $what"
            return 0
            ;;
        esac
      }

      # Has anything anywhere in the tree been modified within $2 days?
      # 0 = yes, 1 = no, 2 = the scan failed (answer unknown).
      tree_touched_since() {
        local wt_dir="$1" days="$2" cutoff_epoch fresh_path
        cutoff_epoch=$(( $(date +%s) - days * 86400 ))
        # Non-zero from find means an incomplete answer (unreadable subtree,
        # bad clock arithmetic). Report "unknown" rather than the empty
        # result, which would read as "untouched" and reap the tree.
        fresh_path=$(find "$wt_dir" -xdev -newermt "@$cutoff_epoch" -print -quit 2>/dev/null) || return 2
        [ -n "$fresh_path" ]
      }

      # STRICT MODE (WORKTREE_STRICT=1; devbox's em-worktree-sweep). For a host
      # where nobody reads the journal in the morning, and whose worktrees hold
      # work that exists nowhere else. It only ever narrows what goes:
      #   - only the repo in WORKTREE_ONLY_REPO, and only registered linked
      #     worktrees (.git is a file; .worktrees/ there also holds plain
      #     directories of notes, for which git answers about the MAIN checkout);
      #   - only work that is in the default branch: HEAD is an ancestor of it
      #     (then only after WORKTREE_MAX_AGE_DAYS: no commit of its own yet),
      #     or every PR of the branch is finished and a MERGED one contains HEAD.
      #     No closed-unmerged PR, no lgtm-by-name rule, no abandoned rule (that
      #     one can force-remove fresh uncommitted work, workstation-9yha);
      #   - never a dirty tree, however old, nor one with ignored files that are
      #     not build output, which `worktree remove` deletes without a word;
      #   - a session whose commands named the tree within
      #     WORKTREE_MENTION_DAYS counts as living in it;
      #   - `worktree remove` runs WITHOUT --force, so git itself refuses a tree
      #     that became dirty after the check.
      # WORKTREE_DRY_RUN=1 decides the same way and only logs.

      # Ignored paths (as `git status --ignored` prints them) that are build
      # output and may go with the tree. Anything else keeps it: a log/, a
      # screenshot, an .env, a name git had to quote.
      WORKTREE_BUILD_OUTPUT_RE='^(([^"]*/)?(_build|deps|node_modules|target|\.venv|\.devenv|\.direnv|\.elixir_ls|__pycache__|\.ruff_cache|\.pytest_cache|\.mypy_cache|[^/"]+\.egg-info)/?|([^"]*/)?(devenv\.lock|\.pre-commit-config\.yaml|erl_crash\.dump)|apothecary/[^/"]+/tmp/|apothecary/[^/"]+/priv/static/(assets/|cache_manifest\.json))$'

      # Ignored files that are not build output, one per line; empty = none.
      # Non-zero = could not tell.
      worktree_kept_ignored() {
        local ignored
        ignored=$(git -C "$1" status --porcelain --ignored --untracked-files=normal 2>/dev/null) || return 2
        sed -n 's/^!! //p' <<<"$ignored" | { grep -vE "$WORKTREE_BUILD_OUTPUT_RE" || [ "$?" = 1 ]; }
      }

      # Remove a worktree whose branch/PR is already merged or closed, subject
      # to the two guards above.
      # Clean -> remove once nothing in the tree has been modified for
      # WORKTREE_MIN_AGE_DAYS. Dirty -> remove only once NOTHING anywhere
      # in the tree has been modified for WORKTREE_MAX_AGE_DAYS; otherwise
      # merged-but-dirty worktrees accumulate forever (30+ observed in the
      # 2026-08-28 disk-full incident, see beads workstation-zspp).
      #
      # Freshness is a full-tree mtime scan (find -newermt), NOT a parse of
      # `git status` paths. Porcelain quotes any path containing so much as a
      # space, so a stat-per-dirty-path check silently skips quoted paths --
      # a tree whose only FRESH dirt is "My Notes.md" would have been judged
      # by its stale dirt and reaped (adversarial review of PR #426). The
      # full-tree scan has no parsing to get wrong, and over-keeps by design:
      # ANY fresh file (build output, log) keeps the tree, which is the safe
      # direction on a box where ~15 concurrent sessions share these dirs.
      # Checkout itself sets fresh mtimes, so a worktree younger than the
      # window is never reaped. The removed HEAD sha is logged so unpushed
      # commits on a detached HEAD (lgtm pr-N worktrees) stay recoverable
      # from the journal within git's gc window.
      remove_merged_worktree() {
        local repo_dir="$1" wt_dir="$2" repo_name="$3" wt_name="$4" label="$5"
        local status_out head_sha touched_rc=0

        if worktree_removal_blocked "$wt_dir" "$label" "$repo_name/$wt_name"; then
          return 0
        fi

        if ! status_out=$(git -C "$wt_dir" status --porcelain --untracked-files=all 2>/dev/null); then
          log "WARN: keeping $label because status failed: $repo_name/$wt_name"
          return 0
        fi

        head_sha=$(git -C "$wt_dir" rev-parse HEAD 2>/dev/null || echo "unknown")

        if [ "$WORKTREE_STRICT" != 0 ]; then
          local odd
          if [ -n "$status_out" ]; then
            log "keeping $label, uncommitted or untracked files: $repo_name/$wt_name"
            return 0
          fi
          if ! odd=$(worktree_kept_ignored "$wt_dir"); then
            log "WARN: keeping $label, could not list its ignored files: $repo_name/$wt_name"
            return 0
          fi
          if [ -n "$odd" ]; then
            log "keeping $label, ignored files that are not build output ($(head -n 3 <<<"$odd" | tr '\n' ' ')): $repo_name/$wt_name"
            return 0
          fi
        fi

        if [ -n "$status_out" ]; then
          touched_rc=0
          tree_touched_since "$wt_dir" "$WORKTREE_MAX_AGE_DAYS" || touched_rc=$?
          if [ "$touched_rc" = 0 ]; then
            log "WARN: keeping $label with uncommitted changes (tree touched within ''${WORKTREE_MAX_AGE_DAYS}d): $repo_name/$wt_name"
            return 0
          fi
          if [ "$touched_rc" != 1 ]; then
            log "WARN: keeping $label with uncommitted changes, freshness scan failed: $repo_name/$wt_name"
            return 0
          fi

          log "Removing $label with stale uncommitted changes (untouched >=''${WORKTREE_MAX_AGE_DAYS}d, HEAD $head_sha): $repo_name/$wt_name"
          git -C "$repo_dir" worktree remove "$wt_dir" --force 2>&1 || true
          return 0
        fi

        # Clean tree. This is the path that used to remove outright, at any
        # age, which is how an eight-hour-old live session's worktree was
        # deleted. Checkout stamps fresh mtimes, so a freshly created worktree
        # can never satisfy this even before anyone works in it.
        touched_rc=0
        tree_touched_since "$wt_dir" "$WORKTREE_MIN_AGE_DAYS" || touched_rc=$?
        if [ "$touched_rc" = 0 ]; then
          log "WARN: keeping $label (clean, but tree touched within ''${WORKTREE_MIN_AGE_DAYS}d): $repo_name/$wt_name"
          return 0
        fi
        if [ "$touched_rc" != 1 ]; then
          log "WARN: keeping $label (clean), freshness scan failed: $repo_name/$wt_name"
          return 0
        fi

        if [ "$WORKTREE_DRY_RUN" != 0 ]; then
          log "WOULD remove $label (untouched >=''${WORKTREE_MIN_AGE_DAYS}d, HEAD $head_sha): $repo_name/$wt_name"
          return 0
        fi

        log "Removing $label (untouched >=''${WORKTREE_MIN_AGE_DAYS}d, HEAD $head_sha): $repo_name/$wt_name"
        if [ "$WORKTREE_STRICT" != 0 ]; then
          git -C "$repo_dir" worktree remove "$wt_dir" 2>&1 || log "WARN: git refused to remove $repo_name/$wt_name"
          return 0
        fi
        git -C "$repo_dir" worktree remove "$wt_dir" --force 2>&1 || true
      }
  '';
  worktreeCleanupSh = ''
      # --- 2. Worktree cleanup (all repos) ---
      # A branch worktree whose work GitHub says is finished: every PR from its
      # branch is MERGED or CLOSED, and HEAD is at or behind the newest of
      # those PRs' heads (so nothing committed here is missing from GitHub).
      # 0 = finished (sets PR_DONE_LABEL), 1 = not finished or cannot tell.
      #
      # Why it exists (measured on cloudbox 2026-11-09): the two generic rules
      # below both miss a SQUASH-merged branch that the repo keeps. Its HEAD is
      # not an ancestor of the default branch, and its remote branch still
      # exists, so it is neither "merged" nor "abandoned". One of the busiest
      # repos here works exactly that way: 30 of its worktrees were merged PRs
      # that nothing would ever reclaim.
      #
      # Fail-safe like the guards: gh failing, an unreadable answer, no PR, an
      # OPEN PR, or a PR head this clone does not have all answer 1. A match
      # still goes through remove_merged_worktree and every guard in it.
      # PR_DONE_STATE is the matched PR's state: a CLOSED (never merged) PR
      # may be reopened, so the caller gives those the longer window.
      worktree_pr_done() {
        local wt_dir="$1" branch="$2" slug="$3" pr_json head_sha pr_num pr_state pr_head
        PR_DONE_LABEL=""
        PR_DONE_STATE=""
        [ -n "$slug" ] && [ -n "$branch" ] && [ "$branch" != "HEAD" ] || return 1
        pr_json=$(timeout "''${DISK_CLEANUP_GH_TIMEOUT:-30}" gh pr list --repo "$slug" --head "$branch" \
          --state all --limit 50 --json number,state,headRefOid 2>/dev/null) || {
            [ "$WORKTREE_STRICT" = 0 ] || log "WARN: could not ask GitHub about branch $branch"
            return 1
          }
        jq -e 'type == "array" and length > 0 and all(.[]; .state == "MERGED" or .state == "CLOSED")' \
          <<<"$pr_json" >/dev/null 2>&1 || return 1
        head_sha=$(git -C "$wt_dir" rev-parse HEAD 2>/dev/null) || return 1
        # Any of the branch's PR heads that contains HEAD will do; newest first.
        while IFS=' ' read -r pr_num pr_state pr_head; do
          [ -n "$pr_head" ] || continue
          if [ "$head_sha" = "$pr_head" ] \
             || git -C "$wt_dir" merge-base --is-ancestor "$head_sha" "$pr_head" 2>/dev/null; then
            PR_DONE_LABEL="PR-merged worktree (#$pr_num $pr_state)"
            PR_DONE_STATE="$pr_state"
            return 0
          fi
        done < <(jq -r 'sort_by(-.number)[] | "\(.number) \(.state) \(.headRefOid // "")"' <<<"$pr_json" 2>/dev/null)
        return 1
      }

      cleanup_worktrees() {
        log "Scanning for stale worktrees..."

        # The dependency lane's own clones (its lane-clone.sh) live outside
        # ~/projects and carry the same .worktrees/pr-<N> trees. The lane
        # reaps its own at episode start, but only for repos it writes to;
        # this is the backstop. It is STRICTER there than in ~/projects, never
        # looser than the lane's own prune: the session guard cannot see the
        # lane (its agent runs from its own home directory, not the worktree),
        # so a tree is removed only when its PR is closed and HEAD is at or
        # behind the PR's head, and the age-only "abandoned" rule, which has
        # no dirty check, never applies (an open Renovate PR's head is often
        # weeks old).
        local lane_clones="''${LANE_CLONES_DIR:-$HOME/.local/state/lane-clones}"
        local in_lane_clone
        local -a sweep_repos=("$PROJECTS"/*/ "$lane_clones"/*/)
        if [ "$WORKTREE_STRICT" != 0 ]; then
          sweep_repos=("''${WORKTREE_ONLY_REPO:?strict mode sweeps one named repo}")
        fi
        for repo_dir in "''${sweep_repos[@]}"; do
          [ -d "$repo_dir/.worktrees" ] || continue
          repo_name=$(basename "$repo_dir")
          in_lane_clone=0
          case "$repo_dir" in "$lane_clones"/*) in_lane_clone=1 ;; esac

          # Resolve org/repo slug from origin URL once per repo, for `gh` calls
          # used by the lgtm pr-N pruning step below. Falls back to "" so the
          # `gh` step is skipped when the URL doesn't match a known shape.
          repo_slug=""
          origin_url=$(git -C "$repo_dir" remote get-url origin 2>/dev/null || echo "")
          case "$origin_url" in
            https://github.com/*)
              repo_slug="''${origin_url#https://github.com/}"
              ;;
            git@github.com:*)
              repo_slug="''${origin_url#git@github.com:}"
              ;;
          esac
          repo_slug="''${repo_slug%.git}"

          # Fetch and prune remote refs. Capture stderr so we can include the
          # first error line in the WARN; otherwise auth/network failures are
          # invisible in the journal.
          #
          # NOT in the lane's clones: the lane fetches them itself, every rule
          # applied there asks GitHub rather than local refs, and a concurrent
          # `fetch --prune` could fail the lane's own fetch and cost an episode.
          if [ "$in_lane_clone" = 0 ]; then
            fetch_err=$(git -C "$repo_dir" fetch --prune origin 2>&1 >/dev/null) || {
              first_err=$(printf '%s\n' "$fetch_err" | head -1)
              log "WARN: fetch failed for $repo_name, skipping: $first_err"
              continue
            }
          fi

          # The default branch, as origin says. Empty when it cannot be
          # resolved to a commit (no origin/HEAD and no origin/main, or a
          # dangling origin/HEAD after a rename): then neither the ancestor
          # rule nor the PR rule runs for this repo, because both need to know
          # which branch is the trunk.
          default_ref=$(git -C "$repo_dir" symbolic-ref -q --short refs/remotes/origin/HEAD 2>/dev/null || true)
          [ -n "$default_ref" ] || default_ref=origin/main
          git -C "$repo_dir" rev-parse --verify -q "$default_ref^{commit}" >/dev/null 2>&1 || default_ref=""

          for wt_dir in "$repo_dir"/.worktrees/*/; do
            [ -d "$wt_dir" ] || continue
            wt_name=$(basename "$wt_dir")

            # Strict mode: a registered linked worktree, or not ours to judge.
            if [ "$WORKTREE_STRICT" != 0 ] && { [ -L "''${wt_dir%/}" ] || [ ! -f "$wt_dir/.git" ]; }; then
              log "keeping $repo_name/$wt_name: not a git worktree"
              continue
            fi

            # lgtm review worktrees are detached-HEAD checkouts of refs/pull/N/head.
            # The generic merged/aged checks below can't catch them: there's no
            # local branch (so `branch=HEAD`), the PR head SHA is rarely on
            # origin/main directly (squash merges), and `last_commit_epoch` is
            # the PR commit time which keeps moving. So they accumulated
            # forever -- one ~14 GB pile across several private repos.
            # Fix: ask GitHub for state and prune if MERGED or CLOSED.
            #
            # Names: lgtm creates `lgtm-pr-<N>` (lgtm/src/worktree.ts
            # LGTM_WT_PREFIX) since 2026-09-16. It moved off `pr-<N>` because
            # the maven-renovate lane uses `.worktrees/pr-<N>` in mono. This
            # rule matched only `pr-<N>`, so for three weeks it reaped the
            # lane's merged trees and none of lgtm's. Both are matched now;
            # `pr-<N>` keeps its pre-existing behaviour (a merged lane tree is
            # done, and the guards in remove_merged_worktree still apply).
            if [ "$WORKTREE_STRICT" = 0 ] && [[ "$wt_name" =~ ^(lgtm-)?pr-([0-9]+)$ ]] && [ -n "$repo_slug" ]; then
              pr_num="''${BASH_REMATCH[2]}"
              gh_timeout="''${DISK_CLEANUP_GH_TIMEOUT:-30}"
              pr_view=$(timeout "$gh_timeout" gh pr view "$pr_num" --json state,headRefOid --repo "$repo_slug" 2>/dev/null || echo "")
              pr_state=$(jq -r '.state // empty' <<<"$pr_view" 2>/dev/null || echo "")
              if [ "$in_lane_clone" = 1 ] && { [ "$pr_state" = "MERGED" ] || [ "$pr_state" = "CLOSED" ]; }; then
                # As the lane's own prune does: a commit made here after the PR's
                # last head was never pushed, and is the lane's work.
                pr_head=$(jq -r '.headRefOid // empty' <<<"$pr_view" 2>/dev/null || echo "")
                wt_head=$(git -C "$wt_dir" rev-parse HEAD 2>/dev/null || echo "")
                if [ -z "$pr_head" ] || [ -z "$wt_head" ] || { [ "$wt_head" != "$pr_head" ] \
                     && ! git -C "$wt_dir" merge-base --is-ancestor "$wt_head" "$pr_head" 2>/dev/null; }; then
                  log "WARN: keeping lane worktree, HEAD is not at or behind PR #$pr_num's head: $repo_name/$wt_name"
                  continue
                fi
              fi
              if [ "$pr_state" = "MERGED" ] || [ "$pr_state" = "CLOSED" ]; then
                remove_merged_worktree "$repo_dir" "$wt_dir" "$repo_name" "$wt_name" "lgtm pr-$pr_num worktree ($pr_state)"
                continue
              fi
              # OPEN / unknown -> leave alone, fall through to generic checks
            fi

            # Check if merged into the default branch. origin/HEAD, not a
            # hard-coded origin/main: two of the work repos default to master,
            # where this could never fire.
            head_sha=$(git -C "$wt_dir" rev-parse HEAD 2>/dev/null) || continue
            if [ -n "$default_ref" ] \
               && git -C "$repo_dir" merge-base --is-ancestor "$head_sha" "$default_ref" 2>/dev/null; then
              if [ "$WORKTREE_STRICT" != 0 ]; then
                # PRs there are squash-merged, so this is a tree without a
                # commit of its own: its worker may not have begun, or waits on
                # something. Nothing is lost with it; it gets the long window.
                touched_rc=0
                tree_touched_since "$wt_dir" "$WORKTREE_MAX_AGE_DAYS" || touched_rc=$?
                if [ "$touched_rc" != 1 ]; then
                  log "keeping $repo_name/$wt_name: no commit of its own yet (touched within ''${WORKTREE_MAX_AGE_DAYS}d or unknown)"
                  continue
                fi
              fi
              remove_merged_worktree "$repo_dir" "$wt_dir" "$repo_name" "$wt_name" "merged worktree"
              continue
            fi

            branch=$(git -C "$wt_dir" rev-parse --abbrev-ref HEAD 2>/dev/null || echo "HEAD")

            # Squash-merged (or closed) per GitHub, branch possibly kept.
            # Never for the default branch itself, nor for the usual long-lived
            # branch names: a checkout of main is not a PR's branch, whatever
            # a release PR or a fork's PR from its own main happens to be
            # called.
            case "$branch" in main|master|develop|"''${default_ref#origin/}") pr_rule=0 ;; *) pr_rule=1 ;; esac
            [ -n "$default_ref" ] || pr_rule=0
            if [ "$pr_rule" = 1 ] && worktree_pr_done "$wt_dir" "$branch" "$repo_slug"; then
              if [ "$PR_DONE_STATE" != "MERGED" ]; then
                if [ "$WORKTREE_STRICT" != 0 ]; then
                  log "keeping $PR_DONE_LABEL (closed, never merged): $repo_name/$wt_name"
                  continue
                fi
                # Closed, never merged: may yet be reopened. The long window.
                touched_rc=0
                tree_touched_since "$wt_dir" "$WORKTREE_MAX_AGE_DAYS" || touched_rc=$?
                if [ "$touched_rc" != 1 ]; then
                  log "WARN: keeping $PR_DONE_LABEL (closed unmerged, touched within ''${WORKTREE_MAX_AGE_DAYS}d or unknown): $repo_name/$wt_name"
                  continue
                fi
              fi
              remove_merged_worktree "$repo_dir" "$wt_dir" "$repo_name" "$wt_name" "$PR_DONE_LABEL"
              continue
            fi

            # Strict mode has no age-only rule either.
            if [ "$WORKTREE_STRICT" != 0 ]; then
              log "keeping $repo_name/$wt_name: no merged PR contains its HEAD (branch $branch)"
              continue
            fi

            # Never the age-only rule in the lane's clones; see lane_clones.
            if [ "$in_lane_clone" = 1 ]; then
              continue
            fi

            # Check age + remote status for abandoned worktrees
            last_commit_epoch=$(git -C "$wt_dir" log -1 --format="%ct" 2>/dev/null) || continue
            now_epoch=$(date +%s)
            age_days=$(( (now_epoch - last_commit_epoch) / 86400 ))

            if [ "$age_days" -ge "$WORKTREE_MAX_AGE_DAYS" ]; then
              # Check if remote branch still exists
              has_remote=false
              if [ "$branch" != "HEAD" ] && \
                 git -C "$repo_dir" show-ref --verify --quiet "refs/remotes/origin/$branch" 2>/dev/null; then
                has_remote=true
              fi

              if [ "$has_remote" = "false" ]; then
                # Same liveness guard: "last commit is old" says nothing about
                # whether a session is sitting in the tree right now. A long
                # investigation on an old base looks exactly like this.
                if worktree_removal_blocked "$wt_dir" "abandoned worktree" "$repo_name/$wt_name"; then
                  continue
                fi

                # Minimum-age floor: a revived worktree has fresh mtimes but an old
                # last commit, and the revived session's DB timestamp may be stale.
                # The floor keeps it from being reaped the following night.
                touched_rc=0
                tree_touched_since "$wt_dir" "$WORKTREE_MIN_AGE_DAYS" || touched_rc=$?
                if [ "$touched_rc" = 0 ]; then
                  log "WARN: keeping abandoned worktree (tree touched within ''${WORKTREE_MIN_AGE_DAYS}d): $repo_name/$wt_name"
                  continue
                fi
                if [ "$touched_rc" != 1 ]; then
                  log "WARN: keeping abandoned worktree, freshness scan failed: $repo_name/$wt_name"
                  continue
                fi

                log "Removing abandoned worktree ($age_days days old): $repo_name/$wt_name"
                git -C "$repo_dir" worktree remove "$wt_dir" --force 2>&1 || true
              fi
            fi
          done

          # Clean up stale worktree metadata
          [ "$WORKTREE_STRICT" != 0 ] || git -C "$repo_dir" worktree prune 2>/dev/null || true
        done

        log "Worktree cleanup complete"
      }
  '';

in
lib.mkMerge [

  # ==========================================================================
  # CLOUDBOX: the nightly reclaimer, plus its alarm.
  # ==========================================================================
  (lib.mkIf isCloudbox {
  home.file.".local/bin/disk-cleanup" = {
    executable = true;
    text = ''
      #!${pkgs.bash}/bin/bash
      set -euo pipefail

      PATH="${lib.makeBinPath [
        pkgs.coreutils
        pkgs.findutils
        pkgs.gh
        pkgs.git
        pkgs.gnugrep
        pkgs.gnused
        pkgs.jq
        pkgs.nix
        pkgs.python3
        pkgs.util-linux
      ]}:$PATH"

      PROJECTS="$HOME/projects"
      BAZEL_BASE="$HOME/.cache/bazel/_bazel_$(whoami)"
      WORKTREE_MAX_AGE_DAYS=14
      # Floor below which NO worktree is eligible for removal, merged and
      # spotless or not. See "--- worktree removal guards ---" below for why
      # this exists and why it is 2 rather than 0.
      WORKTREE_MIN_AGE_DAYS=2
      # Strict mode is devbox's; see worktreeGuardsSh.
      WORKTREE_STRICT=0
      WORKTREE_DRY_RUN=0
      NIX_KEEP_GENERATIONS=3

      log() { echo "[disk-cleanup] $(date '+%Y-%m-%d %H:%M:%S') $*"; }

      ${worktreeGuardsSh}
      # Make the GitHub token available so `gh auth git-credential` (configured
      # as the credential helper for https://github.com in home.base.nix) can
      # authenticate `git fetch` against private repos. Without this, fetches
      # of private HTTPS remotes (mono and others) fail and
      # the worktree-pruning step skips those repos. Login shells export this
      # via home.cloudbox.nix, but systemd user units inherit a minimal env.
      GH_TOKEN_FILE="/run/secrets/github_api_token"
      if [ -r "$GH_TOKEN_FILE" ]; then
        export GH_TOKEN="$(cat "$GH_TOKEN_FILE")"
      else
        log "WARN: $GH_TOKEN_FILE not readable; private fetches will fail"
      fi

      # --- 1. Nix garbage collection ---
      cleanup_nix() {
        log "Pruning nix generations..."

        # HM generations (user)
        nix-env --delete-generations "+$NIX_KEEP_GENERATIONS" \
          --profile "$HOME/.local/state/nix/profiles/home-manager" 2>&1 || true

        # User nix profile generations (bead workstation-cvau: previously
        # unpruned, accumulated 37 generations pinning 9.6 GiB beyond current)
        nix-env --delete-generations "+$NIX_KEEP_GENERATIONS" \
          --profile "$HOME/.local/state/nix/profiles/profile" 2>&1 || true

        # System generations (requires sudo)
        sudo nix-env --delete-generations "+$NIX_KEEP_GENERATIONS" \
          --profile /nix/var/nix/profiles/system 2>&1 || true

        # Stale /tmp nix GC-root symlinks (>14d old, owned by this user):
        # ad-hoc `nix build -o /tmp/...` symlinks otherwise pin entire old
        # NixOS system closures indefinitely (measured 54 roots / 21.6 GiB).
        python3 ${cleanupTmpGcRootsPy} 2>&1 || log "WARN: stale /tmp nix GC-root sweep failed"

        sudo nix-collect-garbage 2>&1 || true
        log "Nix GC complete"
      }

      ${worktreeCleanupSh}
      # --- 3. Bazel cache purge ---
      # Unconditionally nuke per-workspace output bases, the shared
      # --disk_cache, and the external repository cache. This trades
      # next-day "cold build" cost for never running out of disk.
      # Replaces the prior orphan-only logic, which couldn't recover
      # space from live worktrees (the actual source of bloat).
      # Design: docs/plans/2026-04-29-bazel-cache-nightly-purge-design.md
      cleanup_bazel() {
        log "Purging Bazel caches..."
        local bazel_freed_kb=0
        local before_kb after_kb

        # 3a. Per-workspace output bases (~/.cache/bazel/_bazel_dev/<hash>/).
        # Skip 'install/' (Bazel's installer cache, not workspace-specific,
        # ~189 MB; deleting it forces a re-extract for nothing).
        if [ -d "$BAZEL_BASE" ]; then
          for entry_path in "$BAZEL_BASE"/*; do
            [ -d "$entry_path" ] || continue
            entry=$(basename "$entry_path")
            [ "$entry" = "install" ] && continue

            # Server safety: if a live JVM holds this base, skip it.
            # Stale lock files are common; an actual server has
            # server/server.pid.txt with a live PID.
            local pid_file="$entry_path/server/server.pid.txt"
            if [ -f "$pid_file" ]; then
              local server_pid
              server_pid=$(cat "$pid_file" 2>/dev/null || echo "")
              if [ -n "$server_pid" ] && kill -0 "$server_pid" 2>/dev/null; then
                local cwd_hint=""
                if [ -f "$entry_path/lock" ]; then
                  cwd_hint=$(grep -oP '(?<=^cwd=).*' "$entry_path/lock" 2>/dev/null || echo "?")
                fi
                log "WARN: skipping output base $entry, server PID $server_pid alive (cwd=$cwd_hint)"
                continue
              fi
            fi

            local size_kb size_h err_out
            size_kb=$(du -sk "$entry_path" 2>/dev/null | cut -f1 || true)
            size_h=$(du -sh "$entry_path" 2>/dev/null | cut -f1 || true)
            if err_out=$(sudo rm -rf "$entry_path" 2>&1); then
              log "Removed output base $entry (''${size_h:-?})"
              bazel_freed_kb=$((bazel_freed_kb + ''${size_kb:-0}))
            else
              log "WARN: failed to remove output base $entry: $err_out"
            fi
          done
        fi

        # 3b. Shared --disk_cache (~/bazel-diskcache, configured by the
        # home-manager-generated ~/.bazelrc in home.base.nix -- the HOME rc
        # is read after the workspace rc, so it overrides mono/.bazelrc's
        # relative --disk_cache path; mono builds write here too).
        # Bazel's own GC keeps this at <=5 GB. Removing the contents
        # (not the dir) avoids "directory not found" errors on next build.
        # Leave tmp/ alone in case Bazel has in-flight writes there.
        local diskcache="$HOME/bazel-diskcache"
        if [ -d "$diskcache" ]; then
          before_kb=$(du -sk "$diskcache" 2>/dev/null | cut -f1 || true)
          for sub in ac cas gc; do
            [ -d "$diskcache/$sub" ] && rm -rf "$diskcache/$sub" 2>/dev/null || true
          done
          after_kb=$(du -sk "$diskcache" 2>/dev/null | cut -f1 || true)
          local diff_kb=$((''${before_kb:-0} - ''${after_kb:-0}))
          if [ "$diff_kb" -gt 0 ]; then
            log "Purged ~/bazel-diskcache ($((diff_kb / 1024)) MB freed)"
            bazel_freed_kb=$((bazel_freed_kb + diff_kb))
          fi
        fi

        # 3c. External repository cache (~/bazel-cache/repository).
        # Downloaded Maven jars, source tarballs, etc. Refetching costs
        # network time on the next build.
        local repocache="$HOME/bazel-cache/repository"
        if [ -d "$repocache" ]; then
          before_kb=$(du -sk "$repocache" 2>/dev/null | cut -f1 || true)
          if rm -rf "$repocache" 2>/dev/null; then
            log "Purged ~/bazel-cache/repository ($((''${before_kb:-0} / 1024)) MB freed)"
            bazel_freed_kb=$((bazel_freed_kb + ''${before_kb:-0}))
          else
            log "WARN: failed to remove ~/bazel-cache/repository"
          fi
        fi

        log "Bazel cleanup complete: $((bazel_freed_kb / 1024)) MB freed total"
      }

      # --- 4. Safe cache cleanup ---
      cleanup_caches() {
        log "Cleaning safe caches..."

        # Application caches that re-download on demand
        for cache_dir in \
          "$HOME/.cache/Cypress" \
          "$HOME/.cache/coursier" \
          "$HOME/.cache/pnpm" \
          "$HOME/.cache/pip" \
          "$HOME/.cache/ms-playwright" \
          "$HOME/.cache/node-gyp" \
          "$HOME/.cache/electron" \
          "$HOME/.cache/go-build" \
          "$HOME/.bun/install/cache" \
          "$HOME/.npm/_cacache" \
        ; do
          if [ -d "$cache_dir" ]; then
            size=$(du -sh "$cache_dir" 2>/dev/null | cut -f1)
            rm -rf "$cache_dir"
            log "Removed $cache_dir ($size)"
          fi
        done

        # NB: _cacache above, NOT $HOME/.npm wholesale. $HOME/.npm/_npx holds
        # UNPACKED packages that long-running `npm exec` processes execute out
        # of -- the Slack and nx MCP servers were observed running directly
        # from _npx binaries. Deleting it kills them mid-session. _cacache is
        # only the download cache and was measured at 35 GB.
        #
        # NB: $HOME/.bun/install/cache ONLY, NOT $HOME/.bun/install/global.
        #
        # NB: $HOME/.cache/uv is deliberately NOT cleared here and `uv cache
        # prune` is NOT called: codex-lb executes directly out of
        # ~/.cache/uv/archive-v0/ and holds the uv cache lock continuously
        # (causing `uv cache prune` to block indefinitely).

        # Prune unreferenced packages from the pnpm content-addressable store.
        local pnpm_bin=""
        pnpm_bin=$(command -v pnpm 2>/dev/null || true)
        [ -n "$pnpm_bin" ] || { [ -x "$HOME/.local/bin/pnpm" ] && pnpm_bin="$HOME/.local/bin/pnpm"; }
        if [ -n "$pnpm_bin" ]; then
          timeout 120 "$pnpm_bin" store prune >/dev/null 2>&1 \
            && log "Pruned pnpm store" \
            || log "WARN: pnpm store prune failed or timed out"
        fi

        # Idle goose-upgrade-probe Rust target dir (bead workstation-cvau:
        # outside ~/projects so cargo-reap never saw it; reached 37.7 GiB).
        # Hold the probe's flock across both the freshness check and rm -rf so
        # a probe starting mid-delete cannot lose its CARGO_TARGET_DIR.
        local probe_target="$HOME/.cache/goose-upgrade-probe/honk-target"
        local probe_lock="/run/user/$(id -u)/goose-upgrade-probe.lock"
        if [ -d "$probe_target" ]; then
          (
            exec 9>>"$probe_lock"
            if flock -n 9; then
              if [ -z "$(find "$probe_target" -mtime -7 -print -quit 2>/dev/null)" ]; then
                size=$(du -sh "$probe_target" 2>/dev/null | cut -f1)
                rm -rf "$probe_target"
                log "Removed idle $probe_target ($size)"
              fi
            else
              log "Keeping $probe_target (goose-upgrade-probe lock held)"
            fi
          ) || log "WARN: honk-target cleanup failed"
        fi

        # Stale /var/tmp/goose-probe.* scratch dirs (>7d, owned by this user)
        find /var/tmp -maxdepth 1 -user "$(id -u)" -name "goose-probe.*" -mtime +7 -exec rm -rf {} + 2>/dev/null || true

        # Stale /tmp files
        sudo find /tmp -maxdepth 1 -name "nix-shell.*" -mtime +1 -exec rm -rf {} + 2>/dev/null || true
        sudo find /tmp -maxdepth 1 -name "nix-*" -mtime +7 -exec rm -rf {} + 2>/dev/null || true
        sudo find /tmp -maxdepth 1 -name "pip-*" -mtime +1 -exec rm -rf {} + 2>/dev/null || true
        sudo find /tmp -maxdepth 1 -name "pyright-*" -mtime +1 -exec rm -rf {} + 2>/dev/null || true
        sudo find /tmp -maxdepth 1 -name "fp-digest-*" -mtime +1 -exec rm -rf {} + 2>/dev/null || true
        # nx's native file cache: 173 dirs / 1.83 GB on cloudbox 2026-09-21,
        # 144 of them older than a week. cleanup_tmp_scratch below cannot see
        # these -- each is far under its 100 MB per-entry floor, which is a
        # floor on purpose (it is what stops an age-and-size sweep from
        # chewing through small live scratch). A known cache name is exactly
        # the case that floor should not apply to, so it goes here instead.
        sudo find /tmp -maxdepth 1 -name "nx-native-file-cache-*" -mtime +7 -exec rm -rf {} + 2>/dev/null || true

        cleanup_tmp_scratch

        log "Cache cleanup complete"
      }

      # --- 4b. Stale /tmp scratch directories ---
      #
      # The name-pattern sweep above only catches tool-generated names
      # (nix-shell.*, pip-*, ...). It caught none of the 26 GB of abandoned
      # agent-session scratch found on cloudbox in 2026-08: build checkouts,
      # throwaway clones and $(mktemp -d) trees with arbitrary names, the
      # oldest from June. Those accumulate forever, so sweep by AGE and SIZE
      # instead of by name.
      #
      # Three guards, because /tmp on this host is shared by a dozen concurrent
      # agent sessions and one of them deleting another's working tree is a
      # real data-loss event:
      #
      #   1. older than TMP_SCRATCH_AGE_DAYS and at least TMP_SCRATCH_MIN_MB
      #   2. no live process has it as cwd/exe or holds an fd inside it
      #      (paths_in_use, the same probe cleanup_worktrees now uses)
      #   3. if it is a git repo: skip when dirty OR carrying unpushed commits
      #
      # Guard 3 distinguishes a REAL repo from a gutted `.git` left behind by a
      # half-removed worktree. An earlier version of this conflated "git cannot
      # read this" with "this has uncommitted work" and would have protected
      # 12 GB of unrecoverable junk forever while sounding careful.
      TMP_SCRATCH_AGE_DAYS=${toString tmpScratchAgeDays}
      TMP_SCRATCH_MIN_MB=${toString tmpScratchMinMb}
      TMP_SCRATCH_ROOTS="${tmpScratchRoots}"

      cleanup_tmp_scratch() {
        log "Sweeping stale /tmp scratch (>''${TMP_SCRATCH_AGE_DAYS}d, >=''${TMP_SCRATCH_MIN_MB}MB)..."
        # Unquoted on purpose: TMP_SCRATCH_ROOTS is a space-separated list and
        # each root must arrive as its own argv entry.
        # shellcheck disable=SC2086
        python3 - "$TMP_SCRATCH_AGE_DAYS" "$TMP_SCRATCH_MIN_MB" $TMP_SCRATCH_ROOTS <<'PYEOF' || log "WARN: /tmp scratch sweep failed"
      ${tmpScratchSweepPy}
      PYEOF
      }

      # --- 4c. Docker reclamation ---
      #
      # MEASURED ON CLOUDBOX 2026-09-21, at 100% full with zero bytes free:
      #
      #   TYPE           TOTAL  ACTIVE  SIZE      RECLAIMABLE
      #   Images           328       7  68.79GB   67.78GB (98%)
      #   Local Volumes     30      15   2.78GB    2.52GB (90%)
      #   Build Cache       40       0  51.09MB   51.09MB
      #
      # /var/lib/docker was 69 GB of the 75 GB in /var. A by-hand
      # `docker image prune -a` + `builder prune -a` reclaimed 67 GB and took
      # the box from 98% to 81%. Nothing in this file touched docker before
      # this section existed, so that by-hand reclaim had no successor and the
      # pile simply restarted.
      #
      # THE PREDICATE, AND WHY IT IS NOT A BLANKET PRUNE. A bare
      # `docker image prune -a` on a box shared by ~15 concurrent agent
      # sessions deletes the image somebody built twenty minutes ago and is
      # mid-task on. `--filter until=<age>` is the whole reason this is safe to
      # automate: it is evaluated against the image's CREATION time, so a
      # locally-built image is protected for DOCKER_IMAGE_AGE_HOURS after it is
      # built, which covers the mid-task case that matters.
      #
      # State the cost of that predicate plainly, because the option name
      # oversells it: `until` is creation time, NOT last-used time. A base
      # image pulled two months ago and used every day is still older than the
      # cutoff and WILL be pruned whenever no container references it. That
      # costs a re-pull, which is the deliberate trade -- docker exposes no
      # last-used timestamp to filter on, so the alternative is not a better
      # predicate, it is no automation at all.
      #
      # ORDER IS LOAD-BEARING. A stopped container pins its image, so pruning
      # containers first is what makes their images prunable in the same run.
      # Reversing these two steps silently under-reclaims -- by 21 images on
      # the day this was written, one per leaked `bufbuild/buf` run.
      #
      # VOLUMES ARE NEVER TOUCHED, not even with an `until` filter. 15 of the
      # 30 on this box were in use and volumes hold real data (the aigateway
      # dev stack's Postgres among them); an unreferenced volume is also the
      # normal resting state of a database between `compose down` and the next
      # `compose up`. Reclaiming 2.5 GB is not worth a class of deletion whose
      # failure mode is unrecoverable. If volumes ever matter, that is a human
      # decision, not a nightly one.
      #
      # 4c-1 IS A DIFFERENT PROBLEM FROM 4c-2..4 -- a bug, not accumulation.
      # Testcontainers containers are supposed to be reaped by `ryuk`, its
      # sidecar, when a test run dies abnormally. Twelve of them from a single
      # afternoon (2026-09-14) were still RUNNING seven days later, holding
      # memory on a box that OOMs, each one pinning an image against 4c-3.
      #
      # THE CAUSE WAS NOT TESTCONTAINERS, and the first two explanations
      # reached for it were both wrong. An orphaned bridge interface,
      # br-934b036cef30, was left DOWN on this host holding a route for
      # 172.17.0.0/16 -- docker0's own subnet -- ahead of docker0's:
      #
      #   172.17.0.0/16 dev br-934b036cef30 ... src 172.17.0.1 linkdown
      #   172.17.0.0/16 dev docker0         ... src 172.17.0.1
      #   $ ip route get 172.17.0.2   ->   dev br-934b036cef30
      #
      # With net.ipv4.conf.all.ignore_routes_with_linkdown=0 the dead route
      # wins, so every packet from the host to a default-bridge container was
      # black-holed. Ryuk lives on the default bridge. It STARTED fine, which
      # is what made this hard to see: the test client's TCP connect to the
      # published port was accepted by docker-proxy and then never answered,
      # so the client proceeded, created its containers, and ryuk timed out
      # with clients=0 and reaped nothing. dockerd's journal records the step
      # change exactly: 451 `removed containers=1` lines up to 2026-09-10
      # 16:08 and not one since -- the dockerd restart on 2026-09-13 19:02 is
      # what re-added docker0's route BEHIND the orphan's.
      #
      # The bridge was deleted on 2026-09-21 and ryuk verified working again
      # (a client connects, registers its label filter, and disconnects). It
      # is a host-state fix with nothing to express in Nix; it is written down
      # here because the NEXT person to see leaked testcontainers will
      # otherwise re-derive "testcontainers is flaky" from the same symptoms.
      # If they recur, check `ip route get 172.17.0.2` FIRST.
      #
      # So this sweep is a BACKSTOP for a reaper that can be prevented from
      # doing its job by something entirely outside it, keyed on the label
      # testcontainers stamps on everything it creates. It is not a
      # replacement for ryuk and must not be read as one: ryuk reaps in
      # seconds, this reaps after a day.
      #
      # COMPOSE OWNERSHIP WINS, IN ALL THREE CONTAINER/IMAGE STEPS. The
      # aigateway dev stack (dev-postgres-1, dev-gateway-1, dev-redis-1) is
      # somebody's actual development environment running in the same daemon,
      # and its Postgres data lives in an ANONYMOUS volume -- there is no
      # `volumes:` key in its compose file, so the ledger is bound to the
      # container, not to a named volume. Its RestartPolicy is `no`. So if
      # that stack is ever down for longer than DOCKER_CONTAINER_AGE_HOURS --
      # which the operating skill explicitly supports, via a flag that turns
      # it off -- a plain `container prune` would delete dev-postgres-1, its
      # volume would dangle unbound, and the next `compose up --no-recreate`
      # would build a fresh Postgres on a fresh volume. No volume is deleted
      # and the ledger is gone anyway. That is why 4c-2 skips compose-owned
      # containers explicitly (alongside `lgtm-pin`) and 4c-3 carries
      # `label!=com.docker.compose.project`, rather than relying on the
      # containers happening to be running at 03:00.
      #
      # THE IMAGE PRUNE IS GATED ON DISK PRESSURE, and that gate is not
      # timidity. Once ryuk is reaping properly, no testcontainer exists at
      # 03:00, so every test base image is unreferenced -- and their upstream
      # creation dates are ancient (redis:7-alpine 2026-08-18, postgres:16-
      # alpine 2026-04-21), so no value of `until` protects them. A nightly
      # `-a` would therefore re-pull the whole test image set every morning,
      # for ~15 agent sessions behind one NAT address, and any private-
      # registry image would come back as "pull access denied" for whichever
      # session's ECR token had expired. Above the threshold that trade is
      # obviously worth it; below it there is nothing to buy.
      DOCKER_TESTCONTAINER_AGE_HOURS=''${DOCKER_TESTCONTAINER_AGE_HOURS:-24}
      DOCKER_CONTAINER_AGE_HOURS=''${DOCKER_CONTAINER_AGE_HOURS:-168}
      DOCKER_IMAGE_AGE_HOURS=''${DOCKER_IMAGE_AGE_HOURS:-168}
      DOCKER_BUILD_CACHE_AGE_HOURS=''${DOCKER_BUILD_CACHE_AGE_HOURS:-72}
      DOCKER_BUILD_CACHE_MAX_SPACE=''${DOCKER_BUILD_CACHE_MAX_SPACE:-8G}
      # Root-filesystem percentage at or above which the image prune escalates
      # from dangling-only to `-a`. The box was at 81% after the by-hand
      # reclaim and 87-99% on an ordinary working day, so 70 is a line it
      # crosses when it is genuinely accumulating and not otherwise.
      DOCKER_IMAGE_PRUNE_ALL_PCT=''${DOCKER_IMAGE_PRUNE_ALL_PCT:-70}
      # Space-separated JSON pin files whose `.image_digest` must survive
      # `image prune -a` even when no container references the image between
      # sweeps (e.g. depsworker's pinned lane image, which is rebuilt only on
      # explicit pin bumps and ages past DOCKER_IMAGE_AGE_HOURS in a week).
      DOCKER_PIN_FILES=''${DOCKER_PIN_FILES-$HOME/projects/eng-agent-platform/lanes/depsworker.pin}

      # Run one prune and report what it reclaimed. Never fails the script: a
      # docker hiccup at 03:00 must not abort the steps after it.
      docker_prune_step() {
        local what="$1"; shift
        local out reclaimed
        if out=$("$@" 2>&1); then
          # Two shapes on purpose: container/image prune say "Total reclaimed
          # space: N", `builder prune` says "Total:\tN". Verified against moby
          # 28.5.2 on this host; matching only the first silently reported
          # every build-cache prune as "nothing reclaimed".
          reclaimed=$(grep -E '^Total( reclaimed space)?:' <<<"$out" || true)
          log "Docker $what pruned: ''${reclaimed:-nothing reclaimed}"
        else
          log "WARN: docker $what prune failed: $out"
        fi
      }

      cleanup_docker() {
        local docker_bin
        # DOCKER_BIN is a test seam, in the same spirit as TMP_SCRATCH_ROOTS:
        # nothing shipped sets it, the suite does. It is not a convenience --
        # without it the suite's "docker is not installed" case would fall
        # through to the absolute path below and drive the REAL daemon on
        # cloudbox, deleting real containers to prove a negative.
        docker_bin=''${DOCKER_BIN:-}
        [ -n "$docker_bin" ] || docker_bin=$(command -v docker 2>/dev/null || true)
        # The unit's PATH (see systemd.user.services.disk-cleanup below)
        # carries /run/current-system/sw/bin, but the script's own PATH prefix
        # does not, so do not depend on the lookup alone.
        [ -n "$docker_bin" ] || docker_bin=/run/current-system/sw/bin/docker
        if [ ! -x "$docker_bin" ]; then
          log "Docker not installed; skipping docker reclamation"
          return 0
        fi
        if ! "$docker_bin" info >/dev/null 2>&1; then
          log "WARN: docker daemon unreachable; skipping docker reclamation"
          return 0
        fi

        log "Reclaiming docker storage..."

        # 4c-1. Leaked testcontainers, running or not.
        #
        # AGED BY HAND, not by `--filter until=`. The three prunes below all
        # accept that filter; `docker ps` does NOT -- moby 28.5.2 on this host
        # answers `invalid filter 'until'` and exits 1, despite `until` being
        # listed for ps in docker's own filtering docs. Under `set -e` inside a
        # process substitution that is a silently empty list, i.e. a sweep that
        # reports success and sweeps nothing. So the age test is explicit, and
        # a container whose creation time cannot be parsed is KEPT.
        local id info created labels created_epoch age_hours now
        now=$(date +%s)
        while read -r id; do
          [ -n "$id" ] || continue
          info=$("$docker_bin" inspect "$id" \
            --format '{{.Created}}|{{json .Config.Labels}}' 2>/dev/null || true)
          if [ -z "$info" ]; then
            log "WARN: skipping $id, docker inspect returned nothing"
            continue
          fi
          created=''${info%%|*}
          labels=''${info#*|}
          created_epoch=$(date -d "$created" +%s 2>/dev/null || echo 0)
          if [ "''${created_epoch:-0}" -le 0 ]; then
            log "WARN: skipping $id, unparseable creation time: $created"
            continue
          fi
          age_hours=$(( (now - created_epoch) / 3600 ))
          if [ "$age_hours" -lt "$DOCKER_TESTCONTAINER_AGE_HOURS" ]; then
            continue
          fi
          case "$labels" in
            *com.docker.compose.project*)
              log "WARN: skipping $id, carries a compose label as well as a testcontainers one"
              continue
              ;;
          esac
          # -v, not just -f. Every testcontainers redis carries an anonymous
          # /data volume; without -v this sweep would convert a running leak
          # into a permanently dangling volume that the no-volume-prune line
          # then guarantees nobody ever reclaims. `rm -v` removes only THAT
          # container's anonymous volumes -- exactly what ryuk itself does
          # (v=1 in its own remove call) -- and touches no named volume.
          if "$docker_bin" rm -fv "$id" >/dev/null 2>&1; then
            log "Removed leaked testcontainer $id (''${age_hours}h old)"
          else
            log "WARN: failed to remove leaked testcontainer $id"
          fi
        done < <("$docker_bin" ps -aq \
                   --filter label=org.testcontainers=true 2>/dev/null || true)

        # 4c-2. Stopped containers. Before images, per ORDER above.
        #
        # SWEPT BY HAND, not by `docker container prune --filter label!=...`.
        # MEASURED ON CLOUDBOX 2026-12-31 (moby 29.10.2): passing two
        # `--filter 'label!=...'` flags to `container prune` only excludes
        # containers carrying BOTH labels -- a container with only
        # `com.docker.compose.project` OR only `lgtm-pin` is deleted.
        # `lgtm-mono` pins its port-test and rollback images via persistent
        # stopped (`Created`) containers labelled `lgtm-pin=1`, so we must
        # protect both label families independently. Uses `docker rm` without
        # `-f` (refuses to kill a container that started between ps and rm)
        # and without `-v` (never touches volumes).
        local stopped_ids stopped_removed=0 rm_out
        if ! stopped_ids=$("$docker_bin" ps -aq \
                             --filter status=created \
                             --filter status=exited \
                             --filter status=dead 2>&1); then
          log "WARN: failed to list stopped containers: $stopped_ids"
        else
          while read -r id; do
            [ -n "$id" ] || continue
            info=$("$docker_bin" inspect "$id" \
              --format '{{.Created}}|{{json .Config.Labels}}' 2>/dev/null || true)
            if [ -z "$info" ]; then
              log "WARN: skipping stopped container $id, docker inspect returned nothing"
              continue
            fi
            created=''${info%%|*}
            labels=''${info#*|}
            created_epoch=$(date -d "$created" +%s 2>/dev/null || echo 0)
            if [ "''${created_epoch:-0}" -le 0 ]; then
              log "WARN: skipping stopped container $id, unparseable creation time: $created"
              continue
            fi
            age_hours=$(( (now - created_epoch) / 3600 ))
            if [ "$age_hours" -lt "$DOCKER_CONTAINER_AGE_HOURS" ]; then
              continue
            fi
            case "$labels" in
              *'"com.docker.compose.project":'*|*'"lgtm-pin":'*)
                continue
                ;;
            esac
            if rm_out=$("$docker_bin" rm "$id" 2>&1); then
              stopped_removed=$((stopped_removed + 1))
            else
              log "WARN: failed to remove stopped container $id: $rm_out"
            fi
          done <<<"$stopped_ids"
          log "Docker stopped containers swept: ''${stopped_removed} removed"
        fi

        # 4c-3. Unreferenced images. `-a` only under disk pressure: without it
        # a merely-dangling prune leaves the 98% behind, since these are
        # tagged images nothing references rather than untagged layers -- but
        # with it unconditionally, every test base image is re-pulled daily.
        # See the gate's rationale above the knobs.
        #
        # PINNED IMAGES ARE HELD ACROSS THE PRUNE. `docker image prune` only
        # accepts `until` and `label` filters (no `id!=`), so a brief stopped
        # container per pinned `.image_digest` uses Docker's own reference
        # count to keep the current pin alive while letting old digests reap
        # once the pin moves forward. If a pin file exists and cannot be read
        # or held, fail safe by skipping the image prune for this run.
        local -a pin_holds=()
        local pin_hold_failed=0 pin_file pin_digest hold_name inspect_out
        # Unquoted on purpose: DOCKER_PIN_FILES is a space-separated list.
        # shellcheck disable=SC2086
        for pin_file in $DOCKER_PIN_FILES; do
          if [ ! -f "$pin_file" ]; then
            log "WARN: pinned image file $pin_file not found; skipping hold"
            continue
          fi
          pin_digest=$(python3 -c '
      import json, re, sys
      try:
          with open(sys.argv[1], encoding="utf-8") as fh:
              d = json.load(fh).get("image_digest", "")
      except Exception:
          sys.exit(1)
      if isinstance(d, str) and re.fullmatch(r"sha256:[0-9a-f]{64}", d):
          print(d)
      ' "$pin_file" 2>/dev/null || true)
          if [ -z "$pin_digest" ]; then
            log "WARN: could not read valid image_digest from $pin_file; skipping image prune"
            pin_hold_failed=1
            continue
          fi
          if ! inspect_out=$("$docker_bin" image inspect "$pin_digest" 2>&1); then
            case "$inspect_out" in
              *"No such image"*)
                log "Pinned image $pin_digest ($pin_file) not present locally; no hold needed"
                continue
                ;;
              *)
                log "WARN: docker image inspect failed for $pin_digest ($pin_file): $inspect_out; skipping image prune"
                pin_hold_failed=1
                continue
                ;;
            esac
          fi
          hold_name="disk-cleanup-pin-hold-''${pin_digest:7:12}"
          case " ''${pin_holds[*]:-} " in
            *" $hold_name "*) continue ;;
          esac
          # Clear any leftover hold container from an interrupted prior run.
          "$docker_bin" rm -fv "$hold_name" >/dev/null 2>&1 || true
          if "$docker_bin" create --name "$hold_name" --entrypoint true "$pin_digest" >/dev/null 2>&1; then
            pin_holds+=("$hold_name")
            log "Holding pinned image $pin_digest ($pin_file) across image prune"
          else
            log "WARN: failed to hold pinned image $pin_digest ($pin_file); skipping image prune"
            pin_hold_failed=1
          fi
        done

        local root_pct
        root_pct=$(df --output=pcent / 2>/dev/null | tail -1 | tr -dc '0-9' || true)
        if [ -z "$root_pct" ]; then
          # Cannot measure -> escalate. The failure this whole section exists
          # for is a disk at zero bytes free; the cost of being wrong in the
          # other direction is a re-pull.
          log "WARN: could not read root filesystem usage; pruning images as if under pressure"
          root_pct=100
        fi
        if [ "$pin_hold_failed" -ne 0 ]; then
          log "WARN: pin hold failed; skipping image prune to protect pinned images"
        elif [ "$root_pct" -ge "$DOCKER_IMAGE_PRUNE_ALL_PCT" ]; then
          docker_prune_step "images (all unreferenced, root at ''${root_pct}%)" \
            "$docker_bin" image prune -af \
            --filter "until=''${DOCKER_IMAGE_AGE_HOURS}h" \
            --filter 'label!=com.docker.compose.project'
        else
          docker_prune_step "images (dangling only, root at ''${root_pct}%)" \
            "$docker_bin" image prune -f \
            --filter "until=''${DOCKER_IMAGE_AGE_HOURS}h" \
            --filter 'label!=com.docker.compose.project'
        fi

        if [ "''${#pin_holds[@]}" -gt 0 ]; then
          for hold_name in "''${pin_holds[@]}"; do
            if ! "$docker_bin" rm -fv "$hold_name" >/dev/null 2>&1; then
              log "WARN: failed to release pin-hold container $hold_name"
            fi
          done
        fi

        # 4c-4. Build cache. `-a` is required for BuildKit regular cache layers
        # (without `-a`, `builder prune` only reaps dangling build cache and
        # left 39.5 GiB untouched while reporting 103 kB freed, bead
        # workstation-cvau). Under disk pressure, also enforce a size cap so
        # shared parent layers kept alive by recent builds cannot grow
        # unboundedly.
        docker_prune_step "build cache" \
          "$docker_bin" builder prune -af \
          --filter "until=''${DOCKER_BUILD_CACHE_AGE_HOURS}h"
        if [ "$root_pct" -ge "$DOCKER_IMAGE_PRUNE_ALL_PCT" ]; then
          docker_prune_step "build cache (cap ''${DOCKER_BUILD_CACHE_MAX_SPACE}, root at ''${root_pct}%)" \
            "$docker_bin" builder prune -af \
            --max-used-space "$DOCKER_BUILD_CACHE_MAX_SPACE"
        fi

        # NO `docker volume prune`, and no `system prune --volumes`. See above.
        log "Docker reclamation complete"
      }

      # --- Main ---
      log "Starting disk cleanup..."
      log "Disk before: $(df -h / | tail -1 | awk '{print $3, "used,", $4, "free,", $5}')"

      cleanup_nix
      cleanup_worktrees
      cleanup_bazel
      cleanup_caches
      cleanup_docker

      log "Disk after:  $(df -h / | tail -1 | awk '{print $3, "used,", $4, "free,", $5}')"
      log "Disk cleanup complete"
    '';
  };

  # Systemd service for disk cleanup
  systemd.user.services.disk-cleanup = {
    Unit = {
      Description = "Nightly disk cleanup (worktrees, caches, nix GC)";
    };
    Service = {
      Type = "oneshot";
      ExecStart = "%h/.local/bin/disk-cleanup";
      StandardOutput = "journal";
      StandardError = "journal";
      Nice = 19;
      IOSchedulingClass = "idle";
      MemoryHigh = "2G";
      MemoryMax = "4G";
      MemorySwapMax = "0";
      OOMPolicy = "continue";
      Environment = [
        "HOME=%h"
        # /run/wrappers/bin must precede /run/current-system/sw/bin so `sudo`
        # resolves to the setuid wrapper, not the non-setuid symlink in
        # /run/current-system/sw/bin (which exits 1 with "sudo: must be owned
        # by uid 0 and have the setuid bit set" and aborts the script under
        # `set -e`).
        "PATH=${pkgs.nix}/bin:${pkgs.git}/bin:/run/wrappers/bin:/run/current-system/sw/bin"
      ];
    };
  };

  # Timer: run daily at 3 AM
  systemd.user.timers.disk-cleanup = {
    Unit = {
      Description = "Nightly disk cleanup timer";
    };
    Timer = {
      OnCalendar = "*-*-* 03:00:00";
      Persistent = true;
      RandomizedDelaySec = "30min";
    };
    Install = {
      WantedBy = [ "timers.target" ];
    };
  };

  # ==========================================================================
  # bazel-reap: ORPHANED output bases, during the day.
  #
  # WHAT THE NIGHTLY ALREADY DOES, so this is not confused with it.
  # cleanup_bazel 3a above purges EVERY output base unconditionally, skipping
  # only ones whose server PID is alive. It is deliberately not orphan-aware --
  # see its own comment, and the 2026-04-29 design doc. That is correct at
  # 03:00, when nobody is working. It is not something you can run at 14:00.
  #
  # So the gap is the other 23 hours. WHAT THAT GAP IS ACTUALLY WORTH, measured
  # rather than assumed, because the first version of this comment guessed and
  # guessed high:
  #
  #   Bazel names an output base md5(workspace path) -- verified against the
  #   live base. Mapping every base the nightly removed between 2026-09-17 and
  #   09-21 back to a path, 31 of 39 belonged to a workspace that STILL EXISTS.
  #   This reaper would have kept all 31. Only 8 were orphans it could touch,
  #   and four of those were under 2 MB. Upper bound on what it could have
  #   reclaimed: roughly 3 GB/day on a 393 GB disk.
  #
  # THIS IS HYGIENE, NOT A DISK LEVER, and the comment says so because the
  # temptation to re-promote it is real -- I did exactly that on 2026-09-21,
  # reasoning that since base COUNT had risen from 1-15 to 17-20 a night, more
  # bases must mean more orphans. That inference is wrong: more bases means
  # more CONCURRENT LIVE WORKTREES, which is the population this reaper is
  # specifically built not to touch. bead workstation-o5s1.9 had already
  # recorded the correct read on 09-16 ("6 of 8 bases belong to LIVE
  # worktrees... reaping is hygiene") and the reversal should not have happened.
  #
  # 2026-10-13 AMENDMENT: THE PRESSURE TIER AS A DISK LEVER.
  # The "hygiene, not a disk lever" claim above held for ORPHANS. On 2026-10-13,
  # cloudbox's root disk reached 100% full, and Bazel held ~67G of idle
  # live-workspace bases across 20 output bases with dead servers. The pressure
  # tier added below is the disk lever, gated at root used >= 80% (5 points
  # below disk-watch's 85% alarm, so it acts before paging a human).
  #
  # The invariant is preserved and restated: everything reaped is still
  # something the nightly would reap (the nightly requires only a dead server).
  # bazel-reap never deletes something the nightly keeps; it only deletes it
  # earlier, and only under disk pressure.
  #
  # Note the deliberate trade-off: a cold rebuild of a live worktree idle >= 3h
  # (or >= 30m for lgtm-pr-* workspaces). Bazel servers idle out after 300s, so
  # server liveness alone cannot protect an in-progress session; command.log
  # idle age is the signal.
  #
  # For scale, on 2026-09-21 with the box at 87%: all of bazel is 13 GB of the
  # 327 GB in use (~/.cache/bazel 11G, ~/bazel-cache 1.7G). The drivers are
  # elsewhere -- ~/projects 90G, /var 75G, /nix 48G, /tmp 41G. Anyone arriving
  # here to solve a disk-full problem should start there, not with this file.
  #
  # NOTE THE POLICY INTERACTION, which cuts the yield further: the obvious
  # orphan source is "agent finishes a PR and runs `git worktree remove`", but
  # ~/.agents/AGENTS.md explicitly BANS that -- an open PR keeps its
  # worktree until merged. So the mechanism that would generate orphans during
  # the day is partly suppressed by convention, which is consistent with the
  # 8-in-39 measurement above.
  #
  # IT IS STILL WORTH THE ~120 LINES, on three grounds and no more than three:
  # the deletion path is a strict subset of the nightly's (below), so the added
  # risk is near zero; 3 GB/day arriving hours earlier is free once written;
  # and the journal lines it emits are the only ongoing measurement of the
  # orphan rate anyone has. If that rate is ever observed to be ~0 for a month,
  # delete this whole block rather than tuning it.
  #
  # WHY THIS IS SAFE TO RUN HOURLY WHEN THE NIGHTLY IS NOT. This reaper's
  # deletion criteria are a STRICT SUBSET of the nightly's: outside pressure
  # it requires the recorded workspace to be GONE *and* the server to be dead;
  # under disk pressure (used >= 80%) it also reaps live-workspace bases whose
  # server is dead and whose command.log has been idle for >= 3h (or >= 30m for
  # lgtm-pr-*). Both tiers require a dead server, whereas the nightly requires
  # only a dead server unconditionally. Every base this removes is one the
  # nightly would also have removed, just sooner. There is no case where
  # bazel-reap deletes something disk-cleanup would have kept.
  #
  # CONSERVATISM IS FREE HERE, which is the property that shapes the whole
  # script. Anything ambiguous -- no marker, unreadable marker, probe failure,
  # rate limit hit -- is KEPT, because the nightly is a guaranteed backstop a
  # few hours away. A wrong "keep" costs one night of disk. A wrong "reap"
  # costs a running build. Those are not symmetric, so every branch below fails
  # towards keeping.
  #
  # THREE THINGS MEASURED ON CLOUDBOX 2026-09-21 that the code depends on:
  #
  #   1. `rm -rf` ALONE CANNOT DELETE A BASE. Bazel leaves external-repo dirs
  #      read-only -- 319 of them in the single live base at the time -- and
  #      rm exits 1 having deleted everything it could reach. Verified on a
  #      fixture: 7 entries of residue. `chmod -R u+w` first fixes it, and
  #      every file in a real base is owned by dev, so no sudo is required.
  #      (The nightly uses `sudo rm -rf`, which also works, via
  #      CAP_DAC_OVERRIDE. A timer that fires every 15 minutes is not a thing
  #      to hand root, and it does not need it.)
  #
  #   2. THAT FAILED rm DESTROYS THE EVIDENCE FOR ITS OWN RETRY. On the same
  #      fixture the partial delete removed DO_NOT_BUILD_HERE and server/
  #      before hitting the read-only tree. A base in that state can never be
  #      classified again: "no marker" is indistinguishable from "reaper died
  #      here", so a conservative test keeps it forever. This is not
  #      hypothetical -- it is what the manual reap on 2026-09-16 left behind.
  #
  #      Hence RENAME-THEN-DELETE. The base is moved to a `_reaping-` sibling
  #      (rename(2), same directory, atomic) while its evidence is still
  #      intact, and only then chmod'd and removed. After the rename the tree
  #      is unambiguously garbage: a later pass retries it without needing to
  #      classify anything, and the nightly's own glob sweeps it as a backstop
  #      because the prefix is deliberately NOT dot-hidden (`*` skips dotfiles;
  #      a `.reaping-` name would be invisible to the very backstop it needs).
  #      This is a deviation from the bead's "capture the workspace path before
  #      deleting" -- it achieves the same thing without a sidecar file that
  #      could itself be lost.
  #
  #   3. OUTSIDE PRESSURE, A BASE WITH A LIVE WORKSPACE IS NOT REAPED EVEN IF
  #      ITS SERVER IS DEAD; UNDER PRESSURE, IT IS REAPED ONLY WHEN IDLE.
  #      Bazel servers idle out after max_idle_secs, which home.base.nix sets
  #      to 300 on cloudbox (5 minutes), so a worktree someone is actively
  #      working in has no server for most of its life. Outside pressure,
  #      workspace existence unconditionally pins the base. Under pressure
  #      (root used >= 80%), server liveness alone cannot protect active work,
  #      so command.log idle age (>= 30m for lgtm-pr-*, >= 3h otherwise) is
  #      required before reaping.
  #
  # WHY NO GUARD 4 (the opencode session table) ON THE ORPHAN PATH, and why
  # the pressure tier DOES consult it (and /proc).
  # For orphans, GUARD 4 is unnecessary because a live opencode session holds
  # NO /proc handle in its worktree, but its worktree directory EXISTS. A session
  # whose directory was already deleted is already dead (see
  # reviving-worktree-orphaned-sessions). So workspace existence subsumes the
  # session table on the orphan path.
  #
  # FOR THE PRESSURE TIER, THE WORKSPACE STILL EXISTS. Existence no longer
  # protects it. Bazel servers idle out after 300s, so an agent actively editing
  # code or planning a next step in a worktree often has no running bazel server.
  # To avoid destroying the output base under an active session, the pressure tier
  # explicitly checks the opencode and goose session tables (sessionOwnsPy) to protect any
  # workspace updated within the idle window (3h, or 30m for lgtm-pr-*), and
  # runs pathsInUsePy (/proc probe) immediately before renaming to protect any
  # in-flight compiler or build processes inside the base.
  #
  # 2026-12-02 AMENDMENT: THE CONTAINER TIER (LGTM-MONO SERVICE BASES).
  #
  # WHY THIS TIER EXISTS.
  # The lgtm-mono docker container (the lgtm review service) runs Bazel with
  # `--output_user_root=/home/dev/.local/state/lgtm/mono/bazel`. That is host
  # disk, bind-mounted at the same path inside the container. It creates one
  # output base <root>/<32-hex md5 of workspace path>/ per org/mono PR
  # worktree (/home/dev/projects/mono/.worktrees/lgtm-pr-<N>), each 3-5 GB.
  # The service frees a base only when its PR merges, and nothing else touches
  # this root: the nightly cleanup_bazel and bazel-reap's other tiers only know
  # ~/.cache/bazel/_bazel_$USER. An unmerged or closed PR would leave its base
  # behind forever, and during active review bursts this root grew to 36 GB in
  # 30 minutes, filling cloudbox's disk to 100% in the past.
  #
  # WHY PID LIVENESS IS NOT USED.
  # `<base>/server/server.pid.txt` records the PID in the container's PID
  # namespace. That number means nothing on the host -- checking it with
  # `kill -0` checks a completely unrelated host process or non-existent PID.
  # Instead, server liveness is determined via the host /proc probe
  # (bazelReapInUsePy / pathsInUsePy), which inspects cwd and open fds across all
  # host processes (including the container JVM). If the probe reports in_use
  # or fails ("error"), the base is KEPT.
  #
  # WHY THIS TIER IS NOT PRESSURE-GATED (THE 6 H POLICY).
  # Approved policy (Jonathan): reap a base in that root when it has been idle
  # for more than 6 hours (360 minutes, seam BAZEL_REAP_CONTAINER_IDLE_MIN) AND
  # no bazel server (or any process) is using it, using rename-then-delete,
  # regardless of disk pressure. Unlike developer workspaces where an agent
  # might be actively coding, review bases belong to finished or paused PR
  # reviews. If not merged, they sit indefinitely. Reaping them after 6 hours
  # of inactivity prevents unbounded accumulation regardless of disk usage.
  # UNDER PRESSURE (root used >= PRESSURE_PCT), the window shrinks to
  # LGTM_IDLE_MIN (30 min), the rule the pressure tier already applies to the
  # lgtm-pr-* bases of the old lgtm service, which these bases replace one for
  # one. Without it the tier bounds accumulation but gives no burst relief:
  # measured the hour org/mono moved here (2026-12-02), 21 bases of
  # 3.4 GB appeared in 45 minutes, one per new PR head, with the box at 82%.
  #
  # IDLE AGE AND GUARDS.
  # Idle age is judged by the newest mtime among `<base>/command.log`,
  # `<base>/server/`, and `<base>/DO_NOT_BUILD_HERE`. If none of them exists,
  # the base is KEPT (cannot prove idle age). The session-table guard
  # (sessionOwnsPy) does not apply here because container sessions run in
  # docker and are not recorded in the host goose sessions.db.
  home.file.".local/bin/bazel-reap" = {
    executable = true;
    text = ''
      #!${pkgs.bash}/bin/bash
      # NOTE: `set -e` is deliberately absent, for the same reason disk-watch
      # omits it. This is a janitor on a 15-minute timer; a non-zero exit puts
      # the unit into `failed`, a state nobody reads, and stops the NEXT pass
      # from being scheduled cleanly. Every step degrades to a log line.
      set -uo pipefail

      PATH="''${BAZEL_REAP_PATH_PREFIX:+$BAZEL_REAP_PATH_PREFIX:}${lib.makeBinPath [ pkgs.coreutils ]}:$PATH"

      # Seams. Nothing shipped overrides these; the suite does.
      BASE="''${BAZEL_REAP_BASE:-$HOME/.cache/bazel/_bazel_$(whoami)}"
      CONTAINER_BASE="''${BAZEL_REAP_CONTAINER_BASE:-$HOME/.local/state/lgtm/mono/bazel}"
      # Rehearsal: classify exactly as a real pass would, delete nothing, and
      # say "would reap". Same seam and same rationale as TMP_SCRATCH_DRY_RUN.
      DRY_RUN="''${BAZEL_REAP_DRY_RUN:-}"
      # Bases per pass. A base is 3 GB of small files and the box can be at
      # single-digit GB free with live builds running; unbounded deletion is an
      # I/O storm in the same class as the nix GC that disk-watch refuses to
      # automate. Four per pass at four passes an hour is 48 GB/hour of
      # headroom, far above the observed fill rate, while never monopolising
      # the disk. Anything over the limit is simply left for the next pass.
      MAX_PER_PASS="''${BAZEL_REAP_MAX:-4}"

      # Pressure thresholds and seams. Pressure tier reaps live workspaces idle
      # >= IDLE_MIN (or LGTM_IDLE_MIN for lgtm-pr-*) when root disk used% >= PRESSURE_PCT.
      PRESSURE_PCT="''${BAZEL_REAP_PRESSURE_PCT:-80}"
      case "$PRESSURE_PCT" in ""|*[!0-9]*) PRESSURE_PCT=80 ;; esac

      LGTM_IDLE_MIN="''${BAZEL_REAP_LGTM_IDLE_MIN:-30}"
      case "$LGTM_IDLE_MIN" in ""|*[!0-9]*) LGTM_IDLE_MIN=30 ;; esac

      IDLE_MIN="''${BAZEL_REAP_IDLE_MIN:-180}"
      case "$IDLE_MIN" in ""|*[!0-9]*) IDLE_MIN=180 ;; esac

      CONTAINER_IDLE_MIN="''${BAZEL_REAP_CONTAINER_IDLE_MIN:-360}"
      case "$CONTAINER_IDLE_MIN" in ""|*[!0-9]*) CONTAINER_IDLE_MIN=360 ;; esac

      used_pct="''${BAZEL_REAP_USED_PCT:-}"
      if [ -n "$used_pct" ]; then
        used_pct="''${used_pct%%%}"
      else
        used_pct=$(df --output=pcent / 2>/dev/null | tail -1 | tr -dc '0-9' || true)
      fi

      under_pressure=0
      case "$used_pct" in
        ""|*[!0-9]*) under_pressure=0 ;;
        *)
          if [ "$used_pct" -ge "$PRESSURE_PCT" ]; then
            under_pressure=1
          fi
          ;;
      esac

      # The container tier's window: 6 h, or the lgtm-pr-* window under pressure.
      container_idle_min="$CONTAINER_IDLE_MIN"
      if [ "$under_pressure" -eq 1 ] && [ "$LGTM_IDLE_MIN" -lt "$container_idle_min" ]; then
        container_idle_min="$LGTM_IDLE_MIN"
      fi

      # Staging prefix. NOT dot-prefixed: see the header. Must not collide with
      # a bazel md5 base name, which is 32 hex characters.
      TRASH_PREFIX="_reaping-"

      log() { printf '[bazel-reap] %s\n' "$*"; }

      reaped=0
      freed_kb=0

      # chmod-then-rm, the only sequence that actually empties a base. Returns
      # non-zero if anything survived, in which case the caller leaves the
      # staged directory for a later pass rather than pretending success.
      purge_tree() {
        local tree="$1"
        chmod -R u+w "$tree" 2>/dev/null || true
        rm -rf "$tree" 2>/dev/null
        [ ! -e "$tree" ]
      }

      if [ -d "$BASE" ]; then
        # --- 1. Finish what an earlier pass started in BASE. -----------------
        # Staged trees are garbage by construction, so this needs no liveness
        # reasoning at all -- that decision was made before the rename.
        for tree in "$BASE"/"$TRASH_PREFIX"*; do
          [ -d "$tree" ] || continue
          if purge_tree "$tree"; then
            log "purged staged leftover $(basename "$tree")"
          else
            log "WARN: staged leftover $(basename "$tree") did not fully delete; will retry"
          fi
        done

      orphan_candidates=()
      pressure_candidates=()

      # --- 2. Classify each output base. -----------------------------------
      for entry in "$BASE"/*; do
        [ -d "$entry" ] || continue
        name=$(basename "$entry")

        case "$name" in
          # install/ is Bazel's own installer cache, shared by every workspace
          # and not owned by any of them; cache/ is the repository cache. The
          # nightly skips install/ for the same reason. Neither has a marker,
          # so both would be KEPT by the test below anyway -- they are named
          # here so that intent is explicit rather than incidental.
          install|cache) continue ;;
          "$TRASH_PREFIX"*) continue ;;
        esac

        marker="$entry/DO_NOT_BUILD_HERE"
        # Absent or empty marker: cannot classify. This is the state a failed
        # delete leaves behind (measured -- see header note 2), so it must
        # NEVER be read as "orphan". The nightly clears these.
        if [ ! -s "$marker" ]; then
          log "keep $name (no workspace marker; leaving to the nightly)"
          continue
        fi

        workspace=$(head -1 "$marker" 2>/dev/null) || workspace=""
        if [ -z "$workspace" ]; then
          log "keep $name (workspace marker unreadable)"
          continue
        fi

        pid_file="$entry/server/server.pid.txt"

        if [ ! -e "$workspace" ]; then
          # --- ORPHAN CANDIDATE ---
          # Workspace is gone. A live server pins the base regardless of what
          # happened to the directory. PID reuse can only cause a false
          # "alive" here, which over-keeps.
          if [ -f "$pid_file" ]; then
            server_pid=$(cat "$pid_file" 2>/dev/null || echo "")
            if [ -n "$server_pid" ] && kill -0 "$server_pid" 2>/dev/null; then
              log "keep $name (server pid $server_pid alive despite missing workspace)"
              continue
            fi
          fi
          orphan_candidates+=("$name|$workspace|$entry")
        else
          # --- WORKSPACE EXISTS ---
          # Low pressure: keep all bases whose workspace is live.
          if [ "$under_pressure" -eq 0 ]; then
            log "keep $name (workspace live: $workspace)"
            continue
          fi

          # High pressure tier: reap if server is dead, command.log exists,
          # stat succeeds, and idle age >= threshold (30m for lgtm-pr-*, 180m otherwise).
          if [ -f "$pid_file" ]; then
            server_pid=$(cat "$pid_file" 2>/dev/null || echo "")
            if [ -n "$server_pid" ] && kill -0 "$server_pid" 2>/dev/null; then
              log "keep $name (server pid $server_pid alive: $workspace)"
              continue
            fi
          fi

          cmd_log="$entry/command.log"
          if [ ! -f "$cmd_log" ]; then
            log "keep $name (missing command.log: $workspace)"
            continue
          fi

          mtime=$(stat -c %Y "$cmd_log" 2>/dev/null || true)
          case "$mtime" in
            ""|*[!0-9]*)
              log "keep $name (could not stat command.log: $workspace)"
              continue
              ;;
          esac

          ws_base=$(basename "$workspace")
          case "$ws_base" in
            lgtm-pr-*) req_idle_min="$LGTM_IDLE_MIN" ;;
            *) req_idle_min="$IDLE_MIN" ;;
          esac

          now=$(date +%s)
          idle_sec=$((now - mtime))
          [ "$idle_sec" -lt 0 ] && idle_sec=0
          idle_min=$((idle_sec / 60))

          if [ "$idle_min" -lt "$req_idle_min" ]; then
            log "keep $name (idle ''${idle_min}m < ''${req_idle_min}m under pressure ''${used_pct}%: $workspace)"
            continue
          fi

          # Session guard: keep if a goose session updated workspace within window
          goose_db="''${BAZEL_REAP_GOOSE_DB:-$HOME/.local/share/goose/sessions/sessions.db}"
          session_verdict=$(${pkgs.python3}/bin/python3 ${bazelReapSessionPy} "$workspace" "$((req_idle_min * 60))" "$goose_db")
          case "$session_verdict" in
            free) ;;
            session)
              if [ "$req_idle_min" -ge 60 ]; then
                window_desc="$((req_idle_min / 60))h"
              else
                window_desc="''${req_idle_min}m"
              fi
              log "keep $name (agent session active in $workspace within $window_desc)"
              continue
              ;;
            # unknown, or empty because the probe crashed (its stderr is in
            # the journal): keep, but SAY so -- a probe that silently fails
            # must not masquerade as "a session is active".
            *)
              log "WARN: keep $name (session probe failed or unknown: '$session_verdict')"
              continue
              ;;
          esac

          pressure_candidates+=("$idle_sec|$name|$workspace|$entry|$req_idle_min")
        fi
      done

      # --- 3. Drain orphans up to MAX_PER_PASS. ----------------------------
      # Orphans take priority over pressure reaps under the shared limit.
      for item in "''${orphan_candidates[@]:-}"; do
        [ -n "$item" ] || continue
        IFS='|' read -r name workspace entry <<<"$item"

        if [ "$reaped" -ge "$MAX_PER_PASS" ]; then
          log "rate limit reached ($MAX_PER_PASS this pass); $name waits for the next one"
          break
        fi

        reap_desc="workspace gone: $workspace"

        if [ -n "$DRY_RUN" ]; then
          size_kb=$(du -sk "$entry" 2>/dev/null | cut -f1)
          case "''${size_kb:-}" in ""|*[!0-9]*) size_kb=0 ;; esac
          log "would reap $name ($((size_kb / 1024)) MB, $reap_desc)"
          reaped=$((reaped + 1))
          freed_kb=$((freed_kb + size_kb))
          continue
        fi

        # Pre-rename re-check for orphans
        if [ -e "$workspace" ]; then
          log "keep $name (workspace reappeared during scan: $workspace)"
          continue
        fi

        staged="$BASE/$TRASH_PREFIX$name.$$"
        if ! mv "$entry" "$staged" 2>/dev/null; then
          log "WARN: could not stage $name for deletion; skipping"
          continue
        fi

        reaped=$((reaped + 1))
        size_kb=$(du -sk "$staged" 2>/dev/null | cut -f1)
        case "''${size_kb:-}" in ""|*[!0-9]*) size_kb=0 ;; esac
        if purge_tree "$staged"; then
          log "reaped $name ($((size_kb / 1024)) MB, $reap_desc)"
          freed_kb=$((freed_kb + size_kb))
        else
          log "WARN: staged $name but could not fully delete it; will retry next pass"
        fi
      done

      # --- 4. Drain pressure candidates (oldest first) with remaining quota.
      sorted_pressure=()
      if [ "''${#pressure_candidates[@]}" -gt 0 ]; then
        while IFS= read -r line; do
          [ -n "$line" ] && sorted_pressure+=("$line")
        done < <(printf '%s\n' "''${pressure_candidates[@]}" | sort -t '|' -k1,1nr)
      fi

      for item in "''${sorted_pressure[@]:-}"; do
        [ -n "$item" ] || continue
        IFS='|' read -r idle_sec name workspace entry req_idle_min <<<"$item"

        if [ "$reaped" -ge "$MAX_PER_PASS" ]; then
          log "rate limit reached ($MAX_PER_PASS this pass); $name waits for the next one"
          break
        fi

        idle_min=$((idle_sec / 60))
        if [ "$idle_min" -ge 60 ]; then
          idle_desc="$((idle_min / 60))h"
        else
          idle_desc="''${idle_min}m"
        fi
        reap_desc="idle $idle_desc under pressure ''${used_pct}%: $workspace"

        if [ -n "$DRY_RUN" ]; then
          size_kb=$(du -sk "$entry" 2>/dev/null | cut -f1)
          case "''${size_kb:-}" in ""|*[!0-9]*) size_kb=0 ;; esac
          log "would reap $name ($((size_kb / 1024)) MB, $reap_desc)"
          reaped=$((reaped + 1))
          freed_kb=$((freed_kb + size_kb))
          continue
        fi

        # Pre-rename re-check for pressure candidates
        pid_file="$entry/server/server.pid.txt"
        if [ -f "$pid_file" ]; then
          server_pid=$(cat "$pid_file" 2>/dev/null || echo "")
          if [ -n "$server_pid" ] && kill -0 "$server_pid" 2>/dev/null; then
            log "keep $name (server pid $server_pid became active before action)"
            continue
          fi
        fi

        cmd_log="$entry/command.log"
        if [ ! -f "$cmd_log" ]; then
          log "keep $name (command.log vanished before action: $workspace)"
          continue
        fi

        mtime=$(stat -c %Y "$cmd_log" 2>/dev/null || true)
        case "$mtime" in
          ""|*[!0-9]*)
            log "keep $name (could not stat command.log before action: $workspace)"
            continue
            ;;
        esac

        now=$(date +%s)
        idle_sec=$((now - mtime))
        [ "$idle_sec" -lt 0 ] && idle_sec=0
        idle_min=$((idle_sec / 60))
        if [ "$idle_min" -lt "$req_idle_min" ]; then
          log "keep $name (became active before action: $workspace)"
          continue
        fi

        # Session guard re-check before action
        goose_db="''${BAZEL_REAP_GOOSE_DB:-$HOME/.local/share/goose/sessions/sessions.db}"
        session_verdict=$(${pkgs.python3}/bin/python3 ${bazelReapSessionPy} "$workspace" "$((req_idle_min * 60))" "$goose_db")
        case "$session_verdict" in
          free) ;;
          session)
            log "keep $name (agent session became active before action: $workspace)"
            continue
            ;;
          *)
            log "WARN: keep $name (session probe failed or unknown before action: '$session_verdict')"
            continue
            ;;
        esac

        # /proc probe immediately before rename
        proc_dir="''${BAZEL_REAP_PROC:-/proc}"
        in_use_verdict=$(${pkgs.python3}/bin/python3 ${bazelReapInUsePy} "$proc_dir" "$entry" 2>/dev/null)
        case "$in_use_verdict" in
          in_use)
            log "keep $name (in use by a live process)"
            continue
            ;;
          free)
            ;;
          *)
            log "keep $name (error probing /proc before action)"
            continue
            ;;
        esac

        staged="$BASE/$TRASH_PREFIX$name.$$"
        if ! mv "$entry" "$staged" 2>/dev/null; then
          log "WARN: could not stage $name for deletion; skipping"
          continue
        fi

        reaped=$((reaped + 1))
        size_kb=$(du -sk "$staged" 2>/dev/null | cut -f1)
        case "''${size_kb:-}" in ""|*[!0-9]*) size_kb=0 ;; esac
        if purge_tree "$staged"; then
          log "reaped $name ($((size_kb / 1024)) MB, $reap_desc)"
          freed_kb=$((freed_kb + size_kb))
        else
          log "WARN: staged $name but could not fully delete it; will retry next pass"
        fi
      done
      fi

      # --- 5. Container root pass ($CONTAINER_BASE). -----------------------
      if [ -d "$CONTAINER_BASE" ]; then
        # 5a. Finish what an earlier pass started in CONTAINER_BASE.
        # Staged trees are garbage by construction. Note: the lgtm-mono service's
        # own merge-time reaper uses the same _reaping- prefix on purpose.
        for tree in "$CONTAINER_BASE"/"$TRASH_PREFIX"*; do
          [ -L "$tree" ] && continue
          [ -d "$tree" ] || continue
          if purge_tree "$tree"; then
            log "purged staged leftover $(basename "$tree") (container)"
          else
            log "WARN: staged leftover $(basename "$tree") (container) did not fully delete; will retry"
          fi
        done

        container_candidates=()

        # 5b. Classify each container output base.
        for entry in "$CONTAINER_BASE"/*; do
          # A symlink is never a base: chmod -R would follow it to its target.
          [ -L "$entry" ] && continue
          [ -d "$entry" ] || continue
          name=$(basename "$entry")

          case "$name" in
            install|cache) continue ;;
            "$TRASH_PREFIX"*) continue ;;
          esac

          # Candidates are only direct children whose names are exactly 32 lowercase hex characters.
          if ! [[ "$name" =~ ^[0-9a-f]{32}$ ]]; then
            continue
          fi

          # Idle age: use the newest mtime among <base>/command.log, <base>/server/,
          # and <base>/DO_NOT_BUILD_HERE. If none of them exists, KEEP.
          newest_mtime=""
          has_target=0
          stat_failed=0
          for probe_file in "$entry/command.log" "$entry/server" "$entry/DO_NOT_BUILD_HERE"; do
            [ -e "$probe_file" ] || continue
            has_target=1
            mt=$(stat -c %Y "$probe_file" 2>/dev/null || true)
            case "$mt" in
              ""|*[!0-9]*)
                stat_failed=1
                break
                ;;
              *)
                if [ -z "$newest_mtime" ] || [ "$mt" -gt "$newest_mtime" ]; then
                  newest_mtime="$mt"
                fi
                ;;
            esac
          done

          if [ "$has_target" -eq 0 ]; then
            log "keep $name (container: no timestamp files)"
            continue
          fi

          if [ "$stat_failed" -ne 0 ] || [ -z "$newest_mtime" ]; then
            log "keep $name (container: could not stat timestamps)"
            continue
          fi

          now=$(date +%s)
          idle_sec=$((now - newest_mtime))
          [ "$idle_sec" -lt 0 ] && idle_sec=0
          idle_min=$((idle_sec / 60))

          if [ "$idle_min" -lt "$container_idle_min" ]; then
            log "keep $name (container: idle ''${idle_min}m < ''${container_idle_min}m)"
            continue
          fi

          # Server liveness: do NOT trust server/server.pid.txt. Its pid is in the
          # container's pid namespace and means nothing on the host. Treat the base
          # as in use if the /proc probe says the base path is in use. Measured live
          # (2026-12-02): the container's server JVM has its cwd in the WORKTREE, and
          # what it holds in the base is open fds (server/jvm.out, java.log.*; the
          # client also holds `lock`), which the host's /proc shows at the same path. Probe failure ("error") means KEEP.
          # Note: the session-table guard (sessionOwnsPy) does not apply here because
          # container sessions are not in host session DBs.
          proc_dir="''${BAZEL_REAP_PROC:-/proc}"
          in_use_verdict=$(${pkgs.python3}/bin/python3 ${bazelReapInUsePy} "$proc_dir" "$entry" 2>/dev/null)
          case "$in_use_verdict" in
            in_use)
              log "keep $name (container: in use by a live process)"
              continue
              ;;
            free)
              ;;
            *)
              log "keep $name (container: error probing /proc before action)"
              continue
              ;;
          esac

          container_candidates+=("$idle_sec|$name|$entry")
        done

        # 5c. Drain container candidates (oldest first) with remaining quota.
        sorted_container=()
        if [ "''${#container_candidates[@]}" -gt 0 ]; then
          while IFS= read -r line; do
            [ -n "$line" ] && sorted_container+=("$line")
          done < <(printf '%s\n' "''${container_candidates[@]}" | sort -t '|' -k1,1nr)
        fi

        for item in "''${sorted_container[@]:-}"; do
          [ -n "$item" ] || continue
          IFS='|' read -r idle_sec name entry <<<"$item"

          if [ "$reaped" -ge "$MAX_PER_PASS" ]; then
            log "rate limit reached ($MAX_PER_PASS this pass); $name waits for the next one"
            break
          fi

          idle_min=$((idle_sec / 60))
          if [ "$idle_min" -ge 60 ]; then
            idle_desc="$((idle_min / 60))h"
          else
            idle_desc="''${idle_min}m"
          fi
          reap_desc="container: idle $idle_desc"

          if [ -n "$DRY_RUN" ]; then
            size_kb=$(du -sk "$entry" 2>/dev/null | cut -f1)
            case "''${size_kb:-}" in ""|*[!0-9]*) size_kb=0 ;; esac
            log "would reap $name ($((size_kb / 1024)) MB, $reap_desc)"
            reaped=$((reaped + 1))
            freed_kb=$((freed_kb + size_kb))
            continue
          fi

          # Pre-rename re-check for container candidate:
          # 1. Re-check /proc probe immediately before rename
          proc_dir="''${BAZEL_REAP_PROC:-/proc}"
          in_use_verdict=$(${pkgs.python3}/bin/python3 ${bazelReapInUsePy} "$proc_dir" "$entry" 2>/dev/null)
          case "$in_use_verdict" in
            in_use)
              log "keep $name (container: in use by a live process)"
              continue
              ;;
            free)
              ;;
            *)
              log "keep $name (container: error probing /proc before action)"
              continue
              ;;
          esac

          # 2. Re-check idle age in case a command ran while earlier bases were deleting
          newest_mtime=""
          has_target=0
          stat_failed=0
          for probe_file in "$entry/command.log" "$entry/server" "$entry/DO_NOT_BUILD_HERE"; do
            [ -e "$probe_file" ] || continue
            has_target=1
            mt=$(stat -c %Y "$probe_file" 2>/dev/null || true)
            case "$mt" in
              ""|*[!0-9]*)
                stat_failed=1
                break
                ;;
              *)
                if [ -z "$newest_mtime" ] || [ "$mt" -gt "$newest_mtime" ]; then
                  newest_mtime="$mt"
                fi
                ;;
            esac
          done

          if [ "$has_target" -eq 0 ] || [ "$stat_failed" -ne 0 ] || [ -z "$newest_mtime" ]; then
            log "keep $name (container: timestamps changed before action)"
            continue
          fi

          now=$(date +%s)
          idle_sec=$((now - newest_mtime))
          [ "$idle_sec" -lt 0 ] && idle_sec=0
          idle_min=$((idle_sec / 60))
          if [ "$idle_min" -lt "$container_idle_min" ]; then
            log "keep $name (container: became active before action)"
            continue
          fi

          staged="$CONTAINER_BASE/$TRASH_PREFIX$name.$$"
          if ! mv "$entry" "$staged" 2>/dev/null; then
            log "WARN: could not stage $name (container) for deletion; skipping"
            continue
          fi

          reaped=$((reaped + 1))
          size_kb=$(du -sk "$staged" 2>/dev/null | cut -f1)
          case "''${size_kb:-}" in ""|*[!0-9]*) size_kb=0 ;; esac
          if purge_tree "$staged"; then
            log "reaped $name ($((size_kb / 1024)) MB, $reap_desc)"
            freed_kb=$((freed_kb + size_kb))
          else
            log "WARN: staged $name (container) but could not fully delete it; will retry next pass"
          fi
        done
      fi

      if [ "$reaped" -gt 0 ]; then
        verb="would free"
        [ -z "$DRY_RUN" ] && verb="freed"
        log "$reaped output base(s), $verb $((freed_kb / 1024)) MB"
      fi

      exit 0
    '';
  };

  systemd.user.services.bazel-reap = {
    Unit = {
      Description = "Reap orphaned and idle Bazel output bases";
    };
    Service = {
      Type = "oneshot";
      ExecStart = "%h/.local/bin/bazel-reap";
      StandardOutput = "journal";
      StandardError = "journal";
      # Nice=19 is real. IOSchedulingClass is set for consistency with the
      # sibling units and is a NO-OP on this host: /sys/block/nvme0n1/queue/
      # scheduler reads `[none]`, and ionice classes are only honoured by BFQ
      # and CFQ. So do not read this as disk isolation -- the actual bound on
      # I/O is MAX_PER_PASS. The nightly logs ~10s to delete a 3 GB base, so a
      # full pass is a few tens of seconds of I/O.
      Nice = 19;
      IOSchedulingClass = "idle";
      MemoryHigh = "1G";
      MemoryMax = "2G";
      MemorySwapMax = "0";
      OOMPolicy = "continue";
      Environment = [
        "HOME=%h"
        "PATH=/run/current-system/sw/bin"
      ];
    };
  };

  systemd.user.timers.bazel-reap = {
    Unit = {
      Description = "Reap orphaned and idle Bazel output bases timer";
    };
    Timer = {
      # Same shape as disk-watch, and for the same reason: OnUnitActiveSec is
      # measured from the last activation and a unit that has never run has
      # none, so OnStartupSec supplies the first. Persistent= is omitted
      # because replaying a missed pass is meaningless -- the next pass
      # re-derives everything from the filesystem.
      OnStartupSec = "10min";
      OnUnitActiveSec = "15min";
    };
    Install = {
      WantedBy = [ "timers.target" ];
    };
  };

  # ==========================================================================
  # cargo-reap: idle cargo target/ directories during the day.
  #
  # WHY THIS EXISTS. On 2026-10-13 cloudbox's root disk reached 100%. About
  # 97G was idle cargo target/ directories under ~/projects/{goose-patched*,honk*}
  # that had not been built in hours. Nothing automatic touches cargo target
  # directories: the nightly disk-cleanup does not scan ~/projects for them,
  # and bazel-reap only handles Bazel output bases whose workspace is gone.
  #
  # DUAL-TIER PRESSURE REAPING. Like bazel-reap, cargo-reap runs on a 15-minute
  # timer during the day, but balances hygiene against build interruption:
  #   - Hygiene tier: idle >= 168h / 7 days (CARGO_REAP_IDLE_H), reaped at ANY pressure.
  #   - Pressure tier: idle >= 3h (CARGO_REAP_PRESSURE_IDLE_H), reaped ONLY
  #     when disk used% >= 80% (CARGO_REAP_PRESSURE_PCT, 5 points below
  #     disk-watch's 85% warn threshold).
  #
  # SAFETY AND FAIL-SAFES:
  #   1. Process in-use probe: paths_in_use() checks whether any live process
  #      has the target or a file under it as cwd, exe, or open fd.
  #   2. Memory-mapped files (rust-analyzer guard): rust-analyzer's proc-macro
  #      server dlopens .so files from target/debug/deps, keeping them memory
  #      mapped without holding an open fd. Scanning /proc/<pid>/maps path column
  #      catches mapped files under target/.
  #   3. Fail-safe proc probe: if /proc cannot be inspected, keep everything.
  #   4. Stat error fail-safe: any stat error during idle-age calculation treats
  #      the target as fresh (keep).
  #   5. Stage-before-delete: os.rename() moves target into a staging trash dir
  #      (~/.cache/cargo-reap/trash) on the same filesystem before shutil.rmtree.
  #      Phase 0 of every pass purges leftovers in trash, so partial deletes are
  #      retried without reclassification.
  #   6. Always exits 0: a nonzero exit puts the unit into `failed`, stopping
  #      subsequent timer passes. Every error degrades to a log line.
  # ==========================================================================
  home.file.".local/bin/cargo-reap" = {
    executable = true;
    text = ''
      #!${pkgs.bash}/bin/bash
      # NOTE: `set -e` is deliberately absent, for the same reason disk-watch
      # and bazel-reap omit it. This is a janitor on a 15-minute timer; a non-zero
      # exit puts the unit into `failed`, a state nobody reads, and stops the
      # NEXT pass from being scheduled cleanly. Every step degrades to a log line.
      set -uo pipefail

      PATH="${lib.makeBinPath [
        pkgs.coreutils
        pkgs.python3
      ]}:$PATH"

      # Seams / env vars. Nothing shipped overrides these; the test suite does.
      export CARGO_REAP_ROOTS="''${CARGO_REAP_ROOTS:-$HOME/projects}"
      export CARGO_REAP_IDLE_H="''${CARGO_REAP_IDLE_H:-168}"
      export CARGO_REAP_PRESSURE_IDLE_H="''${CARGO_REAP_PRESSURE_IDLE_H:-3}"
      export CARGO_REAP_PRESSURE_PCT="''${CARGO_REAP_PRESSURE_PCT:-80}"
      export CARGO_REAP_MAX="''${CARGO_REAP_MAX:-3}"
      export CARGO_REAP_TRASH="''${CARGO_REAP_TRASH:-$HOME/.cache/cargo-reap/trash}"
      export CARGO_REAP_PROC="''${CARGO_REAP_PROC:-/proc}"
      export CARGO_REAP_GOOSE_DB="''${CARGO_REAP_GOOSE_DB:-}"
      export CARGO_REAP_DRY_RUN="''${CARGO_REAP_DRY_RUN:-}"
      export CARGO_REAP_USED_PCT="''${CARGO_REAP_USED_PCT:-}"

      ${pkgs.python3}/bin/python3 - <<'PYEOF'
      ${cargoReapPy}
      PYEOF
      exit 0
    '';
  };

  systemd.user.services.cargo-reap = {
    Unit = {
      Description = "Reap idle cargo target directories";
    };
    Service = {
      Type = "oneshot";
      ExecStart = "%h/.local/bin/cargo-reap";
      StandardOutput = "journal";
      StandardError = "journal";
      Nice = 19;
      IOSchedulingClass = "idle";
      MemoryHigh = "1G";
      MemoryMax = "2G";
      MemorySwapMax = "0";
      OOMPolicy = "continue";
      Environment = [
        "HOME=%h"
        "PATH=/run/current-system/sw/bin"
      ];
    };
  };

  systemd.user.timers.cargo-reap = {
    Unit = {
      Description = "Reap idle cargo target directories timer";
    };
    Timer = {
      OnStartupSec = "10min";
      OnUnitActiveSec = "15min";
    };
    Install = {
      WantedBy = [ "timers.target" ];
    };
  };

  })

  # ==========================================================================
  # CLOUDBOX disk-watch: the alarm BETWEEN nightly cleanups.
  #
  # The cleanup above is not the problem -- when it runs it reclaims 80-90G in
  # about fifteen minutes. The problem is that it runs once a day and nothing
  # watches the other twenty-three hours. Twice in four days the volume filled
  # in the evening and was rescued only because a human happened to look:
  #
  #   2026-08-25 20:18   362G used, 15G free,  97%
  #   2026-08-28 18:46   373G used, 3.6G free, 100%   <- killed a running episode
  #
  # The second one exited an automation mid-flight with
  # `echo: write error: No space left on device`, which is a failure mode that
  # cannot even report itself: the notification path needed a write too.
  #
  # WHY 85%, from the nightly log series rather than taste. Post-cleanup baseline
  # is 245-285G (65-76%). Ordinary pre-nightly peaks were 81%, 82%, 84%. The two
  # incident days ran +117G and +112G instead of the usual +47..55G. 85% of 393G
  # is 334G -- above the worst ordinary peak (314G), below both incidents.
  # Replayed against 2026-08-28 it fires around 13:30, five hours before the box
  # filled. So it is quiet on a normal day and early on a bad one, which is the
  # only combination worth paging for.
  #
  # WHY IT ONLY WARNS, having deliberately dropped the auto-cleanup half:
  #   1. disk-cleanup runs `cleanup_nix` FIRST (see "--- Main ---" above), and
  #      the cleaning-disk skill documents that above ~90% a nix GC can generate
  #      enough I/O pressure that socket-activated sshd stops answering, needing
  #      a console reset. Triggering at 90% would launch the box-wedging step
  #      exactly and only inside the danger zone.
  #   2. It would not have helped anyway. The bazel purge SKIPS any output base
  #      whose server PID is alive, and a spike like these is *caused* by three
  #      live bazel servers holding 12-25G each. At the moment of peak pressure
  #      almost everything worth reclaiming is exactly what gets skipped.
  # Constant hazard, near-zero benefit. A human (or an agent reading the alert)
  # can run the cleanup deliberately, which is what happened both times already.
  # ==========================================================================
  (lib.mkIf isCloudbox (diskWatchFor {
    warnPct = 85;
    clearPct = 80;
    remedy = " and the next scheduled cleanup is 03:00. Twice recently this went to 100% within hours and killed a running job. To reclaim now: systemctl --user start disk-cleanup.service (frees 80-90G, takes ~15min). If it reclaims little, the space is held by LIVE bazel servers, which the cleanup skips on purpose -- find them with: ls -d ~/.cache/bazel/_bazel_*/*/server";
  }))

  # ==========================================================================
  # DEVBOX and GAMEBOX: the /tmp scratch sweeper, alone.
  #
  # WHY ONLY THIS PIECE OF disk-cleanup. The rest of that script is about
  # things devbox does not have -- bazel output bases, a mono worktree
  # population -- and its cleanup_nix step is the box-wedging I/O storm the
  # disk-watch comment below refuses to automate. cleanup_tmp_scratch is the
  # one part that is purely about /tmp and carries no such hazard.
  #
  # WHY IT CANNOT BE A tmpfiles AGE RULE, which is where everyone starts.
  # /etc/tmpfiles.d/tmp.conf already carries `q /tmp 1777 root root 10d` and
  # systemd-tmpfiles-clean.timer runs daily and SUCCEEDS. It still collects
  # none of this. systemd-tmpfiles ages on the NEWEST of atime/mtime/ctime,
  # and /tmp/spec-review-fresh is a bun hardlink farm: counted on 2026-09-13,
  # 140503 files had mtime older than 10d, 136811 had atime older than 10d,
  # and ZERO had ctime older than 10d. Every unrelated `bun install` anywhere
  # on the box changes link counts on those shared inodes, which moves ctime,
  # which resets the clock. No value of that age field can ever win. Judging by
  # a directory-tree mtime WALK is not a nicer way to do the same thing; it is
  # the only thing that works here.
  #
  # HOW MUCH THIS ACTUALLY RECLAIMS IS NOT KNOWN, and the hardlink farm that
  # motivates the sweep is also what makes the figure unknowable in advance.
  # `du` charges a shared inode to whichever tree it counts first and reports 2.5G
  # for /tmp/spec-review-fresh, but bun's store holds a second link to most of
  # those inodes (Links:3 on the sampled file), so deleting the /tmp copy frees
  # only the links nothing else holds. Anyone who wants the real number should
  # run the rehearsal (TMP_SCRATCH_DRY_RUN=1) and measure with df across the
  # first real sweep, rather than quoting du.
  #
  # MEASURED TARGETS, devbox 2026-09-13 (/tmp totalled 4.0G):
  #   2.5G /tmp/spec-review-fresh      (node_modules, dir mtime 2026-05-06)
  #   543M /tmp/opencode/advrev
  #    49M /tmp/test-baseline          (2026-02-17)
  #    47M /tmp/test-patch-v1.2.6      (2026-05-06)
  # The last two sit below TMP_SCRATCH_MIN_MB and are left alone on purpose:
  # the floor buys the sweeper a smaller blast radius, and 96M is not the
  # problem. /tmp/devenv-up-panel.log (74M) is a FILE and this sweeper only
  # considers directories.
  #
  # /tmp/opencode-{frontdoor-canary,serve-canary,wedge-watcher} ARE SAFE
  # WITHOUT A SPECIAL CASE. They are canary state dirs, 4.0K each, 12K
  # together -- three orders of magnitude under the floor, so the size guard
  # already protects them. Deleting them would re-arm alerts and reclaim
  # nothing. Do not "optimise" the floor away.
  #
  # NO sudo, unlike cloudbox's cleanup_caches: every candidate is rejected
  # unless it is owned by this uid, so the sweeper never needs privilege it
  # could misuse.
  #
  # GAMEBOX takes the same unit (2026-12-31): it is a dev host with agent
  # sessions and `bun install` scratch in /tmp like devbox, and its root has no
  # separate volume to absorb it. The CI containers' /tmp is inside their own
  # roots (SYSTEMD_NSPAWN_TMPFS_TMP=0), and `gamer`'s files are skipped by the
  # owner guard, so the host /tmp the sweeper sees is dev's alone.
  # ==========================================================================
  (lib.mkIf (isDevbox || isGamebox) {
    home.file.".local/bin/tmp-scratch-sweep" = {
      executable = true;
      text = ''
        #!${pkgs.bash}/bin/bash
        set -euo pipefail

        PATH="${lib.makeBinPath [
          pkgs.coreutils
          pkgs.git
          pkgs.python3
        ]}:$PATH"

        # Env-overridable so the suite can drive this at a fixture tree instead
        # of the real /tmp. Nothing shipped overrides them; a test that had to
        # seed the actual /tmp would be indistinguishable from running the
        # sweeper for real on somebody's machine.
        TMP_SCRATCH_AGE_DAYS="''${TMP_SCRATCH_AGE_DAYS:-${toString tmpScratchAgeDays}}"
        TMP_SCRATCH_MIN_MB="''${TMP_SCRATCH_MIN_MB:-${toString tmpScratchMinMb}}"
        TMP_SCRATCH_ROOTS="''${TMP_SCRATCH_ROOTS:-${tmpScratchRoots}}"

        log() { echo "[tmp-scratch-sweep] $(date '+%Y-%m-%d %H:%M:%S') $*"; }

        # Rehearse before trusting it on a host it has never run on:
        #   TMP_SCRATCH_DRY_RUN=1 ~/.local/bin/tmp-scratch-sweep
        # Same decisions, no deletions, "would remove" in the log.
        log "Sweeping stale scratch in $TMP_SCRATCH_ROOTS (>''${TMP_SCRATCH_AGE_DAYS}d, >=''${TMP_SCRATCH_MIN_MB}MB)..."
        # Unquoted on purpose: TMP_SCRATCH_ROOTS is a space-separated list and
        # each root must arrive as its own argv entry.
        # shellcheck disable=SC2086
        python3 - "$TMP_SCRATCH_AGE_DAYS" "$TMP_SCRATCH_MIN_MB" $TMP_SCRATCH_ROOTS <<'PYEOF' || log "WARN: scratch sweep failed"
        ${tmpScratchSweepPy}
        PYEOF
        log "Sweep complete"
      '';
    };

    systemd.user.services.tmp-scratch-sweep = {
      Unit = {
        Description = "Sweep stale /tmp scratch directories";
      };
      Service = {
        Type = "oneshot";
        ExecStart = "%h/.local/bin/tmp-scratch-sweep";
        StandardOutput = "journal";
        StandardError = "journal";
        Nice = 19;
        IOSchedulingClass = "idle";
        Environment = [
          "HOME=%h"
          # No /run/wrappers/bin here, deliberately: cloudbox's disk-cleanup
          # needs it so `sudo` resolves to the setuid wrapper, and this sweeper
          # must never want sudo at all.
          "PATH=/run/current-system/sw/bin"
        ];
      };
    };

    systemd.user.timers.tmp-scratch-sweep = {
      Unit = {
        Description = "Stale /tmp scratch sweep timer";
      };
      Timer = {
        # 02:00, NOT cloudbox's 03:00, and the difference is load-bearing.
        # hosts/devbox/configuration.nix runs nightly-restart-background at
        # 03:00, which SIGKILLs every nvim and reaps every opencode TUI hosted
        # under one. The /proc liveness guard below is the thing standing
        # between this sweeper and a directory somebody is working in -- and it
        # can only see processes that are ALIVE when it runs. Sweeping at 03:00
        # (+ up to 30min jitter) would run it immediately AFTER the reset has
        # killed the very handles it looks for, so the guard would be present,
        # correct, and blind. 02:00 + <=30min jitter finishes before the reset.
        #
        # Cloudbox has the same 03:00 overlap and this does not fix it; copying
        # the hour for parity would have propagated an unexamined collision
        # rather than inherited a decision. Cloudbox tracked separately.
        #
        # The same holds on gamebox: its nightly reset is 10:00 UTC (05:00 or
        # 06:00 ET), and its timezone is America/New_York, so 02:00 + <=30min
        # jitter finishes hours before it.
        #
        # Persistent so a box that was off at 02:00 still sweeps.
        OnCalendar = "*-*-* 02:00:00";
        Persistent = true;
        RandomizedDelaySec = "30min";
      };
      Install = {
        WantedBy = [ "timers.target" ];
      };
    };
  })

  # ==========================================================================
  # DEVBOX em-worktree-sweep: nightly removal of eternal-machinery's merged,
  # idle worktrees.
  #
  # Why: a worker there ends its turn when its PR opens and is told to keep its
  # worktree until the merge; nothing came back for it. On 2026-12-27 devbox
  # was at 95% and CI refused jobs; 59 merged worktrees went by hand.
  #
  # What it may remove, and what it never does: STRICT MODE in worktreeGuardsSh.
  # Local branches stay, as on cloudbox.
  #
  # Rehearse: EM_WORKTREE_SWEEP_DRY_RUN=1 ~/.local/bin/em-worktree-sweep
  # ==========================================================================
  (lib.mkIf isDevbox {
    home.file.".local/bin/em-worktree-sweep" = {
      executable = true;
      text = ''
        #!${pkgs.bash}/bin/bash
        set -euo pipefail

        PATH="${lib.makeBinPath [
          pkgs.coreutils
          pkgs.findutils
          pkgs.gawk
          pkgs.gh
          pkgs.git
          pkgs.gnugrep
          pkgs.gnused
          pkgs.jq
          pkgs.python3
        ]}:$PATH"

        PROJECTS="$HOME/projects"
        WORKTREE_MAX_AGE_DAYS=14
        WORKTREE_MIN_AGE_DAYS=2
        WORKTREE_MENTION_DAYS=3
        WORKTREE_STRICT=1
        WORKTREE_ONLY_REPO="$PROJECTS/eternal-machinery"
        WORKTREE_DRY_RUN="''${EM_WORKTREE_SWEEP_DRY_RUN:-0}"

        log() { echo "[em-worktree-sweep] $(date '+%Y-%m-%d %H:%M:%S') $*"; }

        # origin is an ssh remote here; gh wants the token.
        export GIT_SSH_COMMAND="$HOME/.local/bin/git-ssh-github"
        if [ -r /run/secrets/github_api_token ]; then
          GH_TOKEN="$(cat /run/secrets/github_api_token)"
          export GH_TOKEN
        else
          log "WARN: no GitHub token; no PR can be looked up"
        fi

        ${worktreeGuardsSh}
        ${worktreeCleanupSh}
        # --- Main ---
        log "Disk before: $(df -h / | tail -1 | awk '{print $4, "free,", $5}')"
        cleanup_worktrees
        log "Disk after:  $(df -h / | tail -1 | awk '{print $4, "free,", $5}')"
      '';
    };

    systemd.user.services.em-worktree-sweep = {
      Unit = {
        Description = "Remove eternal-machinery's merged, idle worktrees";
      };
      Service = {
        Type = "oneshot";
        ExecStart = "%h/.local/bin/em-worktree-sweep";
        StandardOutput = "journal";
        StandardError = "journal";
        Nice = 19;
        IOSchedulingClass = "idle";
        Environment = [
          "HOME=%h"
          # No /run/wrappers/bin: this sweeper must never want sudo.
          "PATH=/run/current-system/sw/bin"
        ];
      };
    };

    systemd.user.timers.em-worktree-sweep = {
      Unit = {
        Description = "eternal-machinery merged worktree sweep timer";
      };
      Timer = {
        # Before the 03:00 reset, so the /proc guard still sees the processes it
        # kills, and before venv-sweep (02:15), so no venv is removed from a tree
        # that is about to go.
        #
        # No Persistent: a missed night costs nothing, and a catch-up run would
        # start on activation (a deploy) or at boot, when no process is up yet.
        OnCalendar = "*-*-* 01:40:00";
        RandomizedDelaySec = "10min";
      };
      Install = {
        WantedBy = [ "timers.target" ];
      };
    };
  })

  # ==========================================================================
  # DEVBOX venv-sweep: nightly removal of idle worktrees' devenv Python venvs,
  # pruning of devenv's shell-*.sh caches, unpinning of idle projects' devenv
  # shells (phase 3, in venvSweepPy); the daily home-manager GC frees what they
  # held.
  #
  # Why it exists and why deleting is safe: see venvSweepPy above. The short
  # form is ~0.95G per eternal-machinery worktree, nothing ever removing one,
  # 12.9G reclaimed by hand on 2026-10-01 -- and devenv rebuilds a venv on the
  # next entry, so a worktree that is still wanted costs a rebuild, not work.
  #
  # DEVBOX ONLY, and not an extension of tmp-scratch-sweep: that one judges a
  # whole DIRECTORY as scratch and removes all of it, this one removes a single
  # cache directory inside trees that are not scratch at all. Folding them
  # together would blur which of the two blast radii a guard protects. They
  # share what is genuinely common (the /proc probe, the session-table probe).
  #
  # NO sudo, for the same reason as tmp-scratch-sweep: every candidate is
  # rejected unless it is owned by this uid.
  #
  # NO GC HERE. Unpinning frees nothing until the store is collected, and devbox
  # already collects it every day at 00:00 (home-manager autoExpire,
  # store.cleanup = true), so a pin dropped at 02:15 is freed within ~22 hours.
  # nix-gc-floor and the weekly nix.gc stay as they are.
  #
  # Rehearse before trusting it on a host it has never run on:
  #   VENV_SWEEP_DRY_RUN=1 ~/.local/bin/venv-sweep
  # The first pass over the real tree is the one nobody can check afterwards.
  # ==========================================================================
  (lib.mkIf isDevbox {
    home.file.".local/bin/venv-sweep" = {
      executable = true;
      text = ''
        #!${pkgs.bash}/bin/bash
        set -euo pipefail

        PATH="${lib.makeBinPath [
          pkgs.coreutils
          pkgs.git
          pkgs.python3
        ]}:$PATH"

        # Env-overridable so the suite can drive this at a fixture tree instead
        # of the real ~/projects. Nothing shipped overrides them.
        export VENV_SWEEP_ROOTS="''${VENV_SWEEP_ROOTS:-$HOME/projects}"
        export VENV_SWEEP_AGE_DAYS="''${VENV_SWEEP_AGE_DAYS:-${toString venvSweepAgeDays}}"
        export VENV_SWEEP_MIN_MB="''${VENV_SWEEP_MIN_MB:-${toString venvSweepMinMb}}"
        export VENV_SWEEP_SHELL_AGE_DAYS="''${VENV_SWEEP_SHELL_AGE_DAYS:-${toString venvSweepShellAgeDays}}"
        # Phase 3. PIN_ROOTS bounds which projects' pins may be touched (the
        # python also demands the .devenv/gc shape, ownership and a /nix/store
        # target). GCROOTS_DIR is a test seam: nothing shipped overrides it.
        export VENV_SWEEP_PIN_AGE_DAYS="''${VENV_SWEEP_PIN_AGE_DAYS:-${toString venvSweepPinAgeDays}}"
        export VENV_SWEEP_PIN_ROOTS="''${VENV_SWEEP_PIN_ROOTS:-$HOME}"
        export VENV_SWEEP_GCROOTS_DIR="''${VENV_SWEEP_GCROOTS_DIR:-/nix/var/nix/gcroots/auto}"

        log() { echo "[venv-sweep] $(date '+%Y-%m-%d %H:%M:%S') $*"; }

        log "Sweeping idle worktree venvs in $VENV_SWEEP_ROOTS (idle >''${VENV_SWEEP_AGE_DAYS}d, >=''${VENV_SWEEP_MIN_MB}MB; shell caches >''${VENV_SWEEP_SHELL_AGE_DAYS}d; devenv pins under $VENV_SWEEP_PIN_ROOTS idle >''${VENV_SWEEP_PIN_AGE_DAYS}d)..."
        # A python failure is logged, not propagated: a unit in `failed` is a
        # state nobody reads, and tomorrow's run is the retry.
        python3 - <<'PYEOF' || log "WARN: venv sweep failed"
        ${venvSweepPy}
        PYEOF
        log "Sweep complete"
      '';
    };

    systemd.user.services.venv-sweep = {
      Unit = {
        Description = "Sweep idle worktrees' devenv venvs and unpin idle devenv shells";
      };
      Service = {
        Type = "oneshot";
        ExecStart = "%h/.local/bin/venv-sweep";
        StandardOutput = "journal";
        StandardError = "journal";
        Nice = 19;
        IOSchedulingClass = "idle";
        Environment = [
          "HOME=%h"
          # No /run/wrappers/bin: this sweeper must never want sudo.
          "PATH=/run/current-system/sw/bin"
        ];
      };
    };

    systemd.user.timers.venv-sweep = {
      Unit = {
        Description = "Idle worktree venv sweep timer";
      };
      Timer = {
        # BEFORE 03:00, for the reason tmp-scratch-sweep's timer spells out:
        # hosts/devbox/configuration.nix runs nightly-restart-background at
        # 03:00, which SIGKILLs every nvim and reaps every opencode TUI hosted
        # under one. The /proc liveness guard can only see processes that are
        # ALIVE when it runs, so sweeping after the reset would leave the guard
        # present, correct and blind -- and a worktree nobody has touched since
        # the reset is indistinguishable from an abandoned one.
        #
        # 02:15 + up to 15min of jitter starts no later than 02:30, which leaves
        # the run 30 minutes to finish before the reset. That is plenty: the work
        # is an mtime walk of a few dozen worktrees at idle I/O priority.
        # Staggered from tmp-scratch-sweep (02:00 + <=30min) so the two walks
        # are less likely to contend for the same disk, not as a correctness
        # matter.
        #
        # Persistent so a box that was off at 02:15 still sweeps.
        OnCalendar = "*-*-* 02:15:00";
        Persistent = true;
        RandomizedDelaySec = "15min";
      };
      Install = {
        WantedBy = [ "timers.target" ];
      };
    };
  })

  # ==========================================================================
  # DEVBOX disk-watch. Alarm only.
  #
  # DEVBOX NOW HAS A NIGHTLY SWEEP (tmp-scratch-sweep, above) AND THIS IS STILL
  # WARN-ONLY, because that sweep reclaims /tmp and nothing else -- at most the
  # 4.0G /tmp held on 2026-09-13, once, and probably less, since much of that
  # is hardlinked into bun's store. Against a 149G root whose measured holders
  # are ~/.local/share (25G),
  # ~/projects (23G), ~/.npm/_cacache (12G) and /nix/store (44G). It moves the
  # baseline down a little; it cannot answer an alert.
  #
  # WHY IT EXISTS. On 2026-09-11/12 the devbox root filesystem (/dev/sdb2,
  # 149G) filled and silently killed a dev Postgres and its process manager in
  # ~/projects/eternal-machinery. Nothing warned anybody, because devbox had no
  # disk monitoring of any kind -- this entire module was `mkIf isCloudbox`.
  # That is the gap being closed here, and it is the one that would actually
  # have changed the outcome.
  #
  # WHY 90/84 AND NOT CLOUDBOX'S 85/80, measured on devbox 2026-09-13 rather
  # than inherited. Devbox sat at 119G used / 23G free / 84% AFTER a manual
  # `nix-collect-garbage --delete-older-than 14d` reclaimed 9.3G. 84% is not a
  # peak on this host, it is the floor. Cloudbox's 85% line would therefore be
  # tripped essentially always, and an alarm that is always on is one that gets
  # muted -- strictly worse than none, because it also consumes the chat
  # channel the other canaries share.
  #
  # Read as absolute free space, which is what actually kills a database:
  #   90% of 149G  ->  fires below ~15G free
  #   84% of 149G  ->  clears above ~24G free
  #
  # THIS WILL FIRE SOON, AND THAT IS THE CORRECT BEHAVIOUR. Say it plainly,
  # because the first draft of this comment claimed the line was "quiet on a
  # normal day" and that was falsified the same day it was written: running
  # `nix flake check` for this very change moved the root filesystem from 84%
  # to 88% (17.0G free) within a few hours. The line is about 1.5G of growth
  # away. Anyone reading this should expect a page within days of the switch.
  #
  # That is not a mis-set threshold, it is the threshold reporting a true fact:
  # devbox has no headroom. A single flake check costs ~4 points here. Setting
  # the line above the baseline instead -- 95%, say -- would buy silence at the
  # cost of warning only once 7G remain, which is not enough runway to react,
  # and is precisely how the 2026-09-11/12 incident killed a database with no
  # warning. Between "an alarm that tells the truth loudly" and "an alarm that
  # is quiet because it is set past the point of usefulness", this picks the
  # former deliberately, as a forcing function for the reclaim tracked in bd
  # workstation-gbr5. When the baseline comes down, revisit the line.
  #
  # WHY THE CLEAR LINE IS 84 AND NOT 86. The dead band has to be wider than the
  # routine daily swing, or every day starts a fresh episode at alert #1 and the
  # helper's escalation to severity=error (which happens on the 3rd alert) never
  # arrives -- the exact alert-storm failure the hysteresis exists to prevent.
  # Measured swing, from home-manager-auto-expire on six ordinary days
  # (2026-09-08..12): 386, 369, 380, 395, 378 MiB, i.e. about 0.25 points. The
  # 5912 MiB it freed on 09-13 was post-incident churn, not a daily figure. So
  # a 6-point band (84..89, ~9G) clears the routine swing by more than an order
  # of magnitude, and matches cloudbox's 5-point band in spirit: an episode ends
  # only when the box is genuinely back to the state a full GC leaves it in, not
  # when it jitters one point.
  #
  # THE UNCOMFORTABLE PART, which the threshold encodes rather than fixes: a
  # 15G trigger margin is thin, and it is thin because devbox has no headroom
  # to spend. A lower line cannot be set until the baseline comes down. The
  # measured holders are ~/.local/share (25G: devenv 11G, tts_joinery 5.2G,
  # tec-codex 4.6G, opencode 3.4G), ~/projects (23G), ~/.npm/_cacache (12G),
  # and /nix/store (44G). Reclaiming those is a human decision about what is
  # still wanted, not something an unattended sweeper should take -- so this
  # ships as an alarm and the reclaim is tracked separately (bd workstation-gbr5).
  #
  # WARN-ONLY MEANS NOBODY IS COMING. If the alert fires and no human reclaims,
  # the disk still reaches 100% and still kills whatever is running. That is
  # accepted, not overlooked: the alternative is an unattended sweeper deciding
  # which of ~/projects and ~/.local/share is expendable, which is not a call
  # this module is competent to make.
  #
  # WARN-ONLY for the same reason as cloudbox, plus a devbox-specific one: the
  # only automatic reclaimer available here is a nix GC, and the cleaning-disk
  # skill documents that a GC above ~90% can generate enough I/O to stop
  # socket-activated sshd answering. Auto-running it at 90% would fire the
  # box-wedging operation exactly and only inside the danger zone.
  #
  # THE REMEDY TEXT LEADS WITH ~/.npm/_cacache, NOT WITH A NIX GC, and the
  # ordering is measured rather than conventional. A GC is the safer-feeling
  # first move, but the store is already collected daily (system nix-gc weekly
  # plus home-manager autoExpire nightly), so by the time this alert fires
  # mid-day the dead set is only what has accumulated since 00:01 --
  # `nix-store --gc --print-dead` measured 2862 paths / 2.3G at 12:40 on
  # 2026-09-13, against an alert that fires with 15G free and a 9G dead band to
  # climb back through. A reader who runs the GC first gets ~2G, is still above
  # the warn line, and now distrusts the alert. So the text states that yield
  # honestly and puts the one reliable double-digit reclaim first.
  #
  # THE _cacache/_npx DISTINCTION IS LOAD-BEARING, not pedantry. ~/.npm/_npx
  # holds UNPACKED packages that long-running `npm exec` processes execute out
  # of -- deleting it kills MCP servers mid-session. ~/.npm/_cacache is only the
  # download cache. cleanup_caches above carries the same warning for the same
  # reason; an alert that said "clear ~/.npm" would be handing the reader a
  # session-killer at the worst possible moment.
  # ==========================================================================
  (lib.mkIf isDevbox (diskWatchFor {
    warnPct = 90;
    clearPct = 84;
    remedy = ". The nightly tmp-scratch-sweep only reclaims stale /tmp scratch, once, and less than du suggests because much of it is hardlinked into bun's store; eternal-machinery's merged worktrees and idle test databases go by themselves (em-worktree-sweep nightly, em-test-db-gc hourly); nothing else on devbox will fix this on its own. On 2026-09-11/12 this filesystem hit 100% and killed the eternal-machinery dev Postgres with no warning. Biggest reliable reclaim, ~12G, safe (it only re-downloads): rm -rf ~/.npm/_cacache -- that path ONLY, never ~/.npm or ~/.npm/_npx, which long-running MCP servers execute out of. A nix GC is safer but yields much less than you would expect, because the store is already collected nightly: sudo nix-collect-garbage --delete-older-than 7d typically frees only what accumulated since 00:01 (measured 2.3G mid-day). After those, the measured holders are ~/.local/share/devenv (11G), ~/.local/share/tts_joinery (5.2G), ~/.local/share/tec-codex (4.6G) and ~/projects (23G). Check current shape with: du -sh /nix /home/dev/.local/share/* /home/dev/projects /tmp";
  }))

  # ==========================================================================
  # GAMEBOX disk-watch. Warn at 85, clear at 80: its root is a 452G NVMe at 29%
  # used (2026-12-31), so unlike devbox it has room, and cloudbox's 85/80 is
  # the right shape. 85% leaves ~68G, and em-ci's own watchdog
  # (modules/em-ci-runners.nix, em-ci-disk-watchdog, every 5 min) stops all CI
  # containers below 10 GiB free, i.e. at about 98%: this alarm has to fire
  # long before that, because a stopped CI pool stays stopped until someone
  # starts it.
  #
  # WARN-ONLY, as on the other hosts. The remedy text names only what is
  # known: /nix/store, ~/projects and ~/.npm/_cacache (never ~/.npm or
  # ~/.npm/_npx, see devbox's remedy for why), the em-ci container state under
  # /var/lib/nixos-containers (root disk, no stateDevice), and the Steam
  # library of `gamer`, which only Jonathan prunes.
  # The alert path is the same as on the other hosts: opencode-drift-alert posts
  # to pigeon's /alert on 127.0.0.1:4731 with /run/secrets/pigeon_daemon_auth_token
  # (dev-readable, hosts/gamebox/agent-host.nix), which this host serves.
  # ==========================================================================
  (lib.mkIf isGamebox (diskWatchFor {
    warnPct = 85;
    clearPct = 80;
    remedy = ". Only the weekly nix.gc (keeps 14 days) and the nightly /tmp sweep reclaim anything here by themselves. em-ci's own watchdog stops ALL CI runner containers when root has under 10G free (about 98% used) and they stay stopped until someone runs: sudo systemctl start container@em-ci-{1,2,3}. Biggest things to look at: /nix/store (sudo nix-collect-garbage --delete-older-than 7d frees more), ~/projects, ~/.npm/_cacache (safe, it only re-downloads; that path ONLY, never ~/.npm or ~/.npm/_npx, which long-running MCP servers execute out of), em-ci container state under /var/lib/nixos-containers, and gamer's Steam library under /home/gamer, which only Jonathan prunes: do not delete from it. Check current shape with: sudo du -xsh /nix /var/lib/nixos-containers /home/dev/projects /home/dev/.npm/_cacache /home/gamer /tmp";
  }))

]
