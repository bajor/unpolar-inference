"""Hardening regression tests for 069a HIST-01 schema, provenance, and B5 edge cases."""

from __future__ import annotations

import datetime as dt
import json
import subprocess
import sys
from typing import Any

from lib.metrics_history import check_metrics_history, load_history_entries
from lib.metrics_history_record import extract_decisions_check_values, extract_ios_real_load_values
from tests.test_069a_metrics_history import INFERENCE_CLI, _clean_env, _git, _TempRepoTestCase


class MetricsHistoryHardeningTests(_TempRepoTestCase):
    """Focused regressions for baseline chronology, workload grammar, cause substance, and provenance."""

    def test_explicit_future_baseline_and_non_investigative_causes_rejected(self) -> None:
        """Explicit baseline recorded at/after current entry and placeholder/pending causes must fail."""
        repo = self._make_disposable_repo()
        main_sha = _git(repo, "rev-parse", "HEAD")

        # Advance main to child commit and record child FIRST (18:00Z).
        (repo / "Sources" / "BasalRuntime" / "Engine.swift").write_text(
            "public enum Engine { static let v = 2 }\n", encoding="utf-8"
        )
        _git(repo, "add", "Sources/BasalRuntime/Engine.swift")
        _git(repo, "commit", "-q", "-m", "Child commit")
        child_sha = _git(repo, "rev-parse", "HEAD")
        child_path = self._record_and_commit_entry(
            repo,
            measured_commit=child_sha,
            recorded_at=dt.datetime(2026, 12, 30, 18, 0, 0, tzinfo=dt.UTC),
        )
        # Same-timestamp ancestor with earlier-sorting filename must NOT qualify as strictly earlier baseline!
        same_ts_older = self._record_and_commit_entry(
            repo,
            measured_commit=main_sha,
            recorded_at=dt.datetime(2026, 12, 30, 18, 0, 0, tzinfo=dt.UTC),
        )
        self.assertEqual(check_metrics_history(repo, require_fresh=False), [])

        # Later (19:00Z), record a rerun of older main_sha.
        later_older = self._record_and_commit_entry(
            repo,
            measured_commit=main_sha,
            recorded_at=dt.datetime(2026, 12, 30, 19, 0, 0, tzinfo=dt.UTC),
        )
        # Manually pointing child_path (18:00Z) to entries committed later fails pinned-anchor lookup!
        for bad_base in (same_ts_older, later_older):
            mutated = json.loads(child_path.read_text(encoding="utf-8"))
            mutated["values"][1]["baseline_record"] = bad_base.relative_to(repo).as_posix()
            mutated["values"][1]["baseline_value"] = 0.0
            child_path.write_text(json.dumps(mutated, indent=2) + "\n", encoding="utf-8")
            errs = "\n".join(check_metrics_history(repo, require_fresh=False))
            self.assertIn("does not exist in history at main anchor", errs)

        # Even if a baseline IS committed before child_sha, a same-or-later timestamp still fails chronology!
        mut_chron = json.loads(child_path.read_text(encoding="utf-8"))
        mut_chron["recorded_at_utc"] = "2026-12-30T18:00:00Z"
        mut_chron["baseline_main_commit"] = _git(repo, "rev-parse", "HEAD")
        mut_chron["values"][1]["baseline_record"] = later_older.relative_to(repo).as_posix()
        mut_chron["values"][1]["baseline_value"] = 0.0
        child_path.write_text(json.dumps(mut_chron, indent=2) + "\n", encoding="utf-8")
        self.assertTrue(check_metrics_history(repo, require_fresh=False))

        # Outside a threshold crossing, non-investigative causes (including 'unknown: tried to profile') fail.
        for bad_cause in (
            "unknown",
            "unknown: not investigated",
            "unknown: not-investigated",
            "unknown: checked it",
            "unknown: tried to profile",
            "unknown: tried to run it",
            "unknown: tried to load it",
            "unknown: tried to decode it",
            "commit: rerun pending",
            {"attribution": "unknown", "tried": "not-investigated"},
            {"attribution": "unknown", "tried": "checked it"},
            {"attribution": "unknown", "tried": "tried to profile"},
            {"attribution": "commit", "method": "none", "finding": "none"},
        ):
            c_mut = json.loads(child_path.read_text(encoding="utf-8"))
            c_mut["values"][1].pop("baseline_record", None)
            c_mut["values"][1].pop("baseline_value", None)
            c_mut["values"][1]["cause"] = bad_cause
            child_path.write_text(json.dumps(c_mut, indent=2) + "\n", encoding="utf-8")
            self.assertIn("cause", "\n".join(check_metrics_history(repo, require_fresh=False)))

    def test_repeat_run_on_evidence_only_head_and_evidence_rebase_stay_valid(self) -> None:
        """Repeat measurement on evidence-only HEAD resolves to code commit; evidence-only rebase preserves anchor."""
        repo = self._make_disposable_repo()
        code_sha = _git(repo, "rev-parse", "HEAD")
        self._record_and_commit_entry(
            repo,
            measured_commit=code_sha,
            recorded_at=dt.datetime(2026, 12, 30, 17, 0, 0, tzinfo=dt.UTC),
        )
        # HEAD is now an evidence-only commit; recording with measured_commit="HEAD" resolves to code_sha!
        self._record_and_commit_entry(
            repo,
            measured_commit="HEAD",
            recorded_at=dt.datetime(2026, 12, 30, 17, 5, 0, tzinfo=dt.UTC),
        )
        entries, _ = load_history_entries(repo)
        self.assertEqual([e.data["measured_commit"] for e in entries], [code_sha, code_sha])
        self.assertEqual(check_metrics_history(repo, require_fresh=True), [])

        # Partial telemetry on a real iOS run stamped with the evidence-only HEAD resolves to code_sha!
        evidence_head_sha = _git(repo, "rev-parse", "HEAD")
        self.assertNotEqual(evidence_head_sha, code_sha)
        real_partial = {
            "source_commit": evidence_head_sha,
            "device_class": "floor-mobile",
            "hardware_model": "iPad15,3",
            "os_version": "27.2.1",
            "os_build": "24B156",
            "safari_tabs_open": 14,
            "post_count": 20,
            "min_filter_count": 3,
            "max_filter_count": 5,
            "gate_passed": True,
            "phys_footprint_peak_mib": 108.6,
            "cap_headroom_mib": 15.4,
            "jetsam_headroom_mib": 71.4,
            "jetsam_kills": 0,
            "fresh_pid_runs": [],
        }
        rep_path = repo.parent / "partial-ios.json"
        rep_path.write_text(json.dumps(real_partial), encoding="utf-8")
        proc = subprocess.run(
            [
                sys.executable,
                str(INFERENCE_CLI),
                "--root",
                str(repo),
                "record-metrics-history",
                "--measured-commit",
                "HEAD",
                "--device-or-host",
                "floor-mobile",
                "--ios-real-load-report",
                str(rep_path),
            ],
            env=_clean_env(),
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        entries2, _ = load_history_entries(repo)
        ios_rec = [e.data for e in entries2 if e.data["device_or_host"] == "floor-mobile"][0]
        self.assertEqual(ios_rec["outcome"], "pass")
        self.assertEqual(ios_rec["os_version"]["version"], "27.2.1")
        self.assertEqual(check_metrics_history(repo, require_fresh=False), [])

    def test_feature_branch_two_runs_remain_valid_after_merge_to_main(self) -> None:
        """Two comparable runs on a feature branch stay valid after merging to main (baseline_main_commit)."""
        repo = self._make_disposable_repo()
        main_sha = _git(repo, "rev-parse", "HEAD")
        self._record_and_commit_entry(
            repo,
            measured_commit=main_sha,
            recorded_at=dt.datetime(2026, 12, 30, 17, 0, 0, tzinfo=dt.UTC),
        )
        _git(repo, "checkout", "-q", "-b", "perf/two-steps")
        (repo / "Sources" / "BasalRuntime" / "Engine.swift").write_text("public enum Engine { static let a = 1 }\n", encoding="utf-8")
        _git(repo, "add", "Sources/BasalRuntime/Engine.swift")
        _git(repo, "commit", "-q", "-m", "Step 1")
        s1_sha = _git(repo, "rev-parse", "HEAD")
        self._record_and_commit_entry(
            repo,
            measured_commit=s1_sha,
            recorded_at=dt.datetime(2026, 12, 30, 17, 10, 0, tzinfo=dt.UTC),
        )
        (repo / "Sources" / "BasalRuntime" / "Engine.swift").write_text("public enum Engine { static let a = 2 }\n", encoding="utf-8")
        _git(repo, "add", "Sources/BasalRuntime/Engine.swift")
        _git(repo, "commit", "-q", "-m", "Step 2")
        s2_sha = _git(repo, "rev-parse", "HEAD")
        self._record_and_commit_entry(
            repo,
            measured_commit=s2_sha,
            recorded_at=dt.datetime(2026, 12, 30, 17, 20, 0, tzinfo=dt.UTC),
        )
        self.assertEqual(check_metrics_history(repo, require_fresh=True), [])

        # Fast-forward merge to main: both Step 1 and Step 2 remain valid without rewriting append-only history!
        _git(repo, "checkout", "-q", "main")
        _git(repo, "merge", "-q", "--ff-only", "perf/two-steps")
        self.assertEqual(check_metrics_history(repo, require_fresh=True), [])

    def test_workload_grammar_serial_flag_fqdn_vs_dot_and_unknown_commit_rejected(self) -> None:
        """Reject --serial, 3-label FQDN hostnames, 'vs.' comparisons, bad workloads, and missing commits."""
        repo = self._make_disposable_repo()
        measured_sha = _git(repo, "rev-parse", "HEAD")
        entry_path = self._record_and_commit_entry(repo, measured_commit=measured_sha)
        baseline = json.loads(entry_path.read_text(encoding="utf-8"))

        for mutate_fn, expected_msg in (
            (lambda d: d["values"][0].__setitem__("command", "decisions check --serial C02ABC123456"), "device identifier"),
            (lambda d: d["values"][0].__setitem__("command", "decisions check --manifest runner.example.com/m.json"), "hostname"),
            (lambda d: d["values"][0].__setitem__("command", "decisions check --manifest mac.lab.uk/m.json"), "hostname"),
            (lambda d: d["values"][0].__setitem__("command", "decisions check --manifest worker.lab.rs/m.json"), "hostname"),
            (lambda d: d["values"][0].__setitem__("command", "decisions check --manifest worker.lab.construction/m.json"), "hostname"),
            (lambda d: d["values"][0].__setitem__("command", "decisions check --manifest worker.42lab.com/m.json"), "hostname"),
            (lambda d: d["values"][0].__setitem__("command", "decisions check --manifest worker.lab.xn--p1ai/m.json"), "hostname"),
            (lambda d: d["values"][0].__setitem__("threshold_reason", "pico-t vs. pico"), "quality/comparison"),
            (lambda d: d["values"][0].__setitem__("threshold_reason", "pico-t vs. basal-omni-pico-Q8_0"), "quality/comparison"),
            (lambda d: d["values"][0].__setitem__("threshold_reason", "pico-t-Q8_0 versus basal-omni-pico-Q8_0"), "quality/comparison"),
            (lambda d: d["values"][0].__setitem__("threshold_reason", "pico-t-Q8_0 compared against basal-omni-pico-Q8_0"), "quality/comparison"),
            (lambda d: d["values"][0].__setitem__("threshold_reason", "llama3 compared against pico-t"), "quality/comparison"),
            (lambda d: d["values"][0].__setitem__("threshold_reason", "stock compared against pico"), "quality/comparison"),
            (lambda d: d["values"][0].__setitem__("threshold_reason", "`pico-t-Q8_0` against `basal-omni-pico-Q8_0`"), "quality/comparison"),
            (lambda d: d["values"][0].__setitem__("workload", "runner.lab.example.com"), "workload"),
            (lambda d: d["values"][0].__setitem__("workload", "pico-t outperformed pico"), "workload"),
            (lambda d: d.__setitem__("measured_commit", "f" * 40) or d.__setitem__("code_tree_hash", "sha256:" + "0" * 64), "contract/profiles.yaml not found"),
        ):
            mutated = json.loads(json.dumps(baseline))
            mutate_fn(mutated)
            entry_path.write_text(json.dumps(mutated, indent=2) + "\n", encoding="utf-8")
            errs = "\n".join(check_metrics_history(repo, require_fresh=False))
            self.assertIn(expected_msg, errs)

    def test_decisions_check_command_ios_command_derivation_and_causes_json(self) -> None:
        """Reject echo/shell fakes, derive matching iOS commands, and attach --causes-json to imports."""
        commit = "a" * 40
        valid_report: dict[str, Any] = {
            "source_commit": commit,
            "profiles": [
                {
                    "profile": "macos-decision",
                    "device_checks": {
                        "model_05": {
                            "all_finite": True,
                            "max_abs_diff": "0.0",
                            "max_abs_diff_vs_cpu_reference": "0.0001",
                            "status": "pass",
                        }
                    },
                }
            ],
        }
        good_cmd = 'swift build --disable-keychain --product decisions && swift build --disable-keychain --product decisions-reference && BIN_DIR="$(swift build --disable-keychain --show-bin-path)" && "$BIN_DIR/decisions" check --manifest "$MAC_MODEL_DIR/macos-decision.release.json" --profile macos-decision --contract-dir contract --reference-bin "$BIN_DIR/decisions-reference"'
        for bad_cmd in (
            "true",
            "not-a-real-executable",
            "echo 'decisions check --manifest m --profile macos-decision'",
            ".build/debug/decisions check --manifest m.json --profile macos-decision --contract-dir contract --reference-bin .build/debug/decisions-reference",
            "swift run decisions check --manifest <release.json> --profile macos-decision",
        ):
            with self.assertRaises(ValueError):
                extract_decisions_check_values("macos-decision", valid_report, bad_cmd, expected_commit=commit)

        # Wrong or missing source_commit must fail loudly.
        with self.assertRaises(ValueError):
            extract_decisions_check_values("macos-decision", valid_report, good_cmd, expected_commit="b" * 40)
        no_commit = dict(valid_report)
        del no_commit["source_commit"]
        with self.assertRaises(ValueError):
            extract_decisions_check_values("macos-decision", no_commit, good_cmd, expected_commit=commit)

        # iOS real-load derives matching --posts 30 when command is omitted and rejects mismatched --posts 20.
        real_30 = {
            "source_commit": commit,
            "device_class": "floor-mobile",
            "hardware_model": "iPad15,3",
            "os_version": "27.2.1",
            "os_build": "24B156",
            "safari_tabs_open": 14,
            "post_count": 30,
            "min_filter_count": 3,
            "max_filter_count": 5,
            "gate_passed": True,
            "phys_footprint_peak_mib": 109.1,
            "cap_headroom_mib": 14.9,
            "jetsam_headroom_mib": 70.9,
            "jetsam_kills": 0,
            "fresh_pid_runs": [],
        }
        vals_30, _, _ = extract_ios_real_load_values(
            real_30, None, expected_commit=commit, expected_device_or_host="floor-mobile"
        )
        self.assertIn("--posts 30", vals_30[0]["command"])
        for bad_ios_cmd in (
            'bench/scripts/run-ios-real-load-qualification.sh --model-dir "$IOS_MODEL_DIR" --tabs 12-15 --posts 20 --filters 3-5',
            'bench/scripts/run-ios-real-load-qualification.sh --model-dir "$IOS_MODEL_DIR" --tabs=12-15 --posts=20 --filters=3-5',
            'bench/scripts/run-ios-real-load-qualification.sh --model-dir "$IOS_MODEL_DIR" --tabs 12-15 --filters 3-5',
            'bench/scripts/run-ios-real-load-qualification.sh --model-dir "$IOS_MODEL_DIR" --pos 30 --tabs 12-15 --filters 3-5',
            'bench/scripts/run-ios-real-load-qualification.sh --model-dir "$IOS_MODEL_DIR" --evaluate-only /tmp/x --posts 30',
            'bench/scripts/run-ios-real-load-qualification.sh --model-dir "$IOS_MODEL_DIR" --out-dir --evaluate-only --posts 30',
            "echo fake",
        ):
            with self.assertRaises(ValueError):
                extract_ios_real_load_values(
                    real_30,
                    bad_ios_cmd,
                    expected_commit=commit,
                    expected_device_or_host="floor-mobile",
                )

        # --causes-json attaches cause evidence to imported report rows while preserving source_commit check.
        repo = self._make_disposable_repo()
        head_sha = _git(repo, "rev-parse", "HEAD")
        rep_file = repo.parent / "dc-report.json"
        rep_file.write_text(
            json.dumps({**valid_report, "source_commit": head_sha, "reproducible_command": good_cmd}),
            encoding="utf-8",
        )
        causes_file = repo.parent / "causes.json"
        causes_file.write_text(
            json.dumps({"reference_delta": "commit head (verified via rerun at parent commit): quantization rounding"}),
            encoding="utf-8",
        )
        proc = subprocess.run(
            [
                sys.executable,
                str(INFERENCE_CLI),
                "--root",
                str(repo),
                "record-metrics-history",
                "--measured-commit",
                head_sha,
                "--device-or-host",
                "floor-mac",
                "--decisions-check-report",
                f"macos-decision={rep_file}",
                "--causes-json",
                str(causes_file),
            ],
            env=_clean_env(),
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        entries, _ = load_history_entries(repo)
        ref_row = [v for v in entries[0].data["values"] if v["metric"] == "reference_delta"][0]
        self.assertIn("quantization rounding", ref_row["cause"])

    def test_blocked_floor_mac_defaults_to_decisions_check_and_rejects_os_overrides(self) -> None:
        """Blocked floor-mac rejects even '--os-version unknown' and defaults to Mac decisions-check rows."""
        repo = self._make_disposable_repo()
        measured_sha = _git(repo, "rev-parse", "HEAD")

        for os_flag in ("26.5.2", "unknown"):
            bad_os = subprocess.run(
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
                    "--os-version",
                    os_flag,
                    "--blocked-device",
                    "floor-mac unreachable",
                    "--stop-on-blocked",
                ],
                env=_clean_env(),
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(bad_os.returncode, 2)
            self.assertIn("must remain 'unknown'", bad_os.stderr)

        ok_blocked = subprocess.run(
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
                "floor-mac unreachable",
                "--stop-on-blocked",
            ],
            env=_clean_env(),
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(ok_blocked.returncode, 3, ok_blocked.stderr)
        entries, _ = load_history_entries(repo)
        self.assertEqual(len(entries), 1)
        data = entries[0].data
        self.assertEqual(data["os_version"], {"name": "macOS", "version": "unknown", "build": "unknown"})
        self.assertEqual(
            [v["metric"] for v in data["values"]],
            ["readout_all_finite", "state_reuse_delta", "reference_delta"],
        )
        self.assertEqual(check_metrics_history(repo, require_fresh=False), [])
