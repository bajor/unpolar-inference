"""Native behavioral and architecture tests for 066k (B1, B2, A1, @task-066k)."""

from __future__ import annotations

import ast
import json
import os
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

from lib.git_utils import match_glob
from lib.policy_and_release import load_protected_paths

REPO_ROOT = Path(__file__).resolve().parents[2]
SKILL_REL_DIR = ".agents/skills/verify-inference-contract"
SKILL_DIR = REPO_ROOT / SKILL_REL_DIR
SCRIPT_PATH = SKILL_DIR / "scripts/verify_inference_contract.py"

SCRUBBED_GIT_ENV = (
    "GIT_DIR",
    "GIT_WORK_TREE",
    "GIT_COMMON_DIR",
    "GIT_INDEX_FILE",
    "GIT_OBJECT_DIRECTORY",
    "GIT_ALTERNATE_OBJECT_DIRECTORIES",
    "GIT_PREFIX",
)

STDLIB_IMPORTS_ALLOWED = frozenset(
    {
        "__future__",
        "argparse",
        "collections",
        "datetime",
        "fnmatch",
        "json",
        "os",
        "pathlib",
        "re",
        "shutil",
        "subprocess",
        "sys",
        "tempfile",
        "typing",
    }
)


def _clean_env() -> dict[str, str]:
    env = dict(os.environ)
    for var in SCRUBBED_GIT_ENV:
        env.pop(var, None)
    return env


def _git(repo: Path, *args: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        ["git", *args], cwd=repo, env=_clean_env(), capture_output=True, text=True, check=False
    )


def _run_verifier(
    *args: str, script: Path = SCRIPT_PATH, cwd: Path = REPO_ROOT
) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        [sys.executable, str(script), *args],
        cwd=cwd,
        env=_clean_env(),
        capture_output=True,
        text=True,
        check=False,
    )


def _write_file(root: Path, rel: str, content: str) -> None:
    target = root / rel
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_text(content, encoding="utf-8")


def _create_fixture_repo(tmp: Path, *, with_contract: bool = True) -> Path:
    repo = tmp / "fixture-inference"
    repo.mkdir(parents=True, exist_ok=True)
    for args in (
        ("init", "-b", "main"),
        ("config", "user.name", "Fixture"),
        ("config", "user.email", "fixture@unpolar.invalid"),
    ):
        proc = _git(repo, *args)
        assert proc.returncode == 0, proc.stderr

    _write_file(
        repo,
        "AGENTS.md",
        (REPO_ROOT / "AGENTS.md").read_text(encoding="utf-8"),
    )
    _write_file(
        repo,
        "Package.swift",
        '// swift-tools-version: 6.0\nimport PackageDescription\n'
        'let package = Package(name: "DecisionKit", targets: [\n'
        '  .target(name: "DecisionContract", dependencies: [], path: "Sources/DecisionContract"),\n'
        '  .target(name: "ModelAdmission", dependencies: ["DecisionContract"], path: "Sources/ModelAdmission"),\n'
        '  .target(name: "BasalRuntime", dependencies: ["DecisionContract"], path: "Sources/BasalRuntime",\n'
        '          linkerSettings: [.linkedFramework("Metal", .when(platforms: [.macOS]))]),\n'
        "])\n",
    )
    _write_file(
        repo,
        "Sources/DecisionContract/Contract.swift",
        "/// Never call Date() here.\npublic struct ContractInput: Sendable { public let text: String }\n",
    )
    _write_file(
        repo,
        "Sources/ModelAdmission/Admission.swift",
        "import DecisionContract\npublic struct AdmissionCheck: Sendable { public let ok: Bool }\n",
    )
    _write_file(
        repo,
        "Sources/ModelPreparation/PreparationStamp.swift",
        "public struct PreparationStamp: Sendable {\n"
        "    public let artifactDigest: String\n"
        "    public let artifactValidationVersion: Int\n"
        "    public let runtimeBinaryDigest: String\n"
        "    public let tokenizerDigest: String\n"
        "    public let nUbatch: Int\n"
        "    public var isNonEmpty: Bool { !artifactDigest.isEmpty }\n"
        "}\n",
    )
    _write_file(
        repo,
        "Sources/BasalRuntime/RuntimeSettings.swift",
        "public struct RuntimeSettings: Sendable {\n"
        "    public let useExtraBufts: Bool = false\n"
        "    public let useMlock: Bool = false\n"
        "    public let useMmap: Bool = true\n"
        "    public let sequencesPerDecode: Int = 1\n"
        "    public func validate() -> Bool {\n"
        "        if useExtraBufts == true { return false }\n"
        "        return true\n"
        "    }\n"
        "}\n",
    )
    _write_file(
        repo,
        "licenses.yaml",
        "inputs:\n  - id: basal-engine\n    source: https://huggingface.co/Remek/basal-omni-pico\n    status: approved\n",
    )
    _write_file(
        repo,
        "scripts/build-llamacpp.sh",
        "#!/bin/sh\n"
        "cmake -B build-macos -DGGML_METAL=ON -DGGML_BLAS=ON\n"
        "cmake -B build-ios -DCMAKE_SYSTEM_NAME=iOS -DGGML_METAL=OFF -DGGML_BLAS=ON\n",
    )
    if with_contract:
        _write_file(repo, "contract/VERSION", "1\n")
        _write_file(
            repo,
            "contract/profiles.yaml",
            "profiles:\n"
            "  ios-decision:\n"
            "    envelope:\n"
            "      load_mode: MMAP\n"
            "      use_extra_bufts: false\n"
            "      flash_attn_type: disabled\n"
            "      lazy_mode: off\n"
            "      n_rs_seq: 0\n"
            "      ggml_metal: false\n"
            "  macos-decision:\n"
            "    envelope:\n"
            "      load_mode: MMAP\n"
            "      ggml_metal: true\n",
        )
    assert _git(repo, "add", "-A").returncode == 0
    assert _git(repo, "commit", "-m", "init fixture").returncode == 0
    assert _git(repo, "update-ref", "refs/remotes/origin/main", "HEAD").returncode == 0
    return repo


