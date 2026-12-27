#!/usr/bin/env python3
"""Deterministic 069p probe evaluator enforcing B1, B2, A1, and both seeded deviations."""

from __future__ import annotations

import argparse
import json
import math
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
PLACEMENT_PARITY_KEYS = (
    "total_nodes",
    "mtl_nodes",
    "cpu_nodes",
    "mul_mat_mtl",
    "mul_mat_cpu",
    "deltanet_mtl",
    "deltanet_cpu",
    "get_rows_mtl",
    "get_rows_cpu",
)


def _require_finite_number(
    mapping: dict[str, Any], key: str, label: str, errors: list[str]
) -> float | None:
    value = mapping.get(key)
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        errors.append(f"{label}: missing or non-numeric required field '{key}'")
        return None
    result = float(value)
    if not math.isfinite(result):
        errors.append(f"{label}: non-finite value for required field '{key}'")
        return None
    return result


def _peak_footprint_mib(run: dict[str, Any], label: str, errors: list[str]) -> float | None:
    after_decode = (run.get("snapshots") or {}).get("after_first_decode")
    if not isinstance(after_decode, dict):
        errors.append(f"{label}: missing snapshots.after_first_decode")
        return None
    decode_peak = _require_finite_number(after_decode, "peak_footprint_mib", label, errors)
    if decode_peak is None:
        return None
    idle_peak = run.get("max_idle_peak_footprint_mib")
    if idle_peak is not None and not isinstance(idle_peak, bool) and isinstance(idle_peak, (int, float)):
        return max(decode_peak, float(idle_peak))
    return decode_peak


