import Foundation
import Testing

enum GovernanceGateViolation: String, CaseIterable, Sendable {
    case lic01 = "LIC-01"
    case skl01 = "SKL-01"
    case oss01 = "OSS-01"
}

@Suite("066c Inference repository architecture checks", .tags(.task066c))
struct InferenceRepositoryArchitectureTests {
    @Test("@task-066c A1 package manifest and lock exclude product and training repos")
    func manifestHasNoProductOrTrainingDependency() throws {
        let json = try RepositoryFixture.dumpPackageJSON()
        let dependencies = try #require(json["dependencies"] as? [Any])
        #expect(dependencies.isEmpty)

        let productRepoPattern = #/github\.com[/:]bajor/unpolar(?![-a-z0-9])/#.ignoresCase()
        let manifestURL = RepositoryFixture.repoRoot.appendingPathComponent("Package.swift")
        let manifestText = try String(contentsOf: manifestURL, encoding: .utf8)
        #expect(manifestText.firstMatch(of: productRepoPattern) == nil)
        #expect(!manifestText.contains("unpolar-training"))
        #expect(!manifestText.contains("unpolar-premium"))

        let resolvedURL = RepositoryFixture.repoRoot.appendingPathComponent("Package.resolved")
        if FileManager.default.fileExists(atPath: resolvedURL.path) {
            let resolvedText = try String(contentsOf: resolvedURL, encoding: .utf8)
            #expect(resolvedText.firstMatch(of: productRepoPattern) == nil)
            #expect(!resolvedText.contains("unpolar-training"))
            #expect(!resolvedText.contains("unpolar-premium"))
        }
    }

    @Test("@task-066c A2 PURE-01 pure core targets declare zero impure dependencies")
    func pureCoreTargetsKeepPureDependenciesOnly() throws {
        let targetByName = try packageTargetsByName()

        let contractTarget = try #require(targetByName["DecisionContract"])
        let contractDeps = try #require(contractTarget["dependencies"] as? [[String: Any]])
        #expect(contractDeps.isEmpty)

        let admissionTarget = try #require(targetByName["ModelAdmission"])
        let admissionDeps = try #require(admissionTarget["dependencies"] as? [[String: Any]])
        let admissionTargetNames = admissionDeps.compactMap { dep -> String? in
            guard let byName = dep["byName"] as? [Any], let name = byName.first as? String else {
                return nil
            }
            return name
        }
        #expect(admissionDeps.count == 1)
        #expect(admissionTargetNames == ["DecisionContract"])
    }

    @Test("@task-066c A2 PURE-01 pure core targets declare empty compiler settings")
    func pureCoreTargetsDeclareEmptySettings() throws {
        let targetByName = try packageTargetsByName()

        let contractTarget = try #require(targetByName["DecisionContract"])
        let contractSettings = try #require(contractTarget["settings"] as? [Any])
        #expect(contractSettings.isEmpty)

        let admissionTarget = try #require(targetByName["ModelAdmission"])
        let admissionSettings = try #require(admissionTarget["settings"] as? [Any])
        #expect(admissionSettings.isEmpty)
    }

    private func packageTargetsByName() throws -> [String: [String: Any]] {
        let json = try RepositoryFixture.dumpPackageJSON()
        let targets = try #require(json["targets"] as? [[String: Any]])
        var targetByName: [String: [String: Any]] = [:]
        for target in targets {
            guard let name = target["name"] as? String else { continue }
            targetByName[name] = target
        }
        return targetByName
    }

    @Test(
        "@task-066c A2 local governance stage-I gates fail naming gate and file",
        arguments: GovernanceGateViolation.allCases
    )
    func localGovernanceStageIGatesFailOnViolation(violation: GovernanceGateViolation) throws {
        try RepositoryFixture.withDisposableRepo { repo in
            let (expectedFile, command) = try seedGovernanceViolation(violation, in: repo)
            let result = try RepositoryFixture.runInference(command, in: repo)
            #expect(result.status != 0)
            #expect(result.combinedOutput.contains(violation.rawValue))
            #expect(result.combinedOutput.contains(expectedFile))
        }
    }

