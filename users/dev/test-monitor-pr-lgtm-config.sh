#!/usr/bin/env bash
# Guard: monitor-pr.py's effective-review-scope.json (v1) reader and evaluator
# must agree with lgtm-shepherd's `isLgtmBound` (shepherdFetch.ts), fail loud
# when lgtm-mono is installed on the host but the artifact is missing/broken,
# warn loudly when stale or teamConfigSourceOk=false, and treat hosts without
# lgtm-mono (devbox/macOS) as not lgtm-bound.
#
# Run: bash users/dev/test-monitor-pr-lgtm-config.sh
set -o errexit -o nounset -o pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$repo_root"

SCRIPT="assets/opencode/skills/shepherding-pull-requests/monitor-pr.py"
[ -f "$SCRIPT" ] || { echo "FAIL: $SCRIPT not found"; exit 1; }

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

cat > "$tmp/drive.py" <<'PY'
import contextlib
from datetime import datetime, timezone
import importlib.util
import io
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys

spec = importlib.util.spec_from_file_location("monitor_pr", sys.argv[1])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)

tmp = Path(sys.argv[2])
NOW = datetime(2026, 12, 6, 2, 0, 0, tzinfo=timezone.utc)

def check(name, got, want):
    print(f"{name}={'PASS' if got == want else f'FAIL(got={got!r} want={want!r})'}")

def make_scope(**overrides):
    base = {
        "version": 1,
        "generatedAt": "2026-12-06T01:30:00.000Z",
        "staleAfter": "2026-12-06T02:45:00.000Z",
        "ceilingSha256": "a" * 64,
        "teamConfigCommit": "b" * 40,
        "teamConfigSourceOk": True,
        "reviewers": ["johnnymo87", "Krosantos", "jamesvec"],
        "onRequestAuthors": ["author-r", "Krosantos"],
        "ownedRepos": ["acme/allow", "acme/humans", "acme/kds"],
        "requestOrgs": ["acme", "globex"],
        "repos": {
            "acme/allow": {
                "state": "active",
                "approve": "allowed",
                "onRequestOnly": False,
                "paths": None,
                "allAuthorsPaths": [],
                "excludeAuthors": ["excluded-user"],
                "sweep": {
                    "mode": "allowlist",
                    "admits": ["author-p", "johnnymo87", "jamesvec"],
                },
            },
            "acme/humans": {
                "state": "active",
                "approve": "allowed",
                "onRequestOnly": False,
                "paths": None,
                "allAuthorsPaths": [],
                "excludeAuthors": ["excluded-human"],
                "sweep": {
                    "mode": "allHumans",
                    "admits": ["dependabot[bot]"],
                },
            },
            "acme/all-open": {
                "state": "active",
                "approve": "allowed",
                "onRequestOnly": False,
                "paths": None,
                "allAuthorsPaths": [],
                "excludeAuthors": [],
                "sweep": {"mode": "all", "admits": []},
            },
            "acme/all-with-excl": {
                "state": "active",
                "approve": "allowed",
                "onRequestOnly": False,
                "paths": None,
                "allAuthorsPaths": [],
                "excludeAuthors": ["blocked"],
                "sweep": {"mode": "all", "admits": []},
            },
            "acme/kds": {
                "state": "active",
                "approve": "allowed",
                "onRequestOnly": True,
                "paths": None,
                "allAuthorsPaths": [],
                "excludeAuthors": ["excluded-kds"],
                "sweep": {"mode": "none", "admits": []},
            },
            "acme/comment-only": {
                "state": "active",
                "approve": "comment-only",
                "onRequestOnly": False,
                "paths": None,
                "allAuthorsPaths": [],
                "excludeAuthors": [],
                "sweep": {"mode": "allowlist", "admits": ["author-p"]},
            },
            "acme/paused-team": {
                "state": "paused",
                "pauseCause": "team",
                "approve": "comment-only",
                "onRequestOnly": False,
                "paths": None,
                "allAuthorsPaths": [],
                "excludeAuthors": [],
                "sweep": {"mode": "none", "admits": []},
            },
            "acme/paused-missing": {
                "state": "paused",
                "pauseCause": "team-file-missing",
                "approve": "comment-only",
                "onRequestOnly": False,
                "paths": None,
                "allAuthorsPaths": [],
                "excludeAuthors": [],
                "sweep": {"mode": "none", "admits": []},
            },
            "acme/paused-invalid": {
                "state": "paused",
                "pauseCause": "team-file-invalid",
                "approve": "comment-only",
                "onRequestOnly": False,
                "paths": None,
                "allAuthorsPaths": [],
                "excludeAuthors": [],
                "sweep": {"mode": "none", "admits": []},
            },
            "acme/paused-source-unavail": {
                "state": "paused",
                "pauseCause": "source-unavailable",
                "approve": "comment-only",
                "onRequestOnly": False,
                "paths": None,
                "allAuthorsPaths": [],
                "excludeAuthors": [],
                "sweep": {"mode": "none", "admits": []},
            },
            "acme/kds-source-unavail": {
                "state": "paused",
                "pauseCause": "source-unavailable",
                "approve": "comment-only",
                "onRequestOnly": True,
                "paths": None,
                "allAuthorsPaths": [],
                "excludeAuthors": [],
                "sweep": {"mode": "none", "admits": []},
            },
        },
    }
    base.update(overrides)
    return base