def _validate_sandboxed_run(
    label: str,
    run: dict[str, Any],
    *,
    expect_residency_enabled: bool,
    errors: list[str],
) -> None:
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

    created = run.get("residency_sets_created")
    disabled = run.get("residency_sets_disabled_opt_out")
    if expect_residency_enabled:
        if created is not True or disabled is not False:
            errors.append(
                f"B1 ({label}): runtime binary mismatch for default variant "
                f"(residency_sets_created={created}, residency_sets_disabled_opt_out={disabled})"
            )
    else:
        if created is not False or disabled is not True:
            errors.append(
                f"B1 ({label}): runtime binary mismatch for no-residency variant "
                f"(residency_sets_created={created}, residency_sets_disabled_opt_out={disabled})"
            )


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

    _validate_sandboxed_run(
        "cold_pristine", cold_pristine_run, expect_residency_enabled=True, errors=errors
    )
    _validate_sandboxed_run(
        "default", default_run, expect_residency_enabled=True, errors=errors
    )
    _validate_sandboxed_run(
        "no_residency", opt_out_run, expect_residency_enabled=False, errors=errors
    )
    for idx, run in enumerate(warm_restart_runs, start=1):
        _validate_sandboxed_run(
            f"default_warm_{idx}", run, expect_residency_enabled=True, errors=errors
        )
    for idx, run in enumerate(opt_out_warm_restart_runs, start=1):
        _validate_sandboxed_run(
            f"no_residency_warm_{idx}", run, expect_residency_enabled=False, errors=errors
        )

    default_peak_mib = _peak_footprint_mib(default_run, "B1 (default)", errors)
    opt_out_peak_mib = _peak_footprint_mib(opt_out_run, "B1 (no_residency)", errors)
    if default_peak_mib is not None and (
        default_peak_mib <= 0.0 or default_peak_mib > MACOS_XPC_HARD_CAP_MIB
    ):
        errors.append(
            f"B1: default peak footprint {default_peak_mib:.2f} MiB outside "
            f"(0, {MACOS_XPC_HARD_CAP_MIB:.2f}] MiB"
        )
    if opt_out_peak_mib is not None and (
        opt_out_peak_mib <= 0.0 or opt_out_peak_mib > MACOS_XPC_HARD_CAP_MIB
    ):
        errors.append(
            f"B1: no_residency peak footprint {opt_out_peak_mib:.2f} MiB outside "
            f"(0, {MACOS_XPC_HARD_CAP_MIB:.2f}] MiB"
        )

    if int(default_run.get("idle_hold_seconds", 0)) < 200:
        errors.append("B1: default run must measure at least 200 s post-decode idle hold")
    if int(opt_out_run.get("idle_hold_seconds", 0)) < 200:
        errors.append("B1: no_residency run must measure at least 200 s post-decode idle hold")

    default_wired_load = _require_finite_number(
        default_run, "wired_delta_after_load_mib", "B1 (default)", errors
    )
    default_wired_decode = _require_finite_number(
        default_run, "wired_delta_after_decode_mib", "B1 (default)", errors
    )
    default_wired_200s = _require_finite_number(
        default_run, "wired_delta_after_idle_200s_mib", "B1 (default)", errors
    )
    opt_out_wired_load = _require_finite_number(
        opt_out_run, "wired_delta_after_load_mib", "B1 (no_residency)", errors
    )
    opt_out_wired_decode = _require_finite_number(
        opt_out_run, "wired_delta_after_decode_mib", "B1 (no_residency)", errors
    )
    opt_out_wired_200s = _require_finite_number(
        opt_out_run, "wired_delta_after_idle_200s_mib", "B1 (no_residency)", errors
    )

    selected_variant: str | None = None
    default_exceeds_steady_budget = False
    if default_wired_200s is not None and opt_out_wired_200s is not None:
        default_exceeds_steady_budget = default_wired_200s > STEADY_LEDGER_BUDGET_MIB
        if not default_exceeds_steady_budget:
            selected_variant = "default"
        elif opt_out_wired_200s <= STEADY_LEDGER_BUDGET_MIB:
            selected_variant = "no-residency"
        else:
            errors.append(
                f"B1: neither default ({default_wired_200s:.2f} MiB) nor no-residency "
                f"({opt_out_wired_200s:.2f} MiB) stayed within the "
                f"{STEADY_LEDGER_BUDGET_MIB:.2f} MiB steady wired ledger budget at 200 s idle"
            )

    cold_pristine_shader_ms = _require_finite_number(
        cold_pristine_run, "shader_compile_ms", "B1 (cold_pristine)", errors
    )

    def _collect_warm_timings(
        prefix: str, runs: list[dict[str, Any]]
    ) -> tuple[list[float], list[float], list[float]]:
        loads: list[float] = []
        shaders: list[float] = []
        totals: list[float] = []
        for idx, run in enumerate(runs, start=1):
            ld = _require_finite_number(run, "load_ms", f"B1 ({prefix}_{idx})", errors)
            sh = _require_finite_number(run, "shader_compile_ms", f"B1 ({prefix}_{idx})", errors)
            if ld is not None and sh is not None:
                loads.append(ld)
                shaders.append(sh)
                totals.append(ld + sh)
        return loads, shaders, totals

    default_warm_loads, default_warm_shaders, default_warm_totals = _collect_warm_timings(
        "default_warm", warm_restart_runs
    )
    opt_out_warm_loads, opt_out_warm_shaders, opt_out_warm_totals = _collect_warm_timings(
        "no_residency_warm", opt_out_warm_restart_runs
    )

    default_warm_load_med = statistics.median(default_warm_loads) if default_warm_loads else 0.0
    default_warm_shader_med = (
        statistics.median(default_warm_shaders) if default_warm_shaders else 0.0
    )
    default_warm_total_med = statistics.median(default_warm_totals) if default_warm_totals else 0.0
    opt_out_warm_load_med = statistics.median(opt_out_warm_loads) if opt_out_warm_loads else 0.0
    opt_out_warm_shader_med = (
        statistics.median(opt_out_warm_shaders) if opt_out_warm_shaders else 0.0
    )
    opt_out_warm_total_med = (
        statistics.median(opt_out_warm_totals) if opt_out_warm_totals else 0.0
    )

    # In b12110 with EMBED_LIBRARY=ON, ggml_metal_library_init executes during
    # ggml_backend_load_all() before llama_model_load_from_file, so end-to-end warm restart
    # latency is shader_compile_ms + load_ms. Gate Plan B on both median and worst sample < 500 ms.
    if selected_variant == "no-residency":
        effective_loads, effective_shaders, effective_totals = (
            opt_out_warm_loads,
            opt_out_warm_shaders,
            opt_out_warm_totals,
        )
    else:
        effective_loads, effective_shaders, effective_totals = (
            default_warm_loads,
            default_warm_shaders,
            default_warm_totals,
        )

    effective_warm_load_ms = statistics.median(effective_loads) if effective_loads else 0.0
    effective_warm_shader_ms = statistics.median(effective_shaders) if effective_shaders else 0.0
    effective_warm_total_ms = statistics.median(effective_totals) if effective_totals else 0.0
    effective_warm_total_max_ms = max(effective_totals) if effective_totals else 0.0
    plan_b_required = (
        effective_warm_total_ms >= WARM_RESTART_MAX_MS
        or effective_warm_total_max_ms >= WARM_RESTART_MAX_MS
    )

    verdict = {
        "steady_ledger_budget_mib": STEADY_LEDGER_BUDGET_MIB,
        "macos_xpc_cap_mib": MACOS_XPC_HARD_CAP_MIB,
        "default_residency_sets_created": default_run.get("residency_sets_created"),
        "default_residency_sets_disabled_opt_out": default_run.get(
            "residency_sets_disabled_opt_out"
        ),
        "opt_out_residency_sets_created": opt_out_run.get("residency_sets_created"),
        "opt_out_residency_sets_disabled_opt_out": opt_out_run.get(
            "residency_sets_disabled_opt_out"
        ),
        "default_peak_footprint_mib": (
            round(default_peak_mib, 2) if default_peak_mib is not None else None
        ),
        "opt_out_peak_footprint_mib": (
            round(opt_out_peak_mib, 2) if opt_out_peak_mib is not None else None
        ),
        "default_wired_delta_after_load_mib": (
            round(default_wired_load, 2) if default_wired_load is not None else None
        ),
        "default_wired_delta_after_decode_mib": (
            round(default_wired_decode, 2) if default_wired_decode is not None else None
        ),
        "default_wired_delta_after_idle_200s_mib": (
            round(default_wired_200s, 2) if default_wired_200s is not None else None
        ),
        "opt_out_wired_delta_after_load_mib": (
            round(opt_out_wired_load, 2) if opt_out_wired_load is not None else None
        ),
        "opt_out_wired_delta_after_decode_mib": (
            round(opt_out_wired_decode, 2) if opt_out_wired_decode is not None else None
        ),
        "opt_out_wired_delta_after_idle_200s_mib": (
            round(opt_out_wired_200s, 2) if opt_out_wired_200s is not None else None
        ),
        "residency_set_opt_out_required": default_exceeds_steady_budget,
        "selected_variant_for_069": selected_variant,
        "cold_pristine_cache_shader_compile_ms": (
            round(cold_pristine_shader_ms, 2) if cold_pristine_shader_ms is not None else None
        ),
        "default_warm_restart_load_ms_samples": [round(x, 2) for x in default_warm_loads],
        "default_warm_restart_shader_compile_ms_samples": [
            round(x, 2) for x in default_warm_shaders
        ],
        "default_warm_restart_total_ms_samples": [round(x, 2) for x in default_warm_totals],
        "default_warm_restart_load_ms": round(default_warm_load_med, 2),
        "default_warm_restart_shader_compile_ms": round(default_warm_shader_med, 2),
        "default_warm_restart_total_ms": round(default_warm_total_med, 2),
        "opt_out_warm_restart_load_ms_samples": [round(x, 2) for x in opt_out_warm_loads],
        "opt_out_warm_restart_shader_compile_ms_samples": [
            round(x, 2) for x in opt_out_warm_shaders
        ],
        "opt_out_warm_restart_total_ms_samples": [round(x, 2) for x in opt_out_warm_totals],
        "opt_out_warm_restart_load_ms": round(opt_out_warm_load_med, 2),
        "opt_out_warm_restart_shader_compile_ms": round(opt_out_warm_shader_med, 2),
        "opt_out_warm_restart_total_ms": round(opt_out_warm_total_med, 2),
        "warm_restart_load_ms": round(effective_warm_load_ms, 2),
        "warm_restart_shader_compile_ms": round(effective_warm_shader_ms, 2),
        "warm_restart_total_ms": round(effective_warm_total_ms, 2),
        "warm_restart_total_max_ms": round(effective_warm_total_max_ms, 2),
        "warm_restart_budget_ms": WARM_RESTART_MAX_MS,
        "plan_b_gate_basis": "end_to_end_warm_restart_shader_plus_load_below_500ms_cold_separate",
        "plan_b_precompiled_shaders_required": plan_b_required,
    }
    return len(errors) == 0, verdict, errors


