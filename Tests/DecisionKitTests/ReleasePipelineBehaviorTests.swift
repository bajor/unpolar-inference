import DecisionContract
import Foundation
import Testing

extension RepositoryFixture {
    static func seedFloorDeviceEvidence(
        in repo: URL,
        includeMobile: Bool = true,
        includeMac: Bool = true
    ) throws {
        let script =
            "import sys; from pathlib import Path; "
            + "sys.path.insert(0, str(Path.cwd() / 'tools')); "
            + "from tests.test_078b_release_pipeline import seed_floor_evidence; "
            + "seed_floor_evidence(Path.cwd(), include_mobile=(sys.argv[1]=='1'), "
            + "include_mac=(sys.argv[2]=='1'))"
        let seed = try run(
            "/usr/bin/env",
            arguments: [
                "python3", "-c", script, includeMobile ? "1" : "0", includeMac ? "1" : "0",
            ],
            in: repo
        )
        try #require(seed.status == 0, "\(seed.combinedOutput)")
    }

    static func seedInitialReleaseTag(version: Int, in repo: URL) throws {
        let seedTag = try run(
            "/usr/bin/git",
            arguments: ["tag", "-a", "v\(version).0.0", "-m", "Seed v\(version).0.0", "HEAD"],
            in: repo
        )
        try #require(seedTag.status == 0, "\(seedTag.combinedOutput)")
    }

    static func commitShippedSourceEdit(
        in repo: URL,
        suffix: String = "\n",
        message: String = "Shipped source edit keeping contract/VERSION"
    ) throws {
        let rel = "Sources/DecisionContract/DecisionContractModule.swift"
        let orig = try String(contentsOf: repo.appendingPathComponent(rel), encoding: .utf8)
        try commitFile(rel, content: orig + suffix, message: message, in: repo)
    }
}

