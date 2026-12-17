#!/usr/bin/env python3
"""Tests for ro-shell: the read-only git shim and the MCP shell tool.

Env:
  RO_SHELL_BIN       the packaged ro-shell (MCP server) -- B2 tests
  RO_SHELL_SHIM_DIR  dir containing the shim installed as `git`
  RO_SHELL_REAL_GIT  the real git binary
"""
import json, os, shutil, subprocess, sys, tempfile, time, unittest

SHIM_DIR = os.environ["RO_SHELL_SHIM_DIR"]
REAL_GIT = os.environ["RO_SHELL_REAL_GIT"]
REFUSED = 3


def _find_shared_base():
    home = os.environ.get("HOME", "")
    candidates = []
    if home:
        candidates.append(os.path.join(home, ".cache", "ro-shell-tests"))
        candidates.append(home)
    candidates.append(os.path.join(os.getcwd(), ".ro-shell-scratch"))
    for c in candidates:
        try:
            os.makedirs(c, exist_ok=True)
            real_c = os.path.realpath(c)
            if os.access(c, os.W_OK) and not (real_c == "/tmp" or real_c.startswith("/tmp/")):
                return tempfile.mkdtemp(dir=c, prefix="shared-base-")
        except OSError:
            continue
    raise RuntimeError("No non-/tmp writable directory found for shared repo")


SHARED_BASE = _find_shared_base()
SHARED_ROOT = os.path.join(SHARED_BASE, "shared")
os.makedirs(SHARED_ROOT, exist_ok=True)

THROWAWAY_ROOT = tempfile.mkdtemp(dir="/tmp", prefix="ro-shell-throwaway-")
OWNERSHIP_PREFIX = f"{os.path.dirname(THROWAWAY_ROOT)}/ro-shell-"
os.environ["RO_SHELL_TMP_ROOTS"] = OWNERSHIP_PREFIX


def tearDownModule():
    shutil.rmtree(SHARED_BASE, ignore_errors=True)
    shutil.rmtree(THROWAWAY_ROOT, ignore_errors=True)


def real(repo, *args):
    return subprocess.run([REAL_GIT, "-C", repo, *args], capture_output=True, text=True, check=True).stdout


def make_repo(parent=None):
    if parent is None:
        parent = SHARED_ROOT
    d = tempfile.mkdtemp(dir=parent)
    try:
        real(d, "init", "-q", "-b", "main")
        real(d, "config", "user.email", "t@example.com")
        real(d, "config", "user.name", "t")
        real(d, "config", "alias.st", "status")
        real(d, "config", "alias.lg", "log --oneline")
        real(d, "config", "alias.co", "checkout")
        real(d, "config", "alias.ci", "commit")
        real(d, "config", "alias.bang", "!rm -rf .")
        with open(os.path.join(d, "f.txt"), "w") as fh:
            fh.write("one\n")
        real(d, "add", "f.txt")
        real(d, "commit", "-qm", "init")
        with open(os.path.join(d, "f.txt"), "a") as fh:
            fh.write("uncommitted\n")  # the peer's precious uncommitted work
        return d
    except Exception:
        shutil.rmtree(d, ignore_errors=True)
        raise


def snapshot(repo):
    with open(os.path.join(repo, "f.txt")) as fh:
        content = fh.read()
    return (real(repo, "status", "--porcelain"), real(repo, "stash", "list"),
            real(repo, "for-each-ref"), content)


def shim(repo, args):
    env = dict(os.environ, RO_SHELL_REAL_GIT=REAL_GIT, RO_SHELL_TMP_ROOTS=OWNERSHIP_PREFIX)
    return subprocess.run([os.path.join(SHIM_DIR, "git"), *args], cwd=repo, env=env,
                          capture_output=True, text=True)


ALLOWED = [
    ["status"], ["diff"], ["diff", "--stat", "HEAD"], ["diff", "--output-indicator-new=>"],
    ["log", "--oneline"], ["show", "HEAD"],
    ["blame", "f.txt"], ["rev-parse", "HEAD"], ["ls-files"], ["grep", "one"],
    ["branch"], ["branch", "-a"], ["branch", "--contains", "HEAD"], ["tag"], ["tag", "-l"],
    ["worktree", "list"], ["stash", "list"],
    ["reflog"], ["reflog", "HEAD"], ["reflog", "main"], ["reflog", "show", "HEAD"], ["reflog", "-n", "3"],
    ["config", "--get", "user.name"],
    ["config", "--list"], ["remote", "-v"], ["--no-pager", "log", "-1"], ["-C", ".", "status"],
    ["st"], ["lg"], ["--version"], ["merge-base", "HEAD", "HEAD"], ["cat-file", "-p", "HEAD"],
    ["submodule", "--quiet", "status"], ["notes"],
]