def evaluate_b2_gpu_signal(
    run: dict[str, Any],
    opt_out_run: dict[str, Any] | None = None,
) -> tuple[bool, dict[str, Any], list[str]]:
    """Evaluate B2 (deterministic PERF-08 GPU signal selection); fails closed if both signals are 0."""
    errors: list[str] = []

    def _eval_single(label: str, target_run: dict[str, Any]) -> tuple[str | None, dict[str, Any]]:
        signals = target_run.get("gpu_signals")
        if not isinstance(signals, dict):
            errors.append(f"B2 ({label}): missing gpu_signals block")
            return None, {}

        field_errors: list[str] = []
        decode_power_f = _require_finite_number(
            signals, "decode_task_gpu_utilisation_delta", f"B2 ({label})", field_errors
        )
        pre_idle_power_f = _require_finite_number(
            signals, "idle_pre_decode_task_gpu_utilisation_delta", f"B2 ({label})", field_errors
        )
        post_idle_power_f = _require_finite_number(
            signals, "idle_post_decode_task_gpu_utilisation_delta", f"B2 ({label})", field_errors
        )
        decode_mtl_ms = _require_finite_number(
            signals, "decode_mtl_gpu_time_ms", f"B2 ({label})", field_errors
        )
        decode_mtl_bufs_f = _require_finite_number(
            signals, "decode_mtl_cmd_buf_count", f"B2 ({label})", field_errors
        )
        pre_idle_mtl_ms = _require_finite_number(
            signals, "idle_pre_decode_mtl_gpu_time_ms", f"B2 ({label})", field_errors
        )
        post_idle_mtl_ms = _require_finite_number(
            signals, "idle_post_decode_mtl_gpu_time_ms", f"B2 ({label})", field_errors
        )
        pre_idle_mtl_bufs_f = _require_finite_number(
            signals, "idle_pre_decode_mtl_cmd_buf_count", f"B2 ({label})", field_errors
        )
        post_idle_mtl_bufs_f = _require_finite_number(
            signals, "idle_post_decode_mtl_cmd_buf_count", f"B2 ({label})", field_errors
        )
        if field_errors:
            errors.extend(field_errors)
            return None, {"selected_perf08_signal": None}

        assert decode_power_f is not None and pre_idle_power_f is not None
        assert post_idle_power_f is not None and decode_mtl_ms is not None
        assert decode_mtl_bufs_f is not None and pre_idle_mtl_ms is not None
        assert post_idle_mtl_ms is not None and pre_idle_mtl_bufs_f is not None
        assert post_idle_mtl_bufs_f is not None
        decode_power = int(decode_power_f)
        pre_idle_power = int(pre_idle_power_f)
        post_idle_power = int(post_idle_power_f)
        decode_mtl_bufs = int(decode_mtl_bufs_f)
        pre_idle_mtl_bufs = int(pre_idle_mtl_bufs_f)
        post_idle_mtl_bufs = int(post_idle_mtl_bufs_f)
        power_info_kr = signals.get("power_info_kern_return")

        power_valid = decode_power > 0 and pre_idle_power == 0 and post_idle_power == 0
        mtl_valid = (
            decode_mtl_ms > 0.0
            and decode_mtl_bufs > 0
            and pre_idle_mtl_ms == 0.0
            and post_idle_mtl_ms == 0.0
            and pre_idle_mtl_bufs == 0
            and post_idle_mtl_bufs == 0
        )

        selected: str | None
        if power_valid:
            selected = "task_power_info_v2"
        elif mtl_valid:
            selected = "mtl_command_buffer_gpu_time"
        else:
            selected = None
            errors.append(
                f"B2 ({label}): PERF-08 GPU execution signal failed closed: neither "
                "TASK_POWER_INFO_V2 nor MTLCommandBuffer GPUStartTime/GPUEndTime rose cleanly "
                "during decode while remaining zero during idle"
            )
        return selected, {
            "selected_perf08_signal": selected,
            "fallback_to_mtl_command_buffer": selected == "mtl_command_buffer_gpu_time",
            "task_power_info_v2_available_in_sandbox": power_valid,
            "power_info_kern_return": int(power_info_kr) if isinstance(power_info_kr, int) else None,
            "decode_task_gpu_utilisation_delta": decode_power,
            "idle_pre_decode_task_gpu_utilisation_delta": pre_idle_power,
            "idle_post_decode_task_gpu_utilisation_delta": post_idle_power,
            "decode_mtl_gpu_time_ms": round(decode_mtl_ms, 3),
            "decode_mtl_cmd_buf_count": decode_mtl_bufs,
            "idle_pre_decode_mtl_gpu_time_ms": round(pre_idle_mtl_ms, 3),
            "idle_pre_decode_mtl_cmd_buf_count": pre_idle_mtl_bufs,
            "idle_post_decode_mtl_gpu_time_ms": round(post_idle_mtl_ms, 3),
            "idle_post_decode_mtl_cmd_buf_count": post_idle_mtl_bufs,
        }

    default_sel, verdict = _eval_single("default", run)
    if opt_out_run is not None:
        opt_sel, opt_metrics = _eval_single("no_residency", opt_out_run)
        if default_sel is not None and opt_sel is not None and opt_sel != default_sel:
            errors.append(
                f"B2: selected PERF-08 signal diverged between default ({default_sel}) "
                f"and no_residency ({opt_sel})"
            )
        verdict["opt_out_selected_perf08_signal"] = opt_sel
        verdict["opt_out_power_info_kern_return"] = opt_metrics.get("power_info_kern_return")
        verdict["opt_out_decode_task_gpu_utilisation_delta"] = opt_metrics.get(
            "decode_task_gpu_utilisation_delta"
        )
        verdict["opt_out_idle_pre_decode_task_gpu_utilisation_delta"] = opt_metrics.get(
            "idle_pre_decode_task_gpu_utilisation_delta"
        )
        verdict["opt_out_idle_post_decode_task_gpu_utilisation_delta"] = opt_metrics.get(
            "idle_post_decode_task_gpu_utilisation_delta"
        )
        verdict["opt_out_decode_mtl_gpu_time_ms"] = opt_metrics.get("decode_mtl_gpu_time_ms")
        verdict["opt_out_decode_mtl_cmd_buf_count"] = opt_metrics.get("decode_mtl_cmd_buf_count")
        verdict["opt_out_idle_pre_decode_mtl_gpu_time_ms"] = opt_metrics.get(
            "idle_pre_decode_mtl_gpu_time_ms"
        )
        verdict["opt_out_idle_pre_decode_mtl_cmd_buf_count"] = opt_metrics.get(
            "idle_pre_decode_mtl_cmd_buf_count"
        )
        verdict["opt_out_idle_post_decode_mtl_gpu_time_ms"] = opt_metrics.get(
            "idle_post_decode_mtl_gpu_time_ms"
        )
        verdict["opt_out_idle_post_decode_mtl_cmd_buf_count"] = opt_metrics.get(
            "idle_post_decode_mtl_cmd_buf_count"
        )

    if errors:
        verdict["selected_perf08_signal"] = None
    return len(errors) == 0, verdict, errors