@Suite("078b Release from every green main (REL-02)", .tags(.task078b), .serialized)
struct ReleasePipelineBehaviorTests {
    @Test("@task-078b B1/B2/B3 shipped merge tags MINOR, contract raise tags MAJOR, docs tags none")
    func shippedMergeMinorContractRaiseMajorDocsNone() throws {
        try RepositoryFixture.withDisposableRepo { repo in
            let curVer = ProfileContractSpec.currentR1ContractVersion
            let nextVer = curVer + 1
            let pkgURL = repo.appendingPathComponent("Package.swift")
            let pkgBefore = try String(contentsOf: pkgURL, encoding: .utf8)

            try RepositoryFixture.seedInitialReleaseTag(version: curVer, in: repo)
            #expect(try RepositoryFixture.gitTags(in: repo) == ["v\(curVer).0.0"])

            try RepositoryFixture.commitFile(
                "docs/notes.md", content: "# Note\n", message: "Docs only", in: repo
            )
            let docsRun = try RepositoryFixture.runInference(
                ["release-publish", "--head", "HEAD"], in: repo
            )
            #expect(docsRun.status == 0, "\(docsRun.combinedOutput)")
            #expect(docsRun.combinedOutput.contains("tagging nothing"))

            try RepositoryFixture.commitShippedSourceEdit(in: repo)
            try publishRelease(in: repo)
            #expect(
                try RepositoryFixture.gitTags(in: repo) == ["v\(curVer).0.0", "v\(curVer).1.0"]
            )
            #expect(try String(contentsOf: pkgURL, encoding: .utf8) == pkgBefore)

            try RepositoryFixture.commitFile(
                "contract/VERSION", content: "\(nextVer)\n", message: "Raise contract", in: repo
            )
            try publishRelease(in: repo)
            #expect(
                try RepositoryFixture.gitTags(in: repo)
                    == ["v\(curVer).0.0", "v\(curVer).1.0", "v\(nextVer).0.0"]
            )
        }
    }

    @Test("@task-078b B4 missing floor-mobile PERF-11 blocks tag naming device; next green tags")
    func missingFloorMobileBlocksReleaseAndNextGreenMergeTags() throws {
        try RepositoryFixture.withDisposableRepo { repo in
            let curVer = ProfileContractSpec.currentR1ContractVersion
            try RepositoryFixture.seedInitialReleaseTag(version: curVer, in: repo)

            try RepositoryFixture.commitShippedSourceEdit(in: repo, message: "Missing mobile")
            try RepositoryFixture.seedFloorDeviceEvidence(
                in: repo,
                includeMobile: false,
                includeMac: true
            )
            let blocked = try RepositoryFixture.runInference(
                ["release-publish", "--head", "HEAD"],
                in: repo
            )
            #expect(blocked.status != 0)
            #expect(blocked.combinedOutput.contains("floor-mobile"))
            #expect(try RepositoryFixture.gitTags(in: repo) == ["v\(curVer).0.0"])

            try RepositoryFixture.commitShippedSourceEdit(in: repo, message: "Stale history")
            let stale = try RepositoryFixture.runInference(
                ["release-publish", "--head", "HEAD"],
                in: repo
            )
            #expect(stale.status != 0)
            #expect(try RepositoryFixture.gitTags(in: repo) == ["v\(curVer).0.0"])

            try RepositoryFixture.seedFloorDeviceEvidence(in: repo)
            let green = try RepositoryFixture.runInference(
                ["release-publish", "--head", "HEAD"],
                in: repo
            )
            #expect(green.status == 0, "\(green.combinedOutput)")
            #expect(
                try RepositoryFixture.gitTags(in: repo) == ["v\(curVer).0.0", "v\(curVer).1.0"]
            )
        }
    }

    @Test("@task-078b B5 decisions release-info is deterministic and matches Python byte-for-byte")
    func decisionsReleaseInfoIsDeterministicAndMatchesPython() throws {
        let decisionsBin = try RepositoryFixture.decisionsBinaryPath()
        try RepositoryFixture.withDisposableRepo { repo in
            let curVer = ProfileContractSpec.currentR1ContractVersion
            let tag = "v\(curVer).0.0"
            try RepositoryFixture.seedFloorDeviceEvidence(in: repo)
            let pub = try RepositoryFixture.runInference(
                ["release-publish", "--head", "HEAD"],
                in: repo
            )
            try #require(pub.status == 0, "\(pub.combinedOutput)")

            let run1 = try RepositoryFixture.run(
                decisionsBin,
                arguments: ["release-info", tag, "--repo-root", repo.path],
                in: repo
            )
            let run2 = try RepositoryFixture.run(
                decisionsBin,
                arguments: ["release-info", tag, "--repo-root", repo.path],
                in: repo
            )
            let pyRun = try RepositoryFixture.runInference(["release-info", tag], in: repo)

            try #require(run1.status == 0, "\(run1.combinedOutput)")
            try #require(run2.status == 0, "\(run2.combinedOutput)")
            try #require(pyRun.status == 0, "\(pyRun.combinedOutput)")
            #expect(run1.stdout == run2.stdout)
            #expect(run1.stdout == pyRun.stdout)

            let parsed = try #require(
                JSONSerialization.jsonObject(with: Data(run1.stdout.utf8)) as? [String: Any]
            )
            #expect(parsed["tag"] as? String == tag)
            #expect(parsed["contract_version"] as? Int == curVer)
            let sourceCommit = try #require(parsed["source_commit"] as? String)
            #expect(sourceCommit.count == 40)
            let binaryDigests = try #require(parsed["binary_digests"] as? [String: Any])
            let xcfs = try #require(binaryDigests["xcframeworks"] as? [String: Any])
            #expect(xcfs["LlamaRuntime"] != nil)
            #expect(xcfs["LlamaReference"] != nil)
            let history = try #require(parsed["history_entries"] as? [[String: Any]])
            #expect(history.count == 3)
            let chartIndex = try #require(parsed["chart_index"] as? [String: Any])
            #expect(chartIndex["path"] as? String == "docs/measurements/charts/README.md")
            #expect((chartIndex["chart_count"] as? Int ?? 0) > 0)
        }
    }

    @Test("@task-078b A1 release job names no consuming repository or pipeline")
    func releaseJobNamesNoConsumer() throws {
        let jobs = try RepositoryFixture.parseWorkflowJobBlocks()
        #expect(jobs["tag-contract-version"] == nil)
        let releaseBlock = try #require(jobs["release"]).joined(separator: "\n")
        #expect(releaseBlock.contains("contents: write"))
        #expect(releaseBlock.contains("release-publish"))
        #expect(releaseBlock.contains("upload-artifact"))
        #expect(releaseBlock.contains("--verify-remote-assets"))
        for forbidden in ["unpolar-post-training", "unpolar-training", "unpolar-pin-bump"] {
            #expect(!releaseBlock.contains(forbidden))
        }
    }

    @Test("@task-078b A2 Swift Package Manager resolves a release tag as a valid version")
    func swiftPackageManagerResolvesReleaseTagAsVersion() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("078b-spm-a2-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let pkgRepo = try createTaggedStubPackage(in: tempRoot, tag: "v7.1.0")
        let consumer = try createConsumerPackage(
            in: tempRoot, dependencyRepo: pkgRepo, exact: "7.1.0")
        let resolve = try RepositoryFixture.run(
            "/usr/bin/swift",
            arguments: [
                "package", "--disable-keychain",
                "--scratch-path", tempRoot.appendingPathComponent("scratch").path,
                "resolve",
            ],
            in: consumer
        )
        #expect(resolve.status == 0, "\(resolve.combinedOutput)")
        let resolvedText = try String(
            contentsOf: consumer.appendingPathComponent("Package.resolved"),
            encoding: .utf8
        )
        #expect(
            resolvedText.contains("\"version\" : \"7.1.0\"")
                || resolvedText.contains("\"version\":\"7.1.0\"")
        )
    }

    @Test("@task-078b seeded deviations fail REL-02 (bad MINOR and moved tag)")
    func seededDeviationsFailRel02() throws {
        try RepositoryFixture.withDisposableRepo { repo in
            let curVer = ProfileContractSpec.currentR1ContractVersion
            try RepositoryFixture.seedInitialReleaseTag(version: curVer, in: repo)
            let firstSHA = try RepositoryFixture.run(
                "/usr/bin/git", arguments: ["rev-parse", "HEAD"], in: repo
            ).stdout.trimmingCharacters(in: .whitespacesAndNewlines)

            try RepositoryFixture.commitFile(
                "contract/VERSION", content: "\(curVer + 1)\n", message: "Raise contract", in: repo
            )
            let badMinor = try RepositoryFixture.run(
                "/usr/bin/git",
                arguments: ["tag", "-a", "v\(curVer).1.0", "-m", "Bad minor", "HEAD"],
                in: repo
            )
            try #require(badMinor.status == 0)
            let minorCheck = try RepositoryFixture.runInference(["check-rel02"], in: repo)
            #expect(minorCheck.status != 0)
            #expect(minorCheck.combinedOutput.contains("MINOR release"))
            _ = try RepositoryFixture.run(
                "/usr/bin/git", arguments: ["tag", "-d", "v\(curVer).1.0"], in: repo
            )

            let knownFile = repo.appendingPathComponent("known-tags.json")
            try "{\"v\(curVer).0.0\":\"\(firstSHA)\"}\n".write(
                to: knownFile, atomically: true, encoding: .utf8
            )
            let moved = try RepositoryFixture.run(
                "/usr/bin/git",
                arguments: ["tag", "-f", "-a", "v\(curVer).0.0", "-m", "Moved", "HEAD"],
                in: repo
            )
            try #require(moved.status == 0)
            let moveCheck = try RepositoryFixture.runInference(
                ["check-rel02", "--known-tags-json", knownFile.path], in: repo
            )
            #expect(moveCheck.status != 0)
            #expect(moveCheck.combinedOutput.contains("moved"))
        }
    }
}

