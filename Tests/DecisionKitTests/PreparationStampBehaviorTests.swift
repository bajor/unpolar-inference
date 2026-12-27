import BasalRuntime
import Darwin
import DecisionContract
import Foundation
import ModelAdmission
import ModelPreparation
import Testing

import struct CryptoKit.SHA256

@Suite("070 Artifact preparation and PreparationStamp behavior", .tags(.task070))
struct PreparationStampBehaviorTests {
    @Test(
        "@task-070 B1 prepares read-only bundle writing only 5-field stamp without copying weights")
    func preparesReadOnlyBundleWritingOnlyFiveFieldStamp() throws {
        try PreparationTestHarness.withTempDirectory("b1-prepare") { root in
            let fixture = try PreparationTestHarness.writeFixtureBundle(in: root, readOnly: true)
            let stampDir = root.appendingPathComponent("app-group-stamps", isDirectory: true)
            let runner = StubSelfCheckRunner()

            let result = try ModelPreparation.prepare(
                releaseDirectory: fixture.releaseDir,
                manifest: fixture.manifest,
                spec: fixture.spec,
                runtimeSettings: fixture.runtimeSettings,
                stampDirectory: stampDir,
                selfCheckRunner: runner
            )

            #expect(runner.invocationCount == 1)
            #expect(result.selfCheck.validatedOptionCodeCount == 255)
            #expect(result.stamp == fixture.expectedConstants.expectedStamp)
            #expect(
                result.stampURL.deletingLastPathComponent().standardizedFileURL
                    == stampDir.standardizedFileURL
            )

            let stampContents = try FileManager.default.contentsOfDirectory(atPath: stampDir.path)
            #expect(stampContents == [PreparationStampStore.defaultFileName])

            let stampData = try Data(contentsOf: result.stampURL)
            #expect(stampData.count < 512)
            let json = try OrderedJSONValue.parse(stampData)
            let keys = Set(json.objectEntries?.map(\.0) ?? [])
            #expect(keys == Set(PreparationStampField.allCases.map(\.rawValue)))

            let resourceValues = try result.stampURL.resourceValues(
                forKeys: [.isExcludedFromBackupKey]
            )
            #expect(resourceValues.isExcludedFromBackup == true)
        }
    }

    @Test(
        "@task-070 @REQ-MODEL-ATOMIC B2 differing in any single bound field yields NeedsPreparation",
        .tags(.reqModelAtomic),
        arguments: PreparationStampField.allCases
    )
    func singleBoundFieldMismatchYieldsNeedsPreparation(field: PreparationStampField) throws {
        let base = try PreparationTestHarness.makeSampleConstants()
        let mutated = try PreparationTestHarness.mutateSingleField(field, from: base)

        let pureResult = PreparationStamp.evaluate(mutated, against: base)
        #expect(pureResult == .needsPreparation(.mismatchedFields([field])))
        #expect(pureResult.isNeedsPreparation)
        #expect(!pureResult.isUsable)

        try PreparationTestHarness.withTempDirectory("b2-\(field.rawValue)") { root in
            try PreparationStampStore().writeAtomically(mutated, to: root)
            let diskResult = try ModelPreparation.checkPreparedStamp(in: root, against: base)
            #expect(diskResult == .needsPreparation(.mismatchedFields([field])))
        }
    }

    @Test(
        "@task-070 @REQ-MODEL-ATOMIC B2 routine OS build or app build changes keep stamp Usable",
        .tags(.reqModelAtomic)
    )
    func routineOSAndAppBuildChangesKeepStampUsable() throws {
        let base = try PreparationTestHarness.makeSampleConstants()
        let matching = base.expectedStamp
        let encoded = PreparationStampStore.encode(matching)
        let encodedText = try #require(String(bytes: encoded, encoding: .utf8))
        #expect(!encodedText.contains("os_build"))
        #expect(!encodedText.contains("app_build"))

        try PreparationTestHarness.withTempDirectory("b2-build-stability") { root in
            try PreparationStampStore().writeAtomically(matching, to: root)
            let routineUpdates: [(osBuild: String, appBuild: String)] = [
                ("23F77", "100"),
                ("24B156", "100"),
                ("24B156", "101"),
            ]
            for _ in routineUpdates {
                let readiness = try ModelPreparation.checkPreparedStamp(in: root, against: base)
                #expect(readiness == .usable(matching))
            }
        }
    }

    @Test(
        "@task-070 @REQ-MODEL-ATOMIC B3 stamp-less artifact yields NeedsPreparation",
        .tags(.reqModelAtomic)
    )
    func stampLessArtifactYieldsNeedsPreparation() throws {
        let constants = try PreparationTestHarness.makeSampleConstants()
        let pureMissing = PreparationStamp.evaluate(nil, against: constants)
        #expect(pureMissing == .needsPreparation(.missingStamp))
        #expect(!pureMissing.isUsable)

        try PreparationTestHarness.withTempDirectory("b3-missing") { root in
            let emptyDirResult = try ModelPreparation.checkPreparedStamp(
                in: root,
                against: constants
            )
            #expect(emptyDirResult == .needsPreparation(.missingStamp))
            #expect(!emptyDirResult.isUsable)

            let absentDir = root.appendingPathComponent("does-not-exist", isDirectory: true)
            let absentDirResult = try ModelPreparation.checkPreparedStamp(
                in: absentDir,
                against: constants
            )
            #expect(absentDirResult == .needsPreparation(.missingStamp))
            #expect(!absentDirResult.isUsable)
        }
    }

    @Test("@task-070 B4 digest mismatch writes no stamp and refuses before self-check")
    func digestMismatchWritesNoStamp() throws {
        try PreparationTestHarness.withTempDirectory("b4-digest") { root in
            let tampered = try PreparationTestHarness.writeFixtureBundle(
                in: root,
                readOnly: false,
                tamperModelBytes: true
            )
            let stampDir = root.appendingPathComponent("stamps", isDirectory: true)
            try FileManager.default.createDirectory(at: stampDir, withIntermediateDirectories: true)
            let runner = StubSelfCheckRunner()

            var caught: ModelPreparationError?
            do {
                _ = try ModelPreparation.prepare(
                    releaseDirectory: tampered.releaseDir,
                    manifest: tampered.manifest,
                    spec: tampered.spec,
                    runtimeSettings: tampered.runtimeSettings,
                    stampDirectory: stampDir,
                    selfCheckRunner: runner
                )
            } catch let err as ModelPreparationError {
                caught = err
            }
            guard case .admissionRefused(let reasons) = caught else {
                Issue.record("Expected admissionRefused, got \(String(describing: caught))")
                return
            }
            #expect(!reasons.isEmpty)
            #expect(runner.invocationCount == 0)
            #expect(try FileManager.default.contentsOfDirectory(atPath: stampDir.path).isEmpty)
        }
    }

    @Test("@task-070 B4 option-code self-check failure writes no stamp")
    func optionCodeSelfCheckFailureWritesNoStamp() throws {
        try PreparationTestHarness.withTempDirectory("b4-option-code") { root in
            let validFixture = try PreparationTestHarness.writeFixtureBundle(
                in: root,
                readOnly: true
            )
            let stampDir = root.appendingPathComponent("stamps", isDirectory: true)
            try FileManager.default.createDirectory(at: stampDir, withIntermediateDirectories: true)
            let expectedError = ModelPreparationError.selfCheckOptionCodeFailed(
                code: "A",
                detail: "appending 'A' produced 2 delta tokens instead of 1"
            )
            let failingRunner = StubSelfCheckRunner(failure: expectedError)

            #expect(throws: expectedError) {
                _ = try ModelPreparation.prepare(
                    releaseDirectory: validFixture.releaseDir,
                    manifest: validFixture.manifest,
                    spec: validFixture.spec,
                    runtimeSettings: validFixture.runtimeSettings,
                    stampDirectory: stampDir,
                    selfCheckRunner: failingRunner
                )
            }
            #expect(failingRunner.invocationCount == 1)
            #expect(try FileManager.default.contentsOfDirectory(atPath: stampDir.path).isEmpty)
        }
    }

    @Test("@task-070 B5 matching stamp is Usable")
    func matchingStampIsUsable() throws {
        let constants = try PreparationTestHarness.makeSampleConstants()
        let matching = constants.expectedStamp
        #expect(PreparationStamp.evaluate(matching, against: constants) == .usable(matching))
        #expect(ModelPreparation.compareStamp(matching, against: constants) == .usable(matching))

        try PreparationTestHarness.withTempDirectory("b5-match") { root in
            try PreparationStampStore().writeAtomically(matching, to: root)
            let disk = try ModelPreparation.checkPreparedStamp(in: root, against: constants)
            #expect(disk == .usable(matching))
            #expect(disk.isUsable)
        }
    }
}

