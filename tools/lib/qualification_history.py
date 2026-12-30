"""Extract commit-bound 078 qualification metrics into HIST-01/PERF-11 history values (078a)."""

from __future__ import annotations

import hashlib
import statistics
from pathlib import Path
from typing import Any

from .metrics_history_git import SHA40_RE, resolve_effective_measured_commit
from .metrics_history_record import compute_noise_band_pct

MIB = float(1024 * 1024)
QUALIFICATION_BUILD_KINDS: dict[str, tuple[str, str, str]] = {
    # build -> (profile, expected_device_class, workload_prefix)
    "ios-cpu-blas": ("ios-decision", "floor-mobile", "bench:ios-qualification"),
    "macos-metal": ("macos-decision", "floor-mac", "bench:macos-metal-qualification"),
    "macos-cpu-ref": ("macos-decision", "floor-mac", "bench:macos-cpu-ref-qualification"),
}
SLICE_BY_BUILD: dict[str, str] = {
    "ios-cpu-blas": "ios-arm64",
    "macos-metal": "macos-arm64",
    "macos-cpu-ref": "macos-arm64",
}


def _noise_band(samples: list[float]) -> tuple[float | str, str | None]:
    if len(samples) >= 3:
        band = compute_noise_band_pct(samples)
        if band == "none":
            return "none", "median is 0 across runs"
        return band, None
    return "none", "fewer than 3 runs available for noise band"


def _with_bounds(
    row: dict[str, Any], samples: list[float], *, decimals: int = 2
) -> dict[str, Any]:
    if samples:
        row["min_value"] = round(min(samples), decimals)
        row["max_value"] = round(max(samples), decimals)
    band, reason = _noise_band(samples)
    row["threshold_pct"] = band
    if reason is not None:
        row["threshold_reason"] = reason
    return row


def _extract_completion_latency_samples(
    completions: list[dict[str, Any]],
    *,
    fixture_profile: str,
    state_length_kind: str,
    question_count: int,
    field: str,
) -> list[float]:
    samples: list[float] = []
    for run in completions:
        for row in run.get("latencyRows", []):
            if (
                row.get("fixtureProfile") == fixture_profile
                and row.get("stateLengthKind") == state_length_kind
                and int(row.get("questionCount", -1)) == question_count
                and row.get(field) is not None
            ):
                samples.append(float(row[field]))
    return samples


def _build_default_command(build: str) -> str:
    if build == "ios-cpu-blas":
        return (
            'tools/device-lock acquire --device floor-mobile -- '
            'python3 bench/qualification/ios/run_ios_qualification.py '
            '--build-dir "$OUT_DIR/ios-qual-build" '
            '--raw-out-dir "$OUT_DIR/ios-qual-raw" '
            '--out-json "$OUT_DIR/ios-qual-summary.json"'
        )
    return (
        'tools/device-lock acquire --device floor-mac -- '
        'python3 bench/qualification/macos/run_macos_qualification.py '
        '--build-dir "$OUT_DIR/mac-qual-build" '
        '--raw-out-dir "$OUT_DIR/mac-qual-raw" '
        '--out-json "$OUT_DIR/mac-qual-summary.json"'
    )


def _check_provenance(
    report_data: dict[str, Any],
    *,
    bundle_bytes: bytes | None,
    build_prov: dict[str, Any] | None,
    expected_commit: str,
    root: Path | None,
) -> None:
    report_commit = str(report_data.get("source_commit") or "").strip()
    if not SHA40_RE.match(report_commit):
        raise ValueError(
            "HIST-01: qualification report 'source_commit' "
            f"('{report_commit or 'missing'}') must be a full 40-char lowercase git SHA"
        )
    eff_commit = report_commit
    if report_commit != expected_commit and root is not None:
        resolved, _ = resolve_effective_measured_commit(root, head=report_commit)
        if resolved is not None:
            eff_commit = resolved
    if eff_commit != expected_commit:
        raise ValueError(
            f"HIST-01: qualification report source_commit ('{report_commit}') "
            f"!= --measured-commit '{expected_commit}'"
        )
    if bundle_bytes is not None:
        expected_bundle_sha = str(report_data.get("bundle_sha256") or "").strip()
        actual_bundle_sha = hashlib.sha256(bundle_bytes).hexdigest()
        if expected_bundle_sha and actual_bundle_sha != expected_bundle_sha:
            raise ValueError(
                f"HIST-01: qualification bundle SHA-256 ('{actual_bundle_sha}') "
                f"!= report bundle_sha256 ('{expected_bundle_sha}')"
            )
    if isinstance(build_prov, dict):
        prov_commit = str(build_prov.get("source_commit") or "").strip()
        if prov_commit and prov_commit != report_commit:
            raise ValueError(
                f"HIST-01: build_provenance.source_commit ('{prov_commit}') "
                f"!= report source_commit ('{report_commit}')"
            )


