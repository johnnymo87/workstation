#!/usr/bin/env python3
"""Daily watcher for newer frontier models in users/dev/agent-twin-models.nix.

Checks each watched provider's live model-list endpoint:
  - anthropic: local teamclaude proxy (http://127.0.0.1:3456/v1/models)
               with `anthropic-version: 2023-06-01` (zero caller secrets;
               teamclaude injects its own Anthropic pool token).
  - codex_lb:  local codex-lb proxy (http://127.0.0.1:2455/v1/models).
               Skipped cleanly if unreachable or not configured for a family.
  - vertex:    Vertex AI publisher models API using gcloud ADC +
               GOOGLE_CLOUD_PROJECT. Skipped cleanly if unavailable.

When a newer version of a pinned twin family appears, clones
johnnymo87/workstation into a throwaway temp dir (never touching any shared
working tree), bumps users/dev/agent-twin-models.nix, opens a PR labelled
`model-bump`, and enables auto-merge (--auto --squash) so it merges only
after CI passes.
"""
import argparse
import json
import os
import re
import subprocess
import sys
import tempfile
import urllib.error
import urllib.parse
import urllib.request

DEFAULT_REPO = "johnnymo87/workstation"
DEFAULT_ANTHROPIC_URL = "http://127.0.0.1:3456/v1/models"
DEFAULT_CODEX_LB_URL = "http://127.0.0.1:2455/v1/models"
DEFAULT_VERTEX_URL = "https://us-central1-aiplatform.googleapis.com/v1beta1/publishers/google/models"
TWIN_NIX_REL = "users/dev/agent-twin-models.nix"
LABEL = "model-bump"
BRANCH_PREFIX = "auto/model-bump-"


def log(msg):
    print(msg, file=sys.stderr, flush=True)


def parse_version(ver_str):
    """Parse a dot- or dash-separated numeric version string into a normalized int tuple.

    Trailing zeros are stripped (keeping at least one component) so '6.0' == '6'.
    """
    parts = re.split(r"[.-]", ver_str.strip())
    if not parts or not all(p.isdigit() for p in parts):
        raise ValueError(f"non-numeric version {ver_str!r}")
    nums = [int(p) for p in parts]
    while len(nums) > 1 and nums[-1] == 0:
        nums.pop()
    return tuple(nums)


def find_newer_model(pinned_model, pattern, available_models):
    """Return the highest-version model ID strictly newer than pinned_model, or None."""
    rx = re.compile(pattern)
    if rx.groups != 1:
        raise ValueError(f"watch pattern {pattern!r} must have exactly 1 capture group, got {rx.groups}")
    m_pin = rx.fullmatch(pinned_model)
    if not m_pin:
        raise ValueError(f"pinned model {pinned_model!r} does not match pattern {pattern!r}")
    pinned_ver = parse_version(m_pin.group(1))

    best = None  # (version_tuple, model_id)
    for mid in available_models:
        if not isinstance(mid, str):
            continue
        m = rx.fullmatch(mid)
        if not m:
            continue
        try:
            ver = parse_version(m.group(1))
        except ValueError:
            continue
        if ver > pinned_ver:
            cand = (ver, mid)
            if best is None or cand > best:
                best = cand
    return best[1] if best is not None else None


def _http_get_json(url, headers=None, timeout=15):
    req = urllib.request.Request(url, headers=headers or {})
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return json.loads(resp.read().decode("utf-8"))


def fetch_anthropic_models(url=DEFAULT_ANTHROPIC_URL, timeout=15):
    data = _http_get_json(url, headers={"anthropic-version": "2023-06-01"}, timeout=timeout)
    items = data.get("data")
    if not isinstance(items, list):
        raise ValueError(f"unexpected anthropic response shape: keys={list(data.keys())}")
    return [item["id"] for item in items if isinstance(item, dict) and isinstance(item.get("id"), str)]


def fetch_codex_lb_models(url=DEFAULT_CODEX_LB_URL, timeout=15):
    data = _http_get_json(url, timeout=timeout)
    items = data.get("data")
    if not isinstance(items, list):
        raise ValueError(f"unexpected codex-lb response shape: keys={list(data.keys())}")
    return [item["id"] for item in items if isinstance(item, dict) and isinstance(item.get("id"), str)]


