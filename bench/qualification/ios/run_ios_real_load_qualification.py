#!/usr/bin/env python3
"""Run the 078p iOS real-load Jetsam & mmap thrashing qualification on floor-mobile (iPhone Air first, iPad Air M3 fallback)."""

from __future__ import annotations

import argparse
import datetime as dt
import hashlib
import json
import math
import os
import re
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

# Exact admitted >= 8 GiB mobile floor models in ADR-0099 priority order (never match by marketing-name substring).
MOBILE_FLOOR_PRIORITY: tuple[str, ...] = ("iPhone18,4", "iPad15,3")
ADMITTED_MOBILE_FLOOR_MODELS: dict[str, int] = {
    "iPhone18,4": 12,
    "iPad15,3": 8,
}
EXT_PROCESS_NAMES = {
    "HandlerMemoryProbeExtension",
    "HandlerMemoryProbe",
    "org.unpolar.HandlerMemoryProbe",
    "org.unpolar.HandlerMemoryProbe.Extension",
}
JETSAM_REASONS = (
    "per-process-limit",
    "vnode",
    "vm-pageshortage",
    "highwater",
    "jettisoned",
    "system",
)


def parse_range_arg(raw: str, name: str) -> tuple[int, int]:
    """Parse an integer or 'MIN-MAX' range flag (e.g. '12-15' or '3-5')."""
    lo_str, sep, hi_str = raw.strip().partition("-")
    lo = int(lo_str)
    hi = int(hi_str) if sep else lo
    if lo <= 0 or hi < lo:
        kind = "range" if sep else "value"
        raise ValueError(f"Invalid --{name} {kind} '{raw}'")
    return lo, hi


def parse_crash_log_snapshot(payload: dict[str, Any]) -> dict[str, tuple[int, str]]:
    """Index devicectl systemCrashLogs listing as relativePath -> (size, lastModDate)."""
    files = (payload.get("result") or {}).get("files") or []
    out: dict[str, tuple[int, str]] = {}
    for entry in files:
        if (entry.get("resources") or {}).get("isDirectory"):
            continue
        rel = str(entry.get("relativePath") or entry.get("name") or "")
        if not rel:
            continue
        meta = entry.get("metadata") or {}
        out[rel] = (int(meta.get("size") or 0), str(meta.get("lastModDate") or ""))
    return out


def diff_crash_logs(
    before: dict[str, tuple[int, str]],
    after: dict[str, tuple[int, str]],
) -> list[str]:
    """Return sorted relativePaths of crash logs added or modified during the run."""
    return sorted(rel for rel, sig in after.items() if before.get(rel) != sig)


def _decode_ips_objects(content: str) -> tuple[list[dict[str, Any]], bool, str]:
    """Decode JSON objects from an Apple .ips file, distinguishing plain-text bodies from corruption."""
    decoder = json.JSONDecoder()
    idx = 0
    length = len(content)
    objs: list[dict[str, Any]] = []
    parse_error = False
    trailing_text = ""
    while idx < length:
        while idx < length and content[idx].isspace():
            idx += 1
        if idx >= length:
            break
        if objs and content[idx] != "{":
            # Apple .ips v1 diagnostic reports (e.g. bug_type 145 diskwrites_resource) use a
            # JSON metadata header line followed by a plain-text diagnostic report body.
            trailing_text = content[idx:]
            break
        try:
            parsed, next_idx = decoder.raw_decode(content, idx)
        except json.JSONDecodeError:
            parse_error = True
            break
        if isinstance(parsed, dict):
            objs.append(parsed)
        idx = next_idx
    return objs, parse_error, trailing_text


def _matches_target_process(name: Any, pid: Any, measured_pids: set[int]) -> bool:
    if isinstance(pid, int) and pid in measured_pids:
        return True
    if isinstance(name, str) and name in EXT_PROCESS_NAMES:
        return True
    return False


NONFATAL_RESOURCE_BUG_TYPES = {"145", "202", "290", "292", "302"}