def _extract_bundle_completions(
    bundle_data: dict[str, Any] | None, build: str
) -> tuple[list[dict[str, Any]], dict[str, Any] | None]:
    if not isinstance(bundle_data, dict):
        return [], None
    key_map = {
        "ios-cpu-blas": "iosRecord",
        "macos-metal": "macMetalRecord",
        "macos-cpu-ref": "macCPUReferenceRecord",
    }
    rec = bundle_data.get(key_map[build])
    if not isinstance(rec, dict):
        return [], None
    completions = rec.get("completions")
    return (completions if isinstance(completions, list) else []), rec


def _extract_observed_envelope(
    bundle_rec: dict[str, Any] | None, section: dict[str, Any]
) -> dict[str, Any] | None:
    if isinstance(bundle_rec, dict):
        mapping = {
            "n_ctx": bundle_rec.get("nCtx"),
            "n_batch": bundle_rec.get("nBatch"),
            "n_ubatch": bundle_rec.get("nUbatch"),
            "n_threads": bundle_rec.get("nThreads"),
            "n_seq_max": bundle_rec.get("nSeqMax"),
            "n_outputs_max": bundle_rec.get("nOutputsMax"),
            "state_reuse": bundle_rec.get("stateReuse"),
        }
        cleaned = {k: v for k, v in mapping.items() if v is not None}
        if cleaned:
            return cleaned
    sec_env = section.get("envelope")
    return dict(sec_env) if isinstance(sec_env, dict) and sec_env else None


def _extract_latency_rows(
    *,
    summary_rows: list[dict[str, Any]],
    completions: list[dict[str, Any]],
    primary_q: int,
    base_meta: dict[str, str],
    outcome: str,
) -> list[dict[str, Any]]:
    rows_out: list[dict[str, Any]] = []
    lat_specs = (
        ("item_latency_p50_ms", "p50", "median_item_p50_ms", "p50ItemMS"),
        ("item_latency_p95_ms", "p95", "max_item_p95_ms", "p95ItemMS"),
        ("state_prefill_p95_ms", "p95", "max_prefill_p95_ms", "prefillP95MS"),
        ("decode_ms", "p95", "max_per_question_p95_ms", "perQuestionP95MS"),
    )
    for summary in summary_rows:
        if not isinstance(summary, dict):
            continue
        fp = str(summary.get("fixture_profile") or "").strip()
        sk = str(summary.get("state_length_kind") or "").strip()
        qc = int(summary.get("question_count", -1))
        if not fp or not sk or qc <= 0:
            continue
        is_primary = fp == "typical" and sk == "window_pl" and qc == primary_q
        if not is_primary and sk != "window_pl":
            continue
        row_workload = base_meta["workload"] if is_primary else f"{base_meta['workload']}:{fp}_{sk}_q{qc}"
        for metric_name, stat, summary_key, run_field in lat_specs:
            if summary.get(summary_key) is None:
                continue
            samples = _extract_completion_latency_samples(
                completions,
                fixture_profile=fp,
                state_length_kind=sk,
                question_count=qc,
                field=run_field,
            )
            lat_val = (
                round(float(statistics.median(samples)), 2)
                if samples
                else round(float(summary[summary_key]), 2)
            )
            lat_row: dict[str, Any] = {
                **base_meta,
                "workload": row_workload,
                "metric": metric_name,
                "statistic": stat,
                "unit": "ms",
                "value": lat_val,
                "outcome": outcome,
            }
            rows_out.append(_with_bounds(lat_row, samples, decimals=2))
    return rows_out


