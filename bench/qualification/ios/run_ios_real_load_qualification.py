#!/usr/bin/env python3
"""Run the 078p iOS real-load Jetsam & mmap thrashing qualification on paired iPad Air M3."""

from __future__ import annotations

import argparse
import datetime as dt
import json
import os
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from typing import Any

SCRIPT_DIR = Path(__file__).resolve().parent
REPO_ROOT = SCRIPT_DIR.parents[2]
sys.path.insert(0, str(SCRIPT_DIR.parent))

from device_lock import device_lock

APP_BUNDLE_ID = "org.unpolar.HandlerMemoryProbe"
EXT_PROCESS_MARKERS = (
    "HandlerMemoryProbeExtension",
    "HandlerMemoryProbe",
    "org.unpolar.HandlerMemoryProbe",
)
JETSAM_MARKERS = (
    "JetsamEvent",
    "per-process-limit",
    "vnode",
    "EXC_RESOURCE",
    "MEMORYSTATUS",
)


def parse_range_arg(raw: str, name: str) -> tuple[int, int]:
    """Parse an integer or 'MIN-MAX' range flag (e.g. '12-15' or '3-5')."""
    text = raw.strip()
    if "-" in text:
        parts = text.split("-", 1)
        lo, hi = int(parts[0]), int(parts[1])
        if lo <= 0 or hi < lo:
            raise ValueError(f"Invalid --{name} range '{raw}'")
        return lo, hi
    val = int(text)
    if val <= 0:
        raise ValueError(f"Invalid --{name} value '{raw}'")
    return val, val


def parse_crash_log_snapshot(payload: dict[str, Any]) -> dict[str, dict[str, Any]]:
    """Index devicectl systemCrashLogs listing by relativePath."""
    files = (payload.get("result") or {}).get("files") or []
    out: dict[str, dict[str, Any]] = {}
    for entry in files:
        resources = entry.get("resources") or {}
        if resources.get("isDirectory"):
            continue
        rel = str(entry.get("relativePath") or entry.get("name") or "")
        if not rel:
            continue
        meta = entry.get("metadata") or {}
        out[rel] = {
            "name": str(entry.get("name") or rel),
            "size": int(meta.get("size") or 0),
            "lastModDate": str(meta.get("lastModDate") or ""),
        }
    return out


def diff_crash_logs(
    before: dict[str, dict[str, Any]],
    after: dict[str, dict[str, Any]],
) -> list[str]:
    """Return sorted relativePaths of crash logs added or modified during the run."""
    changed: list[str] = []
    for rel, info in after.items():
        prev = before.get(rel)
        if prev is None or prev["lastModDate"] != info["lastModDate"] or prev["size"] != info["size"]:
            changed.append(rel)
    return sorted(changed)


def inspect_crash_log_text(filename: str, content: str) -> tuple[bool, bool]:
    """Return (is_jetsam_kill, is_unmatched_termination) for one new crash log file."""
    mentions_target = any(marker in filename or marker in content for marker in EXT_PROCESS_MARKERS)
    is_jetsam_file = "JetsamEvent" in filename or any(m in content for m in JETSAM_MARKERS)
    if is_jetsam_file and mentions_target:
        return True, True
    if mentions_target and (
        filename.endswith(".ips") or "Exception Type" in content or "Termination Reason" in content
    ):
        return False, True
    return False, False


