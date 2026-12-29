import BasalRuntime
import DecisionContract
import Foundation
import ModelAdmission
import ModelPreparation
import Testing

@Suite(
    "068 Tokenizer digest binding across ArtifactValidation, decisions check, and loader",
    .tags(.task068)
)
struct TokenizerBindingContractTests {
    @Test(
        "@task-068 @REQ-MODEL-ATOMIC B3 refuses tuple whose tokenizer bytes mismatch manifest",
        .tags(.reqModelAtomic)
    )
    func refusesTokenizerBytesMismatchingManifestDigest() {
        let spec = ProfileContractSpec.defaultR1Spec(for: .macosDecision)
        let validInput = ModelArtifactFixture.makeBundledInput(targetProfile: .macosDecision) {
            $0.spec = spec
        }
        let profile = validInput.manifest.profiles[0]
        let expectedBlob = validInput.manifest.blobs.first { $0.path == profile.tokenizerPath }!

        let tamperedDigest = PureSHA256.hashUTF8("tampered-tokenizer-bytes")
        var tamperedFiles = validInput.fileDigests
        tamperedFiles[profile.tokenizerPath] = BlobDigestSnapshot(
            bytes: expectedBlob.bytes + 7,
            sha256: tamperedDigest
        )
        let tamperedInput = ArtifactInspectionInput(
            manifest: validInput.manifest,
            targetProfile: .macosDecision,
            fileDigests: tamperedFiles,
            basalMetadata: validInput.basalMetadata
        )

        let result = ArtifactValidation.validate(tamperedInput, against: spec)
        #expect(
            result
                == .refused([
                    .tokenizerDigestMismatch(
                        path: profile.tokenizerPath,
                        expectedSHA256: expectedBlob.sha256,
                        expectedBytes: expectedBlob.bytes,
                        actualSHA256: tamperedDigest,
                        actualBytes: expectedBlob.bytes + 7
                    )
                ])
        )
    }

    #if os(macOS)
        @Test(
            "@task-068 @REQ-MODEL-ATOMIC B5/A1 replaced tokenizer refused identically",
            .tags(.reqModelAtomic)
        )
        func replacedTokenizerAtSamePathRefusedIdenticallyAcrossBothPaths() async throws {
            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("tok01-b5-a1-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }

            let contractDir = RepositoryFixture.repoRoot.appendingPathComponent("contract")
            let fixtureTokURL =
                contractDir
                .appendingPathComponent("tok01-parity/fixture-tokenizer.json")
            let originalTokData = try Data(contentsOf: fixtureTokURL)
            let originalTokSHA = PureSHA256.hash(Array(originalTokData))

            let releaseFiles = try TokenizerTestBundleBuilder.writeRelease(
                in: tempDir,
                tokenizerData: originalTokData
            )
            try verifyValidAndReplacedBundle(
                releaseFiles: releaseFiles,
                tempDir: tempDir,
                contractDir: contractDir,
                originalTokData: originalTokData,
                originalTokSHA: originalTokSHA
            )
            try await verifyBoundLoaderRefusesThenAccepts(
                releaseFiles: releaseFiles,
                originalTokData: originalTokData,
                originalTokSHA: originalTokSHA
            )
        }

        private func verifyValidAndReplacedBundle(
            releaseFiles: WrittenReleaseBundle,
            tempDir: URL,
            contractDir: URL,
            originalTokData: Data,
            originalTokSHA: SHA256Digest
        ) throws {
            let decisionsBin = try RepositoryFixture.decisionsBinaryPath()
            let validRun = try RepositoryFixture.run(
                decisionsBin,
                arguments: [
                    "check", "--manifest", releaseFiles.manifestURL.path,
                    "--contract-dir", contractDir.path,
                ],
                in: RepositoryFixture.repoRoot
            )
            #expect(validRun.status == 0, "\(validRun.combinedOutput)")
            #expect(validRun.stdout.contains("\"tokenizer_sha256\":\"\(originalTokSHA.rawValue)\""))
            try verifyReplacedTokenizerRefusal(
                decisionsBin: decisionsBin,
                releaseFiles: releaseFiles,
                tempDir: tempDir,
                contractDir: contractDir,
                originalTokData: originalTokData
            )
        }

        private func verifyReplacedTokenizerRefusal(
            decisionsBin: String,
            releaseFiles: WrittenReleaseBundle,
            tempDir: URL,
            contractDir: URL,
            originalTokData: Data
        ) throws {
            let tokPath = releaseFiles.profile.tokenizerPath
            let originalTokSHA = try #require(releaseFiles.digests[tokPath]?.sha256)
            var replacementData = originalTokData
            replacementData.append(0x20)
            let replacementSHA = PureSHA256.hash(Array(replacementData))
            try replacementData.write(to: releaseFiles.tokenizerURL)

            let expectedReason = ArtifactRefusalReason.tokenizerDigestMismatch(
                path: tokPath,
                expectedSHA256: originalTokSHA,
                expectedBytes: UInt64(originalTokData.count),
                actualSHA256: replacementSHA,
                actualBytes: UInt64(replacementData.count)
            )
            var mutatedDigests = releaseFiles.digests
            mutatedDigests[tokPath] = BlobDigestSnapshot(
                bytes: UInt64(replacementData.count),
                sha256: replacementSHA
            )
            let validationResult = ArtifactValidation.validate(
                ArtifactInspectionInput(
                    manifest: releaseFiles.manifest,
                    targetProfile: .iosDecision,
                    fileDigests: mutatedDigests,
                    basalMetadata: releaseFiles.basalMetadata
                ),
                against: ProfileContractSpec.defaultR1Spec(for: .iosDecision)
            )
            #expect(validationResult == .refused([expectedReason]))

            let refusedRun = try RepositoryFixture.run(
                decisionsBin,
                arguments: [
                    "check", "--manifest", releaseFiles.manifestURL.path,
                    "--contract-dir", contractDir.path,
                ],
                in: RepositoryFixture.repoRoot
            )
            #expect(refusedRun.status == 1)
            #expect(refusedRun.stderr.contains("REFUSED: \(expectedReason.description)"))
            let expectedRuntimeErr = BasalRuntimeError.tokenizerDigestMismatch(
                path: tokPath,
                expectedSHA256: originalTokSHA,
                expectedBytes: UInt64(originalTokData.count),
                actualSHA256: replacementSHA,
                actualBytes: UInt64(replacementData.count)
            )
            assertLoadBoundRefuses(
                tempDir: tempDir,
                releaseFiles: releaseFiles,
                expectedError: expectedRuntimeErr
            )
        }
    #endif
}