def extract_qualification_values(
    report_data: dict[str, Any],
    bundle_data: dict[str, Any] | None,
    *,
    build: str,
    command: str | None,
    expected_commit: str,
    expected_device_or_host: str,
    root: Path | None = None,
    bundle_bytes: bytes | None = None,
) -> tuple[list[dict[str, Any]], str | None, dict[str, str], dict[str, Any] | None, dict[str, str] | None]:
    """Extract 078 qualification values, observed envelope, and runtime digest for one (device, build)."""
    if build not in QUALIFICATION_BUILD_KINDS:
        raise ValueError(
            f"HIST-01: unsupported qualification build '{build}' "
            f"(expected one of {sorted(QUALIFICATION_BUILD_KINDS)})"
        )
    profile, expected_dev, workload = QUALIFICATION_BUILD_KINDS[build]
    if expected_dev == "floor-mobile":
        if expected_device_or_host not in ("floor-mobile", "floor-ipad", "floor-iphone"):
            raise ValueError(
                f"HIST-01: build '{build}' requires mobile floor device class, got '{expected_device_or_host}'"
            )
    elif expected_device_or_host != expected_dev:
        raise ValueError(
            f"HIST-01: build '{build}' requires '{expected_dev}', got '{expected_device_or_host}'"
        )

    completions, bundle_rec = _extract_bundle_completions(bundle_data, build)
    verdict = report_data.get("verdict") or {}

    if build == "ios-cpu-blas":
        section = report_data.get("floor_mobile") or {}
        metrics_sec = section.get("metrics") or {}
        build_prov = section.get("build_provenance")
        qualified = bool(verdict.get("iosQualified"))
        primary_q = 3
        hw_model = str(section.get("hardware_model") or "").strip() or None
        os_name = "iPadOS" if (hw_model or "").startswith("iPad") else "iOS"
        os_ver = {
            "name": os_name,
            "version": str(section.get("os_version") or "unknown").strip(),
            "build": str(section.get("os_build") or "unknown").strip(),
        }
    else:
        section = report_data.get("floor_mac") or {}
        subkey = "metal" if build == "macos-metal" else "cpu_reference"
        prov_key = "metal_build_provenance" if build == "macos-metal" else "cpu_ref_build_provenance"
        metrics_sec = section.get(subkey) or {}
        build_prov = section.get(prov_key)
        qualified = bool(verdict.get("macQualified"))
        primary_q = 9
        hw_model = str(section.get("hardware_model") or "").strip() or None
        os_ver = {
            "name": "macOS",
            "version": str(section.get("os_version") or "unknown").strip(),
            "build": str(section.get("os_build") or "unknown").strip(),
        }

    _check_provenance(
        report_data,
        bundle_bytes=bundle_bytes,
        build_prov=build_prov if isinstance(build_prov, dict) else None,
        expected_commit=expected_commit,
        root=root,
    )
    if not metrics_sec:
        raise ValueError(f"HIST-01: qualification report missing metrics section for build '{build}'")

    resolved_cmd = (command or "").strip() or _build_default_command(build)
    base_meta = {"profile": profile, "workload": workload, "command": resolved_cmd}
    outcome = "pass" if qualified else "fail"
    values: list[dict[str, Any]] = []

    peak_samples = [
        round(float(c["peakFootprintBytes"]) / MIB, 2)
        for c in completions
        if isinstance(c, dict) and c.get("peakFootprintBytes") is not None
    ]
    load_inc_samples = [
        float(int(c["peakFootprintBytes"]) - int(c["idleBaselineBytes"]))
        for c in completions
        if isinstance(c, dict)
        and c.get("peakFootprintBytes") is not None
        and c.get("idleBaselineBytes") is not None
    ]
    load_ms_samples = [
        float(c["loadMS"])
        for c in completions
        if isinstance(c, dict) and c.get("loadMS") is not None
    ]

    if metrics_sec.get("max_peak_mib") is not None:
        peak_val = (
            round(float(statistics.median(peak_samples)), 2)
            if peak_samples
            else round(float(metrics_sec["max_peak_mib"]), 2)
        )
        values.append(
            _with_bounds(
                {**base_meta, "metric": "engine_peak_mib", "statistic": "peak", "unit": "MiB", "value": peak_val, "outcome": outcome},
                peak_samples,
                decimals=2,
            )
        )

    if metrics_sec.get("engine_load_increment_bytes") is not None:
        inc_val = (
            int(round(statistics.median(load_inc_samples)))
            if load_inc_samples
            else int(metrics_sec["engine_load_increment_bytes"])
        )
        values.append(
            _with_bounds(
                {**base_meta, "metric": "engine_load_increment_bytes", "statistic": "max", "unit": "bytes", "value": inc_val, "outcome": outcome},
                load_inc_samples,
                decimals=0,
            )
        )

    if metrics_sec.get("cap_headroom_mib") is not None:
        values.append(
            {
                **base_meta,
                "metric": "cap_headroom_mib",
                "statistic": "min",
                "unit": "MiB",
                "value": round(float(metrics_sec["cap_headroom_mib"]), 2),
                "threshold_pct": "none",
                "threshold_reason": "derived headroom from peak footprint",
                "outcome": outcome,
            }
        )

    if build == "ios-cpu-blas" and metrics_sec.get("jetsam_headroom_mib") is not None:
        values.append(
            {
                **base_meta,
                "metric": "jetsam_headroom_mib",
                "statistic": "min",
                "unit": "MiB",
                "value": round(float(metrics_sec["jetsam_headroom_mib"]), 2),
                "threshold_pct": "none",
                "threshold_reason": "derived headroom from peak footprint",
                "outcome": outcome,
            }
        )

    if isinstance(build_prov, dict) and build_prov.get("gguf_bytes") is not None:
        values.append(
            {
                **base_meta,
                "metric": "artifact_bytes",
                "statistic": "exact",
                "unit": "bytes",
                "value": int(build_prov["gguf_bytes"]),
                "threshold_pct": 0,
                "outcome": outcome,
            }
        )

    if load_ms_samples:
        values.append(
            _with_bounds(
                {
                    **base_meta,
                    "metric": "model_load_ms",
                    "statistic": "median",
                    "unit": "ms",
                    "value": round(float(statistics.median(load_ms_samples)), 2),
                    "outcome": outcome,
                },
                load_ms_samples,
                decimals=2,
            )
        )

    values.extend(
        _extract_latency_rows(
            summary_rows=metrics_sec.get("latency_summary") or [],
            completions=completions,
            primary_q=primary_q,
            base_meta=base_meta,
            outcome=outcome,
        )
    )

    if build == "macos-metal":
        lifecycle = metrics_sec.get("lifecycle") or {}
        warm_totals = [float(x) for x in (lifecycle.get("warm_restart_totals_ms") or [])]
        if lifecycle.get("warm_restart_runs_2_3_max_ms") is not None:
            values.append(
                _with_bounds(
                    {
                        **base_meta,
                        "metric": "model_load_warm_ms",
                        "statistic": "max",
                        "unit": "ms",
                        "value": round(float(lifecycle["warm_restart_runs_2_3_max_ms"]), 2),
                        "outcome": outcome,
                    },
                    warm_totals[1:] if len(warm_totals) > 1 else warm_totals,
                )
            )
        if lifecycle.get("wired_delta_after_200s_mib") is not None:
            values.append(
                {
                    **base_meta,
                    "metric": "wired_memory_delta_mib",
                    "statistic": "exact",
                    "unit": "MiB",
                    "value": round(float(lifecycle["wired_delta_after_200s_mib"]), 2),
                    "threshold_pct": "none",
                    "threshold_reason": "single 200s idle lifecycle hold per qualification run",
                    "outcome": outcome,
                }
            )
        parity = section.get("metal_vs_cpu_filter_gate_parity") or {}
        if parity.get("max_abs_probability_diff") is not None:
            diff_val = float(parity["max_abs_probability_diff"])
            values.append(
                {
                    **base_meta,
                    "metric": "reference_delta",
                    "statistic": "max",
                    "unit": "prob",
                    "value": round(diff_val, 6),
                    "threshold_pct": 0,
                    "outcome": "pass" if diff_val <= 0.01 else "fail",
                }
            )

    if isinstance(bundle_rec, dict):
        sr = bundle_rec.get("stateReuseEvidence") or {}
        if "allFinite" in sr:
            all_finite = bool(sr["allFinite"])
            values.append(
                {
                    **base_meta,
                    "metric": "readout_all_finite",
                    "statistic": "exact",
                    "unit": "boolean",
                    "value": all_finite,
                    "threshold_pct": 0,
                    "outcome": "pass" if all_finite else "fail",
                }
            )
        if sr.get("maxAbsProbabilityDiff") is not None:
            sr_diff = float(sr["maxAbsProbabilityDiff"])
            values.append(
                {
                    **base_meta,
                    "metric": "state_reuse_delta",
                    "statistic": "max",
                    "unit": "prob",
                    "value": round(sr_diff, 6),
                    "threshold_pct": 0,
                    "outcome": "pass" if sr_diff <= 0.01 else "fail",
                }
            )

    stop_count = sum(
        1 for c in completions if isinstance(c, dict) and c.get("stopCondition") is not None
    )
    values.append(
        {
            **base_meta,
            "metric": "terminations",
            "statistic": "exact",
            "unit": "count",
            "value": stop_count,
            "threshold_pct": 0,
            "outcome": "pass" if stop_count == 0 else "fail",
        }
    )

    observed_envelope = _extract_observed_envelope(bundle_rec, section)
    observed_binary_sha256: dict[str, str] | None = None
    if isinstance(build_prov, dict) and build_prov.get("runtime_binary_sha256"):
        observed_binary_sha256 = {SLICE_BY_BUILD[build]: str(build_prov["runtime_binary_sha256"]).strip()}
    return values, hw_model, os_ver, observed_envelope, observed_binary_sha256