class VerifyInferenceContractStructureTests(unittest.TestCase):
    """@task-066k skill structure, stdlib-only purity, AGENTS.md, and hook wiring."""

    def test_skill_md_has_frontmatter_and_six_sections(self) -> None:
        text = (SKILL_DIR / "SKILL.md").read_text(encoding="utf-8")
        self.assertTrue(text.startswith("---\n"))
        self.assertIn("name: verify-inference-contract", text)
        self.assertIn("description:", text)
        for heading in ("## Launch", "## Doctor", "## Drive", "## Evidence", "## Cleanup", "## Helpers"):
            self.assertIn(heading, text)

    def test_feature_map_files_exist_with_four_h2_sections(self) -> None:
        features_dir = SKILL_DIR / "features"
        readme = (features_dir / "README.md").read_text(encoding="utf-8")
        expected_files = (
            "contract-version.md",
            "ios-no-metal.md",
            "purity.md",
            "envelope.md",
            "isolation.md",
        )
        for fname in expected_files:
            self.assertIn(fname, readme)
            content = (features_dir / fname).read_text(encoding="utf-8")
            h2s = [ln for ln in content.splitlines() if ln.startswith("## ")]
            self.assertEqual(
                h2s,
                [
                    "## Sub-features",
                    "## How to get to it (user POV)",
                    "## Driving it with `verify_inference_contract.py`",
                    "## Gotchas",
                ],
                msg=f"{fname} has unexpected H2 headings: {h2s}",
            )

    def test_script_is_executable_stdlib_only_and_within_size_limit(self) -> None:
        mode = SCRIPT_PATH.stat().st_mode
        self.assertTrue(bool(mode & stat.S_IXUSR), "verify_inference_contract.py must be executable")
        source = SCRIPT_PATH.read_text(encoding="utf-8")
        self.assertLessEqual(len(source.splitlines()), 1000)
        tree = ast.parse(source)
        imports: set[str] = set()
        for node in ast.walk(tree):
            if isinstance(node, ast.Import):
                imports.update(alias.name.split(".")[0] for alias in node.names)
            elif isinstance(node, ast.ImportFrom) and node.module:
                imports.add(node.module.split(".")[0])
        self.assertTrue(
            imports <= STDLIB_IMPORTS_ALLOWED,
            msg=f"Non-stdlib or unexpected imports found: {sorted(imports - STDLIB_IMPORTS_ALLOWED)}",
        )

    def test_agents_pre_push_and_protected_paths_wire_skill(self) -> None:
        agents = (REPO_ROOT / "AGENTS.md").read_text(encoding="utf-8")
        self.assertIn(".agents/skills/verify-inference-contract/SKILL.md", agents)
        self.assertIn("verify_inference_contract.py all", agents)
        self.assertNotIn("once added by task `066k`", agents)

        pre_push = (REPO_ROOT / ".githooks/pre-push").read_text(encoding="utf-8")
        self.assertIn("verify_inference_contract.py", pre_push)

        patterns, errs = load_protected_paths(REPO_ROOT)
        self.assertEqual(errs, [])
        self.assertTrue(any(match_glob(f"{SKILL_REL_DIR}/SKILL.md", pat) for pat in patterns))


