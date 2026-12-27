#!/usr/bin/env python3
"""Run the complete 069p sandboxed Safari .appex / XPC Metal measurement suite on floor-mac."""

from __future__ import annotations

import argparse
import datetime as dt
import hashlib
import json
import math
import shutil
import subprocess
import sys
import time
from pathlib import Path
from typing import Any

PROBE_DIR = Path(__file__).resolve().parent
REPO_ROOT = PROBE_DIR.parents[1]
sys.path.insert(0, str(PROBE_DIR))

from evaluate_probe import (
    evaluate_b1_sandboxed_probe,
    evaluate_b2_gpu_signal,
    evaluate_device_placement,
    validate_a1_handoff_report,
)
from run_probe_host import run_safari_probe

LLAMA_TAG = "b12110"
LLAMA_TARBALL_SHA256 = "442a8ec2c5e8b8895175abfcede851964572370f0a56b33166c94905260da008"
MODEL_ID = "basal-omni-pico-q8_0"
MODEL_SHA256 = "f8ef7349c730fca055c01255cdaa5c7b94848285d634b61996bbde5835437354"
WARM_RESTART_ITERATIONS = 3


def _cmd_output(cmd: list[str], cwd: Path | None = None) -> str:
    proc = subprocess.run(cmd, cwd=cwd, capture_output=True, text=True, check=True)
    return proc.stdout.strip()


def _sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        while True:
            chunk = handle.read(1024 * 1024)
            if not chunk:
                break
            digest.update(chunk)
    return digest.hexdigest()


def _clear_metal_shader_cache(bundle_ids: tuple[str, ...]) -> None:
    """Clear per-bundle Metal shader caches under DARWIN_USER_CACHE_DIR for a pristine cold run."""
    cache_root = Path(_cmd_output(["getconf", "DARWIN_USER_CACHE_DIR"]))
    for bundle_id in bundle_ids:
        bundle_dir = cache_root / bundle_id / bundle_id
        for subdir in ("com.apple.metal", "com.apple.metalfe", "com.apple.gpuarchiver"):
            target = bundle_dir / subdir
            if target.exists():
                shutil.rmtree(target)


def _swap_active_app(source_app: Path, active_app: Path) -> None:
    """Place one variant at the single registered MacOSMetalProbe.app path without dropping Safari grants."""
    ext_rel = Path("Contents/PlugIns/MacOSMetalProbeExtension.appex")
    staging_app = active_app.parent / f"{active_app.name}.staging"
    if staging_app.exists():
        shutil.rmtree(staging_app)
    active_app.parent.mkdir(parents=True, exist_ok=True)
    subprocess.run(["cp", "-cR", str(source_app), str(staging_app)], check=True)
    if active_app.exists():
        shutil.rmtree(active_app)
    staging_app.rename(active_app)
    subprocess.run(["codesign", "--verify", "--deep", "--strict", str(active_app)], check=True)
    subprocess.run(
        [
            "/System/Library/Frameworks/CoreServices.framework/Versions/Current/"
            "Frameworks/LaunchServices.framework/Versions/Current/Support/lsregister",
            "-f",
            "-R",
            str(active_app),
        ],
        check=True,
    )
    subprocess.run(["pluginkit", "-a", str(active_app / ext_rel)], check=True)


def _restart_probe_processes(settle_seconds: float = 3.0) -> None:
    for proc_name in ("MacOSMetalProbeExtXPC", "MacOSMetalProbeAppXPC", "MacOSMetalProbeExtension"):
        subprocess.run(["pkill", "-9", "-x", proc_name], check=False)
    time.sleep(settle_seconds)


def _select_target(wiring: dict[str, Any]) -> tuple[str, dict[str, Any]]:
    app_ok = bool((wiring.get("app_xpc_from_appex") or {}).get("connected"))
    ext_ok = bool((wiring.get("ext_xpc_from_appex") or {}).get("connected"))
    if app_ok:
        recommended = "app_xpc"
    elif ext_ok:
        recommended = "ext_xpc"
    else:
        recommended = "appex_direct"
    verdict = {
        "app_xpc_from_appex_connected": app_ok,
        "app_xpc_from_appex_error": (wiring.get("app_xpc_from_appex") or {}).get("error"),
        "ext_xpc_from_appex_connected": ext_ok,
        "ext_xpc_from_appex_error": (wiring.get("ext_xpc_from_appex") or {}).get("error"),
        "recommended_topology": recommended,
    }
    target = "app_xpc" if app_ok else ("ext_xpc" if ext_ok else "appex")
    return target, verdict


