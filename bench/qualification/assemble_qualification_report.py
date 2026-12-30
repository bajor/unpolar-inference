#!/usr/bin/env python3
"""Assemble and evaluate the 078 physical-device qualification bundle and report."""

from __future__ import annotations

import argparse
import hashlib
import importlib
import json
import statistics
import subprocess
import sys
import unicodedata
from pathlib import Path
from typing import Any

MIB = float(1024 * 1024)


def _strip_ephemeral_keys(obj: Any) -> Any:
    """Remove transient loopback correlation keys before persisting public report JSON."""
    if isinstance(obj, dict):
        return {
            k: _strip_ephemeral_keys(v)
            for k, v in obj.items()
            if k != "run_token"
        }
    if isinstance(obj, list):
        return [_strip_ephemeral_keys(v) for v in obj]
    return obj


def _sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        while chunk := f.read(1024 * 1024):
            h.update(chunk)
    return h.hexdigest()


def _neutralize_special_tokens(text: str, tokenizer_json: Path) -> str:
    """Apply Format2Prompt's longest-first ZWSP neutralization for special tokens."""
    tok_doc = json.loads(tokenizer_json.read_text(encoding="utf-8"))
    patterns = sorted(
        {
            str(entry["content"])
            for entry in tok_doc.get("added_tokens", [])
            if entry.get("special") and entry.get("content")
        },
        key=len,
        reverse=True,
    )
    if not patterns or not text:
        return text
    out: list[str] = []
    i = 0
    n = len(text)
    while i < n:
        matched = None
        for pat in patterns:
            if text.startswith(pat, i):
                matched = pat
                break
        if matched is not None:
            out.append(matched[0])
            out.append("\u200b")
            out.append(matched[1:])
            i += len(matched)
        else:
            out.append(text[i])
            i += 1
    return "".join(out)


def _verify_tokenizer_rows_hf(
    tokenizer_json: Path,
    fixtures_json: Path,
    rows: list[dict[str, Any]],
) -> tuple[int, bool, list[str]]:
    """Verify device-recorded TOK-01 token IDs against Hugging Face tokenizers."""
    tokenizers_mod = importlib.import_module("tokenizers")
    tok = tokenizers_mod.Tokenizer.from_file(str(tokenizer_json))
    fixtures = json.loads(fixtures_json.read_text(encoding="utf-8"))
    states = fixtures.get("states", {})
    mismatches: list[str] = []
    for row in rows:
        state_key = str(row.get("stateKey", "unknown"))
        raw_text = str(states.get(state_key, ""))
        neutralized = _neutralize_special_tokens(raw_text, tokenizer_json)
        nfc = unicodedata.normalize("NFC", neutralized)
        hf_ids = [int(x) for x in tok.encode(nfc, add_special_tokens=False).ids]
        dev_count = int(row.get("tokenCount", -1))
        dev_first = [int(x) for x in row.get("firstTokenIDs", [])]
        dev_last = [int(x) for x in row.get("lastTokenIDs", [])]
        if (
            len(hf_ids) != dev_count
            or hf_ids[: len(dev_first)] != dev_first
            or hf_ids[-len(dev_last) :] != dev_last
        ):
            mismatches.append(
                f"{state_key}: device_count={dev_count} hf_count={len(hf_ids)}"
            )
    return len(rows), len(mismatches) == 0 and len(rows) > 0, mismatches


def _build_completion(raw: dict[str, Any]) -> dict[str, Any]:
    out: dict[str, Any] = {
        "runIndex": int(raw["runIndex"]),
        "pid": int(raw["pid"]),
        "processRole": str(raw["processRole"]),
        "placementProbeEnabled": bool(raw.get("placementProbeEnabled", False)),
        "idleBaselineBytes": int(raw["idleBaselineBytes"]),
        "peakFootprintBytes": int(raw["peakFootprintBytes"])
        if raw.get("peakFootprintBytes") is not None
        else None,
        "kernelLimitBytes": int(raw["kernelLimitBytes"]),
        "loadMS": float(raw["loadMS"]),
        "steps": raw["steps"],
        "latencyRows": raw["latencyRows"],
        "stopCondition": raw.get("stopCondition"),
        "retryCount": int(raw.get("retryCount", 0)),
        "optionProbabilities": raw.get("optionProbabilities", []),
    }
    for opt_key in ("mtlDecodeGPUTimeMS", "mtlIdlePreGPUTimeMS", "mtlIdlePostGPUTimeMS"):
        if opt_key in raw and raw[opt_key] is not None:
            out[opt_key] = float(raw[opt_key])
    return out


