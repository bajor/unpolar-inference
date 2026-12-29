import DecisionContract
import Foundation
import QualificationHarness
import Testing

@Suite("078-bdd Decision Runtime Qualification Harness Behavior")
struct QualificationHarnessBehaviorTests {

    // MARK: - B1: Four section 30.10 harness defects

    @Test("@task-078 B1 missing fixture file, short row, and truncated file fail loudly")
    func fixtureLoaderRejectsMissingShortAndTruncatedFiles() throws {
        let loader = QualificationFixtureLoader()
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("078-b1-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let missingPath = tempDir.appendingPathComponent("does-not-exist.tsv").path
        #expect(throws: QualificationFixtureError.missingFixtureFile(path: missingPath)) {
            _ = try loader.loadTSVFile(atPath: missingPath)
        }

        let shortRowPath = tempDir.appendingPathComponent("short-row.tsv")
        try "id1\tpl\tmedian\tchoice\tstate\tquestion\tTak|Nie\t40\t2\n".write(
            to: shortRowPath,
            atomically: true,
            encoding: .utf8
        )
        #expect(
            throws: QualificationFixtureError.shortRow(
                line: 1,
                expectedMinFields: 12,
                actualFields: 9
            )
        ) {
            _ = try loader.loadTSVFile(atPath: shortRowPath.path)
        }