# Isolate from host paths and env override.
os.environ.pop("LGTM_MONO_EFFECTIVE_SCOPE_FILE", None)
os.environ.pop("LGTM_MONO_SERVICE_DIR", None)
mono_dir = tmp / "mono"
mono_dir.mkdir()
scope_file = mono_dir / "effective-review-scope.json"
scope_file.write_text(json.dumps(make_scope()), encoding="utf-8")
mod.LGTM_EFFECTIVE_SCOPE_PATH = scope_file
mod.LGTM_EFFECTIVE_SCOPE_LAST_GOOD_PATH = tmp / "shepherd" / "effective-review-scope-last-good.json"
mod.LGTM_MONO_SERVICE_DIR = tmp / "no-service-dir"

d = lambda o, r, a=None, pool_engaged=False: mod.detect_lgtm_bound(
    o, r, a, pool_engaged=pool_engaged, now=NOW
)

# --- allowlist mode -------------------------------------------------------
check("allowlist-admitted", d("acme", "allow", "author-p"), True)
check("allowlist-case-insensitive-repo-and-login", d("ACME", "ALLOW", "Author-P"), True)
check("allowlist-reviewer-admitted", d("acme", "allow", "johnnymo87"), True)
check("allowlist-stranger-rejected", d("acme", "allow", "stranger"), False)
check("allowlist-excluded-author", d("acme", "allow", "excluded-user"), False)
check("allowlist-none-author", d("acme", "allow", None), False)

# --- allHumans mode -------------------------------------------------------
check("allhumans-stranger-human", d("acme", "humans", "stranger"), True)
check("allhumans-excludes-bot-suffix", d("acme", "humans", "renovate[bot]"), False)
check("allhumans-excludes-bare-bot", d("acme", "humans", "renovate"), False)
check("allhumans-excludes-app-bot", d("acme", "humans", "app/renovate"), False)
check("allhumans-explicitly-admitted-bot", d("acme", "humans", "dependabot[bot]"), True)
check("allhumans-explicitly-admitted-app-bot", d("acme", "humans", "app/dependabot"), True)
check("allhumans-excluded-human", d("acme", "humans", "excluded-human"), False)
check("allhumans-on-request-author-swept-without-request", d("acme", "humans", "author-r"), True)

# --- all mode -------------------------------------------------------------
check("all-mode-any-author", d("acme", "all-open", "stranger"), True)
check("all-mode-none-author-no-excl", d("acme", "all-open", None), True)
check("all-mode-none-author-with-excl", d("acme", "all-with-excl", None), False)
check("all-mode-excluded-author", d("acme", "all-with-excl", "blocked"), False)

# --- comment-only & paused states (shepherdFetch.ts parity) ---------------
check("comment-only-not-bound", d("acme", "comment-only", "author-p"), False)
check("comment-only-not-bound-even-engaged", d("acme", "comment-only", "author-r", pool_engaged=True), False)
check("paused-team-not-bound", d("acme", "paused-team", "author-p"), False)
check("paused-missing-not-bound", d("acme", "paused-missing", "author-p"), False)
check("paused-invalid-fail-closed", d("acme", "paused-invalid", "author-p"), True)
check("paused-source-unavail-fail-closed", d("acme", "paused-source-unavail", "author-p"), True)
check("onrequestonly-source-unavail-not-bound-unengaged", d("acme", "kds-source-unavail", "author-p"), False)

