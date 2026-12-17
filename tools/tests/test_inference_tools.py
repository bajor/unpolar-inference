"""Fast stdlib unit tests for tools/inference gates on ubuntu-latest (@task-M05)."""

from __future__ import annotations

import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

from lib.governance_checks import check_open_source
from lib.policy_and_release import run_plan, run_policy_gate
from lib.source_checks import check_swift_purity_source, is_included_swift_path

REPO_ROOT = Path(__file__).resolve().parents[2]


def _init_temp_repo() -> Path:
    tmp = Path(tempfile.mkdtemp(prefix="unpolar-tools-test-"))
    for name in (".github", "tools", "Sources", "Package.swift", "LICENSE", "NOTICE", "README.md"):
        src = REPO_ROOT / name
        dst = tmp / name
        if src.is_dir():
            shutil.copytree(src, dst)
        elif src.is_file():
            shutil.copy2(src, dst)
    for args in (
        ["init", "-b", "main"],
        ["config", "user.name", "Tools Test"],
        ["config", "user.email", "tools@unpolar.invalid"],
        ["add", "-A"],
        ["commit", "-m", "Initial"],
    ):
        subprocess.run(["git", *args], cwd=tmp, check=True, capture_output=True)
    return tmp


def _commit(repo: Path, rel: str, content: str) -> str:
    target = repo / rel
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_text(content, encoding="utf-8")
    subprocess.run(["git", "add", rel], cwd=repo, check=True, capture_output=True)
    subprocess.run(["git", "commit", "-m", f"Edit {rel}"], cwd=repo, check=True, capture_output=True)
    return subprocess.run(
        ["git", "rev-parse", "HEAD"], cwd=repo, check=True, capture_output=True, text=True
    ).stdout.strip()


