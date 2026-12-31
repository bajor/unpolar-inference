import DecisionContract
import Foundation
import ModelAdmission
import Testing

enum PublishedContractFixtureBuilder {
    struct ReleaseFixtureOptions {
        var profile: ModelProfileKind = .iosDecision
        var contractVersion = ProfileContractSpec.currentR1ContractVersion
        var basalBaseSHA256 = BasalBaseRegister.defaultR1.entries[0].sha256
        var fusedAdapterSHA256: SHA256Digest?
        var categoryHead: String?
        var modelContent: String?
    }

    static func writeReleaseFixture(
        in directory: URL,
        configure: (inout ReleaseFixtureOptions) -> Void = { _ in }
    ) throws -> (manifestURL: URL, expectedTupleSHA256: SHA256Digest) {
        var options = ReleaseFixtureOptions()
        configure(&options)

        let prefix = options.profile == .iosDecision ? "ios" : "macos"
        let files = try makeFixtureFiles(prefix: prefix, options: options)
        let blobs = try writeBlobs(files, under: directory)
        let spec = ProfileContractSpec.defaultR1Spec(
            for: options.profile,
            contractVersion: options.contractVersion
        )
        let profile = buildProfileManifest(
            options: options,
            spec: spec,
            blobs: blobs
        )
        let manifestJSON = renderReleaseJSON(profile: profile, blobs: blobs)
        let manifestURL = directory.appendingPathComponent("release.json")
        try manifestJSON.write(to: manifestURL, atomically: true, encoding: .utf8)
        return (manifestURL, profile.tupleSHA256)
    }

    private static func makeFixtureFiles(
        prefix: String,
        options: ReleaseFixtureOptions
    ) throws -> [(String, Data)] {
        let headLine = options.categoryHead.map { ",\"category_head\":\"\($0)\"" } ?? ""
        let basalJSON =
            "{\"prompt\":2,\"architecture\":\"qwen35\","
            + "\"readout\":{\"kind\":\"code logits\",\"codes\":255,"
            + "\"prefill\":\"{\\\"answer\\\": \\\"\"}\(headLine)}\n"
        let calibrationJSON =
            "{\"prompt\":2,\"orders\":1,"
            + "\"temperature_per_prim\":{\"choice\":1.1,\"noul\":1.9,\"score\":1.4},"
            + "\"temperature_per_bucket\":{\"choice\":{\"2-10\":1.1}}}\n"
        let fixtureTokURL = RepositoryFixture.repoRoot
            .appendingPathComponent("contract/tok01-parity/fixture-tokenizer.json")
        let tokenizerData = try Data(contentsOf: fixtureTokURL)
        let modelData: Data
        if let custom = options.modelContent {
            modelData = Data(custom.utf8)
        } else {
            modelData = try SyntheticQwen35GGUFBuilder.buildGGUFData(
                fromFixtureTokenizerURL: fixtureTokURL
            )
        }
        return [
            ("\(prefix)/model.gguf", modelData),
            ("\(prefix)/tokenizer.json", tokenizerData),
            ("\(prefix)/basal.json", Data(basalJSON.utf8)),
            (
                "\(prefix)/chat_template.jinja",
                Data(SyntheticQwen35GGUFBuilder.qwen35ChatTemplate.utf8)
            ),
            ("\(prefix)/CALIBRATION.json", Data(calibrationJSON.utf8)),
            (
                "\(prefix)/provenance.json",
                Data("{\"schema\":1,\"kind\":\"release-record\"}\n".utf8)
            ),
            (
                "\(prefix)/tokenizer_config.json",
                Data(SyntheticQwen35GGUFBuilder.defaultTokenizerConfigJSON.utf8)
            ),
        ]
    }

    private static func writeBlobs(
        _ files: [(String, Data)],
        under directory: URL
    ) throws -> [BlobEntry] {
        var blobs: [BlobEntry] = []
        for (relPath, data) in files {
            let fileURL = directory.appendingPathComponent(relPath)
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try data.write(to: fileURL)
            let digest = PureSHA256.hash(Array(data))
            blobs.append(BlobEntry(path: relPath, bytes: UInt64(data.count), sha256: digest))
        }
        return blobs
    }

