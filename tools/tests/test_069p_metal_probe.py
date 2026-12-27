"""Offline unit tests for 069p probe evaluator, seeded deviations, and patcher (@task-069p @REQ-EFFICIENCY)."""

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
SUITE = _load_module("run_069p_suite", PROBE_DIR / "run_069p_suite.py")


def _sample_placement(*, status: int = 0, mul_mat_mtl: int = 199, deltanet_mtl: int = 36) -> dict[str, Any]:
    return {
        "status": status,
        "total_nodes": 1461 if status == 0 else 0,
        "mtl_nodes": 1459 if status == 0 else 0,
        "cpu_nodes": 2 if status == 0 else 0,
        "other_nodes": 0,
        "mul_mat_mtl": mul_mat_mtl,
        "mul_mat_cpu": 0,
        "deltanet_mtl": deltanet_mtl,
        "deltanet_cpu": 0,
        "get_rows_mtl": 38,
        "get_rows_cpu": 2,
    }


def _sample_run(
    *,
    sandbox_entitled: bool = True,
    process_role: str = "xpc_in_appex",
    invoked_via: str = "safari_web_extension",
    residency_created: bool = True,
    residency_disabled: bool = False,
    wired_load_mib: float = 100.0,
    wired_decode_mib: float = 120.0,
    wired_200s_mib: float = 40.0,
    idle_hold_seconds: int = 200,
    peak_mib: float = 228.5,
    load_ms: float = 165.0,
    shader_ms: float = 20.0,
    decode_power: int = 0,
    decode_mtl_ms: float = 180.5,
    decode_mtl_bufs: int = 12,
    placement: dict[str, Any] | None = None,
) -> dict[str, Any]:
    return {
        "status": "ok",
        "sandbox_entitled": sandbox_entitled,
        "process_role": process_role,
        "invoked_via": invoked_via,
        "logits_finite": True,
        "residency_sets_created": residency_created,
        "residency_sets_disabled_opt_out": residency_disabled,
        "wired_delta_after_load_mib": wired_load_mib,
        "wired_delta_after_decode_mib": wired_decode_mib,
        "wired_delta_after_idle_200s_mib": wired_200s_mib,
        "idle_hold_seconds": idle_hold_seconds,
        "load_ms": load_ms,
        "shader_compile_ms": shader_ms,
        "decode_total_ms": 240.0,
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
        "placement": placement if placement is not None else _sample_placement(),
    }


def _valid_a1_report() -> dict[str, Any]:
    return {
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
        "wired_memory_verdict": {
            "macos_xpc_cap_mib": 730.0,
            "default_peak_footprint_mib": 220.6,
            "opt_out_peak_footprint_mib": 217.9,
            "default_residency_sets_created": True,
            "default_residency_sets_disabled_opt_out": False,
            "opt_out_residency_sets_created": False,
            "opt_out_residency_sets_disabled_opt_out": True,
            "default_wired_delta_after_idle_200s_mib": 860.0,
            "opt_out_wired_delta_after_idle_200s_mib": -4.9,
            "residency_set_opt_out_required": True,
            "selected_variant_for_069": "no-residency",
        },
        "gpu_signal_verdict": {
            "selected_perf08_signal": "mtl_command_buffer_gpu_time",
            "opt_out_selected_perf08_signal": "mtl_command_buffer_gpu_time",
            "power_info_kern_return": 0,
            "opt_out_power_info_kern_return": 0,
            "decode_mtl_gpu_time_ms": 214.2,
            "idle_pre_decode_mtl_gpu_time_ms": 0.0,
            "idle_pre_decode_mtl_cmd_buf_count": 0,
            "idle_post_decode_mtl_gpu_time_ms": 0.0,
            "idle_post_decode_mtl_cmd_buf_count": 0,
            "opt_out_decode_mtl_gpu_time_ms": 219.4,
            "opt_out_idle_pre_decode_mtl_gpu_time_ms": 0.0,
            "opt_out_idle_pre_decode_mtl_cmd_buf_count": 0,
            "opt_out_idle_post_decode_mtl_gpu_time_ms": 0.0,
            "opt_out_idle_post_decode_mtl_cmd_buf_count": 0,
        },
        "appex_direct_parity": {
            "status": "ok",
            "sandbox_entitled": True,
            "decode_mtl_gpu_time_ms": 251.55,
            "idle_pre_decode_mtl_gpu_time_ms": 0.0,
            "idle_post_decode_mtl_gpu_time_ms": 0.0,
        },
        "shader_compile_verdict": {
            "cold_pristine_cache_shader_compile_ms": 4576.0,
            "warm_restart_total_ms": 272.1,
            "warm_restart_total_max_ms": 279.5,
            "plan_b_precompiled_shaders_required": False,
        },
        "device_list_verdict": {
            "explicit_metal_device_list_supported": True,
            "metal_explicit_placement": _sample_placement(),
            "devices_null_placement": _sample_placement(),
            "no_residency_metal_explicit_placement": _sample_placement(),
        },
        "xpc_sandbox_wiring_verdict": {"recommended_topology": "ext_xpc"},
        "b1_passed": True,
        "b2_passed": True,
    }


