"""Organisation-specific settings, read lazily from the org config secret.

The secret is one JSON object (default path /run/secrets/org_config, owner dev,
mode 0400; override with WORKSTATION_ORG_CONFIG). Nothing here reads it at import
time: llm_ledger is imported by hosts and tests that have no secret, and only the
code paths that need a value call into this module.

A missing file, unreadable file, invalid JSON, a non-object, or a missing or
ill-typed key raises OrgConfigError. The message names the key and the file path
and never contains a value.
"""

from __future__ import annotations

import json
import os

ENV_VAR = "WORKSTATION_ORG_CONFIG"
DEFAULT_PATH = "/run/secrets/org_config"

_cache: dict[tuple[str, str], tuple[str, ...]] = {}


class OrgConfigError(Exception):
    """The org config secret is missing or invalid."""


def config_path() -> str:
    return os.environ.get(ENV_VAR) or DEFAULT_PATH


def reset_cache() -> None:
    """Forget cached values (tests rewrite the file between cases)."""
    _cache.clear()


def _load_object(path: str, key: str) -> dict:
    try:
        with open(path, encoding="utf-8") as f:
            text = f.read()
    except OSError as e:
        raise OrgConfigError(
            f"org config {path} unreadable (needed for key {key!r}): {e.strerror or type(e).__name__}"
        ) from None
    try:
        data = json.loads(text)
    except ValueError as e:
        # JSONDecodeError text carries only a position, never document content.
        where = f" at line {e.lineno} column {e.colno}" if isinstance(e, json.JSONDecodeError) else ""
        raise OrgConfigError(
            f"org config {path} is not valid JSON{where} (needed for key {key!r})"
        ) from None
    if not isinstance(data, dict):
        raise OrgConfigError(f"org config {path} is not a JSON object (needed for key {key!r})")
    return data


def enterprise_seat_domains() -> tuple[str, ...]:
    """Lowercased account-domain suffixes (each starting with "@") of usage-seat accounts.

    An explicit empty list is valid and means no account is a usage seat.
    """
    path = config_path()
    key = "enterprise_seat_domains"
    cached = _cache.get((path, key))
    if cached is not None:
        return cached
    data = _load_object(path, key)
    if key not in data:
        raise OrgConfigError(f"org config {path} is missing key {key!r}")
    raw = data[key]
    if not isinstance(raw, list):
        raise OrgConfigError(f"org config {path}: key {key!r} must be a list of strings")
    out: list[str] = []
    for i, entry in enumerate(raw):
        if not isinstance(entry, str):
            raise OrgConfigError(f"org config {path}: key {key!r} entry {i} is not a string")
        if not entry.startswith("@") or entry == "@":
            raise OrgConfigError(
                f"org config {path}: key {key!r} entry {i} must start with '@' and name a domain"
            )
        out.append(entry.lower())
    result = tuple(out)
    _cache[(path, key)] = result
    return result


def like_escape(text: str) -> str:
    """Escape SQL LIKE metacharacters for use with ESCAPE '\\'."""
    return text.replace("\\", "\\\\").replace("%", "\\%").replace("_", "\\_")