    private struct ProfileBuildInput {
        let profile: String
        let derivation: ModelDerivationKind
        let blobs: [BlobEntry]
        let basalBaseSHA256: SHA256Digest
        let fusedAdapterSHA256: SHA256Digest?
        let spec: ProfileContractSpec
        let minOS: MinOSVersions
        let derivedFrom: SHA256Digest?
        let recipe: SHA256Digest?
        let record: SHA256Digest?
    }

    private static func buildProfileManifest(
        options: ReleaseFixtureOptions,
        spec: ProfileContractSpec,
        blobs: [BlobEntry]
    ) -> ProfileArtifactManifest {
        let derivation: ModelDerivationKind = options.profile == .iosDecision ? .trim : .none
        let minOS =
            options.profile == .iosDecision
            ? MinOSVersions(ios: "26.0", ipados: "26.0")
            : MinOSVersions(macos: "26.0")
        let input = ProfileBuildInput(
            profile: options.profile.rawValue,
            derivation: derivation,
            blobs: blobs,
            basalBaseSHA256: options.basalBaseSHA256,
            fusedAdapterSHA256: options.fusedAdapterSHA256,
            spec: spec,
            minOS: minOS,
            derivedFrom: derivation == .none
                ? nil : PureSHA256.hashUTF8("mac-parent-tuple-fixture"),
            recipe: derivation == .none ? nil : PureSHA256.hashUTF8("trim-recipe-fixture"),
            record: derivation == .none ? nil : PureSHA256.hashUTF8("trim-record-fixture")
        )
        let draft = makeProfile(input, tupleSHA256: PureSHA256.hashUTF8("placeholder"))
        let referenced = blobs.filter { entry in
            draft.referencedPaths.contains { $0.path == entry.path }
        }
        let tuple = draft.computeTupleSHA256(referencedBlobs: referenced)
        return makeProfile(input, tupleSHA256: tuple)
    }

    private static func makeProfile(
        _ input: ProfileBuildInput,
        tupleSHA256: SHA256Digest
    ) -> ProfileArtifactManifest {
        ProfileArtifactManifest(
            profile: input.profile,
            format: "gguf",
            runtime: "llama.cpp",
            derivation: input.derivation,
            ledgerLoadIncrement: input.spec.engineLoadIncrementBytes
                ?? ProfileContractSpec.iosQualifiedLoadIncrementBytes,
            tupleSHA256: tupleSHA256,
            modelPath: input.blobs[0].path,
            tokenizerPath: input.blobs[1].path,
            basalJSONPath: input.blobs[2].path,
            chatTemplatePath: input.blobs[3].path,
            calibrationPath: input.blobs[4].path,
            provenancePath: input.blobs[5].path,
            basalBaseSHA256: input.basalBaseSHA256,
            fusedAdapterSHA256: input.fusedAdapterSHA256,
            inputContractSHA256: input.spec.expectedInputContractSHA256,
            runtimeEnvelopeSHA256: input.spec.expectedRuntimeEnvelopeSHA256,
            minAppVersion: "1.0.0",
            minOSVersions: input.minOS,
            derivedFrom: input.derivedFrom,
            derivationRecipeSHA256: input.recipe,
            derivationRecordSHA256: input.record
        )
    }

    private static func renderReleaseJSON(
        profile: ProfileArtifactManifest,
        blobs: [BlobEntry]
    ) -> String {
        var profileDict: [String: CanonicalJSONValue] = [
            "basal_base_sha256": .string(profile.basalBaseSHA256.rawValue),
            "basal_json_path": .string(profile.basalJSONPath),
            "calibration_path": .string(profile.calibrationPath),
            "chat_template_path": .string(profile.chatTemplatePath),
            "derivation": .string(profile.derivation.rawValue),
            "format": .string(profile.format),
            "input_contract_sha256": .string(profile.inputContractSHA256.rawValue),
            "ledger_load_increment": .uint(profile.ledgerLoadIncrement),
            "min_app_version": .string(profile.minAppVersion),
            "min_os_versions": profile.minOSVersions.canonicalJSON(),
            "model_path": .string(profile.modelPath),
            "profile": .string(profile.profile),
            "provenance_path": .string(profile.provenancePath),
            "runtime": .string(profile.runtime),
            "runtime_envelope_sha256": .string(profile.runtimeEnvelopeSHA256.rawValue),
            "tokenizer_path": .string(profile.tokenizerPath),
            "tuple_sha256": .string(profile.tupleSHA256.rawValue),
        ]
        if let fusedAdapter = profile.fusedAdapterSHA256 {
            profileDict["fused_adapter_sha256"] = .string(fusedAdapter.rawValue)
        }
        if let derivedFrom = profile.derivedFrom {
            profileDict["derived_from"] = .string(derivedFrom.rawValue)
        }
        if let recipe = profile.derivationRecipeSHA256 {
            profileDict["derivation_recipe_sha256"] = .string(recipe.rawValue)
        }
        if let record = profile.derivationRecordSHA256 {
            profileDict["derivation_record_sha256"] = .string(record.rawValue)
        }
        let release = CanonicalJSONValue.object([
            "audience": .string("public"),
            "blobs": .array(blobs.map { $0.canonicalJSON() }),
            "kind": .string("release"),
            "profiles": .array([.object(profileDict)]),
            "release_id": .string("r1-fixture-\(profile.profile)-1"),
            "release_kind": .string("bundled-default"),
            "schema": .int(1),
            "sequence": .uint(1),
            "stream_id": .string("r1-default"),
            "trained_filters": .array([]),
        ])
        return release.canonicalString() + "\n"
    }
}