def _run_resident_idle_session(
    *,
    target: str,
    variant: str,
    device_mode: str,
    idle_hold_seconds: int,
    raw_out_dir: Path,
    file_prefix: str,
) -> dict[str, Any]:
    """Run unperturbed load+decode in persistent XPC, sample every 20 s for 200 s, then unload."""
    start = run_safari_probe(
        command="session_start",
        target=target,
        variant=variant,
        device_mode=device_mode,
        idle_hold_seconds=0,
        placement=False,
        timeout_seconds=60,
        out_path=raw_out_dir / f"{file_prefix}-start.json",
    )
    if start.get("status") != "ok":
        return start

    start_pid = start.get("pid")
    checkpoints = [
        t for t in (10, 20, 40, 60, 80, 100, 120, 140, 160, 180, 200) if t <= idle_hold_seconds
    ]
    if idle_hold_seconds > 0 and (not checkpoints or checkpoints[-1] < idle_hold_seconds):
        checkpoints.append(idle_hold_seconds)

    samples: list[dict[str, Any]] = []
    pid_persisted = True
    last_sample: dict[str, Any] | None = None
    max_idle_peak_mib = 0.0
    t0 = time.monotonic()

    def _is_finite_num(value: Any) -> bool:
        return (
            not isinstance(value, bool)
            and isinstance(value, (int, float))
            and math.isfinite(float(value))
        )

    for checkpoint_sec in checkpoints:
        remaining = checkpoint_sec - (time.monotonic() - t0)
        if remaining > 0:
            time.sleep(remaining)
        sample = run_safari_probe(
            command="session_sample",
            target=target,
            variant=variant,
            device_mode=device_mode,
            idle_hold_seconds=0,
            elapsed_seconds=checkpoint_sec,
            placement=False,
            timeout_seconds=30,
            out_path=raw_out_dir / f"{file_prefix}-sample-{checkpoint_sec:03d}s.json",
        )
        required_numeric = (
            "host_wired_mib",
            "wired_delta_vs_before_load_mib",
            "phys_footprint_mib",
            "peak_footprint_mib",
        )
        missing_metric = next(
            (key for key in required_numeric if not _is_finite_num(sample.get(key))),
            None,
        )
        if (
            sample.get("status") != "ok"
            or sample.get("pid") != start_pid
            or sample.get("session_active") is not True
            or missing_metric is not None
        ):
            pid_persisted = False
            start["status"] = "error"
            start["error"] = (
                f"xpc_session_invalid_at_{checkpoint_sec}s: status={sample.get('status')} "
                f"start_pid={start_pid} sample_pid={sample.get('pid')} "
                f"active={sample.get('session_active')} missing={missing_metric}"
            )
            break
        peak_mib = float(sample["peak_footprint_mib"])
        if peak_mib > max_idle_peak_mib:
            max_idle_peak_mib = peak_mib
        samples.append(
            {
                "elapsed_seconds": checkpoint_sec,
                "pid": sample.get("pid"),
                "host_wired_mib": round(float(sample["host_wired_mib"]), 2),
                "wired_delta_vs_before_load_mib": round(
                    float(sample["wired_delta_vs_before_load_mib"]), 2
                ),
                "phys_footprint_mib": round(float(sample["phys_footprint_mib"]), 2),
                "peak_footprint_mib": round(peak_mib, 2),
            }
        )
        last_sample = sample

    unload = run_safari_probe(
        command="session_unload",
        target=target,
        variant=variant,
        device_mode=device_mode,
        idle_hold_seconds=0,
        placement=False,
        timeout_seconds=30,
        out_path=raw_out_dir / f"{file_prefix}-unload.json",
    )

    merged = dict(start)
    merged["idle_hold_seconds"] = idle_hold_seconds if pid_persisted else 0
    merged["xpc_pid_persisted_idle_hold"] = pid_persisted
    merged["idle_hold_samples"] = samples
    merged["max_idle_peak_footprint_mib"] = round(max_idle_peak_mib, 2)
    unload_ok = unload.get("status") == "ok"
    unload_snap = unload.get("snapshot") if unload_ok and isinstance(unload.get("snapshot"), dict) else {}
    unload_delta = unload.get("wired_delta_after_unload_mib")
    after_unload_wired = unload_snap.get("host_wired_mib")
    unload_valid = (
        unload_ok and _is_finite_num(unload_delta) and _is_finite_num(after_unload_wired)
    )
    if pid_persisted and last_sample is not None:
        merged["wired_delta_after_idle_200s_mib"] = float(
            last_sample["wired_delta_vs_before_load_mib"]
        )
        idle_wired_mib = float(last_sample["host_wired_mib"])
        merged["unload_wired_release_mib"] = (
            round(idle_wired_mib - float(after_unload_wired), 2) if unload_valid else None
        )
        snapshots = dict(merged.get("snapshots") or {})
        snapshots["after_idle_200s"] = last_sample.get("snapshot", {})
        snapshots["after_unload"] = unload_snap if unload_valid else {}
        merged["snapshots"] = snapshots
    merged["wired_delta_after_unload_mib"] = (
        round(float(unload_delta), 2) if unload_valid else None
    )
    if not unload_valid and merged.get("status") == "ok":
        merged["status"] = "error"
        merged["error"] = (
            f"xpc_session_unload_invalid: status={unload.get('status')} "
            f"wired_delta={unload_delta} host_wired={after_unload_wired}"
        )
    (raw_out_dir / f"{file_prefix}.json").write_text(
        json.dumps(merged, indent=2, sort_keys=True, allow_nan=False) + "\n", encoding="utf-8"
    )
    return merged