@Suite("070 Artifact preparation architecture checks (A1-A2)", .tags(.task070))
struct PreparationStampArchitectureTests {
    @Test("@task-070 A1 stamp comparison equals outcome after model files are removed")
    func stampComparisonMatchesIdenticallyWithModelFilesRemoved() throws {
        try PreparationTestHarness.withTempDirectory("a1-no-model-bytes") { root in
            let fixture = try PreparationTestHarness.writeFixtureBundle(in: root, readOnly: false)
            let stampDir = root.appendingPathComponent("stamps", isDirectory: true)
            let prepared = try ModelPreparation.prepare(
                releaseDirectory: fixture.releaseDir,
                manifest: fixture.manifest,
                spec: fixture.spec,
                runtimeSettings: fixture.runtimeSettings,
                stampDirectory: stampDir,
                selfCheckRunner: StubSelfCheckRunner()
            )
            let mismatchConstants = try PreparationConstants(
                artifactDigest: fixture.expectedConstants.artifactDigest,
                artifactValidationVersion: fixture.expectedConstants.artifactValidationVersion,
                runtimeBinaryDigest: fixture.expectedConstants.runtimeBinaryDigest,
                tokenizerDigest: fixture.expectedConstants.tokenizerDigest,
                nUbatch: fixture.expectedConstants.nUbatch * 2
            )

            let usableBefore = try ModelPreparation.checkPreparedStamp(
                in: stampDir,
                against: fixture.expectedConstants
            )
            let mismatchBefore = try ModelPreparation.checkPreparedStamp(
                in: stampDir,
                against: mismatchConstants
            )
            #expect(usableBefore == .usable(prepared.stamp))
            #expect(mismatchBefore == .needsPreparation(.mismatchedFields([.nUbatch])))

            try FileManager.default.removeItem(at: fixture.releaseDir)
            #expect(!FileManager.default.fileExists(atPath: fixture.releaseDir.path))

            #expect(
                try ModelPreparation.checkPreparedStamp(
                    in: stampDir,
                    against: fixture.expectedConstants
                ) == usableBefore
            )
            #expect(
                try ModelPreparation.checkPreparedStamp(
                    in: stampDir,
                    against: mismatchConstants
                ) == mismatchBefore
            )
        }
    }

    @Test("@task-070 A2 preparation writes only inside caller-named container directory")
    func preparationWritesOnlyInsideNamedContainerDirectory() throws {
        try PreparationTestHarness.withTempDirectory("a2-container-isolation") { root in
            let fixture = try PreparationTestHarness.writeFixtureBundle(in: root, readOnly: true)
            let siblingDir = try PreparationTestHarness.makeReadOnlySibling(in: root)
            defer { PreparationTestHarness.makeWritableRecursively(siblingDir) }

            let stampDir = root.appendingPathComponent("named-container", isDirectory: true)
            try FileManager.default.createDirectory(at: stampDir, withIntermediateDirectories: true)

            let beforeOutside = try PreparationTestHarness.snapshotPaths(
                under: root,
                excludingDirectory: stampDir
            )
            let runner = StubSelfCheckRunner()
            _ = try ModelPreparation.prepare(
                releaseDirectory: fixture.releaseDir,
                manifest: fixture.manifest,
                spec: fixture.spec,
                runtimeSettings: fixture.runtimeSettings,
                stampDirectory: stampDir,
                selfCheckRunner: runner
            )
            #expect(
                try PreparationTestHarness.snapshotPaths(under: root, excludingDirectory: stampDir)
                    == beforeOutside
            )

            for invalidName in [
                "../escape.json", "nested/stamp.json", "/tmp/escape.json", "", "..",
            ] {
                #expect(
                    throws: ModelPreparationError.stampWriteFailed(.invalidFileName(invalidName))
                ) {
                    _ = try ModelPreparation.prepare(
                        releaseDirectory: fixture.releaseDir,
                        manifest: fixture.manifest,
                        spec: fixture.spec,
                        runtimeSettings: fixture.runtimeSettings,
                        stampDirectory: stampDir,
                        stampFileName: invalidName,
                        selfCheckRunner: runner
                    )
                }
            }
            #expect(
                try PreparationTestHarness.snapshotPaths(under: root, excludingDirectory: stampDir)
                    == beforeOutside
            )
        }
    }
}