def _build_placement(raw: dict[str, Any]) -> dict[str, Any]:
    return {
        "pid": int(raw["pid"]),
        "processRole": str(raw["processRole"]),
        "placementProbeEnabled": bool(raw.get("placementProbeEnabled", True)),
        "metalDeviceName": raw.get("metalDeviceName"),
        "totalNodes": int(raw["totalNodes"]),
        "metalNodes": int(raw["metalNodes"]),
        "cpuNodes": int(raw["cpuNodes"]),
        "mulMatMetal": int(raw["mulMatMetal"]),
        "mulMatCPU": int(raw["mulMatCPU"]),
    }


def _aggregate_latency_summary(completions: list[dict[str, Any]]) -> list[dict[str, Any]]:
    grouped: dict[tuple[str, str, int], list[dict[str, Any]]] = {}
    for run in completions:
        for row in run.get("latencyRows", []):
            key = (
                str(row["fixtureProfile"]),
                str(row["stateLengthKind"]),
                int(row["questionCount"]),
            )
            grouped.setdefault(key, []).append(row)

    summary: list[dict[str, Any]] = []
    for (fixture_profile, state_kind, q_count), rows in sorted(grouped.items()):
        summary.append(
            {
                "fixture_profile": fixture_profile,
                "state_length_kind": state_kind,
                "question_count": q_count,
                "runs": len(rows),
                "median_item_p50_ms": round(
                    statistics.median(float(r["p50ItemMS"]) for r in rows), 2
                ),
                "max_item_p95_ms": round(max(float(r["p95ItemMS"]) for r in rows), 2),
                "median_prefill_p50_ms": round(
                    statistics.median(float(r["prefillP50MS"]) for r in rows), 2
                ),
                "max_prefill_p95_ms": round(
                    max(float(r["prefillP95MS"]) for r in rows), 2
                ),
                "median_per_question_p50_ms": round(
                    statistics.median(float(r["perQuestionP50MS"]) for r in rows), 2
                ),
                "max_per_question_p95_ms": round(
                    max(float(r["perQuestionP95MS"]) for r in rows), 2
                ),
            }
        )
    return summary


def _compute_filter_gate_parity(
    metal_probs: list[list[float]],
    cpu_probs: list[list[float]],
    threshold: float = 0.5,
) -> dict[str, Any]:
    total = min(len(metal_probs), len(cpu_probs))
    same_argmax = 0
    same_threshold = 0
    max_abs_diff = 0.0
    for m_row, c_row in zip(metal_probs[:total], cpu_probs[:total]):
        m_arg = max(range(len(m_row)), key=lambda i: m_row[i])
        c_arg = max(range(len(c_row)), key=lambda i: c_row[i])
        if m_arg == c_arg:
            same_argmax += 1
        if (m_row[0] >= threshold) == (c_row[0] >= threshold):
            same_threshold += 1
        for mp, cp in zip(m_row, c_row):
            max_abs_diff = max(max_abs_diff, abs(mp - cp))
    return {
        "compared_prompts": total,
        "argmax_matches": same_argmax,
        "threshold_0_5_matches": same_threshold,
        "max_abs_probability_diff": round(max_abs_diff, 6),
    }


