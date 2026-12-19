#!/usr/bin/env python3
"""codex-lb-reauth: re-authenticate a local codex-lb ChatGPT account via CDP.

Starts a browser OAuth flow on local codex-lb (default 127.0.0.1:2455), opens
and focuses the OpenAI sign-in tab in Chrome through cdp-focus-proxy (default
127.0.0.1:9222, reverse-forwarded from macOS), watches the tab for the
localhost:1455/auth/callback redirect, and hands the callback URL back to
codex-lb's /api/oauth/manual-callback endpoint.

No SSH LocalForward for 2455 or 1455 is needed. Never prints tokens, query
strings, or callback URLs.
"""

from __future__ import annotations

import argparse
import http.client
import json
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from typing import Any

HTTP_ERRORS = (OSError, http.client.HTTPException, ValueError)


def parse_port(raw: str, label: str) -> int:
    try:
        port = int(raw)
    except ValueError as exc:
        raise ValueError(f"{label} must be a port number, got {raw!r}") from exc
    if port < 1 or port > 65535:
        raise ValueError(f"{label} must be in 1..65535, got {port}")
    return port


def http_json(
    url: str,
    payload: dict[str, Any] | None = None,
    timeout: float = 15.0,
) -> Any:
    data = None
    headers = {}
    method = "GET"
    if payload is not None:
        data = json.dumps(payload).encode("utf-8")
        headers["Content-Type"] = "application/json"
        method = "POST"
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return json.loads(resp.read().decode("utf-8"))


def extract_oauth_state(authorization_url: str) -> str | None:
    """Extract the OAuth `state` query parameter from an authorization URL."""
    qs = urllib.parse.parse_qs(urllib.parse.urlparse(authorization_url).query)
    vals = qs.get("state")
    return vals[0] if vals else None


def callback_matches(
    tab_url: str,
    expected_callback: str,
    expected_state: str | None = None,
) -> bool:
    """Return True if tab_url is a redirect to the expected OAuth callback with a code.

    When expected_state is provided, the callback's `state` query parameter must
    match it exactly so stale callback tabs from previous or concurrent runs are
    never submitted to this flow.
    """
    if not tab_url:
        return False
    exp = urllib.parse.urlparse(expected_callback)
    got = urllib.parse.urlparse(tab_url)
    if got.scheme != exp.scheme or got.path.rstrip("/") != exp.path.rstrip("/"):
        return False
    exp_hosts = {exp.hostname}
    if exp.hostname in ("localhost", "127.0.0.1"):
        exp_hosts.update(("localhost", "127.0.0.1"))
    if got.hostname not in exp_hosts or got.port != exp.port:
        return False
    qs = urllib.parse.parse_qs(got.query)
    if not qs.get("code"):
        return False
    if expected_state is not None:
        got_state = qs.get("state")
        if not got_state or got_state[0] != expected_state:
            return False
    return True