extension ReleasePipelineBehaviorTests {
    private func publishRelease(in repo: URL) throws {
        try RepositoryFixture.seedFloorDeviceEvidence(in: repo)
        let run = try RepositoryFixture.runInference(
            ["release-publish", "--head", "HEAD"], in: repo)
        try #require(run.status == 0, "\(run.combinedOutput)")
    }
    private func createTaggedStubPackage(in root: URL, tag: String) throws -> URL {
        let pkgRepo = root.appendingPathComponent("DecisionKitStub", isDirectory: true)
        try FileManager.default.createDirectory(
            at: pkgRepo.appendingPathComponent("Sources/DecisionContract", isDirectory: true),
            withIntermediateDirectories: true
        )
        let manifest = """
            // swift-tools-version: 6.0
            import PackageDescription
            let package = Package(
                name: "DecisionKit",
                products: [.library(name: "DecisionContract", targets: ["DecisionContract"])],
                targets: [.target(name: "DecisionContract", path: "Sources/DecisionContract")]
            )
            """
        try manifest.write(
            to: pkgRepo.appendingPathComponent("Package.swift"),
            atomically: true,
            encoding: .utf8
        )
        try "public enum StubContract {}\n".write(
            to: pkgRepo.appendingPathComponent("Sources/DecisionContract/Stub.swift"),
            atomically: true,
            encoding: .utf8
        )
        for args in [
            ["init", "-b", "main"],
            ["config", "user.name", "SPM Test"],
            ["config", "user.email", "spm@unpolar.invalid"],
            ["add", "-A"],
            ["commit", "-m", "Initial stub"],
            ["tag", "-a", tag, "-m", "DecisionKit \(tag)"],
        ] {
            let res = try RepositoryFixture.run("/usr/bin/git", arguments: args, in: pkgRepo)
            try #require(res.status == 0, "\(res.combinedOutput)")
        }
        return pkgRepo
    }

    private func createConsumerPackage(
        in root: URL,
        dependencyRepo: URL,
        exact version: String
    ) throws -> URL {
        let consumer = root.appendingPathComponent("Consumer", isDirectory: true)
        try FileManager.default.createDirectory(
            at: consumer.appendingPathComponent("Sources/Consumer", isDirectory: true),
            withIntermediateDirectories: true
        )
        let manifest = """
            // swift-tools-version: 6.0
            import PackageDescription
            let package = Package(
                name: "Consumer",
                dependencies: [.package(url: "file://\(dependencyRepo.path)", exact: "\(version)")],
                targets: [
                    .target(
                        name: "Consumer",
                        dependencies: [.product(name: "DecisionContract", package: "DecisionKitStub")]
                    )
                ]
            )
            """
        try manifest.write(
            to: consumer.appendingPathComponent("Package.swift"),
            atomically: true,
            encoding: .utf8
        )
        try "import DecisionContract\n".write(
            to: consumer.appendingPathComponent("Sources/Consumer/Main.swift"),
            atomically: true,
            encoding: .utf8
        )
        return consumer
    }
}
