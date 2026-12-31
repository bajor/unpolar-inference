"""Native behavioral and architecture tests for 078a (B1-B6, A1-A4, seeded deviations, @task-078a)."""

from __future__ import annotations

import datetime as dt
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path
from typing import Any

from lib.metrics_history_record import write_history_entry
from lib.perf11_gate import (
    check_perf11,
    check_perf_charts_portable,
    check_pre_push_perf,
)
from lib.qualification_history import extract_qualification_values

REPO_ROOT = Path(__file__).resolve().parents[2]
DEVICE_LOCK = REPO_ROOT / "tools" / "device-lock"
CI_YML = REPO_ROOT / ".github" / "workflows" / "ci.yml"

IOS_DEFAULT_ENV = {
    "n_ctx": 1024, "n_batch": 512, "n_ubatch": 64, "n_threads": 4,
    "n_seq_max": 2, "n_outputs_max": 2, "state_reuse": "sequence_copy",
}
MAC_DEFAULT_ENV = {
    "n_ctx": 2048, "n_batch": 512, "n_ubatch": 128, "n_threads": 4,
    "n_seq_max": 2, "n_outputs_max": 2, "state_reuse": "sequence_copy",
}
IOS_BINARY_SHA = {"ios-arm64": "05b1df33d1a5803a510b80b69fd70a79ff8d0a28875d138f4b7147e4ce9411a4"}
MAC_METAL_BINARY_SHA = {"macos-arm64": "882fe2687f5ad4d146ccb81687f11232a88b7a5ed2ff5020a94a511b1680b6c6"}
MAC_CPU_BINARY_SHA = {"macos-arm64": "9d484db7ee3a61d32f6abff3e134b9bb8f0ac1d8cb39a1363a646c6fc822b6bf"}

SCRUBBED_GIT_ENV = (
    "GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_INDEX_FILE",
    "GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_PREFIX",
)


def _clean_env() -> dict[str, str]:
    env = {k: v for k, v in os.environ.items() if k not in SCRUBBED_GIT_ENV}
    env["PYTHONPATH"] = str(REPO_ROOT / "tools")
    return env


def _git(repo: Path, *args: str, env_extra: dict[str, str] | None = None) -> str:
    env = _clean_env()
    if env_extra:
        env.update(env_extra)
    proc = subprocess.run(
        ["git", "-C", str(repo), *args],
        env=env, capture_output=True, text=True, check=True,
    )
    return proc.stdout.strip()


def _mac_values(
    decode_ms: float = 65.0,
    *,
    build: str = "macos-metal",
    peak_mib: float = 244.0,
    wired_delta: float | None = None,
    wired_cause: dict[str, str] | None = None,
) -> list[dict[str, Any]]:
    workload = (
        "bench:macos-cpu-ref-qualification"
        if build == "macos-cpu-ref"
        else "bench:macos-metal-qualification"
    )
    cmd = "tools/device-lock acquire --device floor-mac -- python3 bench/qualification/macos/run_macos_qualification.py"
    rows: list[dict[str, Any]] = [
        {
            "metric": "engine_peak_mib", "statistic": "peak", "unit": "MiB",
            "value": peak_mib, "min_value": round(peak_mib - 0.5, 2), "max_value": peak_mib,
            "profile": "macos-decision", "workload": workload, "command": cmd,
            "threshold_pct": 1.0, "outcome": "pass",
        },
        {
            "metric": "artifact_bytes", "statistic": "exact", "unit": "bytes",
            "value": 811_843_104, "profile": "macos-decision", "workload": workload,
            "command": cmd, "threshold_pct": 0, "outcome": "pass",
        },
        {
            "metric": "decode_ms", "statistic": "p95", "unit": "ms",
            "value": decode_ms, "min_value": round(decode_ms - 1.5, 2),
            "max_value": round(decode_ms + 1.5, 2), "profile": "macos-decision",
            "workload": workload, "command": cmd, "threshold_pct": 5.0, "outcome": "pass",
        },
    ]
    if wired_delta is not None:
        wrow: dict[str, Any] = {
            "metric": "wired_memory_delta_mib", "statistic": "exact", "unit": "MiB",
            "value": wired_delta, "profile": "macos-decision", "workload": workload,
            "command": cmd, "threshold_pct": 5.0, "outcome": "pass",
        }
        if wired_cause is not None:
            wrow["cause"] = wired_cause
        rows.append(wrow)
    return rows