@Suite("066a Published model import contract behavioral checks (B1-B5)", .tags(.task066a))
struct PublishedContractBehaviorTests {
    @Test("@task-066a B1 editing a file under contract/ without raising VERSION fails MODEL-08")
    func editingContractFileWithoutVersionRaiseFails() throws {
        try RepositoryFixture.withDisposableRepo { repo in
            let target = "contract/format-2-conformance.json"
            let original = try String(
                contentsOf: repo.appendingPathComponent(target),
                encoding: .utf8
            )
            try RepositoryFixture.commitFile(
                target,
                content: original.replacingOccurrences(
                    of: "\"status\": \"active\"",
                    with: "\"status\": \"edited-fixture\""
                ),
                message: "Edit contract file without bumping VERSION",
                in: repo
            )

            let check = try RepositoryFixture.runInference(
                ["check-contract-version", "--base", "HEAD~1", "--head", "HEAD"],
                in: repo
            )
            #expect(check.status != 0)
            #expect(check.combinedOutput.contains("MODEL-08"))
            #expect(check.combinedOutput.contains(target))
        }
    }

    @Test(
        "@task-066a B2 lowering profile artifact cap fails without VERSION raise and passes with it"
    )
    func loweringProfileCapRequiresVersionRaise() throws {
        try RepositoryFixture.withDisposableRepo { repo in
            let profilesRel = "contract/profiles.yaml"
            let original = try String(
                contentsOf: repo.appendingPathComponent(profilesRel),
                encoding: .utf8
            )
            let lowered = original.replacingOccurrences(
                of: "model_artifact_mib: 572",
                with: "model_artifact_mib: 500"
            )
            try #require(lowered != original)

            try RepositoryFixture.commitFile(
                profilesRel,
                content: lowered,
                message: "Lower iOS artifact cap without bumping VERSION",
                in: repo
            )
            let unbumped = try RepositoryFixture.runInference(
                ["check-contract-version", "--base", "HEAD~1", "--head", "HEAD"],
                in: repo
            )
            #expect(unbumped.status != 0)
            #expect(unbumped.combinedOutput.contains("MODEL-08"))
            #expect(unbumped.combinedOutput.contains(profilesRel))

            let nextVersion = ProfileContractSpec.currentR1ContractVersion + 1
            try RepositoryFixture.writeAndStage(
                "contract/VERSION",
                content: "\(nextVersion)\n",
                in: repo
            )
            let commitBump = try RepositoryFixture.run(
                "/usr/bin/git",
                arguments: ["commit", "-m", "Raise contract/VERSION to \(nextVersion)"],
                in: repo
            )
            try #require(commitBump.status == 0, "\(commitBump.combinedOutput)")

            let bumped = try RepositoryFixture.runInference(
                ["check-contract-version", "--base", "HEAD~2", "--head", "HEAD"],
                in: repo
            )
            #expect(bumped.status == 0, "\(bumped.combinedOutput)")
        }
    }