        let truncatedPath = tempDir.appendingPathComponent("truncated.tsv")
        let validRow = QualificationTestFixtures.makeValidTSVRow(index: 1)
        try (validRow + "\nid2\tpl\tmedian\tchoice\tstate").write(
            to: truncatedPath,
            atomically: true,
            encoding: .utf8
        )
        do {
            _ = try loader.loadTSVFile(atPath: truncatedPath.path)
            Issue.record("Expected truncated_fixture error")
        } catch {
            #expect(error.description.contains("truncated_fixture"))
        }
    }

    @Test("@task-078 B1 supports >64 rows without cap and does not accumulate across calls")
    func fixtureLoaderUnboundedRowsAndZeroStaticAccumulation() throws {
        let loader = QualificationFixtureLoader()
        let lines =
            (1...80).map(QualificationTestFixtures.makeValidTSVRow(index:)).joined(separator: "\n")
            + "\n"

        let first = try loader.parseTSV(lines)
        let second = try loader.parseTSV(lines)
        #expect(first.count == 80)
        #expect(second.count == 80)
        #expect(first[0].id == "row-1")
        #expect(first[79].id == "row-80")
    }

    @Test("@task-078 B1 bench CLI validate-fixtures fails loudly on missing/short/truncated")
    func benchCLIValidateFixturesFailsLoudly() throws {
        let binURL = URL(fileURLWithPath: try RepositoryFixture.decisionsBinaryPath())
            .deletingLastPathComponent()
            .appendingPathComponent("bench")
            .path
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("078-cli-b1-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let missingRun = try RepositoryFixture.run(
            binURL,
            arguments: [
                "validate-fixtures", "--fixtures", tempDir.appendingPathComponent("nope.tsv").path,
            ],
            in: tempDir
        )
        #expect(missingRun.status == 1)
        #expect(missingRun.stderr.contains("missing_fixture_file"))

        let truncFile = tempDir.appendingPathComponent("trunc.tsv")
        try (QualificationTestFixtures.makeValidTSVRow(index: 1) + "\nid2\tpl\tmedian").write(
            to: truncFile,
            atomically: true,
            encoding: .utf8
        )
        let truncRun = try RepositoryFixture.run(
            binURL,
            arguments: ["validate-fixtures", "--fixtures", truncFile.path],
            in: tempDir
        )
        #expect(truncRun.status == 1)
        #expect(truncRun.stderr.contains("truncated_fixture"))

        let validFile = tempDir.appendingPathComponent("valid-70.tsv")
        let validBody =
            (1...70).map(QualificationTestFixtures.makeValidTSVRow(index:)).joined(separator: "\n")
            + "\n"
        try validBody.write(to: validFile, atomically: true, encoding: .utf8)
        let okRun = try RepositoryFixture.run(
            binURL,
            arguments: ["validate-fixtures", "--fixtures", validFile.path],
            in: tempDir
        )
        #expect(okRun.status == 0)
        #expect(okRun.stdout.contains("\"row_count\":70"))
    }

    // MARK: - B2, B3, B4, B5, B6, B7: Qualification evaluator gates

    @Test("@task-078 @REQ-EFFICIENCY B2/B3 passing floor-mobile and floor-mac suite qualifies")
    func passingQualificationSuiteQualifies() {
        let verdict = QualificationEvaluator.evaluate(QualificationTestFixtures.makePassingBundle())
        #expect(verdict.allQualified)
        #expect(verdict.iosQualified)
        #expect(verdict.macQualified)
        #expect(!verdict.macReleaseStoppedForOwnerChoice)
        #expect(!verdict.shouldSwitchShippedMacBuild)
        #expect(verdict.iosErrors.isEmpty)
        #expect(verdict.macErrors.isEmpty)
    }

    @Test("@task-078 @REQ-EFFICIENCY B4 stop conditions fail configuration immediately")
    func stopConditionsFailConfiguration() {
        let stopCases: [QualificationStopCondition] = [
            .lockedDevice, .missingKernelRecord, .watchdogTimeout, .processKilled, .capBreach,
        ]
        for stopCase in stopCases {
            var ios = QualificationTestFixtures.makePassingIOSRecord()
            var comps = ios.completions
            comps[1] = QualificationTestFixtures.makeCompletion(
                QualificationTestFixtures.CompletionSpec(
                    runIndex: 2,
                    pid: 2002,
                    role: .safariWebExtensionHandler,
                    questionCounts: [0, 1, 3],
                    peakBytes: 108 * 1_048_576,
                    kernelLimitBytes: 180 * 1_048_576,
                    stopCondition: stopCase
                )
            )
            ios = QualificationTestFixtures.replaceCompletions(ios, comps)
            let verdict = QualificationEvaluator.evaluate(
                QualificationSuiteBundle(
                    iosRecord: ios,
                    macMetalRecord: QualificationTestFixtures.makePassingMacMetalRecord(),
                    macCPUReferenceRecord: QualificationTestFixtures.makePassingMacCPURecord()
                )
            )
            #expect(!verdict.iosQualified)
            #expect(verdict.iosErrors.contains { $0.contains(stopCase.rawValue) })
        }
    }

    @Test("@task-078 @REQ-EFFICIENCY B4 retries and missing kernel peak fail loudly")
    func retriesAndMissingPeakFailLoudly() {
        var retriedIOS = QualificationTestFixtures.makePassingIOSRecord()
        var comps = retriedIOS.completions
        comps[0] = QualificationTestFixtures.makeCompletion(
            QualificationTestFixtures.CompletionSpec(
                runIndex: 1,
                pid: 2001,
                role: .safariWebExtensionHandler,
                questionCounts: [0, 1, 3],
                peakBytes: 108 * 1_048_576,
                kernelLimitBytes: 180 * 1_048_576,
                retryCount: 1
            )
        )
        retriedIOS = QualificationTestFixtures.replaceCompletions(retriedIOS, comps)
        let retryVerdict = QualificationEvaluator.evaluate(
            QualificationSuiteBundle(
                iosRecord: retriedIOS,
                macMetalRecord: QualificationTestFixtures.makePassingMacMetalRecord(),
                macCPUReferenceRecord: QualificationTestFixtures.makePassingMacCPURecord()
            )
        )
        #expect(!retryVerdict.iosQualified)
        #expect(retryVerdict.iosErrors.contains { $0.contains("forbidden_retry") })

        var nilPeakIOS = QualificationTestFixtures.makePassingIOSRecord()
        var nilComps = nilPeakIOS.completions
        nilComps[2] = QualificationTestFixtures.makeCompletion(
            QualificationTestFixtures.CompletionSpec(
                runIndex: 3,
                pid: 2003,
                role: .safariWebExtensionHandler,
                questionCounts: [0, 1, 3],
                peakBytes: nil,
                kernelLimitBytes: 180 * 1_048_576
            )
        )
        nilPeakIOS = QualificationTestFixtures.replaceCompletions(nilPeakIOS, nilComps)
        let nilPeakVerdict = QualificationEvaluator.evaluate(
            QualificationSuiteBundle(
                iosRecord: nilPeakIOS,
                macMetalRecord: QualificationTestFixtures.makePassingMacMetalRecord(),
                macCPUReferenceRecord: QualificationTestFixtures.makePassingMacCPURecord()
            )
        )
        #expect(!nilPeakVerdict.iosQualified)
        #expect(nilPeakVerdict.iosErrors.contains { $0.contains("missing_kernel_record") })
    }

    @Test("@task-078 B5 app-process record qualifies no configuration (seeded deviation)")
    func appProcessRecordQualifiesNothing() {
        var ios = QualificationTestFixtures.makePassingIOSRecord()
        let appComps = ios.completions.map { comp in
            QualificationTestFixtures.makeCompletion(
                QualificationTestFixtures.CompletionSpec(
                    runIndex: comp.runIndex,
                    pid: comp.pid,
                    role: .appProcess,
                    questionCounts: [0, 1, 3],
                    peakBytes: comp.peakFootprintBytes,
                    kernelLimitBytes: comp.kernelLimitBytes
                )
            )
        }
        ios = QualificationTestFixtures.replaceCompletions(ios, appComps)
        let verdict = QualificationEvaluator.evaluate(
            QualificationSuiteBundle(
                iosRecord: ios,
                macMetalRecord: QualificationTestFixtures.makePassingMacMetalRecord(),
                macCPUReferenceRecord: QualificationTestFixtures.makePassingMacCPURecord()
            )
        )
        #expect(!verdict.iosQualified)
        #expect(verdict.iosErrors.contains { $0.contains("non_extension_process_rejected") })
    }
}