def _ios_values(
    peak_mib: float = 107.80,
    decode_ms: float = 180.0,
    *,
    peak_max_mib: float | None = None,
    artifact_bytes: int = 575_628_192,
    cause: dict[str, str] | None = None,
) -> list[dict[str, Any]]:
    cmd = "tools/device-lock acquire --device floor-mobile -- python3 bench/qualification/ios/run_ios_qualification.py"
    decode_row: dict[str, Any] = {
        "metric": "decode_ms", "statistic": "p95", "unit": "ms",
        "value": decode_ms, "min_value": round(decode_ms - 2.0, 2),
        "max_value": round(decode_ms + 2.0, 2), "profile": "ios-decision",
        "workload": "bench:ios-qualification", "command": cmd,
        "threshold_pct": 5.0, "outcome": "pass",
    }
    if cause is not None:
        decode_row["cause"] = cause
    return [
        {
            "metric": "engine_peak_mib", "statistic": "peak", "unit": "MiB",
            "value": peak_mib, "min_value": round(peak_mib - 0.1, 2),
            "max_value": peak_max_mib if peak_max_mib is not None else peak_mib,
            "profile": "ios-decision", "workload": "bench:ios-qualification",
            "command": cmd, "threshold_pct": 1.0, "outcome": "pass",
        },
        {
            "metric": "artifact_bytes", "statistic": "exact", "unit": "bytes",
            "value": artifact_bytes, "profile": "ios-decision",
            "workload": "bench:ios-qualification", "command": cmd,
            "threshold_pct": 0, "outcome": "pass",
        },
        decode_row,
    ]


class _DisposableRepoTestCase(unittest.TestCase):
    def _make_repo(self) -> Path:
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name).resolve() / "repo"
        root.mkdir()
        _git(root, "init", "-q", "-b", "main")
        _git(root, "config", "user.name", "Test Bot")
        _git(root, "config", "user.email", "test@unpolar.invalid")

        (root / "contract").mkdir(parents=True)
        shutil.copy2(REPO_ROOT / "contract" / "profiles.yaml", root / "contract" / "profiles.yaml")
        shutil.copy2(REPO_ROOT / "contract" / "VERSION", root / "contract" / "VERSION")
        qual_dir = root / "docs" / "measurements" / "2026-12-29-decision-runtime-qualification"
        qual_dir.mkdir(parents=True)
        (qual_dir / "report.json").write_text("{}\n", encoding="utf-8")
        (qual_dir / "bundle.json").write_text("{}\n", encoding="utf-8")
        (root / "Sources" / "BasalRuntime").mkdir(parents=True)
        (root / "Sources" / "BasalRuntime" / "Engine.swift").write_text(
            "public enum Engine { public static let v = 1 }\n", encoding="utf-8"
        )
        _git(root, "add", ".")
        _git(root, "commit", "-q", "-m", "Initial baseline")
        return root

    def _record_entry(
        self,
        repo: Path,
        *,
        measured_commit: str,
        device: str,
        values: list[dict[str, Any]],
        build: str | None = None,
        experiment: bool = False,
        experiment_envelope: dict[str, Any] | None = None,
        observed_envelope: dict[str, Any] | None = None,
        observed_binary_sha256: dict[str, str] | None = None,
        os_version: dict[str, str] | None = None,
        recorded_at: dt.datetime,
    ) -> Path:
        is_mobile = device in ("floor-mobile", "floor-ipad", "floor-iphone")
        default_hw = "iPad15,3" if device in ("floor-mobile", "floor-ipad") else (
            "iPhone18,4" if device == "floor-iphone" else "Mac16,12"
        )
        default_os = (
            {"name": "iPadOS" if device != "floor-iphone" else "iOS", "version": "27.2.1", "build": "24B156"}
            if is_mobile
            else {"name": "macOS", "version": "26.5.2", "build": "25F84"}
        )
        if observed_envelope is None and build in ("ios-cpu-blas", "macos-metal", "macos-cpu-ref"):
            observed_envelope = dict(IOS_DEFAULT_ENV if build == "ios-cpu-blas" else MAC_DEFAULT_ENV)
        if observed_binary_sha256 is None:
            if build == "ios-cpu-blas":
                observed_binary_sha256 = dict(IOS_BINARY_SHA)
            elif build == "macos-metal":
                observed_binary_sha256 = dict(MAC_METAL_BINARY_SHA)
            elif build == "macos-cpu-ref":
                observed_binary_sha256 = dict(MAC_CPU_BINARY_SHA)
        return write_history_entry(
            repo,
            measured_commit=measured_commit,
            device_or_host=device,
            values=values,
            build=build,
            experiment=experiment,
            experiment_envelope=experiment_envelope,
            observed_envelope=observed_envelope,
            observed_binary_sha256=observed_binary_sha256,
            hardware_model=default_hw,
            os_version=os_version or default_os,
            tool_versions={"swift": "6.3.3", "xcode": "Xcode 26.6", "python": "3.14.6"},
            recorded_at=recorded_at,
        )

    def _record_all_three(
        self,
        repo: Path,
        sha: str,
        *,
        mobile_device: str = "floor-mobile",
        base_time: dt.datetime,
        ios_vals: list[dict[str, Any]] | None = None,
        mac_metal_vals: list[dict[str, Any]] | None = None,
        mac_cpu_vals: list[dict[str, Any]] | None = None,
        mac_os: dict[str, str] | None = None,
        ios_os: dict[str, str] | None = None,
    ) -> list[Path]:
        p1 = self._record_entry(
            repo, measured_commit=sha, device="floor-mac", build="macos-metal",
            values=mac_metal_vals or _mac_values(build="macos-metal"),
            os_version=mac_os, recorded_at=base_time,
        )
        p2 = self._record_entry(
            repo, measured_commit=sha, device="floor-mac", build="macos-cpu-ref",
            values=mac_cpu_vals or _mac_values(decode_ms=260.0, build="macos-cpu-ref", peak_mib=188.0),
            os_version=mac_os, recorded_at=base_time + dt.timedelta(seconds=30),
        )
        p3 = self._record_entry(
            repo, measured_commit=sha, device=mobile_device, build="ios-cpu-blas",
            values=ios_vals or _ios_values(),
            os_version=ios_os, recorded_at=base_time + dt.timedelta(seconds=60),
        )
        return [p1, p2, p3]