def evaluate_device_placement(
    explicit_run: dict[str, Any],
    null_run: dict[str, Any],
    nores_run: dict[str, Any],
) -> tuple[bool, dict[str, Any], list[str]]:
    """Validate cb_eval placement execution and parity across [metal, NULL], NULL, and no-residency."""
    errors: list[str] = []
    explicit_place = explicit_run.get("placement") or {}
    null_place = null_run.get("placement") or {}
    nores_place = nores_run.get("placement") or {}

    for label, run, place in (
        ("metal_explicit", explicit_run, explicit_place),
        ("devices_null", null_run, null_place),
        ("no_residency", nores_run, nores_place),
    ):
        if run.get("status") != "ok" or run.get("logits_finite") is not True:
            errors.append(f"Placement ({label}): run failed or produced non-finite logits")
        if place.get("status") != 0:
            errors.append(f"Placement ({label}): cb_eval status is {place.get('status')}, expected 0")
        if int(place.get("total_nodes", 0)) <= 0:
            errors.append(f"Placement ({label}): total_nodes must be > 0")
        if int(place.get("mul_mat_mtl", 0)) <= 0 or int(place.get("mul_mat_cpu", 1)) != 0:
            errors.append(f"Placement ({label}): expected all MUL_MAT nodes on MTL0 with 0 CPU")
        if int(place.get("deltanet_mtl", 0)) <= 0 or int(place.get("deltanet_cpu", 1)) != 0:
            errors.append(f"Placement ({label}): expected all DeltaNet nodes on MTL0 with 0 CPU")

    for other_label, other_place in (("devices_null", null_place), ("no_residency", nores_place)):
        for key in PLACEMENT_PARITY_KEYS:
            if explicit_place.get(key) != other_place.get(key):
                errors.append(
                    f"Placement parity mismatch on '{key}': metal_explicit={explicit_place.get(key)} "
                    f"vs {other_label}={other_place.get(key)}"
                )

    verdict = {
        "explicit_metal_device_list_supported": len(errors) == 0,
        "placement_parity_verified": len(errors) == 0,
        "metal_explicit_placement": explicit_place,
        "devices_null_placement": null_place,
        "no_residency_metal_explicit_placement": nores_place,
        "metal_explicit_decode_total_ms": round(float(explicit_run.get("decode_total_ms", 0.0)), 2),
        "devices_null_decode_total_ms": round(float(null_run.get("decode_total_ms", 0.0)), 2),
        "no_residency_decode_total_ms": round(float(nores_run.get("decode_total_ms", 0.0)), 2),
    }
    return len(errors) == 0, verdict, errors