def _build_ios_record(
    ios_raw: dict[str, Any],
    ios_tokenizer_json: Path,
    fixtures_json: Path,
) -> tuple[dict[str, Any], dict[str, Any]]:
    completions = [_build_completion(c) for c in ios_raw["completions"]]
    first_tok_rows = ios_raw["completions"][0].get("tokenizerRows", [])
    checked_count, all_matched, tok_mismatches = _verify_tokenizer_rows_hf(
        ios_tokenizer_json, fixtures_json, first_tok_rows
    )
    tok_mismatch_raw = ios_raw["tokenizer_mismatch"]
    state_reuse_raw = ios_raw["state_reuse_check"]
    kernel_limit_bytes = int(completions[0]["kernelLimitBytes"])
    record = {
        "profile": "ios-decision",
        "buildKind": "ios_cpu_blas",
        "deviceClass": "floor-mobile",
        "hardwareModel": str(ios_raw["hardware_model"]),
        "osVersion": str(ios_raw["os_version"]),
        "osBuild": str(ios_raw["os_build"]),
        "memoryUnit": "MiB",
        "capMiB": 124.0,
        "kernelLimitMiB": round(kernel_limit_bytes / MIB, 2),
        "nCtx": 1024,
        "nBatch": 512,
        "nUbatch": 64,
        "nThreads": 4,
        "nSeqMax": 2,
        "nOutputsMax": 2,
        "stateReuse": "sequence_copy",
        "completions": completions,
        "tokenizerEvidence": {
            "checkedRowCount": checked_count,
            "allTokenIDsMatchedReference": all_matched,
            "digestMismatchRefused": bool(tok_mismatch_raw.get("digestMismatchRefused")),
            "refusalReason": tok_mismatch_raw.get("refusalReason"),
        },
        "stateReuseEvidence": {
            "mode": str(state_reuse_raw.get("mode", "sequence_copy")),
            "comparedPromptCount": int(state_reuse_raw.get("comparedPromptCount", 0)),
            "maxAbsProbabilityDiff": float(state_reuse_raw.get("maxAbsProbabilityDiff", 1.0)),
            "allFinite": bool(state_reuse_raw.get("allFinite", False)),
        },
    }
    peak_bytes = max(int(c["peakFootprintBytes"]) for c in completions)
    idle_bytes = max(int(c["idleBaselineBytes"]) for c in completions)
    load_inc_bytes = max(
        int(c["peakFootprintBytes"]) - int(c["idleBaselineBytes"]) for c in completions
    )
    after_unload_mib = max(
        float(s["physFootprintMiB"])
        for c in completions
        for s in c["steps"]
        if s["step"] == "after_unload"
    )
    peak_mib = round(peak_bytes / MIB, 2)
    kernel_limit_mib = round(kernel_limit_bytes / MIB, 2)
    extra = {
        "marketing_name": str(ios_raw.get("marketing_name", "iPad Air 11-inch (M3)")),
        "pids": [int(c["pid"]) for c in completions],
        "max_peak_bytes": peak_bytes,
        "max_peak_mib": peak_mib,
        "cap_mib": 124.0,
        "cap_headroom_mib": round(124.0 - peak_mib, 2),
        "kernel_limit_mib": kernel_limit_mib,
        "jetsam_headroom_mib": round(kernel_limit_mib - peak_mib, 2),
        "max_idle_baseline_bytes": idle_bytes,
        "max_idle_baseline_mib": round(idle_bytes / MIB, 2),
        "engine_load_increment_bytes": load_inc_bytes,
        "engine_load_increment_mib": round(load_inc_bytes / MIB, 2),
        "max_post_unload_mib": round(after_unload_mib, 2),
        "tokenizer_mismatch_pid": int(tok_mismatch_raw.get("pid", 0)),
        "state_reuse_pid": int(state_reuse_raw.get("pid", 0)),
        "tokenizer_mismatches": tok_mismatches,
        "tokenizer_rows_checked": checked_count,
        "tokenizer_rows": first_tok_rows,
        "format2_type_results": ios_raw["completions"][0].get("format2TypeResults", []),
        "latency_summary": _aggregate_latency_summary(completions),
    }
    return record, extra


