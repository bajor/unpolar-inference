"""Native Python behavioral and REL-02 tests for 078b (@task-078b, B1-B5, A1, seeded deviations)."""

from __future__ import annotations

import hashlib
import json
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path
from typing import Any

from lib.metrics_history_record import write_history_entry
from lib.release_info import (
    build_release_info,
    format_canonical_json,
    parse_package_binary_targets,
    write_perf11_evidence,
)
from lib.release_pipeline import check_rel02, run_release_publish

REPO_ROOT = Path(__file__).resolve().parents[2]
CI_YML = REPO_ROOT / ".github" / "workflows" / "ci.yml"

IOS_ENV = {
    "n_ctx": 1024, "n_batch": 512, "n_ubatch": 64, "n_threads": 4,
    "n_seq_max": 2, "n_outputs_max": 2, "state_reuse": "sequence_copy",
}
MAC_ENV = {
    "n_ctx": 2048, "n_batch": 512, "n_ubatch": 128, "n_threads": 4,
    "n_seq_max": 2, "n_outputs_max": 2, "state_reuse": "sequence_copy",
}
IOS_SHA = {"ios-arm64": "05b1df33d1a5803a510b80b69fd70a79ff8d0a28875d138f4b7147e4ce9411a4"}
MAC_METAL_SHA = {"macos-arm64": "882fe2687f5ad4d146ccb81687f11232a88b7a5ed2ff5020a94a511b1680b6c6"}
MAC_CPU_SHA = {"macos-arm64": "9d484db7ee3a61d32f6abff3e134b9bb8f0ac1d8cb39a1363a646c6fc822b6bf"}


def _git(repo: Path, *args: str) -> str:
    env = {
        k: v
        for k, v in os.environ.items()
        if k
        not in (
            "GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_INDEX_FILE",
            "GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_PREFIX",
        )
    }
    proc = subprocess.run(
        ["git", "-C", str(repo), *args],
        env=env,
        capture_output=True,
        text=True,
        check=True,
    )
    return proc.stdout.strip()


def _render_charts(repo: Path) -> None:
    swiftc = shutil.which("swiftc")
    sources = sorted((REPO_ROOT / "Sources" / "perf-charts").glob("*.swift"))
    assert swiftc and sources, "swiftc and Sources/perf-charts required"
    hasher = hashlib.sha256()
    for src in sources:
        hasher.update(src.name.encode("utf-8"))
        hasher.update(src.read_bytes())
    cache_dir = Path(tempfile.gettempdir()) / "unpolar-perf-charts-bin"
    cache_dir.mkdir(parents=True, exist_ok=True)
    bin_path = cache_dir / f"perf-charts-{hasher.hexdigest()[:16]}"
    if not bin_path.is_file():
        tmp_bin = cache_dir / f".perf-charts-test-{os.getpid()}-{hasher.hexdigest()[:12]}"
        subprocess.run(
            [swiftc, "-parse-as-library", "-O", *[str(p) for p in sources], "-o", str(tmp_bin)],
            check=True,
            capture_output=True,
            text=True,
        )
        os.replace(tmp_bin, bin_path)
    subprocess.run(
        [
            str(bin_path),
            "--repo-root", str(repo),
            "--history-dir", str(repo / "docs/measurements/history"),
            "--charts-dir", str(repo / "docs/measurements/charts"),
        ],
        check=True,
        capture_output=True,
        text=True,
    )


def init_release_fixture_repo() -> Path:
    tmp = Path(tempfile.mkdtemp(prefix="unpolar-078b-test-"))
    shutil.copytree(REPO_ROOT / "contract", tmp / "contract")
    for rel in (
        "Package.swift",
        "README.md",
        "Sources/DecisionContract/DecisionContractModule.swift",
        "docs/measurements/2026-12-29-decision-runtime-qualification/report.json",
        "docs/measurements/2026-12-29-decision-runtime-qualification/bundle.json",
    ):
        src = REPO_ROOT / rel
        if src.is_file():
            dst = tmp / rel
            dst.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(src, dst)
    _git(tmp, "init", "-b", "main")
    _git(tmp, "config", "user.name", "Release Test")
    _git(tmp, "config", "user.email", "release@unpolar.invalid")
    _git(tmp, "add", "-A")
    _git(tmp, "commit", "-m", "Initial fixture snapshot")
    return tmp