    @Test("@task-066a B3 release step tags MAJOR on raise, MINOR on shipped edit, none on docs")
    func versionRaiseTagsMajorShippedTagsMinorAndDocsTagsNothing() throws {
        try RepositoryFixture.withDisposableRepo { repo in
            let curVer = ProfileContractSpec.currentR1ContractVersion
            let nextVer = curVer + 1
            let releaseArgs = ["release-publish", "--head", "HEAD"]

            try RepositoryFixture.seedInitialReleaseTag(version: curVer, in: repo)
            #expect(try RepositoryFixture.gitTags(in: repo) == ["v\(curVer).0.0"])

            try RepositoryFixture.commitFile(
                "README.md",
                content: "# Unrelated note.\n",
                message: "Docs-only merge on main",
                in: repo
            )
            let docsOnly = try RepositoryFixture.runInference(releaseArgs, in: repo)
            #expect(docsOnly.status == 0, "\(docsOnly.combinedOutput)")
            #expect(docsOnly.combinedOutput.contains("tagging nothing"))
            #expect(try RepositoryFixture.gitTags(in: repo) == ["v\(curVer).0.0"])

            try RepositoryFixture.commitShippedSourceEdit(in: repo)
            try RepositoryFixture.seedFloorDeviceEvidence(in: repo)
            let minorRelease = try RepositoryFixture.runInference(releaseArgs, in: repo)
            #expect(minorRelease.status == 0, "\(minorRelease.combinedOutput)")
            #expect(
                try RepositoryFixture.gitTags(in: repo) == ["v\(curVer).0.0", "v\(curVer).1.0"]
            )

            try RepositoryFixture.commitFile(
                "contract/VERSION",
                content: "\(nextVer)\n",
                message: "Raise contract/VERSION to \(nextVer)",
                in: repo
            )
            try RepositoryFixture.seedFloorDeviceEvidence(in: repo)
            let raised = try RepositoryFixture.runInference(releaseArgs, in: repo)
            #expect(raised.status == 0, "\(raised.combinedOutput)")
            #expect(
                try RepositoryFixture.gitTags(in: repo)
                    == ["v\(curVer).0.0", "v\(curVer).1.0", "v\(nextVer).0.0"]
            )
        }
    }

    @Test("@task-066a B4 contract/profiles.yaml declares caps and null or cited measurements")
    func contractProfilesDeclaresCapsAndMeasurementCitations() throws {
        let check = try RepositoryFixture.runInference(
            ["check-contract-package"],
            in: RepositoryFixture.repoRoot
        )
        #expect(check.status == 0, "\(check.combinedOutput)")

        let profilesYAML = try String(
            contentsOf: RepositoryFixture.repoRoot.appendingPathComponent("contract/profiles.yaml"),
            encoding: .utf8
        )
        #expect(MemoryContractValidator.validateProfilesYAML(profilesYAML).isEmpty)
        #expect(profilesYAML.contains("model_artifact_mib: 572"))
        #expect(profilesYAML.contains("model_artifact_mib: 858"))
    }

    @Test(
        "@task-066a @REQ-MODEL-CHOICE @REQ-MODEL-ATOMIC B5 decisions check validates tag checkout",
        .tags(.reqModelChoice, .reqModelAtomic)
    )
    func decisionsCheckValidatesManifestFromContractTagCheckout() throws {
        let decisionsBin = try RepositoryFixture.decisionsBinaryPath()
        try RepositoryFixture.withDisposableRepo { repo in
            let curVer = ProfileContractSpec.currentR1ContractVersion
            try RepositoryFixture.seedInitialReleaseTag(version: curVer, in: repo)
            let checkout = try RepositoryFixture.run(
                "/usr/bin/git",
                arguments: ["checkout", "v\(curVer).0.0"],
                in: repo
            )
            try #require(checkout.status == 0, "\(checkout.combinedOutput)")

            let tempRoot = FileManager.default.temporaryDirectory
                .appendingPathComponent("066a-b5-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tempRoot) }

            let validDir = tempRoot.appendingPathComponent("valid", isDirectory: true)
            let valid = try PublishedContractFixtureBuilder.writeReleaseFixture(in: validDir)
            let contractPath = repo.appendingPathComponent("contract").path
            let reportURL = tempRoot.appendingPathComponent("report.json")
            let validRun = try RepositoryFixture.run(
                decisionsBin,
                arguments: [
                    "check", "--manifest", valid.manifestURL.path,
                    "--contract-dir", contractPath, "--report", reportURL.path,
                ],
                in: repo
            )
            #expect(validRun.status == 0, "\(validRun.combinedOutput)")
            #expect(validRun.stdout.contains("\"status\":\"admitted\""))
            #expect(validRun.stdout.contains("\"contract_version\":\(curVer)"))
            #expect(validRun.stdout.contains(valid.expectedTupleSHA256.rawValue))

            let invalidDir = tempRoot.appendingPathComponent("invalid", isDirectory: true)
            let invalid = try PublishedContractFixtureBuilder.writeReleaseFixture(in: invalidDir) {
                $0.categoryHead = "baked-classifier-head"
            }
            let invalidRun = try RepositoryFixture.run(
                decisionsBin,
                arguments: [
                    "check", "--manifest", invalid.manifestURL.path, "--contract-dir", contractPath,
                ],
                in: repo
            )
            #expect(invalidRun.status == 1)
            #expect(invalidRun.stderr.contains("categoryHeadForbidden"))
        }
    }
}

