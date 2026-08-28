#!/usr/bin/env python3
"""Chrome DevTools Protocol tab-swap navigator for Kiosk v6."""

import argparse
import json
import sys
import time
import urllib.parse
import urllib.request
from typing import Any, Dict, List, Optional


def request_text(url: str, method: str = "GET", timeout: float = 5.0) -> str:
    req = urllib.request.Request(url, method=method)
    with urllib.request.urlopen(req, timeout=timeout) as response:
        return response.read().decode("utf-8", errors="replace")


def request_json(url: str, method: str = "GET", timeout: float = 5.0) -> Any:
    return json.loads(request_text(url, method=method, timeout=timeout))


def get_tabs(base: str) -> List[Dict[str, Any]]:
    tabs = request_json(f"{base}/json", timeout=5)
    return [tab for tab in tabs if tab.get("type") == "page"]


def find_tab(tabs: List[Dict[str, Any]], tab_id: str) -> Optional[Dict[str, Any]]:
    return next((tab for tab in tabs if tab.get("id") == tab_id), None)


def close_tab(base: str, tab_id: str) -> None:
    try:
        request_text(f"{base}/json/close/{tab_id}", timeout=5)
    except Exception as exc:
        print(f"WARNING: Could not close tab {tab_id}: {exc}")


def open_new_tab(base: str, target_url: str) -> Dict[str, Any]:
    encoded = urllib.parse.quote(target_url, safe="")
    endpoint = f"{base}/json/new?{encoded}"
    try:
        return request_json(endpoint, method="PUT", timeout=5)
    except Exception as put_error:
        print(f"WARNING: /json/new PUT failed, retrying with GET: {put_error}")
        return request_json(endpoint, method="GET", timeout=5)


def main() -> int:
    parser = argparse.ArgumentParser(description="Kiosk v6 CDP tab-swap navigator")
    parser.add_argument("url", help="URL to display")
    parser.add_argument("--port", type=int, default=9222, help="Chrome remote debugging port")
    parser.add_argument("--timeout", type=float, default=20, help="Seconds to wait for the new tab")
    parser.add_argument("--settle", type=float, default=0.75, help="Seconds to wait before closing old tabs")
    args = parser.parse_args()

    base = f"http://127.0.0.1:{args.port}"
    target_url = args.url
    print(f"Target URL: {target_url}")

    try:
        old_tabs = get_tabs(base)
    except Exception as exc:
        print(f"ERROR: Chrome CDP is not reachable on port {args.port}: {exc}", file=sys.stderr)
        return 1

    old_ids = [tab.get("id") for tab in old_tabs if tab.get("id")]
    print(f"Existing page tabs: {len(old_ids)}")

    try:
        new_tab = open_new_tab(base, target_url)
    except Exception as exc:
        print(f"ERROR: Could not open new tab: {exc}", file=sys.stderr)
        return 1

    new_id = new_tab.get("id")
    if not new_id:
        print(f"ERROR: Chrome did not return a new tab id: {new_tab}", file=sys.stderr)
        return 1

    print(f"Opened background tab: {new_id}")
    deadline = time.time() + args.timeout
    loaded = False
    last_url = ""
    last_title = ""

    while time.time() < deadline:
        try:
            tab = find_tab(get_tabs(base), new_id)
        except Exception as exc:
            print(f"WARNING: Could not poll tab state: {exc}")
            time.sleep(0.5)
            continue

        if tab:
            last_url = tab.get("url", "")
            last_title = tab.get("title", "")
            if last_url.startswith("chrome-error://"):
                print(f"ERROR: Chrome loaded an error page: {last_url}", file=sys.stderr)
                close_tab(base, new_id)
                return 1
            if last_url and last_url != "about:blank":
                loaded = True
                break
        time.sleep(0.5)

    if not loaded:
        print(f"ERROR: Timed out waiting for tab to load. Last URL={last_url!r}, title={last_title!r}", file=sys.stderr)
        close_tab(base, new_id)
        return 1

    print(f"Loaded tab URL: {last_url}")
    if last_title:
        print(f"Loaded tab title: {last_title}")

    try:
        request_text(f"{base}/json/activate/{new_id}", timeout=5)
    except Exception as exc:
        print(f"ERROR: Could not activate new tab: {exc}", file=sys.stderr)
        close_tab(base, new_id)
        return 1

    print("Activated new tab")
    time.sleep(args.settle)

    for old_id in old_ids:
        if old_id != new_id:
            close_tab(base, old_id)

    print("Navigation complete")
    return 0


if __name__ == "__main__":
    sys.exit(main())
