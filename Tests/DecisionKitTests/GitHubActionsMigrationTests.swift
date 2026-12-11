import Foundation
import Testing

struct PlanScopeCase: Sendable, CustomTestStringConvertible {
    let label: String
    let path: String
    let content: String
    let diffScoped: String
    let runSwift: String
    let runActionlint: String

    var testDescription: String { label }

    static let allCases: [PlanScopeCase] = [
        PlanScopeCase(
            label: "docs-only PR skips macos-26 and uses diff scope",
            path: "README.md",
            content: "# Updated docs\n",
            diffScoped: "true",
            runSwift: "false",
            runActionlint: "false"
        ),
        PlanScopeCase(
            label: "Python-only PR skips macos-26 and uses full portable scan",
            path: "tools/lib/__init__.py",
            content: "\"\"\"Updated helper docs.\"\"\"\n",
            diffScoped: "false",
            runSwift: "false",
            runActionlint: "false"
        ),
        PlanScopeCase(
            label: "Swift-only PR runs diff-scoped Swift checks",
            path: "Sources/DecisionContract/DecisionContractModule.swift",
            content:
                "public enum DecisionContractModule {\n"
                + "    public static let moduleName = \"DecisionContract\"\n"
                + "}\n",
            diffScoped: "true",
            runSwift: "true",
            runActionlint: "false"
        ),
        PlanScopeCase(
            label: "Workflow PR enables full mode, Swift, and actionlint",
            path: ".github/workflows/ci.yml",
            content: "name: CI\n",
            diffScoped: "false",
            runSwift: "true",
            runActionlint: "true"
        ),
    ]
}

struct PolicyGateCase: Sendable, CustomTestStringConvertible {
    let label: String
    let path: String
    let content: String
    let requiresApproval: String

    var testDescription: String { label }

    static let allCases: [PolicyGateCase] = [
        PolicyGateCase(
            label: "docs-only edit needs no maintainer approval",
            path: "README.md",
            content: "# Docs only\n",
            requiresApproval: "false"
        ),
        PolicyGateCase(
            label: "workflow edit requires protected-paths approval",
            path: ".github/workflows/ci.yml",
            content:
                "name: CI\njobs:\n  policy-approval:\n    environment: protected-paths\n",
            requiresApproval: "true"
        ),
        PolicyGateCase(
            label: "protected-paths.yaml edit requires protected-paths approval",
            path: "tools/protected-paths.yaml",
            content:
                "protected_paths:\n"
                + "  - .github/workflows/**\n"
                + "  - .github/CODEOWNERS\n"
                + "  - tools/**\n"
                + "  - skills.lock.json\n"
                + "  - .agents/skills/**\n",
            requiresApproval: "true"
        ),
    ]
}

@Suite("M05 GitHub Actions migration checks", .tags(.taskM05))
struct GitHubActionsMigrationTests {
    @Test(
        "@task-M05 @REQ-OPEN-SOURCE A1 repository contains zero legacy CI or mirror references",
        .tags(.reqOpenSource)
    )
    func repositoryHasZeroLegacyCiOrMirrorReferences() throws {
        let legacyDir = RepositoryFixture.repoRoot.appendingPathComponent(".build" + "kite")
        #expect(!FileManager.default.fileExists(atPath: legacyDir.path))

        let lsFiles = try RepositoryFixture.run(
            "/usr/bin/git",
            arguments: ["ls-files", "-z"],
            in: RepositoryFixture.repoRoot
        )
        try #require(lsFiles.status == 0, "\(lsFiles.combinedOutput)")

        let forbiddenTokens = [
            "build" + "kite",
            "et/unpolar" + "/",
            "unpolar-inference" + "-releases",
        ]
        let testSelf = "Tests/DecisionKitTests/GitHubActionsMigrationTests.swift"
        let paths = lsFiles.stdout.split(separator: "\0").map(String.init)
        var violations: [String] = []
        for relPath in paths where relPath != testSelf {
            let fileURL = RepositoryFixture.repoRoot.appendingPathComponent(relPath)
            guard let content = try? String(contentsOf: fileURL, encoding: .utf8) else {
                continue
            }
            let lowered = content.lowercased()
            for token in forbiddenTokens where lowered.contains(token) {
                violations.append("\(relPath): contains '\(token)'")
            }
        }
        let summary = violations.joined(separator: "; ")
        #expect(violations.isEmpty, "Found legacy references: \(summary)")
    }

    @Test("@task-M05 A1 CI workflow gates Stage 2 macos-26 behind Stage 1 and protected-paths")
    func workflowDefinesFailFastStage2AndProtectedPathsGate() throws {
        let workflowURL = RepositoryFixture.repoRoot.appendingPathComponent(
            ".github/workflows/ci.yml")
        let workflowText = try String(contentsOf: workflowURL, encoding: .utf8)
        let jobs = parseWorkflowJobBlocks(workflowText)

        let hygiene = try #require(jobs["hygiene"])
        #expect(
            hygiene.contains(
                "uses: bajor/github-workflows/.github/workflows/hygiene.yml@"
                    + "c8900ca9b264b6e2b0e16f14fa84e06e940b85b1"
            )
        )

