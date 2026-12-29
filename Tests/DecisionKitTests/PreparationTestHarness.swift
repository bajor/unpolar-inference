import BasalRuntime
import DecisionContract
import Foundation
import ModelAdmission
import ModelPreparation
import Testing

import struct CryptoKit.SHA256

final class StubSelfCheckRunner: PreparationSelfCheckRunner, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private let failure: ModelPreparationError?

    init(failure: ModelPreparationError? = nil) {
        self.failure = failure
    }

    var invocationCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    func runSelfCheck(
        releaseDirectory: URL,
        profile: ProfileArtifactManifest,
        blobs: [BlobEntry],
        settings: RuntimeSettings,
        deadline: MonotonicDeadline?
    ) throws(ModelPreparationError) -> PreparationSelfCheckOutcome {
        lock.lock()
        count += 1
        lock.unlock()
        if let failure {
            throw failure
        }
        return PreparationSelfCheckOutcome(
            validatedOptionCodeCount: Format2OptionCodes.maxOptions,
            fixtureAnswer: .choice(
                selectedKey: "No",
                probabilities: [("Yes", 0.08), ("No", 0.92)],
                confidence: 0.92
            ),
            calibratedProbabilities: [0.08, 0.92]
        )
    }
}

struct PreparedFixtureBundle {
    let releaseDir: URL
    let manifest: ReleaseArtifactManifest
    let spec: ProfileContractSpec
    let runtimeSettings: RuntimeSettings
    let expectedConstants: PreparationConstants
}

enum PreparationTestHarness {
    static func withTempDirectory(_ prefix: String, _ body: (URL) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("unpolar-070-\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer {
            makeWritableRecursively(dir)
            try? FileManager.default.removeItem(at: dir)
        }
        try body(dir)
    }

    static func makeSampleConstants() throws -> PreparationConstants {
        try PreparationConstants(
            artifactDigest: PureSHA256.hashUTF8("sample-artifact-tuple"),
            artifactValidationVersion: ArtifactValidation.version,
            runtimeBinaryDigest: try #require(ProfileContractSpec.pinnedIOSArm64BinarySHA256),
            tokenizerDigest: PureSHA256.hashUTF8("sample-tokenizer"),
            nUbatch: 64
        )
    }

    static func mutateSingleField(
        _ field: PreparationStampField,
        from base: PreparationConstants
    ) throws -> PreparationStamp {
        try PreparationStamp(
            artifactDigest: field == .artifactDigest
                ? PureSHA256.hashUTF8("alt-artifact-digest")
                : base.artifactDigest,
            artifactValidationVersion: field == .artifactValidationVersion
                ? base.artifactValidationVersion + 1
                : base.artifactValidationVersion,
            runtimeBinaryDigest: field == .runtimeBinaryDigest
                ? PureSHA256.hashUTF8("alt-runtime-digest")
                : base.runtimeBinaryDigest,
            tokenizerDigest: field == .tokenizerDigest
                ? PureSHA256.hashUTF8("alt-tokenizer-digest")
                : base.tokenizerDigest,
            nUbatch: field == .nUbatch ? base.nUbatch * 2 : base.nUbatch
        )
    }