@Suite("078-bdd Tokenizer, State Reuse, Mac GPU Signals, Caps, and Hardware Record")
struct QualificationMacAndRecordTests {
    @Test(
        "@task-078 @REQ-RUNTIME-PROMPTS B6/B7 tokenizer refusal and state-reuse tolerance enforced"
    )
    func tokenizerMismatchAndStateReuseEnforced() {
        let badTokIOS = QualificationTestFixtures.makePassingIOSRecord(
            tokenizerEvidence: DeviceTokenizerEvidence(
                checkedRowCount: 5,
                allTokenIDsMatchedReference: true,
                digestMismatchRefused: false,
                refusalReason: nil
            )
        )
        let tokVerdict = QualificationEvaluator.evaluate(
            QualificationSuiteBundle(
                iosRecord: badTokIOS,
                macMetalRecord: QualificationTestFixtures.makePassingMacMetalRecord(),
                macCPUReferenceRecord: QualificationTestFixtures.makePassingMacCPURecord()
            )
        )
        #expect(!tokVerdict.iosQualified)
        #expect(tokVerdict.iosErrors.contains { $0.contains("B6:") })

        let badReuseIOS = QualificationTestFixtures.makePassingIOSRecord(
            stateReuseEvidence: DeviceStateReuseEvidence(
                mode: "sequence_copy",
                comparedPromptCount: 6,
                maxAbsProbabilityDiff: 0.015,
                allFinite: true
            )
        )
        let reuseVerdict = QualificationEvaluator.evaluate(
            QualificationSuiteBundle(
                iosRecord: badReuseIOS,
                macMetalRecord: QualificationTestFixtures.makePassingMacMetalRecord(),
                macCPUReferenceRecord: QualificationTestFixtures.makePassingMacCPURecord()
            )
        )
        #expect(!reuseVerdict.iosQualified)
        #expect(reuseVerdict.iosErrors.contains { $0.contains("B7/MODEL-05") })
    }

    // MARK: - B8 & B9: Mac GPU execution, probe isolation, and stop-for-owner-choice

