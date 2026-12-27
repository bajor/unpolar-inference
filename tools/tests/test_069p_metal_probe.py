"""Offline unit tests for 069p probe evaluator, seeded deviations, and llama patcher."""

from __future__ import annotations

import importlib.util
import sys
import tempfile
import unittest
from pathlib import Path
from typing import Any

REPO_ROOT = Path(__file__).resolve().parents[2]
PROBE_DIR = REPO_ROOT / "bench" / "macos-metal-probe"


def _load_module(name: str, path: Path) -> Any:
    spec = importlib.util.spec_from_file_location(name, path)
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    spec.loader.exec_module(module)
    return module


EVAL = _load_module("evaluate_probe", PROBE_DIR / "evaluate_probe.py")
PATCH = _load_module("patch_llama_probe", PROBE_DIR / "patch_llama_probe.py")


def _sample_run(
    *,
    sandbox_entitled: bool = True,
    process_role: str = "xpc_in_appex",
    invoked_via: str = "safari_web_extension",
    wired_decode_mib: float = 120.0,
    wired_200s_mib: float = 40.0,
    idle_hold_seconds: int = 200,
    peak_mib: float = 228.5,
    load_ms: float = 165.0,
    shader_ms: float = 140.0,
    decode_power: int = 0,
    decode_mtl_ms: float = 180.5,
    decode_mtl_bufs: int = 12,
) -> dict[str, Any]:
    return {
        "status": "ok",
        "sandbox_entitled": sandbox_entitled,
        "process_role": process_role,
        "invoked_via": invoked_via,
        "logits_finite": True,
        "wired_delta_after_decode_mib": wired_decode_mib,
        "wired_delta_after_idle_200s_mib": wired_200s_mib,
        "idle_hold_seconds": idle_hold_seconds,
        "load_ms": load_ms,
        "shader_compile_ms": shader_ms,
        "snapshots": {
            "after_first_decode": {"peak_footprint_mib": peak_mib},
        },
        "gpu_signals": {
            "idle_pre_decode_task_gpu_utilisation_delta": 0,
            "idle_pre_decode_mtl_gpu_time_ms": 0.0,
            "idle_pre_decode_mtl_cmd_buf_count": 0,
            "decode_task_gpu_utilisation_delta": decode_power,
            "decode_mtl_gpu_time_ms": decode_mtl_ms,
            "decode_mtl_cmd_buf_count": decode_mtl_bufs,
            "idle_post_decode_task_gpu_utilisation_delta": 0,
            "idle_post_decode_mtl_gpu_time_ms": 0.0,
            "idle_post_decode_mtl_cmd_buf_count": 0,
        },
    }