def fetch_vertex_models(url=DEFAULT_VERTEX_URL, project=None, timeout=15, max_pages=20):
    project = project or os.environ.get("GOOGLE_CLOUD_PROJECT")
    if not project:
        raise RuntimeError("GOOGLE_CLOUD_PROJECT is not set")
    proc = subprocess.run(
        ["gcloud", "auth", "application-default", "print-access-token"],
        capture_output=True, text=True, timeout=timeout,
    )
    if proc.returncode != 0 or not proc.stdout.strip():
        raise RuntimeError(f"gcloud ADC token failed: {proc.stderr.strip() or proc.returncode}")
    token = proc.stdout.strip()
    headers = {
        "Authorization": f"Bearer {token}",
        "x-goog-user-project": project,
    }
    models = []
    page_token = None
    for _ in range(max_pages):
        params = {"pageSize": "200"}
        if page_token:
            params["pageToken"] = page_token
        sep = "&" if "?" in url else "?"
        page_url = f"{url}{sep}{urllib.parse.urlencode(params)}"
        data = _http_get_json(page_url, headers=headers, timeout=timeout)
        for item in data.get("publisherModels") or []:
            name = item.get("name") if isinstance(item, dict) else None
            if isinstance(name, str):
                models.append(name.rsplit("/", 1)[-1])
        page_token = data.get("nextPageToken")
        if not page_token:
            break
    return models


def load_twins_from_nix(nix_path):
    proc = subprocess.run(
        ["nix", "eval", "--json", "--file", nix_path],
        capture_output=True, text=True, timeout=30,
    )
    if proc.returncode != 0:
        raise RuntimeError(f"nix eval {nix_path} failed: {proc.stderr.strip()}")
    return json.loads(proc.stdout)


def _find_twin_block_span(text, twin_name):
    """Find (start, end) character offsets of `<twin_name> = { ... };` in a Nix file.

    Ignores '#' line comments and double-quoted strings when tracking brace depth.
    """
    pat = re.compile(rf"(?m)^[ \t]*{re.escape(twin_name)}[ \t]*=[ \t]*\{{")
    matches = list(pat.finditer(text))
    if len(matches) != 1:
        raise ValueError(f"expected exactly 1 block for twin {twin_name!r}, found {len(matches)}")
    start = matches[0].start()
    brace_pos = matches[0].end() - 1  # points at '{'

    depth = 0
    in_str = False
    escape = False
    in_comment = False
    i = brace_pos
    n = len(text)
    while i < n:
        ch = text[i]
        if in_comment:
            if ch == "\n":
                in_comment = False
        elif in_str:
            if escape:
                escape = False
            elif ch == "\\":
                escape = True
            elif ch == '"':
                in_str = False
        else:
            if ch == "#":
                in_comment = True
            elif ch == '"':
                in_str = True
            elif ch == "{":
                depth += 1
            elif ch == "}":
                depth -= 1
                if depth == 0:
                    return start, i + 1
        i += 1
    raise ValueError(f"unterminated block for twin {twin_name!r}")


DEFAULT_MODEL_PATTERN = r"[a-z0-9][a-z0-9.-]*"
SAFE_MODEL_RE = re.compile(r"^[a-z0-9][a-z0-9.-]*$")


def validate_new_model(twin_name, new_model, twin_cfg=None):
    """Ensure new_model is safe to embed in a Nix string and matches the twin's modelPattern."""
    if not isinstance(new_model, str) or not SAFE_MODEL_RE.fullmatch(new_model):
        raise ValueError(f"twin {twin_name!r}: unsafe model ID {new_model!r}")
    pat = (twin_cfg or {}).get("modelPattern") or DEFAULT_MODEL_PATTERN
    if not re.fullmatch(pat, new_model):
        raise ValueError(f"twin {twin_name!r}: model ID {new_model!r} does not match modelPattern {pat!r}")