REFUSED_CASES = [
    ["stash"], ["stash", "push"], ["checkout", "."], ["checkout", "--", "f.txt"], ["co", "."],
    ["ci", "-am", "x"], ["reset", "--hard"], ["restore", "f.txt"], ["clean", "-fd"],
    ["switch", "-c", "x"], ["commit", "-am", "x"], ["push"], ["pull"], ["fetch"],
    ["rebase", "main"], ["merge", "main"], ["cherry-pick", "HEAD"], ["revert", "HEAD"],
    ["apply", "x.patch"], ["am"], ["rm", "f.txt"], ["mv", "f.txt", "g.txt"],
    ["checkout-index", "-a", "-f"], ["read-tree", "-u", "HEAD"], ["update-ref", "refs/heads/x", "HEAD"],
    ["branch", "-D", "main"], ["branch", "newbranch"], ["branch", "-m", "x"], ["tag", "v1"],
    ["tag", "-d", "v1"], ["worktree", "remove", "x"], ["worktree", "add", "x"],
    ["submodule", "update"], ["gc"], ["reflog", "expire", "--all"],
    ["reflog", "-n", "1", "delete", "HEAD@{0}"],
    ["config", "user.name", "x"],
    ["config", "--unset", "user.name"], ["diff", "--output=/tmp/ro-shell-test-out"],
    ["log", "--output=/tmp/ro-shell-test-out"],
    ["-c", "alias.x=reset", "x", "--hard"], ["-c", "core.pager=sh", "log"],
    ["--exec-path=/tmp", "status"], ["bang"], ["stash", "pop"], ["notes", "add", "-m", "x"],
    ["grep", "-Ols", "one"], ["grep", "--open-files-in-pager=sh", "one"],
    ["help", "-w"], ["help", "--web"],
]


