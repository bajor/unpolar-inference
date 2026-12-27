#!/usr/bin/env python3
"""Deterministic 069p probe evaluator enforcing B1, B2, A1, and both seeded deviations."""

from __future__ import annotations

import argparse
import json
import re
import statistics
from pathlib import Path
from typing import Any

STEADY_LEDGER_BUDGET_MIB = 272.29
MACOS_XPC_HARD_CAP_MIB = 730.0
WARM_RESTART_MAX_MS = 500.0
SANDBOXED_ROLES = frozenset({"appex", "xpc_in_appex", "xpc_in_app"})
FORBIDDEN_LOCAL_PATH_RE = re.compile(r"(?:/Users/|/Volumes/|/private/var/folders/)")
HEX_SHA256_RE = re.compile(r"^[0-9a-f]{64}$")
HEX_GIT_SHA_RE = re.compile(r"^[0-9a-f]{40}$")


def _peak_footprint_mib(run: dict[str, Any]) -> float:
    decode_peak = float(
        (run.get("snapshots") or {})
        .get("after_first_decode", {})
        .get("peak_footprint_mib", 0.0)
    )
    idle_peak = float(run.get("max_idle_peak_footprint_mib", 0.0))
    return max(decode_peak, idle_peak)


def _validate_sandboxed_run(label: str, run: dict[str, Any], errors: list[str]) -> None:
    if run.get("status") != "ok":
        errors.append(f"B1 ({label}): probe status is '{run.get('status')}', expected 'ok'")
    if run.get("sandbox_entitled") is not True:
        errors.append(
            f"B1 ({label}): sandbox_entitled is not true (unsandboxed CLI runs are rejected)"
        )
    role = run.get("process_role")
    if role not in SANDBOXED_ROLES:
        errors.append(
            f"B1 ({label}): process_role '{role}' is not a sandboxed Safari extension/XPC role"
        )
    if run.get("invoked_via") != "safari_web_extension":
        errors.append(
            f"B1 ({label}): invoked_via '{run.get('invoked_via')}' must be 'safari_web_extension'"
        )
    if run.get("logits_finite") is not True:
        errors.append(f"B1 ({label}): logits_finite is not true")


