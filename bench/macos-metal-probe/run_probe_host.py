#!/usr/bin/env python3
"""Loopback 127.0.0.1:41975 HTTP harness for driving the sandboxed 069p Safari extension probe."""

from __future__ import annotations

import argparse
import http.server
import json
import subprocess
import threading
import urllib.parse
from pathlib import Path
from typing import Any

LOOPBACK_HOST = "127.0.0.1"
LOOPBACK_PORT = 41975


def run_safari_probe(
    command: str,
    target: str,
    variant: str,
    device_mode: str,
    idle_hold_seconds: int,
    placement: bool,
    timeout_seconds: int,
    out_path: Path,
    elapsed_seconds: int = 0,
) -> dict[str, Any]:
    """Serve one probe page on 127.0.0.1:41975, open it in Safari, and await /result JSON."""
    received: dict[str, Any] = {}
    done_event = threading.Event()

    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, format: str, *args: object) -> None:
            return

        def do_GET(self) -> None:
            html = (
                "<!doctype html><html><head><meta charset='utf-8'>"
                "<title>069p Metal Probe</title></head>"
                "<body><pre id='probe-result'>pending</pre></body></html>"
            ).encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Cache-Control", "no-store")
            self.send_header("Content-Length", str(len(html)))
            self.end_headers()
            self.wfile.write(html)

        def do_POST(self) -> None:
            length = int(self.headers.get("Content-Length", "0"))
            raw = self.rfile.read(length)
            try:
                received["payload"] = json.loads(raw.decode("utf-8"))
            except json.JSONDecodeError as exc:
                received["payload"] = {"status": "error", "error": f"bad_json: {exc}"}
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.wfile.write(b'{"ok":true}')
            done_event.set()

    server = http.server.ThreadingHTTPServer((LOOPBACK_HOST, LOOPBACK_PORT), Handler)
    server_thread = threading.Thread(target=server.serve_forever, daemon=True)
    server_thread.start()

    query = urllib.parse.urlencode(
        {
            "command": command,
            "target": target,
            "variant": variant,
            "device_mode": device_mode,
            "idle_hold_seconds": str(idle_hold_seconds),
            "elapsed_seconds": str(elapsed_seconds),
            "placement": "1" if placement else "0",
        }
    )
    url = f"http://{LOOPBACK_HOST}:{LOOPBACK_PORT}/probe?{query}"
    try:
        subprocess.run(["open", "-a", "Safari", url], check=True)
        if not done_event.wait(timeout=timeout_seconds):
            raise TimeoutError(
                f"Timed out after {timeout_seconds}s waiting for Safari extension response on {url}"
            )
    finally:
        server.shutdown()
        server.server_close()

    payload = received.get("payload", {"status": "error", "error": "no_payload"})
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text(json.dumps(payload, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    return payload


def main() -> int:
    parser = argparse.ArgumentParser(prog="run_probe_host.py")
    parser.add_argument("--command", default="run_probe")
    parser.add_argument("--target", default="ext_xpc")
    parser.add_argument("--variant", default="default")
    parser.add_argument("--device-mode", default="metal_explicit")
    parser.add_argument("--idle-hold-seconds", type=int, default=0)
    parser.add_argument("--placement", action="store_true")
    parser.add_argument("--timeout", type=int, default=120)
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()
    result = run_safari_probe(
        command=args.command,
        target=args.target,
        variant=args.variant,
        device_mode=args.device_mode,
        idle_hold_seconds=args.idle_hold_seconds,
        placement=args.placement,
        timeout_seconds=args.timeout,
        out_path=args.out,
    )
    print(json.dumps(result, indent=2, sort_keys=True))
    return 0 if result.get("status") == "ok" else 1


if __name__ == "__main__":
    raise SystemExit(main())