# --- onRequestOnly repos & onRequestAuthors -------------------------------
check("onrequestonly-unengaged", d("acme", "kds", "johnnymo87", pool_engaged=False), False)
check("onrequestonly-engaged-reviewer", d("acme", "kds", "johnnymo87", pool_engaged=True), True)
check("onrequestonly-engaged-onrequest-author", d("acme", "kds", "author-r", pool_engaged=True), True)
check("onrequestonly-engaged-stranger", d("acme", "kds", "stranger", pool_engaged=True), False)
check("onrequestonly-engaged-excluded", d("acme", "kds", "excluded-kds", pool_engaged=True), False)
check("onrequest-author-unengaged", d("acme", "allow", "author-r", pool_engaged=False), False)
check("onrequest-author-engaged", d("acme", "allow", "author-r", pool_engaged=True), True)
check("onrequest-pool-member-krosantos-unengaged", d("acme", "allow", "Krosantos", pool_engaged=False), False)
check("onrequest-pool-member-krosantos-engaged", d("acme", "allow", "Krosantos", pool_engaged=True), True)
check("stranger-not-admitted-by-engagement", d("acme", "allow", "stranger", pool_engaged=True), False)

# --- unlisted / out-of-ceiling requestOrgs repos --------------------------
check("unlisted-repo-not-bound", d("acme", "out-of-ceiling", "johnnymo87"), False)
check("unlisted-repo-not-bound-even-engaged", d("acme", "out-of-ceiling", "johnnymo87", pool_engaged=True), False)
check("personal-repo-not-bound", d("personal", "repo", "johnnymo87"), False)

# --- pool_reviewer_engaged & lgtm_bound_for_pr wiring ---------------------
e = mod.pool_reviewer_engaged
pool_pr = lambda requested, reviewed: {
    "reviewRequests": [{"login": r} for r in requested],
    "latestReviews": [{"author": {"login": r}} for r in reviewed],
}
check("engaged-nothing", e(pool_pr([], []), {"johnnymo87"}), False)
check("engaged-case-insensitive-request", e(pool_pr(["Johnnymo87"], []), {"johnnymo87"}, "johnnymo87"), True)
check("engaged-other-pool-requested-ignored", e(pool_pr(["Krosantos"], []), {"johnnymo87", "Krosantos"}, "johnnymo87"), False)
check("engaged-other-pool-reviewed-counts", e(pool_pr([], ["krosantos"]), {"johnnymo87", "Krosantos"}, "johnnymo87"), True)
check("engaged-team-request-ignored", e({"reviewRequests": [{"name": "team"}], "latestReviews": []}, {"johnnymo87"}), False)
check("reviewer-pool-extracted", mod.lgtm_reviewer_pool(now=NOW), {"johnnymo87", "Krosantos", "jamesvec"})

calls = []
def fake_daemon(cmd):
    calls.append(cmd)
    return "johnnymo87\n"
real_run_cmd, mod.run_cmd = mod.run_cmd, fake_daemon
pr_of = lambda author, requested, reviewed: {
    "author": {"login": author},
    "reviewRequests": [{"login": r} for r in requested],
    "latestReviews": [{"author": {"login": r}} for r in reviewed],
}
b = lambda r, pr: mod.lgtm_bound_for_pr("acme", r, pr, now=NOW)
check("wiring-on-request-no-request", b("allow", pr_of("author-r", [], [])), False)
check("wiring-on-request-daemon-requested", b("allow", pr_of("author-r", ["johnnymo87"], [])), True)
check("wiring-on-request-other-member-requested", b("allow", pr_of("author-r", ["Krosantos"], [])), False)
check("wiring-on-request-other-member-reviewed", b("allow", pr_of("author-r", [], ["Krosantos"])), True)
# When PR author IS daemon_login, GitHub forbids requesting daemon_login;
# lgtm-mono counts a request to any pool member (e.g. onRequestOnly kds).
check("wiring-daemon-authored-onrequestonly-other-pool-requested",
      b("kds", pr_of("johnnymo87", ["Krosantos"], [])), True)