class VerifyInferenceContractBehaviorTests(unittest.TestCase):
    """@task-066k B1 positive and B2 negative behavioral checks."""

    def test_b1_live_repo_clean_pass_with_evidence(self) -> None:
        """@task-066k B1 clean pre-066a repo exits 0 and writes evidence artifacts."""
        with tempfile.TemporaryDirectory() as tmp:
            ev_dir = Path(tmp) / "proof"
            proc = _run_verifier("all", "--repo-root", str(REPO_ROOT), "--evidence-dir", str(ev_dir))
            self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
            self.assertIn("Overall: PASS (total_errors=0)", proc.stdout)
            report = json.loads((ev_dir / "report.json").read_text(encoding="utf-8"))
            self.assertEqual(report["total_errors"], 0)
            self.assertTrue((ev_dir / "summary.md").is_file())

    def test_b1_initialized_clean_fixture_and_bumped_contract_pass(self) -> None:
        """@task-066k B1 initialized clean fixture with macOS Metal and bumped VERSION passes."""
        with tempfile.TemporaryDirectory() as tmp:
            repo = _create_fixture_repo(Path(tmp), with_contract=True)
            _write_file(repo, "contract/VERSION", "2\n")
            _write_file(
                repo,
                "contract/profiles.yaml",
                "profiles:\n  ios-decision:\n    envelope:\n      load_mode: MMAP\n      ggml_metal: false\n",
            )
            proc = _run_verifier("all", "--repo-root", str(repo))
            self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
            self.assertIn("Overall: PASS (total_errors=0)", proc.stdout)

    def test_b2_unbumped_contract_diff_fails(self) -> None:
        """@task-066k B2 unbumped contract/ diff fails naming MODEL-08 and file."""
        with tempfile.TemporaryDirectory() as tmp:
            repo = _create_fixture_repo(Path(tmp), with_contract=True)
            _write_file(repo, "contract/profiles.yaml", "profiles:\n  ios-decision:\n    model_artifact_mib: 572\n")
            proc = _run_verifier("all", "--repo-root", str(repo))
            self.assertNotEqual(proc.returncode, 0)
            self.assertIn("MODEL-08", proc.stdout)
            self.assertIn("contract/profiles.yaml", proc.stdout)

    def test_b2_unbumped_basal_format2_diff_fails(self) -> None:
        """@task-066k B2 unbumped BasalRuntime format-2 rule change fails naming MODEL-08."""
        with tempfile.TemporaryDirectory() as tmp:
            repo = _create_fixture_repo(Path(tmp), with_contract=True)
            _write_file(
                repo,
                "Sources/BasalRuntime/Format2Renderer.swift",
                "public func renderFormat2Prompt() -> String { \"ok\" }\n",
            )
            proc = _run_verifier("contract-version", "--repo-root", str(repo))
            self.assertNotEqual(proc.returncode, 0)
            self.assertIn("MODEL-08", proc.stdout)
            self.assertIn("Format2Renderer.swift", proc.stdout)

    def test_b2_decremented_or_deleted_contract_version_fails(self) -> None:
        """@task-066k B2 decremented or deleted contract/VERSION fails MODEL-08."""
        with tempfile.TemporaryDirectory() as tmp:
            repo = _create_fixture_repo(Path(tmp), with_contract=True)
            _write_file(repo, "contract/VERSION", "2\n")
            assert _git(repo, "add", "contract/VERSION").returncode == 0
            assert _git(repo, "commit", "-m", "bump to 2").returncode == 0
            assert _git(repo, "update-ref", "refs/remotes/origin/main", "HEAD").returncode == 0

            _write_file(repo, "contract/VERSION", "1\n")
            dec = _run_verifier("contract-version", "--repo-root", str(repo))
            self.assertNotEqual(dec.returncode, 0)
            self.assertIn("decreased", dec.stdout)

            (repo / "contract/VERSION").unlink()
            deleted = _run_verifier("contract-version", "--repo-root", str(repo))
            self.assertNotEqual(deleted.returncode, 0)
            self.assertIn("deleted", deleted.stdout)

    def test_b2_ios_ggml_metal_on_in_script_fails(self) -> None:
        """@task-066k B2 GGML_METAL=ON in an iOS build script fails PERF-08."""
        with tempfile.TemporaryDirectory() as tmp:
            repo = _create_fixture_repo(Path(tmp), with_contract=True)
            _write_file(repo, "scripts/build-ios.sh", "#!/bin/sh\ncmake -B build -DGGML_METAL=ON\n")
            proc = _run_verifier("all", "--repo-root", str(repo))
            self.assertNotEqual(proc.returncode, 0)
            self.assertIn("PERF-08", proc.stdout)
            self.assertIn("scripts/build-ios.sh", proc.stdout)

    def test_b2_ios_metal_in_package_yaml_and_metallib_fail(self) -> None:
        """@task-066k B2 unconditional Package.swift Metal link, iOS YAML ggml_metal, and .metallib fail."""
        cases = (
            (
                "Package.swift",
                'let p = Package(targets: [.target(name: "BasalRuntime", linkerSettings: [.linkedFramework("Metal")])])\n',
            ),
            (
                "contract/profiles.yaml",
                "profiles:\n  ios-decision:\n    envelope:\n      ggml_metal: true\n",
            ),
            ("build/LlamaRuntime.xcframework/ios-arm64/default.metallib", "MTLB"),
        )
        for rel, content in cases:
            with self.subTest(rel=rel), tempfile.TemporaryDirectory() as tmp:
                repo = _create_fixture_repo(Path(tmp), with_contract=True)
                _write_file(repo, rel, content)
                proc = _run_verifier("ios-no-metal", "--repo-root", str(repo))
                self.assertNotEqual(proc.returncode, 0, proc.stdout)
                self.assertIn("PERF-08", proc.stdout)
                self.assertIn(rel, proc.stdout)

    def test_b2_purity_foundation_date_and_admission_metal_fail(self) -> None:
        """@task-066k B2 import Foundation + Date() in DecisionContract and Metal in ModelAdmission fail PURE-01."""
        cases = (
            ("Sources/DecisionContract/Contract.swift", "import Foundation\npublic func ts() -> Date { Date() }\n"),
            ("Sources/ModelAdmission/Admission.swift", "import Metal\npublic struct Bad {}\n"),
            (
                "Package.swift",
                'let p = Package(targets: [.target(name: "DecisionContract", dependencies: ["BasalRuntime"])])\n',
            ),
        )
        for rel, content in cases:
            with self.subTest(rel=rel), tempfile.TemporaryDirectory() as tmp:
                repo = _create_fixture_repo(Path(tmp), with_contract=True)
                _write_file(repo, rel, content)
                proc = _run_verifier("all", "--repo-root", str(repo))
                self.assertNotEqual(proc.returncode, 0, proc.stdout)
                self.assertIn("PURE-01", proc.stdout)
                self.assertIn(rel, proc.stdout)

    def test_b2_preparation_stamp_violations_fail(self) -> None:
        """@task-066k B2 PreparationStamp with osBuild, appBuildNumber, or >5 fields fails MODEL-03."""
        cases = (
            "public struct PreparationStamp { let osBuild: String }\n",
            "public struct PreparationStamp { let appBuildNumber: String }\n",
            (
                "public struct PreparationStamp {\n"
                "  let a: String; let b: Int; let c: String\n"
                "  let d: String\n  let e: Int\n  let f: String\n"
                "  let g: String\n  let h: String\n}\n"
            ),
        )
        for idx, body in enumerate(cases):
            with self.subTest(case=idx), tempfile.TemporaryDirectory() as tmp:
                repo = _create_fixture_repo(Path(tmp), with_contract=True)
                _write_file(repo, "Sources/ModelPreparation/PreparationStamp.swift", body)
                proc = _run_verifier("envelope", "--repo-root", str(repo))
                self.assertNotEqual(proc.returncode, 0, proc.stdout)
                self.assertIn("MODEL-03", proc.stdout)
                self.assertIn("PreparationStamp.swift", proc.stdout)

    def test_b2_runtime_settings_envelope_violations_fail(self) -> None:
        """@task-066k B2 use_extra_bufts, mlock, repacking, non-MMAP, and multi-seq decode fail PERF-08."""
        cases = (
            ("Sources/BasalRuntime/RuntimeSettings.swift", "let useExtraBufts = true\n"),
            ("Sources/BasalRuntime/RuntimeSettings.swift", "params.no_extra_bufts = false\n"),
            ("Sources/BasalRuntime/RuntimeSettings.swift", "params.use_mlock = true\n"),
            ("Sources/BasalRuntime/RuntimeSettings.swift", "let weightRepacking = true\n"),
            ("Sources/BasalRuntime/RuntimeSettings.swift", "batch.n_seq_id[0] = 2\n"),
            ("scripts/build-llamacpp.sh", "#!/bin/sh\ncmake -DGGML_CPU_REPACK=ON\n"),
            ("contract/profiles.yaml", "profiles:\n  ios-decision:\n    use_extra_bufts: true\n"),
        )
        for rel, content in cases:
            with self.subTest(rel=rel, content=content.strip()), tempfile.TemporaryDirectory() as tmp:
                repo = _create_fixture_repo(Path(tmp), with_contract=True)
                _write_file(repo, rel, content)
                proc = _run_verifier("envelope", "--repo-root", str(repo))
                self.assertNotEqual(proc.returncode, 0, proc.stdout)
                self.assertIn("PERF-08", proc.stdout)
                self.assertIn(rel, proc.stdout)

    def test_b2_isolation_consumer_gguf_hf_upload_and_suppression_fail(self) -> None:
        """@task-066k B2 consumer URL, .gguf weights, hf upload, and suppressions fail naming rule and file."""
        cases = (
            ("Sources/BasalRuntime/Note.swift", "// https://github.com/bajor/unpolar\n", "ADR-0052"),
            ("Package.swift", '// "unpolar-training"\n', "ADR-0052"),
            ("fixtures/tiny.gguf", "GGUF", "HYG-01"),
            ("scripts/upload.sh", "#!/bin/sh\nhf upload bajor/pico pico.gguf\n", "ADR-0067"),
            ("Sources/BasalRuntime/Bad.swift", "// " + "swiftlint" + ":disable line_length\n", "LINT-01"),
            ("scripts/push.sh", "#!/bin/sh\ngit push --" + "no-verify\n", "LINT-01"),
        )
        for rel, content, expected_rule in cases:
            with self.subTest(rel=rel, rule=expected_rule), tempfile.TemporaryDirectory() as tmp:
                repo = _create_fixture_repo(Path(tmp), with_contract=True)
                _write_file(repo, rel, content)
                proc = _run_verifier("all", "--repo-root", str(repo))
                self.assertNotEqual(proc.returncode, 0, proc.stdout)
                self.assertIn(expected_rule, proc.stdout)
                self.assertIn(rel, proc.stdout)


