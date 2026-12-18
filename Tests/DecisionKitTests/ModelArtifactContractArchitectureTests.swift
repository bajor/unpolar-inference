import DecisionContract
import Foundation
import ModelAdmission
import Testing

@Suite("066 Model artifact contract architecture checks", .tags(.task066))
struct ModelArtifactContractArchitectureTests {
    @Test("@task-066 A1 validation completes identically with no model weights file on disk")
    func validationNeedsNoModelWeightsFileOnDisk() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("unpolar-066-a1-\(UUID().uuidString)", isDirectory: true)
        let modelURL = tempDir.appendingPathComponent("ios/model.gguf")
        try FileManager.default.createDirectory(
            at: modelURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let syntheticWeights = Data("synthetic-gguf-header-only".utf8)
        try syntheticWeights.write(to: modelURL)
        #expect(FileManager.default.fileExists(atPath: modelURL.path))

        let spec = ProfileContractSpec.defaultR1Spec(for: .iosDecision)
        let input = ModelArtifactFixture.makeBundledInput(targetProfile: .iosDecision) {
            $0.spec = spec
            $0.modelBytes = UInt64(syntheticWeights.count)
            $0.modelSHA256 = PureSHA256.hash(Array(syntheticWeights))
        }

        let resultWithFilePresent = ArtifactValidation.validate(input, against: spec)
        try FileManager.default.removeItem(at: modelURL)
        #expect(!FileManager.default.fileExists(atPath: modelURL.path))

        let resultWithFileAbsent = ArtifactValidation.validate(input, against: spec)
        #expect(resultWithFileAbsent == resultWithFilePresent)
        guard case .admitted(let admitted) = resultWithFileAbsent else {
            Issue.record("Expected admission without model file, got \(resultWithFileAbsent)")
            return
        }
        #expect(admitted.modelBytes == UInt64(syntheticWeights.count))
    }

    @Test("@task-066 A2 ModelAdmission target does not depend on BasalRuntime")
    func modelAdmissionDoesNotDependOnBasalRuntime() throws {
        let json = try RepositoryFixture.dumpPackageJSON()
        let targets = try #require(json["targets"] as? [[String: Any]])
        let admissionTarget = try #require(
            targets.first { ($0["name"] as? String) == "ModelAdmission" }
        )
        let deps = try #require(admissionTarget["dependencies"] as? [[String: Any]])
        let depNames = deps.compactMap { dep -> String? in
            guard let byName = dep["byName"] as? [Any], let name = byName.first as? String else {
                return nil
            }
            return name
        }
        #expect(!depNames.contains("BasalRuntime"))
        #expect(depNames == ["DecisionContract"])
    }

    @Test("@task-066 A3 PURE-01 passes on DecisionContract and ModelAdmission")
    func pure01PassesOnPureCoreTargets() throws {
        let check = try RepositoryFixture.runInference(
            ["check-purity"],
            in: RepositoryFixture.repoRoot
        )
        #expect(check.status == 0, "\(check.combinedOutput)")
    }

    @Test("@task-066 contract/basal-register.json matches BasalBaseRegister.defaultR1 1:1")
    func basalRegisterJsonMatchesBuiltInRegister() throws {
        let registerURL = RepositoryFixture.repoRoot
            .appendingPathComponent("contract/basal-register.json")
        let data = try Data(contentsOf: registerURL)
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(json["schema"] as? Int == BasalBaseRegister.defaultR1.schema)

        let rawEntries = try #require(json["entries"] as? [[String: Any]])
        #expect(rawEntries.count == BasalBaseRegister.defaultR1.entries.count)
        let first = try #require(rawEntries.first)
        let builtIn = try #require(BasalBaseRegister.defaultR1.entries.first)

        #expect(first["id"] as? String == builtIn.id)
        #expect(first["source"] as? String == builtIn.source)
        #expect(first["revision"] as? String == builtIn.revision)
        #expect(first["filename"] as? String == builtIn.filename)
        #expect(first["sha256"] as? String == builtIn.sha256.rawValue)
        #expect((first["bytes"] as? NSNumber)?.uint64Value == builtIn.bytes)
        #expect(first["architecture"] as? String == builtIn.architecture)
        #expect(first["prompt_format"] as? Int == builtIn.promptFormat)
        #expect(first["option_codes"] as? Int == builtIn.optionCodes)
        #expect(first["license"] as? String == builtIn.license)
        let jsonProfiles = Set(
            (first["allowed_profiles"] as? [String] ?? []).compactMap(ModelProfileKind.init)
        )
        #expect(jsonProfiles == builtIn.allowedProfiles)
    }
}