check("wiring-daemon-authored-onrequestonly-no-request",
      b("kds", pr_of("johnnymo87", [], [])), False)
calls.clear()
check("wiring-ordinary-author-bound", b("allow", pr_of("author-p", [], [])), True)
check("wiring-ordinary-author-skips-daemon-lookup", calls, [])
calls.clear()
check("wiring-stranger-skips-daemon-lookup", b("allow", pr_of("stranger", [], [])), False)
check("wiring-stranger-no-gh-call", calls, [])
mod.run_cmd = real_run_cmd

# --- get_pr_info still fetches reviewRequests & latestReviews -------------
requested_fields = []
def fake_run_cmd(cmd):
    requested_fields.append(cmd[cmd.index("--json") + 1])
    return '{"number":1}'
real_run_cmd, mod.run_cmd = mod.run_cmd, fake_run_cmd
mod.get_pr_info(1)
mod.run_cmd = real_run_cmd
fields = requested_fields[0].split(",")
check("pr-info-fetches-review-requests", "reviewRequests" in fields, True)
check("pr-info-fetches-latest-reviews", "latestReviews" in fields, True)

# --- Stale artifact warns loudly on stderr AND keeps evaluating scope -----
stale_file = tmp / "stale-scope.json"
stale_file.write_text(json.dumps(make_scope(staleAfter="2026-12-06T01:45:00.000Z")), encoding="utf-8")
mod.LGTM_EFFECTIVE_SCOPE_PATH = stale_file
err_buf = io.StringIO()
with contextlib.redirect_stderr(err_buf):
    stale_res = d("acme", "allow", "author-p")
check("stale-preserves-bound-verdict", stale_res, True)
check("stale-warns-loudly-on-stderr", "stale" in err_buf.getvalue().lower(), True)

# --- teamConfigSourceOk=false: uses shepherd last-good cache if valid -----
unavail_doc = make_scope(
    teamConfigSourceOk=False,
    teamConfigSourceError="git fetch failed",
    repos={
        "acme/allow": {
            "state": "paused",
            "pauseCause": "source-unavailable",
            "approve": "comment-only",
            "onRequestOnly": False,
            "paths": None,
            "allAuthorsPaths": [],
            "excludeAuthors": [],
            "sweep": {"mode": "none", "admits": []},
        }
    },
)
unavail_file = tmp / "unavail-scope.json"
unavail_file.write_text(json.dumps(unavail_doc), encoding="utf-8")
mod.LGTM_EFFECTIVE_SCOPE_PATH = unavail_file
# Without last-good cache: fails closed (True) and warns loudly
err_buf = io.StringIO()
with contextlib.redirect_stderr(err_buf):
    unavail_no_cache = d("acme", "allow", "stranger")
check("source-unavail-no-cache-fail-closed", unavail_no_cache, True)
check("source-unavail-no-cache-warns", "teamConfigSourceOk=false" in err_buf.getvalue(), True)

# With valid last-good cache (in shepherd's EffectiveLastGoodCache wrapper):
# uses cached policy (stranger -> False, author-p -> True) and warns.
last_good_dir = tmp / "shepherd"
last_good_dir.mkdir(exist_ok=True)
last_good_file = last_good_dir / "effective-review-scope-last-good.json"
def wrap_last_good(art):
    return {
        "version": 1,
        "savedAt": "2026-12-06T01:35:00.000Z",
        "deployedSha12": "0123456789ab",
        "artifact": art,
    }
last_good_file.write_text(json.dumps(wrap_last_good(make_scope())), encoding="utf-8")
mod.LGTM_EFFECTIVE_SCOPE_LAST_GOOD_PATH = last_good_file
err_buf = io.StringIO()
with contextlib.redirect_stderr(err_buf):
    lg_stranger = d("acme", "allow", "stranger")
    lg_admitted = d("acme", "allow", "author-p")
check("source-unavail-uses-last-good-stranger", lg_stranger, False)
check("source-unavail-uses-last-good-admitted", lg_admitted, True)
check("source-unavail-uses-last-good-warns", "last-good cache" in err_buf.getvalue(), True)