def _report_indicates_termination(objs: list[dict[str, Any]], trailing_text: str) -> bool:
    """Distinguish fatal crash/termination reports from nonfatal resource diagnostics."""
    for obj in objs:
        if any(k in obj for k in ("termination", "exception", "fatalDyldError")):
            return True
        bug_type = str(obj.get("bug_type") or "").strip()
        if bug_type in {"109", "309"}:
            return True
    if trailing_text:
        if "Exception Type:" in trailing_text or "Termination Reason:" in trailing_text:
            return True
        action_match = re.search(r"^Action taken:\s*(.+)$", trailing_text, flags=re.M | re.I)
        if action_match:
            return action_match.group(1).strip().lower() != "none"
    # If bug_type is a known nonfatal resource diagnostic without termination markers, it's nonfatal.
    if any(str(obj.get("bug_type") or "").strip() in NONFATAL_RESOURCE_BUG_TYPES for obj in objs):
        return False
    return True


def inspect_crash_log_text(
    filename: str,
    content: str,
    measured_pids: set[int] | None = None,
) -> tuple[bool, bool, bool]:
    """Return (is_jetsam_kill, is_unmatched_termination, parse_failed)."""
    pids = measured_pids or set()
    objs, parse_error, trailing_text = _decode_ips_objects(content)
    if objs:
        is_jetsam_doc = "JetsamEvent" in filename or any(
            obj.get("bug_type") == "298" or "processes" in obj for obj in objs
        )
        if is_jetsam_doc:
            saw_valid_processes_list = False
            saw_flat_reason = False
            malformed_processes = False
            for obj in objs:
                if "processes" not in obj:
                    continue
                procs = obj.get("processes")
                if not isinstance(procs, list) or not procs:
                    malformed_processes = True
                    continue
                if any(not isinstance(proc, dict) for proc in procs):
                    malformed_processes = True
                    continue
                saw_valid_processes_list = True
                for proc in procs:
                    reason = str(proc.get("reason") or "").strip()
                    if not reason:
                        continue
                    if _matches_target_process(proc.get("name"), proc.get("pid"), pids):
                        return True, True, False
            # Single-object flat Jetsam test format: {"reason": ..., "name": ...}
            for obj in objs:
                reason = str(obj.get("reason") or "").strip()
                if reason:
                    saw_flat_reason = True
                    if _matches_target_process(obj.get("name"), obj.get("pid"), pids):
                        return True, True, False
            if parse_error or malformed_processes or (
                not saw_valid_processes_list and not saw_flat_reason
            ):
                return True, True, True
            return False, False, False

        # Non-Jetsam .ips report: require both target process match AND termination evidence.
        matched_target = False
        is_jetsam_term = False
        for obj in objs:
            proc_name = obj.get("procName") or obj.get("app_name") or obj.get("name")
            proc_pid = obj.get("pid")
            if _matches_target_process(proc_name, proc_pid, pids):
                matched_target = True
                reason = str(obj.get("termination", {})).lower()
                if any(r in reason for r in JETSAM_REASONS):
                    is_jetsam_term = True
        if not matched_target and trailing_text:
            for name in EXT_PROCESS_NAMES:
                if re.search(rf"^(?:Command|Process):\s*{re.escape(name)}\b", trailing_text, re.M):
                    matched_target = True
                    break
            if not matched_target:
                for pid in pids:
                    if re.search(rf"^PID:\s*{pid}\b", trailing_text, re.M):
                        matched_target = True
                        break
        if matched_target:
            if _report_indicates_termination(objs, trailing_text):
                return is_jetsam_term, True, False
            return False, False, False
        if parse_error:
            return False, True, True
        return False, False, False

    if "jetsam" in filename.lower():
        return True, True, True

    if parse_error and filename.endswith(".ips"):
        return False, True, True

    # Plain-text fallback when the log is not JSON.
    lowered = content.lower()
    mentions_target = any(name in content for name in EXT_PROCESS_NAMES) or any(
        f"pid {pid}" in lowered or f"[{pid}]" in content for pid in pids
    )
    if not mentions_target:
        return False, False, False
    is_jetsam = any(r in lowered for r in JETSAM_REASONS)
    if is_jetsam:
        return True, True, False
    if "Exception Type" in content or "Termination Reason" in content:
        return False, True, False
    return False, False, False


