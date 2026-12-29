import DecisionContract
import Foundation
import ModelAdmission
import Testing

@Suite("B-09 ArtifactMetadataReader large tokenizer and streaming GGUF checks", .tags(.task066a))
struct ArtifactMetadataReaderRegressionTests {
    @Test("@task-066a B-09 decisions check admits release with >16 MiB tokenizer.json")
    func admitsReleaseWithLargeTokenizerJSON() throws {
        let decisionsBin = try RepositoryFixture.decisionsBinaryPath()
        let tempRoot = try makeTempDir(prefix: "b09-large-tokenizer")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let releaseDir = tempRoot.appendingPathComponent("release", isDirectory: true)
        let padding = String(repeating: " ", count: 17 * 1024 * 1024)
        let largeTokenizer =
            "{\"model\":{\"vocab\":{\"A\":31928,\"B\":31936,\"C\":31935,"
            + "\"D\":31934,\"E\":31952}},\"padding\":\"\(padding)\"}\n"
        let manifestURL = try writeCustomRelease(
            in: releaseDir,
            profile: .macosDecision,
            modelData: makeSyntheticGGUF(architecture: "qwen35", prefixArrayCount: 4),
            tokenizerData: Data(largeTokenizer.utf8),
            includeBasalArchitecture: true
        )

        let run = try runDecisionsCheck(decisionsBin, manifest: manifestURL, cwd: tempRoot)
        #expect(run.status == 0, "\(run.combinedOutput)")
        #expect(run.stdout.contains("\"status\":\"admitted\""))
    }

    @Test(
        "@task-066a B-09 GGUFHeaderReader streams past >256 KiB and >65536-entry arrays"
    )
    func streamsPastLargeGGUFArraysToReadArchitecture() throws {
        let decisionsBin = try RepositoryFixture.decisionsBinaryPath()
        let tempRoot = try makeTempDir(prefix: "b09-large-gguf-ok")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let releaseDir = tempRoot.appendingPathComponent("release", isDirectory: true)
        let ggufData = makeSyntheticGGUF(architecture: "qwen35", prefixArrayCount: 70_000)
        try #require(ggufData.count > 1_024 * 1024)
        let manifestURL = try writeCustomRelease(
            in: releaseDir,
            profile: .macosDecision,
            modelData: ggufData,
            tokenizerData: Data(defaultTokenizerJSON.utf8),
            includeBasalArchitecture: false
        )

        let run = try runDecisionsCheck(decisionsBin, manifest: manifestURL, cwd: tempRoot)
        #expect(run.status == 0, "\(run.combinedOutput)")
        #expect(run.stdout.contains("\"status\":\"admitted\""))
    }

    @Test(
        "@task-066a B-09 GGUFHeaderReader surfaces unsupported architecture after large array"
    )
    func surfacesUnsupportedGGUFArchitectureAfterLargeArray() throws {
        let decisionsBin = try RepositoryFixture.decisionsBinaryPath()
        let tempRoot = try makeTempDir(prefix: "b09-large-gguf-bad")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let releaseDir = tempRoot.appendingPathComponent("release", isDirectory: true)
        let ggufData = makeSyntheticGGUF(architecture: "llama", prefixArrayCount: 70_000)
        let manifestURL = try writeCustomRelease(
            in: releaseDir,
            profile: .macosDecision,
            modelData: ggufData,
            tokenizerData: Data(defaultTokenizerJSON.utf8),
            includeBasalArchitecture: false
        )

        let run = try runDecisionsCheck(decisionsBin, manifest: manifestURL, cwd: tempRoot)
        #expect(run.status == 1, "\(run.combinedOutput)")
        #expect(run.stderr.contains("llama"))
    }
}

extension ArtifactMetadataReaderRegressionTests {
    private var defaultTokenizerJSON: String {
        "{\"model\":{\"vocab\":{\"A\":31928,\"B\":31936,\"C\":31935,"
            + "\"D\":31934,\"E\":31952}}}\n"
    }

