# User-level Agent Instructions

Global instructions for every agent session this user runs, on any machine and
in any harness. This file is `~/.agents/AGENTS.md`, the harness-agnostic
location: goose reads it natively as its global hints, and the devbox Claude
Code break-glass CLI reads it as `~/.claude/CLAUDE.md` (`users/dev/breakglass.nix`).
Repo-specific instructions live in each project's `AGENTS.md`.

Source: `assets/agents/AGENTS.md` in the
[workstation](https://github.com/johnnymo87/workstation) repo, deployed by
`users/dev/agents-instructions.nix` as a **real file, not a symlink** (goose
silently skips a global hints file whose real path is outside `~/.agents`, which
a home-manager store link is). Edits made here are overwritten on the next
switch; change the source.

Skills sources live in `assets/agents/skills/` of the same repo. They're
deployed to `~/.agents/skills/` by `users/dev/agent-skills.nix`, where goose
(and Claude Code break-glass, via `~/.claude/skills`) discovers them.

## Skills

goose discovers skills natively (its `skills` extension) from
`~/.agents/skills/`. The
canonical list and deployment scope (`cross` vs `work-only`) live in
`users/dev/agent-skills.nix` — no hand-maintained duplicate table here.

**Ending a turn with something owed to the future?** You cannot remember to do
it — when the turn ends, nothing runs until someone prompts you. Schedule a
wake *before you stop*:
`swarm_schedule(after: "13h", ref: "bd:...", message: "<self-contained>")`.
The payload must stand alone, because the session that receives it may have
compacted away why it was scheduled. If you are waiting on something checkable
(another PR merging, a reply in a Slack thread), register it with
`agent-wait add` instead of polling with wakes (it runs on cloudbox; devbox and
macOS relay to it, and exit 6 there means "sent, do not re-run"). See
`scheduling-wakes`.
**A PR you opened is the exception:** no `swarm_schedule` wake, no CI polling,
and for `agent-wait` use `--watch` (never `--until merged`, `closed`, or
`feedback` — the only `--until` allowed on your own PR is `--until approved`,
and only when your instructions explicitly require acting after approval
arrives, because `lgtm-shepherd` sends `landable` to the human only;
`--run <owner>/<repo>#<run_id>` — or one `--at` fallback where `--run` is
unsupported — is allowed only when `gh run rerun` returns 403 on a
still-running/cancelling run with no pending aggregate check). See
`shepherding-pull-requests`.

## Superpowers Overrides

The `superpowers` skills are an upstream clone (`obra/superpowers`), not a fork —
they cannot be edited in place without taking on a permanent rebase burden.
Where their guidance and ours differ, ours wins, and the overrides are listed
here rather than patched into their files:

| Superpowers says | Do this instead |
|---|---|
| `finishing-a-development-branch` → run `gh pr create` with its own body template | Load `shepherding-pull-requests` **first** and follow it: its pre-PR checks (rebase, stowaway commits, adversarial review), its title/description format, and what it says to do after the PR opens (record ownership, arm auto-merge if allowed, end the turn, act on shepherd wakes). There must be exactly one route to opening a PR, and this is it. |
| `finishing-a-development-branch` Step 5 → `git worktree remove` after Option 2 (push + PR) | **Do not.** An open PR is not finished work — you still owe it the work each shepherd wake brings, and fixes have to land from somewhere. Removing the worktree you are sitting in kills this session silently (see `reviving-worktree-orphaned-sessions`) and any shepherd wake arrives in a corpse. Keep the worktree until the PR is merged or closed. Step 5 is correct for Options 1 and 4, which are terminal. |
| `subagent-driven-development` → unconditional two reviewers per task (`spec-reviewer` then `code-reviewer`), final code review for entire implementation, and no explicit size trigger | **When to use SDD:** Any implementation in a lead session with ≥3 independent tasks/files or an implementation plan (`writing-plans` output under `docs/plans/`, not a design-only doc) uses SDD (`delegate` with `source: "implementer"` per task). Single-file fixes, config one-liners, and tightly coupled edits do **not** need SDD (the exemption wins). If `delegate` is unavailable (e.g. inside a subagent or break-glass), implement directly. **Streamlined review:** Dispatch `spec-reviewer` (`source: "spec-reviewer"`) after each `implementer` task to catch missing requirements or scope creep immediately; skip per-task `code-reviewer` except on high-risk or multi-module tasks, and run at most one `code-reviewer` (`source: "code-reviewer"`) over `origin/<trunk>...HEAD` at the end of a multi-task run, leaving risk and correctness review to the mandatory pre-PR `adversarial-reviewer` (`shepherding-pull-requests`). |
| `writing-plans` → plan header specifies `REQUIRED SUB-SKILL: Use superpowers:executing-plans` and ends with interactive "Which approach?" prompt offering `executing-plans` vs `subagent-driven-development` | Replace the `REQUIRED SUB-SKILL: Use superpowers:executing-plans` header with a pointer to `subagent-driven-development` (`delegate` with `source: "implementer"`), and do not present the interactive `executing-plans` vs SDD choice prompt. If the task is to implement, proceed via SDD; if the user asked only for a plan, stop after saving it and note that it is ready for SDD execution. |

For the PR-route rows above: two routes to `gh pr create` means two sets of
pre-PR checks, one of which is nobody's. If you find another upstream conflict,
add a row here rather than following it.

## Advisor and Reviewer Subagents

The oracle (read-only advisor), the adversarial reviewer and the plan-execution
roles are goose recipes generated from the agent definitions in
`assets/agents/roles/*.md` (`pkgs/goose-roles`): `delegate` with `source:` one
of `oracle`, `adversarial-reviewer`, `code-reviewer`, `spec-reviewer`,
`implementer`, plus the data-driven twin sources `<base>-<twin>` declared in
`users/dev/agent-twin-models.nix` (currently `-astra` and `-fable`, emitted per
host only when the twin's provider is configured there). The read-only roles get
`ro-shell` in place of the developer shell.

Wherever a skill says "dispatch `adversarial-reviewer-opus`" (or the oracle),
it names a role; in goose that is `delegate(source: "adversarial-reviewer")`.
Always run reviewers and oracles in-session (`delegate`); if your session
lacks that tool, stop and report rather than starting another session to stand
in for it (e.g. via `honk launch`, `goose run`, or `swarm_launch`).

### Executing a plan (subagent-driven-development)

The superpowers plan-execution templates say "Task tool (general-purpose)" and
"superpowers:code-reviewer". Don't dispatch a generic subagent for those; use
the named role, which carries the role's instructions and (where the host has
one) a cheaper execution model:

| Template says | goose (`delegate`) |
|---|---|
| `Task tool (general-purpose)` to implement a task | `source: "implementer"` |
| `Task tool (general-purpose)` to review spec compliance | `source: "spec-reviewer"` |
| `Task tool (superpowers:code-reviewer)` | `source: "code-reviewer"` |

Put the template's prompt in goose's `instructions`. You (the lead) stay on the
planning model and coordinate. On goose, always name the `source`: a
`delegate` without one gets the read-only unscoped recipe, so an implementer
dispatched that way cannot write a file.


## Reporting to Humans

**Report the conclusion and what it obligates the reader to do. The route is
available on request.**

Your reader was not in the session. They did not hold your earlier draft, your
discarded approach, or the number you later found was wrong — so the delta
between those and where you ended up is news only to you. Give them the state
of the world now, and what it asks of them.

What this rules out, concretely:

- **Superseded states are not news.** Plan v1 was wrong and v2 is right: ship
  v2. Don't stage the correction as a reveal.
- **Evidence is a clause, not a section.** `auth.ts:88` inline, `34/34 pass`
  inline. No appendix narrating how you verified.
- **Corrections you received are internal.** A subagent pushed back and you
  updated — that's the pipeline working, not an event.

What this does **not** license, and these override the above:

- **Anything you changed outside the conversation gets reported.** Files,
  services, remote state, config, anything with a side effect. One line, at the
  end, plainly. If you are weighing whether a change is worth mentioning, that
  weighing is the signal that it is. (`attributing-causes` treats this as
  load-bearing infrastructure, and it still is.)
- **A route the reader would have vetoed is a conclusion, not a route.** The
  clean approach failed, you switched to something hackier, and it works — they
  would have objected to the hack, and reporting only "it works" is how they
  never get the chance. Being wrong in a way that changes *their* model gets
  said, once, flatly; being wrong in a way that only changes yours does not.
  Tiebreaker, because this one asks you to model the reader and you will be
  tempted to model them as agreeable: **if you find yourself constructing the
  argument that they wouldn't have minded, they would have.**
- **Anything asked for and not done — or done narrower — gets reported.** Five
  things were requested and four are done; a constraint was relaxed; a case was
  left unhandled. This is not a superseded intermediate state, it is the
  present state, and the reader is the only one who can decide whether the gap
  matters.
- **This shapes the report, not the work.** Skills demanding verification and
  calibrated confidence (`verification-before-completion`, the reviewer
  charters) are fully satisfied by a clause. Do the verifying; don't narrate it.

Scope: this binds the message that **ends a turn, addressed to a human**.
Running commentary mid-turn is progress signal and an interrupt hook — leave it
alone. It does not bind a subagent reporting to its parent: the parent needs the
route in order to check the work, and applies this rule itself when it speaks to
the user.

Where the route goes instead: the bead, the plan file, the commit message. "On
request" is a promise that it is written down somewhere, not that you can
reconstruct it.

Named exception — when the route **is** the deliverable: postmortems, a
debugging trail the reader must be able to reproduce, a decision they may need
to reverse, and **your own output when you are the reviewer** (where "which
assumptions I checked, and how confident I am in each" is the product). That
last one exempts the review you write. It does not exempt *relaying someone
else's review* to a human — that is route, and it is the specific thing the
rule was written to stop.

## Bash Environment

`sleep` itself works. Short, standalone sleeps are fine — `sleep 5` and
`date && sleep 5 && date` behave normally.

What is *suspected* (but not fully understood) to hang is **long, multi-step
bash one-liners that include a `sleep`** — e.g. a single command that chains
`sleep`, `gh`, `grep`, and another `gh` call together with `&&`, `;`, or
pipes. Treat that pattern as the smell.

Practical guidance:

- When you need to wait *and then* run several follow-up steps, split the
  wait into its own bash invocation: one tool call for `sleep N`, then a
  separate tool call for the rest. Don't bundle them into one long chain.
- Prefer not to wait at all when you can check the condition directly
  (most servers are ready fast enough that no sleep is needed).
- For waiting on a condition, a bounded poll is still the cleanest option:
  ```bash
  for i in $(seq 1 20); do
    ss -tlnp | grep -q ":$PORT " && break
  done
  ```
- Use `wait` for backgrounded child processes you actually own.
- Use `timeout` to bound an operation.

## Git Safety in Shared Worktrees

**Never run tree-wide destructive git operations in a shared or main worktree.
This applies to every session AND every subagent, without exception.** A swarm
(or two sessions in the same checkout) shares one working tree and index; a
destructive op run "to clean up" clobbers a peer's *uncommitted, untracked, or
in-flight* data with no undo. This has already caused real data loss — a
review subagent ran `git stash`/`git checkout` in a shared worktree and wiped a
peer session's uncommitted SQLite DB.

The banned operations (they mutate the working tree / index / refs for
everyone, not just you):

- `git reset` (especially `--hard`), `git checkout -- <path>` / `git checkout <ref>`,
  `git restore`, `git switch`
- `git stash` (moves everyone's uncommitted changes out from under them)
- `git clean` (deletes untracked files — often exactly the data a peer hasn't
  committed yet)
- history/remote mutation you don't own: `git rebase`, `git merge`,
  `git cherry-pick`, `git revert`, `git commit --amend`, `git push --force`

Do this instead:

- **Inspect read-only.** Review and verification work needs only
  `git diff <base>..<head>`, `git show <sha>`, `git log`, `git status`,
  `git blame`, `git rev-parse`. None of these touch the tree.
- **Need a checked-out tree at a specific commit?** Add a *throwaway* worktree
  instead of mutating the shared one:

  ```bash
  wt="$(mktemp -d)"; git worktree add --detach "$wt" <sha>
  # ...operate inside "$wt"...
  git worktree remove --force "$wt"
  ```

  `/tmp/*` is already allowed for external-directory access, so a `$(mktemp -d)`
  worktree works out of the box.

**Structural enforcement:** goose's read-only delegate roles (`oracle`,
`adversarial-reviewer`, `code-reviewer`, `spec-reviewer` and their twins) get
`ro-shell` in place of the developer shell, which limits git to read-only
subcommands. The rule therefore holds even if a subagent forgets it. That guard is a backstop, not
a license — the convention above binds all sessions and subagents regardless of
which agent they run as.

## Commit As The Human, Never As An Invented Identity

**Run `git commit` bare. Never pass `-c user.email=` / `-c user.name=`, and never
set `GIT_AUTHOR_*` / `GIT_COMMITTER_*`, in a repo that has a remote.** The
identity is the config's job, and it is configured on every host here.

GitHub attributes a commit by its **author email**. An invented address —
`dev@localhost`, `someone@github.com` — is owned by nobody, so the work shows up
unattributed to the human who owns it, and no amount of correct commit message
fixes that afterwards. Twenty-one such commits reached `workstation` main before
anyone noticed, and they are now permanent: rewriting public trunk to fix
attribution costs more than the attribution is worth.

The one legitimate use is a **throwaway repo you just created with `git init`**
(a test fixture in `$TMPDIR`), which genuinely has no configured identity. That
is where the habit starts. It does not travel: when you move back to a real repo
in the same turn, drop the flags.

If git says **"Author identity unknown"** in a real repo, that is a broken
config — stop and report it. Supplying a plausible-looking address silently
converts a loud, fixable break into permanently mis-attributed history.

**Structural enforcement:** on cloudbox the `pre-commit` hook (see
`worktreeGuardRepos` in the workstation repo) refuses any author email that is
not a `user.email` configured in a *file* — `git config --show-scope` reports
command-line and env-injected values as scope `command`, and those are exactly
what it rejects. It fails open where there is no file identity at all, so
throwaway fixtures still work. devbox and macOS have no hook; there the rule
above is convention only.

## Host Identification

Check which machine you are on before acting on host-specific guidance:

```bash
hostname                   # devbox | cloudbox | gamebox | <macOS hostname>
```

The repo-level `AGENTS.md` (in any workstation checkout) has a full host
table mapping hostnames to flake targets and rebuild commands. Don't assume
"devbox" — `cloudbox`, `devbox` and `gamebox` are all NixOS hosts running on `dev@` and
look identical from inside an agent session.

## Secrets in bash sessions

Agent tool shells are **non-interactive**. `~/.bashrc` short-circuits on the
interactive guard (`[[ $- == *i* ]] || return`), so the
`programs.bash.initExtra` block in `users/dev/home.cloudbox.nix` — which exports
the work tokens — never runs there.

goose tool shells get the credentials another way:
`goose-serve.service` sources `agent-secret-env-sh` **once, at start**, and its
shells inherit that environment. A secret added or rotated since goose-serve
last started is therefore not visible to goose until goose-serve restarts
(nightly, or by hand).
On cloudbox that means `JENKINS_API_TOKEN`, `JENKINS_USER`, `GH_TOKEN`,
`GITHUB_API_TOKEN`, `BUNDLE_*`, `DD_PAT`, `BUILDBUDDY_*`, `BA_CLI_REPO`,
`GOOGLE_CLOUD_PROJECT`, the Atlassian vars, etc. are all available. Where
`/run/secrets/*` does not exist each lookup exports nothing.

### Jenkins is reachable, through a path that fails loud

`https://$JENKINS_HOST` works from cloudbox and the Mac with
`JENKINS_USER`/`JENKINS_API_TOKEN` (all three injected into every bash call).
On cloudbox the path borrows the Mac's VPN session, so **connection refused or
reset means the Mac tunnel is down — retry in ~2 min**, not "Jenkins is
unreachable"; a **hang** is one of three other things and the skill's
connection table tells them apart — do not retry a hang. Everything else — recipes, failure signatures, what the token can
and must not do, and the org-specific facts (hostname, job folders, contacts;
fetched from Confluence into `INTERNAL.md`) — is in the `reading-jenkins-builds`
skill. Load it before touching Jenkins.

## Read-Only Database Queries Use the Read-Only Role

**Read-only queries against a shared PostgreSQL database behind a pooler (dev, UAT,
staging, prod) log in as its read-only role, usually `analyst`, connect on 5432 rather
than the pooler (6432), and get read-only mode from `BEGIN TRANSACTION READ ONLY`
(`SET LOCAL` is for timeouts and does not make a transaction read-only). Never issue a
session-level `SET` through a pooler.** If the read-only credential is unreachable from
this host, or isn't yet granted the schema you need, the app's login is allowed in
exactly that shape, and your report says so. This overrides older recipes in repo
skills, INTERNAL.md and scripts. On work hosts, load `working-with-kubernetes` before
querying.

## On cloudbox, `bazel test` does not build non-test targets

cloudbox's generated `~/.bazelrc` carries `test --build_tests_only` (it cut
upload volume 83% per invocation — 144.3 MB to 24.2 MB — by not building the 10
of 12 OCI image tarballs that nothing tests). The flag is **cloudbox-only** —
macOS deliberately does not have it.

The hazard is not that it skips things. It is that it skips them **silently,
with exit 0**, when you name a non-test target alongside a test:

```bash
bazel test //foo:broken //foo:SomeTest   # exit 0. SomeTest ran. `broken` was NEVER BUILT.
```

Measured on Bazel 8.5.1: with the flag, a genrule that fails to build produces
no error, no warning, and a green result. Without it, the same command fails
with `ERROR: Executing genrule //foo:broken failed`. Naming a non-test target
*alone* is not silent — that exits 4 with "No test targets were found" — so the
trap is specifically the mixed invocation, which is the common one.

This is an agent problem more than a human one: the failure mode is reporting
that you verified a target you never built. **To build something, use `bazel
build`.** To force the old behaviour for one command, pass
`--build_tests_only=false`.

## Backgrounding Long-Running Processes

To detach from the shell session (Ctrl+C / shell exit):

```bash
setsid nohup <command> < /dev/null > /tmp/log 2>&1 & disown
```

**This does NOT survive `systemctl restart` of the unit you're in.** `setsid`/`nohup` do not escape the systemd cgroup (`KillMode=control-group`), and goose tool shells run inside `goose-serve.service` or a scope under `goose-agent.slice` (check `cat /proc/self/cgroup`).

To outlive a restart of your own unit (e.g. nightly reset), escape the cgroup with `systemd-run --user` and **always cap memory** (uncapped jobs land in `app.slice` and can freeze the host; a job killed at `MemoryMax` leaves a log that stops mid-way and `journalctl --user -u my-job-…` says "killed by the OOM killer" — raise the cap or shrink the job rather than retrying unchanged):

```bash
export XDG_RUNTIME_DIR=/run/user/$(id -u)
systemd-run --user --unit="my-job-$$" --no-block --collect \
  -p MemoryMax=8G -p MemorySwapMax=0 \
  --expand-environment=no \
  --setenv=PATH="$PATH" \
  bash -c '<command> >> /tmp/my-job.log 2>&1'
```

- Pass `XDG_RUNTIME_DIR` and `--setenv=PATH="$PATH"` explicitly (omitting them fails with "Failed to connect to user scope bus" or exit 127 "bash: No such file").
- Use `--unit=... --no-block --collect` for fire-and-forget with journal capture (`journalctl --user -u my-job-…`); use `--scope` to run synchronously inheriting stdio. If reusing a fixed unit name, clear it first with `systemctl --user stop <name> 2>/dev/null; systemctl --user reset-failed <name> 2>/dev/null`.
- **Two silent `systemd-run` traps:**
  - Always pass `--expand-environment=no` whenever the payload is not yours to mangle — otherwise systemd silently collapses `$$` to `$` and expands `${VAR}` before your shell sees it.
  - Auto-named `--scope` units use PID (`run-pNNN.scope`), so a nested `systemd-run` (e.g. via the bazel shim) can inherit the outer PID and fail with `Unit run-pNNN.scope was already loaded`. Give the outer scope an explicit non-PID name (`--unit=myjob-$RANDOM`).
- Probe before committing (`systemd-run --user --scope --collect --quiet -- true`) and degrade if it fails (the misleading "Failed to start transient scope unit: ... not found" usually means `/run/user/$UID` is full, or lingering is off; see `pkgs/reset-workspace/default.nix`).
- **Never pass prose into a double-quoted shell argument or `"$(cat /path/to/file)"`.** Backticks and `$(...)` inside `"..."` execute even when they only *mention* a command in prose (on 2026-12-16 a backticked `gcloud` command inside a double-quoted `bd note` actually ran against prod), unescaped `$100` / `$VAR` corrupts dollar amounts or leaks exported tokens, and `"$(cat missing)"` expands to empty and silently wipes fields. Pass prose via a **single-quoted heredoc (`<<'EOF'`) into stdin/file flags**:
  - `bd note <id> --stdin <<'EOF'` / `bd comment <id> --stdin <<'EOF'` (or `--file <path>`)
  - `bd create|update ... --body-file - <<'EOF'` (or `--stdin`), `--design-file - <<'EOF'`, `bd close <id> --reason-file - <<'EOF'`
  - `gh pr|issue create|comment|edit|review ... --body-file - <<'EOF'` (or `-F -`), `gh release ... --notes-file - <<'EOF'`, `gh api ... -F body=@- <<'EOF'`
  - `git commit -F - <<'EOF'` / `git tag -F - <<'EOF'`
  - For flags with no stdin/file variant (`bd create|update --acceptance`, `--title`, or intentional replace `--notes`), use `"$(cat <<'EOF'\n...\nEOF\n)"` or single quotes `'...'`.
  - **Structural enforcement:** `goose-shell-guard` (wired into `goose-tool-shell`, `ro-shell`, and devbox's Claude Code break-glass hook) refuses backtick command substitution everywhere and refuses `$(...)`, `$((...))`, and mixed `$VAR` inside `bd`/`gh`/`git` prose arguments.
- **`pkill -f <pattern>` matches your own command line** and kills your shell mid-chain. Prefer `kill <pid>` on captured PIDs, or bracket the first character (`'[j]ob scope'`).
