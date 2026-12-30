#!/usr/bin/env bash
# Behaviour of cfp-prefetch against a stubbed `nix` (no network, no store):
# what it does with a source tree that is not seeded when this host has no
# GitHub credential.
#
#   - default: it fails loudly (a host that can seed must not stay unseeded);
#   - --trees-seeded-remotely (gamebox, which is seeded by weekly-reboot): it
#     warns and exits 0, but ONLY for trees -- a release asset still fails;
#   - an already-valid tree is pinned and skipped in either mode.
#
# Run by flake check `cfp-prefetch-tests` with CFP_PREFETCH_BIN set to the
# built script. Hermetic: no token, no network, a throwaway HOME.
set -o errexit -o nounset -o pipefail

BIN="${CFP_PREFETCH_BIN:?CFP_PREFETCH_BIN must point at the built cfp-prefetch}"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

mkdir -p "$tmp/bin" "$tmp/home" "$tmp/state"

# Stub nix: answers the three evals cfp-prefetch makes, and path-info from
# $STUB_VALID ("1" = every path is already valid).
# (Shebang is bash's own path: a build sandbox has no /usr/bin/env.)
{ echo "#!$BASH"; cat <<'STUB'
case "$*" in
  *"--apply"*) echo true ;;
  *privateSources) cat "$STUB_ASSETS" ;;
  *privateTrees) cat "$STUB_TREES" ;;
  "path-info "*) [ "${STUB_VALID:-0}" = 1 ] ;;
  *) echo "stub nix: unexpected: $*" >&2; exit 99 ;;
esac
STUB
} > "$tmp/bin/nix"
# Stub nix-store --add-root LINK --realise PATH: make the link the real one would.
{ echo "#!$BASH"; echo 'ln -sfn "$4" "$2"'; } > "$tmp/bin/nix-store"
chmod +x "$tmp/bin/nix" "$tmp/bin/nix-store"

echo '[]' > "$tmp/no-assets.json"
cat > "$tmp/assets.json" <<'JSON'
[{"name":"cfp-shaper-0.0.0-linux-x64","url":"repos/o/r/releases/assets/1","outputHash":"sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=","storePath":"/nix/store/00000000000000000000000000000000-cfp-shaper-0.0.0-linux-x64"}]
JSON
cat > "$tmp/trees.json" <<'JSON'
[{"name":"teamclaude-src-0123","owner":"o","repo":"r","rev":"0123","outputHash":"sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=","storePath":"/nix/store/11111111111111111111111111111111-source"}]
JSON

fails=0
pass() { echo "PASS: $*"; }
fail() { echo "FAIL: $*" >&2; fails=$((fails + 1)); }

# run <assets-file> <valid 0|1> [flags...]  -> sets rc, out (stdout+stderr)
run() {
  local assets="$1" valid="$2"; shift 2
  set +e
  out="$(env -i PATH="$tmp/bin:$PATH" HOME="$tmp/home" XDG_STATE_HOME="$tmp/state" \
    STUB_ASSETS="$assets" STUB_TREES="$tmp/trees.json" STUB_VALID="$valid" \
    ${TOKEN:+GH_TOKEN="$TOKEN"} \
    "$BIN" --flake /stub "$@" 2>&1)"
  rc=$?
  set -e
}

# A credential-less sandbox: make sure the sandbox really has none, or the
# cases below would pass for the wrong reason.
if [ -r /run/secrets/github_api_token ]; then
  echo "SKIP: /run/secrets/github_api_token exists here; the no-credential cases are meaningless" >&2
  exit 1
fi

run "$tmp/no-assets.json" 0
if [ "$rc" -ne 0 ] && grep -q 'no GitHub token' <<<"$out"; then
  pass "unseeded tree, no credential, no flag: fails loudly"
else fail "expected a loud failure (rc=$rc): $out"; fi

run "$tmp/no-assets.json" 0 --trees-seeded-remotely
if [ "$rc" -eq 0 ] && grep -q 'WARNING: source tree teamclaude-src-0123 is not seeded' <<<"$out"; then
  pass "unseeded tree, no credential, --trees-seeded-remotely: warns, exits 0"
else fail "expected a warning and rc 0 (rc=$rc): $out"; fi

run "$tmp/assets.json" 0 --trees-seeded-remotely
if [ "$rc" -ne 0 ] && grep -q 'no GitHub token' <<<"$out"; then
  pass "unseeded RELEASE ASSET, no credential, --trees-seeded-remotely: still fails loudly"
else fail "an asset must still fail with the flag (rc=$rc): $out"; fi

run "$tmp/assets.json" 1 --trees-seeded-remotely
if [ "$rc" -eq 0 ] && grep -q 'already seeded: /nix/store/11111111111111111111111111111111-source' <<<"$out" \
   && [ -L "$tmp/state/cfp-prefetch/teamclaude-src-0123" ]; then
  pass "already-seeded asset and tree: skipped and pinned"
else fail "expected skip and a GC root (rc=$rc): $out"; fi

# A token that does not work (here: no network) must not fail a host that is
# seeded from another one, and must still fail every other host.
TOKEN=expired run "$tmp/no-assets.json" 0 --trees-seeded-remotely
if [ "$rc" -eq 0 ] && grep -q 'download of teamclaude-src-0123 failed' <<<"$out" \
   && grep -q 'WARNING: source tree teamclaude-src-0123 is not seeded' <<<"$out"; then
  pass "unfetchable tree, bad token, --trees-seeded-remotely: warns, exits 0"
else fail "expected a failed download, a warning and rc 0 (rc=$rc): $out"; fi

TOKEN=expired run "$tmp/no-assets.json" 0
if [ "$rc" -ne 0 ] && grep -q 'download of teamclaude-src-0123 failed' <<<"$out"; then
  pass "unfetchable tree, bad token, no flag: fails loudly"
else fail "expected a loud failure (rc=$rc): $out"; fi

if [ "$fails" -ne 0 ]; then
  echo "$fails cfp-prefetch case(s) failed" >&2
  exit 1
fi
echo "ALL PASS (cfp-prefetch: 6 cases)"