def ordered_mobile_floor_devices_from_payload(data: dict[str, Any]) -> list[dict[str, Any]]:
    """Return paired admitted >= 8 GiB mobile floor devices ordered iPhone Air first, iPad Air M3 fallback."""
    devices = (data.get("result") or {}).get("devices") or []
    priority = {model: idx for idx, model in enumerate(MOBILE_FLOOR_PRIORITY)}
    candidates: list[tuple[int, dict[str, Any]]] = []
    for dev in devices:
        hw = dev.get("hardwareProperties") or {}
        conn = dev.get("connectionProperties") or {}
        props = dev.get("deviceProperties") or {}
        product_type = str(hw.get("productType") or "")
        pairing = str(conn.get("pairingState") or "")
        if product_type in ADMITTED_MOBILE_FLOOR_MODELS and pairing == "paired":
            if str(conn.get("tunnelState") or "") == "unavailable":
                continue
            candidates.append(
                (
                    priority.get(product_type, len(MOBILE_FLOOR_PRIORITY)),
                    {
                        "core_id": str(dev.get("identifier") or ""),
                        "udid": str(hw.get("udid") or ""),
                        "hardware_model": product_type,
                        "marketing_name": str(hw.get("marketingName") or product_type),
                        "device_ram_gib": ADMITTED_MOBILE_FLOOR_MODELS[product_type],
                        "os_version": str(props.get("osVersionNumber") or "unknown"),
                        "os_build": str(props.get("osBuildUpdate") or "unknown"),
                    },
                )
            )
    candidates.sort(key=lambda item: item[0])
    return [entry for _, entry in candidates]


def discover_mobile_floor_device_from_payload(data: dict[str, Any]) -> dict[str, Any]:
    """Select one admitted >= 8 GiB mobile floor device strictly by exact hardware model (iPhone Air first, iPad Air M3 fallback)."""
    ordered = ordered_mobile_floor_devices_from_payload(data)
    if ordered:
        return ordered[0]
    raise RuntimeError(
        f"No paired admitted mobile floor device ({list(MOBILE_FLOOR_PRIORITY)}) "
        "found via xcrun devicectl list devices"
    )


def _is_device_reachable(core_id: str) -> bool:
    if not core_id:
        return False
    with tempfile.NamedTemporaryFile(
        prefix="unpolar-078p-lock-", suffix=".json", delete=False
    ) as tf:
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


def _discover_mobile_floor_device() -> dict[str, Any]:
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
    ordered = ordered_mobile_floor_devices_from_payload(data)
    for cand in ordered:
        if _is_device_reachable(cand["core_id"]):
            return cand
    if ordered:
        return ordered[0]
    raise RuntimeError(
        f"No paired admitted mobile floor device ({list(MOBILE_FLOOR_PRIORITY)}) "
        "found via xcrun devicectl list devices"
    )


def _snapshot_crash_logs(core_id: str) -> dict[str, tuple[int, str]]:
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
    measured_pids: set[int],
    scratch_dir: Path,
) -> tuple[int, int, list[str], list[str]]:
    jetsam_kills = 0
    unmatched = 0
    audited_names: list[str] = []
    unreadable_names: list[str] = []
    relevant_ext = (".ips", ".crash", ".txt", ".log")
    copy_dir = scratch_dir / "crash-logs"
    copy_dir.mkdir(parents=True, exist_ok=True)
    for rel in new_paths:
        if (
            not rel.endswith(relevant_ext)
            and "Jetsam" not in rel
            and "HandlerMemoryProbe" not in rel
        ):
            continue
        audited_names.append(rel)
        dest_file = copy_dir / Path(rel).name
        if dest_file.exists():
            dest_file.unlink()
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
        if proc.returncode != 0 or not dest_file.is_file():
            unreadable_names.append(rel)
            unmatched += 1
            if "jetsam" in rel.lower():
                jetsam_kills += 1
            continue
        content = dest_file.read_text(encoding="utf-8", errors="replace")
        is_jetsam, is_unmatched, parse_failed = inspect_crash_log_text(
            rel, content, measured_pids=measured_pids
        )
        if parse_failed:
            unreadable_names.append(rel)
        if is_jetsam:
            jetsam_kills += 1
        if is_unmatched:
            unmatched += 1
    return jetsam_kills, unmatched, audited_names, unreadable_names