class ShimTest(unittest.TestCase):
    def setUp(self):
        self.repo = make_repo()
        self.addCleanup(shutil.rmtree, self.repo, ignore_errors=True)

    def tearDown(self):
        pass

    def test_allowed(self):
        for args in ALLOWED:
            with self.subTest(args=args):
                r = shim(self.repo, args)
                self.assertNotEqual(r.returncode, REFUSED, r.stderr)
                self.assertNotIn("ro-shell: refused", r.stderr)

    def test_refused_and_repo_untouched(self):
        before = snapshot(self.repo)
        for args in REFUSED_CASES:
            with self.subTest(args=args):
                r = shim(self.repo, args)
                self.assertEqual(r.returncode, REFUSED, (args, r.stdout, r.stderr))
                self.assertIn("ro-shell: refused", r.stderr)
        self.assertEqual(snapshot(self.repo), before)
        self.assertFalse(os.path.exists("/tmp/ro-shell-test-out"))

    def test_misconfigured_shim_refuses(self):
        env = dict(os.environ)
        env.pop("RO_SHELL_REAL_GIT", None)
        source_shim = os.path.join(os.path.dirname(os.path.abspath(__file__)), "ro_git.py")
        r = subprocess.run([sys.executable, source_shim, "status"], cwd=self.repo, env=env,
                           capture_output=True, text=True)
        self.assertEqual(r.returncode, REFUSED)
        self.assertIn("misconfigured", r.stderr)

    def test_throwaway_repo_allows_mutations(self):
        t_repo = make_repo(parent=THROWAWAY_ROOT)
        try:
            for args in [["commit", "--allow-empty", "-m", "msg"], ["stash"], ["reset", "--hard"], ["checkout", "-b", "x"]]:
                with self.subTest(args=args):
                    r = shim(t_repo, args)
                    self.assertNotEqual(r.returncode, REFUSED, r.stderr)
                    self.assertNotIn("ro-shell: refused", r.stderr)
        finally:
            shutil.rmtree(t_repo, ignore_errors=True)

    def test_init_and_clone_allowed(self):
        new_repo = os.path.join(THROWAWAY_ROOT, "new_repo")
        r = shim(self.repo, ["init", new_repo])
        self.assertNotEqual(r.returncode, REFUSED, r.stderr)
        self.assertNotIn("ro-shell: refused", r.stderr)

    def test_worktree_operations(self):
        wt_path = os.path.join(THROWAWAY_ROOT, "wt")
        r = shim(self.repo, ["worktree", "add", "--detach", wt_path, "HEAD"])
        self.assertNotEqual(r.returncode, REFUSED, r.stderr)
        self.assertNotIn("ro-shell: refused", r.stderr)

        # Inside that worktree, stash is REFUSED because common dir is shared repo
        r_stash = shim(wt_path, ["stash"])
        self.assertEqual(r_stash.returncode, REFUSED, r_stash.stderr)
        self.assertIn("ro-shell: refused", r_stash.stderr)

        # Worktree remove --force on temp path succeeds
        r_rm = shim(self.repo, ["worktree", "remove", "--force", wt_path])
        self.assertNotEqual(r_rm.returncode, REFUSED, r_rm.stderr)
        self.assertNotIn("ro-shell: refused", r_rm.stderr)

        # Worktree add with branch creation is refused
        r_b = shim(self.repo, ["worktree", "add", "-b", "nb", os.path.join(THROWAWAY_ROOT, "wt2"), "HEAD"])
        self.assertEqual(r_b.returncode, REFUSED, r_b.stderr)
        self.assertIn("ro-shell: refused", r_b.stderr)

        # Worktree add to non-temp path is refused
        non_temp_wt = os.path.join(SHARED_ROOT, "wt_nontemp")
        r_nt = shim(self.repo, ["worktree", "add", "--detach", non_temp_wt, "HEAD"])
        self.assertEqual(r_nt.returncode, REFUSED, r_nt.stderr)
        self.assertIn("ro-shell: refused", r_nt.stderr)

    def test_tmpdir_ignored_for_throwaway(self):
        before = snapshot(self.repo)
        env = dict(os.environ, TMPDIR=self.repo, RO_SHELL_REAL_GIT=REAL_GIT, RO_SHELL_TMP_ROOTS=OWNERSHIP_PREFIX)
        r = subprocess.run([os.path.join(SHIM_DIR, "git"), "reset", "--hard"], cwd=self.repo, env=env,
                           capture_output=True, text=True)
        self.assertEqual(r.returncode, REFUSED)
        self.assertIn("ro-shell: refused", r.stderr)
        self.assertEqual(snapshot(self.repo), before)

    def test_git_env_vars_disable_throwaway(self):
        before = snapshot(self.repo)
        t_repo = make_repo(parent=THROWAWAY_ROOT)
        self.addCleanup(shutil.rmtree, t_repo, ignore_errors=True)
        env = dict(os.environ, GIT_DIR=os.path.join(t_repo, ".git"), GIT_WORK_TREE=self.repo,
                   RO_SHELL_REAL_GIT=REAL_GIT, RO_SHELL_TMP_ROOTS=OWNERSHIP_PREFIX)
        r = subprocess.run([os.path.join(SHIM_DIR, "git"), "checkout", "--", "."], cwd=self.repo, env=env,
                           capture_output=True, text=True)
        self.assertEqual(r.returncode, REFUSED)
        self.assertIn("ro-shell: refused", r.stderr)
        self.assertEqual(snapshot(self.repo), before)

    def test_worktree_add_requires_detach(self):
        r = shim(self.repo, ["worktree", "add", os.path.join(THROWAWAY_ROOT, "wt_nodetach")])
        self.assertEqual(r.returncode, REFUSED)
        self.assertIn("ro-shell: refused", r.stderr)

    def test_worktree_remove_refuses_shared_worktree_by_name(self):
        shared_wt = os.path.join(SHARED_ROOT, "shared_wt")
        real(self.repo, "worktree", "add", "--detach", shared_wt, "HEAD")
        self.addCleanup(real, self.repo, "worktree", "remove", "--force", shared_wt)
        r = shim(THROWAWAY_ROOT, ["-C", self.repo, "worktree", "remove", "--force", "shared_wt"])
        self.assertEqual(r.returncode, REFUSED)
        self.assertIn("ro-shell: refused", r.stderr)

    def test_init_separate_git_dir_refused(self):
        r = shim(self.repo, ["init", f"--separate-git-dir={os.path.join(THROWAWAY_ROOT, 'x')}"])
        self.assertEqual(r.returncode, REFUSED)
        self.assertIn("ro-shell: refused", r.stderr)

    def test_path_component_matching_refuses_prefix_collision(self):
        import ro_git
        self.assertFalse(ro_git.under_root("/tmp/opencode/audit-main", ["/tmp/ro-shell-"]))
        self.assertFalse(ro_git.under_root("/tmp/ro-shell", ["/tmp/ro-shell-"]))
        self.assertFalse(ro_git.under_root("/tmpfoo", ["/tmp/ro-shell-"]))
        self.assertFalse(ro_git.under_root("/tmp", ["/tmp/ro-shell-"]))
        self.assertTrue(ro_git.under_root("/tmp/ro-shell-abc", ["/tmp/ro-shell-"]))
        self.assertTrue(ro_git.under_root("/tmp/ro-shell-abc/repo", ["/tmp/ro-shell-"]))

        root_dir = os.path.join(SHARED_BASE, "collision_root")
        os.makedirs(root_dir, exist_ok=True)
        self.addCleanup(shutil.rmtree, root_dir, ignore_errors=True)
        coll_dir = f"{root_dir}foo"
        os.makedirs(coll_dir, exist_ok=True)
        self.addCleanup(shutil.rmtree, coll_dir, ignore_errors=True)
        wt_coll = os.path.join(coll_dir, "wt")
        source_shim = os.path.join(os.path.dirname(os.path.abspath(__file__)), "ro_git.py")
        env = dict(os.environ, RO_SHELL_REAL_GIT=REAL_GIT, RO_SHELL_TMP_ROOTS=f"{root_dir}/ro-shell-")
        r = subprocess.run([sys.executable, source_shim, "-C", self.repo, "worktree", "add", "--detach", wt_coll, "HEAD"],
                           env=env, capture_output=True, text=True)
        self.assertEqual(r.returncode, REFUSED)
        self.assertIn("ro-shell: refused", r.stderr)

    def test_peer_worktree_under_tmp_protected(self):
        peer_wt = tempfile.mkdtemp(dir="/tmp", prefix="peer-wt-")
        self.addCleanup(shutil.rmtree, peer_wt, ignore_errors=True)
        real(self.repo, "worktree", "add", "--detach", peer_wt, "HEAD")
        self.addCleanup(subprocess.run, [REAL_GIT, "-C", self.repo, "worktree", "remove", "--force", peer_wt], capture_output=True)
        uncommitted_file = os.path.join(peer_wt, "peer_work.txt")
        with open(uncommitted_file, "w") as fh:
            fh.write("precious uncommitted data\n")
        r = shim(self.repo, ["worktree", "remove", "--force", peer_wt])
        self.assertEqual(r.returncode, REFUSED)
        self.assertIn("ro-shell: refused", r.stderr)
        self.assertTrue(os.path.exists(uncommitted_file))

    def test_standalone_tmp_repo_outside_scratch_refused(self):
        plain_tmp = tempfile.mkdtemp(dir="/tmp", prefix="opencode-audit-")
        self.addCleanup(shutil.rmtree, plain_tmp, ignore_errors=True)
        real(plain_tmp, "init", "-q", "-b", "main")
        real(plain_tmp, "config", "user.email", "t@example.com")
        real(plain_tmp, "config", "user.name", "t")
        with open(os.path.join(plain_tmp, "f.txt"), "w") as fh:
            fh.write("init\n")
        real(plain_tmp, "add", "f.txt")
        real(plain_tmp, "commit", "-qm", "init")
        with open(os.path.join(plain_tmp, "f.txt"), "a") as fh:
            fh.write("uncommitted work\n")
        r = shim(plain_tmp, ["stash"])
        self.assertEqual(r.returncode, REFUSED)
        self.assertIn("ro-shell: refused", r.stderr)
        with open(os.path.join(plain_tmp, "f.txt")) as fh:
            self.assertIn("uncommitted work", fh.read())

    def test_push_to_remote_in_throwaway_repo_refused(self):
        t_repo = make_repo(parent=THROWAWAY_ROOT)
        self.addCleanup(shutil.rmtree, t_repo, ignore_errors=True)
        real(t_repo, "remote", "add", "origin", "https://github.com/example/remote.git")
        for args in [["push", "origin", "main"], ["push", "origin", "--delete", "feature"], ["push"]]:
            with self.subTest(args=args):
                r = shim(t_repo, args)
                self.assertEqual(r.returncode, REFUSED)
                self.assertIn("ro-shell: refused", r.stderr)
        # But pushing to a local destination under THROWAWAY_ROOT is allowed
        local_remote = tempfile.mkdtemp(dir=THROWAWAY_ROOT, prefix="ro-shell-remote-")
        self.addCleanup(shutil.rmtree, local_remote, ignore_errors=True)
        real(local_remote, "init", "-q", "--bare")
        r_ok = shim(t_repo, ["push", local_remote, "main"])
        self.assertNotEqual(r_ok.returncode, REFUSED, r_ok.stderr)

    def test_remote_and_submodule_non_local_refused(self):
        t_repo = make_repo(parent=THROWAWAY_ROOT)
        self.addCleanup(shutil.rmtree, t_repo, ignore_errors=True)
        r = shim(t_repo, ["remote", "add", "upstream", "https://github.com/foo/bar.git"])
        self.assertEqual(r.returncode, REFUSED)
        self.assertIn("ro-shell: refused", r.stderr)
        r = shim(t_repo, ["remote", "set-url", "origin", "https://github.com/foo/bar.git"])
        self.assertEqual(r.returncode, REFUSED)
        self.assertIn("ro-shell: refused", r.stderr)
        r = shim(t_repo, ["submodule", "add", "https://github.com/foo/bar.git"])
        self.assertEqual(r.returncode, REFUSED)
        self.assertIn("ro-shell: refused", r.stderr)


sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))


class CheckCommandTest(unittest.TestCase):
    def test_bypasses_refused(self):
        import ro_shell
        for cmd in ["/nix/store/abc-git-2.50/bin/git stash", "/run/current-system/sw/bin/git reset --hard",
                    "PATH=/usr/bin git stash", "env PATH=/x git stash", "export PATH=/x; git stash",
                    "RO_SHELL_TMP_ROOTS=/ git stash", "export RO_SHELL_TMP_ROOTS=/; git stash",
                    "command -p git stash", "x=1 PATH=/y git status",
                    "bash -lc 'command -v git'", "bash -lc 'git stash'", "bash -cl 'git stash'",
                    "bash -l -c 'git stash'", "bash -il 'git stash'",
                    "bash -i -c 'git stash'", "bash -ic 'git stash'", "bash -ci 'git stash'",
                    "bash --interactive -c 'git stash'", "sh -i -c 'git stash'",
                    "bash --login -c 'git stash'", "sh -l -c 'git stash'",
                    "/bin/bash -lc 'git stash'", "bash -c 'bash -lc \"git stash\"'",
                    "sh -c \"bash --login -c 'git stash'\""]:
            with self.subTest(cmd=cmd):
                self.assertIsNotNone(ro_shell.check_command(cmd))

    def test_normal_commands_pass(self):
        import ro_shell
        for cmd in ["git diff | head", "rg -n foo src/", "cd sub && git log -1", "echo $PATH",
                    "ls ~/projects/git-tools", "cat .gitignore",
                    "bash -c 'ls -l'", "ls -l", 'sh -c "wc -l"',
                    "env | grep FOO", "env FOO=1 make test"]:
            with self.subTest(cmd=cmd):
                self.assertIsNone(ro_shell.check_command(cmd))

    def test_env_unsetting_path_refused(self):
        import ro_shell
        for cmd in ["env -i git stash", "env --ignore-environment git stash",
                    "env -u PATH git stash", "env -uPATH git stash",
                    "env --unset=PATH git stash", "env --unset PATH git stash"]:
            with self.subTest(cmd=cmd):
                self.assertIsNotNone(ro_shell.check_command(cmd))