@Suite("070 PreparationStampStore atomic failure and lock-screen edge cases", .tags(.task070))
struct PreparationStampStoreEdgeTests {
    @Test("@task-070 corrupted stamp with unexpected field yields NeedsPreparation")
    func corruptedStampWithExtraFieldYieldsNeedsPreparation() throws {
        let constants = try PreparationTestHarness.makeSampleConstants()
        try PreparationTestHarness.withTempDirectory("corrupted-stamp") { root in
            let store = PreparationStampStore()
            let stampURL = root.appendingPathComponent(PreparationStampStore.defaultFileName)
            let unknownFieldJSON =
                #"{"artifact_digest":"\#(constants.artifactDigest.rawValue)","#
                + #""artifact_validation_version":\#(constants.artifactValidationVersion),"#
                + #""runtime_binary_digest":"\#(constants.runtimeBinaryDigest.rawValue)","#
                + #""tokenizer_digest":"\#(constants.tokenizerDigest.rawValue)","#
                + #""n_ubatch":\#(constants.nUbatch),"os_build":"24B156"}"#
            try Data(unknownFieldJSON.utf8).write(to: stampURL)
            let result = try store.readAndEvaluate(in: root, against: constants)
            guard case .needsPreparation(.corruptedStamp) = result else {
                Issue.record("Expected corruptedStamp, got \(result)")
                return
            }
        }
    }

