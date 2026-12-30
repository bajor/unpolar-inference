import DecisionContract
import Foundation
import QualificationHarness
import Testing

@Suite("078p-bdd iOS Real-Load Jetsam & mmap Qualification")
struct IOSRealLoadQualificationTests {
    @Test("@task-078p @REQ-EFFICIENCY B1/A1 serializes all required fields in JSON and Markdown")
    func b1ReportSerializerEmitsAllRequiredFieldsAndBinaryMiB() throws {
        let telemetry = makePassingTelemetry()
        let report = IOSRealLoadReportSerializer.buildReport(from: telemetry)
        #expect(report.gatePassed)
        #expect(report.violations.isEmpty)

        let json = try IOSRealLoadReportSerializer.renderJSON(report)
        let markdown = IOSRealLoadReportSerializer.renderMarkdown(report)

        let requiredFields = [
            "phys_footprint_peak_mib",
            "cap_headroom_mib",
            "jetsam_headroom_mib",
            "ru_majflt_delta",
            "task_pageins_delta",
            "prefill_p50_ms",
            "prefill_p95_ms",
            "per_question_p50_ms",
            "per_question_p95_ms",
        ]
        for field in requiredFields {
            #expect(json.contains("\"\(field)\""), "Missing \(field) in JSON")
            #expect(markdown.contains(field), "Missing \(field) in Markdown")
        }

        // A1: binary MiB (1 MiB = 1,048,576 B) + explicit headroom formulas.
        let expectedPeak = MiB(bytes: telemetry.physFootprintPeakBytes).rawValue
        #expect(abs(report.physFootprintPeakMiB - expectedPeak) < 0.015)
        #expect(abs(report.capHeadroomMiB - (124.0 - report.physFootprintPeakMiB)) < 0.02)
        #expect(abs(report.jetsamHeadroomMiB - (180.0 - report.physFootprintPeakMiB)) < 0.02)
        #expect(MemoryContractValidator.validateBenchJSONReport(json).isEmpty)
        #expect(MemoryContractValidator.validateBenchMarkdownReport(markdown).isEmpty)
    }