# Last-good cache with mismatched ceilingSha256 is ignored with a warning
# (falls back to degraded artifact -> fail-closed True).
last_good_file.write_text(
    json.dumps(wrap_last_good(make_scope(ceilingSha256="c" * 64))), encoding="utf-8"
)
err_buf = io.StringIO()
with contextlib.redirect_stderr(err_buf):
    lg_mismatch = d("acme", "allow", "stranger")
check("source-unavail-mismatched-ceiling-ignores-cache", lg_mismatch, True)
check("source-unavail-mismatched-ceiling-warns", "ceilingSha256" in err_buf.getvalue(), True)

# Corrupt last-good cache warns loudly instead of failing silently.
last_good_file.write_text("{corrupt", encoding="utf-8")
err_buf = io.StringIO()
with contextlib.redirect_stderr(err_buf):
    lg_corrupt = d("acme", "allow", "stranger")
check("source-unavail-corrupt-cache-fail-closed", lg_corrupt, True)
check("source-unavail-corrupt-cache-warns", "unusable" in err_buf.getvalue(), True)

# --- Fail-loud when lgtm-mono IS expected but artifact is missing/broken --
missing_mono_dir = tmp / "expected-mono"
missing_mono_dir.mkdir()
mod.LGTM_EFFECTIVE_SCOPE_PATH = missing_mono_dir / "effective-review-scope.json"
raised_missing = False
try:
    d("acme", "allow", "author-p")
except mod.LgtmScopeError:
    raised_missing = True
check("fail-loud-when-expected-but-missing", raised_missing, True)

# Expected solely because LGTM_MONO_SERVICE_DIR exists (parent of scope absent)
svc_dir = tmp / "svc-only"
svc_dir.mkdir()
mod.LGTM_EFFECTIVE_SCOPE_PATH = tmp / "no-mono-dir" / "effective-review-scope.json"
mod.LGTM_MONO_SERVICE_DIR = svc_dir
raised_svc_only = False
try:
    d("acme", "allow", "author-p")
except mod.LgtmScopeError:
    raised_svc_only = True
check("fail-loud-when-service-dir-only", raised_svc_only, True)
mod.LGTM_MONO_SERVICE_DIR = tmp / "no-service-dir"

bad_json = tmp / "bad.json"
bad_json.write_text("{not valid json", encoding="utf-8")
mod.LGTM_EFFECTIVE_SCOPE_PATH = bad_json
raised_bad_json = False
try:
    d("acme", "allow", "author-p")
except mod.LgtmScopeError:
    raised_bad_json = True
check("fail-loud-on-malformed-json", raised_bad_json, True)

bad_utf8 = tmp / "bad-utf8.json"
bad_utf8.write_bytes(b"\xff\xfe\xfd")
mod.LGTM_EFFECTIVE_SCOPE_PATH = bad_utf8
raised_bad_utf8 = False
try:
    d("acme", "allow", "author-p")
except mod.LgtmScopeError:
    raised_bad_utf8 = True
check("fail-loud-on-invalid-utf8", raised_bad_utf8, True)

bad_ver = tmp / "v2.json"
bad_ver.write_text(json.dumps(make_scope(version=2)), encoding="utf-8")
mod.LGTM_EFFECTIVE_SCOPE_PATH = bad_ver
raised_bad_ver = False
try:
    d("acme", "allow", "author-p")
except mod.LgtmScopeError:
    raised_bad_ver = True
check("fail-loud-on-unsupported-version", raised_bad_ver, True)

# --- Host without lgtm-mono (devbox/macOS): returns False cleanly ---------
mod.LGTM_EFFECTIVE_SCOPE_PATH = tmp / "no-such-host" / "mono" / "effective-review-scope.json"
mod.LGTM_MONO_SERVICE_DIR = tmp / "no-such-host" / "lgtm-mono-service"
check("host-without-lgtm-mono-not-bound", d("acme", "allow", "author-p"), False)
check("host-without-lgtm-mono-empty-pool", mod.lgtm_reviewer_pool(now=NOW), set())

