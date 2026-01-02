#!/usr/bin/env python3
"""
Simple health check for the FlipTap KOReader plugin.

Checks:
  GET http://<ip>:<port>/status?token=<token>

Expected response body:
  running

Exit codes:
  0 = alive
  1 = not reachable / unhealthy
  2 = invalid arguments
"""

from __future__ import annotations

import argparse
import sys
import time
import urllib.error
import urllib.parse
import urllib.request


#
# FlipTap connection settings
# --------------------------
# Edit these three values once, then run:
#   python check_fliptap.py
#
FLIPTAP_IP = "192.168.2.224"
FLIPTAP_PORT = 19078
FLIPTAP_TOKEN = "pineapple"


def build_url(ip: str, port: int, token: str, path: str = "/status") -> str:
    """Build a FlipTap URL with token in query string."""
    qs = urllib.parse.urlencode({"token": token})
    return f"http://{ip}:{port}{path}?{qs}"

def build_url_no_token(ip: str, port: int, path: str = "/status") -> str:
    """Build a FlipTap URL without a token in the query string."""
    return f"http://{ip}:{port}{path}"


def request_raw(
    method: str,
    url: str,
    timeout_s: float,
    *,
    bearer_token: str | None = None,
) -> tuple[bool, int | None, str]:
    """Send one HTTP request and return (ok, status_code, body_or_error)."""
    try:
        method = method.upper().strip()
        data = b"" if method == "POST" else None
        req = urllib.request.Request(url, method=method, data=data)
        if bearer_token:
            req.add_header("Authorization", f"Bearer {bearer_token}")
        with urllib.request.urlopen(req, timeout=timeout_s) as resp:
            body = resp.read().decode("utf-8", errors="replace").strip()
            return True, resp.status, body
    except urllib.error.HTTPError as e:
        body = ""
        try:
            body = e.read().decode("utf-8", errors="replace").strip()
        except Exception:
            pass
        return False, e.code, body or str(e.reason)
    except urllib.error.URLError as e:
        return False, None, f"URL error: {e.reason}"
    except Exception as e:
        return False, None, f"Error: {e}"


def log_info(msg: str) -> None:
    """Print an informational line."""
    print(f"[*] {msg}")


def log_ok(msg: str) -> None:
    """Print a success line."""
    print(f"[+] {msg}")


def log_fail(msg: str) -> None:
    """Print a failure line."""
    print(f"[!] {msg}")


def log_check(method: str, url: str, printable_url: str, timeout_s: float, retries: int, delay_s: float) -> bool:
    """Check /status with retries; returns True only when body starts with 'running'."""
    log_info(f"{method} {printable_url}")
    last_msg = ""
    for attempt in range(1, retries + 1):
        ok, status, body_or_err = request_raw(method, url, timeout_s)
        if ok and status == 200 and body_or_err.lower().startswith("running"):
            log_ok(f"{method} OK: {body_or_err}")
            return True
        if ok:
            last_msg = f"HTTP {status}: {body_or_err}"
        else:
            last_msg = body_or_err
        if attempt < retries:
            time.sleep(delay_s)
    log_fail(f"{method} FAIL: {last_msg}")
    return False

def log_check_bearer(method: str, url: str, printable_url: str, token: str, timeout_s: float, retries: int, delay_s: float) -> bool:
    """Check /status with retries using Authorization: Bearer <token> (no query param)."""
    log_info(f"{method} {printable_url} (Authorization: Bearer ...)")
    last_msg = ""
    for attempt in range(1, retries + 1):
        ok, status, body_or_err = request_raw(method, url, timeout_s, bearer_token=token)
        if ok and status == 200 and body_or_err.lower().startswith("running"):
            log_ok(f"{method} OK: {body_or_err}")
            return True
        if ok:
            last_msg = f"HTTP {status}: {body_or_err}"
        else:
            last_msg = body_or_err
        if attempt < retries:
            time.sleep(delay_s)
    log_fail(f"{method} FAIL: {last_msg}")
    return False


def post_action(ip: str, port: int, token: str, path: str, timeout_s: float) -> bool:
    """POST an action endpoint (/next or /prev) and log the result."""
    url = build_url(ip, port, token, path)
    log_info(f"POST {url}")
    ok, status, body_or_err = request_raw("POST", url, timeout_s)
    if ok and status == 200:
        log_ok(f"{path} OK: {body_or_err or '(empty)'}")
        return True
    if ok:
        log_fail(f"{path} FAIL: HTTP {status}: {body_or_err}")
        return False
    log_fail(f"{path} FAIL: {body_or_err}")
    return False


