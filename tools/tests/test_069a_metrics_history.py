"""Native behavioral and architecture tests for 069a (B1-B5, A1-A3, @task-069a)."""

from __future__ import annotations

import datetime as dt
import importlib
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from typing import Any

from lib.governance_checks import _run_secrets_excluding_entire
from lib.metrics_history import (
    check_metrics_history,
    load_history_entries,
)
from lib.metrics_history_record import (
    compute_noise_band_pct,
    extract_decisions_check_values,
    extract_ios_real_load_values,
    write_history_entry,
)

REPO_ROOT = Path(__file__).resolve().parents[2]
SKILL_DIR = REPO_ROOT / ".agents" / "skills" / "metrics-history"
SKILL_MD = SKILL_DIR / "SKILL.md"
INFERENCE_CLI = REPO_ROOT / "tools" / "inference"

SCRUBBED_GIT_ENV = (
    "GIT_DIR",
    "GIT_WORK_TREE",
    "GIT_COMMON_DIR",
    "GIT_INDEX_FILE",
    "GIT_OBJECT_DIRECTORY",
    "GIT_ALTERNATE_OBJECT_DIRECTORIES",
    "GIT_PREFIX",
)


def _clean_env() -> dict[str, str]:
    env = {k: v for k, v in os.environ.items() if k not in SCRUBBED_GIT_ENV}
    env["PYTHONPATH"] = str(REPO_ROOT / "tools")
    return env


def _git(repo: Path, *args: str) -> str:
    proc = subprocess.run(
        ["git", "-C", str(repo), *args],
        env=_clean_env(),
        capture_output=True,
        text=True,
        check=True,
    )
    return proc.stdout.strip()


def _sample_values() -> list[dict[str, Any]]:
    return [
        {
            "metric": "readout_all_finite",
            "statistic": "exact",
            "unit": "boolean",
            "value": True,
            "workload": "decisions-check:macos-decision",
            "command": "swift run decisions check --manifest macos-decision.release.json --profile macos-decision",
            "threshold_pct": 0,
            "outcome": "pass",
        },
        {
            "metric": "state_reuse_delta",
            "statistic": "max",
            "unit": "prob",
            "value": 0.0,
            "workload": "decisions-check:macos-decision",
            "command": "swift run decisions check --manifest macos-decision.release.json --profile macos-decision",
            "threshold_pct": 0,
            "outcome": "pass",
        },
        {
            "metric": "trim_divergence",
            "statistic": "max",
            "unit": "prob",
            "value": 0.0,
            "workload": "decisions-check:ios-decision",
            "command": "swift run decisions check --manifest ios-decision.release.json --profile ios-decision",
            "threshold_pct": 0,
            "outcome": "pass",
        },
    ]


class _TempRepoTestCase(unittest.TestCase):
    def _make_disposable_repo(self, *, with_make: bool = False) -> Path:
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name).resolve() / "repo"
        root.mkdir()
        _git(root, "init", "-q", "-b", "main")
        _git(root, "config", "user.name", "Test Bot")
        _git(root, "config", "user.email", "test@example.invalid")

        (root / "contract").mkdir(parents=True)
        shutil.copy2(REPO_ROOT / "contract" / "profiles.yaml", root / "contract" / "profiles.yaml")
        shutil.copy2(REPO_ROOT / "contract" / "VERSION", root / "contract" / "VERSION")
        qual_dir = root / "docs" / "measurements" / "2026-12-29-decision-runtime-qualification"
        qual_dir.mkdir(parents=True)
        (qual_dir / "report.json").write_text("{}\n", encoding="utf-8")
        (qual_dir / "bundle.json").write_text("{}\n", encoding="utf-8")
        (root / "Sources" / "BasalRuntime").mkdir(parents=True)
        (root / "Sources" / "BasalRuntime" / "Engine.swift").write_text(
            "public enum Engine {}\n", encoding="utf-8"
        )
        if with_make:
            shutil.copy2(REPO_ROOT / "Makefile", root / "Makefile")
            shutil.copytree(REPO_ROOT / "tools" / "lib", root / "tools" / "lib")
            shutil.copy2(REPO_ROOT / "tools" / "inference", root / "tools" / "inference")
            shutil.copy2(REPO_ROOT / "LICENSE", root / "LICENSE")
            shutil.copy2(REPO_ROOT / "NOTICE", root / "NOTICE")
            shutil.copy2(REPO_ROOT / "licenses.yaml", root / "licenses.yaml")
            shutil.copy2(REPO_ROOT / "skills.lock.json", root / "skills.lock.json")
            shutil.copy2(REPO_ROOT / "Package.swift", root / "Package.swift")
            shutil.copytree(REPO_ROOT / "contract", root / "contract", dirs_exist_ok=True)
            shutil.copytree(REPO_ROOT / ".agents", root / ".agents")
            (root / ".claude").mkdir(exist_ok=True)
            os.symlink("../.agents/skills", root / ".claude" / "skills")
            shutil.copytree(REPO_ROOT / "tools" / "llama", root / "tools" / "llama")
            if (REPO_ROOT / "docs" / "r2-engine-architecture.md").is_file():
                shutil.copy2(
                    REPO_ROOT / "docs" / "r2-engine-architecture.md",
                    root / "docs" / "r2-engine-architecture.md",
                )
            if (REPO_ROOT / "docs" / "r2-model-requirements.md").is_file():
                shutil.copy2(
                    REPO_ROOT / "docs" / "r2-model-requirements.md",
                    root / "docs" / "r2-model-requirements.md",
                )
        _git(root, "add", ".")
        _git(root, "commit", "-q", "-m", "Initial baseline commit")
        return root

    def _record_and_commit_entry(
        self,
        repo: Path,
        *,
        measured_commit: str,
        recorded_at: dt.datetime | None = None,
        values: list[dict[str, Any]] | None = None,
    ) -> Path:
        entry_path = write_history_entry(
            repo,
            measured_commit=measured_commit,
            device_or_host="floor-mac",
            values=_sample_values() if values is None else values,
            hardware_model="Mac16,12",
            os_version={"name": "macOS", "version": "26.5.2", "build": "25F84"},
            tool_versions={"swift": "6.3.3", "xcode": "Xcode 26.6", "python": "3.13.0"},
            recorded_at=recorded_at or dt.datetime(2026, 12, 30, 18, 0, 0, tzinfo=dt.UTC),
        )
        _git(repo, "add", str(entry_path.relative_to(repo)))
        _git(repo, "commit", "-q", "-m", f"Record metrics for {measured_commit[:7]}")
        return entry_path