def commit_file(repo: Path, rel: str, content: str, msg: str = "Update") -> str:
    target = repo / rel
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_text(content, encoding="utf-8")
    _git(repo, "add", rel)
    _git(repo, "commit", "-m", msg)
    return _git(repo, "rev-parse", "HEAD")


FIXED_TOOL_VERSIONS = {"swift": "6.3.3", "xcode": "Xcode 26.6", "python": "3.14.6"}
IOS_OS_VERSION = {"name": "iPadOS", "version": "27.2.1", "build": "24B156"}
MAC_OS_VERSION = {"name": "macOS", "version": "26.5.2", "build": "25F84"}


def seed_floor_evidence(
    repo: Path,
    *,
    include_mobile: bool = True,
    include_decisions_check: bool = True,
    mobile_peak: float = 108.20,
    mobile_cause: dict[str, str] | None = None,
) -> str:
    if include_mobile:
        peak_row: dict[str, Any] = {
            "metric": "engine_peak_mib", "statistic": "peak", "unit": "MiB",
            "value": mobile_peak, "min_value": round(mobile_peak - 0.1, 2),
            "max_value": round(mobile_peak + 0.1, 2),
            "profile": "ios-decision", "workload": "bench:ios-qualification",
            "command": "bench/qualification/ios/run_ios_qualification.py",
            "threshold_pct": 1.0, "outcome": "fail" if mobile_peak > 110.0 else "pass",
        }
        if mobile_cause is not None:
            peak_row["cause"] = mobile_cause
        elif mobile_peak > 110.0:
            peak_row["cause"] = {
                "attribution": "seeded temporary buffer allocation exceeding declared 110.00 MiB bound",
                "method": "profiled diff and reran parent commit on floor-mobile",
                "finding": "confirmed +6.80 MiB peak footprint delta from temporary scratch buffer",
            }
        write_history_entry(
            repo,
            measured_commit="HEAD",
            device_or_host="floor-mobile",
            build="ios-cpu-blas",
            hardware_model="iPad15,3",
            os_version=IOS_OS_VERSION,
            tool_versions=FIXED_TOOL_VERSIONS,
            observed_envelope=IOS_ENV,
            observed_binary_sha256=IOS_SHA,
            values=[
                peak_row,
                {
                    "metric": "artifact_bytes", "statistic": "exact", "unit": "bytes",
                    "value": 575_628_192, "profile": "ios-decision",
                    "workload": "bench:ios-qualification",
                    "command": "bench/qualification/ios/run_ios_qualification.py",
                    "threshold_pct": 0, "outcome": "pass",
                },
            ],
        )
    for bld, sha, peak in (
        ("macos-metal", MAC_METAL_SHA, 242.50),
        ("macos-cpu-ref", MAC_CPU_SHA, 188.90),
    ):
        mac_values: list[dict[str, Any]] = [
            {
                "metric": "engine_peak_mib", "statistic": "peak", "unit": "MiB",
                "value": peak, "min_value": round(peak - 0.5, 2),
                "max_value": round(peak + 0.5, 2),
                "profile": "macos-decision", "workload": f"bench:{bld}-qualification",
                "command": "bench/qualification/macos/run_macos_qualification.py",
                "threshold_pct": 1.0, "outcome": "pass",
            },
            {
                "metric": "artifact_bytes", "statistic": "exact", "unit": "bytes",
                "value": 811_843_104, "profile": "macos-decision",
                "workload": f"bench:{bld}-qualification",
                "command": "bench/qualification/macos/run_macos_qualification.py",
                "threshold_pct": 0, "outcome": "pass",
            },
        ]
        if bld == "macos-metal" and include_decisions_check:
            for prof in ("ios-decision", "macos-decision"):
                mac_values.append(
                    {
                        "metric": "readout_all_finite", "statistic": "exact", "unit": "boolean",
                        "value": True, "profile": prof, "workload": f"decisions-check:{prof}",
                        "command": f"tools/inference run-decisions-check --profile {prof}",
                        "threshold_pct": 0, "outcome": "pass",
                    }
                )
        write_history_entry(
            repo,
            measured_commit="HEAD",
            device_or_host="floor-mac",
            build=bld,
            hardware_model="Mac16,12",
            os_version=MAC_OS_VERSION,
            tool_versions=FIXED_TOOL_VERSIONS,
            observed_envelope=MAC_ENV,
            observed_binary_sha256=sha,
            values=mac_values,
        )
    _render_charts(repo)
    _git(repo, "add", "docs/measurements/history", "docs/measurements/charts")
    _git(repo, "commit", "-m", "Record floor-device PERF-11 evidence and HIST-02 charts")
    return _git(repo, "rev-parse", "HEAD")