class Perf11AndChartsBehaviorTests(_DisposableRepoTestCase):
    """@task-078a behavioral checks B1-B6 and seeded deviations."""

    def test_b1_all_three_qualification_builds_and_one_of_ios_devices(self) -> None:
        """@task-078a B1 + Seeded deviation 1: missing floor-mobile or missing macos-cpu-ref fails;
        all 3 builds with floor-ipad or floor-iphone pass (ADR-0065)."""
        repo = self._make_repo()
        sha = _git(repo, "rev-parse", "HEAD")

        mac_metal = self._record_entry(
            repo, measured_commit=sha, device="floor-mac", build="macos-metal",
            values=_mac_values(), recorded_at=dt.datetime(2026, 12, 30, 10, 0, 0, tzinfo=dt.UTC),
        )
        _git(repo, "add", str(mac_metal.relative_to(repo)))
        _git(repo, "commit", "-q", "-m", "Record macos-metal only")

        errs = "\n".join(check_perf11(repo, head="HEAD"))
        self.assertIn("floor-mobile", errs)
        self.assertIn("macos-cpu-ref", errs)
        self.assertIn(sha, errs)

        # Adding floor-ipad still fails until macos-cpu-ref is also present.
        ipad = self._record_entry(
            repo, measured_commit=sha, device="floor-ipad", build="ios-cpu-blas",
            values=_ios_values(), recorded_at=dt.datetime(2026, 12, 30, 10, 1, 0, tzinfo=dt.UTC),
        )
        _git(repo, "add", str(ipad.relative_to(repo)))
        _git(repo, "commit", "-q", "-m", "Add floor-ipad without cpu-ref")
        self.assertIn("macos-cpu-ref", "\n".join(check_perf11(repo, head="HEAD")))

        mac_cpu = self._record_entry(
            repo, measured_commit=sha, device="floor-mac", build="macos-cpu-ref",
            values=_mac_values(decode_ms=260.0, build="macos-cpu-ref", peak_mib=188.0),
            recorded_at=dt.datetime(2026, 12, 30, 10, 2, 0, tzinfo=dt.UTC),
        )
        _git(repo, "add", str(mac_cpu.relative_to(repo)))
        _git(repo, "commit", "-q", "-m", "Add macos-cpu-ref")
        self.assertEqual(check_perf11(repo, head="HEAD"), [])

        # floor-iphone satisfies one_of_ios_devices too (ADR-0065).
        (repo / "Sources" / "BasalRuntime" / "Engine.swift").write_text(
            "public enum Engine { public static let v = 2 }\n", encoding="utf-8"
        )
        _git(repo, "add", "Sources/BasalRuntime/Engine.swift")
        _git(repo, "commit", "-q", "-m", "Second commit")
        sha2 = _git(repo, "rev-parse", "HEAD")
        paths = self._record_all_three(
            repo, sha2, mobile_device="floor-iphone",
            base_time=dt.datetime(2026, 12, 30, 11, 0, 0, tzinfo=dt.UTC),
        )
        _git(repo, "add", *[str(p.relative_to(repo)) for p in paths])
        _git(repo, "commit", "-q", "-m", "Record all 3 builds with floor-iphone")
        self.assertEqual(check_perf11(repo, head="HEAD"), [])

    def test_b2_peak_max_value_artifact_envelope_digest_and_experiment_guards(self) -> None:
        """@task-078a B2: highest observed footprint (max_value), artifact cap, observed envelope,
        binary digest, and perf/* experiment override rules are strictly enforced."""
        repo = self._make_repo()
        sha = _git(repo, "rev-parse", "HEAD")

        # Median 108.00 <= 110.00, but max_value 110.20 > 110.00 MUST fail PERF-11!
        paths = self._record_all_three(
            repo, sha,
            base_time=dt.datetime(2026, 12, 30, 10, 0, 0, tzinfo=dt.UTC),
            ios_vals=_ios_values(peak_mib=108.00, peak_max_mib=110.20, artifact_bytes=600 * 1024 * 1024),
        )
        # Tamper observed envelope and binary digest on macos-metal entry.
        metal_data = json.loads(paths[0].read_text(encoding="utf-8"))
        metal_data["observed_envelope"]["n_ubatch"] = 256
        metal_data["observed_binary_sha256"]["macos-arm64"] = "0" * 64
        paths[0].write_text(json.dumps(metal_data, indent=2) + "\n", encoding="utf-8")

        _git(repo, "add", *[str(p.relative_to(repo)) for p in paths])
        _git(repo, "commit", "-q", "-m", "Record over-limit peak, artifact, envelope, and digest")

        errs = "\n".join(check_perf11(repo, head="HEAD", branch="main"))
        self.assertIn("110.20", errs)
        self.assertIn("110.00", errs)
        self.assertIn("floor-mobile", errs)
        self.assertIn("artifact_bytes", errs)
        self.assertIn("572 MiB", errs)
        self.assertIn("observed_envelope.n_ubatch", errs)
        self.assertIn("observed_binary_sha256", errs)

        # experiment: true with declared experiment_envelope is forbidden on main, allowed on perf/*.
        exp_repo = self._make_repo()
        sha_exp = _git(exp_repo, "rev-parse", "HEAD")
        exp_env = dict(MAC_DEFAULT_ENV)
        exp_env["n_ubatch"] = 64
        p_metal = self._record_entry(
            exp_repo, measured_commit=sha_exp, device="floor-mac", build="macos-metal",
            values=_mac_values(), experiment=True, experiment_envelope={"n_ubatch": 64},
            observed_envelope=exp_env, recorded_at=dt.datetime(2026, 12, 30, 11, 0, 0, tzinfo=dt.UTC),
        )
        p_cpu = self._record_entry(
            exp_repo, measured_commit=sha_exp, device="floor-mac", build="macos-cpu-ref",
            values=_mac_values(decode_ms=260.0, build="macos-cpu-ref", peak_mib=188.0),
            recorded_at=dt.datetime(2026, 12, 30, 11, 0, 30, tzinfo=dt.UTC),
        )
        p_ios = self._record_entry(
            exp_repo, measured_commit=sha_exp, device="floor-mobile", build="ios-cpu-blas",
            values=_ios_values(), recorded_at=dt.datetime(2026, 12, 30, 11, 1, 0, tzinfo=dt.UTC),
        )
        _git(exp_repo, "add", *[str(p.relative_to(exp_repo)) for p in (p_metal, p_cpu, p_ios)])
        _git(exp_repo, "commit", "-q", "-m", "Record experiment entry")

        self.assertIn("exclusively on perf/*", "\n".join(check_perf11(exp_repo, head="HEAD", branch="main")))
        self.assertEqual(check_perf11(exp_repo, head="HEAD", branch="perf/ubatch-64"), [])

    def test_b3_decode_slowdown_and_zero_baseline_require_cause(self) -> None:
        """@task-078a B3: decode past noise threshold AND nonzero move from zero baseline require cause;
        changed OS records a new baseline without comparison."""
        repo = self._make_repo()
        base_sha = _git(repo, "rev-parse", "HEAD")
        base_paths = self._record_all_three(
            repo, base_sha,
            base_time=dt.datetime(2026, 12, 30, 10, 0, 0, tzinfo=dt.UTC),
            mac_metal_vals=_mac_values(decode_ms=65.0, wired_delta=0.0),
            ios_vals=_ios_values(decode_ms=180.0),
        )
        _git(repo, "add", *[str(p.relative_to(repo)) for p in base_paths])
        _git(repo, "commit", "-q", "-m", "Baseline commit evidence")

        (repo / "Sources" / "BasalRuntime" / "Engine.swift").write_text(
            "public enum Engine { public static let v = 2 }\n", encoding="utf-8"
        )
        _git(repo, "add", "Sources/BasalRuntime/Engine.swift")
        _git(repo, "commit", "-q", "-m", "Decode and wired delta change")
        cand_sha = _git(repo, "rev-parse", "HEAD")

        valid_cause = {
            "attribution": "extra format-2 token copy during decode",
            "method": "profiled diff and reran parent commit on floor-mobile",
            "finding": "confirmed +30 ms decode delta from extra buffer allocation",
        }
        cand_paths = self._record_all_three(
            repo, cand_sha,
            base_time=dt.datetime(2026, 12, 30, 11, 0, 0, tzinfo=dt.UTC),
            mac_metal_vals=_mac_values(decode_ms=65.5, wired_delta=3.2, wired_cause=valid_cause),
            ios_vals=_ios_values(decode_ms=210.0, cause=valid_cause),
        )
        # Strip causes from committed JSONs to confirm PERF-11 rejects BOTH decode slowdown AND 0->3.2 move.
        metal_raw = json.loads(cand_paths[0].read_text(encoding="utf-8"))
        del metal_raw["values"][3]["cause"]
        cand_paths[0].write_text(json.dumps(metal_raw, indent=2) + "\n", encoding="utf-8")
        ios_raw = json.loads(cand_paths[2].read_text(encoding="utf-8"))
        del ios_raw["values"][2]["cause"]
        cand_paths[2].write_text(json.dumps(ios_raw, indent=2) + "\n", encoding="utf-8")

        _git(repo, "add", *[str(p.relative_to(repo)) for p in cand_paths])
        _git(repo, "commit", "-q", "-m", "Commit regressions without cause")

        no_cause_errs = "\n".join(check_perf11(repo, head="HEAD"))
        self.assertIn("floor-mobile", no_cause_errs)
        self.assertIn("210.0", no_cause_errs)
        self.assertIn("wired_memory_delta_mib=3.2", no_cause_errs)

        # Restore causes -> passes.
        metal_raw["values"][3]["cause"] = valid_cause
        cand_paths[0].write_text(json.dumps(metal_raw, indent=2) + "\n", encoding="utf-8")
        ios_raw["values"][2]["cause"] = valid_cause
        cand_paths[2].write_text(json.dumps(ios_raw, indent=2) + "\n", encoding="utf-8")
        _git(repo, "add", str(cand_paths[0].relative_to(repo)), str(cand_paths[2].relative_to(repo)))
        _git(repo, "commit", "-q", "-m", "Add investigated causes")
        self.assertEqual(check_perf11(repo, head="HEAD"), [])

        # Changed OS records a new baseline without comparing against older OS.
        (repo / "Sources" / "BasalRuntime" / "Engine.swift").write_text(
            "public enum Engine { public static let v = 3 }\n", encoding="utf-8"
        )
        _git(repo, "add", "Sources/BasalRuntime/Engine.swift")
        _git(repo, "commit", "-q", "-m", "Commit after OS upgrade")
        os_sha = _git(repo, "rev-parse", "HEAD")
        os_paths = self._record_all_three(
            repo, os_sha,
            base_time=dt.datetime(2026, 12, 30, 12, 0, 0, tzinfo=dt.UTC),
            mac_metal_vals=_mac_values(decode_ms=90.0),
            ios_vals=_ios_values(decode_ms=240.0),
            mac_os={"name": "macOS", "version": "26.6.0", "build": "25G10"},
            ios_os={"name": "iPadOS", "version": "27.3.0", "build": "24C10"},
        )
        _git(repo, "add", *[str(p.relative_to(repo)) for p in os_paths])
        _git(repo, "commit", "-q", "-m", "Record new OS baseline")
        self.assertEqual(check_perf11(repo, head="HEAD"), [])
        self.assertNotIn("baseline_record", json.loads(os_paths[2].read_text(encoding="utf-8"))["values"][2])

    def test_b5_portable_chart_check_enforces_exact_parity_when_swiftc_present(self) -> None:
        """@task-078a B5 + A1 + Seeded deviation 3: portable HIST-02 catches missing charts,
        hand-edited bytes/coordinates, render timestamps, and product budgets."""
        repo = self._make_repo()
        # Copy stdlib-only Sources/perf-charts into disposable repo so swiftc byte-parity runs.
        shutil.copytree(REPO_ROOT / "Sources" / "perf-charts", repo / "Sources" / "perf-charts")
        _git(repo, "add", "Sources/perf-charts")
        _git(repo, "commit", "-q", "-m", "Add perf-charts sources")
        sha = _git(repo, "rev-parse", "HEAD")
        ios_entry = self._record_entry(
            repo, measured_commit=sha, device="floor-mobile", build="ios-cpu-blas",
            values=_ios_values(), recorded_at=dt.datetime(2026, 12, 30, 10, 0, 0, tzinfo=dt.UTC),
        )
        _git(repo, "add", str(ios_entry.relative_to(repo)))
        _git(repo, "commit", "-q", "-m", "Record history")

        self.assertTrue(check_perf_charts_portable(repo))

        # Render authentic charts via perf-charts (if swiftc is available), else verify structural checks.
        charts = repo / "docs" / "measurements" / "charts"
        if shutil.which("swiftc"):
            tmp_bin = repo / ".tmp-perf-charts"
            swift_files = sorted((repo / "Sources" / "perf-charts").glob("*.swift"))
            subprocess.run(
                ["swiftc", "-parse-as-library", *[str(p) for p in swift_files], "-o", str(tmp_bin)],
                check=True, capture_output=True, text=True,
            )
            subprocess.run(
                [str(tmp_bin), "--repo-root", str(repo), "--charts-dir", str(charts)],
                check=True, capture_output=True, text=True,
            )
            tmp_bin.unlink(missing_ok=True)
            self.assertEqual(check_perf_charts_portable(repo), [])

            # Hand-editing a coordinate must fail portable HIST-02!
            peak_svg = charts / "ios-decision" / "engine_peak_mib.svg"
            orig_text = peak_svg.read_text(encoding="utf-8")
            peak_svg.write_text(orig_text.replace('r="4"', 'r="5"'), encoding="utf-8")
            self.assertIn("differs from a fresh render", "\n".join(check_perf_charts_portable(repo)))

            # Seeded deviation: render timestamp fails HIST-02.
            peak_svg.write_text(orig_text + "<!-- 2026-12-30T10:00:00Z -->\n", encoding="utf-8")
            self.assertIn("render timestamp", "\n".join(check_perf_charts_portable(repo)))

            # Seeded deviation (A1): product budget fails HIST-02/A1.
            self.assertIn("110.00 MiB", orig_text)
            peak_svg.write_text(orig_text.replace("110.00 MiB", "124 MiB"), encoding="utf-8")
            self.assertIn("product budget", "\n".join(check_perf_charts_portable(repo)))

    def test_b6_unavailable_device_probe_records_blocked_and_stops(self) -> None:
        """@task-078a B6 (@agent): unavailable device probe writes null-value blocked entry, exits 3,
        and fails PERF-11 (never skipped silently); CI has zero self-hosted runners."""
        repo = self._make_repo()
        sha = _git(repo, "rev-parse", "HEAD")

        # Exercise the real --device-probe-cmd unavailable-device detection path.
        proc = subprocess.run(
            [
                sys.executable, str(REPO_ROOT / "tools" / "inference"),
                "--root", str(repo), "record-metrics-history",
                "--measured-commit", sha,
                "--device-or-host", "floor-mobile",
                "--build", "ios-cpu-blas",
                "--hardware-model", "iPad15,3",
                "--device-probe-cmd", "echo 'iPad Air M3 offline' >&2; exit 1",
            ],
            env=_clean_env(), capture_output=True, text=True, check=False,
        )
        self.assertEqual(proc.returncode, 3, proc.stderr)
        _git(repo, "add", "docs/measurements/history/")
        _git(repo, "commit", "-q", "-m", "Commit blocked floor-mobile entry from probe")

        errs = "\n".join(check_perf11(repo, head="HEAD"))
        self.assertIn("floor-mobile", errs)
        self.assertIn("blocked", errs.lower())

        ci_text = CI_YML.read_text(encoding="utf-8")
        runs_on_lines = [ln for ln in ci_text.splitlines() if ln.strip().startswith("runs-on:")]
        self.assertTrue(runs_on_lines)
        for ln in runs_on_lines:
            self.assertNotIn("self-hosted", ln)
        self.assertIn("check-device-perf", ci_text)
        self.assertIn("pull_request", ci_text)


