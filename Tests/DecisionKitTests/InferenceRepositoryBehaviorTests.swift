import BasalRuntime
import DecisionContract
import Foundation
import ModelAdmission
import ModelPreparation
import Testing

@Suite("066c Inference repository behavioral checks", .tags(.task066c))
struct InferenceRepositoryBehaviorTests {
    @Test("@task-066c B1/A2 staged inline suppression fails LINT-01")
    func stagedInlineSuppressionFailsLint01() throws {
        try RepositoryFixture.withDisposableRepo { repo in
            let suppressedRel = "Sources/BasalRuntime/SuppressedFixture.swift"
            let directive = "swiftlint" + ":" + "disable"
            try RepositoryFixture.writeAndStage(
                suppressedRel,
                content: "// \(directive):next line_length\nlet fixtureFlag = true\n",
                in: repo
            )

            let hook = try RepositoryFixture.run(
                "/bin/sh",
                arguments: [".githooks/pre-commit"],
                in: repo
            )
            #expect(hook.status != 0)
            #expect(hook.combinedOutput.contains("LINT-01"))
            #expect(hook.combinedOutput.contains(suppressedRel))
        }
    }

    @Test("@task-066c B1/A2 staged 1001-line Swift file fails SIZE-01")
    func stagedOversizedSwiftFileFailsSize01() throws {
        try RepositoryFixture.withDisposableRepo { repo in
            let oversizedRel = "Sources/BasalRuntime/OversizedFixture.swift"
            let lines = (1...1001).map { "let lineValue\($0) = \($0)" }.joined(separator: "\n")
            try RepositoryFixture.writeAndStage(oversizedRel, content: lines + "\n", in: repo)

            let hook = try RepositoryFixture.run(
                "/bin/sh",
                arguments: [".githooks/pre-commit"],
                in: repo
            )
            #expect(hook.status != 0)
            #expect(hook.combinedOutput.contains("SIZE-01"))
            #expect(hook.combinedOutput.contains(oversizedRel))
        }
    }

    @Test("@task-066c B1 docstrings and FFI safety comments pass LINT-01 and SIZE-01")
    func docstringsAndFfiSafetyCommentsPass() throws {
        try RepositoryFixture.withDisposableRepo { repo in
            let source = """
                /// Documents a safe boundary invariant for runtime callers.
                enum DocumentedFixture {
                    // FFI safety: buffer ownership remains valid for the synchronous call scope.
                    static let enabled = true
                }
                """ + "\n"
            try RepositoryFixture.writeAndStage(
                "Sources/BasalRuntime/DocumentedFixture.swift",
                content: source,
                in: repo
            )

            let hook = try RepositoryFixture.run(
                "/bin/sh",
                arguments: [".githooks/pre-commit"],
                in: repo
            )
            #expect(hook.status == 0, "\(hook.combinedOutput)")
        }
    }

    @Test(
        "@task-066c B2/A2 Date() call in pure core fails PURE-01",
        arguments: ["Sources/DecisionContract", "Sources/ModelAdmission"]
    )
    func dateCallInPureCoreFailsPure01(targetDirectory: String) throws {
        try RepositoryFixture.withDisposableRepo { repo in
            let relPath = "\(targetDirectory)/ImpureClockFixture.swift"
            let source = """
                import Foundation

                enum ImpureClockFixture {
                    static func currentTimestamp() -> Date {
                        Date()
                    }
                }
                """ + "\n"
            try RepositoryFixture.writeAndStage(relPath, content: source, in: repo)

            let check = try RepositoryFixture.run(
                "/usr/bin/make",
                arguments: ["check-fast"],
                in: repo
            )
            #expect(check.status != 0)
            #expect(check.combinedOutput.contains("PURE-01"))
            #expect(check.combinedOutput.contains(relPath))
            #expect(check.combinedOutput.contains("Date()"))
        }
    }

    @Test("@task-066c B3/A2 committed model weight file fails HYG-01")
    func committedModelWeightFailsHyg01() throws {
        try RepositoryFixture.withDisposableRepo { repo in
            try RepositoryFixture.commitFile(
                "fixtures/fixture-weights.gguf",
                content: "GGUF-SYNTHETIC",
                message: "Seed weight file",
                in: repo
            )

            let hygiene = try RepositoryFixture.runInference(
                ["check-hygiene", "--skip-secrets"],
                in: repo
            )
            #expect(hygiene.status != 0)
            #expect(hygiene.combinedOutput.contains("HYG-01"))
            #expect(hygiene.combinedOutput.contains("fixtures/fixture-weights.gguf"))
        }
    }

    @Test("@task-066c B4 package exposes DecisionKit library targets, decisions, and bench")
    func packageProvidesExpectedTargetsAndModules() throws {
        #expect(DecisionContractModule.moduleName == "DecisionContract")
        #expect(ModelAdmissionModule.moduleName == "ModelAdmission")
        #expect(BasalRuntimeModule.moduleName == "BasalRuntime")
        #expect(ModelPreparationModule.moduleName == "ModelPreparation")

        let json = try RepositoryFixture.dumpPackageJSON()
        let targets = try #require(json["targets"] as? [[String: Any]])
        let targetNames = Set(targets.compactMap { $0["name"] as? String })
        let expected: Set<String> = [
            "DecisionContract",
            "ModelAdmission",
            "BasalRuntime",
            "ModelPreparation",
            "decisions",
            "bench",
        ]
        #expect(expected.isSubset(of: targetNames))
    }