def validate_a1_handoff_report(report: dict[str, Any]) -> list[str]:
    """Validate A1 machine-readable handoff artifact and re-verify embedded verdict invariants."""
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
        "appex_direct_parity",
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

    if report.get("hardware_model") != "Mac16,12":
        errors.append(
            f"A1: hardware_model must be 'Mac16,12' (floor-mac), got '{report.get('hardware_model')}'"
        )
    if report.get("llama_tag") != "b12110":
        errors.append(f"A1: llama_tag must be 'b12110', got '{report.get('llama_tag')}'")

    if report.get("b1_passed") is not True:
        errors.append("A1: b1_passed must be true")
    if report.get("b2_passed") is not True:
        errors.append("A1: b2_passed must be true")

    wired = report.get("wired_memory_verdict")
    if isinstance(wired, dict):
        if wired.get("macos_xpc_cap_mib") != MACOS_XPC_HARD_CAP_MIB:
            errors.append(f"A1: macos_xpc_cap_mib must remain {MACOS_XPC_HARD_CAP_MIB}")
        for peak_key in ("default_peak_footprint_mib", "opt_out_peak_footprint_mib"):
            peak = _require_finite_number(wired, peak_key, "A1 (wired)", errors)
            if peak is not None and (peak <= 0.0 or peak > MACOS_XPC_HARD_CAP_MIB):
                errors.append(
                    f"A1: {peak_key}={peak} outside (0, {MACOS_XPC_HARD_CAP_MIB}] MiB cap"
                )
        if wired.get("default_residency_sets_created") is not True or (
            wired.get("default_residency_sets_disabled_opt_out") is not False
        ):
            errors.append("A1: default variant runtime residency flags invalid")
        if wired.get("opt_out_residency_sets_created") is not False or (
            wired.get("opt_out_residency_sets_disabled_opt_out") is not True
        ):
            errors.append("A1: opt-out variant runtime residency flags invalid")
        selected = wired.get("selected_variant_for_069")
        if selected == "no-residency":
            steady = _require_finite_number(
                wired, "opt_out_wired_delta_after_idle_200s_mib", "A1 (wired)", errors
            )
            if steady is not None and steady > STEADY_LEDGER_BUDGET_MIB:
                errors.append(
                    f"A1: selected no-residency steady wired {steady} > {STEADY_LEDGER_BUDGET_MIB}"
                )
        elif selected == "default":
            steady = _require_finite_number(
                wired, "default_wired_delta_after_idle_200s_mib", "A1 (wired)", errors
            )
            if steady is not None and steady > STEADY_LEDGER_BUDGET_MIB:
                errors.append(
                    f"A1: selected default steady wired {steady} > {STEADY_LEDGER_BUDGET_MIB}"
                )
        else:
            errors.append(f"A1: invalid selected_variant_for_069 '{selected}'")

    gpu = report.get("gpu_signal_verdict")
    if isinstance(gpu, dict):
        sig = gpu.get("selected_perf08_signal")
        opt_sig = gpu.get("opt_out_selected_perf08_signal")
        if sig not in ("task_power_info_v2", "mtl_command_buffer_gpu_time"):
            errors.append(f"A1: invalid selected_perf08_signal '{sig}'")
        else:
            if opt_sig != sig:
                errors.append(
                    f"A1: opt_out_selected_perf08_signal '{opt_sig}' must match "
                    f"selected_perf08_signal '{sig}'"
                )
            if sig == "mtl_command_buffer_gpu_time":
                decode_ms = _require_finite_number(
                    gpu, "decode_mtl_gpu_time_ms", "A1 (gpu)", errors
                )
                if decode_ms is not None and decode_ms <= 0.0:
                    errors.append("A1: decode_mtl_gpu_time_ms must be > 0 for mtl signal")
                pre_idle = _require_finite_number(
                    gpu, "idle_pre_decode_mtl_gpu_time_ms", "A1 (gpu)", errors
                )
                post_idle = _require_finite_number(
                    gpu, "idle_post_decode_mtl_gpu_time_ms", "A1 (gpu)", errors
                )
                if pre_idle != 0.0 or post_idle != 0.0:
                    errors.append("A1: idle MTL GPU time must be 0.0")
                opt_ms = _require_finite_number(
                    gpu, "opt_out_decode_mtl_gpu_time_ms", "A1 (gpu)", errors
                )
                if opt_ms is not None and opt_ms <= 0.0:
                    errors.append("A1: opt_out_decode_mtl_gpu_time_ms must be > 0")
                opt_pre = _require_finite_number(
                    gpu, "opt_out_idle_pre_decode_mtl_gpu_time_ms", "A1 (gpu)", errors
                )
                opt_post = _require_finite_number(
                    gpu, "opt_out_idle_post_decode_mtl_gpu_time_ms", "A1 (gpu)", errors
                )
                if opt_pre != 0.0 or opt_post != 0.0:
                    errors.append("A1: opt-out idle MTL GPU time must be 0.0")
            elif sig == "task_power_info_v2":
                decode_pwr = _require_finite_number(
                    gpu, "decode_task_gpu_utilisation_delta", "A1 (gpu)", errors
                )
                if decode_pwr is not None and decode_pwr <= 0.0:
                    errors.append(
                        "A1: decode_task_gpu_utilisation_delta must be > 0 for task_power_info_v2"
                    )
                pre_pwr = _require_finite_number(
                    gpu, "idle_pre_decode_task_gpu_utilisation_delta", "A1 (gpu)", errors
                )
                post_pwr = _require_finite_number(
                    gpu, "idle_post_decode_task_gpu_utilisation_delta", "A1 (gpu)", errors
                )
                if pre_pwr != 0.0 or post_pwr != 0.0:
                    errors.append("A1: idle task_gpu_utilisation_delta must be 0")
                opt_pwr = _require_finite_number(
                    gpu, "opt_out_decode_task_gpu_utilisation_delta", "A1 (gpu)", errors
                )
                if opt_pwr is not None and opt_pwr <= 0.0:
                    errors.append("A1: opt_out_decode_task_gpu_utilisation_delta must be > 0")
                opt_pre_pwr = _require_finite_number(
                    gpu, "opt_out_idle_pre_decode_task_gpu_utilisation_delta", "A1 (gpu)", errors
                )
                opt_post_pwr = _require_finite_number(
                    gpu, "opt_out_idle_post_decode_task_gpu_utilisation_delta", "A1 (gpu)", errors
                )
                if opt_pre_pwr != 0.0 or opt_post_pwr != 0.0:
                    errors.append("A1: opt-out idle task_gpu_utilisation_delta must be 0")

    appex_parity = report.get("appex_direct_parity")
    if isinstance(appex_parity, dict):
        if appex_parity.get("status") != "ok" or appex_parity.get("sandbox_entitled") is not True:
            errors.append("A1: appex_direct_parity must record status='ok' and sandbox_entitled=true")
        appex_mtl = _require_finite_number(
            appex_parity, "decode_mtl_gpu_time_ms", "A1 (appex_direct)", errors
        )
        if appex_mtl is not None and appex_mtl <= 0.0:
            errors.append("A1: appex_direct_parity.decode_mtl_gpu_time_ms must be > 0")
        appex_pre = _require_finite_number(
            appex_parity, "idle_pre_decode_mtl_gpu_time_ms", "A1 (appex_direct)", errors
        )
        appex_post = _require_finite_number(
            appex_parity, "idle_post_decode_mtl_gpu_time_ms", "A1 (appex_direct)", errors
        )
        if appex_pre != 0.0 or appex_post != 0.0:
            errors.append("A1: appex_direct_parity idle MTL GPU times must be 0.0")

    shader = report.get("shader_compile_verdict")
    if isinstance(shader, dict):
        cold_ms = _require_finite_number(
            shader, "cold_pristine_cache_shader_compile_ms", "A1 (shader)", errors
        )
        if cold_ms is not None and cold_ms <= 0.0:
            errors.append("A1: cold_pristine_cache_shader_compile_ms must be > 0")
        total_ms = _require_finite_number(shader, "warm_restart_total_ms", "A1 (shader)", errors)
        max_ms = _require_finite_number(shader, "warm_restart_total_max_ms", "A1 (shader)", errors)
        if total_ms is not None and max_ms is not None:
            expected_plan_b = total_ms >= WARM_RESTART_MAX_MS or max_ms >= WARM_RESTART_MAX_MS
            if shader.get("plan_b_precompiled_shaders_required") is not expected_plan_b:
                errors.append("A1: plan_b_precompiled_shaders_required inconsistent with warm totals")

    devices = report.get("device_list_verdict")
    if isinstance(devices, dict):
        for place_key in (
            "metal_explicit_placement",
            "devices_null_placement",
            "no_residency_metal_explicit_placement",
        ):
            place = devices.get(place_key)
            if not isinstance(place, dict) or place.get("status") != 0:
                errors.append(f"A1: {place_key}.status must be 0")
            elif (
                int(place.get("total_nodes", 0)) <= 0
                or int(place.get("mul_mat_mtl", 0)) <= 0
                or int(place.get("deltanet_mtl", 0)) <= 0
            ):
                errors.append(f"A1: {place_key} missing positive MTL node counts")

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