    @Test("@task-078p @REQ-EFFICIENCY B1 seeded deviation: omitted ru_majflt_delta fails loudly")
    func b1SeededDeviationOmittedMajorFaultsFails() throws {
        let telemetry = makePassingTelemetry(ruMajfltDelta: nil)
        let report = IOSRealLoadReportSerializer.buildReport(from: telemetry)
        #expect(!report.gatePassed)
        #expect(
            report.violations.contains {
                $0.contains("missing_telemetry_field") && $0.contains("ru_majflt_delta")
            }
        )
    }

    @Test(
        "@task-078p @REQ-EFFICIENCY @REQ-RUNTIME-PROMPTS B2 rejects peak>=115, Jetsam, <20 posts, <12 tabs"
    )
    func b2GateValidatorRejectsViolatedCriteriaAndSeededDeviations() {
        let peakAtBoundary = makePassingTelemetry(peakBytes: 115 * 1_048_576)
        let boundaryViolations = IOSRealLoadGateEvaluator.evaluate(peakAtBoundary)
        #expect(
            boundaryViolations.contains {
                if case .peakFootprintExceeded = $0 { return true }
                return false
            }
        )

        // Seeded deviation: peak_mib = 115.2 must fail B2.
        let peakSeededBytes = UInt64((115.2 * 1_048_576.0).rounded())
        let seededPeak = makePassingTelemetry(peakBytes: peakSeededBytes)
        let seededReport = IOSRealLoadReportSerializer.buildReport(from: seededPeak)
        #expect(!seededReport.gatePassed)
        #expect(seededReport.violations.contains { $0.contains("peak_mib_exceeded") })

        let jetsamKill = makePassingTelemetry(jetsamKills: 1)
        let jetsamViolations = IOSRealLoadGateEvaluator.evaluate(jetsamKill)
        #expect(jetsamViolations.contains(.jetsamKillsDetected(count: 1)))

        let tooFewPosts = makePassingTelemetry(postCount: 19)
        let postViolations = IOSRealLoadGateEvaluator.evaluate(tooFewPosts)
        #expect(postViolations.contains(.insufficientPosts(actual: 19, minimum: 20)))

        let tooFewTabs = makePassingTelemetry(safariTabsOpen: 11)
        let tabViolations = IOSRealLoadGateEvaluator.evaluate(tooFewTabs)
        #expect(tabViolations.contains(.insufficientSafariTabs(actual: 11, minimum: 12)))

        let appProcess = makePassingTelemetry(processRole: .appProcess)
        let roleViolations = IOSRealLoadGateEvaluator.evaluate(appProcess)
        #expect(roleViolations.contains(.nonExtensionProcess(actual: .appProcess)))
    }

    @Test("@task-078p @REQ-EFFICIENCY A1 rejects decimal MB conversion and non-MiB units")
    func a1RejectsDecimalMBConversionAndNonMiBUnit() {
        let decimalMiB = Double(113_674_392) / 1_000_000.0
        let wrongConversion = makePassingTelemetry(
            peakBytes: 113_674_392,
            reportedPeakMiB: decimalMiB
        )
        let violations = IOSRealLoadGateEvaluator.evaluate(wrongConversion)
        #expect(
            violations.contains {
                if case .decimalByteConversionDetected = $0 { return true }
                return false
            }
        )

        let wrongUnit = makePassingTelemetry(memoryUnit: "MB")
        let unitViolations = IOSRealLoadGateEvaluator.evaluate(wrongUnit)
        #expect(unitViolations.contains(.nonBinaryMemoryUnit(actual: "MB")))
    }

    @Test("@task-078p @REQ-EFFICIENCY A2 keeps PERF-08 mmap without mlock or weight repacking")
    func a2ContractEnvelopePreservesMmapWithoutMlockOrRepack() throws {
        let spec = ProfileContractSpec.defaultR1Spec(for: .iosDecision)
        #expect(spec.envelope.loadMode == "mmap")
        #expect(!spec.envelope.useExtraBufts)
        #expect(spec.envelope.metal == .forbidden)
        #expect(spec.envelope.sequencesPerDecode == 1)
        #expect(spec.envelope.stateReuse == .sequenceCopy)
        let settings = try RuntimeSettings.build(
            for: .iosDecision,
            slice: .iosArm64,
            envelope: spec.envelope
        )
        #expect(settings.loadMode == .mmap)
        #expect(!settings.useExtraBufts)
        #expect(settings.gpuOffload == nil)
    }

    @Test(
        "@task-078p @REQ-EFFICIENCY B1/B2 bench CLI evaluate-ios-real-load exits 0 on pass and 1 on fail"
    )
    func benchCLIEvaluateIOSRealLoadPassAndFail() throws {
        let binURL = URL(fileURLWithPath: try RepositoryFixture.decisionsBinaryPath())
            .deletingLastPathComponent()
            .appendingPathComponent("bench")
            .path
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("078p-cli-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]

        let passIn = tempDir.appendingPathComponent("pass-input.json")
        let passJSON = tempDir.appendingPathComponent("pass-report.json")
        let passMD = tempDir.appendingPathComponent("pass-index.md")
        try encoder.encode(makePassingTelemetry()).write(to: passIn)

        let passRun = try RepositoryFixture.run(
            binURL,
            arguments: [
                "evaluate-ios-real-load",
                "--input", passIn.path,
                "--out-json", passJSON.path,
                "--out-md", passMD.path,
            ],
            in: tempDir
        )
        #expect(passRun.status == 0)
        #expect(FileManager.default.fileExists(atPath: passJSON.path))
        #expect(FileManager.default.fileExists(atPath: passMD.path))

        let failIn = tempDir.appendingPathComponent("fail-input.json")
        try encoder.encode(makePassingTelemetry(peakBytes: 116 * 1_048_576)).write(to: failIn)
        let failRun = try RepositoryFixture.run(
            binURL,
            arguments: ["evaluate-ios-real-load", "--input", failIn.path],
            in: tempDir
        )
        #expect(failRun.status == 1)
        #expect(failRun.stderr.contains("peak_mib_exceeded"))
    }

    @Test(
        "@task-078p @REQ-EFFICIENCY B3 committed 2026-12-30 iPad Air M3 real-load record passes gate"
    )
    func b3CommittedPhysicalRealLoadRecordPassesAllGates() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let recordDir =
            root.appendingPathComponent("docs/measurements/2026-12-30-ios-real-load-qualification")
        let telemetryData = try Data(contentsOf: recordDir.appendingPathComponent("telemetry.json"))
        let telemetry = try JSONDecoder().decode(
            IOSRealLoadSessionTelemetry.self,
            from: telemetryData
        )
        let report = IOSRealLoadReportSerializer.buildReport(from: telemetry)
        #expect(report.gatePassed)
        #expect(report.violations.isEmpty)
        #expect(report.jetsamKills == 0)
        #expect(report.unmatchedTerminations == 0)
        #expect(report.physFootprintPeakMiB < 115.0)
        #expect(report.safariTabsOpen >= 12)
        #expect(report.postCount >= 20)

        let reportJSON = try String(
            contentsOf: recordDir.appendingPathComponent("report.json"),
            encoding: .utf8
        )
        let markdown = try String(
            contentsOf: recordDir.appendingPathComponent("index.md"),
            encoding: .utf8
        )
        #expect(MemoryContractValidator.validateBenchJSONReport(reportJSON).isEmpty)
        #expect(MemoryContractValidator.validateBenchMarkdownReport(markdown).isEmpty)
    }
}