    @Test("@task-066c B4 PrivacyInfo.xcprivacy declares C617.1, 35F9.1, and no tracking")
    func privacyManifestDeclaresRequiredReasons() throws {
        let manifestURL = try #require(BasalRuntimeModule.privacyManifestURL)
        let plistData = try Data(contentsOf: manifestURL)
        let rawObject = try PropertyListSerialization.propertyList(
            from: plistData,
            options: [],
            format: nil
        )
        let plist = try #require(rawObject as? [String: Any])
        #expect(plist["NSPrivacyTracking"] as? Bool == false)

        let apiTypes = try #require(plist["NSPrivacyAccessedAPITypes"] as? [[String: Any]])
        var reasonsByCategory: [String: Set<String>] = [:]
        for entry in apiTypes {
            guard let category = entry["NSPrivacyAccessedAPIType"] as? String,
                let reasons = entry["NSPrivacyAccessedAPITypeReasons"] as? [String]
            else { continue }
            reasonsByCategory[category] = Set(reasons)
        }
        let fileTimestamp = "NSPrivacyAccessedAPICategoryFileTimestamp"
        let bootTime = "NSPrivacyAccessedAPICategorySystemBootTime"
        #expect(reasonsByCategory[fileTimestamp]?.contains("C617.1") == true)
        #expect(reasonsByCategory[bootTime]?.contains("35F9.1") == true)
    }
}

@Suite("066c Contract version tagging behavior", .tags(.task066c))
struct ContractTaggingBehaviorTests {
    @Test("@task-066c B5 raising contract/VERSION on main tags MAJOR")
    func contractVersionRaiseTagsMajor() throws {
        try RepositoryFixture.withDisposableRepo { repo in
            let tagArgs = ["tag-contract-version", "--base", "HEAD~1", "--head", "HEAD"]
            try RepositoryFixture.commitFile(
                "contract/VERSION",
                content: "1\n",
                message: "Initial contract v1",
                in: repo
            )
            let firstTag = try RepositoryFixture.runInference(tagArgs, in: repo)
            #expect(firstTag.status == 0, "\(firstTag.combinedOutput)")

            try RepositoryFixture.commitFile(
                "contract/VERSION",
                content: "2\n",
                message: "Raise contract to v2",
                in: repo
            )
            let secondTag = try RepositoryFixture.runInference(tagArgs, in: repo)
            #expect(secondTag.status == 0, "\(secondTag.combinedOutput)")
            #expect(try RepositoryFixture.gitTags(in: repo) == ["v1.0.0", "v2.0.0"])
        }
    }

    @Test("@task-066c B5 tagging workflow job depends only on local inference jobs")
    func pipelineTaggingStepHasNoAppReleaseDependency() throws {
        let parsed = try parseWorkflowJobs()
        let tagLines = try #require(parsed.jobs["tag-contract-version"])
        var tagNeeds: [String] = []
        var tagHasContentsWrite = false

        for line in tagLines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("needs: [") && trimmed.hasSuffix("]") {
                let inner = trimmed.dropFirst("needs: [".count).dropLast()
                tagNeeds = inner.split(separator: ",").map {
                    $0.trimmingCharacters(in: .whitespaces)
                }
            } else if trimmed == "contents: write" {
                tagHasContentsWrite = true
            }
        }