class MacOSMetalProbeEvaluatorTests(unittest.TestCase):
    def test_b1_passes_sandboxed_runs_and_decides_opt_out_and_plan_b(self) -> None:
        cold_run = _sample_run(idle_hold_seconds=0, shader_ms=6100.0)
        default_run = _sample_run(wired_decode_mib=550.0, wired_200s_mib=390.0, shader_ms=15.0)
        opt_out_run = _sample_run(wired_decode_mib=620.0, wired_200s_mib=20.0)
        warm_runs = [_sample_run(idle_hold_seconds=0, load_ms=140.0, shader_ms=14.0)] * 3
        opt_out_warm_runs = [_sample_run(idle_hold_seconds=0, load_ms=280.0, shader_ms=20.0)] * 3

        passed, verdict, errors = EVAL.evaluate_b1_sandboxed_probe(
            default_run=default_run,
            opt_out_run=opt_out_run,
            warm_restart_runs=warm_runs,
            opt_out_warm_restart_runs=opt_out_warm_runs,
            cold_pristine_run=cold_run,
        )
        self.assertTrue(passed, errors)
        self.assertTrue(verdict["residency_set_opt_out_required"])
        self.assertEqual(verdict["selected_variant_for_069"], "no-residency")
        self.assertEqual(verdict["cold_pristine_cache_shader_compile_ms"], 6100.0)
        self.assertEqual(verdict["warm_restart_load_ms"], 280.0)
        self.assertFalse(verdict["plan_b_precompiled_shaders_required"])

    def test_b1_fails_closed_when_opt_out_also_exceeds_steady_budget_or_peak_cap(self) -> None:
        cold_run = _sample_run(idle_hold_seconds=0)
        default_run = _sample_run(wired_200s_mib=400.0)
        bad_opt_out = _sample_run(wired_200s_mib=350.0, peak_mib=760.0)
        warm_runs = [_sample_run(idle_hold_seconds=0)] * 3

        passed, verdict, errors = EVAL.evaluate_b1_sandboxed_probe(
            default_run=default_run,
            opt_out_run=bad_opt_out,
            warm_restart_runs=warm_runs,
            opt_out_warm_restart_runs=warm_runs,
            cold_pristine_run=cold_run,
        )
        self.assertFalse(passed)
        self.assertIsNone(verdict["selected_variant_for_069"])
        self.assertTrue(any("no_residency peak footprint" in e for e in errors))
        self.assertTrue(any("steady wired ledger budget" in e for e in errors))

    def test_b1_seeded_deviation_rejects_unsandboxed_cli_run(self) -> None:
        cli_run = _sample_run(
            sandbox_entitled=False,
            process_role="cli",
            invoked_via="cli",
        )
        warm_runs = [_sample_run(idle_hold_seconds=0)] * 3
        passed, _, errors = EVAL.evaluate_b1_sandboxed_probe(
            default_run=cli_run,
            opt_out_run=_sample_run(),
            warm_restart_runs=warm_runs,
            opt_out_warm_restart_runs=warm_runs,
            cold_pristine_run=_sample_run(idle_hold_seconds=0),
        )
        self.assertFalse(passed)
        self.assertTrue(any("sandbox_entitled" in e for e in errors))
        self.assertTrue(any("process_role" in e for e in errors))
        self.assertTrue(any("invoked_via" in e for e in errors))

    def test_b2_selects_task_power_or_deterministic_mtl_fallback(self) -> None:
        power_run = _sample_run(decode_power=4200, decode_mtl_ms=150.0, decode_mtl_bufs=8)
        ok_power, verdict_power, errs_power = EVAL.evaluate_b2_gpu_signal(power_run)
        self.assertTrue(ok_power, errs_power)
        self.assertEqual(verdict_power["selected_perf08_signal"], "task_power_info_v2")
        self.assertFalse(verdict_power["fallback_to_mtl_command_buffer"])

        fallback_run = _sample_run(decode_power=0, decode_mtl_ms=150.0, decode_mtl_bufs=8)
        ok_fb, verdict_fb, errs_fb = EVAL.evaluate_b2_gpu_signal(fallback_run)
        self.assertTrue(ok_fb, errs_fb)
        self.assertEqual(verdict_fb["selected_perf08_signal"], "mtl_command_buffer_gpu_time")
        self.assertTrue(verdict_fb["fallback_to_mtl_command_buffer"])

    def test_b2_seeded_deviation_rejects_all_zero_gpu_signals(self) -> None:
        zero_run = _sample_run(decode_power=0, decode_mtl_ms=0.0, decode_mtl_bufs=0)
        passed, verdict, errors = EVAL.evaluate_b2_gpu_signal(zero_run)
        self.assertFalse(passed)
        self.assertIsNone(verdict["selected_perf08_signal"])
        self.assertTrue(any("failed closed" in e for e in errors))

    def test_a1_rejects_local_paths_dirty_commit_and_missing_binary_digests(self) -> None:
        report = {
            "schema": 1,
            "task_id": "069p",
            "measured_at_utc": "2026-12-27T09:00:00Z",
            "probe_git_commit": "0123456789abcdef0123456789abcdef01234567",
            "probe_git_dirty": False,
            "hardware_model": "Mac16,12",
            "os_version": "26.5.2",
            "os_build": "25F84",
            "xcode_version": "26.6 (17F113)",
            "llama_tag": "b12110",
            "llama_tarball_sha256": "442a8ec2c5e8b8895175abfcede851964572370f0a56b33166c94905260da008",
            "libllama_default_sha256": "a" * 64,
            "libllama_no_residency_sha256": "b" * 64,
            "model_id": "basal-omni-pico-q8_0",
            "model_sha256": "f8ef7349c730fca055c01255cdaa5c7b94848285d634b61996bbde5835437354",
            "wired_memory_verdict": {"residency_set_opt_out_required": False},
            "gpu_signal_verdict": {"selected_perf08_signal": "mtl_command_buffer_gpu_time"},
            "shader_compile_verdict": {"plan_b_precompiled_shaders_required": False},
            "device_list_verdict": {"explicit_metal_device_list_supported": True},
            "xpc_sandbox_wiring_verdict": {"recommended_topology": "ext_xpc"},
            "b1_passed": True,
            "b2_passed": True,
        }
        self.assertEqual(EVAL.validate_a1_handoff_report(report), [])

        leaked = dict(report, note="/Users/example/local/path")
        self.assertTrue(
            any("machine-local" in e for e in EVAL.validate_a1_handoff_report(leaked))
        )
        dirty = dict(report, probe_git_dirty=True)
        self.assertTrue(
            any("probe_git_dirty" in e for e in EVAL.validate_a1_handoff_report(dirty))
        )
        bad_bin = dict(report, libllama_default_sha256="not-a-sha")
        self.assertTrue(
            any("libllama_default_sha256" in e for e in EVAL.validate_a1_handoff_report(bad_bin))
        )

    def test_patch_llama_probe_applies_cleanly_to_expected_targets(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            metal_dir = root / "ggml" / "src" / "ggml-metal"
            metal_dir.mkdir(parents=True)
            (metal_dir / "ggml-metal-device.m").write_text(
                f"{PATCH.RESIDENCY_TARGET}\n{PATCH.RSETS_LOG_TARGET}\n",
                encoding="utf-8",
            )
            (metal_dir / "ggml-metal-context.m").write_text(
                f"{PATCH.CONTEXT_IMPORT_TARGET}\n{PATCH.SYNC_MAIN_TARGET}\n{PATCH.SYNC_EXT_TARGET}\n",
                encoding="utf-8",
            )
            PATCH.patch_llama_source(root)
            dev_text = (metal_dir / "ggml-metal-device.m").read_text(encoding="utf-8")
            ctx_text = (metal_dir / "ggml-metal-context.m").read_text(encoding="utf-8")
            self.assertIn("UNPOLAR_PROBE_DISABLE_METAL_RESIDENCY_SETS", dev_text)
            self.assertIn("unpolar_probe_metal_gpu_time_ms", ctx_text)


if __name__ == "__main__":
    unittest.main()