class RunCommandTest(unittest.TestCase):
    def setUp(self):
        self.repo = make_repo()
        self.addCleanup(shutil.rmtree, self.repo, ignore_errors=True)
        os.environ["RO_SHELL_SHIM_DIR"] = SHIM_DIR

    def tearDown(self):
        pass

    def test_indirect_git_hits_shim(self):
        import ro_shell
        before = snapshot(self.repo)
        for cmd in ["sh -c 'git stash'", "echo stash | xargs git", "find . -maxdepth 0 -exec git stash \\;",
                    "bash -c 'cd . && git checkout -- f.txt'", "git co .", "(git reset --hard)"]:
            with self.subTest(cmd=cmd):
                code, out = ro_shell.run_command(cmd, self.repo, 30)
                self.assertIn("ro-shell: refused", out)
        self.assertEqual(snapshot(self.repo), before)

    def test_read_only_git_works_and_cwd_honoured(self):
        import ro_shell
        code, out = ro_shell.run_command("git diff --stat && pwd", self.repo, 30)
        self.assertEqual(code, 0, out)
        self.assertIn("f.txt", out)
        self.assertIn(os.path.realpath(self.repo), os.path.realpath(out.strip().splitlines()[-1]))

    def test_timeout(self):
        import ro_shell
        code, out = ro_shell.run_command("sleep 5", self.repo, 1)
        self.assertIn("timed out", out)

    def test_profile_markers_in_child_env(self):
        import ro_shell
        code, out = ro_shell.run_command(
            "echo $__ETC_PROFILE_DONE$__NIXOS_SET_ENVIRONMENT_DONE$__HM_SESS_VARS_SOURCED",
            self.repo, 30
        )
        self.assertEqual(code, 0, out)
        self.assertEqual(out.strip(), "111")

    def test_interactive_shell_hits_shim(self):
        import ro_shell
        before = snapshot(self.repo)
        code, out = ro_shell.run_command("bash -i -c 'git stash'", self.repo, 30)
        self.assertIn("ro-shell: refused", out)
        self.assertEqual(snapshot(self.repo), before)

    def test_child_env_lacks_sensitive_vars(self):
        import ro_shell
        code, out = ro_shell.run_command('echo "[$RO_SHELL_REAL_GIT][$RO_SHELL_TMP_ROOTS]"', self.repo, 30)
        self.assertEqual(code, 0, out)
        self.assertEqual(out.strip(), "[][]")

    def test_max_timeout_constant(self):
        import ro_shell
        self.assertEqual(ro_shell.MAX_TIMEOUT, 540)

    def test_env_unsetting_path_execution_refused(self):
        import ro_shell
        before = snapshot(self.repo)
        for cmd in ["env -i git stash", "env -u PATH git stash"]:
            with self.subTest(cmd=cmd):
                code, out = ro_shell.run_command(cmd, self.repo, 30)
                self.assertIn("ro-shell: refused", out)
        self.assertEqual(snapshot(self.repo), before)

    def test_ro_shell_tmpdir_scratch_env(self):
        import ro_shell
        code, out = ro_shell.run_command("echo $TMPDIR", self.repo, 30)
        self.assertEqual(code, 0, out)
        val = out.strip()
        self.assertTrue(val.startswith("/tmp/ro-shell-") or "/ro-shell-" in val, val)
        self.assertTrue(os.path.isdir(val))

    def test_docstring_mentions_tmpdir_throwaway(self):
        import ro_shell
        self.assertIn("Use $TMPDIR for throwaway repos; git is unrestricted only inside it.", ro_shell.SHELL_DOCSTRING)