    static func makeReadOnlySibling(in root: URL) throws -> URL {
        let siblingDir = root.appendingPathComponent("unrelated-sibling", isDirectory: true)
        try FileManager.default.createDirectory(at: siblingDir, withIntermediateDirectories: true)
        try Data("sentinel".utf8).write(to: siblingDir.appendingPathComponent("keep.txt"))
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o555],
            ofItemAtPath: siblingDir.path
        )
        return siblingDir
    }

    static func writeFixtureBundle(
        in parentDir: URL,
        readOnly: Bool,
        tamperModelBytes: Bool = false,
        omitOptionCodeA: Bool = false
    ) throws -> PreparedFixtureBundle {
        let releaseDir = parentDir.appendingPathComponent("bundled-model", isDirectory: true)
        let iosDir = releaseDir.appendingPathComponent("ios", isDirectory: true)
        try FileManager.default.createDirectory(at: iosDir, withIntermediateDirectories: true)

        let files = makeSyntheticFixtureFiles(omitOptionCodeA: omitOptionCodeA)
        let blobs = try writeFilesAndComputeBlobs(files, under: releaseDir)
        if tamperModelBytes {
            try Data("tampered-fixture-weights-payload!!".utf8).write(
                to: releaseDir.appendingPathComponent("ios/model.gguf")
            )
        }

        let spec = makeQualifiedSpec(for: .iosDecision, nCtx: 1_024, nUbatch: 64)
        let settings = try RuntimeSettings.build(
            for: .iosDecision,
            slice: .iosArm64,
            envelope: spec.envelope
        )
        let draft = makeIOSProfile(tupleSHA: PureSHA256.hashUTF8("placeholder"), spec: spec)
        let tupleSHA = draft.computeTupleSHA256(referencedBlobs: blobs)
        let manifest = ReleaseArtifactManifest(
            releaseKind: .bundledDefault,
            releaseID: "r1-070-fixture-1",
            sequence: 1,
            audience: "public",
            streamID: "r1-default",
            blobs: blobs,
            profiles: [makeIOSProfile(tupleSHA: tupleSHA, spec: spec)]
        )
        let expected = try PreparationConstants(
            artifactDigest: tupleSHA,
            artifactValidationVersion: ArtifactValidation.version,
            runtimeBinaryDigest: settings.expectedBinarySHA256,
            tokenizerDigest: blobs[1].sha256,
            nUbatch: settings.nUbatch
        )
        if readOnly {
            try lockBundleReadOnly(releaseDir: releaseDir, iosDir: iosDir, files: files)
        }
        return PreparedFixtureBundle(
            releaseDir: releaseDir,
            manifest: manifest,
            spec: spec,
            runtimeSettings: settings,
            expectedConstants: expected
        )
    }

    static func snapshotPaths(
        under root: URL,
        excludingDirectory excluded: URL
    ) throws -> [String: Data] {
        let resolvedRoot = root.standardizedFileURL.path
        let excludedPath = excluded.standardizedFileURL.path
        guard
            let enumerator = FileManager.default.enumerator(
                at: root,
                includingPropertiesForKeys: [.isRegularFileKey]
            )
        else { return [:] }

        var snapshot: [String: Data] = [:]
        for case let url as URL in enumerator {
            let stdPath = url.standardizedFileURL.path
            if stdPath == excludedPath || stdPath.hasPrefix(excludedPath + "/") {
                enumerator.skipDescendants()
                continue
            }
            let values = try url.resourceValues(forKeys: [.isRegularFileKey])
            if values.isRegularFile == true {
                let rel = String(stdPath.dropFirst(resolvedRoot.count))
                snapshot[rel] = try Data(contentsOf: url)
            }
        }
        return snapshot
    }

    static func makeWritableRecursively(_ dir: URL) {
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
        guard
            let enumerator = FileManager.default.enumerator(
                at: dir,
                includingPropertiesForKeys: nil
            )
        else { return }
        for case let item as URL in enumerator {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o755],
                ofItemAtPath: item.path
            )
        }
    }
}

extension PreparationTestHarness {
    private struct LivePicoBlobs {
        let ggufName: String
        let calName: String
        let provenanceName: String
        let blobs: [BlobEntry]
    }

    static func makeQualifiedSpec(
        for profile: ModelProfileKind,
        nCtx: Int,
        nUbatch: Int
    ) -> ProfileContractSpec {
        let base = ProfileContractSpec.defaultR1Spec(for: profile)
        let envelope = RuntimeEnvelope(
            runtime: base.envelope.runtime,
            runtimeVersion: base.envelope.runtimeVersion,
            buildBinarySHA256: base.envelope.buildBinarySHA256,
            backend: base.envelope.backend,
            metal: base.envelope.metal,
            gpuOffload: base.envelope.gpuOffload,
            loadMode: base.envelope.loadMode,
            useExtraBufts: base.envelope.useExtraBufts,
            kvUnified: base.envelope.kvUnified,
            flashAttnType: base.envelope.flashAttnType,
            lazyMode: base.envelope.lazyMode,
            sequencesPerDecode: base.envelope.sequencesPerDecode,
            nRsSeq: base.envelope.nRsSeq,
            nSeqMax: 2,
            nCtx: nCtx,
            nBatch: 512,
            nUbatch: nUbatch,
            nOutputsMax: 2,
            nThreads: 4,
            stateReuse: .sequenceCopy
        )
        return ProfileContractSpec(
            profile: profile,
            contractVersion: base.contractVersion,
            engineLoadIncrementBytes: nil,
            inputContract: base.inputContract,
            envelope: envelope
        )
    }