def rewrite_nix_file(text, bumps, twins=None):
    """Rewrite `model = "<old>";` to `model = "<new>";` for each twin in bumps.

    bumps: dict[str, tuple[str, str]] mapping twin_name -> (old_model, new_model).
    """
    out = text
    for twin_name, (old_model, new_model) in sorted(bumps.items()):
        validate_new_model(twin_name, new_model, (twins or {}).get(twin_name))
        start, end = _find_twin_block_span(out, twin_name)
        block = out[start:end]
        model_pat = re.compile(
            rf'(?m)^([ \t]*model[ \t]*=[ \t]*"){re.escape(old_model)}(";[ \t]*(?:#.*)?)$'
        )
        matches = list(model_pat.finditer(block))
        if len(matches) != 1:
            raise ValueError(
                f"twin {twin_name!r}: expected exactly 1 `model = \"{old_model}\";` line, found {len(matches)}"
            )
        m = matches[0]
        new_block = block[:m.start()] + f"{m.group(1)}{new_model}{m.group(2)}" + block[m.end():]
        out = out[:start] + new_block + out[end:]
    return out


def compute_bumps(twins, fetchers):
    """Query needed providers via fetchers and return (bumps, statuses).

    fetchers: dict[str, callable[[], list[str]]]
    Returns:
      bumps: dict[str, tuple[str, str]] (twin_name -> (old_model, new_model))
      statuses: dict[str, str] per watched twin (for logging/PR body)
      provider_ok: int (count of unique queried providers that succeeded)
      provider_total: int (count of unique queried providers)
    """
    cache = {}
    provider_ok = 0
    provider_total = 0
    bumps = {}
    statuses = {}

    for twin_name, cfg in sorted(twins.items()):
        watch = cfg.get("watch")
        if not watch:
            continue
        source = watch.get("source")
        pattern = watch.get("pattern")
        pinned = cfg.get("model")
        if not source or not pattern or not pinned:
            statuses[twin_name] = f"skipped (incomplete watch config: {watch!r})"
            continue
        if source not in fetchers:
            statuses[twin_name] = f"skipped (unknown watch source {source!r})"
            continue

        if source not in cache:
            provider_total += 1
            try:
                models = fetchers[source]()
                cache[source] = (True, models)
                provider_ok += 1
            except Exception as e:
                log(f"[skip] provider {source}: {e}")
                cache[source] = (False, str(e))

        ok, payload = cache[source]
        if not ok:
            statuses[twin_name] = f"skipped ({source} unavailable: {payload})"
            continue

        try:
            newer = find_newer_model(pinned, pattern, payload)
        except ValueError as e:
            log(f"[warn] twin {twin_name}: {e}")
            statuses[twin_name] = f"skipped ({e})"
            continue

        if newer:
            bumps[twin_name] = (pinned, newer)
            statuses[twin_name] = f"bump {pinned} -> {newer} (via {source})"
        else:
            statuses[twin_name] = f"up to date at {pinned} (via {source}, {len(payload)} models checked)"

    return bumps, statuses, provider_ok, provider_total


def make_branch_name(bumps):
    parts = [f"{k}-{new}" for k, (_, new) in sorted(bumps.items())]
    slug = re.sub(r"[^a-zA-Z0-9._-]+", "-", "-".join(parts)).strip("-")
    return f"{BRANCH_PREFIX}{slug}"


def make_pr_title(bumps):
    summary = ", ".join(f"{k} -> {new}" for k, (_, new) in sorted(bumps.items()))
    return f"[NO-JIRA] twin-models: bump {summary}"


def find_other_references(work_dir, old_model):
    """Return sorted repo-relative paths (outside agent-twin-models.nix, docs, tests) mentioning old_model."""
    proc = subprocess.run(
        [
            "git", "grep", "-l", "-F", "--", old_model,
            "--", ".",
            f":!{TWIN_NIX_REL}",
            ":!docs/**",
            ":!*test_*",
            ":!*_test.*",
        ],
        cwd=work_dir, capture_output=True, text=True,
    )
    if proc.returncode not in (0, 1):
        return []
    return sorted(l.strip() for l in proc.stdout.splitlines() if l.strip())


def make_pr_body(bumps, twins, other_refs=None):
    lines = ["Automated bump of pinned agent twin model ID(s) in `users/dev/agent-twin-models.nix`:", ""]
    for twin_name, (old_model, new_model) in sorted(bumps.items()):
        source = (twins[twin_name].get("watch") or {}).get("source", "unknown")
        lines.append(f"- `{twin_name}`: `{old_model}` → `{new_model}` (observed via `{source}`)")
    lines.append("")
    lines.append("Auto-merge is enabled so this merges only after CI (`nix flake check`, including `goose-roles` recipe validation) is green.")
    if other_refs:
        lines.append("")
        lines.append("Other non-test files still referencing the previous model ID (follow-up if needed, e.g. pricing tables / probes / catalogs):")
        for old_model, paths in sorted(other_refs.items()):
            if paths:
                lines.append(f"- `{old_model}`: " + ", ".join(f"`{p}`" for p in paths))
    return "\n".join(lines) + "\n"