    @Test("@task-070 failed atomic write leaves no partial or temp stamp file")
    func readOnlyStampDirectoryLeavesNoPartialFile() throws {
        let constants = try PreparationTestHarness.makeSampleConstants()
        try PreparationTestHarness.withTempDirectory("ro-stamp-dir") { root in
            let readOnlyDir = root.appendingPathComponent("ro-stamps", isDirectory: true)
            try FileManager.default.createDirectory(
                at: readOnlyDir,
                withIntermediateDirectories: true
            )
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o500],
                ofItemAtPath: readOnlyDir.path
            )
            defer { PreparationTestHarness.makeWritableRecursively(readOnlyDir) }

            #expect(throws: PreparationStampStoreError.self) {
                _ = try PreparationStampStore().writeAtomically(
                    constants.expectedStamp,
                    to: readOnlyDir
                )
            }
            #expect(try FileManager.default.contentsOfDirectory(atPath: readOnlyDir.path).isEmpty)
        }
    }

    @Test(
        "@task-070 unreadable locked stamp propagates permissionDenied instead of NeedsPreparation")
    func lockedStampPropagatesPermissionDenied() throws {
        guard Darwin.geteuid() != 0 else { return }
        let constants = try PreparationTestHarness.makeSampleConstants()
        try PreparationTestHarness.withTempDirectory("locked-stamp") { root in
            let store = PreparationStampStore()
            let writtenURL = try store.writeAtomically(constants.expectedStamp, to: root)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o000],
                ofItemAtPath: writtenURL.path
            )
            defer {
                try? FileManager.default.setAttributes(
                    [.posixPermissions: 0o600],
                    ofItemAtPath: writtenURL.path
                )
            }
            do {
                _ = try store.readAndEvaluate(in: root, against: constants)
                Issue.record("Expected permissionDenied for chmod 000 stamp file")
            } catch PreparationStampStoreError.permissionDenied {
                // Expected for screen-locked NSFileProtectionComplete propagation.
            }
        }
    }

    #if os(macOS)
        @Test(
            "@task-070 B1 live stock pico self-check prepares stamp without copying 812 MB weights",
            .enabled(if: ProcessInfo.processInfo.environment["UNPOLAR_PICO_DIR"] != nil)
        )
        func liveStockPicoPreparationSelfCheckAndAtomicStamp() throws {
            let picoPath = try #require(ProcessInfo.processInfo.environment["UNPOLAR_PICO_DIR"])
            let picoDir = URL(fileURLWithPath: picoPath, isDirectory: true)
            let liveFixture = try PreparationTestHarness.makeLivePicoFixture(picoDir: picoDir)
            try PreparationTestHarness.withTempDirectory("live-pico-070") { root in
                let stampDir = root.appendingPathComponent("stamps", isDirectory: true)
                let result = try ModelPreparation.prepare(
                    releaseDirectory: picoDir,
                    manifest: liveFixture.manifest,
                    spec: liveFixture.spec,
                    runtimeSettings: liveFixture.runtimeSettings,
                    stampDirectory: stampDir,
                    basalRegister: .defaultR1
                )
                #expect(result.selfCheck.validatedOptionCodeCount == 255)
                #expect(result.selfCheck.calibratedProbabilities.count == 2)
                let files = try FileManager.default.contentsOfDirectory(atPath: stampDir.path)
                #expect(files == [PreparationStampStore.defaultFileName])
                let expected = try PreparationConstants(
                    admitted: result.admitted,
                    runtimeSettings: liveFixture.runtimeSettings
                )
                let readiness = try ModelPreparation.checkPreparedStamp(
                    in: stampDir,
                    against: expected
                )
                #expect(readiness == .usable(result.stamp))
            }
        }
    #endif
}