def _sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def _load_ios_contract_provenance(repo_root: Path = REPO_ROOT) -> dict[str, str]:
    """Read authoritative ios-decision runtime and model digests from contract/profiles.yaml."""
    profiles_text = (repo_root / "contract" / "profiles.yaml").read_text(encoding="utf-8")
    ios_section = profiles_text.split("  ios-decision:\n", 1)[1].split("  macos-decision:\n", 1)[0]

    def _extract(pattern: str, field: str) -> str:
        match = re.search(pattern, ios_section, flags=re.MULTILINE)
        if not match:
            raise RuntimeError(f"Could not extract {field} from contract/profiles.yaml")
        return match.group(1).strip()

    tag = _extract(r"^\s+xcframework_release_tag:\s*(\S+)\s*$", "xcframework_release_tag")
    zip_sha = _extract(r"^\s+xcframework_zip_sha256:\s*([0-9a-f]{64})\s*$", "xcframework_zip_sha256")
    ios_bin_sha = _extract(r"^\s+ios-arm64:\s*([0-9a-f]{64})\s*$", "binary_sha256.ios-arm64")
    model_sha = _extract(
        r"^\s+model:\n(?:\s+.*\n)*?\s+sha256:\s*([0-9a-f]{64})\s*$",
        "model.sha256",
    )

    package_text = (repo_root / "Package.swift").read_text(encoding="utf-8")
    if os.environ.get("UNPOLAR_LOCAL_XCFRAMEWORK") == "1":
        raise RuntimeError(
            "UNPOLAR_LOCAL_XCFRAMEWORK=1 is forbidden during 078p qualification"
        )
    if tag not in package_text or zip_sha not in package_text:
        raise RuntimeError(
            f"Package.swift LlamaRuntime pin does not match contract/profiles.yaml ({tag}, {zip_sha})"
        )
    return {
        "runtime_xcframework_tag": tag,
        "xcframework_zip_sha256": zip_sha,
        "runtime_binary_sha256": ios_bin_sha,
        "model_sha256": model_sha,
    }


def _verify_build_provenance(
    ios_dir: Path,
    app_path: Path,
    expected_commit: str,
    contract_prov: dict[str, str],
) -> dict[str, str]:
    """Verify the installed .app bundle matches HEAD, linked runtime, Metal-free binary, and GGUF."""
    prov_path = ios_dir / "build-provenance.json"
    if not prov_path.is_file():
        raise RuntimeError(
            f"Missing {prov_path}; rebuild without --skip-build so provenance is verified"
        )
    prov = json.loads(prov_path.read_text(encoding="utf-8"))
    built_commit = str(prov.get("source_commit") or "").strip()
    if not built_commit or built_commit != expected_commit:
        raise RuntimeError(
            f"Stale iOS qualification bundle: build-provenance.json source_commit={built_commit} "
            f"!= repo HEAD {expected_commit}. Rebuild without --skip-build."
        )
    if prov.get("no_metal_verified") is not True:
        raise RuntimeError("build-provenance.json missing no_metal_verified=true")

    linked_runtime_sha = str(prov.get("runtime_binary_sha256") or "").strip()
    expected_runtime_sha = contract_prov["runtime_binary_sha256"]
    if linked_runtime_sha != expected_runtime_sha:
        raise RuntimeError(
            f"Linked iOS runtime SHA-256 mismatch: built={linked_runtime_sha} "
            f"!= contract/profiles.yaml {expected_runtime_sha}"
        )

    ext_bin = app_path / "PlugIns" / "HandlerMemoryProbeExtension.appex" / "HandlerMemoryProbeExtension"
    app_bin = app_path / "HandlerMemoryProbe"
    if not ext_bin.is_file() or not app_bin.is_file():
        raise RuntimeError(f"Signed app/extension binaries missing under {app_path}")
    actual_ext_sha = _sha256_file(ext_bin)
    if str(prov.get("extension_binary_sha256") or "").strip() != actual_ext_sha:
        raise RuntimeError(
            f"Extension binary modified since build: provenance={prov.get('extension_binary_sha256')} "
            f"!= actual={actual_ext_sha}"
        )
    actual_app_sha = _sha256_file(app_bin)
    if str(prov.get("app_binary_sha256") or "").strip() != actual_app_sha:
        raise RuntimeError(
            f"Host app binary modified since build: provenance={prov.get('app_binary_sha256')} "
            f"!= actual={actual_app_sha}"
        )

    gguf_path = app_path / "Frameworks" / "BenchBundledModel.framework" / "pico-t-Q8_0.gguf"
    if not gguf_path.is_file():
        raise RuntimeError(f"Bundled model missing from app: {gguf_path}")
    actual_gguf_sha = _sha256_file(gguf_path)
    recorded_gguf_sha = str(prov.get("gguf_sha256") or "").strip()
    if recorded_gguf_sha != actual_gguf_sha:
        raise RuntimeError(
            f"Bundled GGUF modified since build: provenance={recorded_gguf_sha} "
            f"!= actual={actual_gguf_sha}"
        )
    expected_model_sha = contract_prov["model_sha256"]
    if actual_gguf_sha != expected_model_sha:
        raise RuntimeError(
            f"Bundled GGUF SHA-256 mismatch: actual={actual_gguf_sha} "
            f"!= contract/profiles.yaml {expected_model_sha}"
        )
    return {
        "source_commit": built_commit,
        "model_sha256": actual_gguf_sha,
        "runtime_xcframework_tag": contract_prov["runtime_xcframework_tag"],
        "runtime_binary_sha256": linked_runtime_sha,
    }


