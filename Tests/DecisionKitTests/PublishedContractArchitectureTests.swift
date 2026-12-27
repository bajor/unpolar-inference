import DecisionContract
import Foundation
import Testing

@Suite("066a Published model import contract architecture checks (A1-A3)", .tags(.task066a))
struct PublishedContractArchitectureTests {
    @Test("@task-066a A1 change under contract/ triggers protected-path maintainer gate")
    func contractChangeRequiresMaintainerApproval() throws {
        try RepositoryFixture.withDisposableRepo { repo in
            let nextVer = ProfileContractSpec.currentR1ContractVersion + 1
            try RepositoryFixture.commitFile(
                "contract/VERSION",
                content: "\(nextVer)\n",
                message: "Bump contract/VERSION to \(nextVer)",
                in: repo
            )
            let outputFile = FileManager.default.temporaryDirectory
                .appendingPathComponent("066a-a1-ghout-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: outputFile) }

            let gate = try RepositoryFixture.runInference(
                [
                    "policy-gate",
                    "--base", "HEAD~1",
                    "--head", "HEAD",
                    "--github-output", outputFile.path,
                ],
                in: repo
            )
            #expect(gate.status == 0, "\(gate.combinedOutput)")
            let ghOutput = try String(contentsOf: outputFile, encoding: .utf8)
            #expect(ghOutput.contains("needs_maintainer_approval=true"))

            let localGate = try RepositoryFixture.runInference(
                ["policy-gate", "--base", "HEAD~1", "--head", "HEAD"],
                in: repo
            )
            #expect(localGate.status == 2)
            #expect(localGate.combinedOutput.contains("contract/VERSION"))
        }

        let jobs = try RepositoryFixture.parseWorkflowJobBlocks()
        let approvalLines = try #require(jobs["policy-approval"]).map {
            $0.trimmingCharacters(in: .whitespaces)
        }
        #expect(approvalLines.contains("environment: protected-paths"))
    }

    @Test(
        "@task-066a A2 clean standalone checkout validates contract and runs decisions check alone"
    )
    func standaloneCheckoutBuildsAndChecksWithoutConsumerRepos() throws {
        let isolatedParent = FileManager.default.temporaryDirectory
            .appendingPathComponent("066a-a2-isolated-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: isolatedParent,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: isolatedParent) }

        let standaloneRepo = isolatedParent.appendingPathComponent(
            "unpolar-inference",
            isDirectory: true
        )
        try copyStandaloneCheckout(to: standaloneRepo)

        let pkgCheck = try RepositoryFixture.runInference(
            ["check-contract-package"],
            in: standaloneRepo
        )
        #expect(pkgCheck.status == 0, "\(pkgCheck.combinedOutput)")

        let scratchDir = isolatedParent.appendingPathComponent("spm-scratch", isDirectory: true)
        let decisionsBin = try buildStandaloneDecisions(in: standaloneRepo, scratchDir: scratchDir)

        let fixtureDir = isolatedParent.appendingPathComponent("fixture-release", isDirectory: true)
        let fixture = try PublishedContractFixtureBuilder.writeReleaseFixture(in: fixtureDir)
        let checkRun = try RepositoryFixture.run(
            decisionsBin,
            arguments: ["check", "--manifest", fixture.manifestURL.path],
            in: standaloneRepo
        )
        #expect(checkRun.status == 0, "\(checkRun.combinedOutput)")
        #expect(checkRun.stdout.contains("\"status\":\"admitted\""))
    }

    private func copyStandaloneCheckout(to destination: URL) throws {
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        try RepositoryFixture.copyWorkingTree(from: RepositoryFixture.repoRoot, to: destination)
    }

    private func buildStandaloneDecisions(in repo: URL, scratchDir: URL) throws -> String {
        let build = try RepositoryFixture.run(
            "/usr/bin/swift",
            arguments: [
                "build", "--disable-keychain", "--scratch-path", scratchDir.path,
                "--product", "decisions",
            ],
            in: repo
        )
        #expect(build.status == 0, "\(build.combinedOutput)")
        let binPathRun = try RepositoryFixture.run(
            "/usr/bin/swift",
            arguments: [
                "build", "--disable-keychain", "--scratch-path", scratchDir.path,
                "--show-bin-path",
            ],
            in: repo
        )
        try #require(binPathRun.status == 0, "\(binPathRun.combinedOutput)")
        let binDir = binPathRun.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return URL(fileURLWithPath: binDir).appendingPathComponent("decisions").path
    }

    @Test(
        "@task-066a @REQ-MODEL-CHOICE @REQ-BASAL-MODELS A3 decisions check runs offline alone",
        .tags(.reqModelChoice, .reqBasalModels)
    )
    func decisionsCheckRunsOfflineWithoutProducerReportOrAccount() throws {
        let decisionsBin = try RepositoryFixture.decisionsBinaryPath()
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("066a-a3-offline-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fixture = try PublishedContractFixtureBuilder.writeReleaseFixture(in: tempDir)
        let run = try RepositoryFixture.run(
            decisionsBin,
            arguments: [
                "check",
                "--manifest", fixture.manifestURL.path,
                "--contract-dir",
                RepositoryFixture.repoRoot.appendingPathComponent("contract").path,
            ],
            in: tempDir,
            environment: [
                "PATH": "",
                "HTTP_PROXY": "http://127.0.0.1:1",
                "HTTPS_PROXY": "http://127.0.0.1:1",
                "HOME": tempDir.path,
            ]
        )
        #expect(run.status == 0, "\(run.combinedOutput)")
        #expect(run.stdout.contains("\"status\":\"admitted\""))
        #expect(run.stdout.contains("\"basal_base_id\":\"basal-omni-pico-q8_0\""))
    }
}
