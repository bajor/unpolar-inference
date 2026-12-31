#!/usr/bin/env python3
"""Run the 078 floor-mobile qualification suite inside Mobile Safari on floor-mobile (iPhone Air first, iPad Air M3 fallback)."""

from __future__ import annotations

import argparse
import datetime as dt
import json
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from typing import Any

SCRIPT_DIR = Path(__file__).resolve().parent
sys.path.insert(0, str(SCRIPT_DIR.parent))

from device_lock import device_lock


MOBILE_FLOOR_PRIORITY: tuple[tuple[str, str], ...] = (
    ("iPhone18,4", "iPhone Air"),
    ("iPad15,3", "iPad Air 11-inch (M3)"),
)


def _is_device_reachable(core_id: str) -> bool:
    """Return True when the paired physical device answers devicectl lockState and is unlocked."""
    if not core_id:
        return False
    with tempfile.NamedTemporaryFile(prefix="unpolar-078-lock-", suffix=".json", delete=False) as tf:
        lock_json = Path(tf.name)
    try:
        proc = subprocess.run(
            [
                "xcrun",
                "devicectl",
                "device",
                "info",
                "lockState",
                "--device",
                core_id,
                "--json-output",
                str(lock_json),
            ],
            capture_output=True,
            check=False,
        )
        if proc.returncode != 0 or not lock_json.is_file():
            return False
        res = (json.loads(lock_json.read_text(encoding="utf-8")).get("result") or {})
        return res.get("passcodeRequired") is not True
    finally:
        lock_json.unlink(missing_ok=True)


def _discover_floor_mobile() -> tuple[str, str, str, str, str, str]:
    """Dynamically locate one paired floor-mobile device (iPhone Air first, iPad Air M3 fallback); never hardcode UDIDs."""
    with tempfile.NamedTemporaryFile(prefix="unpolar-078-devicectl-", suffix=".json", delete=False) as tf:
        tmp_json = Path(tf.name)
    try:
        subprocess.run(
            ["xcrun", "devicectl", "list", "devices", "--json-output", str(tmp_json)],
            check=True,
            capture_output=True,
        )
        data = json.loads(tmp_json.read_text(encoding="utf-8"))
    finally:
        tmp_json.unlink(missing_ok=True)
    devices = (data.get("result") or {}).get("devices") or []
    candidates: list[tuple[int, str, str, str, str, str, str]] = []
    priority_map = {model: (idx, default_name) for idx, (model, default_name) in enumerate(MOBILE_FLOOR_PRIORITY)}
    for dev in devices:
        hw = dev.get("hardwareProperties") or {}
        conn = dev.get("connectionProperties") or {}
        props = dev.get("deviceProperties") or {}
        product_type = str(hw.get("productType") or "")
        pairing = str(conn.get("pairingState") or "")
        if product_type not in priority_map or pairing != "paired":
            continue
        if str(conn.get("tunnelState") or "") == "unavailable":
            continue
        rank, default_name = priority_map[product_type]
        marketing = str(hw.get("marketingName") or default_name)
        udid = str(hw.get("udid") or "")
        core_id = str(dev.get("identifier") or "")
        os_ver = str(props.get("osVersionNumber") or "unknown")
        os_build = str(props.get("osBuildUpdate") or "unknown")
        candidates.append((rank, core_id, udid, product_type, marketing, os_ver, os_build))
    candidates.sort(key=lambda row: row[0])
    for _, core_id, udid, product_type, marketing, os_ver, os_build in candidates:
        if _is_device_reachable(core_id):
            return core_id, udid, product_type, marketing, os_ver, os_build
    if candidates:
        _, core_id, udid, product_type, marketing, os_ver, os_build = candidates[0]
        return core_id, udid, product_type, marketing, os_ver, os_build
    raise RuntimeError(
        "No paired floor-mobile device (iPhone18,4 iPhone Air or iPad15,3 iPad Air M3) found via xcrun devicectl list devices"
    )