@Suite("066a Decisions CLI edge-case checks", .tags(.task066a))
struct PublishedContractCLIEdgeTests {
    @Test("@task-066a decisions check admits valid manifest under symlinked ancestor directory")
    func decisionsCheckAdmitsManifestUnderSymlinkedAncestor() throws {
        let decisionsBin = try RepositoryFixture.decisionsBinaryPath()
        let tempRoot = try makeTempDir(prefix: "066a-symlink")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let realDir = tempRoot.appendingPathComponent("real-release", isDirectory: true)
        let linkDir = tempRoot.appendingPathComponent("linked-release", isDirectory: true)
        _ = try PublishedContractFixtureBuilder.writeReleaseFixture(in: realDir)
        try FileManager.default.createSymbolicLink(at: linkDir, withDestinationURL: realDir)

        let run = try runCheck(
            decisionsBin,
            manifest: linkDir.appendingPathComponent("release.json"),
            contractDir: RepositoryFixture.repoRoot.appendingPathComponent("contract"),
            cwd: tempRoot
        )
        #expect(run.status == 0, "\(run.combinedOutput)")
        #expect(run.stdout.contains("\"status\":\"admitted\""))
    }

    @Test("@task-066a decisions check refuses symlinked release.json manifest")
    func decisionsCheckRefusesSymlinkedManifestFile() throws {
        let decisionsBin = try RepositoryFixture.decisionsBinaryPath()
        let tempRoot = try makeTempDir(prefix: "066a-symlink-manifest")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let targetDir = tempRoot.appendingPathComponent("target", isDirectory: true)
        let target = try PublishedContractFixtureBuilder.writeReleaseFixture(in: targetDir)
        let linkURL = tempRoot.appendingPathComponent("release.json")
        try FileManager.default.createSymbolicLink(
            at: linkURL, withDestinationURL: target.manifestURL)

        let run = try runCheck(
            decisionsBin,
            manifest: linkURL,
            contractDir: RepositoryFixture.repoRoot.appendingPathComponent("contract"),
            cwd: tempRoot
        )
        #expect(run.status == 1)
        #expect(run.stderr.contains("regular non-symlink"))
    }

    @Test("@task-066a decisions check refuses float values in integer manifest fields")
    func decisionsCheckRefusesFloatIntegerField() throws {
        let decisionsBin = try RepositoryFixture.decisionsBinaryPath()
        let tempRoot = try makeTempDir(prefix: "066a-float-int")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let fixture = try PublishedContractFixtureBuilder.writeReleaseFixture(in: tempRoot)
        let raw = try String(contentsOf: fixture.manifestURL, encoding: .utf8)
        try raw.replacingOccurrences(of: "\"sequence\":1", with: "\"sequence\":1.5")
            .write(to: fixture.manifestURL, atomically: true, encoding: .utf8)
        let run = try runCheck(
            decisionsBin,
            manifest: fixture.manifestURL,
            contractDir: RepositoryFixture.repoRoot.appendingPathComponent("contract"),
            cwd: tempRoot
        )
        #expect(run.status == 1)
        #expect(run.stderr.contains("sequence"))
    }