def _run_warm_restart_series(
    *,
    target: str,
    variant: str,
    raw_out_dir: Path,
    file_prefix: str,
) -> list[dict[str, Any]]:
    runs: list[dict[str, Any]] = []
    for idx in range(1, WARM_RESTART_ITERATIONS + 1):
        _restart_probe_processes(settle_seconds=3.0)
        run = run_safari_probe(
            command="run_probe",
            target=target,
            variant=variant,
            device_mode="metal_explicit",
            idle_hold_seconds=0,
            placement=False,
            timeout_seconds=60,
            out_path=raw_out_dir / f"{file_prefix}-{idx}.json",
        )
        runs.append(run)
    return runs


def _opt_round(mapping: dict[str, Any], key: str, digits: int) -> float | None:
    value = mapping.get(key)
    if isinstance(value, bool) or not isinstance(value, (int, float)) or not math.isfinite(float(value)):
        return None
    return round(float(value), digits)


def _opt_int(mapping: dict[str, Any], key: str) -> int | None:
    value = mapping.get(key)
    if isinstance(value, bool) or not isinstance(value, int):
        return None
    return value


def _build_appex_direct_parity(run: dict[str, Any]) -> dict[str, Any]:
    sig = run.get("gpu_signals") if isinstance(run.get("gpu_signals"), dict) else {}
    snap = (run.get("snapshots") or {}).get("after_first_decode")
    snap_dict = snap if isinstance(snap, dict) else {}
    return {
        "status": run.get("status"),
        "process_role": run.get("process_role"),
        "sandbox_entitled": run.get("sandbox_entitled"),
        "load_ms": _opt_round(run, "load_ms", 2),
        "shader_compile_ms": _opt_round(run, "shader_compile_ms", 2),
        "decode_total_ms": _opt_round(run, "decode_total_ms", 2),
        "peak_footprint_mib": _opt_round(snap_dict, "peak_footprint_mib", 2),
        "power_info_kern_return": _opt_int(sig, "power_info_kern_return"),
        "idle_pre_decode_task_gpu_utilisation_delta": _opt_int(
            sig, "idle_pre_decode_task_gpu_utilisation_delta"
        ),
        "decode_task_gpu_utilisation_delta": _opt_int(sig, "decode_task_gpu_utilisation_delta"),
        "idle_post_decode_task_gpu_utilisation_delta": _opt_int(
            sig, "idle_post_decode_task_gpu_utilisation_delta"
        ),
        "idle_pre_decode_mtl_gpu_time_ms": _opt_round(sig, "idle_pre_decode_mtl_gpu_time_ms", 3),
        "decode_mtl_gpu_time_ms": _opt_round(sig, "decode_mtl_gpu_time_ms", 3),
        "idle_post_decode_mtl_gpu_time_ms": _opt_round(sig, "idle_post_decode_mtl_gpu_time_ms", 3),
    }