def _run(cmd, cwd=None, check=True):
    proc = subprocess.run(cmd, cwd=cwd, capture_output=True, text=True)
    if check and proc.returncode != 0:
        log(f"Command failed ({proc.returncode}): {' '.join(cmd)}")
        if proc.stdout.strip():
            log(f"  stdout: {proc.stdout.strip()}")
        if proc.stderr.strip():
            log(f"  stderr: {proc.stderr.strip()}")
        proc.check_returncode()
    return proc


def open_bump_pr(repo, bumps, twins, work_dir):
    branch = make_branch_name(bumps)
    title = make_pr_title(bumps)
    other_refs = {
        old_model: find_other_references(work_dir, old_model)
        for _, (old_model, _) in sorted(bumps.items())
    }
    other_refs = {k: v for k, v in other_refs.items() if v}
    body = make_pr_body(bumps, twins, other_refs=other_refs)

    # Stand aside if any non-auto open PR is editing agent-twin-models.nix.
    pr_list = json.loads(_run([
        "gh", "pr", "list", "--repo", repo, "--state", "open", "--limit", "100",
        "--json", "number,headRefName,files",
    ]).stdout)
    for pr in pr_list:
        if pr["headRefName"].startswith(BRANCH_PREFIX):
            continue
        if any(f.get("path") == TWIN_NIX_REL for f in (pr.get("files") or [])):
            log(f"Standing aside: open PR #{pr['number']} ({pr['headRefName']}) already edits {TWIN_NIX_REL}.")
            return None

    # Check if a PR for this exact branch already exists (open, merged, or closed).
    existing = json.loads(_run([
        "gh", "pr", "list", "--repo", repo, "--state", "all", "--head", branch,
        "--json", "number,state,url,autoMergeRequest",
    ]).stdout)
    if existing:
        pr = existing[0]
        if pr["state"] == "OPEN" and not pr.get("autoMergeRequest"):
            log(f"Open PR #{pr['number']} for {branch} lacks auto-merge; arming --auto --squash.")
            _run(["gh", "pr", "merge", str(pr["number"]), "--repo", repo, "--auto", "--squash"])
            return pr["url"]
        log(f"PR for branch {branch} already exists (#{pr['number']}, {pr['state']}); nothing to do.")
        return None

    nix_path = os.path.join(work_dir, TWIN_NIX_REL)
    with open(nix_path) as fh:
        orig = fh.read()
    updated = rewrite_nix_file(orig, bumps, twins=twins)
    with open(nix_path, "w") as fh:
        fh.write(updated)

    # Verify rewritten Nix evaluates cleanly and matches expected model IDs.
    re_eval = load_twins_from_nix(nix_path)
    for twin_name, (_, new_model) in bumps.items():
        if re_eval.get(twin_name, {}).get("model") != new_model:
            raise RuntimeError(f"post-rewrite verification failed for {twin_name}")

    status_lines = [l for l in _run(["git", "status", "--porcelain"], cwd=work_dir).stdout.splitlines() if l.strip()]
    if status_lines != [f" M {TWIN_NIX_REL}"]:
        raise RuntimeError(f"unexpected git status after rewrite: {status_lines!r}")

    _run(["git", "checkout", "-b", branch], cwd=work_dir)
    _run(["git", "add", TWIN_NIX_REL], cwd=work_dir)
    # Bare commit: relies on the host's configured git identity.
    _run(["git", "commit", "-m", title], cwd=work_dir)
    # No PR exists for this branch yet, so --force-with-lease recovers cleanly if a
    # prior run pushed the branch and then failed before gh pr create succeeded.
    _run(["git", "push", "--force-with-lease", "-u", "origin", branch], cwd=work_dir)

    # Ensure label exists (idempotent).
    _run([
        "gh", "label", "create", LABEL, "--repo", repo,
        "--color", "0e8a16",
        "--description", "Automated agent twin model pin bump",
        "--force",
    ])

    body_path = os.path.join(work_dir, ".git", "model-bump-pr-body.md")
    with open(body_path, "w") as fh:
        fh.write(body)

    pr_url = _run([
        "gh", "pr", "create", "--repo", repo,
        "--head", branch, "--base", "main",
        "--title", title,
        "--body-file", body_path,
        "--label", LABEL,
    ]).stdout.strip()
    log(f"Opened {pr_url}")

    _run(["gh", "pr", "merge", pr_url, "--repo", repo, "--auto", "--squash"])
    log(f"Enabled auto-merge (--auto --squash) on {pr_url}")

    # Close any older superseded open auto/model-bump-* PRs.
    for pr in pr_list:
        if pr["headRefName"].startswith(BRANCH_PREFIX) and pr["headRefName"] != branch:
            _run([
                "gh", "pr", "close", str(pr["number"]), "--repo", repo,
                "--comment", f"Superseded by {pr_url}.",
                "--delete-branch",
            ])
            log(f"Closed superseded PR #{pr['number']} ({pr['headRefName']})")

    return pr_url