class MacOSMetalProbeEvaluatorTests(unittest.TestCase):
    def test_b1_passes_sandboxed_runs_and_decides_opt_out_and_plan_b(self) -> None:
        """@task-069p @REQ-EFFICIENCY B1 selects no-residency and computes end-to-end warm total."""
        cold_run = _sample_run(idle_hold_seconds=0, shader_ms=4576.0)
        default_run = _sample_run(wired_decode_mib=796.0, wired_200s_mib=869.0, shader_ms=18.0)
        opt_out_run = _sample_run(
            residency_created=False,
            residency_disabled=True,
            wired_load_mib=0.14,
            wired_decode_mib=812.0,
            wired_200s_mib=-4.9,
        )
        warm_runs = [_sample_run(idle_hold_seconds=0, load_ms=300.0, shader_ms=18.0)] * 3
        opt_out_warm_runs = [
            _sample_run(
                idle_hold_seconds=0,
                residency_created=False,
                residency_disabled=True,
                load_ms=253.0,
                shader_ms=19.0,
            )
        ] * 3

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
        self.assertEqual(verdict["cold_pristine_cache_shader_compile_ms"], 4576.0)
        self.assertEqual(verdict["warm_restart_total_ms"], 272.0)
        self.assertFalse(verdict["plan_b_precompiled_shaders_required"])

    def test_b1_triggers_plan_b_when_end_to_end_warm_sum_reaches_500ms(self) -> None:
        """@task-069p @REQ-EFFICIENCY B1 gates Plan B on shader_compile_ms + load_ms >= 500 ms."""
        cold_run = _sample_run(idle_hold_seconds=0, shader_ms=4500.0)
        default_run = _sample_run(wired_200s_mib=800.0)
        opt_out_run = _sample_run(
            residency_created=False, residency_disabled=True, wired_200s_mib=10.0
        )
        warm_runs = [_sample_run(idle_hold_seconds=0, load_ms=200.0, shader_ms=20.0)] * 3
        opt_out_warm_runs = [
            _sample_run(
                idle_hold_seconds=0,
                residency_created=False,
                residency_disabled=True,
                load_ms=300.0,
                shader_ms=300.0,
            )
        ] * 3

        passed, verdict, errors = EVAL.evaluate_b1_sandboxed_probe(
            default_run=default_run,
            opt_out_run=opt_out_run,
            warm_restart_runs=warm_runs,
            opt_out_warm_restart_runs=opt_out_warm_runs,
            cold_pristine_run=cold_run,
        )
        self.assertTrue(passed, errors)
        self.assertEqual(verdict["warm_restart_total_ms"], 600.0)
        self.assertTrue(verdict["plan_b_precompiled_shaders_required"])

    def test_b1_fails_closed_on_missing_wired_fields_or_variant_mismatch(self) -> None:
        """@task-069p @REQ-EFFICIENCY B1 fails closed if wired fields are missing or variant flags mismatch."""
        bad_default = _sample_run()
        del bad_default["wired_delta_after_idle_200s_mib"]
        wrong_opt_out = _sample_run(residency_created=True, residency_disabled=False)
        warm_runs = [_sample_run(idle_hold_seconds=0)] * 3
        opt_out_warm = [
            _sample_run(idle_hold_seconds=0, residency_created=False, residency_disabled=True)
        ] * 3

        passed, _, errors = EVAL.evaluate_b1_sandboxed_probe(
            default_run=bad_default,
            opt_out_run=wrong_opt_out,
            warm_restart_runs=warm_runs,
            opt_out_warm_restart_runs=opt_out_warm,
            cold_pristine_run=_sample_run(idle_hold_seconds=0),
        )
        self.assertFalse(passed)
        self.assertTrue(any("wired_delta_after_idle_200s_mib" in e for e in errors))
        self.assertTrue(any("runtime binary mismatch" in e for e in errors))

    def test_b1_fails_closed_when_opt_out_also_exceeds_steady_budget_or_peak_cap(self) -> None:
        """@task-069p @REQ-EFFICIENCY B1 fails closed if no-residency exceeds steady budget or 730 MiB cap."""
        cold_run = _sample_run(idle_hold_seconds=0)
        default_run = _sample_run(wired_200s_mib=400.0)
        bad_opt_out = _sample_run(
            residency_created=False, residency_disabled=True, wired_200s_mib=350.0, peak_mib=760.0
        )
        warm_runs = [_sample_run(idle_hold_seconds=0)] * 3
        opt_out_warm = [
            _sample_run(idle_hold_seconds=0, residency_created=False, residency_disabled=True)
        ] * 3

        passed, verdict, errors = EVAL.evaluate_b1_sandboxed_probe(
            default_run=default_run,
            opt_out_run=bad_opt_out,
            warm_restart_runs=warm_runs,
            opt_out_warm_restart_runs=opt_out_warm,
            cold_pristine_run=cold_run,
        )
        self.assertFalse(passed)
        self.assertIsNone(verdict["selected_variant_for_069"])
        self.assertTrue(any("no_residency peak footprint" in e for e in errors))
        self.assertTrue(any("steady wired ledger budget" in e for e in errors))

    def test_b1_seeded_deviation_rejects_unsandboxed_cli_run(self) -> None:
        """@task-069p @REQ-EFFICIENCY Seeded deviation: unsandboxed CLI run fails B1."""
        cli_run = _sample_run(
            sandbox_entitled=False,
            process_role="cli",
            invoked_via="cli",
        )
        warm_runs = [_sample_run(idle_hold_seconds=0)] * 3
        opt_out_warm = [
            _sample_run(idle_hold_seconds=0, residency_created=False, residency_disabled=True)
        ] * 3
        passed, _, errors = EVAL.evaluate_b1_sandboxed_probe(
            default_run=cli_run,
            opt_out_run=_sample_run(residency_created=False, residency_disabled=True),
            warm_restart_runs=warm_runs,
            opt_out_warm_restart_runs=opt_out_warm,
            cold_pristine_run=_sample_run(idle_hold_seconds=0),
        )
        self.assertFalse(passed)
        self.assertTrue(any("sandbox_entitled" in e for e in errors))
        self.assertTrue(any("process_role" in e for e in errors))
        self.assertTrue(any("invoked_via" in e for e in errors))

    def test_b2_selects_task_power_or_deterministic_mtl_fallback(self) -> None:
        """@task-069p @REQ-EFFICIENCY B2 validates PERF-08 signal across both variants."""
        power_run = _sample_run(decode_power=4200, decode_mtl_ms=150.0, decode_mtl_bufs=8)
        ok_power, verdict_power, errs_power = EVAL.evaluate_b2_gpu_signal(power_run)
        self.assertTrue(ok_power, errs_power)
        self.assertEqual(verdict_power["selected_perf08_signal"], "task_power_info_v2")
        self.assertFalse(verdict_power["fallback_to_mtl_command_buffer"])

        fallback_default = _sample_run(decode_power=0, decode_mtl_ms=150.0, decode_mtl_bufs=8)
        fallback_opt_out = _sample_run(decode_power=0, decode_mtl_ms=160.0, decode_mtl_bufs=8)
        ok_fb, verdict_fb, errs_fb = EVAL.evaluate_b2_gpu_signal(
            fallback_default, opt_out_run=fallback_opt_out
        )
        self.assertTrue(ok_fb, errs_fb)
        self.assertEqual(verdict_fb["selected_perf08_signal"], "mtl_command_buffer_gpu_time")
        self.assertEqual(verdict_fb["opt_out_decode_mtl_gpu_time_ms"], 160.0)
        self.assertTrue(verdict_fb["fallback_to_mtl_command_buffer"])

    def test_b2_seeded_deviation_rejects_all_zero_gpu_signals(self) -> None:
        """@task-069p @REQ-EFFICIENCY Seeded deviation: all-zero or missing idle GPU signals fail B2 closed."""
        zero_run = _sample_run(decode_power=0, decode_mtl_ms=0.0, decode_mtl_bufs=0)
        passed, verdict, errors = EVAL.evaluate_b2_gpu_signal(zero_run)
        self.assertFalse(passed)
        self.assertIsNone(verdict["selected_perf08_signal"])
        self.assertTrue(any("failed closed" in e for e in errors))

        missing_idle = _sample_run(decode_mtl_ms=150.0, decode_mtl_bufs=8)
        del missing_idle["gpu_signals"]["idle_pre_decode_mtl_gpu_time_ms"]
        passed_missing, verdict_missing, errs_missing = EVAL.evaluate_b2_gpu_signal(missing_idle)
        self.assertFalse(passed_missing)
        self.assertIsNone(verdict_missing["selected_perf08_signal"])
        self.assertTrue(any("idle_pre_decode_mtl_gpu_time_ms" in e for e in errs_missing))

    def test_placement_fails_closed_when_cb_eval_failed_or_zero_nodes(self) -> None:
        """@task-069p @REQ-EFFICIENCY Placement evaluator rejects status=-1 or zero MTL nodes."""
        bad_run = _sample_run(placement=_sample_placement(status=-1, mul_mat_mtl=0, deltanet_mtl=0))
        ok_run = _sample_run()
        passed, verdict, errors = EVAL.evaluate_device_placement(
            explicit_run=bad_run, null_run=ok_run, nores_run=ok_run
        )
        self.assertFalse(passed)
        self.assertFalse(verdict["explicit_metal_device_list_supported"])
        self.assertTrue(any("cb_eval status is -1" in e for e in errors))

    def test_a1_revalidates_verdict_invariants_and_provenance(self) -> None:
        """@task-069p @REQ-EFFICIENCY A1 rejects local paths, dirty commits, and forged verdicts."""
        report = _valid_a1_report()
        self.assertEqual(EVAL.validate_a1_handoff_report(report), [])

        leaked = dict(report, note="/Users/example/local/path")
        self.assertTrue(any("machine-local" in e for e in EVAL.validate_a1_handoff_report(leaked)))

        dirty = dict(report, probe_git_dirty=True)
        self.assertTrue(any("probe_git_dirty" in e for e in EVAL.validate_a1_handoff_report(dirty)))

        forged = _valid_a1_report()
        forged["wired_memory_verdict"]["default_peak_footprint_mib"] = 900.0
        forged["gpu_signal_verdict"]["decode_mtl_gpu_time_ms"] = 0.0
        forged["device_list_verdict"]["metal_explicit_placement"]["status"] = -1
        forged_errors = EVAL.validate_a1_handoff_report(forged)
        self.assertTrue(any("default_peak_footprint_mib" in e for e in forged_errors))
        self.assertTrue(any("decode_mtl_gpu_time_ms" in e for e in forged_errors))
        self.assertTrue(any("metal_explicit_placement.status" in e for e in forged_errors))

        forged_power = _valid_a1_report()
        forged_power["gpu_signal_verdict"] = {
            "selected_perf08_signal": "task_power_info_v2",
            "opt_out_selected_perf08_signal": "task_power_info_v2",
            "decode_task_gpu_utilisation_delta": 100,
            "idle_pre_decode_task_gpu_utilisation_delta": 0,
            "idle_post_decode_task_gpu_utilisation_delta": 0,
            "opt_out_decode_task_gpu_utilisation_delta": 100,
            "opt_out_idle_pre_decode_task_gpu_utilisation_delta": 5,
            "opt_out_idle_post_decode_task_gpu_utilisation_delta": 0,
        }
        power_errors = EVAL.validate_a1_handoff_report(forged_power)
        self.assertTrue(any("opt-out idle task_gpu_utilisation_delta" in e for e in power_errors))

        zero_power = _valid_a1_report()
        zero_power["gpu_signal_verdict"] = {
            "selected_perf08_signal": "task_power_info_v2",
            "opt_out_selected_perf08_signal": "task_power_info_v2",
            "decode_task_gpu_utilisation_delta": 0,
            "idle_pre_decode_task_gpu_utilisation_delta": 0,
            "idle_post_decode_task_gpu_utilisation_delta": 0,
            "opt_out_decode_task_gpu_utilisation_delta": 0,
            "opt_out_idle_pre_decode_task_gpu_utilisation_delta": 0,
            "opt_out_idle_post_decode_task_gpu_utilisation_delta": 0,
        }
        self.assertTrue(
            any("decode_task_gpu_utilisation_delta" in e for e in EVAL.validate_a1_handoff_report(zero_power))
        )

        diverged = _valid_a1_report()
        diverged["gpu_signal_verdict"]["opt_out_selected_perf08_signal"] = "task_power_info_v2"
        diverged["hardware_model"] = "Mac15,3"
        diverged["llama_tag"] = "b9999"
        del diverged["appex_direct_parity"]
        div_errors = EVAL.validate_a1_handoff_report(diverged)
        self.assertTrue(any("opt_out_selected_perf08_signal" in e for e in div_errors))
        self.assertTrue(any("hardware_model" in e for e in div_errors))
        self.assertTrue(any("llama_tag" in e for e in div_errors))
        self.assertTrue(any("appex_direct_parity" in e for e in div_errors))

    def test_session_idle_hold_fails_closed_on_nan_sample_and_bad_unload(self) -> None:
        """@task-069p @REQ-EFFICIENCY _run_resident_idle_session fails closed on NaN sample or invalid unload."""
        from unittest import mock

        def fake_nan_sample(**kwargs: Any) -> dict[str, Any]:
            cmd = kwargs["command"]
            if cmd == "session_start":
                return {"status": "ok", "pid": 4242, "snapshots": {}}
            if cmd == "session_sample":
                return {
                    "status": "ok",
                    "pid": 4242,
                    "session_active": True,
                    "host_wired_mib": float("nan"),
                    "wired_delta_vs_before_load_mib": 5.0,
                    "phys_footprint_mib": 180.0,
                    "peak_footprint_mib": 210.0,
                }
            return {
                "status": "ok",
                "wired_delta_after_unload_mib": 0.0,
                "snapshot": {"host_wired_mib": 2500.0},
            }

        def fake_nan_unload(**kwargs: Any) -> dict[str, Any]:
            cmd = kwargs["command"]
            if cmd == "session_start":
                return {"status": "ok", "pid": 4242, "snapshots": {}}
            if cmd == "session_sample":
                return {
                    "status": "ok",
                    "pid": 4242,
                    "session_active": True,
                    "host_wired_mib": 2500.0,
                    "wired_delta_vs_before_load_mib": 5.0,
                    "phys_footprint_mib": 180.0,
                    "peak_footprint_mib": 210.0,
                }
            return {
                "status": "ok",
                "wired_delta_after_unload_mib": float("nan"),
                "snapshot": {"host_wired_mib": float("inf")},
            }

        with tempfile.TemporaryDirectory() as tmp:
            with mock.patch.object(
                SUITE, "run_safari_probe", side_effect=fake_nan_sample
            ), mock.patch.object(SUITE.time, "sleep", return_value=None):
                merged_nan = SUITE._run_resident_idle_session(
                    target="ext_xpc",
                    variant="default",
                    device_mode="metal_explicit",
                    idle_hold_seconds=10,
                    raw_out_dir=Path(tmp),
                    file_prefix="test-nan-sample",
                )
            self.assertEqual(merged_nan["status"], "error")
            self.assertIn("missing=host_wired_mib", merged_nan["error"])
            self.assertEqual(merged_nan["idle_hold_seconds"], 0)
            self.assertFalse(merged_nan["xpc_pid_persisted_idle_hold"])
            self.assertNotIn("wired_delta_after_idle_200s_mib", merged_nan)

            with mock.patch.object(
                SUITE, "run_safari_probe", side_effect=fake_nan_unload
            ), mock.patch.object(SUITE.time, "sleep", return_value=None):
                merged_unload = SUITE._run_resident_idle_session(
                    target="ext_xpc",
                    variant="default",
                    device_mode="metal_explicit",
                    idle_hold_seconds=10,
                    raw_out_dir=Path(tmp),
                    file_prefix="test-nan-unload",
                )
            self.assertEqual(merged_unload["status"], "error")
            self.assertIn("xpc_session_unload_invalid", merged_unload["error"])
            self.assertIsNone(merged_unload["wired_delta_after_unload_mib"])
            self.assertIsNone(merged_unload["unload_wired_release_mib"])

    def test_patch_llama_probe_applies_cleanly_to_expected_targets(self) -> None:
        """@task-069p @REQ-EFFICIENCY Patcher updates ggml-metal-device.m and ggml-metal-context.m."""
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