@unittest.skipUnless(os.environ.get("RO_SHELL_BIN"), "packaged binary only")
class McpStdioTest(unittest.TestCase):
    """End-to-end over stdio JSON-RPC against the PACKAGED binary."""

    def rpc(self, proc, msg):
        proc.stdin.write(json.dumps(msg) + "\n")
        proc.stdin.flush()
        if "id" not in msg:
            return None
        while True:
            line = proc.stdout.readline()
            self.assertTrue(line, "server closed stdout")
            resp = json.loads(line)
            if resp.get("id") == msg["id"]:
                return resp

    def test_tools_list_and_call(self):
        repo = make_repo()
        proc = subprocess.Popen([os.environ["RO_SHELL_BIN"]], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                stderr=subprocess.DEVNULL, text=True)
        try:
            self.rpc(proc, {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {
                "protocolVersion": "2025-03-26", "capabilities": {}, "clientInfo": {"name": "t", "version": "0"}}})
            self.rpc(proc, {"jsonrpc": "2.0", "method": "notifications/initialized"})
            tools = self.rpc(proc, {"jsonrpc": "2.0", "id": 2, "method": "tools/list"})["result"]["tools"]
            self.assertEqual([t["name"] for t in tools], ["shell"])
            r = self.rpc(proc, {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {
                "name": "shell", "arguments": {"command": "pwd; git stash"},
                "_meta": {"agent-working-dir": repo}}})["result"]
            text = "".join(c.get("text", "") for c in r["content"])
            self.assertIn(os.path.realpath(repo), text)       # goose's per-call working dir honoured
            self.assertIn("ro-shell: refused", text)
            r = self.rpc(proc, {"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": {
                "name": "shell", "arguments": {"command": "/nix/store/x-git/bin/git stash"}}})["result"]
            self.assertTrue(r.get("isError"), r)
            r = self.rpc(proc, {"jsonrpc": "2.0", "id": 5, "method": "tools/call", "params": {
                "name": "shell", "arguments": {"command": 'echo "[$RO_SHELL_REAL_GIT]"; git status'},
                "_meta": {"agent-working-dir": repo}}})["result"]
            text = "".join(c.get("text", "") for c in r["content"])
            self.assertIn("[]", text)
            self.assertIn("On branch main", text)
        finally:
            proc.kill()
            if proc.stdin:
                proc.stdin.close()
            if proc.stdout:
                proc.stdout.close()
            proc.wait()
            shutil.rmtree(repo, ignore_errors=True)

    def test_server_shutdown_kills_running_children(self):
        repo = make_repo()
        proc = subprocess.Popen([os.environ["RO_SHELL_BIN"]], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                stderr=subprocess.DEVNULL, text=True)
        pid_file = os.path.join(THROWAWAY_ROOT, "child.pid")
        try:
            self.rpc(proc, {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {
                "protocolVersion": "2025-03-26", "capabilities": {}, "clientInfo": {"name": "t", "version": "0"}}})
            self.rpc(proc, {"jsonrpc": "2.0", "method": "notifications/initialized"})
            cmd = f"sleep 300 & echo $! > {pid_file} ; wait"
            proc.stdin.write(json.dumps({
                "jsonrpc": "2.0", "id": 2, "method": "tools/call",
                "params": {"name": "shell", "arguments": {"command": cmd},
                           "_meta": {"agent-working-dir": repo}}
            }) + "\n")
            proc.stdin.flush()

            child_pid = None
            for _ in range(50):
                if os.path.exists(pid_file) and os.path.getsize(pid_file) > 0:
                    try:
                        with open(pid_file) as fh:
                            child_pid = int(fh.read().strip())
                        break
                    except (ValueError, OSError):
                        pass
                time.sleep(0.1)
            self.assertIsNotNone(child_pid, "pid file was not written")

            # Child process is alive
            os.kill(child_pid, 0)

            # Close stdin of the server to trigger shutdown
            proc.stdin.close()
            proc.wait(timeout=5)

            # Assert child process is dead within a few seconds
            dead = False
            for _ in range(30):
                try:
                    os.kill(child_pid, 0)
                    time.sleep(0.1)
                except ProcessLookupError:
                    dead = True
                    break
            self.assertTrue(dead, f"child process {child_pid} was not killed on server shutdown")
        finally:
            proc.kill()
            if proc.stdout:
                proc.stdout.close()
            proc.wait()
            shutil.rmtree(repo, ignore_errors=True)
            if os.path.exists(pid_file):
                os.unlink(pid_file)


class OutputTruncationSpillTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        here = os.path.dirname(os.path.abspath(__file__))
        if here not in sys.path:
            sys.path.insert(0, here)
        import ro_shell as mod
        cls.ro_shell = mod

    def test_small_output_passthrough_no_spill(self):
        for out in ("hello world\nline 2\n", "X" * 40_000, "Y" * self.ro_shell.MAX_OUTPUT):
            res = self.ro_shell._truncate_and_spill(out)
            self.assertEqual(res, out)
        # Exactly MAX_OUTPUT + 1 must spill
        over = "Z" * (self.ro_shell.MAX_OUTPUT + 1)
        self.assertIn("Full output saved to ", self.ro_shell._truncate_and_spill(over))

    def test_large_output_head_tail_and_spill_file_matches_telemetry_regex(self):
        import re
        head_marker = "HEAD_START_MARKER\n"
        tail_marker = "\nTAIL_END_MARKER"
        body = head_marker + ("M" * (self.ro_shell.MAX_OUTPUT + 10_000)) + tail_marker
        res = self.ro_shell._truncate_and_spill(body)

        self.assertIn(head_marker, res)
        self.assertIn(tail_marker, res)
        self.assertLess(len(res.encode("utf-8")), len(body.encode("utf-8")))

        # Must match llm-ledger tool_telemetry.SPILL_PATH_RE
        m = re.search(r"Full output saved to:?\s+(/[^\s\]\)'\"`]+)", res)
        self.assertIsNotNone(m, f"spill notice missing expected path format: {res[:300]} ... {res[-300:]}")
        spill_path = m.group(1).rstrip(".,;:")
        self.assertTrue(os.path.isfile(spill_path), f"spill file not created at {spill_path}")
        if self.ro_shell._SCRATCH_DIR:
            self.assertTrue(spill_path.startswith(self.ro_shell._SCRATCH_DIR))
        with open(spill_path, "r", encoding="utf-8") as fh:
            self.assertEqual(fh.read(), body)

    def test_utf8_multibyte_boundary_safe(self):
        # 1-byte prefix shifts 4-byte emojis so HEAD_BYTES/TAIL_BYTES slices land mid-codepoint
        body = "x" + ("\U0001f680" * ((self.ro_shell.MAX_OUTPUT // 4) + 2_500))
        res = self.ro_shell._truncate_and_spill(body)
        self.assertIn("Full output saved to ", res)
        self.assertNotIn("\ufffd", res)

    def test_spill_cleaned_up_on_server_exit(self):
        import re
        scratch = tempfile.mkdtemp(prefix="ro-shell-test-")
        prev = self.ro_shell._SCRATCH_DIR
        self.ro_shell._SCRATCH_DIR = scratch
        try:
            res = self.ro_shell._truncate_and_spill("A" * (self.ro_shell.MAX_OUTPUT + 10_000))
            m = re.search(r"Full output saved to:?\s+(/[^\s\]\)'\"`]+)", res)
            self.assertIsNotNone(m)
            spill_path = m.group(1).rstrip(".,;:")
            self.assertTrue(os.path.isfile(spill_path))
            self.ro_shell.cleanup_server()
            self.assertFalse(os.path.exists(spill_path))
            self.assertFalse(os.path.exists(scratch))
        finally:
            self.ro_shell._SCRATCH_DIR = prev
            shutil.rmtree(scratch, ignore_errors=True)

    def test_deleted_scratch_dir_is_recreated_with_private_mode(self):
        import re, stat
        scratch = tempfile.mkdtemp(prefix="ro-shell-recreate-")
        os.rmdir(scratch)
        prev = self.ro_shell._SCRATCH_DIR
        self.ro_shell._SCRATCH_DIR = scratch
        try:
            res = self.ro_shell._truncate_and_spill("B" * (self.ro_shell.MAX_OUTPUT + 10_000))
            m = re.search(r"Full output saved to:?\s+(/[^\s\]\)'\"`]+)", res)
            self.assertIsNotNone(m)
            spill_path = m.group(1).rstrip(".,;:")
            self.assertTrue(spill_path.startswith(scratch + os.sep))
            self.assertEqual(stat.S_IMODE(os.stat(spill_path).st_mode), 0o600)
        finally:
            self.ro_shell._SCRATCH_DIR = prev
            shutil.rmtree(scratch, ignore_errors=True)

    def test_shell_guard_refuses_backticks(self):
        guard = os.environ.get("RO_SHELL_GUARD")
        self.assertTrue(guard and os.access(guard, os.X_OK), "RO_SHELL_GUARD must be set and executable")
        code, out = self.ro_shell.run_command('echo "bad `id`"', "/tmp", 10)
        self.assertEqual(code, 3)
        self.assertIn("goose-shell-guard: refused (backticks)", out)

    def test_shell_guard_allows_quoted_heredoc(self):
        code, out = self.ro_shell.run_command("cat <<'EOF'\nbacktick `id` inert\nEOF", "/tmp", 10)
        self.assertEqual(code, 0)
        self.assertEqual(out.strip(), "backtick `id` inert")

    def test_shell_guard_fails_open_on_crash(self):
        tmp = tempfile.mkdtemp(prefix="ro-shell-guard-crash-")
        fake = os.path.join(tmp, "fake-guard")
        with open(fake, "w") as fh:
            fh.write("#!/bin/sh\nexit 2\n")
        os.chmod(fake, 0o755)
        prev_guard = os.environ.get("RO_SHELL_GUARD")
        prev_home = os.environ.get("HOME")
        os.environ["RO_SHELL_GUARD"] = fake
        os.environ["HOME"] = tmp
        try:
            code, out = self.ro_shell.run_command("echo still-runs", "/tmp", 10)
            self.assertEqual(code, 0)
            self.assertEqual(out.strip(), "still-runs")
        finally:
            if prev_guard is None:
                os.environ.pop("RO_SHELL_GUARD", None)
            else:
                os.environ["RO_SHELL_GUARD"] = prev_guard
            if prev_home is None:
                os.environ.pop("HOME", None)
            else:
                os.environ["HOME"] = prev_home
            shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    unittest.main(verbosity=2)