def select_account(
    accounts: list[dict[str, Any]],
    account_id: str | None,
    add_new: bool,
) -> tuple[str | None, str]:
    """Choose which accountId to re-auth, or None to add a new account.

    Returns (account_id_or_None, action_description). Raises ValueError when
    there is nothing to do (all accounts already active and neither
    --account-id nor --new was given).
    """
    if account_id:
        return account_id, f"re-authenticating account {account_id}"
    if add_new or not accounts:
        return None, "adding a new ChatGPT account"
    stale = [a for a in accounts if a.get("status") == "reauth_required"]
    if stale:
        chosen = stale[0]
        aid = chosen.get("accountId")
        label = chosen.get("email") or chosen.get("displayName") or aid or "<unknown>"
        extra = f" ({len(stale) - 1} more need reauth)" if len(stale) > 1 else ""
        return aid, f"re-authenticating {label} (status=reauth_required){extra}"
    raise ValueError(
        "all configured codex-lb accounts are already active "
        "(pass --account-id <id> or --new to force OAuth)"
    )


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(
        prog="codex-lb-reauth",
        description="Re-authenticate a local codex-lb ChatGPT account via CDP (port 9222).",
    )
    p.add_argument(
        "--codex-port",
        default=os.environ.get("CODEX_LB_PORT", "2455"),
        help="codex-lb port on 127.0.0.1 (default: $CODEX_LB_PORT or 2455)",
    )
    p.add_argument(
        "--cdp-port",
        default=os.environ.get("CDP_PROXY_PORT", "9222"),
        help="cdp-focus-proxy port on 127.0.0.1 (default: $CDP_PROXY_PORT or 9222)",
    )
    p.add_argument(
        "--account-id",
        default=None,
        help="specific codex-lb accountId to re-authenticate",
    )
    p.add_argument(
        "--new",
        action="store_true",
        help="start a fresh OAuth login instead of targeting a reauth_required account",
    )
    p.add_argument(
        "--timeout",
        type=float,
        default=600.0,
        help="seconds to wait for sign-in before exiting (default: 600)",
    )
    p.add_argument(
        "--poll-interval",
        type=float,
        default=2.0,
        help="seconds between status/CDP polls (default: 2)",
    )
    return p


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    try:
        codex_port = parse_port(str(args.codex_port), "CODEX_LB_PORT")
        cdp_port = parse_port(str(args.cdp_port), "CDP_PROXY_PORT")
    except ValueError as exc:
        print(f"codex-lb-reauth: {exc}", file=sys.stderr)
        return 2

    codex_base = f"http://127.0.0.1:{codex_port}"
    cdp_base = f"http://127.0.0.1:{cdp_port}"

    # 1. Inspect accounts on codex-lb
    try:
        acct_resp = http_json(f"{codex_base}/api/accounts")
    except HTTP_ERRORS as exc:
        print(f"codex-lb-reauth: cannot reach codex-lb at {codex_base}: {exc}", file=sys.stderr)
        return 1

    accounts = acct_resp.get("accounts") if isinstance(acct_resp, dict) else None
    if not isinstance(accounts, list):
        print("codex-lb-reauth: unexpected /api/accounts response shape", file=sys.stderr)
        return 1

    try:
        target_account_id, desc = select_account(accounts, args.account_id, args.new)
    except ValueError as exc:
        print(f"codex-lb-reauth: {exc}")
        return 0

    print(f"codex-lb-reauth: {desc}", flush=True)

    # 2. Start browser OAuth flow
    start_body: dict[str, Any] = {"forceMethod": "browser"}
    if target_account_id:
        start_body["accountId"] = target_account_id
    try:
        oauth = http_json(f"{codex_base}/api/oauth/start", payload=start_body)
    except HTTP_ERRORS as exc:
        print(f"codex-lb-reauth: /api/oauth/start failed: {exc}", file=sys.stderr)
        return 1

    auth_url = oauth.get("authorizationUrl") if isinstance(oauth, dict) else None
    flow_id = oauth.get("flowId") if isinstance(oauth, dict) else None
    expected_cb = (
        oauth.get("callbackUrl")
        if isinstance(oauth, dict) and oauth.get("callbackUrl")
        else "http://localhost:1455/auth/callback"
    )
    if not auth_url or not flow_id:
        print("codex-lb-reauth: /api/oauth/start returned no authorizationUrl/flowId", file=sys.stderr)
        return 1
    expected_state = extract_oauth_state(auth_url)

    # 3. Open and raise the sign-in tab via cdp-focus-proxy
    try:
        raised = http_json(
            f"{cdp_base}/_proxy/raise",
            payload={
                "url": auth_url,
                "open": True,
                "reason": "codex-lb OAuth re-authentication",
            },
        )
    except HTTP_ERRORS as exc:
        print(f"codex-lb-reauth: cannot open tab via {cdp_base}/_proxy/raise: {exc}", file=sys.stderr)
        return 1

    if not isinstance(raised, dict) or not raised.get("ok"):
        err = raised.get("error") if isinstance(raised, dict) else "unknown error"
        print(f"codex-lb-reauth: cdp-focus-proxy refused raise: {err}", file=sys.stderr)
        return 1

    target_id = raised.get("targetId")
    auth_host = urllib.parse.urlparse(auth_url).netloc
    print(f"codex-lb-reauth: opened sign-in tab on {auth_host} (target={target_id}); waiting for login...", flush=True)

    # 4. Poll codex-lb status and CDP tabs until callback arrives
    deadline = time.monotonic() + max(0.0, args.timeout)
    last_progress: tuple[str, str] | None = None

    while True:
        try:
            st = http_json(
                f"{codex_base}/api/oauth/status?flowId={urllib.parse.quote(flow_id)}",
                timeout=10.0,
            )
            if isinstance(st, dict):
                status = st.get("status")
                if status in ("success", "completed"):
                    print("codex-lb-reauth: OAuth completed.", flush=True)
                    return 0
                if status == "error":
                    print(
                        f"codex-lb-reauth: OAuth error: {st.get('errorMessage') or 'unknown'}",
                        file=sys.stderr,
                    )
                    return 1
        except HTTP_ERRORS:
            pass

        try:
            tabs = http_json(f"{cdp_base}/json/list", timeout=10.0)
            if isinstance(tabs, list):
                page_tabs = [t for t in tabs if isinstance(t, dict) and t.get("type") == "page"]
                # Prefer the tab we opened so it is checked before any other tab.
                page_tabs.sort(key=lambda t: 0 if t.get("id") == target_id else 1)
                for tab in page_tabs:
                    tab_url = tab.get("url") or ""
                    if tab.get("id") == target_id:
                        progress = (urllib.parse.urlparse(tab_url).netloc, tab.get("title") or "")
                        if progress != last_progress:
                            print(f"codex-lb-reauth: tab at {progress[0]} ({progress[1]})", flush=True)
                            last_progress = progress
                    if callback_matches(tab_url, expected_cb, expected_state):
                        cb_res = http_json(
                            f"{codex_base}/api/oauth/manual-callback",
                            payload={"callbackUrl": tab_url, "flowId": flow_id},
                        )
                        cb_status = cb_res.get("status") if isinstance(cb_res, dict) else None
                        if cb_status in ("success", "completed"):
                            tab_id = tab.get("id")
                            if tab_id:
                                try:
                                    urllib.request.urlopen(
                                        f"{cdp_base}/json/close/{urllib.parse.quote(str(tab_id))}",
                                        timeout=5.0,
                                    ).read()
                                except Exception:
                                    pass
                            print("codex-lb-reauth: OAuth callback accepted; account is active.", flush=True)
                            return 0
                        cb_err = cb_res.get("errorMessage") if isinstance(cb_res, dict) else "unknown"
                        print(f"codex-lb-reauth: manual-callback failed ({cb_status}): {cb_err}", file=sys.stderr)
                        return 1
        except HTTP_ERRORS:
            pass

        if time.monotonic() >= deadline:
            print(
                f"codex-lb-reauth: timed out after {int(args.timeout)}s; sign-in tab is still open.",
                file=sys.stderr,
            )
            return 1
        time.sleep(max(0.05, args.poll_interval))


if __name__ == "__main__":
    raise SystemExit(main())