private final class StubSelfCheckRunner: PreparationSelfCheckRunner, @unchecked Sendable {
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

private struct PreparedFixtureBundle {
    let releaseDir: URL
    let manifest: ReleaseArtifactManifest
    let spec: ProfileContractSpec
    let runtimeSettings: RuntimeSettings
    let expectedConstants: PreparationConstants
}

private enum PreparationTestHarness {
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
        switch field {
        case .artifactDigest:
            return try PreparationStamp(
                artifactDigest: PureSHA256.hashUTF8("alt-artifact-digest"),
                artifactValidationVersion: base.artifactValidationVersion,
                runtimeBinaryDigest: base.runtimeBinaryDigest,
                tokenizerDigest: base.tokenizerDigest,
                nUbatch: base.nUbatch
            )
        case .artifactValidationVersion:
            return try PreparationStamp(
                artifactDigest: base.artifactDigest,
                artifactValidationVersion: base.artifactValidationVersion + 1,
                runtimeBinaryDigest: base.runtimeBinaryDigest,
                tokenizerDigest: base.tokenizerDigest,
                nUbatch: base.nUbatch
            )
        case .runtimeBinaryDigest:
            return try PreparationStamp(
                artifactDigest: base.artifactDigest,
                artifactValidationVersion: base.artifactValidationVersion,
                runtimeBinaryDigest: PureSHA256.hashUTF8("alt-runtime-digest"),
                tokenizerDigest: base.tokenizerDigest,
                nUbatch: base.nUbatch
            )
        case .tokenizerDigest:
            return try PreparationStamp(
                artifactDigest: base.artifactDigest,
                artifactValidationVersion: base.artifactValidationVersion,
                runtimeBinaryDigest: base.runtimeBinaryDigest,
                tokenizerDigest: PureSHA256.hashUTF8("alt-tokenizer-digest"),
                nUbatch: base.nUbatch
            )
        case .nUbatch:
            return try PreparationStamp(
                artifactDigest: base.artifactDigest,
                artifactValidationVersion: base.artifactValidationVersion,
                runtimeBinaryDigest: base.runtimeBinaryDigest,
                tokenizerDigest: base.tokenizerDigest,
                nUbatch: base.nUbatch * 2
            )
        }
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
        tamperModelBytes: Bool = false
    ) throws -> PreparedFixtureBundle {
        let releaseDir = parentDir.appendingPathComponent("bundled-model", isDirectory: true)
        let iosDir = releaseDir.appendingPathComponent("ios", isDirectory: true)
        try FileManager.default.createDirectory(at: iosDir, withIntermediateDirectories: true)

        let files = makeSyntheticFixtureFiles()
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
        let tupleSHA = draft.computeTupleSHA256(referencedBlobs: hashed.blobs)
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
        let names = [
            ggufName, "tokenizer.json", "basal.json", "chat_template.jinja", calName,
            provenanceName,
        ]
        let blobs = try names.map { name -> BlobEntry in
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

    private static func makeSyntheticFixtureFiles() -> [(String, Data)] {
        let basalText =
            #"{"prompt":2,"architecture":"qwen35","readout":"#
            + #"{"kind":"code logits","codes":255,"prefill":"{\"answer\": \""}}"#
        let calText = #"{"prompt":2,"temperature_per_prim":{"choice":1.1,"noul":1.9,"score":1.4}}"#
        return [
            ("ios/model.gguf", Data("synthetic-fixture-weights-payload".utf8)),
            ("ios/tokenizer.json", makeMinimalQwen35TokenizerJSON()),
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
            ledgerLoadIncrement: 110_226_309,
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
            ledgerLoadIncrement: 323_624_632,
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

    private static func makeMinimalQwen35TokenizerJSON() -> Data {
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