        #expect(!tagNeeds.isEmpty)
        #expect(Set(tagNeeds).isSubset(of: parsed.jobKeys))
        #expect(tagHasContentsWrite)
    }

    @Test("@task-066c B5 tagging job runs on green main push when policy-approval skips")
    func taggingJobConditionRunsOnGreenMainPush() throws {
        let parsed = try parseWorkflowJobs()
        let tagLines = try #require(parsed.jobs["tag-contract-version"])
        let conditionLine = try #require(
            tagLines
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .first { $0.hasPrefix("if:") }
        )

        #expect(conditionLine.contains("always()"))
        #expect(conditionLine.contains("needs.ci-gate.result == 'success'"))
        #expect(conditionLine.contains("github.event_name == 'push'"))
        #expect(conditionLine.contains("github.ref == 'refs/heads/main'"))
    }

    private func parseWorkflowJobs() throws -> (jobKeys: Set<String>, jobs: [String: [String]]) {
        let workflowURL = RepositoryFixture.repoRoot.appendingPathComponent(
            ".github/workflows/ci.yml")
        let workflowText = try String(contentsOf: workflowURL, encoding: .utf8)
        let lines = workflowText.components(separatedBy: .newlines)

        var jobKeys: Set<String> = []
        var jobs: [String: [String]] = [:]
        var inJobs = false
        var currentJob: String?

        for line in lines {
            if line == "jobs:" {
                inJobs = true
                continue
            }
            guard inJobs else { continue }

            if line.hasPrefix("  ") && !line.hasPrefix("   ") && line.hasSuffix(":") {
                let key = String(line.dropFirst(2).dropLast())
                if !key.hasPrefix("#") {
                    jobKeys.insert(key)
                    currentJob = key
                    jobs[key] = []
                }
                continue
            }

            if let job = currentJob {
                jobs[job, default: []].append(line)
            }
        }
        return (jobKeys, jobs)
    }

    @Test("@task-066c B5 multi-commit rebase merge raising contract/VERSION still tags MAJOR")
    func multiCommitRebaseMergeStillTagsMajor() throws {
        try RepositoryFixture.withDisposableRepo { repo in
            let tagArgs = ["tag-contract-version", "--base", "HEAD~1", "--head", "HEAD"]
            try RepositoryFixture.commitFile(
                "contract/VERSION",
                content: "1\n",
                message: "Seed contract v1",
                in: repo
            )
            let initialTag = try RepositoryFixture.runInference(tagArgs, in: repo)
            try #require(initialTag.status == 0, "\(initialTag.combinedOutput)")

            try RepositoryFixture.commitFile(
                "contract/VERSION",
                content: "2\n",
                message: "Bump contract to v2",
                in: repo
            )
            let readmeURL = repo.appendingPathComponent("README.md")
            let existing = try String(contentsOf: readmeURL, encoding: .utf8)
            try RepositoryFixture.commitFile(
                "README.md",
                content: existing + "\nRebased follow-up commit.\n",
                message: "Follow-up docs commit in same PR",
                in: repo
            )

            let tagRun = try RepositoryFixture.runInference(tagArgs, in: repo)
            #expect(tagRun.status == 0, "\(tagRun.combinedOutput)")
            #expect(try RepositoryFixture.gitTags(in: repo) == ["v1.0.0", "v2.0.0"])
        }
    }

    @Test("@task-066c B5 docs-only merge on main tags nothing")
    func docsOnlyMergeTagsNothing() throws {
        try RepositoryFixture.withDisposableRepo { repo in
            let tagArgs = ["tag-contract-version", "--base", "HEAD~1", "--head", "HEAD"]
            try RepositoryFixture.commitFile(
                "contract/VERSION",
                content: "1\n",
                message: "Seed contract v1",
                in: repo
            )
            let initialTag = try RepositoryFixture.runInference(tagArgs, in: repo)
            try #require(initialTag.status == 0, "\(initialTag.combinedOutput)")

            let readmeURL = repo.appendingPathComponent("README.md")
            let existing = try String(contentsOf: readmeURL, encoding: .utf8)
            try RepositoryFixture.commitFile(
                "README.md",
                content: existing + "\nDocs-only note.\n",
                message: "Docs-only edit",
                in: repo
            )

            let tagRun = try RepositoryFixture.runInference(tagArgs, in: repo)
            #expect(tagRun.status == 0, "\(tagRun.combinedOutput)")
            #expect(tagRun.combinedOutput.contains("tagging nothing"))
            #expect(try RepositoryFixture.gitTags(in: repo) == ["v1.0.0"])
        }
    }

    @Test("@task-066c B5 shallow clone of docs-only merge after v1.0.0 tags nothing")
    func shallowCloneDocsOnlyMergeTagsNothing() throws {
        try RepositoryFixture.withDisposableRepo { originRepo in
            let tagArgs = ["tag-contract-version", "--base", "HEAD~1", "--head", "HEAD"]
            try RepositoryFixture.commitFile(
                "contract/VERSION",
                content: "1\n",
                message: "Seed contract v1",
                in: originRepo
            )
            let initialTag = try RepositoryFixture.runInference(tagArgs, in: originRepo)
            try #require(initialTag.status == 0, "\(initialTag.combinedOutput)")

            for step in 1...4 {
                try RepositoryFixture.commitFile(
                    "README.md",
                    content: "Docs revision \(step)\n",
                    message: "Docs edit \(step)",
                    in: originRepo
                )
            }

            let shallowDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("shallow-tag-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: shallowDir) }

            let clone = try RepositoryFixture.run(
                "/usr/bin/git",
                arguments: [
                    "clone", "--depth", "1", "file://\(originRepo.path)", shallowDir.path,
                ],
                in: originRepo.deletingLastPathComponent()
            )
            try #require(clone.status == 0, "\(clone.combinedOutput)")
            let fetchTags = try RepositoryFixture.run(
                "/usr/bin/git",
                arguments: ["fetch", "--tags", "origin"],
                in: shallowDir
            )
            try #require(fetchTags.status == 0, "\(fetchTags.combinedOutput)")

            let tagRun = try RepositoryFixture.runInference(tagArgs, in: shallowDir)
            #expect(tagRun.status == 0, "\(tagRun.combinedOutput)")
            #expect(tagRun.combinedOutput.contains("tagging nothing"))
        }
    }
}