    private func makeTempDir(prefix: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func runDecisionsCheck(
        _ decisionsBin: String,
        manifest: URL,
        cwd: URL
    ) throws -> CommandResult {
        let contractDir = RepositoryFixture.repoRoot.appendingPathComponent("contract")
        return try RepositoryFixture.run(
            decisionsBin,
            arguments: [
                "check", "--manifest", manifest.path, "--contract-dir", contractDir.path,
                "--manifest-only",
            ],
            in: cwd
        )
    }

    private func makeSyntheticGGUF(architecture: String, prefixArrayCount: Int) -> Data {
        var data = Data([0x47, 0x47, 0x55, 0x46])
        appendUInt32(&data, 3)
        appendUInt64(&data, 0)
        appendUInt64(&data, 3)

        // KV 0: large string array (>256 KiB and >65,536 elements when count == 70,000)
        appendGGUFString(&data, "tokenizer.ggml.tokens")
        appendUInt32(&data, 9)
        appendUInt32(&data, 8)
        appendUInt64(&data, UInt64(prefixArrayCount))
        let piece = Data("tok_piece_01".utf8)
        for _ in 0..<prefixArrayCount {
            appendUInt64(&data, UInt64(piece.count))
            data.append(piece)
        }

        // KV 1: large scalar float32 array to verify O(1) scalar array skipping
        appendGGUFString(&data, "tokenizer.ggml.scores")
        appendUInt32(&data, 9)
        appendUInt32(&data, 6)
        appendUInt64(&data, UInt64(prefixArrayCount))
        data.append(Data(count: prefixArrayCount * 4))

        // KV 2: general.architecture after both large arrays
        appendGGUFString(&data, "general.architecture")
        appendUInt32(&data, 8)
        appendGGUFString(&data, architecture)
        return data
    }

    private func appendUInt32(_ data: inout Data, _ value: UInt32) {
        var little = value.littleEndian
        withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
    }

    private func appendUInt64(_ data: inout Data, _ value: UInt64) {
        var little = value.littleEndian
        withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
    }

    private func appendGGUFString(_ data: inout Data, _ text: String) {
        let utf8 = Data(text.utf8)
        appendUInt64(&data, UInt64(utf8.count))
        data.append(utf8)
    }

    private func writeCustomRelease(
        in directory: URL,
        profile: ModelProfileKind,
        modelData: Data,
        tokenizerData: Data,
        includeBasalArchitecture: Bool
    ) throws -> URL {
        let blobs = try writeReleaseBlobs(
            in: directory,
            prefix: profile == .iosDecision ? "ios" : "macos",
            modelData: modelData,
            tokenizerData: tokenizerData,
            includeBasalArchitecture: includeBasalArchitecture
        )
        let manifest = buildProfileManifest(profile: profile, blobs: blobs)
        let manifestURL = directory.appendingPathComponent("release.json")
        let payload = renderReleaseJSON(profile: manifest, blobs: blobs)
        try payload.write(to: manifestURL, atomically: true, encoding: .utf8)
        return manifestURL
    }

    private func writeReleaseBlobs(
        in directory: URL,
        prefix: String,
        modelData: Data,
        tokenizerData: Data,
        includeBasalArchitecture: Bool
    ) throws -> [BlobEntry] {
        let archField = includeBasalArchitecture ? "\"architecture\":\"qwen35\"," : ""
        let basalJSON =
            "{\"prompt\":2,\(archField)"
            + "\"readout\":{\"kind\":\"code logits\",\"codes\":255,"
            + "\"prefill\":\"{\\\"answer\\\": \\\"\"}}" + "\n"
        let calJSON =
            "{\"prompt\":2,\"temperature_per_prim\":{\"choice\":1.1,\"noul\":1.9,\"score\":1.4},"
            + "\"temperature_per_bucket\":{\"choice\":{\"2-10\":1.1}}}\n"
        let provJSON = "{\"schema\":1,\"kind\":\"release-record\"}\n"
        let files: [(String, Data)] = [
            ("\(prefix)/model.gguf", modelData),
            ("\(prefix)/tokenizer.json", tokenizerData),
            ("\(prefix)/basal.json", Data(basalJSON.utf8)),
            ("\(prefix)/chat_template.jinja", Data("{{ state }}{{ question }}\n".utf8)),
            ("\(prefix)/CALIBRATION.json", Data(calJSON.utf8)),
            ("\(prefix)/provenance.json", Data(provJSON.utf8)),
        ]
        return try files.map { relPath, payload in
            let fileURL = directory.appendingPathComponent(relPath)
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try payload.write(to: fileURL)
            let digest = PureSHA256.hash(Array(payload))
            return BlobEntry(path: relPath, bytes: UInt64(payload.count), sha256: digest)
        }
    }

    private func buildProfileManifest(
        profile: ModelProfileKind,
        blobs: [BlobEntry]
    ) -> ProfileArtifactManifest {
        let placeholder = PureSHA256.hashUTF8("placeholder")
        let draft = makeProfileManifest(profile: profile, blobs: blobs, tupleSHA256: placeholder)
        let tuple = draft.computeTupleSHA256(referencedBlobs: blobs)
        return makeProfileManifest(profile: profile, blobs: blobs, tupleSHA256: tuple)
    }

    private func makeProfileManifest(
        profile: ModelProfileKind,
        blobs: [BlobEntry],
        tupleSHA256: SHA256Digest
    ) -> ProfileArtifactManifest {
        let spec = ProfileContractSpec.defaultR1Spec(for: profile)
        let minOS =
            profile == .iosDecision
            ? MinOSVersions(ios: "26.0", ipados: "26.0")
            : MinOSVersions(macos: "26.0")
        return ProfileArtifactManifest(
            profile: profile.rawValue,
            format: "gguf",
            runtime: "llama.cpp",
            derivation: .none,
            ledgerLoadIncrement: spec.engineLoadIncrementBytes
                ?? ProfileContractSpec.iosQualifiedLoadIncrementBytes,
            tupleSHA256: tupleSHA256,
            modelPath: blobs[0].path,
            tokenizerPath: blobs[1].path,
            basalJSONPath: blobs[2].path,
            chatTemplatePath: blobs[3].path,
            calibrationPath: blobs[4].path,
            provenancePath: blobs[5].path,
            basalBaseSHA256: BasalBaseRegister.defaultR1.entries[0].sha256,
            fusedAdapterSHA256: PureSHA256.hashUTF8("mac-fused-adapter-fixture"),
            inputContractSHA256: spec.expectedInputContractSHA256,
            runtimeEnvelopeSHA256: spec.expectedRuntimeEnvelopeSHA256,
            minAppVersion: "1.0.0",
            minOSVersions: minOS,
            derivedFrom: nil,
            derivationRecipeSHA256: nil,
            derivationRecordSHA256: nil
        )
    }

    private func renderReleaseJSON(
        profile: ProfileArtifactManifest,
        blobs: [BlobEntry]
    ) -> String {
        let profileDict: [String: CanonicalJSONValue] = [
            "basal_base_sha256": .string(profile.basalBaseSHA256.rawValue),
            "basal_json_path": .string(profile.basalJSONPath),
            "calibration_path": .string(profile.calibrationPath),
            "chat_template_path": .string(profile.chatTemplatePath),
            "derivation": .string(profile.derivation.rawValue),
            "format": .string(profile.format),
            "fused_adapter_sha256": .string(profile.fusedAdapterSHA256?.rawValue ?? ""),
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
        let release = CanonicalJSONValue.object([
            "audience": .string("public"),
            "blobs": .array(blobs.map { $0.canonicalJSON() }),
            "kind": .string("release"),
            "profiles": .array([.object(profileDict)]),
            "release_id": .string("b09-fixture-\(profile.profile)-1"),
            "release_kind": .string("bundled-default"),
            "schema": .int(1),
            "sequence": .uint(1),
            "stream_id": .string("r1-default"),
            "trained_filters": .array([]),
        ])
        return release.canonicalString() + "\n"
    }
}