def interactive_menu(ip: str, port: int, token: str, timeout_s: float, retries: int, delay_s: float) -> int:
    """Interactive terminal UI to check status and send test actions."""
    status_url = build_url(ip, port, token, "/status")
    status_url_no_token = build_url_no_token(ip, port, "/status")
    while True:
        print("")
        print("FlipTap Menu")
        print(f"Target: {ip}:{port}")
        print("1) Check Status (Query Token + Header Token)")
        print("2) Send Next (POST /next)")
        print("3) Send Prev (POST /prev)")
        print("4) Quit")
        choice = input("> ").strip().lower()

        if choice in {"4", "q", "quit", "exit"}:
            return 0
        if choice == "1":
            ok_get = log_check("GET", status_url, status_url, timeout_s, retries, delay_s)
            ok_post = log_check("POST", status_url, status_url, timeout_s, retries, delay_s)
            ok_get_h = log_check_bearer("GET", status_url_no_token, status_url_no_token, token, timeout_s, retries, delay_s)
            ok_post_h = log_check_bearer("POST", status_url_no_token, status_url_no_token, token, timeout_s, retries, delay_s)
            if ok_get or ok_post:
                log_ok("ALIVE")
            else:
                log_fail("DEAD")
            if ok_get_h or ok_post_h:
                log_ok("ALIVE (Header Auth)")
            else:
                log_fail("DEAD (Header Auth)")
        elif choice == "2":
            post_action(ip, port, token, "/next", timeout_s)
        elif choice == "3":
            post_action(ip, port, token, "/prev", timeout_s)
        else:
            log_fail("Unknown option. Choose 1-4.")


def main(argv: list[str]) -> int:
    """CLI entrypoint."""
    p = argparse.ArgumentParser(description="Ping FlipTap /status to see if it's alive.")
    p.add_argument("--ip", default=FLIPTAP_IP, help="Device IP (shown in FlipTap menu)")
    p.add_argument("--port", type=int, default=FLIPTAP_PORT, help="Port (shown in FlipTap menu)")
    p.add_argument("--token", default=FLIPTAP_TOKEN, help="Token (shown in FlipTap menu)")
    p.add_argument("--timeout", type=float, default=2.0, help="Timeout per request in seconds. Default: 2.0")
    p.add_argument("--retries", type=int, default=3, help="Number of attempts. Default: 3")
    p.add_argument("--delay", type=float, default=0.5, help="Delay between retries in seconds. Default: 0.5")
    p.add_argument("--once", action="store_true", help="Run one status check and exit (no menu)")
    args = p.parse_args(argv)

    if args.port < 1 or args.port > 65535:
        print("Invalid --port (must be 1..65535)", file=sys.stderr)
        return 2
    if not args.ip or args.ip == "0.0.0.0":
        print("Invalid --ip (set FLIPTAP_IP to the device's IP address shown in FlipTap menu)", file=sys.stderr)
        return 2
    if not args.token or args.token == "YOUR_TOKEN_HERE":
        print("Invalid --token (set FLIPTAP_TOKEN to the token shown in FlipTap menu)", file=sys.stderr)
        return 2

    url = build_url(args.ip, args.port, args.token, "/status")
    printable_url = url
    url_no_token = build_url_no_token(args.ip, args.port, "/status")

    interactive = (not args.once) and sys.stdin.isatty()
    if interactive:
        return interactive_menu(args.ip, args.port, args.token, args.timeout, args.retries, args.delay)

    ok_get = log_check("GET", url, printable_url, args.timeout, args.retries, args.delay)
    ok_post = log_check("POST", url, printable_url, args.timeout, args.retries, args.delay)
    ok_get_h = log_check_bearer("GET", url_no_token, url_no_token, args.token, args.timeout, args.retries, args.delay)
    ok_post_h = log_check_bearer("POST", url_no_token, url_no_token, args.token, args.timeout, args.retries, args.delay)

    if ok_get or ok_post or ok_get_h or ok_post_h:
        log_ok("ALIVE")
        return 0

    log_fail("DEAD")
    return 1


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))