extension TokenizerBindingContractTests {
    #if os(macOS)
        private func assertLoadBoundRefuses(
            tempDir: URL,
            releaseFiles: WrittenReleaseBundle,
            expectedError: BasalRuntimeError
        ) {
            #expect(throws: expectedError) {
                _ = try BasalModelDirectory.loadBound(
                    releaseDirectory: tempDir,
                    profile: releaseFiles.profile,
                    blobs: releaseFiles.manifest.blobs
                )
            }
        }

        private func verifyBoundLoaderRefusesThenAccepts(
            releaseFiles: WrittenReleaseBundle,
            originalTokData: Data,
            originalTokSHA: SHA256Digest
        ) async throws {
            let loader = BoundTokenizerLoader()
            let binding = TokenizerDigestBinding(
                path: releaseFiles.profile.tokenizerPath,
                bytes: UInt64(originalTokData.count),
                sha256: originalTokSHA
            )
            var replacementData = originalTokData
            replacementData.append(0x20)
            let replacementSHA = PureSHA256.hash(Array(replacementData))
            let expectedLoaderError = BasalRuntimeError.tokenizerDigestMismatch(
                path: releaseFiles.profile.tokenizerPath,
                expectedSHA256: originalTokSHA,
                expectedBytes: UInt64(originalTokData.count),
                actualSHA256: replacementSHA,
                actualBytes: UInt64(replacementData.count)
            )
            await #expect(throws: expectedLoaderError) {
                _ = try await loader.loadTokenizer(
                    for: binding,
                    tokenizerJSONURL: releaseFiles.tokenizerURL
                )
            }
            try originalTokData.write(to: releaseFiles.tokenizerURL)
            let loaded = try await loader.loadTokenizer(
                for: binding,
                tokenizerJSONURL: releaseFiles.tokenizerURL
            )
            #expect(loaded.sourceSHA256 == originalTokSHA)
            #expect(loaded.sourceBytes == UInt64(originalTokData.count))

            let modelDir = releaseFiles.tokenizerURL.deletingLastPathComponent()
            try Data(#"{"bos_token":null}"#.utf8).write(
                to: modelDir.appendingPathComponent("tokenizer_config.json")
            )
            let boundDir = try BasalModelDirectory.loadBound(
                releaseDirectory: releaseFiles.manifestURL.deletingLastPathComponent(),
                profile: releaseFiles.profile,
                blobs: releaseFiles.manifest.blobs
            )
            #expect(boundDir.tokenizerBinding == binding)
            #expect(boundDir.tokenizerBindingPolicy == .bound(binding))
        }

        @Test("@task-068 B1/B4 decisions tokenize-swift verifies fixture parity and 255 codes")
        func decisionsTokenizeSwiftVerifiesFixtureParityAndDigestBinding() throws {
            let parityDir = RepositoryFixture.repoRoot.appendingPathComponent(
                "contract/tok01-parity"
            )
            let manifestData = try Data(
                contentsOf: parityDir.appendingPathComponent("manifest.json"))
            let manifest = try OrderedJSONValue.parse(manifestData)
            let fix = try #require(manifest.field("fixture_tokenizer"))
            let expectedSHA = try #require(fix.field("sha256")?.stringValue)
            let expectedBytes = try #require(fix.field("bytes")?.intValue)
            let tokPath = parityDir.appendingPathComponent("fixture-tokenizer.json").path

            let decisionsBin = try RepositoryFixture.decisionsBinaryPath()
            let passRun = try RepositoryFixture.run(
                decisionsBin,
                arguments: [
                    "tokenize-swift",
                    "--tokenizer", tokPath,
                    "--expected-sha256", expectedSHA,
                    "--expected-bytes", String(expectedBytes),
                    "--text", "<|im_start|>user\nState:\nHello<|im_end|>",
                    "--check-option-codes",
                ],
                in: RepositoryFixture.repoRoot
            )
            #expect(passRun.status == 0, "\(passRun.combinedOutput)")
            #expect(passRun.stdout.contains("\"tokenizer_sha256\":\"\(expectedSHA)\""))

            let wrongSHA = PureSHA256.hashUTF8("wrong-digest").rawValue
            let failRun = try RepositoryFixture.run(
                decisionsBin,
                arguments: [
                    "tokenize-swift",
                    "--tokenizer", tokPath,
                    "--expected-sha256", wrongSHA,
                    "--text", "Hello",
                ],
                in: RepositoryFixture.repoRoot
            )
            #expect(failRun.status == 1)
            #expect(failRun.stderr.contains("tokenizerDigestMismatch"))
        }
    #endif
}