    static func makeLivePicoFixture(picoDir: URL) throws -> PreparedFixtureBundle {
        let hashed = try hashLivePicoBlobs(in: picoDir)
        let spec = makeQualifiedSpec(for: .macosDecision, nCtx: 2_048, nUbatch: 128)
        let settings = try RuntimeSettings.build(
            for: .macosDecision,
            slice: .macosArm64,
            envelope: spec.envelope
        )
        let draft = makeMacProfile(
            hashed: hashed,
            tupleSHA: PureSHA256.hashUTF8("placeholder"),
            spec: spec
        )
        let referencedBlobs = Array(hashed.blobs.prefix(6))
        let tupleSHA = draft.computeTupleSHA256(referencedBlobs: referencedBlobs)
        let profile = makeMacProfile(hashed: hashed, tupleSHA: tupleSHA, spec: spec)
        let manifest = ReleaseArtifactManifest(
            releaseKind: .bundledDefault,
            releaseID: "live-pico-070-check",
            sequence: 1,
            audience: "public",
            streamID: "r1-default",
            blobs: hashed.blobs,
            profiles: [profile]
        )
        let expected = try PreparationConstants(
            artifactDigest: tupleSHA,
            artifactValidationVersion: ArtifactValidation.version,
            runtimeBinaryDigest: settings.expectedBinarySHA256,
            tokenizerDigest: hashed.blobs[1].sha256,
            nUbatch: settings.nUbatch
        )
        return PreparedFixtureBundle(
            releaseDir: picoDir,
            manifest: manifest,
            spec: spec,
            runtimeSettings: settings,
            expectedConstants: expected
        )
    }