def _discover_mobile_floor_device() -> dict[str, Any]:
    """Dynamically locate paired iPad Air M3 (iPad15,3, 8 GiB floor); never hardcode UDIDs."""
    with tempfile.NamedTemporaryFile(
        prefix="unpolar-078p-devicectl-", suffix=".json", delete=False
    ) as tf:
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
    for dev in devices:
        hw = dev.get("hardwareProperties") or {}
        conn = dev.get("connectionProperties") or {}
        props = dev.get("deviceProperties") or {}
        product_type = str(hw.get("productType") or "")
        marketing = str(hw.get("marketingName") or "")
        pairing = str(conn.get("pairingState") or "")
        if (product_type == "iPad15,3" or "iPad Air" in marketing) and pairing == "paired":
            return {
                "core_id": str(dev.get("identifier") or ""),
                "udid": str(hw.get("udid") or ""),
                "hardware_model": product_type or "iPad15,3",
                "marketing_name": marketing or "iPad Air 11-inch (M3)",
                "device_ram_gib": 8,
                "os_version": str(props.get("osVersionNumber") or "unknown"),
                "os_build": str(props.get("osBuildUpdate") or "unknown"),
            }
    raise RuntimeError(
        "No paired iPad Air M3 (iPad15,3) found via xcrun devicectl list devices"
    )


def _snapshot_crash_logs(core_id: str) -> dict[str, dict[str, Any]]:
    with tempfile.NamedTemporaryFile(
        prefix="unpolar-078p-crashlogs-", suffix=".json", delete=False
    ) as tf:
        tmp_json = Path(tf.name)
    try:
        subprocess.run(
            [
                "xcrun",
                "devicectl",
                "device",
                "info",
                "files",
                "--device",
                core_id,
                "--domain-type",
                "systemCrashLogs",
                "--json-output",
                str(tmp_json),
            ],
            check=True,
            capture_output=True,
        )
        data = json.loads(tmp_json.read_text(encoding="utf-8"))
    finally:
        tmp_json.unlink(missing_ok=True)
    return parse_crash_log_snapshot(data)


def _audit_new_crash_logs(
    core_id: str,
    new_paths: list[str],
    scratch_dir: Path,
) -> tuple[int, int, list[str]]:
    jetsam_kills = 0
    unmatched = 0
    audited_names: list[str] = []
    relevant_ext = (".ips", ".crash", ".txt", ".log")
    copy_dir = scratch_dir / "crash-logs"
    copy_dir.mkdir(parents=True, exist_ok=True)
    for rel in new_paths:
        if not rel.endswith(relevant_ext) and "Jetsam" not in rel and "HandlerMemoryProbe" not in rel:
            continue
        audited_names.append(rel)
        dest_file = copy_dir / Path(rel).name
        proc = subprocess.run(
            [
                "xcrun",
                "devicectl",
                "device",
                "copy",
                "from",
                "--device",
                core_id,
                "--domain-type",
                "systemCrashLogs",
                "--source",
                rel,
                "--destination",
                str(dest_file),
            ],
            capture_output=True,
            check=False,
        )
        content = ""
        if proc.returncode == 0 and dest_file.is_file():
            content = dest_file.read_text(encoding="utf-8", errors="replace")
        is_jetsam, is_unmatched = inspect_crash_log_text(rel, content)
        if is_jetsam:
            jetsam_kills += 1
        if is_unmatched:
            unmatched += 1
    return jetsam_kills, unmatched, audited_names


def _resolve_bench_binary() -> Path:
    proc = subprocess.run(
        ["swift", "build", "--disable-keychain", "--show-bin-path"],
        cwd=REPO_ROOT,
        capture_output=True,
        text=True,
        check=True,
    )
    bin_path = Path(proc.stdout.strip()) / "bench"
    if not bin_path.is_file():
        subprocess.run(
            ["swift", "build", "--disable-keychain", "--product", "bench"],
            cwd=REPO_ROOT,
            check=True,
        )
    return bin_path


def _run_evaluator(bench_bin: Path, telemetry_path: Path, out_dir: Path) -> int:
    report_json = out_dir / "report.json"
    report_md = out_dir / "index.md"
    proc = subprocess.run(
        [
            str(bench_bin),
            "evaluate-ios-real-load",
            "--input",
            str(telemetry_path),
            "--out-json",
            str(report_json),
            "--out-md",
            str(report_md),
        ],
        check=False,
    )
    return proc.returncode