# --- CLI end-to-end: missing file via env override exits 2 under auto, ----
# --- warns and proceeds under --lgtm-bound no. ----------------------------
stub_bin = tmp / "bin"
stub_bin.mkdir()
stub_gh = stub_bin / "gh"
bash_bin = shutil.which("bash") or "/bin/sh"
stub_gh.write_text(f"""#!{bash_bin}
case "$*" in
  *"pr view"*) echo '{{"number":1,"url":"https://github.com/acme/allow/pull/1","state":"OPEN","baseRefName":"main","headRefName":"topic","author":{{"login":"author-p"}},"reviewRequests":[],"latestReviews":[]}}' ;;
  *"pr checks"*) echo '[{{"name":"build","state":"SUCCESS","bucket":"pass"}}]' ;;
  *graphql*) echo '{{"data":{{"repository":{{"pullRequest":{{"reviewThreads":{{"pageInfo":{{"hasNextPage":false,"endCursor":null}},"nodes":[]}}}}}}}}}}' ;;
  *) echo '[]' ;;
esac
""", encoding="utf-8")
stub_gh.chmod(0o755)
env = os.environ.copy()
env["PATH"] = f"{stub_bin}:{env.get('PATH', '')}"
env["LGTM_MONO_EFFECTIVE_SCOPE_FILE"] = str(tmp / "does-not-exist.json")
res_auto = subprocess.run(
    [sys.executable, sys.argv[1], "--once", "1"],
    env=env, capture_output=True, text=True,
)
check("cli-missing-scope-auto-exits-2", res_auto.returncode, 2)
check("cli-missing-scope-auto-stderr-mentions-missing", "missing" in res_auto.stderr.lower(), True)

res_override = subprocess.run(
    [sys.executable, sys.argv[1], "--once", "--lgtm-bound", "no", "1"],
    env=env, capture_output=True, text=True,
)
check("cli-missing-scope-override-proceeds", res_override.returncode, 0)
check("cli-missing-scope-override-warns-stderr", "WARNING:" in res_override.stderr, True)
PY

out=$(python3 "$tmp/drive.py" "$SCRIPT" "$tmp")
echo "$out"

fail=0
while read -r line; do
  case "$line" in
    *=PASS) ;;
    *) echo "FAIL: $line" >&2; fail=1 ;;
  esac
done <<<"$out"

# Vacuity guard: ensure the driver actually produced all assertions.
count=$(grep -c '=' <<<"$out" || true)
if [ "$count" -lt 78 ]; then
  echo "FAIL: expected >=78 assertions, got $count (driver did not run?)" >&2
  fail=1
fi

# --- Live drift check against ~/.local/state/lgtm/mono/effective-review-scope.json
# when present on this host (cloudbox; absent in nix sandbox / devbox / macOS).
real="$HOME/.local/state/lgtm/mono/effective-review-scope.json"
if [ -f "$real" ]; then
  if ! python3 - "$SCRIPT" "$real" <<'PY'
import importlib.util, json, sys
from datetime import datetime, timezone
from pathlib import Path

spec = importlib.util.spec_from_file_location("monitor_pr", sys.argv[1])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
mod.LGTM_EFFECTIVE_SCOPE_PATH = Path(sys.argv[2])

raw = json.loads(Path(sys.argv[2]).read_text(encoding="utf-8"))
scope = mod._validate_effective_scope(raw, sys.argv[2])
checked = 0
for repo_key, policy in raw["repos"].items():
    owner, _, repo = repo_key.partition("/")
    if policy["state"] == "active" and policy["approve"] == "allowed" and not policy["onRequestOnly"]:
        if policy["sweep"]["admits"]:
            admitted = policy["sweep"]["admits"][0]
            got = mod._evaluate_scope(scope, owner, repo, admitted, pool_engaged=False)
            if not got:
                print(f"FAIL: live scope {repo_key} did not bind admitted author {admitted}")
                sys.exit(1)
            checked += 1
if checked == 0:
    print("FAIL: live effective-review-scope.json had 0 active sweepable repos")
    sys.exit(1)
print(f"OK: live effective-review-scope.json validated ({len(raw['repos'])} repos, {checked} active sweep checks)")
PY
  then
    fail=1
  fi
fi

if [ "$fail" -ne 0 ]; then
  echo "FAIL: monitor-pr.py effective-review-scope assertions failed" >&2
  exit 1
fi

echo "OK: $count effective-review-scope assertions passed"
