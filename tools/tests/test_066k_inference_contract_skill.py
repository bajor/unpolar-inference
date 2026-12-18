"""Native behavioral and architecture tests for 066k (B1, B2, A1, @task-066k)."""

from __future__ import annotations

import ast
import json
import os
import re
import shutil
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
        "dataclasses",
        "datetime",
        "fcntl",
        "fnmatch",
        "importlib",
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
    env["GIT_CONFIG_GLOBAL"] = os.devnull
    env["GIT_CONFIG_NOSYSTEM"] = "1"
    return env


def _git(repo: Path, *args: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        ["git", "-c", "commit.gpgsign=false", "-c", "init.templateDir=", *args],
        cwd=repo,
        env=_clean_env(),
        capture_output=True,
        text=True,
        check=False,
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


def _create_fixture_repo(tmp: Path, *, with_contract: bool = True, with_ios_script: bool = True) -> Path:
    repo = tmp / "fixture-inference"
    repo.mkdir(parents=True, exist_ok=True)
    for args in (
        ("init", "-b", "main"),
        ("config", "user.name", "Fixture"),
        ("config", "user.email", "fixture@unpolar.invalid"),
    ):
        proc = _git(repo, *args)
        assert proc.returncode == 0, proc.stderr

    _write_file(repo, "AGENTS.md", (REPO_ROOT / "AGENTS.md").read_text(encoding="utf-8"))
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
        "licenses.yaml",
        "inputs:\n  - id: basal-engine\n    source: https://huggingface.co/Remek/basal-omni-pico\n    status: approved\n",
    )
    if with_contract:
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
            "    public let loadMode: LoadMode = .MMAP\n"
            "    public let useExtraBufts: Bool = false\n"
            "    public let useMlock: Bool = false\n"
            "    public let useMmap: Bool = true\n"
            "    public let n_seq_max: Int = 2\n"
            "    public let sequencesPerDecode: Int = 1\n"
            "    public func validate() -> Bool {\n"
            "        if useExtraBufts == true { return false }\n"
            "        return true\n"
            "    }\n"
            "}\n",
        )
        _write_file(
            repo,
            "Sources/BasalRuntime/Readout.swift",
            "public func hasOptionCode(_ s: String) -> Bool { s.contains(/[A-D]/) }\n",
        )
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
            "      n_seq_max: 2\n"
            "      n_rs_seq: 0\n"
            "      ggml_metal: false\n"
            "  macos-decision:\n"
            "    envelope:\n"
            "      load_mode: MMAP\n"
            "      use_extra_bufts: false\n"
            "      n_seq_max: 2\n"
            "      ggml_metal: true\n",
        )
    if with_ios_script:
        _write_file(
            repo,
            "scripts/build-llamacpp.sh",
            "#!/bin/sh\n"
            "cmake -B build-macos -DGGML_METAL=ON -DGGML_BLAS=ON\n"
            "cmake -B build-ios -DCMAKE_SYSTEM_NAME=iOS -DGGML_METAL=OFF -DGGML_BLAS=ON\n",
        )
        _write_file(
            repo,
            "Makefile",
            "scenarios:\n\tcmake -B build-macos -DGGML_METAL=ON\n",
        )
        _write_file(
            repo,
            ".github/workflows/release.yml",
            "jobs:\n"
            "  build-macos:\n"
            "    steps:\n"
            "      - run: cmake -B build-macos -DGGML_METAL=ON\n"
            "  build-ios:\n"
            "    steps:\n"
            "      - name: Build iOS XCFramework\n"
            "        run: cmake -B build-ios -DCMAKE_SYSTEM_NAME=iOS -DGGML_METAL=OFF\n",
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
        for fname in ("contract-version.md", "ios-no-metal.md", "purity.md", "envelope.md", "isolation.md"):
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
            self.assertIn("Expected passing output:", content)

    def test_script_and_reused_libs_are_executable_stdlib_only_and_within_size_limit(self) -> None:
        self.assertTrue(bool(SCRIPT_PATH.stat().st_mode & stat.S_IXUSR))
        for path in (
            SCRIPT_PATH,
            SKILL_DIR / "scripts/contract_rules.py",
            REPO_ROOT / "tools/lib/source_checks.py",
            REPO_ROOT / "tools/lib/git_utils.py",
            REPO_ROOT / "tools/lib/governance_checks.py",
        ):
            source = path.read_text(encoding="utf-8")
            self.assertLessEqual(len(source.splitlines()), 1000, msg=f"{path} exceeds SIZE-01")
            imports: set[str] = set()
            for node in ast.walk(ast.parse(source)):
                if isinstance(node, ast.Import):
                    imports.update(alias.name.split(".")[0] for alias in node.names)
                elif isinstance(node, ast.ImportFrom) and node.module and node.level == 0:
                    imports.add(node.module.split(".")[0])
            self.assertTrue(imports <= STDLIB_IMPORTS_ALLOWED, msg=f"{path}: {sorted(imports - STDLIB_IMPORTS_ALLOWED)}")

    def test_agents_pre_push_and_protected_paths_wire_skill(self) -> None:
        agents = (REPO_ROOT / "AGENTS.md").read_text(encoding="utf-8")
        self.assertIn(".agents/skills/verify-inference-contract/SKILL.md", agents)
        self.assertIn("verify_inference_contract.py all", agents)
        self.assertNotIn("once added by task `066k`", agents)
        self.assertIn("verify_inference_contract.py", (REPO_ROOT / ".githooks/pre-push").read_text(encoding="utf-8"))
        patterns, errs = load_protected_paths(REPO_ROOT)
        self.assertEqual(errs, [])
        self.assertTrue(any(match_glob(f"{SKILL_REL_DIR}/SKILL.md", pat) for pat in patterns))


class VerifyInferenceContractBehaviorTests(unittest.TestCase):
    """@task-066k B1 positive and B2 negative behavioral checks."""

    def _assert_error_line(self, stdout: str, rule: str, rel: str) -> None:
        self.assertRegex(stdout, rf"ERROR: {re.escape(rule)}: {re.escape(rel)}")

    def test_b1_live_repo_clean_pass_with_evidence(self) -> None:
        """@task-066k B1 clean live repo exits 0 and writes evidence artifacts."""
        with tempfile.TemporaryDirectory() as tmp:
            ev_dir = Path(tmp) / "proof"
            proc = _run_verifier("all", "--repo-root", str(REPO_ROOT), "--evidence-dir", str(ev_dir))
            self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
            self.assertIn("Overall: PASS (total_errors=0)", proc.stdout)
            report = json.loads((ev_dir / "report.json").read_text(encoding="utf-8"))
            self.assertEqual(report["total_errors"], 0)
            self.assertTrue((ev_dir / "summary.md").is_file())

    def test_b1_hermetic_pre_066a_not_yet_initialized_and_newly_initialized_version(self) -> None:
        """@task-066k B1 hermetic pre-066a/069/070 fixture reports not-yet-initialized and validates new VERSION."""
        with tempfile.TemporaryDirectory() as tmp:
            repo = _create_fixture_repo(Path(tmp), with_contract=False, with_ios_script=False)
            ev_dir = Path(tmp) / "ev"
            proc = _run_verifier("all", "--repo-root", str(repo), "--evidence-dir", str(ev_dir))
            self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
            self.assertIn("Overall: PASS (total_errors=0)", proc.stdout)
            report = json.loads((ev_dir / "report.json").read_text(encoding="utf-8"))
            for suite in ("contract-version", "ios-no-metal", "envelope"):
                self.assertTrue(any("not-yet-initialized" in n for n in report["checks"][suite]["notes"]), suite)

            _write_file(repo, "contract/VERSION", "1\n")
            ok_init = _run_verifier("contract-version", "--repo-root", str(repo))
            self.assertEqual(ok_init.returncode, 0, ok_init.stdout)
            self.assertIn("newly initialized", ok_init.stdout)

            _write_file(repo, "contract/VERSION", "0\n")
            bad_init = _run_verifier("contract-version", "--repo-root", str(repo))
            self.assertNotEqual(bad_init.returncode, 0)
            self.assertIn("MODEL-08:", bad_init.stdout)

    def test_b1_initialized_clean_fixture_with_bare_regex_n_seq_max_2_and_scenarios_passes(self) -> None:
        """@task-066k B1 initialized fixture with Swift 6 bare regex in BasalRuntime, n_seq_max=2, and bumped VERSION passes."""
        with tempfile.TemporaryDirectory() as tmp:
            repo = _create_fixture_repo(Path(tmp), with_contract=True)
            _write_file(repo, "contract/VERSION", "2\n")
            _write_file(
                repo,
                "contract/profiles.yaml",
                "profiles:\n  ios-decision:\n    envelope:\n      load_mode: MMAP\n      use_extra_bufts: false\n      n_seq_max: 2\n      ggml_metal: false\n",
            )
            proc = _run_verifier("all", "--repo-root", str(repo))
            self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
            self.assertIn("Overall: PASS (total_errors=0)", proc.stdout)

    def test_b1_stale_branch_not_touching_contract_passes_when_origin_main_advances(self) -> None:
        """@task-066k B1 stale branch not touching contract/ passes when origin/main bumps or introduces VERSION."""
        # Case 1: origin/main bumps VERSION 1 -> 2 after branch forks
        with tempfile.TemporaryDirectory() as tmp:
            repo = _create_fixture_repo(Path(tmp), with_contract=True)
            assert _git(repo, "checkout", "-b", "feat/docs-only").returncode == 0
            _write_file(repo, "README.md", "# Docs\n")
            assert _git(repo, "add", "README.md").returncode == 0
            assert _git(repo, "commit", "-m", "docs").returncode == 0
            assert _git(repo, "checkout", "main").returncode == 0
            _write_file(repo, "contract/VERSION", "2\n")
            assert _git(repo, "add", "contract/VERSION").returncode == 0
            assert _git(repo, "commit", "-m", "main bump").returncode == 0
            assert _git(repo, "update-ref", "refs/remotes/origin/main", "HEAD").returncode == 0
            assert _git(repo, "checkout", "feat/docs-only").returncode == 0
            proc = _run_verifier("contract-version", "--repo-root", str(repo))
            self.assertEqual(proc.returncode, 0, proc.stdout)

        # Case 2: branch forks pre-066a before origin/main adds contract/VERSION
        with tempfile.TemporaryDirectory() as tmp:
            repo = _create_fixture_repo(Path(tmp), with_contract=False)
            assert _git(repo, "checkout", "-b", "feat/pre-066a").returncode == 0
            _write_file(repo, "README.md", "# Pre-066a\n")
            assert _git(repo, "add", "README.md").returncode == 0
            assert _git(repo, "commit", "-m", "docs").returncode == 0
            assert _git(repo, "checkout", "main").returncode == 0
            _write_file(repo, "contract/VERSION", "1\n")
            assert _git(repo, "add", "contract/VERSION").returncode == 0
            assert _git(repo, "commit", "-m", "066a init").returncode == 0
            assert _git(repo, "update-ref", "refs/remotes/origin/main", "HEAD").returncode == 0
            assert _git(repo, "checkout", "feat/pre-066a").returncode == 0
            proc = _run_verifier("contract-version", "--repo-root", str(repo))
            self.assertEqual(proc.returncode, 0, proc.stdout)

    def test_b2_unbumped_contract_and_format2_diffs_fail(self) -> None:
        """@task-066k B2 unbumped contract/, camelCase format-2, Renderer.swift, and BasalRuntime resource diffs fail MODEL-08."""
        cases = (
            ("contract/profiles.yaml", "profiles:\n  ios-decision:\n    envelope:\n      load_mode: MMAP\n      use_extra_bufts: false\n"),
            ("Sources/BasalRuntime/Engine.swift", "public func renderFormat2Header() { let optionCodes = [\"A\"] }\n"),
            ("Sources/BasalRuntime/Renderer.swift", "public let prompt = \"hello\"\n"),
            ("Sources/BasalRuntime/Resources/format2.json", "{\"template\": \"v2\"}\n"),
        )
        for rel, content in cases:
            with self.subTest(rel=rel), tempfile.TemporaryDirectory() as tmp:
                repo = _create_fixture_repo(Path(tmp), with_contract=True)
                _write_file(repo, rel, content)
                proc = _run_verifier("all", "--repo-root", str(repo))
                self.assertNotEqual(proc.returncode, 0, proc.stdout)
                self.assertRegex(proc.stdout, rf"ERROR: MODEL-08:.*{re.escape(rel)}")

    def test_b2_uncommitted_version_bump_cannot_mask_committed_contract_change(self) -> None:
        """@task-066k B2 committed contract diff without committed VERSION bump fails even if WT bumps VERSION."""
        with tempfile.TemporaryDirectory() as tmp:
            repo = _create_fixture_repo(Path(tmp), with_contract=True)
            _write_file(
                repo,
                "contract/profiles.yaml",
                "profiles:\n  ios-decision:\n    envelope:\n      load_mode: MMAP\n      use_extra_bufts: false\n      n_rs_seq: 0\n",
            )
            assert _git(repo, "add", "contract/profiles.yaml").returncode == 0
            assert _git(repo, "commit", "-m", "unbumped contract change").returncode == 0
            _write_file(repo, "contract/VERSION", "2\n")
            proc = _run_verifier("all", "--repo-root", str(repo))
            self.assertNotEqual(proc.returncode, 0, proc.stdout)
            self.assertRegex(proc.stdout, r"ERROR: MODEL-08: contract/VERSION in HEAD.*contract/profiles\.yaml")

    def test_b2_ios_metal_variants_fail(self) -> None:
        """@task-066k B2 quoted flags, CMake set(), JSON presets, bash arrays, if/else/fi macos blocks, workflow YAML, Sources .metallib, and Package.swift fail PERF-08."""
        cases = (
            ("scripts/build-ios.sh", '#!/bin/sh\ncmake -B build -DGGML_METAL="ON"\n'),
            ("scripts/build-ios.sh", "#!/bin/sh\nclang -framework Metal foo.c\n"),
            ("scripts/build-ios.sh", "#!/bin/sh\ncmake -DGGML_METAL_EMBED_LIBRARY=ON\n"),
            ("cmake/ios.toolchain.cmake", 'set(GGML_METAL ON CACHE BOOL "" FORCE)\n'),
            ("CMakePresets.json", '{"configurePresets":[{"name":"ios-arm64","cacheVariables":{"GGML_METAL":"ON"}}]}\n'),
            ("scripts/build-all.sh", '#!/bin/sh\nCOMMON=(\n  -DGGML_METAL=ON\n)\ncmake "${COMMON[@]}" -DCMAKE_SYSTEM_NAME=iOS\n'),
            ("scripts/build-branch.sh", '#!/bin/sh\nif [ "$P" = "macos" ]; then echo mac; else export GGML_METAL=ON; fi\ncmake -DCMAKE_SYSTEM_NAME=iOS\n'),
            ("scripts/build-darwin.sh", '#!/bin/sh\nif [ "$(uname -s)" = "Darwin" ]; then echo d; fi\nMETAL_FLAGS="-DGGML_METAL=ON"\ncmake -DCMAKE_SYSTEM_NAME=iOS\n'),
            (".github/workflows/release.yml", "jobs:\n  release:\n    steps:\n      - run: cmake -B build -DCMAKE_SYSTEM_NAME=iOS -DGGML_METAL=ON\n"),
            (
                ".github/workflows/release.yml",
                "jobs:\n  release:\n    steps:\n      - run: |\n          cmake -B build-ios \\\n            -DCMAKE_SYSTEM_NAME=iOS \\\n            -DGGML_METAL=ON\n",
            ),
            (
                ".github/workflows/release.yml",
                "jobs:\n  release:\n    steps:\n      - run: |\n          METAL_FLAGS=\"-DGGML_METAL=ON\"\n          cmake -B build-ios -DCMAKE_SYSTEM_NAME=iOS $METAL_FLAGS\n",
            ),
            (
                ".github/workflows/release.yml",
                "jobs:\n  release:\n    steps:\n      - name: Build iOS XCFramework\n        run: cmake -B build -DGGML_METAL=ON\n",
            ),
            (
                ".github/workflows/release.yml",
                "jobs:\n  release:\n    env:\n      CMAKE_ARGS: -DGGML_METAL=ON\n    steps:\n      - run: cmake -B build-ios -DCMAKE_SYSTEM_NAME=iOS $CMAKE_ARGS\n",
            ),
            ("contract/profiles.yaml", "profiles:\n  iphone-decision: {ggml_metal: on}\n"),
            ("Package.swift", 'let p = Package(targets: [.target(name: "BasalRuntime", linkerSettings: [.linkedFramework("Metal")])])\n'),
            ("Package.swift", 'let p = Package(targets: [.target(name: "BasalRuntime", cSettings: [.define("GGML_USE_METAL")])])\n'),
            ("Package.swift", 'let p = Package(targets: [.target(name: "BasalRuntime", linkerSettings: [.unsafeFlags(["-framework", "Metal"])])])\n'),
            ("Sources/BasalRuntime/Resources/default.metallib", "MTLB"),
            ("build/LlamaRuntime.xcframework/ios-arm64/default.metallib", "MTLB"),
        )
        for rel, content in cases:
            with self.subTest(rel=rel, sample=content.strip()[:45]), tempfile.TemporaryDirectory() as tmp:
                repo = _create_fixture_repo(Path(tmp), with_contract=True)
                _write_file(repo, rel, content)
                proc = _run_verifier("all", "--repo-root", str(repo))
                self.assertNotEqual(proc.returncode, 0, proc.stdout)
                self._assert_error_line(proc.stdout, "PERF-08", rel)

    def test_b2_ios_xcframework_archive_metal_symbol_detected_in_wt_and_head(self) -> None:
        """@task-066k B2 compiled static archive with ggml_backend_metal symbol in ios-* slice fails PERF-08 (WT & HEAD)."""
        cc = shutil.which("cc") or shutil.which("clang")
        ar = shutil.which("ar")
        if cc is None or ar is None or shutil.which("nm") is None:
            self.skipTest("cc/ar/nm unavailable")
        with tempfile.TemporaryDirectory() as tmp:
            repo = _create_fixture_repo(Path(tmp), with_contract=True)
            bad_c, bad_o = Path(tmp) / "bad.c", Path(tmp) / "bad.o"
            ok_c, ok_o = Path(tmp) / "ok.c", Path(tmp) / "ok.o"
            bad_c.write_text("void ggml_backend_metal_init(void) {}\n", encoding="utf-8")
            ok_c.write_text("void ggml_backend_cpu_init(void) {}\n", encoding="utf-8")
            assert subprocess.run([cc, "-c", str(bad_c), "-o", str(bad_o)], check=False).returncode == 0
            assert subprocess.run([cc, "-c", str(ok_c), "-o", str(ok_o)], check=False).returncode == 0
            rel = "build/LlamaRuntime.xcframework/ios-arm64/libLlamaRuntime.a"
            bin_path = repo / rel
            bin_path.parent.mkdir(parents=True, exist_ok=True)
            assert subprocess.run([ar, "rcs", str(bin_path), str(bad_o)], check=False).returncode == 0
            proc = _run_verifier("all", "--repo-root", str(repo))
            self.assertNotEqual(proc.returncode, 0, proc.stdout)
            self._assert_error_line(proc.stdout, "PERF-08", rel)

            # Commit bad archive, overwrite WT with clean archive -> HEAD inspection must still catch it!
            assert _git(repo, "add", rel).returncode == 0
            assert _git(repo, "commit", "-m", "commit bad slice").returncode == 0
            bin_path.unlink()
            assert subprocess.run([ar, "rcs", str(bin_path), str(ok_o)], check=False).returncode == 0
            masked = _run_verifier("ios-no-metal", "--repo-root", str(repo))
            self.assertNotEqual(masked.returncode, 0, masked.stdout)
            self._assert_error_line(masked.stdout, "PERF-08", f"{rel} (HEAD)")

    def test_b2_purity_foundation_date_urlsession_task_sleep_and_admission_metal_fail(self) -> None:
        """@task-066k B2 Foundation/Date/URLSession/Task.sleep in DecisionContract and Metal in ModelAdmission fail PURE-01."""
        cases = (
            ("Sources/DecisionContract/Contract.swift", "import Foundation\npublic func ts() -> Date { Date() }\n"),
            ("Sources/DecisionContract/Contract.swift", "public func fetch() { _ = URLSession.shared }\n"),
            ("Sources/DecisionContract/Contract.swift", "public func wait() async throws { try await Task.sleep(nanoseconds: 1) }\n"),
            ("Sources/ModelAdmission/Admission.swift", "import Metal\npublic struct Bad {}\n"),
            ("Package.swift", 'let p = Package(targets: [.target(name: "DecisionContract", dependencies: ["BasalRuntime"])])\n'),
        )
        for rel, content in cases:
            with self.subTest(rel=rel, content=content[:40]), tempfile.TemporaryDirectory() as tmp:
                repo = _create_fixture_repo(Path(tmp), with_contract=True)
                _write_file(repo, rel, content)
                proc = _run_verifier("all", "--repo-root", str(repo))
                self.assertNotEqual(proc.returncode, 0, proc.stdout)
                self._assert_error_line(proc.stdout, "PURE-01", rel)

    def test_b2_preparation_stamp_violations_fail(self) -> None:
        """@task-066k B2 PreparationStamp forbidden names, semicolon/comma/private(set)/@attr/nonisolated(unsafe)/didSet >5 fields fail MODEL-03."""
        five = "".join(f"  let f{i}: String\n" for i in range(5))
        cases = (
            "public struct PreparationStamp { let osBuildVersion: String }\n",
            "public struct PreparationStamp { let appBuildNumberString: String }\n",
            "public struct PreparationStamp {\n  let a: Int; let b: Int; let c: Int; let d: Int; let e: Int; let f: Int\n}\n",
            "public struct PreparationStamp {\n  let a, b, c, d, e, f: String\n}\n",
            "public struct PreparationStamp {\n" + "".join(f"  public private(set) var f{i}: String\n" for i in range(6)) + "}\n",
            f"public struct PreparationStamp {{\n{five}  @usableFromInline let extra: Int\n}}\n",
            f"public struct PreparationStamp {{\n{five}  nonisolated(unsafe) var extra: Int\n}}\n",
            f"public struct PreparationStamp {{\n{five}  var extra: Int {{ didSet {{ }} }}\n}}\n",
        )
        for idx, body in enumerate(cases):
            with self.subTest(case=idx), tempfile.TemporaryDirectory() as tmp:
                repo = _create_fixture_repo(Path(tmp), with_contract=True)
                _write_file(repo, "Sources/ModelPreparation/PreparationStamp.swift", body)
                proc = _run_verifier("all", "--repo-root", str(repo))
                self.assertNotEqual(proc.returncode, 0, proc.stdout)
                self._assert_error_line(proc.stdout, "MODEL-03", "Sources/ModelPreparation/PreparationStamp.swift")

    def test_b2_runtime_settings_typed_props_batch_init_flow_yaml_and_missing_keys_fail(self) -> None:
        """@task-066k B2 typed Swift props, LLAMA_LOAD_MODE_AUTO, llama_batch_init, n_seq_max>2, flow YAML, and missing keys fail PERF-08."""
        cases = (
            ("Sources/BasalRuntime/RuntimeSettings.swift", "public let useExtraBufts: Bool = true\n"),
            ("Sources/BasalRuntime/RuntimeSettings.swift", "public let useMlock: Bool = true\n"),
            ("Sources/BasalRuntime/RuntimeSettings.swift", "public let useMmap: Bool = false\n"),
            ("Sources/BasalRuntime/RuntimeSettings.swift", "public let sequencesPerDecode: Int = 4\n"),
            ("Sources/BasalRuntime/RuntimeSettings.swift", "ctxParams.n_seq_max = 4\n"),
            ("Sources/BasalRuntime/RuntimeSettings.swift", "let b = llama_batch_init(512, 0, 2)\n"),
            ("Sources/BasalRuntime/RuntimeSettings.swift", "params.load_mode = LLAMA_LOAD_MODE_AUTO\n"),
            ("Sources/BasalRuntime/RuntimeSettings.swift", "params.no_extra_bufts = false\n"),
            ("Sources/BasalRuntime/RuntimeSettings.swift", "let weightRepacking: Bool = true\n"),
            ("Sources/BasalRuntime/RuntimeSettings.swift", "batch.n_seq_id[0] = 2\n"),
            ("scripts/build-llamacpp.sh", '#!/bin/sh\ncmake -DGGML_CPU_REPACK="ON"\n'),
            ("contract/profiles.yaml", "profiles:\n  ios-decision:\n    envelope:\n      ggml_metal: false\n"),
            ("contract/profiles.yaml", "profiles:\n  ios-decision:\n    envelope:\n      load_mode: MMAP\n      use_extra_bufts: false\n      n_seq_max: 4\n"),
            ("contract/profiles.yaml", "profiles:\n  ios-decision: {envelope: {load_mode: AUTO, use_extra_bufts: true}}\n"),
        )
        for rel, content in cases:
            with self.subTest(rel=rel, content=content.strip()[:45]), tempfile.TemporaryDirectory() as tmp:
                repo = _create_fixture_repo(Path(tmp), with_contract=True)
                _write_file(repo, rel, content)
                proc = _run_verifier("all", "--repo-root", str(repo))
                self.assertNotEqual(proc.returncode, 0, proc.stdout)
                self._assert_error_line(proc.stdout, "PERF-08", rel)

    def test_b2_isolation_consumer_gguf_history_hf_uploads_and_suppressions_fail(self) -> None:
        """@task-066k B2 consumer refs, .gguf (WT/HEAD/history), HF writes, and suppressions/bypasses fail with exact rule+file."""
        cases = (
            ("Sources/BasalRuntime/Note.swift", "// https://github.com/bajor/unpolar\n", "ADR-0052"),
            ("Package.swift", '// .package(path: "../unpolar")\n', "ADR-0052"),
            ("scripts/clone.sh", "#!/bin/sh\ngh repo clone bajor/unpolar\n", "ADR-0052"),
            ("Tests/DecisionKitTests/BadImport.swift", "import UnpolarDomain\n", "ADR-0052"),
            ("fixtures/tiny.gguf", "GGUF", "HYG-01"),
            ("scripts/upload.sh", "#!/bin/sh\nhf upload bajor/pico pico.gguf\n", "ADR-0067"),
            ("scripts/upload.sh", "#!/bin/sh\nhuggingface-cli upload bajor/pico pico.gguf\n", "ADR-0067"),
            ("scripts/upload.sh", "#!/bin/sh\ngit push https://huggingface.co/bajor/pico main\n", "ADR-0067"),
            ("scripts/push.py", "model.push_to_hub('bajor/pico')\n", "ADR-0067"),
            ("scripts/commit.py", "from huggingface_hub import HfApi\nHfApi().create_commit(repo_id='x')\n", "ADR-0067"),
            ("scripts/curl.sh", "#!/bin/sh\ncurl -F file=@x https://huggingface.co/api/models\n", "ADR-0067"),
            ("Sources/BasalRuntime/Bad.swift", "// " + "swiftlint" + ":disable line_length\n", "LINT-01"),
            ("scripts/lint.py", "x = 1  # " + "type: ignore\n", "LINT-01"),
            ("scripts/lint.py", "# " + "ruff: " + "noqa\n", "LINT-01"),
            ("scripts/push.sh", "#!/bin/sh\ngit push --" + "no-verify\n", "LINT-01"),
            ("scripts/push.sh", "#!/bin/sh\ngit commit -" + "nm bypass\n", "LINT-01"),
            ("scripts/push.sh", "#!/bin/sh\ngit -c core." + "hooksPath=/dev/null push\n", "LINT-01"),
        )
        for rel, content, expected_rule in cases:
            with self.subTest(rel=rel, rule=expected_rule, sample=content.strip()[:40]), tempfile.TemporaryDirectory() as tmp:
                repo = _create_fixture_repo(Path(tmp), with_contract=True)
                _write_file(repo, rel, content)
                proc = _run_verifier("all", "--repo-root", str(repo))
                self.assertNotEqual(proc.returncode, 0, proc.stdout)
                self._assert_error_line(proc.stdout, expected_rule, rel)

        # Committed .gguf deleted only in WT (HEAD check) and deleted in later commit (history check).
        with tempfile.TemporaryDirectory() as tmp:
            repo = _create_fixture_repo(Path(tmp), with_contract=True)
            _write_file(repo, "fixtures/committed.gguf", "GGUF")
            assert _git(repo, "add", "fixtures/committed.gguf").returncode == 0
            assert _git(repo, "commit", "-m", "add gguf").returncode == 0
            (repo / "fixtures/committed.gguf").unlink()
            head_proc = _run_verifier("isolation", "--repo-root", str(repo))
            self.assertNotEqual(head_proc.returncode, 0, head_proc.stdout)
            self._assert_error_line(head_proc.stdout, "HYG-01", "fixtures/committed.gguf (HEAD)")

            assert _git(repo, "add", "-u").returncode == 0
            assert _git(repo, "commit", "-m", "remove gguf").returncode == 0
            hist_proc = _run_verifier("isolation", "--repo-root", str(repo))
            self.assertNotEqual(hist_proc.returncode, 0, hist_proc.stdout)
            self._assert_error_line(hist_proc.stdout, "HYG-01", "fixtures/committed.gguf (commit history)")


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