    @Test("@task-066c A2 .agents/skills edit triggers POL-01 block without blocking pre-commit")
    func skillEditTriggersPolicyGateWithoutBlockingPreCommit() throws {
        try RepositoryFixture.withDisposableRepo { repo in
            let branch = try RepositoryFixture.run(
                "/usr/bin/git",
                arguments: ["checkout", "-b", "feature/add-local-skill"],
                in: repo
            )
            try #require(branch.status == 0, "\(branch.combinedOutput)")

            let skillRel = ".agents/skills/probe-local/SKILL.md"
            let skillDoc = "---\nname: probe-local\ndescription: Probe local skill.\n---\n"
            try RepositoryFixture.writeAndStage(skillRel, content: skillDoc, in: repo)

            let preCommit = try RepositoryFixture.run(
                "/bin/sh",
                arguments: [".githooks/pre-commit"],
                in: repo
            )
            #expect(preCommit.status == 0, "\(preCommit.combinedOutput)")

            let commit = try RepositoryFixture.run(
                "/usr/bin/git",
                arguments: ["commit", "-m", "Add local skill"],
                in: repo
            )
            try #require(commit.status == 0, "\(commit.combinedOutput)")

            let outputFile = repo.appendingPathComponent("github-output.txt")
            let policy = try RepositoryFixture.runInference(
                ["policy-gate", "--base", "main", "--github-output", outputFile.path],
                in: repo
            )
            #expect(policy.status == 0, "\(policy.combinedOutput)")
            let outputText = try String(contentsOf: outputFile, encoding: .utf8)
            #expect(outputText.contains("needs_maintainer_approval=true"))
            #expect(policy.stdout.contains("POL-01"))
            #expect(policy.stdout.contains(skillRel))
        }
    }

    @Test(
        "@task-066c @REQ-OPEN-SOURCE A3 root LICENSE is Apache-2.0 and passes OSS-01",
        .tags(.reqOpenSource)
    )
    func apacheLicensePassesOss01() throws {
        let licenseURL = RepositoryFixture.repoRoot.appendingPathComponent("LICENSE")
        let licenseText = try String(contentsOf: licenseURL, encoding: .utf8)
        #expect(licenseText.contains("Apache License"))
        #expect(licenseText.contains("Version 2.0, January 2004"))

        let oss = try RepositoryFixture.runInference(
            ["check-open-source"],
            in: RepositoryFixture.repoRoot
        )
        #expect(oss.status == 0, "\(oss.combinedOutput)")
    }

    @Test(
        "@task-066c @REQ-COMMERCIAL-USE @REQ-OPEN-SOURCE A3 root licenses.yaml passes LIC-01",
        .tags(.reqCommercialUse, .reqOpenSource)
    )
    func repositoryLicenseRegisterPassesLic01() throws {
        let licensesURL = RepositoryFixture.repoRoot.appendingPathComponent("licenses.yaml")
        let licensesText = try String(contentsOf: licensesURL, encoding: .utf8)
        #expect(licensesText.contains("id: llama-cpp"))
        #expect(licensesText.contains("id: basal-engine"))

        let lic = try RepositoryFixture.runInference(
            ["check-licenses"],
            in: RepositoryFixture.repoRoot
        )
        #expect(lic.status == 0, "\(lic.combinedOutput)")
    }

    private func seedGovernanceViolation(
        _ violation: GovernanceGateViolation,
        in repo: URL
    ) throws -> (String, [String]) {
        switch violation {
        case .lic01:
            let licURL = repo.appendingPathComponent("licenses.yaml")
            let content = try String(contentsOf: licURL, encoding: .utf8)
            let broken = content.replacingOccurrences(
                of: "tag: b12110\n    license: MIT\n    status: approved",
                with: "tag: b12110\n    license: MIT\n    status: excluded"
            )
            try broken.write(to: licURL, atomically: true, encoding: .utf8)
            return ("licenses.yaml", ["check-fast-portable"])
        case .skl01:
            let skillURL = repo.appendingPathComponent(".agents/skills/tdd/SKILL.md")
            let content = try String(contentsOf: skillURL, encoding: .utf8)
            try (content + "\nUnauthorized drift.\n").write(
                to: skillURL,
                atomically: true,
                encoding: .utf8
            )
            return (".agents/skills/tdd", ["check-skills"])
        case .oss01:
            let licURL = repo.appendingPathComponent("LICENSE")
            try "Proprietary license\n".write(to: licURL, atomically: true, encoding: .utf8)
            return ("LICENSE", ["check-fast-portable"])
        }
    }
}
