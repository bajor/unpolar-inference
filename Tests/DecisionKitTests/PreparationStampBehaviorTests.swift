import BasalRuntime
import Darwin
import DecisionContract
import Foundation
import ModelAdmission
import ModelPreparation
import Testing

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
            let readiness = try ModelPreparation.checkPreparedStamp(in: root, against: base)
            #expect(readiness == .usable(matching))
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

        try PreparationTestHarness.withTempDirectory("b3-missing") { root in
            let emptyDirResult = try ModelPreparation.checkPreparedStamp(
                in: root,
                against: constants
            )
            #expect(emptyDirResult == .needsPreparation(.missingStamp))

            let absentDir = root.appendingPathComponent("does-not-exist", isDirectory: true)
            let absentDirResult = try ModelPreparation.checkPreparedStamp(
                in: absentDir,
                against: constants
            )
            #expect(absentDirResult == .needsPreparation(.missingStamp))
        }
    }

    @Test("@task-070 B5 matching stamp is Usable")
    func matchingStampIsUsable() throws {
        let constants = try PreparationTestHarness.makeSampleConstants()
        let matching = constants.expectedStamp
        #expect(PreparationStamp.evaluate(matching, against: constants) == .usable(matching))

        try PreparationTestHarness.withTempDirectory("b5-match") { root in
            try PreparationStampStore().writeAtomically(matching, to: root)
            let disk = try ModelPreparation.checkPreparedStamp(in: root, against: constants)
            #expect(disk == .usable(matching))
        }
    }
}

@Suite("070 Artifact preparation refusal checks (B4)", .tags(.task070))
struct PreparationStampRefusalTests {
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

