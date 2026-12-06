#!/usr/bin/env python3
"""Verify that every secrets/*.yaml file is SOPS-encrypted with no plaintext values.

Stdlib-only (no PyYAML dependency). Fails non-zero if any target file:
  - lacks a top-level `sops:` block with `mac: ENC[AES256_GCM,data:...]` and `version:`
  - contains any non-empty scalar value, indented continuation line, block scalar,
    or unencrypted `#` comment outside the `sops:` metadata block that does not
    begin with `ENC[AES256_GCM,data:`.
"""

from __future__ import annotations

import pathlib
import re
import sys

KEY_VALUE_RE = re.compile(r"^([ \t]*)([^#:\s][^:]*?):(.*)$")
LIST_ITEM_RE = re.compile(r"^([ \t]*)-\s+(.*)$")
ENC_PREFIX = "ENC[AES256_GCM,data:"


def is_encrypted_scalar(val: str) -> bool:
    unquoted = val
    if len(unquoted) >= 2 and unquoted[0] == unquoted[-1] and unquoted[0] in ("'", '"'):
        unquoted = unquoted[1:-1]
    return unquoted.startswith(ENC_PREFIX)


def check_file(path: pathlib.Path) -> list[str]:
    errors: list[str] = []
    try:
        lines = path.read_text(encoding="utf-8").splitlines()
    except OSError as exc:
        return [f"{path}: cannot read: {exc}"]

    in_sops_block = False
    has_sops = False
    has_mac = False
    has_version = False
    in_block_scalar_indent: int | None = None

    for lineno, raw in enumerate(lines, start=1):
        stripped = raw.strip()
        if not stripped or stripped in ("---", "..."):
            continue

        indent = len(raw) - len(raw.lstrip(" \t"))

        # Track YAML block scalars inside `sops:` metadata (e.g. age encrypted_key)
        if in_block_scalar_indent is not None:
            if indent > in_block_scalar_indent:
                continue
            in_block_scalar_indent = None

        if indent == 0:
            if stripped == "sops:":
                in_sops_block = True
                has_sops = True
                continue
            in_sops_block = False

        if in_sops_block:
            if stripped.startswith("#"):
                continue
            if stripped.startswith("mac:") and ENC_PREFIX in stripped:
                has_mac = True
            elif stripped.startswith("version:"):
                has_version = True
            elif stripped.endswith(("|", "|-", "|+", ">", ">-", ">+")):
                in_block_scalar_indent = indent
            continue

        # Outside the `sops:` block:
        if stripped.startswith("#"):
            if not stripped.startswith("#ENC["):
                errors.append(f"{path}:{lineno}: unencrypted comment outside sops block")
            continue

        m_list = LIST_ITEM_RE.match(raw)
        if m_list:
            val = m_list.group(2).strip()
            if val and not is_encrypted_scalar(val) and not KEY_VALUE_RE.match(val):
                errors.append(
                    f"{path}:{lineno}: unencrypted list item outside sops block"
                )
            continue

        m_kv = KEY_VALUE_RE.match(raw)
        if not m_kv:
            # Reject any bare/indented non-key line (e.g. multiline plaintext or PEM block)
            errors.append(f"{path}:{lineno}: unencrypted non-key line outside sops block")
            continue

        val = m_kv.group(3).strip()
        if not val:
            # Nested mapping header (e.g. `foo:`) — children will be checked
            continue
        if val.startswith("#"):
            if not val.startswith("#ENC["):
                errors.append(f"{path}:{lineno}: unencrypted inline comment outside sops block")
            continue
        if val in ("|", "|-", "|+", ">", ">-", ">+"):
            errors.append(f"{path}:{lineno}: block scalar outside sops block is not encrypted")
            continue
        if val in ("{}", "[]", "null", "~"):
            continue
        if not is_encrypted_scalar(val):
            errors.append(
                f"{path}:{lineno}: key '{m_kv.group(2).strip()}' has unencrypted value"
            )

    if not has_sops:
        errors.append(f"{path}: missing top-level 'sops:' metadata block")
    elif not has_mac:
        errors.append(f"{path}: missing 'sops.mac' {ENC_PREFIX}...] signature")
    if has_sops and not has_version:
        errors.append(f"{path}: missing 'sops.version' metadata field")

    return errors


def discover_files(root: pathlib.Path) -> list[pathlib.Path]:
    found: set[pathlib.Path] = set()
    secrets_dir = root / "secrets"
    if secrets_dir.is_dir():
        for ext in ("*.yaml", "*.yml"):
            for p in secrets_dir.rglob(ext):
                if p.name not in (".sops.yaml", ".sops.yml"):
                    found.add(p)
    for p in root.rglob("*.sops.yaml"):
        if ".git" not in p.parts and p.name != ".sops.yaml":
            found.add(p)
    for p in root.rglob("*.sops.yml"):
        if ".git" not in p.parts and p.name != ".sops.yml":
            found.add(p)
    return sorted(found)


def discover_forbidden_files(root: pathlib.Path) -> list[pathlib.Path]:
    """Find any file under secrets/ other than README.md, plus any *.sops.y{a,}ml."""
    found: set[pathlib.Path] = set()
    secrets_dir = root / "secrets"
    if secrets_dir.is_dir():
        for p in secrets_dir.rglob("*"):
            if p.is_file() and p.name != "README.md":
                found.add(p)
    for pattern in ("*.sops.yaml", "*.sops.yml"):
        for p in root.rglob(pattern):
            if ".git" not in p.parts:
                found.add(p)
    return sorted(found)


def main(argv: list[str]) -> int:
    if len(argv) == 2 and argv[1] == "--forbid":
        found = discover_forbidden_files(pathlib.Path.cwd())
        if found:
            for p in found:
                print(
                    f"ERROR: {p}: secret files belong in private johnnymo87/workstation-secrets, not public workstation",
                    file=sys.stderr,
                )
            return 1
        print("check-sops-encrypted: OK (no secret files in public repo)")
        return 0

    if len(argv) > 1:
        targets = [pathlib.Path(a) for a in argv[1:]]
    else:
        targets = discover_files(pathlib.Path.cwd())

    if not targets:
        print("check-sops-encrypted: no sops files found", file=sys.stderr)
        return 1

    all_errors: list[str] = []
    for path in targets:
        all_errors.extend(check_file(path))

    if all_errors:
        for err in all_errors:
            print(f"ERROR: {err}", file=sys.stderr)
        return 1

    print(f"check-sops-encrypted: OK ({len(targets)} file(s) verified)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