class ReleasePipelineTests(unittest.TestCase):
    def test_b1_b3_shipped_minor_and_docs_only_release_rules(self) -> None:
        """@task-078b B1/B3 @task-066a B3: shipped edit tags MINOR without mutating Package.swift; docs tags none."""
        repo = init_release_fixture_repo()
        try:
            cur_ver = int((repo / "contract/VERSION").read_text(encoding="utf-8").strip())
            _git(repo, "tag", "-a", f"v{cur_ver}.0.0", "-m", f"Seed v{cur_ver}.0.0", "HEAD")
            pkg_before = (repo / "Package.swift").read_text(encoding="utf-8")

            # B3: docs-only merge creates no tag.
            commit_file(repo, "docs/notes.md", "# Docs only\n", msg="Docs only edit")
            code, out = run_release_publish(repo, head="HEAD")
            self.assertEqual(code, 0, out)
            self.assertIn("tagging nothing", out)
            self.assertEqual(set(_git(repo, "tag", "-l").splitlines()), {f"v{cur_ver}.0.0"})

            # B1: Sources/** edit keeping contract/VERSION tags next MINOR.
            mod_rel = "Sources/DecisionContract/DecisionContractModule.swift"
            commit_file(repo, mod_rel, (repo / mod_rel).read_text(encoding="utf-8") + "\n", msg="Decode tweak")
            seed_floor_evidence(repo)
            code, out = run_release_publish(
                repo,
                head="HEAD",
                verify_remote_assets=True,
                asset_checker=lambda _url, _sha: (True, "sha256 verified"),
            )
            self.assertEqual(code, 0, out)
            self.assertEqual(
                set(_git(repo, "tag", "-l").splitlines()),
                {f"v{cur_ver}.0.0", f"v{cur_ver}.1.0"},
            )
            self.assertEqual((repo / "Package.swift").read_text(encoding="utf-8"), pkg_before)
        finally:
            shutil.rmtree(repo, ignore_errors=True)

    def test_b2_contract_version_raise_tags_next_major(self) -> None:
        """@task-078b B2 @task-066a B3: raising contract/VERSION tags next MAJOR."""
        repo = init_release_fixture_repo()
        try:
            cur_ver = int((repo / "contract/VERSION").read_text(encoding="utf-8").strip())
            next_ver = cur_ver + 1
            _git(repo, "tag", "-a", f"v{cur_ver}.0.0", "-m", f"Seed v{cur_ver}.0.0", "HEAD")

            commit_file(repo, "contract/VERSION", f"{next_ver}\n", msg="Raise contract VERSION")
            seed_floor_evidence(repo)
            code, out = run_release_publish(repo, head="HEAD")
            self.assertEqual(code, 0, out)
            self.assertEqual(
                set(_git(repo, "tag", "-l").splitlines()),
                {f"v{cur_ver}.0.0", f"v{next_ver}.0.0"},
            )
        finally:
            shutil.rmtree(repo, ignore_errors=True)

    def test_b4_missing_or_failing_floor_mobile_blocks_release_and_next_green_merge_tags(self) -> None:
        """@task-078b B4: missing/failing floor-mobile PERF-11 blocks tag; next green merge tags."""
        repo = init_release_fixture_repo()
        try:
            cur_ver = int((repo / "contract/VERSION").read_text(encoding="utf-8").strip())
            _git(repo, "tag", "-a", f"v{cur_ver}.0.0", "-m", f"Seed v{cur_ver}.0.0", "HEAD")

            # Missing floor-mobile entry fails naming floor-mobile and makes no tag.
            mod_rel = "Sources/DecisionContract/DecisionContractModule.swift"
            commit_file(repo, mod_rel, (repo / mod_rel).read_text(encoding="utf-8") + "\n", msg="Shipped edit 1")
            seed_floor_evidence(repo, include_mobile=False)
            code, out = run_release_publish(repo, head="HEAD")
            self.assertNotEqual(code, 0)
            self.assertIn("floor-mobile", out)
            self.assertEqual(set(_git(repo, "tag", "-l").splitlines()), {f"v{cur_ver}.0.0"})

            # Failing floor-mobile peak (> 110.00 MiB) makes no tag.
            commit_file(repo, mod_rel, (repo / mod_rel).read_text(encoding="utf-8") + "\n", msg="Shipped edit 2")
            seed_floor_evidence(repo, include_mobile=True, mobile_peak=115.0)
            code, out = run_release_publish(repo, head="HEAD")
            self.assertNotEqual(code, 0)
            self.assertIn("floor-mobile", out)
            self.assertEqual(set(_git(repo, "tag", "-l").splitlines()), {f"v{cur_ver}.0.0"})

            # Next green merge produces the MINOR tag.
            commit_file(repo, mod_rel, (repo / mod_rel).read_text(encoding="utf-8") + "\n", msg="Fix regression")
            seed_floor_evidence(
                repo,
                include_mobile=True,
                mobile_peak=108.15,
                mobile_cause={
                    "attribution": "reverted temporary scratch buffer allocation on floor-mobile",
                    "method": "profiled diff and reran parent commit on floor-mobile",
                    "finding": "restored engine_peak_mib from 115.00 MiB to 108.15 MiB",
                },
            )
            code, out = run_release_publish(repo, head="HEAD")
            self.assertEqual(code, 0, out)
            self.assertEqual(
                set(_git(repo, "tag", "-l").splitlines()),
                {f"v{cur_ver}.0.0", f"v{cur_ver}.1.0"},
            )
        finally:
            shutil.rmtree(repo, ignore_errors=True)

    def test_b5_release_info_deterministic_and_complete(self) -> None:
        """@task-078b B5: release-info run twice prints identical JSON with all required facts."""
        repo = init_release_fixture_repo()
        try:
            cur_ver = int((repo / "contract/VERSION").read_text(encoding="utf-8").strip())
            head_sha = seed_floor_evidence(repo)
            ev_path = repo / "build/perf11/perf11-evidence.json"
            ev_code, ev_out = write_perf11_evidence(repo, head="HEAD", out_path=ev_path)
            self.assertEqual(ev_code, 0, ev_out)

            rel_out = repo / "build/release/release.json"
            code, out = run_release_publish(
                repo,
                head="HEAD",
                evidence_ref="https://github.com/bajor/unpolar-inference/actions/runs/12345",
                perf11_artifact=ev_path,
                out_path=rel_out,
            )
            self.assertEqual(code, 0, out)
            tag = f"v{cur_ver}.0.0"

            p1, e1 = build_release_info(repo, tag)
            p2, e2 = build_release_info(repo, tag, perf11_artifact=ev_path)
            self.assertEqual(e1, [])
            self.assertEqual(e2, [])
            assert p1 is not None and p2 is not None
            self.assertEqual(format_canonical_json(p1), format_canonical_json(p2))
            self.assertEqual(rel_out.read_text(encoding="utf-8"), format_canonical_json(p1) + "\n")
            self.assertEqual(p1["tag"], tag)
            self.assertEqual(p1["source_commit"], head_sha)
            self.assertEqual(p1["contract_version"], cur_ver)
            self.assertIn("LlamaRuntime", p1["binary_digests"]["xcframeworks"])
            self.assertIn("LlamaReference", p1["binary_digests"]["xcframeworks"])
            self.assertEqual(len(p1["history_entries"]), 3)
            self.assertEqual(p1["chart_index"]["path"], "docs/measurements/charts/README.md")
            self.assertGreater(p1["chart_index"]["chart_count"], 0)

            # Tampered/wrong-commit perf11-evidence.json is rejected.
            bad_ev = repo / "build/perf11/bad-evidence.json"
            bad_doc = json.loads(ev_path.read_text(encoding="utf-8"))
            bad_doc["code_tree_hash"] = "0" * 64
            bad_ev.write_text(json.dumps(bad_doc), encoding="utf-8")
            _, bad_errs = build_release_info(repo, tag, perf11_artifact=bad_ev)
            self.assertTrue(any("code_tree_hash" in e for e in bad_errs), bad_errs)
        finally:
            shutil.rmtree(repo, ignore_errors=True)

    def test_seeded_deviations_and_rel02_invariants(self) -> None:
        """@task-078b seeded deviations: MINOR on contract raise, reused history, moved/deleted/off-main tags."""
        repo = init_release_fixture_repo()
        try:
            cur_ver = int((repo / "contract/VERSION").read_text(encoding="utf-8").strip())
            root_sha = _git(repo, "rev-list", "--max-parents=0", "HEAD").splitlines()[-1]
            first_sha = seed_floor_evidence(repo)
            pub0_code, pub0_out = run_release_publish(repo, head="HEAD")
            self.assertEqual(pub0_code, 0, pub0_out)

            # Record durable tools/release-tags.json baseline for v{cur_ver}.0.0.
            ledger_doc = {
                "schema": 1,
                "root_commit": root_sha,
                "releases": {
                    f"v{cur_ver}.0.0": {"commit": first_sha, "legacy_pre_078b": True}
                },
            }
            commit_file(
                repo,
                "tools/release-tags.json",
                json.dumps(ledger_doc, indent=2) + "\n",
                msg="Add release tag ledger",
            )

            # Non-release asset tags (llamacpp-*, picot-*) are distinct and ignored by REL-02.
            _git(repo, "tag", "llamacpp-b12110-54c34245c6b8", first_sha)
            _git(repo, "tag", "picot-f13a8cd5-e2c70b02ac52-r1", first_sha)
            self.assertEqual(check_rel02(repo, require_main=True), [])

            # Seeded deviation 2: reuse previous passing tag's history for a changed tree -> fails.
            mod_rel = "Sources/DecisionContract/DecisionContractModule.swift"
            changed_sha = commit_file(
                repo, mod_rel, (repo / mod_rel).read_text(encoding="utf-8") + "\n", msg="Changed without re-measure"
            )
            code, out = run_release_publish(repo, head="HEAD")
            self.assertNotEqual(code, 0)
            self.assertIn("HIST-01", out)
            self.assertEqual(set(_git(repo, "tag", "-l", "v*").splitlines()), {f"v{cur_ver}.0.0"})

            # Manually pushed post-078b tag without PERF-11 fails --verify-post-078b-tag-perf11.
            _git(repo, "tag", "-a", f"v{cur_ver}.1.0", "-m", "Manual unmeasured tag", changed_sha)
            post_errs = check_rel02(repo, require_main=True, verify_post_078b_tag_perf11=True)
            self.assertTrue(any(f"v{cur_ver}.1.0" in e for e in post_errs), post_errs)
            _git(repo, "tag", "-d", f"v{cur_ver}.1.0")

            # Seeded deviation 1: tag a MINOR for a contract raise -> REL-02 fails.
            next_ver = cur_ver + 1
            commit_file(repo, "contract/VERSION", f"{next_ver}\n", msg="Raise VERSION")
            _git(repo, "tag", "-a", f"v{cur_ver}.1.0", "-m", "Bad minor on contract raise", "HEAD")
            errs = check_rel02(repo, require_main=True)
            self.assertTrue(any("MINOR release" in e and "contract/VERSION" in e for e in errs), errs)
            _git(repo, "tag", "-d", f"v{cur_ver}.1.0")

            # Seeded deviation 3a: move an existing vMAJOR.MINOR.0 tag -> caught by durable ledger alone.
            _git(repo, "tag", "-f", "-a", f"v{cur_ver}.0.0", "-m", "Moved tag", changed_sha)
            moved_errs = check_rel02(repo)
            self.assertTrue(any("moved" in e for e in moved_errs), moved_errs)

            # Seeded deviation 3b: delete an existing vMAJOR.MINOR.0 tag -> caught by durable ledger alone.
            _git(repo, "tag", "-d", f"v{cur_ver}.0.0")
            del_errs = check_rel02(repo)
            self.assertTrue(any("deleted" in e for e in del_errs), del_errs)
            _git(repo, "tag", "-a", f"v{cur_ver}.0.0", "-m", "Restore tag", first_sha)

            # Seeded deviation 3c: release tag on commit outside main -> REL-02 fails.
            _git(repo, "checkout", "-b", "feature/off-main", first_sha)
            off_sha = commit_file(repo, "README.md", "# Off-main commit\n", msg="Off-main")
            _git(repo, "tag", "-a", f"v{cur_ver}.1.0", "-m", "Off-main tag", off_sha)
            off_errs = check_rel02(repo, main_ref="main")
            self.assertTrue(any("outside main" in e for e in off_errs), off_errs)

            # Branch release attempt with require_main=True fails; --allow-non-main fails with --push.
            pub_code, pub_out = run_release_publish(repo, head="HEAD", main_ref="main", require_main=True)
            self.assertNotEqual(pub_code, 0)
            self.assertIn("outside main", pub_out)
            non_main_push_code, non_main_push_out = run_release_publish(
                repo, head="HEAD", require_main=False, push=True
            )
            self.assertNotEqual(non_main_push_code, 0)
            self.assertIn("--allow-non-main is forbidden", non_main_push_out)
        finally:
            shutil.rmtree(repo, ignore_errors=True)

    def test_decisions_check_perf11_artifact_and_release_resume_guards(self) -> None:
        """Verify decisions-check gate, --require-perf11-artifact, --base push range, and GH Release resume."""
        repo = init_release_fixture_repo()
        try:
            cur_ver = int((repo / "contract/VERSION").read_text(encoding="utf-8").strip())
            mod_rel = "Sources/DecisionContract/DecisionContractModule.swift"

            # Missing decisions-check readout evidence blocks release.
            seed_floor_evidence(repo, include_decisions_check=False)
            dc_code, dc_out = run_release_publish(repo, head="HEAD")
            self.assertNotEqual(dc_code, 0)
            self.assertIn("decisions check", dc_out)

            # Missing required --perf11-artifact blocks release even with valid committed evidence.
            commit_file(repo, mod_rel, (repo / mod_rel).read_text(encoding="utf-8") + "\n", msg="With check")
            seed_floor_evidence(repo, include_decisions_check=True)
            req_code, req_out = run_release_publish(repo, head="HEAD", require_perf11_artifact=True)
            self.assertNotEqual(req_code, 0)
            self.assertIn("--perf11-artifact", req_out)

            # Publish initial release v{cur_ver}.0.0, then resume incomplete GitHub Release + asset upload.
            rel_out = repo / "build/release/release.json"
            ok_code, ok_out = run_release_publish(repo, head="HEAD", out_path=rel_out)
            self.assertEqual(ok_code, 0, ok_out)
            tag = f"v{cur_ver}.0.0"

            gh_calls: list[list[str]] = []

            def fake_gh_missing_release(args: list[str]) -> subprocess.CompletedProcess[str]:
                gh_calls.append(args)
                if args[:3] == ["gh", "release", "view"]:
                    return subprocess.CompletedProcess(args, 1, "", "release not found")
                return subprocess.CompletedProcess(args, 0, "ok", "")

            res_code, res_out = run_release_publish(
                repo,
                head="HEAD",
                publish_github_release=True,
                out_path=rel_out,
                gh_runner=fake_gh_missing_release,
            )
            self.assertEqual(res_code, 0, res_out)
            self.assertTrue(any(c[:3] == ["gh", "release", "create"] for c in gh_calls), gh_calls)

            gh_calls.clear()

            def fake_gh_missing_asset(args: list[str]) -> subprocess.CompletedProcess[str]:
                gh_calls.append(args)
                if args[:3] == ["gh", "release", "view"]:
                    return subprocess.CompletedProcess(args, 0, '{"assets": []}', "")
                return subprocess.CompletedProcess(args, 0, "uploaded", "")

            up_code, up_out = run_release_publish(
                repo,
                head="HEAD",
                publish_github_release=True,
                out_path=rel_out,
                gh_runner=fake_gh_missing_asset,
            )
            self.assertEqual(up_code, 0, up_out)
            self.assertTrue(any(c[:3] == ["gh", "release", "upload"] for c in gh_calls), gh_calls)

            # --base scoping: docs-only push after an unreleased shipped edit tags nothing.
            orig_src = (repo / mod_rel).read_text(encoding="utf-8")
            unreleased_sha = commit_file(repo, mod_rel, orig_src + "// pending\n", msg="Pending src")
            docs_sha = commit_file(repo, "docs/after-pending.md", "# Docs\n", msg="Docs after pending")
            base_code, base_out = run_release_publish(repo, head=docs_sha, base=unreleased_sha)
            self.assertEqual(base_code, 0, base_out)
            self.assertIn("tagging nothing", base_out)
            self.assertEqual(set(_git(repo, "tag", "-l", "v*").splitlines()), {tag})

            # --base scoping: reverting shipped source back to prior tree still triggers a MINOR release.
            commit_file(repo, mod_rel, orig_src, msg="Revert src")
            rev_ev_sha = seed_floor_evidence(repo)
            rev_code, rev_out = run_release_publish(repo, head=rev_ev_sha, base=docs_sha)
            self.assertEqual(rev_code, 0, rev_out)
            self.assertEqual(
                set(_git(repo, "tag", "-l", "v*").splitlines()),
                {tag, f"v{cur_ver}.1.0"},
            )
        finally:
            shutil.rmtree(repo, ignore_errors=True)

    def test_remote_binary_target_asset_verification_fails_when_missing_or_mismatched(self) -> None:
        """@task-078b Deliver 1: missing or digest-mismatched remote XCFramework asset fails REL-02."""
        repo = init_release_fixture_repo()
        try:
            seed_floor_evidence(repo)
            code, out = run_release_publish(
                repo,
                head="HEAD",
                verify_remote_assets=True,
                asset_checker=lambda _url, _sha: (False, "asset digest mismatch"),
            )
            self.assertNotEqual(code, 0)
            self.assertIn("asset digest mismatch", out)
            self.assertEqual(_git(repo, "tag", "-l").splitlines(), [])
        finally:
            shutil.rmtree(repo, ignore_errors=True)

    def test_a1_release_workflow_and_scripts_name_no_consumers(self) -> None:
        """@task-078b A1: release workflow and helpers name no consuming repo or pipeline."""
        ci_text = CI_YML.read_text(encoding="utf-8")
        self.assertIn("\n  release:\n", ci_text)
        self.assertNotIn("\n  tag-contract-version:\n", ci_text)
        forbidden = (
            "unpolar-post-training",
            "unpolar-training",
            "unpolar-pin-bump",
            "github.com/bajor/unpolar/",
            "github.com/bajor/unpolar\"",
        )
        for path in (
            CI_YML,
            REPO_ROOT / "tools/lib/release_pipeline.py",
            REPO_ROOT / "Sources/decisions/DecisionsReleaseInfoCommand.swift",
        ):
            text = path.read_text(encoding="utf-8")
            for token in forbidden:
                self.assertNotIn(token, text, msg=f"{path.name} must not name consumer '{token}'")

        targets, errs = parse_package_binary_targets(
            (REPO_ROOT / "Package.swift").read_text(encoding="utf-8")
        )
        self.assertEqual(errs, [])
        self.assertEqual(sorted(targets.keys()), ["LlamaReference", "LlamaRuntime"])


if __name__ == "__main__":
    unittest.main()