def _build_mac_record(
    mac_raw: dict[str, Any],
    variant_key: str,
    build_kind: str,
    stock_tokenizer_json: Path,
    fixtures_json: Path,
    include_lifecycle: bool,
) -> tuple[dict[str, Any], dict[str, Any]]:
    section = mac_raw[variant_key]
    completions = [_build_completion(c) for c in section["completions"]]
    first_tok_rows = section["completions"][0].get("tokenizerRows", [])
    checked_count, all_matched, tok_mismatches = _verify_tokenizer_rows_hf(
        stock_tokenizer_json, fixtures_json, first_tok_rows
    )
    tok_mismatch_raw = section["tokenizer_mismatch"]
    state_reuse_raw = section["state_reuse_check"]
    n_ubatch = int(mac_raw.get("n_ubatch", 128))
    kernel_limit_bytes = int(completions[0]["kernelLimitBytes"])
    record: dict[str, Any] = {
        "profile": "macos-decision",
        "buildKind": build_kind,
        "deviceClass": "floor-mac",
        "hardwareModel": str(mac_raw["hardware_model"]),
        "osVersion": str(mac_raw["os_version"]),
        "osBuild": str(mac_raw["os_build"]),
        "memoryUnit": "MiB",
        "capMiB": 730.0,
        "kernelLimitMiB": round(kernel_limit_bytes / MIB, 2),
        "nCtx": 2048,
        "nBatch": 512,
        "nUbatch": n_ubatch,
        "nThreads": 4,
        "nSeqMax": 2,
        "nOutputsMax": 2,
        "stateReuse": "sequence_copy",
        "completions": completions,
        "placementPass": _build_placement(section["placement_pass"]),
        "tokenizerEvidence": {
            "checkedRowCount": checked_count,
            "allTokenIDsMatchedReference": all_matched,
            "digestMismatchRefused": bool(tok_mismatch_raw.get("digestMismatchRefused")),
            "refusalReason": tok_mismatch_raw.get("refusalReason"),
        },
        "stateReuseEvidence": {
            "mode": str(state_reuse_raw.get("mode", "sequence_copy")),
            "comparedPromptCount": int(state_reuse_raw.get("comparedPromptCount", 0)),
            "maxAbsProbabilityDiff": float(state_reuse_raw.get("maxAbsProbabilityDiff", 1.0)),
            "allFinite": bool(state_reuse_raw.get("allFinite", False)),
        },
    }

    lifecycle_extra: dict[str, Any] = {}
    if include_lifecycle:
        lc = mac_raw["lifecycle_and_pressure"]
        s_start = lc["session_start"]
        during_p = lc["during_pressure_sample"]
        last_idle = lc["last_idle_sample"]
        shader_checks = [
            c.get("shader_check") for c in section["completions"] if c.get("shader_check")
        ]
        shader_ok = bool(shader_checks) and all(
            bool(sc.get("succeeded")) for sc in shader_checks
        )
        # Warm restarts are fresh-PID Metal runs 2..N (or all runs when cache is warm).
        warm_totals = [
            round(
                float((c.get("shader_check") or {}).get("compile_ms", 0.0))
                + float(c["loadMS"]),
                2,
            )
            for c in section["completions"]
        ]
        warm_after_first = warm_totals[1:] if len(warm_totals) > 1 else warm_totals
        record["macMemoryPressure"] = {
            "pressureCommand": str(lc["pressure_command"]),
            "survivedWithoutKill": during_p.get("status") == "ok"
            and last_idle.get("status") == "ok",
            "peakFootprintMiB": float(
                max(
                    float(during_p.get("peak_footprint_mib", 0.0)),
                    float(last_idle.get("peak_footprint_mib", 0.0)),
                )
            ),
            "wiredBeforeLoadMiB": float(s_start.get("wired_before_load_mib", 0.0)),
            "wiredAfterFirstItemMiB": float(
                s_start.get("wired_after_first_item_mib", 0.0)
            ),
            "wiredAfter200sIdleMiB": float(last_idle.get("host_wired_mib", 0.0)),
            "xpcPersistedAcrossAppexRecycle": bool(
                lc.get(
                    "xpc_persisted_across_appex_requests",
                    lc.get("xpc_persisted_across_appex_sigkill", False),
                )
            ),
            "warmRestartMaxMS": max(warm_after_first),
            "metalShaderCompileSucceededInSandbox": shader_ok,
        }
        lifecycle_extra = {
            "warm_restart_totals_ms": warm_totals,
            "warm_restart_runs_2_3_max_ms": max(warm_after_first),
            "shader_compile_ms": [
                float((c.get("shader_check") or {}).get("compile_ms", 0.0))
                for c in section["completions"]
            ],
            "load_ms": [float(c["loadMS"]) for c in section["completions"]],
            "pressure_command": str(lc["pressure_command"]),
            "session_start": s_start,
            "after_appex_recycle": lc.get("after_appex_recycle", {}),
            "during_pressure_sample": during_p,
            "idle_samples": lc.get("idle_samples", []),
            "session_unload": lc.get("session_unload", {}),
            "wired_delta_after_200s_mib": float(
                last_idle.get("wired_delta_vs_before_load_mib", 0.0)
            ),
        }

    peak_bytes = max(int(c["peakFootprintBytes"]) for c in completions)
    idle_bytes = max(int(c["idleBaselineBytes"]) for c in completions)
    load_inc_bytes = max(
        int(c["peakFootprintBytes"]) - int(c["idleBaselineBytes"]) for c in completions
    )
    peak_mib = round(peak_bytes / MIB, 2)
    extra = {
        "pids": [int(c["pid"]) for c in completions],
        "max_peak_bytes": peak_bytes,
        "max_peak_mib": peak_mib,
        "cap_mib": 730.0,
        "cap_headroom_mib": round(730.0 - peak_mib, 2),
        "max_idle_baseline_bytes": idle_bytes,
        "max_idle_baseline_mib": round(idle_bytes / MIB, 2),
        "engine_load_increment_bytes": load_inc_bytes,
        "engine_load_increment_mib": round(load_inc_bytes / MIB, 2),
        "tokenizer_mismatch_pid": int(tok_mismatch_raw.get("pid", 0)),
        "state_reuse_pid": int(state_reuse_raw.get("pid", 0)),
        "tokenizer_mismatches": tok_mismatches,
        "tokenizer_rows_checked": checked_count,
        "tokenizer_rows": first_tok_rows,
        "placement_pass": section["placement_pass"],
        "format2_type_results": section["completions"][0].get("format2TypeResults", []),
        "latency_summary": _aggregate_latency_summary(completions),
        "lifecycle": lifecycle_extra,
    }
    return record, extra