    @Test("@task-078 @REQ-EFFICIENCY B8 rejects latency rows taken from cb_eval probe cases")
    func macProbeCaseIsolationRejected() {
        var macMetal = QualificationTestFixtures.makePassingMacMetalRecord()
        var comps = macMetal.completions
        let orig = comps[0]
        let pollutedRows = orig.latencyRows.map { row in
            QuestionCountLatencyRow(
                questionCount: row.questionCount,
                fixtureProfile: row.fixtureProfile,
                stateLengthKind: row.stateLengthKind,
                p50ItemMS: row.p50ItemMS,
                p95ItemMS: row.p95ItemMS,
                prefillP50MS: row.prefillP50MS,
                prefillP95MS: row.prefillP95MS,
                perQuestionP50MS: row.perQuestionP50MS,
                perQuestionP95MS: row.perQuestionP95MS,
                placementProbeEnabled: row.questionCount == 3
            )
        }
        comps[0] = FreshProcessCompletion(
            runIndex: orig.runIndex,
            pid: orig.pid,
            processRole: orig.processRole,
            placementProbeEnabled: false,
            idleBaselineBytes: orig.idleBaselineBytes,
            peakFootprintBytes: orig.peakFootprintBytes,
            kernelLimitBytes: orig.kernelLimitBytes,
            loadMS: orig.loadMS,
            steps: orig.steps,
            latencyRows: pollutedRows,
            mtlDecodeGPUTimeMS: orig.mtlDecodeGPUTimeMS,
            mtlIdlePreGPUTimeMS: orig.mtlIdlePreGPUTimeMS,
            mtlIdlePostGPUTimeMS: orig.mtlIdlePostGPUTimeMS,
            optionProbabilities: orig.optionProbabilities
        )
        macMetal = QualificationTestFixtures.replaceCompletions(macMetal, comps)
        let verdict = QualificationEvaluator.evaluate(
            QualificationSuiteBundle(
                iosRecord: QualificationTestFixtures.makePassingIOSRecord(),
                macMetalRecord: macMetal,
                macCPUReferenceRecord: QualificationTestFixtures.makePassingMacCPURecord()
            )
        )
        #expect(!verdict.macQualified)
        #expect(verdict.macErrors.contains { $0.contains("probe_case_isolation_violated") })
    }

    @Test(
        "@task-078 @REQ-EFFICIENCY B9 missing GPU signal, Metal>=CPU p95, or >0.01 diff stops Mac"
    )
    func macStopConditionsKeepShippedBuildMetal() {
        let missingSignalVerdict = QualificationEvaluator.evaluate(
            QualificationSuiteBundle(
                iosRecord: QualificationTestFixtures.makePassingIOSRecord(),
                macMetalRecord: QualificationTestFixtures.makePassingMacMetalRecord(
                    includePlacement: false
                ),
                macCPUReferenceRecord: QualificationTestFixtures.makePassingMacCPURecord()
            )
        )
        #expect(!missingSignalVerdict.macQualified)
        #expect(missingSignalVerdict.macReleaseStoppedForOwnerChoice)
        #expect(!missingSignalVerdict.shouldSwitchShippedMacBuild)

        let slowMetalVerdict = QualificationEvaluator.evaluate(
            QualificationSuiteBundle(
                iosRecord: QualificationTestFixtures.makePassingIOSRecord(),
                macMetalRecord: QualificationTestFixtures.makePassingMacMetalRecord(
                    latencyScale: 3.0
                ),
                macCPUReferenceRecord: QualificationTestFixtures.makePassingMacCPURecord(
                    latencyScale: 3.0
                )
            )
        )
        #expect(!slowMetalVerdict.macQualified)
        #expect(slowMetalVerdict.macReleaseStoppedForOwnerChoice)
        #expect(!slowMetalVerdict.shouldSwitchShippedMacBuild)
        #expect(slowMetalVerdict.macErrors.contains { $0.contains("metal_not_faster_than_cpu") })

        let driftedVerdict = QualificationEvaluator.evaluate(
            QualificationSuiteBundle(
                iosRecord: QualificationTestFixtures.makePassingIOSRecord(),
                macMetalRecord: QualificationTestFixtures.makePassingMacMetalRecord(
                    probOffset: 0.025
                ),
                macCPUReferenceRecord: QualificationTestFixtures.makePassingMacCPURecord()
            )
        )
        #expect(!driftedVerdict.macQualified)
        #expect(driftedVerdict.macReleaseStoppedForOwnerChoice)
        #expect(!driftedVerdict.shouldSwitchShippedMacBuild)
        #expect(driftedVerdict.macErrors.contains { $0.contains("B9/MODEL-05") })
    }