def main(argv=None):
    p = argparse.ArgumentParser(description="Watch provider model lists and open PRs bumping agent-twin-models.nix.")
    p.add_argument("--dry-run", action="store_true", help="Query providers and report planned bumps without opening a PR.")
    p.add_argument("--repo", default=DEFAULT_REPO, help=f"GitHub owner/repo (default: {DEFAULT_REPO})")
    p.add_argument("--repo-dir", default=None, help="Local checkout path for --dry-run (reads users/dev/agent-twin-models.nix from here)")
    p.add_argument("--anthropic-url", default=os.environ.get("TWIN_WATCH_ANTHROPIC_URL", DEFAULT_ANTHROPIC_URL))
    p.add_argument("--codex-lb-url", default=os.environ.get("TWIN_WATCH_CODEX_LB_URL", DEFAULT_CODEX_LB_URL))
    p.add_argument("--vertex-url", default=os.environ.get("TWIN_WATCH_VERTEX_URL", DEFAULT_VERTEX_URL))
    p.add_argument("--gcp-project", default=os.environ.get("GOOGLE_CLOUD_PROJECT"))
    a = p.parse_args(argv)

    fetchers = {
        "anthropic": lambda: fetch_anthropic_models(a.anthropic_url),
        "codex_lb": lambda: fetch_codex_lb_models(a.codex_lb_url),
        "vertex": lambda: fetch_vertex_models(a.vertex_url, project=a.gcp_project),
    }

    if a.dry_run:
        base_dir = a.repo_dir or os.getcwd()
        nix_path = os.path.join(base_dir, TWIN_NIX_REL)
        twins = load_twins_from_nix(nix_path)
        bumps, statuses, ok_cnt, total_cnt = compute_bumps(twins, fetchers)
        for name, st in sorted(statuses.items()):
            print(f"{name}: {st}")
        if total_cnt > 0 and ok_cnt == 0:
            log("ERROR: all watched providers failed.")
            return 1
        if bumps:
            print(f"DRY RUN: would open PR on {make_branch_name(bumps)} with title: {make_pr_title(bumps)}")
        else:
            print("DRY RUN: no bumps needed.")
        return 0

    if not os.environ.get("GH_TOKEN"):
        log("ERROR: GH_TOKEN is not set.")
        return 1

    with tempfile.TemporaryDirectory(prefix="twin-model-watch-") as tmp:
        clone_dir = os.path.join(tmp, "repo")
        _run(["gh", "repo", "clone", a.repo, clone_dir, "--", "--depth=1", "--branch", "main"])
        nix_path = os.path.join(clone_dir, TWIN_NIX_REL)
        twins = load_twins_from_nix(nix_path)
        bumps, statuses, ok_cnt, total_cnt = compute_bumps(twins, fetchers)
        for name, st in sorted(statuses.items()):
            log(f"  {name}: {st}")
        if total_cnt > 0 and ok_cnt == 0:
            log("ERROR: all watched providers failed.")
            return 1
        if not bumps:
            log("No newer twin models found.")
            return 0
        open_bump_pr(a.repo, bumps, twins, clone_dir)
    return 0


if __name__ == "__main__":
    sys.exit(main())