def main() -> int:
    parser = argparse.ArgumentParser(prog="run_069p_suite.py")
    parser.add_argument("--xcode-dir", type=Path, required=True)
    parser.add_argument("--llama-dir", type=Path, default=None)
    parser.add_argument("--raw-out-dir", type=Path, required=True)
    parser.add_argument("--report-out", type=Path, required=True)
    parser.add_argument("--idle-hold-seconds", type=int, default=200)
    args = parser.parse_args()

    llama_dir = args.llama_dir or (args.xcode_dir.parent / "llama")
    lib_default_sha = _sha256_file(llama_dir / "lib-default" / "libllama_probe.a")
    lib_nores_sha = _sha256_file(llama_dir / "lib-no-residency" / "libllama_probe.a")
    probe_git_commit = _cmd_output(["git", "rev-parse", "HEAD"], cwd=REPO_ROOT)
    probe_git_dirty = bool(_cmd_output(["git", "status", "--porcelain"], cwd=REPO_ROOT))

    def _built_app(variant: str) -> Path:
        return (
            args.xcode_dir
            / f"app-{variant}"
            / "DerivedData"
            / "Build"
            / "Products"
            / "Release"
            / "MacOSMetalProbe.app"
        )

    app_default = _built_app("default")
    app_nores = _built_app("no-residency")
    active_app = args.xcode_dir / "active" / "MacOSMetalProbe.app"

    args.raw_out_dir.mkdir(parents=True, exist_ok=True)

    _swap_active_app(app_default, active_app)
    _restart_probe_processes(settle_seconds=3.0)

    wiring = run_safari_probe(
        command="xpc_wiring",
        target="ext_xpc",
        variant="default",
        device_mode="metal_explicit",
        idle_hold_seconds=0,
        placement=False,
        timeout_seconds=45,
        out_path=args.raw_out_dir / "01-xpc-wiring.json",
    )
    target, xpc_verdict = _select_target(wiring)

    # Clear Metal shader caches before the dedicated pristine-cache cold-compile measurement.
    _restart_probe_processes(settle_seconds=3.0)
    _clear_metal_shader_cache(
        ("org.unpolar.MacOSMetalProbe.ExtXPC", "org.unpolar.MacOSMetalProbe.Extension")
    )
    cold_pristine_run = run_safari_probe(
        command="run_probe",
        target=target,
        variant="default",
        device_mode="metal_explicit",
        idle_hold_seconds=0,
        placement=False,
        timeout_seconds=60,
        out_path=args.raw_out_dir / "02a-default-cold-pristine-cache.json",
    )

    # Let host memory settle before starting the 200 s unperturbed default residency-set hold.
    _restart_probe_processes(settle_seconds=10.0)
    default_run = _run_resident_idle_session(
        target=target,
        variant="default",
        device_mode="metal_explicit",
        idle_hold_seconds=args.idle_hold_seconds,
        raw_out_dir=args.raw_out_dir,
        file_prefix="02b-default-metal-explicit-200s",
    )

    default_warm_runs = _run_warm_restart_series(
        target=target,
        variant="default",
        raw_out_dir=args.raw_out_dir,
        file_prefix="03-default-warm-restart",
    )

    _restart_probe_processes(settle_seconds=3.0)
    explicit_place_run = run_safari_probe(
        command="run_probe",
        target=target,
        variant="default",
        device_mode="metal_explicit",
        idle_hold_seconds=0,
        placement=True,
        timeout_seconds=60,
        out_path=args.raw_out_dir / "04a-default-metal-explicit-placement.json",
    )

    _restart_probe_processes(settle_seconds=3.0)
    null_dev_run = run_safari_probe(
        command="run_probe",
        target=target,
        variant="default",
        device_mode="default_null",
        idle_hold_seconds=0,
        placement=True,
        timeout_seconds=60,
        out_path=args.raw_out_dir / "04b-default-devices-null-placement.json",
    )

    _restart_probe_processes(settle_seconds=3.0)
    appex_direct_run = run_safari_probe(
        command="run_probe",
        target="appex",
        variant="default",
        device_mode="metal_explicit",
        idle_hold_seconds=0,
        placement=False,
        timeout_seconds=60,
        out_path=args.raw_out_dir / "05-appex-direct-parity.json",
    )

    _swap_active_app(app_nores, active_app)
    _restart_probe_processes(settle_seconds=10.0)
    nores_run = _run_resident_idle_session(
        target=target,
        variant="no-residency",
        device_mode="metal_explicit",
        idle_hold_seconds=args.idle_hold_seconds,
        raw_out_dir=args.raw_out_dir,
        file_prefix="06-no-residency-metal-explicit-200s",
    )

    nores_warm_runs = _run_warm_restart_series(
        target=target,
        variant="no-residency",
        raw_out_dir=args.raw_out_dir,
        file_prefix="07-no-residency-warm-restart",
    )

    _restart_probe_processes(settle_seconds=3.0)
    nores_place_run = run_safari_probe(
        command="run_probe",
        target=target,
        variant="no-residency",
        device_mode="metal_explicit",
        idle_hold_seconds=0,
        placement=True,
        timeout_seconds=60,
        out_path=args.raw_out_dir / "08-no-residency-placement.json",
    )

    b1_ok, b1_verdict, b1_errors = evaluate_b1_sandboxed_probe(
        default_run=default_run,
        opt_out_run=nores_run,
        warm_restart_runs=default_warm_runs,
        opt_out_warm_restart_runs=nores_warm_runs,
        cold_pristine_run=cold_pristine_run,
    )
    b2_ok, b2_verdict, b2_errors = evaluate_b2_gpu_signal(default_run, opt_out_run=nores_run)
    place_ok, device_verdict, place_errors = evaluate_device_placement(
        explicit_run=explicit_place_run,
        null_run=null_dev_run,
        nores_run=nores_place_run,
    )
    if not place_ok:
        b1_ok = False
        b1_errors = [*b1_errors, *place_errors]

    report = {
        "schema": 1,
        "task_id": "069p",
        "measured_at_utc": dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "probe_git_commit": probe_git_commit,
        "probe_git_dirty": probe_git_dirty,
        "hardware_model": _cmd_output(["sysctl", "-n", "hw.model"]),
        "os_version": _cmd_output(["sw_vers", "-productVersion"]),
        "os_build": _cmd_output(["sw_vers", "-buildVersion"]),
        "xcode_version": " ".join(_cmd_output(["xcodebuild", "-version"]).splitlines()),
        "llama_tag": LLAMA_TAG,
        "llama_tarball_sha256": LLAMA_TARBALL_SHA256,
        "libllama_default_sha256": lib_default_sha,
        "libllama_no_residency_sha256": lib_nores_sha,
        "model_id": MODEL_ID,
        "model_sha256": MODEL_SHA256,
        "execution_target": target,
        "wired_memory_verdict": {
            "steady_ledger_budget_mib": b1_verdict["steady_ledger_budget_mib"],
            "macos_xpc_cap_mib": b1_verdict["macos_xpc_cap_mib"],
            "default_residency_sets_created": b1_verdict["default_residency_sets_created"],
            "default_residency_sets_disabled_opt_out": b1_verdict[
                "default_residency_sets_disabled_opt_out"
            ],
            "opt_out_residency_sets_created": b1_verdict["opt_out_residency_sets_created"],
            "opt_out_residency_sets_disabled_opt_out": b1_verdict[
                "opt_out_residency_sets_disabled_opt_out"
            ],
            "default_peak_footprint_mib": b1_verdict["default_peak_footprint_mib"],
            "opt_out_peak_footprint_mib": b1_verdict["opt_out_peak_footprint_mib"],
            "default_wired_delta_after_load_mib": b1_verdict[
                "default_wired_delta_after_load_mib"
            ],
            "default_wired_delta_after_decode_mib": b1_verdict[
                "default_wired_delta_after_decode_mib"
            ],
            "default_wired_delta_after_idle_200s_mib": b1_verdict[
                "default_wired_delta_after_idle_200s_mib"
            ],
            "default_wired_delta_after_unload_mib": default_run.get(
                "wired_delta_after_unload_mib"
            ),
            "default_unload_wired_release_mib": default_run.get("unload_wired_release_mib"),
            "default_xpc_pid_persisted_200s": default_run.get("xpc_pid_persisted_idle_hold"),
            "default_session_decode_total_ms": round(float(default_run.get("decode_total_ms", 0.0)), 2),
            "opt_out_wired_delta_after_load_mib": b1_verdict[
                "opt_out_wired_delta_after_load_mib"
            ],
            "opt_out_wired_delta_after_decode_mib": b1_verdict[
                "opt_out_wired_delta_after_decode_mib"
            ],
            "opt_out_wired_delta_after_idle_200s_mib": b1_verdict[
                "opt_out_wired_delta_after_idle_200s_mib"
            ],
            "opt_out_wired_delta_after_unload_mib": nores_run.get("wired_delta_after_unload_mib"),
            "opt_out_unload_wired_release_mib": nores_run.get("unload_wired_release_mib"),
            "opt_out_xpc_pid_persisted_200s": nores_run.get("xpc_pid_persisted_idle_hold"),
            "opt_out_session_decode_total_ms": round(float(nores_run.get("decode_total_ms", 0.0)), 2),
            "default_idle_hold_samples": default_run.get("idle_hold_samples", []),
            "opt_out_idle_hold_samples": nores_run.get("idle_hold_samples", []),
            "residency_set_opt_out_required": b1_verdict["residency_set_opt_out_required"],
            "selected_variant_for_069": b1_verdict["selected_variant_for_069"],
        },
        "shader_compile_verdict": {
            "cold_pristine_cache_shader_compile_ms": b1_verdict[
                "cold_pristine_cache_shader_compile_ms"
            ],
            "appex_direct_shader_compile_ms": round(
                float(appex_direct_run.get("shader_compile_ms", 0.0)), 2
            ),
            "default_warm_restart_load_ms_samples": b1_verdict[
                "default_warm_restart_load_ms_samples"
            ],
            "default_warm_restart_shader_compile_ms_samples": b1_verdict[
                "default_warm_restart_shader_compile_ms_samples"
            ],
            "default_warm_restart_total_ms_samples": b1_verdict[
                "default_warm_restart_total_ms_samples"
            ],
            "default_warm_restart_load_ms": b1_verdict["default_warm_restart_load_ms"],
            "default_warm_restart_shader_compile_ms": b1_verdict[
                "default_warm_restart_shader_compile_ms"
            ],
            "default_warm_restart_total_ms": b1_verdict["default_warm_restart_total_ms"],
            "opt_out_warm_restart_load_ms_samples": b1_verdict[
                "opt_out_warm_restart_load_ms_samples"
            ],
            "opt_out_warm_restart_shader_compile_ms_samples": b1_verdict[
                "opt_out_warm_restart_shader_compile_ms_samples"
            ],
            "opt_out_warm_restart_total_ms_samples": b1_verdict[
                "opt_out_warm_restart_total_ms_samples"
            ],
            "opt_out_warm_restart_load_ms": b1_verdict["opt_out_warm_restart_load_ms"],
            "opt_out_warm_restart_shader_compile_ms": b1_verdict[
                "opt_out_warm_restart_shader_compile_ms"
            ],
            "opt_out_warm_restart_total_ms": b1_verdict["opt_out_warm_restart_total_ms"],
            "warm_restart_load_ms": b1_verdict["warm_restart_load_ms"],
            "warm_restart_shader_compile_ms": b1_verdict["warm_restart_shader_compile_ms"],
            "warm_restart_total_ms": b1_verdict["warm_restart_total_ms"],
            "warm_restart_total_max_ms": b1_verdict["warm_restart_total_max_ms"],
            "warm_restart_budget_ms": b1_verdict["warm_restart_budget_ms"],
            "plan_b_gate_basis": b1_verdict["plan_b_gate_basis"],
            "plan_b_precompiled_shaders_required": b1_verdict[
                "plan_b_precompiled_shaders_required"
            ],
        },
        "gpu_signal_verdict": b2_verdict,
        "appex_direct_parity": _build_appex_direct_parity(appex_direct_run),
        "device_list_verdict": device_verdict,
        "xpc_sandbox_wiring_verdict": xpc_verdict,
        "b1_passed": b1_ok,
        "b2_passed": b2_ok,
        "b1_errors": b1_errors,
        "b2_errors": b2_errors,
    }

    a1_errors = validate_a1_handoff_report(report)
    args.report_out.parent.mkdir(parents=True, exist_ok=True)
    args.report_out.write_text(
        json.dumps(report, indent=2, sort_keys=True, allow_nan=False) + "\n", encoding="utf-8"
    )

    if not b1_ok or not b2_ok or a1_errors:
        for err in (*b1_errors, *b2_errors, *a1_errors):
            print(err, file=sys.stderr)
        return 1
    print(f"run_069p_suite: PASS -> {args.report_out}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