    @Test("@task-078 A2 verifyCapsNotRaised rejects any raised cap")
    func capsCannotBeRaised() {
        #expect(
            QualificationEvaluator.verifyCapsNotRaised(
                beforeIOSArtifactMiB: 572,
                afterIOSArtifactMiB: 572,
                beforeMacArtifactMiB: 858,
                afterMacArtifactMiB: 858
            ).isEmpty
        )
        let errs = QualificationEvaluator.verifyCapsNotRaised(
            beforeIOSArtifactMiB: 572,
            afterIOSArtifactMiB: 600,
            beforeMacArtifactMiB: 858,
            afterMacArtifactMiB: 858,
            beforeIOSPeakCapMiB: 124.0,
            afterIOSPeakCapMiB: 130.0
        )
        #expect(errs.count == 2)
    }

    @Test("@task-078 committed 2026-12-29 physical-device record passes evaluator and MiB rules")
    func committedPhysicalQualificationRecordPassesAllGates() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let recordDir =
            root
            .appendingPathComponent("docs/measurements/2026-12-29-decision-runtime-qualification")
        let bundleData = try Data(contentsOf: recordDir.appendingPathComponent("bundle.json"))
        let bundle = try JSONDecoder().decode(QualificationSuiteBundle.self, from: bundleData)
        let verdict = QualificationEvaluator.evaluate(bundle)
        #expect(verdict.allQualified)
        #expect(verdict.iosErrors.isEmpty)
        #expect(verdict.macErrors.isEmpty)
        #expect(!verdict.macReleaseStoppedForOwnerChoice)
        #expect((verdict.iosMaxPeakMiB ?? 999.0) <= 124.0)
        #expect((verdict.macMaxPeakMiB ?? 999.0) <= 730.0)
        #expect((verdict.macMetalVsCPUMaxAbsDiff ?? 1.0) <= 0.01)

        let markdown = try String(
            contentsOf: recordDir.appendingPathComponent("index.md"),
            encoding: .utf8
        )
        let mibViolations = MemoryContractValidator.validateBenchMarkdownReport(markdown)
        #expect(mibViolations.isEmpty)
    }

    @Test("@task-078 @REQ-EFFICIENCY enforces iOS PERF-10 and per-state/all-run Mac B9 checks")
    func tightenedEvaluatorRejectsIOSLatencyAndMacPerStateOrRun2Drift() {
        var slowIOS = QualificationTestFixtures.makePassingIOSRecord()
        var iosComps = slowIOS.completions
        iosComps[0] = QualificationTestFixtures.makeCompletion(
            QualificationTestFixtures.CompletionSpec(
                runIndex: 1,
                pid: 3001,
                role: .safariWebExtensionHandler,
                questionCounts: [0, 1, 3],
                peakBytes: 108 * 1_048_576,
                kernelLimitBytes: 180 * 1_048_576,
                latencyScale: 25.0
            )
        )
        slowIOS = QualificationTestFixtures.replaceCompletions(slowIOS, iosComps)
        let iosVerdict = QualificationEvaluator.evaluate(
            QualificationSuiteBundle(
                iosRecord: slowIOS,
                macMetalRecord: QualificationTestFixtures.makePassingMacMetalRecord(),
                macCPUReferenceRecord: QualificationTestFixtures.makePassingMacCPURecord()
            )
        )
        #expect(!iosVerdict.iosQualified)
        #expect(iosVerdict.iosErrors.contains { $0.contains("PERF-10:") })

        var driftedMac = QualificationTestFixtures.makePassingMacMetalRecord()
        var macComps = driftedMac.completions
        macComps[1] = QualificationTestFixtures.makeCompletion(
            QualificationTestFixtures.CompletionSpec(
                runIndex: 2,
                pid: 4002,
                role: .macosPersistentXPCFromAppex,
                questionCounts: [0, 1, 3, 9],
                peakBytes: 225 * 1_048_576,
                kernelLimitBytes: 1000 * 1_048_576,
                mtlDecodeMS: 215.0,
                mtlIdlePreMS: 0.0,
                mtlIdlePostMS: 0.0,
                probs: [[0.20, 0.75, 0.05]]
            )
        )
        driftedMac = QualificationTestFixtures.replaceCompletions(driftedMac, macComps)
        let macVerdict = QualificationEvaluator.evaluate(
            QualificationSuiteBundle(
                iosRecord: QualificationTestFixtures.makePassingIOSRecord(),
                macMetalRecord: driftedMac,
                macCPUReferenceRecord: QualificationTestFixtures.makePassingMacCPURecord()
            )
        )
        #expect(!macVerdict.macQualified)
        #expect(macVerdict.macErrors.contains { $0.contains("B9/MODEL-05") })
    }
}
