#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHECKER="$SCRIPT_DIR/check-sops-encrypted.py"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

pass() { echo "PASS: $1"; }
fail() { echo "FAIL: $1" >&2; exit 1; }

# 1. Valid sops file passes
cat > "$TMP/valid.yaml" <<'EOF'
api_key: ENC[AES256_GCM,data:abc123==,iv:xyz==,tag:123==,type:str]
nested:
    token: ENC[AES256_GCM,data:def456==,iv:uvw==,tag:456==,type:str]
sops:
    mac: ENC[AES256_GCM,data:macdata==,iv:iv==,tag:tag==,type:str]
    version: 3.12.1
EOF
python3 "$CHECKER" "$TMP/valid.yaml" >/dev/null || fail "valid sops file rejected"
pass "valid sops file accepted"

# 2. Completely unencrypted file fails
cat > "$TMP/plaintext.yaml" <<'EOF'
api_key: super-secret-value
EOF
if python3 "$CHECKER" "$TMP/plaintext.yaml" 2>/dev/null; then
  fail "plaintext file was not rejected"
fi
pass "plaintext file rejected"

# 3. Partially unencrypted file fails
cat > "$TMP/mixed.yaml" <<'EOF'
api_key: ENC[AES256_GCM,data:abc123==,iv:xyz==,tag:123==,type:str]
leaked_key: oops-not-encrypted
sops:
    mac: ENC[AES256_GCM,data:macdata==,iv:iv==,tag:tag==,type:str]
    version: 3.12.1
EOF
if python3 "$CHECKER" "$TMP/mixed.yaml" 2>/dev/null; then
  fail "mixed plaintext+sops file was not rejected"
fi
pass "mixed plaintext+sops file rejected"

# 4. Multiline indented plaintext / PEM block fails
cat > "$TMP/multiline.yaml" <<'EOF'
github_ssh_key:
    -----BEGIN OPENSSH PRIVATE KEY-----
    plaintext-body
sops:
    mac: ENC[AES256_GCM,data:macdata==,iv:iv==,tag:tag==,type:str]
    version: 3.12.1
EOF
if python3 "$CHECKER" "$TMP/multiline.yaml" 2>/dev/null; then
  fail "multiline indented plaintext was not rejected"
fi
pass "multiline indented plaintext rejected"

# 5. Fake ENC[plaintext] fails
cat > "$TMP/fake_enc.yaml" <<'EOF'
api_key: ENC[plaintext]
sops:
    mac: ENC[AES256_GCM,data:macdata==,iv:iv==,tag:tag==,type:str]
    version: 3.12.1
EOF
if python3 "$CHECKER" "$TMP/fake_enc.yaml" 2>/dev/null; then
  fail "fake ENC[plaintext] was not rejected"
fi
pass "fake ENC[plaintext] rejected"

# 6. Plaintext comment outside sops block fails
cat > "$TMP/comment.yaml" <<'EOF'
# pasted secret comment
api_key: ENC[AES256_GCM,data:abc123==,iv:xyz==,tag:123==,type:str]
sops:
    mac: ENC[AES256_GCM,data:macdata==,iv:iv==,tag:tag==,type:str]
    version: 3.12.1
EOF
if python3 "$CHECKER" "$TMP/comment.yaml" 2>/dev/null; then
  fail "unencrypted comment was not rejected"
fi
pass "unencrypted comment rejected"

# 7. Missing sops.mac fails
cat > "$TMP/nomac.yaml" <<'EOF'
api_key: ENC[AES256_GCM,data:abc123==,iv:xyz==,tag:123==,type:str]
sops:
    version: 3.12.1
EOF
if python3 "$CHECKER" "$TMP/nomac.yaml" 2>/dev/null; then
  fail "file missing sops.mac was not rejected"
fi
pass "missing sops.mac rejected"

# 8. --forbid rejects secret YAML files and .sops.yaml in a public repo
mkdir -p "$TMP/pubrepo/secrets"
cp "$TMP/valid.yaml" "$TMP/pubrepo/secrets/leaked.yaml"
if (cd "$TMP/pubrepo" && python3 "$CHECKER" --forbid 2>/dev/null); then
  fail "--forbid did not reject secrets/*.yaml"
fi
rm -f "$TMP/pubrepo/secrets/leaked.yaml"
echo "keys: []" > "$TMP/pubrepo/secrets/.sops.yaml"
if (cd "$TMP/pubrepo" && python3 "$CHECKER" --forbid 2>/dev/null); then
  fail "--forbid did not reject secrets/.sops.yaml"
fi
pass "--forbid rejects secrets/*.yaml and secrets/.sops.yaml"

# 9. Public workstation repo contains no secret YAML files
(cd "$SCRIPT_DIR/.." && python3 "$CHECKER" --forbid >/dev/null) || fail "public workstation repo contains secret YAML files"
pass "public workstation repo has no secret YAML files"