class MetricsHistoryBehaviorTests(_TempRepoTestCase):
    """Behavioral tests B1-B5 and Seeded deviations (@task-069a)."""

    def test_b1_make_targets_fail_device_perf_and_pass_host_schema_on_missing_entry(self) -> None:
        """@task-069a B1: make check-device-perf fails on unmeasured commit while host schema passes."""
        repo = self._make_disposable_repo(with_make=True)
        base_sha = _git(repo, "rev-parse", "HEAD")
        # Record a valid entry for base_sha, then advance HEAD with no fresh entry.
        self._record_and_commit_entry(repo, measured_commit=base_sha)
        (repo / "Sources" / "BasalRuntime" / "Engine.swift").write_text(
            "public enum Engine { public static let v = 2 }\n", encoding="utf-8"
        )
        _git(repo, "add", "Sources/BasalRuntime/Engine.swift")
        _git(repo, "commit", "-q", "-m", "Unmeasured runtime change")
        head_sha = _git(repo, "rev-parse", "HEAD")

        # Exercise the real host gate path (`check-fast-portable`, invoked by `make check`):
        # must pass on an unmeasured HEAD while still validating existing history schema.
        host_proc = subprocess.run(
            [sys.executable, "tools/inference", "check-fast-portable"],
            cwd=repo,
            env=_clean_env(),
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(host_proc.returncode, 0, host_proc.stderr)

        perf_proc = subprocess.run(
            ["make", "check-device-perf", f"PYTHON={sys.executable}"],
            cwd=repo,
            env=_clean_env(),
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertNotEqual(perf_proc.returncode, 0)
        self.assertIn(head_sha, perf_proc.stderr)

        # Explicitly selecting an earlier commit with no committed entry in its own tree must fail!
        old_proc = subprocess.run(
            ["make", "check-device-perf", f"PERF_HEAD={base_sha}", f"PYTHON={sys.executable}"],
            cwd=repo,
            env=_clean_env(),
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertNotEqual(old_proc.returncode, 0)
        self.assertIn("missing history entry", old_proc.stderr)

        # Corrupting the existing entry makes `check-fast-portable` (host gate) fail schema validation.
        existing_entry = next((repo / "docs" / "measurements" / "history").glob("*.json"))
        corrupted = json.loads(existing_entry.read_text(encoding="utf-8"))
        del corrupted["values"][0]["command"]
        existing_entry.write_text(json.dumps(corrupted, indent=2) + "\n", encoding="utf-8")
        bad_host = subprocess.run(
            [sys.executable, "tools/inference", "check-fast-portable"],
            cwd=repo,
            env=_clean_env(),
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertNotEqual(bad_host.returncode, 0)
        self.assertIn("'command'", bad_host.stderr)

    def test_b2_wrong_commit_and_missing_source_or_threshold_fail_naming_entry_and_field(
        self,
    ) -> None:
        """@task-069a B2 + Seeded deviation 1: parent/other commit, missing command or threshold fail."""
        repo = self._make_disposable_repo()
        parent_sha = _git(repo, "rev-parse", "HEAD")
        self._record_and_commit_entry(repo, measured_commit=parent_sha)

        (repo / "Sources" / "BasalRuntime" / "Engine.swift").write_text(
            "public enum Engine { public static let v = 2 }\n", encoding="utf-8"
        )
        _git(repo, "add", "Sources/BasalRuntime/Engine.swift")
        _git(repo, "commit", "-q", "-m", "Update runtime engine")
        child_sha = _git(repo, "rev-parse", "HEAD")

        # Seeded deviation: entry naming the parent commit must fail B2.
        parent_errors = check_metrics_history(repo, require_fresh=True)
        joined_parent = "\n".join(parent_errors)
        self.assertIn("measured_commit", joined_parent)
        self.assertIn(parent_sha[:7], joined_parent)
        self.assertIn(child_sha, joined_parent)

        entry_path = self._record_and_commit_entry(
            repo,
            measured_commit=child_sha,
            recorded_at=dt.datetime(2026, 12, 30, 18, 5, 0, tzinfo=dt.UTC),
        )
        self.assertEqual(check_metrics_history(repo, require_fresh=True), [])

        # Missing source (`command`) fails naming entry and field.
        raw = json.loads(entry_path.read_text(encoding="utf-8"))
        del raw["values"][0]["command"]
        entry_path.write_text(json.dumps(raw, indent=2) + "\n", encoding="utf-8")
        src_errors = check_metrics_history(repo, require_fresh=False)
        self.assertIn(entry_path.name, "\n".join(src_errors))
        self.assertIn("'command'", "\n".join(src_errors))

        # Missing `threshold_pct` fails naming entry and field.
        raw["values"][0]["command"] = "swift run decisions check"
        del raw["values"][0]["threshold_pct"]
        entry_path.write_text(json.dumps(raw, indent=2) + "\n", encoding="utf-8")
        thr_errors = check_metrics_history(repo, require_fresh=False)
        self.assertIn(entry_path.name, "\n".join(thr_errors))
        self.assertIn("'threshold_pct'", "\n".join(thr_errors))

        # `threshold_pct: "none"` without `threshold_reason` fails naming entry and field.
        raw["values"][0]["threshold_pct"] = "none"
        entry_path.write_text(json.dumps(raw, indent=2) + "\n", encoding="utf-8")
        none_errors = check_metrics_history(repo, require_fresh=False)
        self.assertIn("'threshold_reason'", "\n".join(none_errors))

    def test_b3_measured_path_change_fails_while_evidence_only_commit_passes(self) -> None:
        """@task-069a B3: measured-path edit after entry fails; evidence-only commit passes."""
        repo = self._make_disposable_repo()
        measured_sha = _git(repo, "rev-parse", "HEAD")
        self._record_and_commit_entry(repo, measured_commit=measured_sha)
        self.assertEqual(check_metrics_history(repo, require_fresh=True), [])

        charts_dir = repo / "docs" / "measurements" / "charts"
        charts_dir.mkdir(parents=True)
        (charts_dir / "README.md").write_text("# Charts\n", encoding="utf-8")
        _git(repo, "add", "docs/measurements/charts/README.md")
        _git(repo, "commit", "-q", "-m", "Evidence-only chart update")
        self.assertEqual(check_metrics_history(repo, require_fresh=True), [])

        (repo / "Sources" / "BasalRuntime" / "Engine.swift").write_text(
            "public enum Engine { public static let v = 3 }\n", encoding="utf-8"
        )
        _git(repo, "add", "Sources/BasalRuntime/Engine.swift")
        _git(repo, "commit", "-q", "-m", "Modify runtime after measurement")
        stale_errors = check_metrics_history(repo, require_fresh=True)
        joined = "\n".join(stale_errors)
        self.assertIn("Sources/BasalRuntime/Engine.swift", joined)
        self.assertIn("measured_commit", joined)

    def test_b4_two_runs_on_one_commit_keep_both_entries_valid(self) -> None:
        """@task-069a B4 + Seeded deviation 2: two runs on one commit append two valid entries."""
        repo = self._make_disposable_repo()
        measured_sha = _git(repo, "rev-parse", "HEAD")
        same_ts = dt.datetime(2026, 12, 30, 18, 10, 0, tzinfo=dt.UTC)

        first = self._record_and_commit_entry(
            repo, measured_commit=measured_sha, recorded_at=same_ts
        )
        second = self._record_and_commit_entry(
            repo, measured_commit=measured_sha, recorded_at=same_ts
        )
        self.assertNotEqual(first, second)
        self.assertTrue(first.is_file())
        self.assertTrue(second.is_file())

        entries, load_errors = load_history_entries(repo)
        self.assertEqual(load_errors, [])
        self.assertEqual(len(entries), 2)
        self.assertEqual(
            [e.data["measured_commit"] for e in entries], [measured_sha, measured_sha]
        )
        self.assertEqual(check_metrics_history(repo, require_fresh=True), [])

    def test_b5_unavailable_device_records_blocked_with_null_value_and_stops(self) -> None:
        """@task-069a B5: unavailable device records blocked with null value and exits non-zero."""
        repo = self._make_disposable_repo()
        measured_sha = _git(repo, "rev-parse", "HEAD")

        proc = subprocess.run(
            [
                sys.executable,
                str(INFERENCE_CLI),
                "--root",
                str(repo),
                "record-metrics-history",
                "--measured-commit",
                measured_sha,
                "--device-or-host",
                "floor-mobile",
                "--hardware-model",
                "iPad15,3",
                "--blocked-device",
                "floor-mobile (iPad Air M3) offline",
                "--stop-on-blocked",
            ],
            env=_clean_env(),
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(proc.returncode, 3, proc.stderr)
        self.assertIn("BLOCKED", proc.stderr)

        entries, load_errors = load_history_entries(repo)
        self.assertEqual(load_errors, [])
        self.assertEqual(len(entries), 1)
        data = entries[0].data
        self.assertEqual(data["outcome"], "blocked")
        # Blocked floor-mobile entry on a macOS host must record iPadOS unknown, NEVER macOS host OS,
        # and emit all 7 real-load metric rows as null/blocked.
        self.assertEqual(data["os_version"], {"name": "iPadOS", "version": "unknown", "build": "unknown"})
        self.assertEqual(len(data["values"]), 7)
        for item in data["values"]:
            self.assertEqual(item["status"], "blocked")
            self.assertEqual(item["outcome"], "blocked")
            self.assertIsNone(item["value"])
            self.assertIn("offline", item["blocked_reason"])
        self.assertEqual(check_metrics_history(repo, require_fresh=False), [])

        # Blocked floor-mac recorded from another Mac must also record unknown macOS version/build
        # and emit decisions-check rows when the blocked command is decisions check.
        proc_mac = subprocess.run(
            [
                sys.executable,
                str(INFERENCE_CLI),
                "--root",
                str(repo),
                "record-metrics-history",
                "--measured-commit",
                measured_sha,
                "--device-or-host",
                "floor-mac",
                "--hardware-model",
                "Mac16,12",
                "--blocked-device",
                "floor-mac offline",
                "--blocked-command",
                'BIN_DIR="$(swift build --disable-keychain --show-bin-path)" && "$BIN_DIR/decisions" check --manifest "$MAC_MODEL_DIR/macos-decision.release.json" --profile macos-decision --contract-dir contract --reference-bin "$BIN_DIR/decisions-reference"',
                "--stop-on-blocked",
            ],
            env=_clean_env(),
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(proc_mac.returncode, 3, proc_mac.stderr)
        entries_after, _ = load_history_entries(repo)
        mac_entry = [e.data for e in entries_after if e.data["device_or_host"] == "floor-mac"][0]
        self.assertEqual(mac_entry["os_version"], {"name": "macOS", "version": "unknown", "build": "unknown"})
        self.assertEqual(
            [v["metric"] for v in mac_entry["values"]],
            ["readout_all_finite", "state_reuse_delta", "reference_delta"],
        )

        data["values"][0]["value"] = 108.41
        entries[0].path.write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")
        invented_errors = check_metrics_history(repo, require_fresh=False)
        self.assertIn("never invent a number", "\n".join(invented_errors))


class MetricsHistoryArchitectureTests(_TempRepoTestCase):
    """Architecture checks A1-A3, P01a baseline/cause rules, and hygiene (@task-069a)."""

    def test_a1_rejects_identifiers_in_keys_and_values_plus_unlisted_quality_metrics(self) -> None:
        """@task-069a A1 + Seeded deviation 3: identifiers in keys/values and non-perf metrics fail."""
        repo = self._make_disposable_repo()
        measured_sha = _git(repo, "rev-parse", "HEAD")
        entry_path = self._record_and_commit_entry(repo, measured_commit=measured_sha)
        baseline = json.loads(entry_path.read_text(encoding="utf-8"))

        for bad_id in (
            "71BA0627-887E-5E91-AED4-9988DE62DAD8",
            "00008132-001A2B3C4D5E6F78",
        ):
            mutated = json.loads(json.dumps(baseline))
            mutated["device_or_host"] = bad_id
            entry_path.write_text(json.dumps(mutated, indent=2) + "\n", encoding="utf-8")
            self.assertTrue(check_metrics_history(repo, require_fresh=False))

        # Forbidden home path or UUID inside an object key must fail A1.
        mutated_key = json.loads(json.dumps(baseline))
        mutated_key["tool_versions"]["/Users/alice/tool"] = "1.0"
        entry_path.write_text(json.dumps(mutated_key, indent=2) + "\n", encoding="utf-8")
        self.assertIn("home directory path", "\n".join(check_metrics_history(repo, require_fresh=False)))

        # Forbidden extra top-level metadata, nested envelope_snapshot metadata, and hostname-like hardware_model fail A1.
        mutated_extra = json.loads(json.dumps(baseline))
        mutated_extra["evaluation"] = {"exact_match": 0.9}
        entry_path.write_text(json.dumps(mutated_extra, indent=2) + "\n", encoding="utf-8")
        self.assertIn("unexpected top-level", "\n".join(check_metrics_history(repo, require_fresh=False)))

        mutated_nested = json.loads(json.dumps(baseline))
        mutated_nested["envelope_snapshot"]["profiles"]["ios-decision"]["evaluation"] = {"exact_match": 0.94}
        entry_path.write_text(json.dumps(mutated_nested, indent=2) + "\n", encoding="utf-8")
        self.assertIn("unexpected field", "\n".join(check_metrics_history(repo, require_fresh=False)))

        mutated_hw = json.loads(json.dumps(baseline))
        mutated_hw["hardware_model"] = "lab-ipad-01.local"
        entry_path.write_text(json.dumps(mutated_hw, indent=2) + "\n", encoding="utf-8")
        self.assertIn("hardware_model", "\n".join(check_metrics_history(repo, require_fresh=False)))

        # Quality metrics (named or unlisted like `top1` / `custom_score`), free-text identifiers/comparisons,
        # non-string metric metadata, and wrong code_tree_hash all fail A1/schema checks.
        for bad_metric in ("flip_rate", "accuracy", "delta_ece", "model_comparison", "top1", "custom_score"):
            mutated = json.loads(json.dumps(baseline))
            mutated["values"][0]["metric"] = bad_metric
            entry_path.write_text(json.dumps(mutated, indent=2) + "\n", encoding="utf-8")
            self.assertTrue(
                check_metrics_history(repo, require_fresh=False),
                f"Expected metric '{bad_metric}' to fail A1",
            )

        bad_cmd = json.loads(json.dumps(baseline))
        bad_cmd["values"][0]["command"] = "bench run --device-serial C02ABCDEF123"
        entry_path.write_text(json.dumps(bad_cmd, indent=2) + "\n", encoding="utf-8")
        self.assertIn("device identifier", "\n".join(check_metrics_history(repo, require_fresh=False)))

        bad_host = json.loads(json.dumps(baseline))
        bad_host["values"][0]["command"] = "bench run --host floor-mac-02.local"
        entry_path.write_text(json.dumps(bad_host, indent=2) + "\n", encoding="utf-8")
        self.assertIn("hostname", "\n".join(check_metrics_history(repo, require_fresh=False)))

        bad_cause_text = json.loads(json.dumps(baseline))
        bad_cause_text["values"][0]["cause"] = "accuracy=92%"
        entry_path.write_text(json.dumps(bad_cause_text, indent=2) + "\n", encoding="utf-8")
        self.assertIn("quality/comparison", "\n".join(check_metrics_history(repo, require_fresh=False)))

        # Nested cause shape and top-level workload shape are validated even without a threshold crossing.
        bad_nested_cause = json.loads(json.dumps(baseline))
        bad_nested_cause["values"][0]["cause"] = {"extra": {"sample": 9}}
        entry_path.write_text(json.dumps(bad_nested_cause, indent=2) + "\n", encoding="utf-8")
        self.assertIn("unexpected field", "\n".join(check_metrics_history(repo, require_fresh=False)))

        bad_top_workload = json.loads(json.dumps(baseline))
        bad_top_workload["workload"] = {"nested": True}
        entry_path.write_text(json.dumps(bad_top_workload, indent=2) + "\n", encoding="utf-8")
        self.assertIn("workload", "\n".join(check_metrics_history(repo, require_fresh=False)))

        bad_meta = json.loads(json.dumps(baseline))
        bad_meta["values"][0]["statistic"] = {"nested": 1}
        bad_meta["values"][0]["unit"] = 123
        bad_meta["values"][0]["workload"] = ["a"]
        entry_path.write_text(json.dumps(bad_meta, indent=2) + "\n", encoding="utf-8")
        self.assertIn("must be a non-empty string", "\n".join(check_metrics_history(repo, require_fresh=False)))

        bad_tree = json.loads(json.dumps(baseline))
        bad_tree["code_tree_hash"] = "sha256:" + "0" * 64
        entry_path.write_text(json.dumps(bad_tree, indent=2) + "\n", encoding="utf-8")
        self.assertIn("code_tree_hash", "\n".join(check_metrics_history(repo, require_fresh=False)))

    def test_a2_envelope_values_and_citations_must_match_contract_profiles(self) -> None:
        """@task-069a A2: envelope values AND their BUDGET-03 sources must match contract/profiles.yaml."""
        repo = self._make_disposable_repo()
        measured_sha = _git(repo, "rev-parse", "HEAD")
        entry_path = self._record_and_commit_entry(repo, measured_commit=measured_sha)
        self.assertEqual(check_metrics_history(repo, require_fresh=True), [])

        baseline = json.loads(entry_path.read_text(encoding="utf-8"))
        # Mismatched citation fails BUDGET-03.
        bad_cite = json.loads(json.dumps(baseline))
        bad_cite["envelope_snapshot"]["profiles"]["ios-decision"]["engine_peak_mib"]["source"] = (
            "docs/measurements/2026-12-29-decision-runtime-qualification/bundle.json"
        )
        entry_path.write_text(json.dumps(bad_cite, indent=2) + "\n", encoding="utf-8")
        self.assertIn("BUDGET-03", "\n".join(check_metrics_history(repo, require_fresh=False)))

        # Altered value (including float 2.0000000005 for int 2) with untouched citation fails BUDGET-03.
        bad_val = json.loads(json.dumps(baseline))
        bad_val["envelope_snapshot"]["profiles"]["ios-decision"]["engine_peak_mib"]["value"] = 9999
        entry_path.write_text(json.dumps(bad_val, indent=2) + "\n", encoding="utf-8")
        self.assertIn("engine_peak_mib.value", "\n".join(check_metrics_history(repo, require_fresh=False)))

        bad_float_int = json.loads(json.dumps(baseline))
        bad_float_int["envelope_snapshot"]["profiles"]["ios-decision"]["envelope"]["n_seq_max"]["value"] = 2.0000000005
        entry_path.write_text(json.dumps(bad_float_int, indent=2) + "\n", encoding="utf-8")
        self.assertIn("n_seq_max.value", "\n".join(check_metrics_history(repo, require_fresh=False)))

        bad_ver_float = json.loads(json.dumps(baseline))
        bad_ver_float["envelope_snapshot"]["contract_version"] = float(
            baseline["envelope_snapshot"]["contract_version"]
        )
        entry_path.write_text(json.dumps(bad_ver_float, indent=2) + "\n", encoding="utf-8")
        self.assertIn("contract_version", "\n".join(check_metrics_history(repo, require_fresh=False)))

        # Committed-only mode validates citations from the Git tree (unaffected by working-tree deletion)
        # and refuses unknown measured_commit instead of falling back to working-tree contract/profiles.yaml.
        entry_path.write_text(json.dumps(baseline, indent=2) + "\n", encoding="utf-8")
        cited_file = repo / "docs" / "measurements" / "2026-12-29-decision-runtime-qualification" / "report.json"
        cited_file.unlink()
        self.assertEqual(check_metrics_history(repo, require_fresh=True, committed_only=True), [])

        bad_commit = json.loads(json.dumps(baseline))
        bad_commit["measured_commit"] = "f" * 40
        bad_commit["code_tree_hash"] = "sha256:" + "0" * 64
        entry_path.write_text(json.dumps(bad_commit, indent=2) + "\n", encoding="utf-8")
        _git(repo, "add", str(entry_path.relative_to(repo)))
        _git(repo, "commit", "-q", "-m", "Commit unknown measured_commit")
        self.assertIn(
            "contract/profiles.yaml not found",
            "\n".join(check_metrics_history(repo, require_fresh=False, committed_only=True)),
        )

    def test_a3_metrics_history_skill_discoverable_with_runnable_commands(self) -> None:
        """@task-069a A3: skill is discoverable with entry path, mkdir, and runnable commands."""
        self.assertTrue(SKILL_MD.is_file(), f"Missing skill file {SKILL_MD}")
        text = SKILL_MD.read_text(encoding="utf-8")
        self.assertIn("name: metrics-history", text)
        self.assertIn("docs/measurements/history/", text)
        self.assertIn("mkdir -p", text)
        self.assertIn("render-qual-prompts", text)
        self.assertIn("assemble_qualification_report.py", text)
        self.assertIn("run_ios_qualification.py", text)
        self.assertIn("run_macos_qualification.py", text)
        self.assertNotIn("--help", text)
        self.assertIn("make check-device-perf", text)
        self.assertIn("--stop-on-blocked", text)
        for required_section in ("## Launch", "## Doctor", "## Drive", "## Evidence", "## Cleanup"):
            self.assertIn(required_section, text)
        self.assertTrue((SKILL_DIR / "features" / "README.md").is_file())
        self.assertTrue((REPO_ROOT / ".claude" / "skills" / "metrics-history" / "SKILL.md").is_file())

    def test_p01a_baseline_from_main_ancestry_and_cause_when_crossing_threshold(self) -> None:
        """Verify baselines come from main ancestry (never branch-only) and threshold crossings need cause."""
        repo = self._make_disposable_repo()
        main_sha = _git(repo, "rev-parse", "HEAD")
        main_entry = self._record_and_commit_entry(
            repo,
            measured_commit=main_sha,
            recorded_at=dt.datetime(2026, 12, 30, 18, 0, 0, tzinfo=dt.UTC),
            values=[
                {
                    "metric": "item_latency_p95_ms",
                    "statistic": "p95",
                    "unit": "ms",
                    "value": 100.0,
                    "workload": "bench:floor-mac",
                    "command": "bench run",
                    "threshold_pct": 5.0,
                    "outcome": "pass",
                }
            ],
        )
        # Branch off main and record a branch-only measurement at 120 ms (with cause).
        _git(repo, "checkout", "-q", "-b", "perf/exp")
        (repo / "Sources" / "BasalRuntime" / "Engine.swift").write_text("public enum Engine { static let x = 1 }\n", encoding="utf-8")
        _git(repo, "add", "Sources/BasalRuntime/Engine.swift")
        _git(repo, "commit", "-q", "-m", "Branch step 1")
        step1_sha = _git(repo, "rev-parse", "HEAD")
        self._record_and_commit_entry(
            repo,
            measured_commit=step1_sha,
            recorded_at=dt.datetime(2026, 12, 30, 18, 5, 0, tzinfo=dt.UTC),
            values=[
                {
                    "metric": "item_latency_p95_ms",
                    "statistic": "p95",
                    "unit": "ms",
                    "value": 120.0,
                    "workload": "bench:floor-mac",
                    "command": "bench run",
                    "threshold_pct": 5.0,
                    "outcome": "pass",
                    "cause": "commit step1 (verified via rerun at parent commit): added debug copy",
                }
            ],
        )
        # Step 2 at 122 ms must still compare against main's 100 ms baseline (22% > 5%) -> requires cause!
        (repo / "Sources" / "BasalRuntime" / "Engine.swift").write_text("public enum Engine { static let x = 2 }\n", encoding="utf-8")
        _git(repo, "add", "Sources/BasalRuntime/Engine.swift")
        _git(repo, "commit", "-q", "-m", "Branch step 2")
        step2_sha = _git(repo, "rev-parse", "HEAD")

        with self.assertRaises(ValueError) as ctx:
            write_history_entry(
                repo,
                measured_commit=step2_sha,
                device_or_host="floor-mac",
                values=[
                    {
                        "metric": "item_latency_p95_ms",
                        "statistic": "p95",
                        "unit": "ms",
                        "value": 122.0,
                        "workload": "bench:floor-mac",
                        "command": "bench run",
                        "threshold_pct": 5.0,
                        "outcome": "pass",
                    }
                ],
                hardware_model="Mac16,12",
                os_version={"name": "macOS", "version": "26.5.2", "build": "25F84"},
                tool_versions={"swift": "6.3.3", "xcode": "Xcode 26.6", "python": "3.13.0"},
                recorded_at=dt.datetime(2026, 12, 30, 18, 10, 0, tzinfo=dt.UTC),
            )
        self.assertIn("cause", str(ctx.exception))

        # With cause provided, baseline_record must point to main_entry (not branch step 1).
        step2_entry = write_history_entry(
            repo,
            measured_commit=step2_sha,
            device_or_host="floor-mac",
            values=[
                {
                    "metric": "item_latency_p95_ms",
                    "statistic": "p95",
                    "unit": "ms",
                    "value": 122.0,
                    "workload": "bench:floor-mac",
                    "command": "bench run",
                    "threshold_pct": 5.0,
                    "outcome": "pass",
                    "cause": "commit step2 (verified via rerun at parent commit): kept debug copy",
                }
            ],
            hardware_model="Mac16,12",
            os_version={"name": "macOS", "version": "26.5.2", "build": "25F84"},
            tool_versions={"swift": "6.3.3", "xcode": "Xcode 26.6", "python": "3.13.0"},
            recorded_at=dt.datetime(2026, 12, 30, 18, 10, 0, tzinfo=dt.UTC),
        )
        saved = json.loads(step2_entry.read_text(encoding="utf-8"))
        self.assertEqual(saved["values"][0]["baseline_record"], main_entry.relative_to(repo).as_posix())
        self.assertEqual(saved["values"][0]["baseline_value"], 100.0)

        # Bare "unknown", placeholder structured dicts, or non-evidential strings fail P01a.
        for bad_cause in (
            "unknown",
            {"reviewed": True},
            {"attribution": "unknown", "tried": "unknown"},
            {"attribution": "commit", "method": "none", "finding": "none"},
            "just slower",
        ):
            forged_cause = json.loads(json.dumps(saved))
            forged_cause["values"][0]["cause"] = bad_cause
            step2_entry.write_text(json.dumps(forged_cause, indent=2) + "\n", encoding="utf-8")
            self.assertIn("cause", "\n".join(check_metrics_history(repo, require_fresh=False)))

        # Appending a later rerun of an older main commit must NOT invalidate an already-recorded later entry.
        step2_entry.write_text(json.dumps(saved, indent=2) + "\n", encoding="utf-8")
        self._record_and_commit_entry(
            repo,
            measured_commit=main_sha,
            recorded_at=dt.datetime(2026, 12, 30, 19, 30, 0, tzinfo=dt.UTC),
            values=[
                {
                    "metric": "item_latency_p95_ms",
                    "statistic": "p95",
                    "unit": "ms",
                    "value": 101.0,
                    "workload": "bench:floor-mac",
                    "command": "bench run",
                    "threshold_pct": 5.0,
                    "outcome": "pass",
                }
            ],
        )
        self.assertEqual(check_metrics_history(repo, require_fresh=False), [])

        # Deleting baseline_record when a comparable baseline exists on main must fail P01a.
        forged_omit = json.loads(json.dumps(saved))
        del forged_omit["values"][0]["baseline_record"]
        del forged_omit["values"][0]["baseline_value"]
        del forged_omit["values"][0]["cause"]
        step2_entry.write_text(json.dumps(forged_omit, indent=2) + "\n", encoding="utf-8")
        self.assertIn("missing required 'baseline_record'", "\n".join(check_metrics_history(repo, require_fresh=False)))

        # Forged nonexistent baseline_record or copied baseline_value must fail validation.
        forged_missing = json.loads(json.dumps(saved))
        forged_missing["values"][0]["baseline_record"] = "docs/measurements/history/missing.json"
        step2_entry.write_text(json.dumps(forged_missing, indent=2) + "\n", encoding="utf-8")
        self.assertIn("does not exist", "\n".join(check_metrics_history(repo, require_fresh=False)))

        forged_val = json.loads(json.dumps(saved))
        forged_val["values"][0]["baseline_value"] = 122.0
        del forged_val["values"][0]["cause"]
        step2_entry.write_text(json.dumps(forged_val, indent=2) + "\n", encoding="utf-8")
        self.assertIn("does not match", "\n".join(check_metrics_history(repo, require_fresh=False)))

        # Cross-device baseline_record (floor-mobile referencing floor-mac baseline) must fail P01a comparability.
        forged_device = json.loads(json.dumps(saved))
        forged_device["device_or_host"] = "floor-mobile"
        step2_entry.write_text(json.dumps(forged_device, indent=2) + "\n", encoding="utf-8")
        self.assertIn("device_or_host", "\n".join(check_metrics_history(repo, require_fresh=False)))

    def test_rebase_merge_preserves_freshness_via_code_tree_hash(self) -> None:
        """Verify GitHub rebase-merge rewriting branch SHAs keeps check-device-perf passing on main."""
        repo = self._make_disposable_repo()
        _git(repo, "checkout", "-q", "-b", "feat/rebased")
        (repo / "Sources" / "BasalRuntime" / "Engine.swift").write_text(
            "public enum Engine { public static let rebased = true }\n", encoding="utf-8"
        )
        _git(repo, "add", "Sources/BasalRuntime/Engine.swift")
        _git(repo, "commit", "-q", "-m", "Feature code commit")
        branch_code_sha = _git(repo, "rev-parse", "HEAD")
        self._record_and_commit_entry(repo, measured_commit=branch_code_sha)

        # Advance main with an unrelated non-conflicting doc change, then rebase feat/rebased onto main.
        _git(repo, "checkout", "-q", "main")
        (repo / "NOTES.md").write_text("unrelated main doc\n", encoding="utf-8")
        _git(repo, "add", "NOTES.md")
        _git(repo, "commit", "-q", "-m", "Unrelated main commit")
        _git(repo, "checkout", "-q", "feat/rebased")
        _git(repo, "rebase", "-q", "main")
        # NOTE: Rebase onto different main changed NOTES.md in tree -> code_tree_hash differs -> must FAIL!
        self.assertTrue(check_metrics_history(repo, require_fresh=True))

        # Rebase-merge with identical tree (e.g., amended committer timestamp via git commit --amend --no-edit
        # on an already up-to-date branch, exactly what GitHub rebase merge does): must PASS!
        _git(repo, "checkout", "-q", "main")
        (repo / "Sources" / "BasalRuntime" / "Engine.swift").write_text(
            "public enum Engine { public static let rebased2 = true }\n", encoding="utf-8"
        )
        _git(repo, "add", "Sources/BasalRuntime/Engine.swift")
        _git(repo, "commit", "-q", "-m", "Code commit before rebase-merge")
        orig_sha = _git(repo, "rev-parse", "HEAD")
        entry_path = self._record_and_commit_entry(
            repo,
            measured_commit=orig_sha,
            recorded_at=dt.datetime(2026, 12, 30, 19, 0, 0, tzinfo=dt.UTC),
        )
        entry_rel = entry_path.relative_to(repo).as_posix()
        entry_bytes = entry_path.read_bytes()
        # Rewrite the code commit SHA with identical tree (simulating GitHub rebase merge).
        _git(repo, "reset", "-q", "--hard", "HEAD~1")
        env = _clean_env()
        env["GIT_COMMITTER_DATE"] = "2026-12-30T19:05:00Z"
        subprocess.run(
            ["git", "-C", str(repo), "commit", "-q", "--amend", "--no-edit"],
            env=env,
            check=True,
        )
        rebased_code_sha = _git(repo, "rev-parse", "HEAD")
        self.assertNotEqual(orig_sha, rebased_code_sha)
        (repo / entry_rel).parent.mkdir(parents=True, exist_ok=True)
        (repo / entry_rel).write_bytes(entry_bytes)
        _git(repo, "add", entry_rel)
        _git(repo, "commit", "-q", "-m", "Rebased history entry")
        self.assertEqual(check_metrics_history(repo, require_fresh=True), [])
        self.assertEqual(check_metrics_history(repo, require_fresh=True, committed_only=True), [])

    def test_extractors_validate_commit_device_missing_readouts_and_partial_telemetry(self) -> None:
        """Verify strict commit/device provenance, missing-readout refusal, and partial bench preservation."""
        self.assertEqual(compute_noise_band_pct([100.0, 102.0, 108.0]), 5.88)
        with self.assertRaises(ValueError):
            compute_noise_band_pct([100.0, 102.0])

        # Mismatched/empty or incomplete decisions check profile reports must raise ValueError.
        sample_commit = "a" * 40
        mac_cmd = 'swift build --disable-keychain --product decisions && swift build --disable-keychain --product decisions-reference && BIN_DIR="$(swift build --disable-keychain --show-bin-path)" && "$BIN_DIR/decisions" check --manifest "$MAC_MODEL_DIR/macos-decision.release.json" --profile macos-decision --contract-dir contract --reference-bin "$BIN_DIR/decisions-reference"'
        ios_cmd = 'swift build --disable-keychain --product decisions && swift build --disable-keychain --product decisions-reference && BIN_DIR="$(swift build --disable-keychain --show-bin-path)" && "$BIN_DIR/decisions" check --manifest "$IOS_MODEL_DIR/ios-decision.release.json" --profile ios-decision --contract-dir contract --reference-bin "$BIN_DIR/decisions-reference" --derivation-record "$MANIFESTS_DIR/pico-t-derivation-record.json" --parent-model "$MAC_MODEL_DIR/basal-omni-pico-Q8_0.gguf"'
        with self.assertRaises(ValueError):
            extract_decisions_check_values(
                "ios-decision", {"source_commit": sample_commit, "profiles": []}, ios_cmd, expected_commit=sample_commit
            )
        incomplete_mac = {
            "source_commit": sample_commit,
            "profiles": [
                {"profile": "macos-decision", "device_checks": {"model_05": {"all_finite": True}}}
            ],
        }
        with self.assertRaises(ValueError) as mac_ctx:
            extract_decisions_check_values(
                "macos-decision", incomplete_mac, mac_cmd, expected_commit=sample_commit
            )
        self.assertIn("reference_delta", str(mac_ctx.exception))

        # String "false" for all_finite must be rejected (never coerced to True via bool("false")).
        bad_bool = {
            "source_commit": sample_commit,
            "profiles": [
                {
                    "profile": "macos-decision",
                    "device_checks": {
                        "model_05": {
                            "all_finite": "false",
                            "state_reuse_delta": 0.0,
                            "reference_delta": 0.0,
                            "status": "pass",
                        }
                    },
                }
            ],
        }
        with self.assertRaises(ValueError) as bool_ctx:
            extract_decisions_check_values(
                "macos-decision", bad_bool, mac_cmd, expected_commit=sample_commit
            )
        self.assertIn("non-boolean", str(bool_ctx.exception))

        # Partial 078p report (missing optional prefill_p95_ms & during_posts_ru_majflt_delta) preserves available data.
        partial_report = {
            "source_commit": "a" * 40,
            "device_class": "floor-mobile",
            "hardware_model": "iPad15,3",
            "os_version": "27.2.1",
            "os_build": "24B156",
            "safari_tabs_open": 14,
            "post_count": 20,
            "min_filter_count": 3,
            "max_filter_count": 5,
            "gate_passed": False,
            "phys_footprint_peak_mib": 116.2,
            "cap_headroom_mib": 7.8,
            "jetsam_headroom_mib": 63.8,
            "jetsam_kills": 0,
            "fresh_pid_runs": [],
        }
        # Wrong commit or wrong device_class must fail loudly.
        with self.assertRaises(ValueError):
            extract_ios_real_load_values(
                partial_report, "bench", expected_commit="b" * 40, expected_device_or_host="floor-mobile"
            )
        with self.assertRaises(ValueError):
            extract_ios_real_load_values(
                partial_report, "bench", expected_commit="a" * 40, expected_device_or_host="floor-mac"
            )

        vals, hw, os_ver = extract_ios_real_load_values(
            partial_report, None, expected_commit="a" * 40, expected_device_or_host="floor-mobile"
        )
        self.assertEqual(hw, "iPad15,3")
        self.assertEqual(os_ver["name"], "iPadOS")
        by_metric = {v["metric"]: v for v in vals}
        self.assertEqual(
            by_metric["phys_footprint_peak_mib"]["workload"],
            "bench:ios-real-load:tabs=14,posts=20,filters=3-5",
        )
        self.assertEqual(by_metric["phys_footprint_peak_mib"]["outcome"], "fail")
        self.assertEqual(by_metric["state_prefill_p95_ms"]["status"], "blocked")
        self.assertIsNone(by_metric["state_prefill_p95_ms"]["value"])

    def test_secrets_scan_excludes_only_entire_refs_while_scanning_all_ordinary_branches(self) -> None:
        """Verify HYG-01 ref isolation offline: excludes refs/entire/*, keeps refs/remotes/* and linked worktree HEADs."""
        repo = self._make_disposable_repo()
        head_sha = _git(repo, "rev-parse", "HEAD")
        stub_scanner = repo.parent / "stub-secrets.sh"
        stub_scanner.write_text(
            "#!/usr/bin/env bash\n"
            "set -euo pipefail\n"
            "for c in $(git rev-list --all); do\n"
            "  if git grep -q 'FAKE_SECRET_MARKER' \"$c\"; then\n"
            "    echo \"LEAK in $c\" >&2\n"
            "    exit 1\n"
            "  fi\n"
            "done\n",
            encoding="utf-8",
        )
        stub_scanner.chmod(0o755)

        # 1. Leak ONLY under refs/entire/checkpoints/* -> excluded -> PASS.
        (repo / "tmp_secret.txt").write_text("token=FAKE_SECRET_MARKER\n", encoding="utf-8")
        _git(repo, "checkout", "-q", "--orphan", "entire-tmp")
        _git(repo, "rm", "-rf", "-q", "--cached", ".")
        _git(repo, "add", "tmp_secret.txt")
        _git(repo, "commit", "-q", "-m", "Entire checkpoint blob")
        entire_sha = _git(repo, "rev-parse", "HEAD")
        _git(repo, "update-ref", "refs/entire/checkpoints/00/test", entire_sha)
        _git(repo, "checkout", "-f", "-q", "main")
        _git(repo, "branch", "-D", "-q", "entire-tmp")
        (repo / "tmp_secret.txt").unlink(missing_ok=True)
        _git(repo, "update-ref", "refs/remotes/origin/main", head_sha)

        res_clean = _run_secrets_excluding_entire(repo, stub_scanner)
        self.assertEqual(res_clean.returncode, 0, res_clean.stderr)

        # 2. Leak reachable ONLY via a linked worktree's detached HEAD -> MUST be caught with exact commit!
        wt_dir = repo.parent / "linked-wt"
        _git(repo, "worktree", "add", "--detach", str(wt_dir), head_sha)
        (wt_dir / "wt_leak.txt").write_text("token=FAKE_SECRET_MARKER\n", encoding="utf-8")
        _git(wt_dir, "add", "wt_leak.txt")
        _git(wt_dir, "commit", "-q", "-m", "Detached worktree leak")
        wt_leak_sha = _git(wt_dir, "rev-parse", "HEAD")
        res_wt = _run_secrets_excluding_entire(repo, stub_scanner)
        self.assertNotEqual(res_wt.returncode, 0, "Expected linked worktree detached HEAD leak to be caught")
        self.assertIn(f"LEAK in {wt_leak_sha}", res_wt.stderr)
        _git(repo, "worktree", "remove", "--force", str(wt_dir))

        # 3. Leak reachable ONLY via refs/remotes/* -> MUST be caught with exact commit!
        (repo / "remote_leak.txt").write_text("token=FAKE_SECRET_MARKER\n", encoding="utf-8")
        _git(repo, "checkout", "-q", "-b", "tmp-remote-only")
        _git(repo, "add", "remote_leak.txt")
        _git(repo, "commit", "-q", "-m", "Remote-only leak")
        remote_leak_sha = _git(repo, "rev-parse", "HEAD")
        _git(repo, "update-ref", "refs/remotes/origin/feature-leak", remote_leak_sha)
        _git(repo, "checkout", "-q", "main")
        _git(repo, "branch", "-D", "-q", "tmp-remote-only")
        res_remote = _run_secrets_excluding_entire(repo, stub_scanner)
        self.assertNotEqual(res_remote.returncode, 0, "Expected refs/remotes/* leak to be caught")
        self.assertIn(f"LEAK in {remote_leak_sha}", res_remote.stderr)

    def test_p01a_perf_report_compatibility_on_recorded_entry(self) -> None:
        """Verify recorded HIST-01 entries parse cleanly with unpolar-performance's report_metrics."""
        perf_scripts = REPO_ROOT.parent / "unpolar-performance" / "scripts"
        if not (perf_scripts / "report_metrics.py").is_file():
            self.skipTest("sibling unpolar-performance checkout not present")
        repo = self._make_disposable_repo()
        measured_sha = _git(repo, "rev-parse", "HEAD")
        entry_path = self._record_and_commit_entry(repo, measured_commit=measured_sha)
        rel_entry = entry_path.relative_to(repo).as_posix()

        sys.path.insert(0, str(perf_scripts))
        try:
            report_metrics = importlib.import_module("report_metrics")
        finally:
            sys.path.pop(0)

        rows = report_metrics.rows_from_record(
            repo="unpolar-inference",
            range_from="root",
            range_to=measured_sha,
            author_date_utc="2026-12-30T18:00:00Z",
            record_path=rel_entry,
            record=json.loads(entry_path.read_text(encoding="utf-8")),
            start_index=1,
        )
        self.assertEqual(len(rows), 3)
        self.assertTrue(all(row["verdict"] == "new baseline" for row in rows))
        self.assertTrue(all(row["device_or_host"] == "floor-mac" for row in rows))