    @Test("@task-070 B4 artifact with invalid option-code tokenizer writes no stamp")
    func artifactWithInvalidOptionCodeTokenizerWritesNoStamp() throws {
        try PreparationTestHarness.withTempDirectory("b4-bad-option-artifact") { root in
            let fixture = try PreparationTestHarness.writeFixtureBundle(
                in: root,
                readOnly: false,
                omitOptionCodeA: true
            )
            let stampDir = root.appendingPathComponent("stamps", isDirectory: true)
            let runner = StubSelfCheckRunner()

            var caught: ModelPreparationError?
            do {
                _ = try ModelPreparation.prepare(
                    releaseDirectory: fixture.releaseDir,
                    manifest: fixture.manifest,
                    spec: fixture.spec,
                    runtimeSettings: fixture.runtimeSettings,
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
            #expect(
                reasons.contains { reason in
                    if case .optionCodeNotSingleToken(code: "A", detail: _) = reason { return true }
                    return false
                })
            #expect(runner.invocationCount == 0)
            #expect(
                try ModelPreparation.checkPreparedStamp(
                    in: stampDir,
                    against: fixture.expectedConstants
                ) == .needsPreparation(.missingStamp)
            )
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

    @Test("@task-070 B4 failed re-preparation invalidates pre-existing valid stamp")
    func failedRepreparationInvalidatesPreExistingValidStamp() throws {
        try PreparationTestHarness.withTempDirectory("b4-stale-stamp") { root in
            let fixture = try PreparationTestHarness.writeFixtureBundle(in: root, readOnly: false)
            let stampDir = root.appendingPathComponent("stamps", isDirectory: true)
            let first = try ModelPreparation.prepare(
                releaseDirectory: fixture.releaseDir,
                manifest: fixture.manifest,
                spec: fixture.spec,
                runtimeSettings: fixture.runtimeSettings,
                stampDirectory: stampDir,
                selfCheckRunner: StubSelfCheckRunner()
            )
            #expect(
                try ModelPreparation.checkPreparedStamp(
                    in: stampDir,
                    against: fixture.expectedConstants
                ) == .usable(first.stamp)
            )

            let failRunner = StubSelfCheckRunner(
                failure: .selfCheckOptionCodeFailed(code: "A", detail: "corrupted code table")
            )
            #expect(
                throws: ModelPreparationError.selfCheckOptionCodeFailed(
                    code: "A",
                    detail: "corrupted code table"
                )
            ) {
                _ = try ModelPreparation.prepare(
                    releaseDirectory: fixture.releaseDir,
                    manifest: fixture.manifest,
                    spec: fixture.spec,
                    runtimeSettings: fixture.runtimeSettings,
                    stampDirectory: stampDir,
                    selfCheckRunner: failRunner
                )
            }
            #expect(
                try ModelPreparation.checkPreparedStamp(
                    in: stampDir,
                    against: fixture.expectedConstants
                ) == .needsPreparation(.missingStamp)
            )
        }
    }

    @Test("@task-070 B4 unexpected file in release directory is refused unless explicitly ignored")
    func unexpectedFileInReleaseDirectoryRefusedUnlessIgnored() throws {
        try PreparationTestHarness.withTempDirectory("b4-extra-file") { root in
            let fixture = try PreparationTestHarness.writeFixtureBundle(in: root, readOnly: false)
            try Data("unlisted".utf8).write(
                to: fixture.releaseDir.appendingPathComponent("unexpected.bin")
            )
            let stampDir = root.appendingPathComponent("stamps", isDirectory: true)
            let runner = StubSelfCheckRunner()

            var caught: ModelPreparationError?
            do {
                _ = try ModelPreparation.prepare(
                    releaseDirectory: fixture.releaseDir,
                    manifest: fixture.manifest,
                    spec: fixture.spec,
                    runtimeSettings: fixture.runtimeSettings,
                    stampDirectory: stampDir,
                    selfCheckRunner: runner
                )
            } catch let err as ModelPreparationError {
                caught = err
            }
            guard case .admissionRefused = caught else {
                Issue.record("Expected admissionRefused, got \(String(describing: caught))")
                return
            }
            #expect(runner.invocationCount == 0)
            #expect(
                try ModelPreparation.checkPreparedStamp(
                    in: stampDir,
                    against: fixture.expectedConstants
                ) == .needsPreparation(.missingStamp)
            )

            let prepared = try ModelPreparation.prepare(
                releaseDirectory: fixture.releaseDir,
                manifest: fixture.manifest,
                spec: fixture.spec,
                runtimeSettings: fixture.runtimeSettings,
                stampDirectory: stampDir,
                ignoredRelativePaths: ["unexpected.bin"],
                selfCheckRunner: runner
            )
            #expect(prepared.stamp == fixture.expectedConstants.expectedStamp)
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

    @Test("@task-070 corrupted stamp with duplicate JSON key yields NeedsPreparation")
    func corruptedStampWithDuplicateKeyYieldsNeedsPreparation() throws {
        let constants = try PreparationTestHarness.makeSampleConstants()
        let duplicateKeyJSON =
            #"{"artifact_digest":"\#(constants.artifactDigest.rawValue)","#
            + #""artifact_validation_version":\#(constants.artifactValidationVersion),"#
            + #""runtime_binary_digest":"\#(constants.runtimeBinaryDigest.rawValue)","#
            + #""tokenizer_digest":"\#(constants.tokenizerDigest.rawValue)","#
            + #""n_ubatch":64,"n_ubatch":\#(constants.nUbatch)}"#
        guard case .corrupted = PreparationStampStore.decode(Data(duplicateKeyJSON.utf8)) else {
            Issue.record("Expected duplicate key payload to be rejected as corrupted")
            return
        }
    }

    @Test("@task-070 LiveBasalSelfCheckRunner rejects invalid probabilities and maps errors")
    func liveSelfCheckRunnerValidatesProbabilitiesAndMapsErrors() throws {
        try LiveBasalSelfCheckRunner.validateProbabilities([0.25, 0.75])
        #expect(throws: ModelPreparationError.self) {
            try LiveBasalSelfCheckRunner.validateProbabilities([Float.nan, 0.5])
        }
        #expect(throws: ModelPreparationError.self) {
            try LiveBasalSelfCheckRunner.validateProbabilities([0.2, 0.2])
        }
        #expect(throws: ModelPreparationError.self) {
            try LiveBasalSelfCheckRunner.validateProbabilities([1.0])
        }
        let mapped = LiveBasalSelfCheckRunner.mapRuntimeError(
            .optionCodeNotSingleToken(code: "B", detail: "2 tokens")
        )
        #expect(mapped == .selfCheckOptionCodeFailed(code: "B", detail: "2 tokens"))

        let sanitizedLoad = LiveBasalSelfCheckRunner.mapRuntimeError(
            .loadError(
                .modelLoadFailed(
                    path: "/Users/private-user/Containers/UUID-1234/model.gguf",
                    cancelledByDeadline: false
                )
            )
        )
        #expect(!sanitizedLoad.description.contains("/Users/"))
        #expect(!sanitizedLoad.description.contains("UUID-1234"))

        let sanitizedTok = LiveBasalSelfCheckRunner.mapRuntimeError(
            .tokenizerDigestMismatch(
                path: "/Users/private-user/Containers/UUID-1234/tokenizer.json",
                expectedSHA256: PureSHA256.hashUTF8("a"),
                expectedBytes: 10,
                actualSHA256: PureSHA256.hashUTF8("b"),
                actualBytes: 11
            )
        )
        #expect(!sanitizedTok.description.contains("/Users/"))
        #expect(!sanitizedTok.description.contains("UUID-1234"))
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
                    stampDirectory: stampDir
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