    @Test("@task-066a decisions check refuses explicit null for optional string fields")
    func decisionsCheckRefusesExplicitNullOptionalField() throws {
        let decisionsBin = try RepositoryFixture.decisionsBinaryPath()
        let tempRoot = try makeTempDir(prefix: "066a-null-opt")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let fixture = try PublishedContractFixtureBuilder.writeReleaseFixture(in: tempRoot)
        let raw = try String(contentsOf: fixture.manifestURL, encoding: .utf8)
        try raw.replacingOccurrences(of: "\"schema\":1", with: "\"key_id\":null,\"schema\":1")
            .write(to: fixture.manifestURL, atomically: true, encoding: .utf8)
        let run = try runCheck(
            decisionsBin,
            manifest: fixture.manifestURL,
            contractDir: RepositoryFixture.repoRoot.appendingPathComponent("contract"),
            cwd: tempRoot
        )
        #expect(run.status == 1)
        #expect(run.stderr.contains("key_id"))
    }

    @Test("@task-066a decisions check refuses non-string DEC-02 category_head")
    func decisionsCheckRefusesNonStringDec02CategoryHead() throws {
        let decisionsBin = try RepositoryFixture.decisionsBinaryPath()
        let tempRoot = try makeTempDir(prefix: "066a-dec02-bool")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let fixture = try PublishedContractFixtureBuilder.writeReleaseFixture(in: tempRoot)
        let basalPayload =
            "{\"prompt\":2,\"architecture\":\"qwen35\",\"category_head\":true,"
            + "\"readout\":{\"kind\":\"code logits\",\"codes\":255,"
            + "\"prefill\":\"{\\\"answer\\\": \\\"\"}}"
        try basalPayload.write(
            to: tempRoot.appendingPathComponent("ios/basal.json"),
            atomically: true,
            encoding: .utf8
        )
        let run = try runCheck(
            decisionsBin,
            manifest: fixture.manifestURL,
            contractDir: RepositoryFixture.repoRoot.appendingPathComponent("contract"),
            cwd: tempRoot
        )
        #expect(run.status == 1)
        #expect(run.stderr.contains("categoryHeadForbidden"))
    }

    @Test("@task-066a decisions check refuses boolean calibration temperature")
    func decisionsCheckRefusesBooleanCalibrationTemperature() throws {
        let decisionsBin = try RepositoryFixture.decisionsBinaryPath()
        let tempRoot = try makeTempDir(prefix: "066a-cal-bool")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let fixture = try PublishedContractFixtureBuilder.writeReleaseFixture(in: tempRoot)
        try "{\"prompt\":2,\"temperature_per_prim\":{\"choice\":true}}".write(
            to: tempRoot.appendingPathComponent("ios/CALIBRATION.json"),
            atomically: true,
            encoding: .utf8
        )
        let run = try runCheck(
            decisionsBin,
            manifest: fixture.manifestURL,
            contractDir: RepositoryFixture.repoRoot.appendingPathComponent("contract"),
            cwd: tempRoot
        )
        #expect(run.status == 1)
        #expect(run.stderr.contains("invalidCalibrationFormat"))
    }

    @Test("@task-066a decisions check refuses malformed option_code_tokens without vocab fallback")
    func decisionsCheckRefusesMalformedOptionCodeTokensWithoutFallback() throws {
        let decisionsBin = try RepositoryFixture.decisionsBinaryPath()
        let tempRoot = try makeTempDir(prefix: "066a-tok-malformed")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let fixture = try PublishedContractFixtureBuilder.writeReleaseFixture(in: tempRoot)
        let badTokenizer =
            "{\"option_code_tokens\":{\"A\":[true],\"B\":[2],\"C\":[3],\"D\":[4],\"E\":[5]},"
            + "\"model\":{\"vocab\":{\"A\":1,\"B\":2,\"C\":3,\"D\":4,\"E\":5}}}"
        try badTokenizer.write(
            to: tempRoot.appendingPathComponent("ios/tokenizer.json"),
            atomically: true,
            encoding: .utf8
        )
        let run = try runCheck(
            decisionsBin,
            manifest: fixture.manifestURL,
            contractDir: RepositoryFixture.repoRoot.appendingPathComponent("contract"),
            cwd: tempRoot
        )
        #expect(run.status == 1)
        #expect(run.stderr.contains("optionCodeNotSingleToken"))
    }