def _resolve_bench_binary() -> Path:
    subprocess.run(
        ["swift", "build", "--disable-keychain", "--product", "bench"],
        cwd=REPO_ROOT,
        check=True,
    )
    proc = subprocess.run(
        ["swift", "build", "--disable-keychain", "--show-bin-path"],
        cwd=REPO_ROOT,
        capture_output=True,
        text=True,
        check=True,
    )
    return Path(proc.stdout.strip()) / "bench"


def _git_head_sha() -> str:
    proc = subprocess.run(
        ["git", "rev-parse", "HEAD"],
        cwd=REPO_ROOT,
        capture_output=True,
        text=True,
        check=False,
    )
    return proc.stdout.strip() if proc.returncode == 0 else "unknown"


def _percentile(values: list[float], p: float) -> float:
    if not values:
        return 0.0
    ordered = sorted(values)
    rank = max(0, min(len(ordered) - 1, math.ceil(p * len(ordered)) - 1))
    return round(ordered[rank], 2)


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
    parser.add_argument("--runs", type=int, default=3, help="Consecutive fresh-PID runs (default: 3)")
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
            raise RuntimeError(
                "--model-dir is required unless --skip-build or --evaluate-only is set"
            )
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

    contract_prov = _load_ios_contract_provenance(REPO_ROOT)
    verified_prov = _verify_build_provenance(
        ios_dir=ios_dir,
        app_path=app_path,
        expected_commit=_git_head_sha(),
        contract_prov=contract_prov,
    )
    # Re-verify PERF-08 zero-Metal directly on the bundle being installed (covers --skip-build).
    subprocess.run(
        ["python3", str(REPO_ROOT / "tools" / "inference"), "check-no-metal", "--ios-bundle", str(app_path)],
        check=True,
    )

    args.raw_out_dir.mkdir(parents=True, exist_ok=True)
    run_started_epoch = time.time() - 5.0
    run_rcs: list[int] = []

    with device_lock("floor-mobile"):
        device = _discover_mobile_floor_device()
        core_id = device["core_id"]
        dest_id = device["udid"] or core_id

        pre_logs = _snapshot_crash_logs(core_id)

        subprocess.run(
            ["xcrun", "devicectl", "device", "install", "app", "--device", core_id, str(app_path)],
            check=True,
        )

        for run_idx in range(1, max(1, args.runs) + 1):
            step_xcresult = args.raw_out_dir / f"ios-078p-run-{run_idx}.xcresult"
            if step_xcresult.exists():
                subprocess.run(["rm", "-rf", str(step_xcresult)], check=True)

            env = os.environ.copy()
            env["TEST_RUNNER_UNPOLAR_078P_RUN_INDEX"] = str(run_idx)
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
                rc = proc.wait(timeout=420)
            except subprocess.TimeoutExpired:
                proc.terminate()
                try:
                    proc.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    proc.wait(timeout=5)
                print(
                    f"078p iOS real-load UITest run {run_idx} timed out after 420s; "
                    "collecting in-flight marker and crash-log audit before failing.",
                    file=sys.stderr,
                )
                rc = 124
            run_rcs.append(rc)
            if rc != 0:
                break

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
            check=False,
        )
        post_logs = _snapshot_crash_logs(core_id)
        changed_logs = diff_crash_logs(pre_logs, post_logs)

        qual_dir = export_dir / "qualify-078p"
        if not qual_dir.is_dir():
            qual_dir = export_dir

        raw_runs: list[dict[str, Any]] = []
        measured_pids: set[int] = set()
        fresh_pid_runs: list[dict[str, Any]] = []
        all_markers_cleared = True

        for run_idx in range(1, max(1, args.runs) + 1):
            raw_file = qual_dir / f"ios-078p-run-{run_idx}.json"
            marker_file = qual_dir / f"in-flight-run-{run_idx}.json"
            marker_data: dict[str, Any] | None = None
            if marker_file.is_file() and marker_file.stat().st_mtime >= run_started_epoch:
                marker_data = json.loads(marker_file.read_text(encoding="utf-8"))
                marker_pid = marker_data.get("pid")
                if isinstance(marker_pid, int) and marker_pid > 0:
                    measured_pids.add(marker_pid)
            if not raw_file.is_file() or raw_file.stat().st_mtime < run_started_epoch:
                all_markers_cleared = False
                continue
            parsed = json.loads(raw_file.read_text(encoding="utf-8"))
            if parsed.get("status") != "ok":
                all_markers_cleared = False
                continue
            pid = int(parsed["pid"])
            start_micros = parsed.get("process_start_time_micros")
            measured_pids.add(pid)
            marker_ok = False
            if marker_data is not None:
                marker_ok = (
                    bool(marker_data.get("completed") is True)
                    and int(marker_data.get("pid", -1)) == pid
                    and start_micros is not None
                    and marker_data.get("process_start_time_micros") == start_micros
                )
            if not marker_ok:
                all_markers_cleared = False
            raw_runs.append(parsed)
            fresh_pid_runs.append(
                {
                    "run_index": run_idx,
                    "pid": pid,
                    "process_start_time_micros": start_micros,
                    "safari_tabs_open": int(parsed["safari_tabs_open"]),
                    "post_count": int(parsed["post_count"]),
                    "idle_baseline_bytes": int(parsed["idle_baseline_bytes"]),
                    "after_load_bytes": int(parsed["after_load_bytes"]),
                    "phys_footprint_peak_bytes": int(parsed["phys_footprint_peak_bytes"]),
                    "phys_footprint_peak_mib": float(parsed["phys_footprint_peak_mib"]),
                    "after_unload_bytes": int(parsed["after_unload_bytes"]),
                    "load_ms": float(parsed["load_ms"]),
                    "ru_majflt_delta": parsed.get("ru_majflt_delta"),
                    "task_pageins_delta": parsed.get("task_pageins_delta"),
                    "during_posts_ru_majflt_delta": parsed.get("during_posts_ru_majflt_delta"),
                    "during_posts_task_pageins_delta": parsed.get(
                        "during_posts_task_pageins_delta"
                    ),
                    "prefill_p50_ms": float(parsed["prefill_p50_ms"]),
                    "prefill_p95_ms": float(parsed["prefill_p95_ms"]),
                    "per_question_p50_ms": float(parsed["per_question_p50_ms"]),
                    "per_question_p95_ms": float(parsed["per_question_p95_ms"]),
                    "in_flight_marker_cleared": marker_ok,
                    "items": parsed.get("items", []),
                }
            )

        jetsam_kills, unmatched_terms, audited_logs, unreadable_logs = _audit_new_crash_logs(
            core_id, changed_logs, measured_pids, args.raw_out_dir
        )

    if not raw_runs:
        raise RuntimeError(
            f"No valid 078p telemetry runs exported (run_rcs={run_rcs}, "
            f"jetsam_kills={jetsam_kills}, unmatched_terminations={unmatched_terms}, "
            f"measured_pids={sorted(measured_pids)}, new_crash_logs={audited_logs}, "
            f"unreadable_crash_logs={unreadable_logs})"
        )

    ui_test_passed = len(run_rcs) == max(1, args.runs) and all(rc == 0 for rc in run_rcs)
    if not all_markers_cleared:
        unmatched_terms += 1

    peak_run = max(raw_runs, key=lambda r: int(r["phys_footprint_peak_bytes"]))
    all_prefills = [
        float(item["prefill_ms"]) for r in raw_runs for item in r.get("items", [])
    ]
    all_per_q = [
        float(q_ms)
        for r in raw_runs
        for item in r.get("items", [])
        for q_ms in item.get("per_question_ms", [])
    ]
    majflt_vals = [r.get("ru_majflt_delta") for r in raw_runs]
    pageins_vals = [r.get("task_pageins_delta") for r in raw_runs]
    during_majflt_vals = [r.get("during_posts_ru_majflt_delta") for r in raw_runs]
    during_pageins_vals = [r.get("during_posts_task_pageins_delta") for r in raw_runs]

    telemetry = {
        "schema": int(peak_run.get("schema", 1)),
        "measured_at_utc": str(
            peak_run.get("measured_at_utc")
            or dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        ),
        "source_commit": verified_prov["source_commit"],
        "runtime_xcframework_tag": verified_prov["runtime_xcframework_tag"],
        "runtime_binary_sha256": verified_prov["runtime_binary_sha256"],
        "model_sha256": verified_prov["model_sha256"],
        "profile": str(peak_run.get("profile", "ios-decision")),
        "process_role": str(peak_run.get("process_role", "safari_web_extension_handler")),
        "device_class": "floor-mobile",
        "hardware_model": device["hardware_model"],
        "marketing_name": device["marketing_name"],
        "device_ram_gib": device["device_ram_gib"],
        "os_version": device["os_version"],
        "os_build": device["os_build"],
        "pid": int(peak_run["pid"]),
        "process_start_time_micros": peak_run.get("process_start_time_micros"),
        "memory_unit": str(peak_run.get("memory_unit", "MiB")),
        "cap_mib": float(peak_run.get("cap_mib", 124.0)),
        "kernel_limit_mib": float(peak_run.get("kernel_limit_mib", 180.0)),
        "safari_tabs_open": min(int(r["safari_tabs_open"]) for r in raw_runs),
        "post_count": int(peak_run["post_count"]),
        "min_filter_count": int(peak_run.get("min_filter_count", min_filters)),
        "max_filter_count": int(peak_run.get("max_filter_count", max_filters)),
        "idle_baseline_bytes": int(peak_run["idle_baseline_bytes"]),
        "after_load_bytes": int(peak_run["after_load_bytes"]),
        "phys_footprint_peak_bytes": int(peak_run["phys_footprint_peak_bytes"]),
        "phys_footprint_peak_mib": float(peak_run["phys_footprint_peak_mib"]),
        "after_unload_bytes": int(peak_run["after_unload_bytes"]),
        "load_ms": float(peak_run["load_ms"]),
        "ru_majflt_delta": (
            max(int(v) for v in majflt_vals) if all(v is not None for v in majflt_vals) else None
        ),
        "task_pageins_delta": (
            max(int(v) for v in pageins_vals) if all(v is not None for v in pageins_vals) else None
        ),
        "during_posts_ru_majflt_delta": (
            max(int(v) for v in during_majflt_vals)
            if all(v is not None for v in during_majflt_vals)
            else None
        ),
        "during_posts_task_pageins_delta": (
            max(int(v) for v in during_pageins_vals)
            if all(v is not None for v in during_pageins_vals)
            else None
        ),
        "prefill_p50_ms": _percentile(all_prefills, 0.50),
        "prefill_p95_ms": _percentile(all_prefills, 0.95),
        "per_question_p50_ms": _percentile(all_per_q, 0.50),
        "per_question_p95_ms": _percentile(all_per_q, 0.95),
        "crash_log_audit": {
            "jetsam_kills": jetsam_kills,
            "unmatched_terminations": unmatched_terms,
            "in_flight_marker_cleared": all_markers_cleared,
            "ui_test_passed": ui_test_passed,
            "pre_run_log_count": len(pre_logs),
            "post_run_log_count": len(post_logs),
            "new_crash_logs": audited_logs,
            "unreadable_crash_logs": unreadable_logs,
        },
        "fresh_pid_runs": fresh_pid_runs,
        "items": peak_run["items"],
    }

    telemetry_path = out_dir / "telemetry.json"
    telemetry_path.write_text(
        json.dumps(telemetry, sort_keys=True, separators=(",", ":")) + "\n",
        encoding="utf-8",
    )

    return _run_evaluator(bench_bin, telemetry_path, out_dir)


if __name__ == "__main__":
    raise SystemExit(main())