class InferenceToolsUnitTests(unittest.TestCase):
    def test_diff_swift_inclusion_matches_swiftlint_scope(self) -> None:
        """@task-M05 A1 diff-scoped Swift inclusion matches .swiftlint.yml."""
        self.assertTrue(is_included_swift_path("Sources/DecisionContract/Foo.swift"))
        self.assertTrue(is_included_swift_path("Tests/DecisionKitTests/Foo.swift"))
        self.assertTrue(is_included_swift_path("bench/Sources/BenchCLI.swift"))
        self.assertTrue(is_included_swift_path("Package.swift"))
        self.assertFalse(is_included_swift_path("fixtures/Scratch.swift"))
        self.assertFalse(is_included_swift_path("tools/inference"))

    def test_oss01_rejects_extensionless_and_ssh_consumer_urls(self) -> None:
        """@task-M05 @REQ-OPEN-SOURCE OSS-01 rejects extensionless HTTPS and SSH consumer URLs."""
        for url in (
            "https://github.com/bajor/unpolar",
            "git@github.com:bajor/unpolar.git",
        ):
            repo = _init_temp_repo()
            try:
                manifest = repo / "Package.swift"
                manifest.write_text(
                    manifest.read_text(encoding="utf-8") + f"// {url}\n",
                    encoding="utf-8",
                )
                errors = check_open_source(repo)
                self.assertTrue(
                    any("OSS-01" in err for err in errors),
                    msg=f"Missed {url}: {errors}",
                )
            finally:
                shutil.rmtree(repo, ignore_errors=True)

    def test_plan_skips_swift_on_python_only_pr(self) -> None:
        """@task-M05 A1 plan skips macos-26 on Python-only PRs."""
        repo = _init_temp_repo()
        try:
            base = subprocess.run(
                ["git", "rev-parse", "HEAD"], cwd=repo, check=True, capture_output=True, text=True
            ).stdout.strip()
            _commit(repo, "tools/lib/__init__.py", '"""Updated."""\n')
            code, output = run_plan(repo, event_name="pull_request", base_sha=base)
            self.assertEqual(code, 0)
            self.assertIn("diff_scoped=false", output)
            self.assertIn("run_swift=false", output)
            self.assertIn("run_actionlint=false", output)
        finally:
            shutil.rmtree(repo, ignore_errors=True)

    def test_policy_gate_rejects_removed_or_spoofed_protected_environment(self) -> None:
        """@task-M05 B2 policy-gate requires top-level job environment: protected-paths."""
        for replacement in ("", "          environment: protected-paths\n"):
            repo = _init_temp_repo()
            try:
                base = subprocess.run(
                    ["git", "rev-parse", "HEAD"],
                    cwd=repo,
                    check=True,
                    capture_output=True,
                    text=True,
                ).stdout.strip()
                wf = repo / ".github" / "workflows" / "ci.yml"
                tampered = wf.read_text(encoding="utf-8").replace(
                    "    environment: protected-paths\n", replacement
                )
                _commit(repo, ".github/workflows/ci.yml", tampered)
                code, output = run_policy_gate(repo, base=base)
                self.assertEqual(code, 1)
                self.assertIn("environment: protected-paths", output)
            finally:
                shutil.rmtree(repo, ignore_errors=True)

    def test_policy_gate_accepts_mapping_form_protected_environment(self) -> None:
        """@task-M05 B2 policy-gate accepts YAML mapping form environment.name."""
        repo = _init_temp_repo()
        try:
            base = subprocess.run(
                ["git", "rev-parse", "HEAD"], cwd=repo, check=True, capture_output=True, text=True
            ).stdout.strip()
            wf = repo / ".github" / "workflows" / "ci.yml"
            mapping_form = wf.read_text(encoding="utf-8").replace(
                "    environment: protected-paths\n",
                "    environment:\n      name: protected-paths\n",
            )
            _commit(repo, ".github/workflows/ci.yml", mapping_form)
            code, output = run_policy_gate(repo, base=base)
            self.assertEqual(code, 2, msg=output)
            self.assertIn(".github/workflows/ci.yml", output)
        finally:
            shutil.rmtree(repo, ignore_errors=True)

    def test_pure01_import_allowlist_rejects_disallowed_imports(self) -> None:
        """@task-066c B2/A2 PURE-01 allowlist rejects all disallowed import forms in pure core."""
        disallowed = (
            ("Sources/DecisionContract/A.swift", "import Foundation\n", "Foundation"),
            ("Sources/DecisionContract/A.swift", "import `Foundation`\n", "Foundation"),
            ("Sources/DecisionContract/A.swift", "struct A {}; import Foundation\n", "Foundation"),
            ("Sources/DecisionContract/A.swift", "import System\n", "System"),
            ("Sources/DecisionContract/A.swift", "internal import Foundation\n", "Foundation"),
            ("Sources/DecisionContract/A.swift", "package import Network\n", "Network"),
            ("Sources/DecisionContract/A.swift", "fileprivate import Darwin\n", "Darwin"),
            ("Sources/DecisionContract/A.swift", "@preconcurrency import llama\n", "llama"),
            ("Sources/DecisionContract/A.swift", "public import struct Foundation.Date\n", "Foundation"),
            ("Sources/DecisionContract/A.swift", "import func Darwin.clock_gettime\n", "Darwin"),
            ("Sources/DecisionContract/A.swift", "import DecisionContract\n", "DecisionContract"),
            ("Sources/ModelAdmission/A.swift", "import `Foundation`\n", "Foundation"),
        )
        for rel_path, source, expected_mod in disallowed:
            with self.subTest(rel_path=rel_path, source=source.strip()):
                errors = check_swift_purity_source(rel_path, source)
                self.assertTrue(
                    any("PURE-01" in err and f"'{expected_mod}'" in err for err in errors),
                    msg=f"Expected PURE-01 for {expected_mod!r}, got {errors}",
                )

    def test_pure01_allows_decision_contract_import_in_model_admission(self) -> None:
        """@task-066c B2/A2 PURE-01 allows ModelAdmission to import DecisionContract."""
        for source in ("import DecisionContract\n", "public import `DecisionContract`\n"):
            with self.subTest(source=source.strip()):
                self.assertEqual(
                    check_swift_purity_source("Sources/ModelAdmission/A.swift", source), []
                )

    def test_pure01_ignores_import_text_inside_string_and_regex_literals(self) -> None:
        """@task-066c B2/A2 PURE-01 lexer ignores inert import text inside string/regex literals."""
        for source in (
            'let text = "import Foundation"\n',
            'let raw = #"a "import Foundation" b"#\n',
            'let rx = #/"import Foundation"/#\n',
        ):
            with self.subTest(source=source.strip()):
                self.assertEqual(
                    check_swift_purity_source("Sources/DecisionContract/A.swift", source), []
                )

    def test_pure01_lexer_preserves_sync_after_raw_string_and_extended_regex_literals(
        self,
    ) -> None:
        """@task-066c B2/A2 PURE-01 lexer keeps sync across raw strings and extended regexes."""
        cases = (
            'let s = #"a"b"#\nimport Foundation\n',
            'let r = #/"/#\nimport Foundation\nlet q = #/"/#\n',
        )
        for source in cases:
            with self.subTest(source=source.strip()):
                errors = check_swift_purity_source("Sources/DecisionContract/A.swift", source)
                self.assertTrue(
                    any("PURE-01" in err and "'Foundation'" in err for err in errors),
                    msg=f"Expected PURE-01 mentioning 'Foundation', got {errors}",
                )

    def test_pure01_lexer_fails_closed_on_bare_regex_literals(self) -> None:
        """@task-066c B2/A2 PURE-01 forbids bare /.../ regex literals in pure core fail-closed."""
        cases = (
            "let r = /a\\//; import Foundation\n",
            'func f() -> Any { return /"/ }\nimport Foundation\n',
            'let t = (unsafe /"/, print(1), /"/)\n',
            'let a = ~/"/; print(1); let b = ~/"/\n',
            'let m = try? /"/.firstMatch(in: String(Int.random(in: 1...6))) // "\n',
            'let m = try! /"/.firstMatch(in: String(Int.random(in: 1...6))) // "\n',
            'let a = /\\Q[\\E"""/\nimport Foundation\nlet b = /\\Q[\\E"""/\n',
            'let a = /[a[b])"""]/\nimport Foundation\nlet b = /[a[b])"""]/\n',
            'let a = /\\Q(\\E"""/\nimport Foundation\nlet b = /\\Q(\\E"""/\n',
        )
        for source in cases:
            with self.subTest(source=source.strip()):
                errors = check_swift_purity_source("Sources/DecisionContract/A.swift", source)
                self.assertTrue(
                    any("PURE-01" in err and "fail-closed" in err for err in errors),
                    msg=f"Expected PURE-01 fail-closed bare-regex error, got {errors}",
                )

    def test_pure01_lexer_does_not_misclassify_division_or_operators_as_bare_regex(self) -> None:
        """@task-066c B2/A2 PURE-01 lexer treats division and operator '/' as code, not regex."""
        cases = (
            "let pair = (1+/, Int.random(in: 1...6), 2+/)\n",
            "let avg = xs.reduce(0) { $0 + $1 }/xs.count + Int.random(in: 0...1)/2\n",
            'let s = "ab"/Int.random(in: 1...6)/1\n',
            "let y = a! / Int.random(in: 1...6) / 2\n",
            "let r = xs.reduce(1.0, /) * Double(Int.random(in: 1...6)) // ratio\n",
        )
        for source in cases:
            with self.subTest(source=source.strip()):
                errors = check_swift_purity_source("Sources/DecisionContract/A.swift", source)
                self.assertTrue(
                    any("PURE-01" in err and ".random" in err for err in errors),
                    msg=f"Expected PURE-01 mentioning '.random', got {errors}",
                )
                self.assertFalse(
                    any("bare '/.../'" in err for err in errors),
                    msg=f"Unexpected bare-regex false positive on division/operator: {errors}",
                )

    def test_pure01_lexer_fails_closed_on_unclosed_literals_and_comments(self) -> None:
        """@task-066c B2/A2 PURE-01 lexer fails closed on unclosed strings, comments, and regexes."""
        cases = (
            'let s = "unterminated\n',
            'let s = "spans\nnext line"\n',
            "/* unterminated comment\n",
            "let r = #/unterminated\n",
        )
        for source in cases:
            with self.subTest(source=source.strip()):
                errors = check_swift_purity_source("Sources/DecisionContract/A.swift", source)
                self.assertTrue(
                    any("PURE-01" in err and "fail-closed" in err for err in errors),
                    msg=f"Expected PURE-01 fail-closed error, got {errors}",
                )

    def test_pure01_rejects_impure_stdlib_and_clock_apis(self) -> None:
        """@task-066c B2/A2 PURE-01 rejects clock, randomness, IO, and unapplied impure APIs."""
        cases = (
            ("let t = Date()\n", "Date()"),
            ("let t = Date.init()\n", "Date()"),
            ("let t = Date.now\n", "Date.now"),
            ("let c = ContinuousClock()\n", "ContinuousClock"),
            ("let c: any Clock = .continuous\n", ".continuous"),
            ("let c: any Clock = .suspending\n", ".suspending"),
            ("try await Task<Never, Never>.sleep(nanoseconds: 1)\n", ".sleep"),
            ("try await Task\n  .sleep(for: .seconds(1))\n", ".sleep"),
            ("let p = ProcessInfo.processInfo\n", "ProcessInfo"),
            ("let u = info.systemUptime\n", "systemUptime"),
            ("let id = UUID.init()\n", "UUID()"),
            ("let r: (ClosedRange<Int>) -> Int = Int.random\n", ".random"),
            ("let x = [1, 2].randomElement()\n", ".randomElement"),
            ("let y = [1, 2].shuffled()\n", ".shuffled"),
            ("var z = [1, 2]; z.shuffle()\n", ".shuffle"),
            ("let proc = Process.init()\n", "Process()"),
            ("let args = CommandLine.arguments\n", "CommandLine"),
            ('let s = try? String(contentsOfFile: "/tmp/a")\n', "contentsOf:"),
            ("let s = try? String(contentsOfURL: url)\n", "contentsOf:"),
            ("let line = readLine\n", "readLine"),
            ("let d = dump\n", "dump"),
            ("let p = print\n", "print"),
            ('@_silgen_name("clock_gettime") func cg() -> Int\n', "@_silgen_name"),
            ('@_extern(c, "clock_gettime") func cg() -> Int\n', "@_extern"),
        )
        for source, expected_api in cases:
            with self.subTest(api=expected_api, source=source.strip()):
                errors = check_swift_purity_source("Sources/DecisionContract/A.swift", source)
                self.assertTrue(
                    any("PURE-01" in err and expected_api in err for err in errors),
                    msg=f"Expected PURE-01 mentioning {expected_api!r}, got {errors}",
                )

    def test_pure01_scans_executable_code_inside_string_interpolations(self) -> None:
        """@task-066c B2/A2 PURE-01 lexer scans executable code inside Swift string interpolations."""
        cases = (
            ('let s = "\\(Int.random(in: 0...9))"\n', ".random"),
            ('let s = "\\(ContinuousClock.now)"\n', "ContinuousClock"),
            ('let s = """\n\\(CommandLine.arguments)\n"""\n', "CommandLine"),
            ('let s = #"raw \\#(print(1))"#\n', "print"),
        )
        for source, expected_api in cases:
            with self.subTest(api=expected_api, source=source.strip()):
                errors = check_swift_purity_source("Sources/DecisionContract/A.swift", source)
                self.assertTrue(
                    any("PURE-01" in err and expected_api in err for err in errors),
                    msg=f"Expected PURE-01 mentioning {expected_api!r}, got {errors}",
                )


if __name__ == "__main__":
    unittest.main()