def evaluate_b1_sandboxed_probe(
    default_run: dict[str, Any],
    opt_out_run: dict[str, Any],
    warm_restart_runs: list[dict[str, Any]],
    opt_out_warm_restart_runs: list[dict[str, Any]],
    cold_pristine_run: dict[str, Any],
) -> tuple[bool, dict[str, Any], list[str]]:
    """Evaluate B1 (sandboxed .appex/XPC wired-memory & shader probe); rejects unsandboxed CLI."""
    errors: list[str] = []
    if not warm_restart_runs:
        errors.append("B1: warm_restart_runs must not be empty")
    if not opt_out_warm_restart_runs:
        errors.append("B1: opt_out_warm_restart_runs must not be empty")

    _validate_sandboxed_run("cold_pristine", cold_pristine_run, errors)
    _validate_sandboxed_run("default", default_run, errors)
    _validate_sandboxed_run("no_residency", opt_out_run, errors)
    for idx, run in enumerate(warm_restart_runs, start=1):
        _validate_sandboxed_run(f"default_warm_{idx}", run, errors)
    for idx, run in enumerate(opt_out_warm_restart_runs, start=1):
        _validate_sandboxed_run(f"no_residency_warm_{idx}", run, errors)

    default_peak_mib = _peak_footprint_mib(default_run)
    opt_out_peak_mib = _peak_footprint_mib(opt_out_run)
    if default_peak_mib <= 0.0 or default_peak_mib > MACOS_XPC_HARD_CAP_MIB:
        errors.append(
            f"B1: default peak footprint {default_peak_mib:.2f} MiB outside (0, {MACOS_XPC_HARD_CAP_MIB:.2f}] MiB"
        )
    if opt_out_peak_mib <= 0.0 or opt_out_peak_mib > MACOS_XPC_HARD_CAP_MIB:
        errors.append(
            f"B1: no_residency peak footprint {opt_out_peak_mib:.2f} MiB outside (0, {MACOS_XPC_HARD_CAP_MIB:.2f}] MiB"
        )

    if int(default_run.get("idle_hold_seconds", 0)) < 200:
        errors.append("B1: default run must measure at least 200 s post-decode idle hold")
    if int(opt_out_run.get("idle_hold_seconds", 0)) < 200:
        errors.append("B1: no_residency run must measure at least 200 s post-decode idle hold")

    default_wired_decode = float(default_run.get("wired_delta_after_decode_mib", 0.0))
    default_wired_200s = float(default_run.get("wired_delta_after_idle_200s_mib", 0.0))
    opt_out_wired_decode = float(opt_out_run.get("wired_delta_after_decode_mib", 0.0))
    opt_out_wired_200s = float(opt_out_run.get("wired_delta_after_idle_200s_mib", 0.0))

    # Steady ledger budget (272.29 MiB) gates post-decode 200 s steady wired memory (not transient decode).
    default_exceeds_steady_budget = default_wired_200s > STEADY_LEDGER_BUDGET_MIB
    opt_out_within_steady_budget = opt_out_wired_200s <= STEADY_LEDGER_BUDGET_MIB
    selected_variant: str | None
    if not default_exceeds_steady_budget:
        selected_variant = "default"
    elif opt_out_within_steady_budget:
        selected_variant = "no-residency"
    else:
        selected_variant = None
        errors.append(
            f"B1: neither default ({default_wired_200s:.2f} MiB) nor no-residency "
            f"({opt_out_wired_200s:.2f} MiB) stayed within the {STEADY_LEDGER_BUDGET_MIB:.2f} MiB "
            "steady wired ledger budget at 200 s idle"
        )

    cold_pristine_shader_ms = float(cold_pristine_run.get("shader_compile_ms", 0.0))
    default_warm_loads = [float(r.get("load_ms", 0.0)) for r in warm_restart_runs]
    default_warm_shaders = [float(r.get("shader_compile_ms", 0.0)) for r in warm_restart_runs]
    opt_out_warm_loads = [float(r.get("load_ms", 0.0)) for r in opt_out_warm_restart_runs]
    opt_out_warm_shaders = [
        float(r.get("shader_compile_ms", 0.0)) for r in opt_out_warm_restart_runs
    ]

    default_warm_load_med = statistics.median(default_warm_loads) if default_warm_loads else 0.0
    default_warm_shader_med = (
        statistics.median(default_warm_shaders) if default_warm_shaders else 0.0
    )
    opt_out_warm_load_med = statistics.median(opt_out_warm_loads) if opt_out_warm_loads else 0.0
    opt_out_warm_shader_med = (
        statistics.median(opt_out_warm_shaders) if opt_out_warm_shaders else 0.0
    )

    # Per 069p, Plan B precompiled shaders are gated on warm restart latency (< 500 ms) of the
    # selected configuration; pristine-cache cold compile happens once per app/OS update and is
    # reported separately in cold_pristine_cache_shader_compile_ms.
    effective_warm_load_ms = (
        opt_out_warm_load_med if selected_variant == "no-residency" else default_warm_load_med
    )
    effective_warm_shader_ms = (
        opt_out_warm_shader_med if selected_variant == "no-residency" else default_warm_shader_med
    )
    plan_b_required = (
        effective_warm_load_ms >= WARM_RESTART_MAX_MS
        or effective_warm_shader_ms >= WARM_RESTART_MAX_MS
    )

    verdict = {
        "steady_ledger_budget_mib": STEADY_LEDGER_BUDGET_MIB,
        "macos_xpc_cap_mib": MACOS_XPC_HARD_CAP_MIB,
        "default_peak_footprint_mib": round(default_peak_mib, 2),
        "opt_out_peak_footprint_mib": round(opt_out_peak_mib, 2),
        "default_wired_delta_after_decode_mib": round(default_wired_decode, 2),
        "default_wired_delta_after_idle_200s_mib": round(default_wired_200s, 2),
        "opt_out_wired_delta_after_decode_mib": round(opt_out_wired_decode, 2),
        "opt_out_wired_delta_after_idle_200s_mib": round(opt_out_wired_200s, 2),
        "residency_set_opt_out_required": default_exceeds_steady_budget,
        "selected_variant_for_069": selected_variant,
        "cold_pristine_cache_shader_compile_ms": round(cold_pristine_shader_ms, 2),
        "default_warm_restart_load_ms_samples": [round(x, 2) for x in default_warm_loads],
        "default_warm_restart_shader_compile_ms_samples": [
            round(x, 2) for x in default_warm_shaders
        ],
        "default_warm_restart_load_ms": round(default_warm_load_med, 2),
        "default_warm_restart_shader_compile_ms": round(default_warm_shader_med, 2),
        "opt_out_warm_restart_load_ms_samples": [round(x, 2) for x in opt_out_warm_loads],
        "opt_out_warm_restart_shader_compile_ms_samples": [
            round(x, 2) for x in opt_out_warm_shaders
        ],
        "opt_out_warm_restart_load_ms": round(opt_out_warm_load_med, 2),
        "opt_out_warm_restart_shader_compile_ms": round(opt_out_warm_shader_med, 2),
        "warm_restart_load_ms": round(effective_warm_load_ms, 2),
        "warm_restart_shader_compile_ms": round(effective_warm_shader_ms, 2),
        "warm_restart_budget_ms": WARM_RESTART_MAX_MS,
        "plan_b_gate_basis": "warm_restart_below_500ms_cold_pristine_cache_reported_separately",
        "plan_b_precompiled_shaders_required": plan_b_required,
    }
    return len(errors) == 0, verdict, errors