def main() -> int:
    parser = argparse.ArgumentParser(prog="assemble_qualification_report.py")
    parser.add_argument("--ios-summary", type=Path, required=True)
    parser.add_argument("--mac-summary", type=Path, required=True)
    parser.add_argument("--ios-tokenizer", type=Path, required=True)
    parser.add_argument("--mac-tokenizer", type=Path, required=True)
    parser.add_argument("--fixtures-json", type=Path, required=True)
    parser.add_argument("--bench-bin", type=Path, required=True)
    parser.add_argument("--out-dir", type=Path, required=True)
    parser.add_argument("--source-commit", default=None)
    args = parser.parse_args()

    source_commit = (args.source_commit or "").strip()
    if not source_commit:
        git_proc = subprocess.run(
            ["git", "rev-parse", "--verify", "HEAD^{commit}"],
            capture_output=True,
            text=True,
            check=False,
        )
        if git_proc.returncode == 0:
            source_commit = git_proc.stdout.strip()

    ios_raw = json.loads(args.ios_summary.read_text(encoding="utf-8"))
    mac_raw = json.loads(args.mac_summary.read_text(encoding="utf-8"))

    for label, raw in (("ios_summary", ios_raw), ("mac_summary", mac_raw)):
        raw_commit = str(raw.get("source_commit") or "").strip()
        if raw_commit and source_commit and raw_commit != source_commit:
            raise SystemExit(
                f"ERROR: {label} source_commit '{raw_commit}' does not match "
                f"assembly commit '{source_commit}' (refusing stale summary)"
            )
        if not source_commit and raw_commit:
            source_commit = raw_commit
        for prov_key in ("build_provenance", "metal_build_provenance", "cpu_ref_build_provenance"):
            prov = raw.get(prov_key)
            if isinstance(prov, dict):
                prov_commit = str(prov.get("source_commit") or "").strip()
                if prov_commit and source_commit and prov_commit != source_commit:
                    raise SystemExit(
                        f"ERROR: {label}.{prov_key}.source_commit '{prov_commit}' does not match "
                        f"assembly commit '{source_commit}' (refusing stale build)"
                    )

    ios_record, ios_extra = _build_ios_record(
        ios_raw, args.ios_tokenizer, args.fixtures_json
    )
    mac_metal_record, mac_metal_extra = _build_mac_record(
        mac_raw,
        "metal",
        "macos_metal",
        args.mac_tokenizer,
        args.fixtures_json,
        include_lifecycle=True,
    )
    mac_cpu_record, mac_cpu_extra = _build_mac_record(
        mac_raw,
        "cpu_reference",
        "macos_cpu_reference",
        args.mac_tokenizer,
        args.fixtures_json,
        include_lifecycle=False,
    )

    bundle = {
        "iosRecord": ios_record,
        "macMetalRecord": mac_metal_record,
        "macCPUReferenceRecord": mac_cpu_record,
    }

    args.out_dir.mkdir(parents=True, exist_ok=True)
    bundle_path = args.out_dir / "bundle.json"
    bundle_path.write_text(
        json.dumps(bundle, sort_keys=True, separators=(",", ":")) + "\n",
        encoding="utf-8",
    )

    eval_proc = subprocess.run(
        [str(args.bench_bin), "evaluate-qualification", "--input", str(bundle_path)],
        capture_output=True,
        text=True,
        check=False,
    )
    if not eval_proc.stdout.strip():
        sys.stderr.write(f"bench evaluate-qualification produced no stdout: {eval_proc.stderr}\n")
        return 1
    verdict = json.loads(eval_proc.stdout)

    metal_probs = mac_metal_record["completions"][0]["optionProbabilities"]
    cpu_probs = mac_cpu_record["completions"][0]["optionProbabilities"]
    filter_gate_parity = _compute_filter_gate_parity(metal_probs, cpu_probs)

    report = {
        "schema": 1,
        "ticket": "078",
        "source_commit": source_commit,
        "measured_at_utc": {
            "floor_mobile": ios_raw["measured_at_utc"],
            "floor_mac": mac_raw["measured_at_utc"],
        },
        "bundle_sha256": _sha256_file(bundle_path),
        "verdict": verdict,
        "floor_mobile": {
            "hardware_model": ios_raw["hardware_model"],
            "marketing_name": ios_extra["marketing_name"],
            "os_version": ios_raw["os_version"],
            "os_build": ios_raw["os_build"],
            "model": {
                "name": "pico-t",
                "gguf_filename": "pico-t-Q8_0.gguf",
                "gguf_sha256": "ba99856d723aa132568e8959fef94f52ba60a7cce51042c0b255d2c2ef3dd89e",
                "vocab_file_sha256": _sha256_file(args.ios_tokenizer),
            },
            "envelope": {
                "n_seq_max": 2,
                "n_ctx": 1024,
                "n_batch": 512,
                "n_ubatch": 64,
                "n_outputs_max": 2,
                "n_threads": 4,
                "state_reuse": "sequence_copy",
            },
            "metrics": _strip_ephemeral_keys(ios_extra),
            "build_provenance": ios_raw.get("build_provenance"),
        },
        "floor_mac": {
            "hardware_model": mac_raw["hardware_model"],
            "os_version": mac_raw["os_version"],
            "os_build": mac_raw["os_build"],
            "xcode_version": mac_raw["xcode_version"],
            "power_state": mac_raw["power_state"],
            "model": {
                "name": "basal-omni-pico-Q8_0",
                "gguf_filename": "basal-omni-pico-Q8_0.gguf",
                "gguf_sha256": "f8ef7349c730fca055c01255cdaa5c7b94848285d634b61996bbde5835437354",
                "vocab_file_sha256": _sha256_file(args.mac_tokenizer),
            },
            "envelope": {
                "n_seq_max": 2,
                "n_ctx": 2048,
                "n_batch": 512,
                "n_ubatch": int(mac_raw.get("n_ubatch", 128)),
                "n_outputs_max": 2,
                "n_threads": 4,
                "state_reuse": "sequence_copy",
            },
            "metal": _strip_ephemeral_keys(mac_metal_extra),
            "metal_build_provenance": mac_raw.get("metal_build_provenance"),
            "cpu_reference": _strip_ephemeral_keys(mac_cpu_extra),
            "cpu_ref_build_provenance": mac_raw.get("cpu_ref_build_provenance"),
            "metal_vs_cpu_filter_gate_parity": filter_gate_parity,
        },
    }
    report_path = args.out_dir / "report.json"
    report_path.write_text(
        json.dumps(report, sort_keys=True, separators=(",", ":")) + "\n",
        encoding="utf-8",
    )
    print(f"Wrote {bundle_path} and {report_path}")
    print(json.dumps(verdict, indent=2, sort_keys=True))
    return eval_proc.returncode


if __name__ == "__main__":
    raise SystemExit(main())