class Perf11ArchitectureAndLockTests(_DisposableRepoTestCase):
    """@task-078a architecture checks A2, A4, pre-push/tag ref gating, and 078 provenance extractor."""

    def test_a2_rebased_merge_with_same_non_evidence_tree_stays_valid(self) -> None:
        """@task-078a A2: rebased merge keeping the same non-evidence code tree passes PERF-11."""
        repo = self._make_repo()
        (repo / "Sources" / "BasalRuntime" / "Engine.swift").write_text(
            "public enum Engine { public static let v = 42 }\n", encoding="utf-8"
        )
        _git(repo, "add", "Sources/BasalRuntime/Engine.swift")
        _git(repo, "commit", "-q", "-m", "Code commit pre-rebase")
        orig_sha = _git(repo, "rev-parse", "HEAD")

        paths = self._record_all_three(
            repo, orig_sha, base_time=dt.datetime(2026, 12, 30, 14, 0, 0, tzinfo=dt.UTC)
        )
        saved_files = {p.relative_to(repo).as_posix(): p.read_bytes() for p in paths}
        _git(repo, "add", "docs/measurements/history/")
        _git(repo, "commit", "-q", "-m", "Evidence commit")

        _git(repo, "reset", "-q", "--hard", "HEAD~1")
        _git(
            repo, "commit", "-q", "--amend", "--no-edit",
            env_extra={"GIT_COMMITTER_DATE": "2026-12-30T14:10:00Z"},
        )
        rebased_sha = _git(repo, "rev-parse", "HEAD")
        self.assertNotEqual(orig_sha, rebased_sha)

        for rel, content in saved_files.items():
            target = repo / rel
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(content)
        _git(repo, "add", "docs/measurements/history/")
        _git(repo, "commit", "-q", "-m", "Rebased evidence commit")
        self.assertEqual(check_perf11(repo, head="HEAD"), [])

    def test_a4_shared_device_lock_serializes_concurrent_holders_and_matches_default_path(self) -> None:
        """@task-078a A4: tools/device-lock uses /tmp/unpolar-device-locks/<device>.lock and serializes."""
        from bench.qualification.device_lock import DEFAULT_LOCK_DIR, resolve_lock_path

        self.assertEqual(DEFAULT_LOCK_DIR, Path("/tmp/unpolar-device-locks"))
        self.assertEqual(
            resolve_lock_path("floor-mobile"), Path("/tmp/unpolar-device-locks/floor-mobile.lock")
        )

        with tempfile.TemporaryDirectory() as tmp:
            lock_dir = Path(tmp) / "locks"
            timeline = Path(tmp) / "timeline.log"
            ready_file = Path(tmp) / "holder1.ready"
            env = {**os.environ, "UNPOLAR_DEVICE_LOCK_DIR": str(lock_dir)}

            cmd1 = [
                str(DEVICE_LOCK), "acquire", "--device", "floor-mobile", "--",
                sys.executable, "-c",
                "import pathlib, sys, time; "
                "p = pathlib.Path(sys.argv[1]); r = pathlib.Path(sys.argv[2]); "
                "open(p, 'a').write('first_start\\n'); r.write_text('ready'); "
                "time.sleep(0.4); open(p, 'a').write('first_end\\n')",
                str(timeline), str(ready_file),
            ]
            cmd2 = [
                str(DEVICE_LOCK), "acquire", "--device", "floor-mobile", "--",
                sys.executable, "-c",
                "import pathlib, sys; p = pathlib.Path(sys.argv[1]); "
                "open(p, 'a').write('second_start\\n'); open(p, 'a').write('second_end\\n')",
                str(timeline),
            ]
            p1 = subprocess.Popen(cmd1, env=env)
            deadline = time.monotonic() + 5.0
            while not ready_file.is_file() and time.monotonic() < deadline:
                time.sleep(0.02)
            self.assertTrue(ready_file.is_file(), "first lock holder never signaled ready")
            p2 = subprocess.Popen(cmd2, env=env)
            self.assertEqual(p1.wait(timeout=10), 0)
            self.assertEqual(p2.wait(timeout=10), 0)

            events = [ln.strip() for ln in timeline.read_text(encoding="utf-8").splitlines() if ln.strip()]
            self.assertEqual(events, ["first_start", "first_end", "second_start", "second_end"])

    def test_pre_push_peels_annotated_release_tags_and_skips_docs_only(self) -> None:
        """@task-078a Deliver 1/2: pre-push skips docs-only & feature branches, enforces main,
        and peels annotated v* release tags before diffing measured paths."""
        repo = self._make_repo()
        base_sha = _git(repo, "rev-parse", "HEAD")

        (repo / "docs" / "notes.md").write_text("docs only change\n", encoding="utf-8")
        _git(repo, "add", "docs/notes.md")
        _git(repo, "commit", "-q", "-m", "Docs only")
        docs_sha = _git(repo, "rev-parse", "HEAD")
        errs, notes = check_pre_push_perf(
            repo, [f"refs/heads/main {docs_sha} refs/heads/main {base_sha}"]
        )
        self.assertEqual(errs, [])
        self.assertTrue(any("skipping docs-only" in n for n in notes))

        (repo / "Sources" / "BasalRuntime" / "Engine.swift").write_text(
            "public enum Engine { public static let v = 99 }\n", encoding="utf-8"
        )
        _git(repo, "add", "Sources/BasalRuntime/Engine.swift")
        _git(repo, "commit", "-q", "-m", "Measured change")
        code_sha = _git(repo, "rev-parse", "HEAD")
        _git(repo, "tag", "-a", "v6.1.0", "-m", "Annotated release tag", code_sha)
        tag_obj_sha = _git(repo, "rev-parse", "refs/tags/v6.1.0")
        self.assertNotEqual(tag_obj_sha, code_sha)

        feat_errs, _ = check_pre_push_perf(
            repo, [f"refs/heads/r1/078a-test {code_sha} refs/heads/r1/078a-test {docs_sha}"]
        )
        self.assertEqual(feat_errs, [])

        # Pushing an annotated v* tag pointing at an unmeasured commit MUST fail PERF-11!
        tag_errs, _ = check_pre_push_perf(
            repo, [f"refs/tags/v6.1.0 {tag_obj_sha} refs/tags/v6.1.0 {'0' * 40}"]
        )
        self.assertTrue(tag_errs, "annotated release tag must not bypass PERF-11")
        self.assertIn(code_sha, "\n".join(tag_errs))

    def test_qualification_extractor_verifies_bundle_sha_and_extracts_all_workloads(self) -> None:
        """@task-078a Deliver 1: extractor verifies bundle_sha256, extracts observed envelope & all workloads."""
        report_path = REPO_ROOT / "docs/measurements/2026-12-29-decision-runtime-qualification/report.json"
        bundle_path = REPO_ROOT / "docs/measurements/2026-12-29-decision-runtime-qualification/bundle.json"
        report = json.loads(report_path.read_text(encoding="utf-8"))
        bundle_bytes = bundle_path.read_bytes()
        bundle = json.loads(bundle_bytes.decode("utf-8"))
        fake_sha = "a" * 40
        report["source_commit"] = fake_sha

        # Tampered bundle bytes must fail bundle_sha256 provenance check.
        with self.assertRaises(ValueError) as ctx:
            extract_qualification_values(
                report, bundle, build="ios-cpu-blas", command=None,
                expected_commit=fake_sha, expected_device_or_host="floor-mobile",
                bundle_bytes=bundle_bytes + b" ",
            )
        self.assertIn("bundle SHA-256", str(ctx.exception))

        ios_vals, ios_hw, ios_os, ios_env, _ = extract_qualification_values(
            report, bundle, build="ios-cpu-blas", command=None,
            expected_commit=fake_sha, expected_device_or_host="floor-mobile",
            bundle_bytes=bundle_bytes,
        )
        self.assertEqual(ios_hw, "iPad15,3")
        self.assertEqual(ios_os["name"], "iPadOS")
        self.assertEqual(ios_env["n_ctx"], 1024)
        workloads = {v["workload"] for v in ios_vals}
        self.assertIn("bench:ios-qualification", workloads)
        self.assertTrue(any("worst_case_pl_5ans" in w for w in workloads))

        mac_vals, mac_hw, _, mac_env, _ = extract_qualification_values(
            report, bundle, build="macos-metal", command=None,
            expected_commit=fake_sha, expected_device_or_host="floor-mac",
            bundle_bytes=bundle_bytes,
        )
        self.assertEqual(mac_hw, "Mac16,12")
        self.assertEqual(mac_env["n_ubatch"], 128)
        self.assertTrue({"engine_peak_mib", "reference_delta", "model_load_warm_ms"} <= {v["metric"] for v in mac_vals})

    def test_measured_path_scope_excludes_only_offline_perf_charts(self) -> None:
        """@task-078a PERF-11: offline Sources/perf-charts/ is non-measured; sibling/engine paths stay measured."""
        from lib.metrics_history_git import is_measured_path

        self.assertFalse(is_measured_path("Sources/perf-charts/HistoryLoader+Git.swift"))
        self.assertTrue(is_measured_path("Sources/DecisionContract/RuntimeEnvelope.swift"))
        self.assertTrue(is_measured_path("Sources/BasalRuntime/DecisionEngine.swift"))
        self.assertTrue(is_measured_path("Sources/perf-charts-other/Foo.swift"))
        self.assertTrue(is_measured_path("contract/profiles.yaml"))


if __name__ == "__main__":
    unittest.main()