        let policyApproval = try #require(jobs["policy-approval"])
        #expect(policyApproval.contains("    needs: [policy-gate]"))
        #expect(
            policyApproval.contains(
                "    if: needs.policy-gate.outputs.needs_maintainer_approval == 'true'"
            )
        )
        #expect(policyApproval.contains("    environment: protected-paths"))

        let checkSwift = try #require(jobs["check-swift"])
        #expect(checkSwift.contains("    needs: [plan, check-fast-portable, hygiene]"))
        #expect(checkSwift.contains("    if: needs.plan.outputs.run_swift == 'true'"))
        #expect(checkSwift.contains("    runs-on: macos-26"))

        let ciGate = try #require(jobs["ci-gate"])
        #expect(ciGate.contains("    name: \"ci-gate\""))
        #expect(ciGate.contains("    if: always()"))
    }

    @Test("@task-M05 A1 disposable fixture commands remain isolated from outer BASE_SHA")
    func fixtureCommandsIgnoreOuterBaseShaEnv() throws {
        try RepositoryFixture.withDisposableRepo { repo in
            let check = try RepositoryFixture.run(
                "/usr/bin/make",
                arguments: ["check-fast-portable"],
                in: repo
            )
            #expect(check.status == 0, "\(check.combinedOutput)")
        }
    }

    @Test(
        "@task-M05 A1 plan computes diff_scoped, run_swift, and run_actionlint",
        arguments: PlanScopeCase.allCases)
    func planComputesScopeByChangedPath(scopeCase: PlanScopeCase) throws {
        try RepositoryFixture.withDisposableRepo { repo in
            let baseSha = try currentHeadSha(in: repo)
            try RepositoryFixture.commitFile(
                scopeCase.path,
                content: scopeCase.content,
                message: "Edit \(scopeCase.path)",
                in: repo
            )
            let outFile = repo.appendingPathComponent("plan.out")
            let result = try RepositoryFixture.runInference(
                [
                    "plan",
                    "--event", "pull_request",
                    "--base", baseSha,
                    "--github-output", outFile.path,
                ],
                in: repo
            )
            try #require(result.status == 0, "\(result.combinedOutput)")
            let parsed = try parseKeyValueFile(outFile)
            #expect(parsed["diff_scoped"] == scopeCase.diffScoped)
            #expect(parsed["run_swift"] == scopeCase.runSwift)
            #expect(parsed["run_actionlint"] == scopeCase.runActionlint)
        }
    }

    @Test(
        "@task-M05 B2 policy-gate reports needs_maintainer_approval",
        arguments: PolicyGateCase.allCases)
    func policyGateReportsApprovalRequirement(gateCase: PolicyGateCase) throws {
        try RepositoryFixture.withDisposableRepo { repo in
            let baseSha = try currentHeadSha(in: repo)
            try RepositoryFixture.commitFile(
                gateCase.path,
                content: gateCase.content,
                message: "Edit \(gateCase.path)",
                in: repo
            )
            let outFile = repo.appendingPathComponent("policy.out")
            let result = try RepositoryFixture.runInference(
                [
                    "policy-gate",
                    "--base", baseSha,
                    "--github-output", outFile.path,
                ],
                in: repo
            )
            try #require(result.status == 0, "\(result.combinedOutput)")
            let parsed = try parseKeyValueFile(outFile)
            #expect(parsed["needs_maintainer_approval"] == gateCase.requiresApproval)
        }
    }

    private func parseWorkflowJobBlocks(_ text: String) -> [String: String] {
        var blocks: [String: [String]] = [:]
        var inJobs = false
        var currentJob: String?
        for line in text.components(separatedBy: .newlines) {
            if line == "jobs:" {
                inJobs = true
                continue
            }
            guard inJobs else { continue }
            if line.hasPrefix("  ") && !line.hasPrefix("   ") && line.hasSuffix(":") {
                let key = String(line.dropFirst(2).dropLast())
                if !key.hasPrefix("#") {
                    currentJob = key
                    blocks[key] = []
                }
                continue
            }
            if let job = currentJob {
                blocks[job, default: []].append(line)
            }
        }
        return blocks.mapValues { $0.joined(separator: "\n") }
    }

    private func currentHeadSha(in repo: URL) throws -> String {
        let rev = try RepositoryFixture.run(
            "/usr/bin/git",
            arguments: ["rev-parse", "HEAD"],
            in: repo
        )
        try #require(rev.status == 0, "\(rev.combinedOutput)")
        return rev.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func parseKeyValueFile(_ url: URL) throws -> [String: String] {
        let text = try String(contentsOf: url, encoding: .utf8)
        var parsed: [String: String] = [:]
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: "=", maxSplits: 1)
            if parts.count == 2 {
                parsed[String(parts[0])] = String(parts[1])
            }
        }
        return parsed
    }
}