extension IOSRealLoadQualificationTests {
    fileprivate func makePassingItems(
        count: Int,
        peakBytes: UInt64,
        peakMiB: Double
    ) -> [IOSRealLoadItemTelemetry] {
        (1...count).map { idx in
            let filters = 3 + ((idx - 1) % 3)
            let currentBytes = peakBytes - 524_288
            let currentMiB = (MiB(bytes: currentBytes).rawValue * 100.0).rounded() / 100.0
            return IOSRealLoadItemTelemetry(
                itemIndex: idx,
                stateKey: idx % 2 == 0 ? "window_pl" : "median_en",
                filterCount: filters,
                physFootprintBytes: currentBytes,
                physFootprintMiB: currentMiB,
                physFootprintPeakBytes: peakBytes,
                physFootprintPeakMiB: peakMiB,
                ruMajfltDelta: idx == 1 ? 120 : 0,
                taskPageinsDelta: idx == 1 ? 120 : 0,
                prefillMS: 610.0,
                perQuestionMS: Array(repeating: 185.0, count: filters - 1),
                itemTotalMS: 610.0 + Double(filters) * 185.0,
                stateReuseHits: filters - 1,
                allFinite: true
            )
        }
    }

    fileprivate func makePassingTelemetry(
        peakBytes: UInt64 = 113_674_392,
        reportedPeakMiB: Double? = nil,
        memoryUnit: String = "MiB",
        processRole: QualificationProcessRole = .safariWebExtensionHandler,
        safariTabsOpen: Int = 14,
        postCount: Int = 20,
        jetsamKills: Int = 0,
        ruMajfltDelta: UInt64? = 35_071
    ) -> IOSRealLoadSessionTelemetry {
        let computedMiB = (MiB(bytes: peakBytes).rawValue * 100.0).rounded() / 100.0
        let peakMiB = reportedPeakMiB ?? computedMiB
        let items = makePassingItems(count: postCount, peakBytes: peakBytes, peakMiB: peakMiB)
        return IOSRealLoadSessionTelemetry(
            measuredAtUTC: "2026-12-30T12:00:00Z",
            processRole: processRole,
            hardwareModel: "iPad15,3",
            marketingName: "iPad Air 11-inch (M3)",
            deviceRAMGiB: 8,
            osVersion: "27.2.1",
            osBuild: "24B156",
            pid: 5100,
            memoryUnit: memoryUnit,
            capMiB: 124.0,
            kernelLimitMiB: 180.0,
            safariTabsOpen: safariTabsOpen,
            postCount: postCount,
            minFilterCount: 3,
            maxFilterCount: 5,
            idleBaselineBytes: 2_936_012,
            afterLoadBytes: 73_096_000,
            physFootprintPeakBytes: peakBytes,
            physFootprintPeakMiB: peakMiB,
            afterUnloadBytes: 6_312_000,
            loadMS: 640.0,
            ruMajfltDelta: ruMajfltDelta,
            taskPageinsDelta: 35_071,
            duringPostsRuMajfltDelta: 120,
            duringPostsTaskPageinsDelta: 120,
            prefillP50MS: 610.0,
            prefillP95MS: 920.0,
            perQuestionP50MS: 185.0,
            perQuestionP95MS: 225.0,
            crashLogAudit: IOSRealLoadCrashLogAudit(
                jetsamKills: jetsamKills,
                unmatchedTerminations: 0,
                inFlightMarkerCleared: true,
                preRunLogCount: 78,
                postRunLogCount: 78,
                newCrashLogs: []
            ),
            items: items
        )
    }
}