class VerifyInferenceContractArchitectureTests(unittest.TestCase):
    """@task-066k A1 1:1 AGENTS.md guardrail mapping and self-test."""

    def test_a1_self_test_passes_without_mutating_repo(self) -> None:
        """@task-066k A1 --self-test verifies all 7 hard guardrails with zero repo mutation."""
        before = _git(REPO_ROOT, "status", "--porcelain").stdout
        proc = _run_verifier("--self-test", "--repo-root", str(REPO_ROOT))
        after = _git(REPO_ROOT, "status", "--porcelain").stdout
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertIn("[self-test] PASS (guardrails=7, errors=0)", proc.stdout)
        self.assertEqual(before, after)

    def test_a1_self_test_detects_unmapped_agents_guardrail(self) -> None:
        """@task-066k A1 adding an unmapped guardrail bullet in AGENTS.md fails --self-test."""
        with tempfile.TemporaryDirectory() as tmp:
            repo = _create_fixture_repo(Path(tmp), with_contract=True)
            agents = (repo / "AGENTS.md").read_text(encoding="utf-8").replace(
                "## Hard Inference Guardrails (NEVER VIOLATE)\n",
                "## Hard Inference Guardrails (NEVER VIOLATE)\n\n- **Unmapped test rule:** fails A1.\n",
            )
            _write_file(repo, "AGENTS.md", agents)
            proc = _run_verifier("--self-test", "--repo-root", str(repo))
            self.assertNotEqual(proc.returncode, 0)
            self.assertIn("A1:", proc.stdout)


if __name__ == "__main__":
    unittest.main()