def evaluate_b2_gpu_signal(run: dict[str, Any]) -> tuple[bool, dict[str, Any], list[str]]:
    """Evaluate B2 (deterministic PERF-08 GPU signal selection); fails closed if both signals are 0."""
    signals = run.get("gpu_signals")
    if not isinstance(signals, dict):
        return False, {}, ["B2: missing gpu_signals block"]

    decode_power = int(signals.get("decode_task_gpu_utilisation_delta", 0))
    pre_idle_power = int(signals.get("idle_pre_decode_task_gpu_utilisation_delta", 0))
    post_idle_power = int(signals.get("idle_post_decode_task_gpu_utilisation_delta", 0))

    decode_mtl_ms = float(signals.get("decode_mtl_gpu_time_ms", 0.0))
    decode_mtl_bufs = int(signals.get("decode_mtl_cmd_buf_count", 0))
    pre_idle_mtl_ms = float(signals.get("idle_pre_decode_mtl_gpu_time_ms", 0.0))
    post_idle_mtl_ms = float(signals.get("idle_post_decode_mtl_gpu_time_ms", 0.0))

    power_valid = decode_power > 0 and pre_idle_power == 0 and post_idle_power == 0
    mtl_valid = (
        decode_mtl_ms > 0.0
        and decode_mtl_bufs > 0
        and pre_idle_mtl_ms == 0.0
        and post_idle_mtl_ms == 0.0
    )

    if power_valid:
        selected = "task_power_info_v2"
        fallback_used = False
    elif mtl_valid:
        selected = "mtl_command_buffer_gpu_time"
        fallback_used = True
    else:
        return (
            False,
            {
                "selected_perf08_signal": None,
                "decode_task_gpu_utilisation_delta": decode_power,
                "decode_mtl_gpu_time_ms": round(decode_mtl_ms, 3),
                "decode_mtl_cmd_buf_count": decode_mtl_bufs,
            },
            [
                "B2: PERF-08 GPU execution signal failed closed: neither TASK_POWER_INFO_V2 "
                "nor MTLCommandBuffer GPUStartTime/GPUEndTime rose cleanly during decode "
                "while remaining zero during idle"
            ],
        )

    verdict = {
        "selected_perf08_signal": selected,
        "fallback_to_mtl_command_buffer": fallback_used,
        "task_power_info_v2_available_in_sandbox": power_valid,
        "decode_task_gpu_utilisation_delta": decode_power,
        "idle_pre_decode_task_gpu_utilisation_delta": pre_idle_power,
        "idle_post_decode_task_gpu_utilisation_delta": post_idle_power,
        "decode_mtl_gpu_time_ms": round(decode_mtl_ms, 3),
        "decode_mtl_cmd_buf_count": decode_mtl_bufs,
        "idle_pre_decode_mtl_gpu_time_ms": round(pre_idle_mtl_ms, 3),
        "idle_post_decode_mtl_gpu_time_ms": round(post_idle_mtl_ms, 3),
    }
    return True, verdict, []


def validate_a1_handoff_report(report: dict[str, Any]) -> list[str]:
    """Validate A1 machine-readable handoff artifact for 069 and 078."""
    errors: list[str] = []
    required_keys = (
        "schema",
        "task_id",
        "measured_at_utc",
        "probe_git_commit",
        "probe_git_dirty",
        "hardware_model",
        "os_version",
        "os_build",
        "xcode_version",
        "llama_tag",
        "llama_tarball_sha256",
        "libllama_default_sha256",
        "libllama_no_residency_sha256",
        "model_id",
        "model_sha256",
        "wired_memory_verdict",
        "gpu_signal_verdict",
        "shader_compile_verdict",
        "device_list_verdict",
        "xpc_sandbox_wiring_verdict",
        "b1_passed",
        "b2_passed",
    )
    for key in required_keys:
        if key not in report or report[key] in (None, ""):
            errors.append(f"A1: missing required report field '{key}'")

    if not HEX_GIT_SHA_RE.match(str(report.get("probe_git_commit", ""))):
        errors.append("A1: probe_git_commit must be a 40-character lowercase git SHA")
    if report.get("probe_git_dirty") is not False:
        errors.append("A1: probe_git_dirty must be false (measure from a clean committed harness)")

    for sha_key in (
        "llama_tarball_sha256",
        "libllama_default_sha256",
        "libllama_no_residency_sha256",
        "model_sha256",
    ):
        if not HEX_SHA256_RE.match(str(report.get(sha_key, ""))):
            errors.append(f"A1: {sha_key} must be a 64-character lowercase SHA-256 hex digest")

    if report.get("b1_passed") is not True:
        errors.append("A1: b1_passed must be true")
    if report.get("b2_passed") is not True:
        errors.append("A1: b2_passed must be true")

    serialized = json.dumps(report, sort_keys=True)
    if FORBIDDEN_LOCAL_PATH_RE.search(serialized):
        errors.append("A1: report must not contain machine-local filesystem paths")
    return errors


def main() -> int:
    parser = argparse.ArgumentParser(prog="evaluate_probe.py")
    parser.add_argument("--report", type=Path, required=True)
    args = parser.parse_args()
    data = json.loads(args.report.read_text(encoding="utf-8"))
    errors = validate_a1_handoff_report(data)
    if errors:
        for err in errors:
            print(err)
        return 1
    print(f"evaluate_probe: PASS ({args.report})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