    private static func hashLivePicoBlobs(in picoDir: URL) throws -> LivePicoBlobs {
        let ggufName = try #require(
            try FileManager.default.contentsOfDirectory(atPath: picoDir.path)
                .filter { $0.hasSuffix(".gguf") }
                .sorted()
                .first
        )
        let calName =
            FileManager.default.fileExists(
                atPath: picoDir.appendingPathComponent("CALIBRATION.gguf.json").path
            ) ? "CALIBRATION.gguf.json" : "CALIBRATION.json"
        let provenanceName =
            FileManager.default.fileExists(
                atPath: picoDir.appendingPathComponent("LICENSE").path
            ) ? "LICENSE" : "config.json"
        let primaryNames = [
            ggufName, "tokenizer.json", "basal.json", "chat_template.jinja", calName,
            provenanceName,
        ]
        let allEntries = try FileManager.default.contentsOfDirectory(atPath: picoDir.path).sorted()
        let extraNames = allEntries.filter { !primaryNames.contains($0) && !$0.hasPrefix(".") }
        let blobs = try (primaryNames + extraNames).map { name -> BlobEntry in
            let url = picoDir.appendingPathComponent(name)
            let size = try #require(try url.resourceValues(forKeys: [.fileSizeKey]).fileSize)
            return BlobEntry(path: name, bytes: UInt64(size), sha256: try streamSHA256(of: url))
        }
        return LivePicoBlobs(
            ggufName: ggufName,
            calName: calName,
            provenanceName: provenanceName,
            blobs: blobs
        )
    }

    private static func makeSyntheticFixtureFiles(
        omitOptionCodeA: Bool = false
    ) -> [(String, Data)] {
        let basalText =
            #"{"prompt":2,"architecture":"qwen35","readout":"#
            + #"{"kind":"code logits","codes":255,"prefill":"{\"answer\": \""}}"#
        let calText = #"{"prompt":2,"temperature_per_prim":{"choice":1.1,"noul":1.9,"score":1.4}}"#
        return [
            ("ios/model.gguf", Data("synthetic-fixture-weights-payload".utf8)),
            (
                "ios/tokenizer.json",
                makeMinimalQwen35TokenizerJSON(omitOptionCodeA: omitOptionCodeA)
            ),
            ("ios/basal.json", Data(basalText.utf8)),
            (
                "ios/chat_template.jinja",
                Data("<|im_start|>system\n{{content}}<|im_end|>\n<think>\n\n</think>\n\n".utf8)
            ),
            ("ios/CALIBRATION.json", Data(calText.utf8)),
            ("ios/provenance.json", Data(#"{"schema":1}"#.utf8)),
        ]
    }

    private static func writeFilesAndComputeBlobs(
        _ files: [(String, Data)],
        under releaseDir: URL
    ) throws -> [BlobEntry] {
        var blobs: [BlobEntry] = []
        for (rel, data) in files {
            try data.write(to: releaseDir.appendingPathComponent(rel))
            blobs.append(
                BlobEntry(
                    path: rel,
                    bytes: UInt64(data.count),
                    sha256: PureSHA256.hash(Array(data))
                )
            )
        }
        return blobs
    }

    private static func lockBundleReadOnly(
        releaseDir: URL,
        iosDir: URL,
        files: [(String, Data)]
    ) throws {
        for (rel, _) in files {
            let path = releaseDir.appendingPathComponent(rel).path
            try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: path)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: iosDir.path)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o555],
            ofItemAtPath: releaseDir.path
        )
    }

    private static func streamSHA256(of url: URL) throws -> SHA256Digest {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 64 * 1024), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return try #require(SHA256Digest.fromBytes(hasher.finalize()))
    }

    private static func makeIOSProfile(
        tupleSHA: SHA256Digest,
        spec: ProfileContractSpec
    ) -> ProfileArtifactManifest {
        ProfileArtifactManifest(
            profile: ModelProfileKind.iosDecision.rawValue,
            format: "gguf",
            runtime: "llama.cpp",
            derivation: .trim,
            ledgerLoadIncrement: spec.engineLoadIncrementBytes
                ?? ProfileContractSpec.iosQualifiedLoadIncrementBytes,
            tupleSHA256: tupleSHA,
            modelPath: "ios/model.gguf",
            tokenizerPath: "ios/tokenizer.json",
            basalJSONPath: "ios/basal.json",
            chatTemplatePath: "ios/chat_template.jinja",
            calibrationPath: "ios/CALIBRATION.json",
            provenancePath: "ios/provenance.json",
            basalBaseSHA256: BasalBaseRegister.defaultR1.entries[0].sha256,
            inputContractSHA256: spec.expectedInputContractSHA256,
            runtimeEnvelopeSHA256: spec.expectedRuntimeEnvelopeSHA256,
            minAppVersion: "1.0.0",
            minOSVersions: MinOSVersions(ios: "26.0", ipados: "26.0"),
            derivedFrom: ModelArtifactFixture.macParentTupleSHA256,
            derivationRecipeSHA256: ModelArtifactFixture.recipeSHA256,
            derivationRecordSHA256: ModelArtifactFixture.derivationRecordSHA256
        )
    }

    private static func makeMacProfile(
        hashed: LivePicoBlobs,
        tupleSHA: SHA256Digest,
        spec: ProfileContractSpec
    ) -> ProfileArtifactManifest {
        ProfileArtifactManifest(
            profile: ModelProfileKind.macosDecision.rawValue,
            format: "gguf",
            runtime: "llama.cpp",
            derivation: .none,
            ledgerLoadIncrement: spec.engineLoadIncrementBytes
                ?? ProfileContractSpec.macosQualifiedLoadIncrementBytes,
            tupleSHA256: tupleSHA,
            modelPath: hashed.ggufName,
            tokenizerPath: "tokenizer.json",
            basalJSONPath: "basal.json",
            chatTemplatePath: "chat_template.jinja",
            calibrationPath: hashed.calName,
            provenancePath: hashed.provenanceName,
            basalBaseSHA256: hashed.blobs[0].sha256,
            inputContractSHA256: spec.expectedInputContractSHA256,
            runtimeEnvelopeSHA256: spec.expectedRuntimeEnvelopeSHA256,
            minAppVersion: "1.0.0",
            minOSVersions: MinOSVersions(macos: "26.0")
        )
    }

    private static func makeMinimalQwen35TokenizerJSON(omitOptionCodeA: Bool = false) -> Data {
        var byteTable: [Int] = []
        for byte in 33...126 { byteTable.append(byte) }
        for byte in 161...172 { byteTable.append(byte) }
        for byte in 174...255 { byteTable.append(byte) }
        var extra = 0
        var vocabEntries: [String] = []
        vocabEntries.reserveCapacity(256)
        for byte in 0..<256 {
            let scalarVal: Int
            if byteTable.contains(byte) {
                scalarVal = byte
            } else {
                scalarVal = 256 + extra
                extra += 1
            }
            if omitOptionCodeA && byte == 65 { continue }
            let symbol = String(UnicodeScalar(scalarVal)!)
            vocabEntries.append("\"\(escapeJSON(symbol))\":\(byte)")
        }
        let splitRegex =
            #"(?i:'s|'t|'re|'ve|'m|'ll|'d)|[^\r\n\p{L}\p{N}]?\p{L}+|\p{N}|"#
            + #" ?[^\s\p{L}\p{N}]+[\r\n]*|\s*[\r\n]+|\s+(?!\S)|\s+"#
        let json =
            #"{"version":"1.0","truncation":null,"padding":null,"#
            + #""added_tokens":["#
            + #"{"id":256,"content":"<|im_start|>","special":true},"#
            + #"{"id":257,"content":"<|im_end|>","special":true}],"#
            + #""normalizer":{"type":"NFC"},"#
            + #""pre_tokenizer":{"type":"Sequence","pretokenizers":["#
            + #"{"type":"Split","pattern":{"Regex":"\#(escapeJSON(splitRegex))"},"#
            + #""behavior":"Isolated","invert":false},"#
            + #"{"type":"ByteLevel","add_prefix_space":false,"trim_offsets":true,"use_regex":false}]},"#
            + #""model":{"type":"BPE","byte_fallback":false,"ignore_merges":false,"#
            + #""vocab":{"# + vocabEntries.joined(separator: ",") + #"},"merges":[]}}"#
        return Data(json.utf8)
    }

    private static func escapeJSON(_ text: String) -> String {
        text.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }
}