    @Test("@task-066a ContractPackageLoader fails closed on malformed non-null envelope value")
    func contractLoaderFailsClosedOnMalformedEnvelopeValue() throws {
        let decisionsBin = try RepositoryFixture.decisionsBinaryPath()
        let tempRoot = try makeTempDir(prefix: "066a-bad-yaml-int")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let contractCopy = try copyContractDir(
            to: tempRoot,
            replacing: "      n_ctx:\n        value: 1024\n",
            with: "      n_ctx:\n        value: 1024px\n"
        )
        let fixture = try PublishedContractFixtureBuilder.writeReleaseFixture(
            in: tempRoot.appendingPathComponent("release", isDirectory: true)
        )
        let run = try RepositoryFixture.run(
            decisionsBin,
            arguments: [
                "check", "--manifest", fixture.manifestURL.path,
                "--contract-dir", contractCopy.path, "--manifest-only",
            ],
            in: tempRoot
        )
        #expect(run.status == 2)
        #expect(run.stderr.contains("CONTRACT-INVALID"))
    }

    @Test("@task-066a ContractPackageLoader parses block-sequence devices without envelope drift")
    func contractLoaderParsesBlockSequenceDevices() throws {
        let decisionsBin = try RepositoryFixture.decisionsBinaryPath()
        let tempRoot = try makeTempDir(prefix: "066a-block-seq")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let contractCopy = try copyContractDir(
            to: tempRoot,
            replacing: "        devices: [metal]",
            with: "        devices:\n          - metal"
        )
        let macDir = tempRoot.appendingPathComponent("mac-release", isDirectory: true)
        let fixture = try PublishedContractFixtureBuilder.writeReleaseFixture(in: macDir) {
            $0.profile = .macosDecision
            $0.fusedAdapterSHA256 = PureSHA256.hashUTF8("mac-fused-adapter-fixture")
            $0.modelContent = "synthetic-macos-gguf-payload"
        }
        let run = try RepositoryFixture.run(
            decisionsBin,
            arguments: [
                "check", "--manifest", fixture.manifestURL.path,
                "--contract-dir", contractCopy.path, "--manifest-only",
            ],
            in: tempRoot
        )
        #expect(run.status == 0, "\(run.combinedOutput)")
        #expect(run.stdout.contains("\"status\":\"admitted\""))
    }

    @Test("@task-066a ContractPackageLoader surfaces ios gpu_offload so PERF-08 refuses it")
    func contractLoaderRefusesIOSGPUOffload() throws {
        let decisionsBin = try RepositoryFixture.decisionsBinaryPath()
        let tempRoot = try makeTempDir(prefix: "066a-ios-gpu")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let injectedGPU =
            "      metal: forbidden\n"
            + "      gpu_offload:\n"
            + "        devices: [metal]\n"
            + "        n_gpu_layers: -1\n"
            + "        split_mode: none\n"
            + "        main_gpu: 0\n"
            + "        offload_kqv: true\n"
            + "        op_offload: true\n"
        let contractCopy = try copyContractDir(
            to: tempRoot,
            replacing: "      metal: forbidden\n",
            with: injectedGPU
        )
        let iosDir = tempRoot.appendingPathComponent("ios-release", isDirectory: true)
        let fixture = try PublishedContractFixtureBuilder.writeReleaseFixture(in: iosDir)
        let run = try RepositoryFixture.run(
            decisionsBin,
            arguments: [
                "check", "--manifest", fixture.manifestURL.path,
                "--contract-dir", contractCopy.path, "--manifest-only",
            ],
            in: tempRoot
        )
        #expect(run.status == 1)
        #expect(run.stderr.contains("envelope.metal"))
    }
}

extension PublishedContractCLIEdgeTests {
    private func makeTempDir(prefix: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func copyContractDir(
        to parent: URL,
        replacing target: String,
        with replacement: String
    ) throws -> URL {
        let copy = parent.appendingPathComponent("contract", isDirectory: true)
        try FileManager.default.copyItem(
            at: RepositoryFixture.repoRoot.appendingPathComponent("contract"),
            to: copy
        )
        let profilesURL = copy.appendingPathComponent("profiles.yaml")
        let orig = try String(contentsOf: profilesURL, encoding: .utf8)
        let updated = orig.replacingOccurrences(of: target, with: replacement)
        try #require(updated != orig)
        try updated.write(to: profilesURL, atomically: true, encoding: .utf8)
        return copy
    }

    private func runCheck(
        _ decisionsBin: String,
        manifest: URL,
        contractDir: URL,
        cwd: URL
    ) throws -> CommandResult {
        try RepositoryFixture.run(
            decisionsBin,
            arguments: [
                "check", "--manifest", manifest.path, "--contract-dir", contractDir.path,
            ],
            in: cwd
        )
    }
}