def main() -> int:
    parser = argparse.ArgumentParser(prog="run_ios_real_load_qualification.py")
    parser.add_argument("--tabs", default="12-15", help="Safari tab count or range (default: 12-15)")
    parser.add_argument("--posts", type=int, default=20, help="Sequential post count (default: 20)")
    parser.add_argument("--filters", default="3-5", help="Filter count range (default: 3-5)")
    parser.add_argument("--model-dir", type=Path, default=None, help="External pico-t model directory")
    parser.add_argument("--build-dir", type=Path, default=Path("/tmp/unpolar-078p-build"))
    parser.add_argument("--raw-out-dir", type=Path, default=Path("/tmp/unpolar-078p-raw"))
    parser.add_argument("--out-dir", type=Path, default=None)
    parser.add_argument("--skip-build", action="store_true")
    parser.add_argument("--evaluate-only", type=Path, default=None)
    args = parser.parse_args()

    tabs_min, tabs_max = parse_range_arg(args.tabs, "tabs")
    target_tabs = min(tabs_max, max(tabs_min, 14))
    min_filters, max_filters = parse_range_arg(args.filters, "filters")

    today = dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%d")
    out_dir = args.out_dir or (
        REPO_ROOT / "docs" / "measurements" / f"{today}-ios-real-load-qualification"
    )
    out_dir.mkdir(parents=True, exist_ok=True)
    bench_bin = _resolve_bench_binary()

    if args.evaluate_only is not None:
        return _run_evaluator(bench_bin, args.evaluate_only, out_dir)

    if not args.skip_build:
        if args.model_dir is None:
            raise RuntimeError("--model-dir is required unless --skip-build or --evaluate-only is set")
        subprocess.run(
            [
                "sh",
                str(SCRIPT_DIR / "build_ios_qualification.sh"),
                "--model-dir",
                str(args.model_dir),
                "--out-dir",
                str(args.build_dir),
            ],
            check=True,
        )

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
        device = _discover_mobile_floor_device()
        core_id = device["core_id"]
        dest_id = device["udid"] or core_id

        pre_logs = _snapshot_crash_logs(core_id)

        subprocess.run(
            ["xcrun", "devicectl", "device", "install", "app", "--device", core_id, str(app_path)],
            check=True,
        )

        step_xcresult = args.raw_out_dir / "ios-078p-real-load.xcresult"
        if step_xcresult.exists():
            subprocess.run(["rm", "-rf", str(step_xcresult)], check=True)

        env = os.environ.copy()
        env["TEST_RUNNER_UNPOLAR_078P_TABS"] = str(target_tabs)
        env["TEST_RUNNER_UNPOLAR_078P_POSTS"] = str(args.posts)
        env["TEST_RUNNER_UNPOLAR_078P_MIN_FILTERS"] = str(min_filters)
        env["TEST_RUNNER_UNPOLAR_078P_MAX_FILTERS"] = str(max_filters)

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
                "-only-testing:HandlerMemoryProbeUITests/QualificationIOSUITests/test05RealLoadSafariTabPressure",
            ],
            stdin=subprocess.DEVNULL,
            env=env,
        )
        try:
            rc = proc.wait(timeout=360)
        except subprocess.TimeoutExpired as exc:
            proc.terminate()
            proc.wait(timeout=10)
            raise RuntimeError("078p iOS real-load UITest timed out after 360s") from exc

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
                APP_BUNDLE_ID,
            ],
            check=True,
        )
        time.sleep(4.0)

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
                APP_BUNDLE_ID,
                "--source",
                "Documents/export/qualify-078p",
                "--destination",
                str(export_dir),
            ],
            check=True,
        )
        post_logs = _snapshot_crash_logs(core_id)
        changed_logs = diff_crash_logs(pre_logs, post_logs)
        jetsam_kills, unmatched_terms, audited_logs = _audit_new_crash_logs(
            core_id, changed_logs, args.raw_out_dir
        )

    qual_dir = export_dir / "qualify-078p"
    if not qual_dir.is_dir():
        qual_dir = export_dir

    raw_file = qual_dir / "ios-078p-real-load.json"
    marker_file = qual_dir / "in-flight.json"
    if not raw_file.is_file():
        raise RuntimeError(
            f"Missing exported 078p telemetry file: {raw_file} (xcodebuild rc={rc}, "
            f"jetsam_kills={jetsam_kills}, new_crash_logs={audited_logs})"
        )
    if raw_file.stat().st_mtime < run_started_epoch:
        raise RuntimeError(f"Stale 078p telemetry file predates this run: {raw_file}")

    raw = json.loads(raw_file.read_text(encoding="utf-8"))
    if raw.get("status") != "ok":
        raise RuntimeError(f"078p telemetry status was not ok: {raw}")

    marker_cleared = False
    if marker_file.is_file():
        marker = json.loads(marker_file.read_text(encoding="utf-8"))
        marker_cleared = bool(marker.get("completed") is True) and int(
            marker.get("pid", -1)
        ) == int(raw.get("pid", -2))
    if not marker_cleared:
        unmatched_terms += 1

    telemetry = {
        "schema": int(raw.get("schema", 1)),
        "measured_at_utc": str(
            raw.get("measured_at_utc")
            or dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        ),
        "profile": str(raw.get("profile", "ios-decision")),
        "process_role": str(raw.get("process_role", "safari_web_extension_handler")),
        "device_class": "floor-mobile",
        "hardware_model": device["hardware_model"],
        "marketing_name": device["marketing_name"],
        "device_ram_gib": device["device_ram_gib"],
        "os_version": device["os_version"],
        "os_build": device["os_build"],
        "pid": int(raw["pid"]),
        "memory_unit": str(raw.get("memory_unit", "MiB")),
        "cap_mib": float(raw.get("cap_mib", 124.0)),
        "kernel_limit_mib": float(raw.get("kernel_limit_mib", 180.0)),
        "safari_tabs_open": int(raw.get("safari_tabs_open", target_tabs)),
        "post_count": int(raw.get("post_count", 0)),
        "min_filter_count": int(raw.get("min_filter_count", min_filters)),
        "max_filter_count": int(raw.get("max_filter_count", max_filters)),
        "idle_baseline_bytes": int(raw["idle_baseline_bytes"]),
        "after_load_bytes": int(raw["after_load_bytes"]),
        "phys_footprint_peak_bytes": int(raw["phys_footprint_peak_bytes"]),
        "phys_footprint_peak_mib": float(raw["phys_footprint_peak_mib"]),
        "after_unload_bytes": int(raw["after_unload_bytes"]),
        "load_ms": float(raw["load_ms"]),
        "ru_majflt_delta": int(raw["ru_majflt_delta"]),
        "task_pageins_delta": int(raw["task_pageins_delta"]),
        "during_posts_ru_majflt_delta": int(raw["during_posts_ru_majflt_delta"]),
        "during_posts_task_pageins_delta": int(raw["during_posts_task_pageins_delta"]),
        "prefill_p50_ms": float(raw["prefill_p50_ms"]),
        "prefill_p95_ms": float(raw["prefill_p95_ms"]),
        "per_question_p50_ms": float(raw["per_question_p50_ms"]),
        "per_question_p95_ms": float(raw["per_question_p95_ms"]),
        "crash_log_audit": {
            "jetsam_kills": jetsam_kills,
            "unmatched_terminations": unmatched_terms,
            "in_flight_marker_cleared": marker_cleared,
            "pre_run_log_count": len(pre_logs),
            "post_run_log_count": len(post_logs),
            "new_crash_logs": audited_logs,
        },
        "items": raw["items"],
    }

    telemetry_path = out_dir / "telemetry.json"
    telemetry_path.write_text(
        json.dumps(telemetry, indent=2, sort_keys=True) + "\n",
        encoding="utf-8",
    )

    eval_rc = _run_evaluator(bench_bin, telemetry_path, out_dir)
    if rc != 0:
        sys.stderr.write(f"078p UITest returned non-zero exit code {rc}\n")
        return 1
    return eval_rc


if __name__ == "__main__":
    raise SystemExit(main())
