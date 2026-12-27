import BasalRuntime
import DecisionContract
import Foundation
import Testing

@Suite("069 Runtime build architecture checks (A1-A2, reference B1)", .tags(.task069))
struct RuntimeBuildArchitectureTests {
    @Test("@task-069 A1 contract/profiles.yaml names pinned tag and all 4 slice digests")
    func profilesYAMLRecordsPinnedTagAndAllFourDigests() throws {
        let result = try RepositoryFixture.runInference(
            ["check-runtime-build", "--require-binaries"],
            in: RepositoryFixture.repoRoot
        )
        #expect(result.status == 0, "\(result.combinedOutput)")

        let profilesText = try String(
            contentsOf: RepositoryFixture.repoRoot.appendingPathComponent(
                "contract/profiles.yaml"),
            encoding: .utf8
        )
        #expect(profilesText.contains("runtime_version: b12110"))
        #expect(profilesText.contains("ios-arm64:"))
        #expect(profilesText.contains("ios-arm64-simulator:"))
        #expect(profilesText.contains("reference_build:"))
    }

    @Test(
        "@task-069 @REQ-EFFICIENCY B1 decisions-reference registers only CPU and BLAS backends",
        .tags(.reqEfficiency)
    )
    func decisionsReferenceRegistersOnlyCPUAndBLAS() throws {
        let refBin = try RepositoryFixture.decisionsReferenceBinaryPath()
        let refRun = try RepositoryFixture.run(
            refBin,
            arguments: ["backends"],
            in: RepositoryFixture.repoRoot
        )
        #expect(refRun.status == 0, "\(refRun.combinedOutput)")
        #expect(refRun.stdout.contains("\"metal_linked\":false"))
        #expect(refRun.stdout.contains("\"CPU\""))
        #expect(refRun.stdout.contains("\"BLAS\""))
        #expect(!refRun.stdout.contains("MTL"))
    }

    @Test(
        "@task-069 @REQ-EFFICIENCY A2 DecisionKit links LlamaRuntime only, no dual-linked exec",
        .tags(.reqEfficiency)
    )
    func packageGraphIsolatesLlamaReferenceAndGatesMetal() throws {
        let json = try RepositoryFixture.dumpPackageJSON()
        let products = try #require(json["products"] as? [[String: Any]])
        let targets = try #require(json["targets"] as? [[String: Any]])
        let (depsByTarget, targetByName) = indexPackageTargets(targets)

        for product in products {
            guard let name = product["name"] as? String,
                let typeDict = product["type"] as? [String: Any],
                typeDict["library"] != nil,
                let productTargets = product["targets"] as? [String]
            else { continue }
            let closure = transitiveClosure(roots: productTargets, graph: depsByTarget)
            #expect(!closure.contains("LlamaReference"), "Product \(name) links LlamaReference")
            #expect(
                !closure.contains("RuntimeExperiments"),
                "Product \(name) leaks experiments"
            )
            if name == "DecisionKit" || name == "BasalRuntime" {
                #expect(
                    closure.contains("LlamaRuntime"),
                    "Product \(name) missing LlamaRuntime"
                )
            }
        }

        for target in targets where target["type"] as? String == "executable" {
            guard let name = target["name"] as? String else { continue }
            let closure = transitiveClosure(roots: [name], graph: depsByTarget)
            #expect(
                !(closure.contains("LlamaRuntime") && closure.contains("LlamaReference")),
                "Executable \(name) links both LlamaRuntime and LlamaReference"
            )
        }

        try verifyBasalRuntimeMetalCondition(targetByName: targetByName)
        try verifyDecisionsReferenceHasNoMetalLinkage()
        try verifyPrivacyManifestReasons()
    }

    private func indexPackageTargets(
        _ targets: [[String: Any]]
    ) -> ([String: Set<String>], [String: [String: Any]]) {
        var depsByTarget: [String: Set<String>] = [:]
        var targetByName: [String: [String: Any]] = [:]
        for target in targets {
            guard let name = target["name"] as? String else { continue }
            targetByName[name] = target
            let rawDeps = target["dependencies"] as? [[String: Any]] ?? []
            let names = rawDeps.compactMap { dep -> String? in
                if let byName = dep["byName"] as? [Any], let first = byName.first as? String {
                    return first
                }
                if let ref = dep["target"] as? [Any], let first = ref.first as? String {
                    return first
                }
                return nil
            }
            depsByTarget[name] = Set(names)
        }
        return (depsByTarget, targetByName)
    }

    private func transitiveClosure(
        roots: [String],
        graph: [String: Set<String>]
    ) -> Set<String> {
        var visited: Set<String> = []
        var queue = roots
        while let next = queue.popLast() {
            if !visited.insert(next).inserted { continue }
            for dep in graph[next] ?? [] { queue.append(dep) }
        }
        return visited
    }

    private func verifyBasalRuntimeMetalCondition(
        targetByName: [String: [String: Any]]
    ) throws {
        let basalTarget = try #require(targetByName["BasalRuntime"])
        let settings = try #require(basalTarget["settings"] as? [[String: Any]])
        let metalSettings = settings.filter {
            guard let kind = $0["kind"] as? [String: Any],
                let linked = kind["linkedFramework"] as? [String: Any],
                let framework = linked["_0"] as? String
            else { return false }
            return framework == "Metal"
        }
        try #require(metalSettings.count == 1)
        let condition = try #require(metalSettings[0]["condition"] as? [String: Any])
        let platforms = try #require(condition["platformNames"] as? [String])
        #expect(platforms == ["macos"])
    }

    private func verifyDecisionsReferenceHasNoMetalLinkage() throws {
        let refBin = try RepositoryFixture.decisionsReferenceBinaryPath()
        let otool = try RepositoryFixture.run(
            "/usr/bin/otool",
            arguments: ["-L", refBin],
            in: RepositoryFixture.repoRoot
        )
        #expect(otool.status == 0, "\(otool.combinedOutput)")
        #expect(!otool.stdout.contains("Metal.framework"))
    }

    private func verifyPrivacyManifestReasons() throws {
        let manifestURL = try #require(BasalRuntimeModule.privacyManifestURL)
        let plistData = try Data(contentsOf: manifestURL)
        let plist = try #require(
            PropertyListSerialization.propertyList(
                from: plistData,
                options: [],
                format: nil
            ) as? [String: Any]
        )
        #expect(plist["NSPrivacyTracking"] as? Bool == false)
        let apiTypes = try #require(plist["NSPrivacyAccessedAPITypes"] as? [[String: Any]])
        let reasons = Set(
            apiTypes.flatMap { $0["NSPrivacyAccessedAPITypeReasons"] as? [String] ?? [] }
        )
        #expect(reasons.contains("C617.1"))
        #expect(reasons.contains("35F9.1"))
    }
}