def main() -> int:
    parser = argparse.ArgumentParser(prog="run_ios_qualification.py")
    parser.add_argument("--build-dir", type=Path, required=True)
    parser.add_argument("--raw-out-dir", type=Path, required=True)
    parser.add_argument("--out-json", type=Path, required=True)
    args = parser.parse_args()

    ios_dir = args.build_dir / "ios-picot"
    derived_dir = ios_dir / "DerivedData"
    app_path = derived_dir / "Build" / "Products" / "Release-iphoneos" / "HandlerMemoryProbe.app"
    xctestrun_candidates = sorted(
        (derived_dir / "Build" / "Products").glob("HandlerMemoryProbe*.xctestrun")
    )
    if not xctestrun_candidates:
        raise RuntimeError(f"Missing .xctestrun under {derived_dir / 'Build/Products'}")
    xctestrun = xctestrun_candidates[-1]

    args.raw_out_dir.mkdir(parents=True, exist_ok=True)
    run_started_epoch = time.time() - 5.0

    with device_lock("floor-mobile"):
        core_id, udid, hardware_model, marketing_name, os_ver, os_build = _discover_floor_mobile()
        dest_id = udid or core_id

        # Install the signed app carrying embedded BenchBundledModel.framework (with pico-t-Q8_0.gguf).
        subprocess.run(
            ["xcrun", "devicectl", "device", "install", "app", "--device", core_id, str(app_path)],
            check=True,
        )

        # Execute each Mobile Safari qualification test in its own short xcodebuild invocation.
        # Timeout (210 s) exceeds the UITest 180 s step timeout; non-zero exit fails loudly (B4).
        test_methods = [
            "test01PingTokenizerMismatchAndStateReuse",
            "test02QualifyFreshPIDRun1",
            "test03QualifyFreshPIDRun2",
            "test04QualifyFreshPIDRun3",
        ]
        for idx, method in enumerate(test_methods, start=1):
            step_xcresult = args.raw_out_dir / f"ios-qualification-{idx:02d}-{method}.xcresult"
            if step_xcresult.exists():
                subprocess.run(["rm", "-rf", str(step_xcresult)], check=True)
            proc = subprocess.Popen(
                [
                    "xcodebuild",
                    "test-without-building",
                    "-xctestrun",
                    str(xctestrun),
                    "-destination",
                    f"platform=iOS,id={dest_id}",
                    "-resultBundlePath",
                    str(step_xcresult),
                    f"-only-testing:HandlerMemoryProbeUITests/QualificationIOSUITests/{method}",
                ],
                stdin=subprocess.DEVNULL,
            )
            try:
                rc = proc.wait(timeout=210)
            except subprocess.TimeoutExpired as exc:
                proc.terminate()
                proc.wait(timeout=10)
                raise RuntimeError(f"iOS qualification step {method} timed out after 210s (B4)") from exc
            if rc != 0:
                raise RuntimeError(f"iOS qualification step {method} failed with exit code {rc} (B4)")

        subprocess.run(
            [
                "xcrun",
                "devicectl",
                "device",
                "process",
                "launch",
                "--device",
                core_id,
                "--terminate-existing",
                "org.unpolar.HandlerMemoryProbe",
            ],
            check=True,
        )
        time.sleep(4.0)

        # Export raw .appex JSON telemetry via containing app Documents/export/ + appDataContainer.
        export_dir = args.raw_out_dir / "exported"
        if export_dir.exists():
            subprocess.run(["rm", "-rf", str(export_dir)], check=True)
        export_dir.mkdir(parents=True, exist_ok=True)
        subprocess.run(
            [
                "xcrun",
                "devicectl",
                "device",
                "copy",
                "from",
                "--device",
                core_id,
                "--domain-type",
                "appDataContainer",
                "--domain-identifier",
                "org.unpolar.HandlerMemoryProbe",
                "--source",
                "Documents/export/qualify-078",
                "--destination",
                str(export_dir),
            ],
            check=True,
        )

    qual_dir = export_dir / "qualify-078"
    if not qual_dir.is_dir():
        qual_dir = export_dir

    def _load(name: str) -> dict[str, Any]:
        p = qual_dir / name
        if not p.is_file():
            raise RuntimeError(f"Missing exported iOS telemetry file: {p}")
        if p.stat().st_mtime < run_started_epoch:
            raise RuntimeError(f"Stale iOS telemetry file predates this run: {p}")
        parsed = json.loads(p.read_text(encoding="utf-8"))
        if parsed.get("status") != "ok":
            raise RuntimeError(f"iOS telemetry file {name} did not succeed: {parsed}")
        return parsed

    prov_path = args.build_dir / "ios-picot" / "build-provenance.json"
    build_prov = json.loads(prov_path.read_text(encoding="utf-8")) if prov_path.is_file() else None
    git_sha = subprocess.check_output(
        ["git", "-C", str(SCRIPT_DIR.parents[2]), "rev-parse", "--verify", "HEAD^{commit}"],
        text=True,
    ).strip()

    summary = {
        "schema": 1,
        "source_commit": git_sha,
        "measured_at_utc": dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "hardware_model": hardware_model,
        "marketing_name": marketing_name,
        "os_version": os_ver,
        "os_build": os_build,
        "build_provenance": build_prov,
        "ping": _load("ios-00-ping.json"),
        "tokenizer_mismatch": _load("ios-01-tokenizer-mismatch.json"),
        "state_reuse_check": _load("ios-02-state-reuse.json"),
        "completions": [
            _load("ios-03-run-1.json"),
            _load("ios-03-run-2.json"),
            _load("ios-03-run-3.json"),
        ],
    }
    args.out_json.parent.mkdir(parents=True, exist_ok=True)
    args.out_json.write_text(json.dumps(summary, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    print(f"run_ios_qualification: DONE -> {args.out_json}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