#if os(macOS)
    private struct WrittenReleaseBundle {
        let manifestURL: URL
        let tokenizerURL: URL
        let manifest: ReleaseArtifactManifest
        let profile: ProfileArtifactManifest
        let digests: [String: BlobDigestSnapshot]
        let basalMetadata: BasalDirectoryDescriptor
    }

    private enum TokenizerTestBundleBuilder {
        static func writeRelease(
            in dir: URL,
            tokenizerData: Data
        ) throws -> WrittenReleaseBundle {
            let iosDir = dir.appendingPathComponent("ios", isDirectory: true)
            try FileManager.default.createDirectory(at: iosDir, withIntermediateDirectories: true)
            let (blobs, digests) = try writeBlobs(in: dir, tokenizerData: tokenizerData)
            let profile = makeSignedProfile(blobs: blobs)
            let manifest = ReleaseArtifactManifest(
                releaseKind: .bundledDefault,
                releaseID: "tok01-b5-test-1",
                sequence: 1,
                audience: "public",
                streamID: "r1-default",
                blobs: blobs,
                profiles: [profile]
            )
            let manifestURL = dir.appendingPathComponent("release.json")
            try encodeManifestJSON(manifest: manifest, profile: profile, blobs: blobs)
                .canonicalString()
                .write(to: manifestURL, atomically: true, encoding: .utf8)
            return WrittenReleaseBundle(
                manifestURL: manifestURL,
                tokenizerURL: dir.appendingPathComponent("ios/tokenizer.json"),
                manifest: manifest,
                profile: profile,
                digests: digests,
                basalMetadata: ModelArtifactFixture.validBasalMetadata()
            )
        }

        private static func writeBlobs(
            in dir: URL,
            tokenizerData: Data
        ) throws -> ([BlobEntry], [String: BlobDigestSnapshot]) {
            let basalText =
                #"{"prompt":2,"architecture":"qwen35","readout":"#
                + #"{"kind":"code logits","codes":255,"prefill":"{\"answer\": \""}}"#
            let fixtureTokURL = RepositoryFixture.repoRoot
                .appendingPathComponent("contract/tok01-parity/fixture-tokenizer.json")
            let ggufData = try SyntheticQwen35GGUFBuilder.buildGGUFData(
                fromFixtureTokenizerURL: fixtureTokURL
            )
            let entries: [(String, Data)] = [
                ("ios/model.gguf", ggufData),
                ("ios/tokenizer.json", tokenizerData),
                (
                    "ios/tokenizer_config.json",
                    Data(SyntheticQwen35GGUFBuilder.defaultTokenizerConfigJSON.utf8)
                ),
                ("ios/basal.json", Data(basalText.utf8)),
                (
                    "ios/chat_template.jinja",
                    Data(SyntheticQwen35GGUFBuilder.qwen35ChatTemplate.utf8)
                ),
                (
                    "ios/CALIBRATION.json",
                    Data(
                        #"{"prompt":2,"temperature_per_prim":{"choice":1.1,"noul":1.9,"score":1.4}}"#
                            .utf8
                    )
                ),
                ("ios/provenance.json", Data(#"{"schema":1}"#.utf8)),
            ]
            var blobs: [BlobEntry] = []
            var digests: [String: BlobDigestSnapshot] = [:]
            for (rel, data) in entries {
                try data.write(to: dir.appendingPathComponent(rel))
                let sha = PureSHA256.hash(Array(data))
                blobs.append(BlobEntry(path: rel, bytes: UInt64(data.count), sha256: sha))
                digests[rel] = BlobDigestSnapshot(bytes: UInt64(data.count), sha256: sha)
            }
            return (blobs, digests)
        }

        private static func makeSignedProfile(blobs: [BlobEntry]) -> ProfileArtifactManifest {
            let spec = ProfileContractSpec.defaultR1Spec(for: .iosDecision)
            let draft = buildProfile(tupleSHA: PureSHA256.hashUTF8("placeholder"), spec: spec)
            let referenced = blobs.filter { entry in
                draft.referencedPaths.contains { $0.path == entry.path }
            }
            return buildProfile(
                tupleSHA: draft.computeTupleSHA256(referencedBlobs: referenced), spec: spec)
        }

        private static func buildProfile(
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

        private static func encodeManifestJSON(
            manifest: ReleaseArtifactManifest,
            profile: ProfileArtifactManifest,
            blobs: [BlobEntry]
        ) -> CanonicalJSONValue {
            .object([
                "audience": .string(manifest.audience),
                "blobs": .array(blobs.map { $0.canonicalJSON() }),
                "kind": .string(manifest.kind),
                "profiles": .array([
                    .object([
                        "basal_base_sha256": .string(profile.basalBaseSHA256.rawValue),
                        "basal_json_path": .string(profile.basalJSONPath),
                        "calibration_path": .string(profile.calibrationPath),
                        "chat_template_path": .string(profile.chatTemplatePath),
                        "derivation": .string(profile.derivation.rawValue),
                        "derivation_recipe_sha256": .string(
                            profile.derivationRecipeSHA256!.rawValue
                        ),
                        "derivation_record_sha256": .string(
                            profile.derivationRecordSHA256!.rawValue
                        ),
                        "derived_from": .string(profile.derivedFrom!.rawValue),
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
                    ])
                ]),
                "release_id": .string(manifest.releaseID),
                "release_kind": .string(manifest.releaseKind.rawValue),
                "schema": .int(1),
                "sequence": .uint(1),
                "stream_id": .string(manifest.streamID),
                "trained_filters": .array([]),
            ])
        }
    }
#endif
