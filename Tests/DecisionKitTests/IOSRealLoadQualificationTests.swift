import DecisionContract
import Foundation
import QualificationHarness
import Testing

@Suite("078p-bdd iOS Real-Load Jetsam & mmap Qualification")
struct IOSRealLoadQualificationTests {
    @Test("@task-078p @REQ-EFFICIENCY B1/A1 serializes all required top-level fields in JSON & MD")
    func b1ReportSerializerEmitsAllRequiredFieldsAndBinaryMiB() throws {
        let telemetry = makePassingTelemetry()
        let report = IOSRealLoadReportSerializer.buildReport(from: telemetry)
        #expect(report.gatePassed)
        #expect(report.violations.isEmpty)

        let json = try IOSRealLoadReportSerializer.renderJSON(report)
        let markdown = IOSRealLoadReportSerializer.renderMarkdown(report)

        let parsed = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]
        let root = try #require(parsed)
        let requiredTopLevelKeys = [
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
        for key in requiredTopLevelKeys {
            #expect(root[key] != nil, "Missing top-level \(key) in JSON")
            #expect(!(root[key] is NSNull), "Null top-level \(key) in JSON")
        }
        #expect((root["ru_majflt_delta"] as? Int) == 35_071)
        #expect((root["task_pageins_delta"] as? Int) == 35_071)

        // Verify Markdown session summary table explicitly carries session-level fault metrics.
        #expect(markdown.contains("| `ru_majflt_delta` (session) | `35071` | required |"))
        #expect(markdown.contains("| `task_pageins_delta` (session) | `35071` | required |"))
        #expect(markdown.contains("`prefill_p50_ms` / `prefill_p95_ms`"))
        #expect(markdown.contains("`per_question_p50_ms` / `per_question_p95_ms`"))

        let expectedPeak = MiB(bytes: telemetry.physFootprintPeakBytes).rawValue
        #expect(abs(report.physFootprintPeakMiB - expectedPeak) < 0.015)
        #expect(abs(report.capHeadroomMiB - (124.0 - report.physFootprintPeakMiB)) < 0.02)
        #expect(abs(report.jetsamHeadroomMiB - (180.0 - report.physFootprintPeakMiB)) < 0.02)
        #expect(MemoryContractValidator.validateBenchJSONReport(json).isEmpty)
        #expect(MemoryContractValidator.validateBenchMarkdownReport(markdown).isEmpty)
    }

    @Test("@task-078p @REQ-EFFICIENCY B1 seeded deviation: omitted session ru_majflt_delta fails")
    func b1SeededDeviationOmittedMajorFaultsFails() throws {
        let baseData = try JSONEncoder().encode(makePassingTelemetry())
        var rawDict = try #require(
            JSONSerialization.jsonObject(with: baseData) as? [String: Any]
        )
        rawDict.removeValue(forKey: "ru_majflt_delta")
        let mutatedData = try JSONSerialization.data(withJSONObject: rawDict)
        let decoded = try JSONDecoder().decode(IOSRealLoadSessionTelemetry.self, from: mutatedData)
        let report = IOSRealLoadReportSerializer.buildReport(from: decoded)
        #expect(!report.gatePassed)
        #expect(
            report.violations.contains {
                $0.contains("missing_telemetry_field") && $0.contains("ru_majflt_delta")
            }
        )
    }

    @Test(
        "@task-078p @REQ-EFFICIENCY @REQ-RUNTIME-PROMPTS B2 enforces peak<115, Jetsam=0, tabs, posts"
    )
    func b2GateValidatorRejectsViolatedCriteriaAndSeededDeviations() {
        // Exact byte cutoff before rounding: 114.998 MiB passes, 115.000 MiB & 115.2 MiB fail.
        let justUnderBytes: UInt64 = 115 * 1_048_576 - 2_048
        let justUnder = makePassingTelemetry(peakBytes: justUnderBytes)
        #expect(IOSRealLoadGateEvaluator.evaluate(justUnder).isEmpty)

        let atBoundary = makePassingTelemetry(peakBytes: 115 * 1_048_576)
        #expect(
            IOSRealLoadGateEvaluator.evaluate(atBoundary).contains {
                if case .peakFootprintExceeded = $0 { return true }
                return false
            }
        )

        let seededPeak = makePassingTelemetry(peakBytes: UInt64((115.2 * 1_048_576.0).rounded()))
        let seededReport = IOSRealLoadReportSerializer.buildReport(from: seededPeak)
        #expect(!seededReport.gatePassed)
        #expect(seededReport.violations.contains { $0.contains("peak_mib_exceeded") })

        #expect(
            IOSRealLoadGateEvaluator.evaluate(makePassingTelemetry(jetsamKills: 1))
                .contains(.jetsamKillsDetected(count: 1))
        )
        #expect(
            IOSRealLoadGateEvaluator.evaluate(makePassingTelemetry(postCount: 19))
                .contains(.insufficientPosts(actual: 19, minimum: 20))
        )
        #expect(
            IOSRealLoadGateEvaluator.evaluate(makePassingTelemetry(safariTabsOpen: 11))
                .contains(.invalidSafariTabCount(actual: 11, minTabs: 12, maxTabs: 15))
        )
        #expect(
            IOSRealLoadGateEvaluator.evaluate(makePassingTelemetry(safariTabsOpen: 16))
                .contains(.invalidSafariTabCount(actual: 16, minTabs: 12, maxTabs: 15))
        )
        #expect(
            IOSRealLoadGateEvaluator.evaluate(makePassingTelemetry(processRole: .appProcess))
                .contains(.nonExtensionProcess(actual: .appProcess))
        )
    }

    @Test("@task-078p @REQ-EFFICIENCY B3 rejects <3 fresh PIDs, failed UI test, bad workload items")
    func b3RejectsInsufficientPIDsFailedUITestUnreadableLogsAndBadItems() {
        let onePID = makePassingTelemetry(freshRunCount: 1)
        #expect(
            IOSRealLoadGateEvaluator.evaluate(onePID)
                .contains(.insufficientFreshPIDCompletions(actual: 1, required: 3))
        )

        let failedUI = makePassingTelemetry(uiTestPassed: false)
        #expect(IOSRealLoadGateEvaluator.evaluate(failedUI).contains(.uiTestFailed))

        let unreadable = makePassingTelemetry(unreadableLogs: ["JetsamEvent-bad.ips"])
        #expect(
            IOSRealLoadGateEvaluator.evaluate(unreadable)
                .contains(.unreadableCrashLogsDetected(count: 1))
        )

        let badFilterItems = makePassingTelemetry(overrideItemFilterCount: 1)
        let badFilterViolations = IOSRealLoadGateEvaluator.evaluate(badFilterItems)
        #expect(
            badFilterViolations.contains(.itemFilterCountOutOfRange(itemIndex: 1, filterCount: 1))
        )
    }

    @Test("@task-078p @REQ-EFFICIENCY B1/B3 rejects zero peak, empty per_question_ms, weak reuse")
    func b1RejectsZeroPeakAndMissingPerQuestionTimings() {
        let zeroPeak = makePassingTelemetry(peakBytes: 0, reportedPeakMiB: 0.0)
        #expect(
            IOSRealLoadGateEvaluator.evaluate(zeroPeak)
                .contains(.missingRequiredTelemetryField(field: "phys_footprint_peak_bytes"))
        )

        let emptyPerQ = makePassingTelemetry(overridePerQuestionMS: [])
        #expect(
            IOSRealLoadGateEvaluator.evaluate(emptyPerQ)
                .contains(.missingRequiredTelemetryField(field: "items[1].per_question_ms"))
        )

        let zeroPrefill = makePassingTelemetry(overridePrefillMS: 0.0)
        #expect(
            IOSRealLoadGateEvaluator.evaluate(zeroPrefill)
                .contains(.invalidLatencyMetric(field: "items[1].prefill_ms", value: 0.0))
        )

        let weakReuse = makePassingTelemetry(overrideReuseHits: 2)
        #expect(
            IOSRealLoadGateEvaluator.evaluate(weakReuse)
                .contains(
                    .missingSequenceCopyReuse(itemIndex: 1, expectedMinHits: 3, actualHits: 2)
                )
        )

        let missingStart = makePassingTelemetry(overrideRunStartMicros: [nil, 2_000_000, 3_000_000])
        #expect(
            IOSRealLoadGateEvaluator.evaluate(missingStart)
                .contains(.missingOrInvalidProcessStartTime(runIndex: 1, pid: 5101))
        )

        let dupStart = makePassingTelemetry(
            overrideRunStartMicros: [
                1_798_000_000_000_000,
                1_798_000_000_000_000,
                1_798_000_000_000_002,
            ]
        )
        #expect(
            IOSRealLoadGateEvaluator.evaluate(dupStart)
                .contains(.missingOrInvalidProcessStartTime(runIndex: 2, pid: 5102))
        )

        // Lower-peak PID run #2 with 3-only filters (missing 4-5 stress coverage) must fail gate.
        let badLowerPeakRun = makePassingTelemetry(overrideSecondRunFilterCount: 3)
        #expect(
            IOSRealLoadGateEvaluator.evaluate(badLowerPeakRun)
                .contains(.missingStressFilterCoverage)
        )
    }

    @Test("@task-078p @REQ-EFFICIENCY A1/A2 rejects decimal MB and preserves PERF-08 mmap envelope")
    func a1AndA2Checks() throws {
        let decimalMiB = Double(113_674_392) / 1_000_000.0
        let wrongConv = makePassingTelemetry(peakBytes: 113_674_392, reportedPeakMiB: decimalMiB)
        #expect(
            IOSRealLoadGateEvaluator.evaluate(wrongConv).contains {
                if case .decimalByteConversionDetected = $0 { return true }
                return false
            }
        )
        #expect(
            IOSRealLoadGateEvaluator.evaluate(makePassingTelemetry(memoryUnit: "MB"))
                .contains(.nonBinaryMemoryUnit(actual: "MB"))
        )

        let spec = ProfileContractSpec.defaultR1Spec(for: .iosDecision)
        #expect(spec.envelope.loadMode == "mmap")
        #expect(!spec.envelope.useExtraBufts)
        #expect(spec.envelope.metal == .forbidden)
        #expect(spec.envelope.sequencesPerDecode == 1)
        #expect(spec.envelope.stateReuse == .sequenceCopy)
        let settings = try RuntimeSettings.build(
            for: .iosDecision, slice: .iosArm64, envelope: spec.envelope
        )
        #expect(settings.loadMode == .mmap)
        #expect(!settings.useExtraBufts)
        #expect(settings.gpuOffload == nil)
    }

    @Test("@task-078p @REQ-EFFICIENCY B1/B2 bench CLI evaluate-ios-real-load exits 0 pass / 1 fail")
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
                "evaluate-ios-real-load", "--input", passIn.path,
                "--out-json", passJSON.path, "--out-md", passMD.path,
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
}

extension IOSRealLoadQualificationTests {
    @Test(
        "@task-078p @REQ-EFFICIENCY B3 committed 2026-12-30 3-PID iPad Air M3 record passes gate"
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
        #expect(report.freshPIDRuns.count >= 3)
        #expect(Set(report.freshPIDRuns.map(\.pid)).count >= 3)
        #expect(Set(report.freshPIDRuns.compactMap(\.processStartTimeMicros)).count >= 3)
        #expect(report.freshPIDRuns.allSatisfy { $0.items.count >= 20 })
        #expect(report.jetsamKills == 0)
        #expect(report.unmatchedTerminations == 0)
        #expect(report.peakBytes < 115 * 1_048_576)
        #expect((12...15).contains(report.safariTabsOpen))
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

    fileprivate func makePassingItems(
        count: Int, peakBytes: UInt64, peakMiB: Double,
        overrideFilterCount: Int? = nil,
        overridePrefillMS: Double? = nil,
        overridePerQuestionMS: [Double]? = nil,
        overrideReuseHits: Int? = nil
    ) -> [IOSRealLoadItemTelemetry] {
        (1...count).map { idx in
            let filters = overrideFilterCount ?? (3 + ((idx - 1) % 3))
            let currentBytes = peakBytes > 524_288 ? peakBytes - 524_288 : 0
            let currentMiB = (MiB(bytes: currentBytes).rawValue * 100.0).rounded() / 100.0
            let prefill = overridePrefillMS ?? 610.0
            let perQ = overridePerQuestionMS ?? Array(repeating: 185.0, count: filters)
            let reuseHits = overrideReuseHits ?? filters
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
                prefillMS: prefill,
                perQuestionMS: perQ,
                itemTotalMS: prefill + perQ.reduce(0, +),
                stateReuseHits: reuseHits,
                allFinite: true
            )
        }
    }

    fileprivate struct RunFixtureOptions {
        let count: Int
        let peakBytes: UInt64
        let peakMiB: Double
        let tabs: Int
        let posts: Int
        let overrideStartMicros: [Int64?]?
        let overrideSecondRunFilterCount: Int?
    }

    fileprivate func makePassingRuns(
        options: RunFixtureOptions,
        items: [IOSRealLoadItemTelemetry]
    ) -> [IOSRealLoadFreshPIDRun] {
        (1...max(1, options.count)).map { idx in
            let startMicros: Int64?
            if let overrides = options.overrideStartMicros, idx - 1 < overrides.count {
                startMicros = overrides[idx - 1]
            } else {
                startMicros = 1_798_640_000_000_000 + Int64(idx) * 35_000_000
            }
            let runItems: [IOSRealLoadItemTelemetry]
            if idx == 2, let badFilters = options.overrideSecondRunFilterCount {
                runItems = makePassingItems(
                    count: options.posts, peakBytes: options.peakBytes, peakMiB: options.peakMiB,
                    overrideFilterCount: badFilters
                )
            } else {
                runItems = items
            }
            return IOSRealLoadFreshPIDRun(
                runIndex: idx, pid: Int32(5100 + idx), processStartTimeMicros: startMicros,
                safariTabsOpen: options.tabs, postCount: options.posts,
                idleBaselineBytes: 2_936_012, afterLoadBytes: 73_096_000,
                physFootprintPeakBytes: options.peakBytes, physFootprintPeakMiB: options.peakMiB,
                afterUnloadBytes: 6_312_000, loadMS: 640.0,
                ruMajfltDelta: 35_071, taskPageinsDelta: 35_071,
                duringPostsRuMajfltDelta: 120, duringPostsTaskPageinsDelta: 120,
                prefillP50MS: 610.0, prefillP95MS: 920.0,
                perQuestionP50MS: 185.0, perQuestionP95MS: 225.0,
                inFlightMarkerCleared: true, items: runItems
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
        ruMajfltDelta: UInt64? = 35_071,
        freshRunCount: Int = 3,
        uiTestPassed: Bool = true,
        unreadableLogs: [String] = [],
        overrideItemFilterCount: Int? = nil,
        overridePrefillMS: Double? = nil,
        overridePerQuestionMS: [Double]? = nil,
        overrideReuseHits: Int? = nil,
        overrideRunStartMicros: [Int64?]? = nil,
        overrideSecondRunFilterCount: Int? = nil
    ) -> IOSRealLoadSessionTelemetry {
        let computedMiB = (MiB(bytes: peakBytes).rawValue * 100.0).rounded() / 100.0
        let peakMiB = reportedPeakMiB ?? computedMiB
        let items = makePassingItems(
            count: postCount, peakBytes: peakBytes, peakMiB: peakMiB,
            overrideFilterCount: overrideItemFilterCount,
            overridePrefillMS: overridePrefillMS,
            overridePerQuestionMS: overridePerQuestionMS,
            overrideReuseHits: overrideReuseHits
        )
        let runs = makePassingRuns(
            options: RunFixtureOptions(
                count: freshRunCount, peakBytes: peakBytes, peakMiB: peakMiB,
                tabs: safariTabsOpen, posts: postCount,
                overrideStartMicros: overrideRunStartMicros,
                overrideSecondRunFilterCount: overrideSecondRunFilterCount
            ),
            items: items
        )
        return IOSRealLoadSessionTelemetry(
            measuredAtUTC: "2026-12-30T12:00:00Z",
            sourceCommit: "9aab27da05ff42c1b8c378a5cbe4fb8821b66571",
            runtimeBinarySHA256: "05b1df33d1a5803a510b80b69fd70a79ff8d0a28875d138f4b7147e4ce9411a4",
            modelSHA256: "ba99856d723aa132568e8959fef94f52ba60a7cce51042c0b255d2c2ef3dd89e",
            processRole: processRole, hardwareModel: "iPad15,3",
            marketingName: "iPad Air 11-inch (M3)", deviceRAMGiB: 8,
            osVersion: "27.2.1", osBuild: "24B156", pid: 5101,
            processStartTimeMicros: 1_798_640_035_000_000, memoryUnit: memoryUnit,
            capMiB: 124.0, kernelLimitMiB: 180.0, safariTabsOpen: safariTabsOpen,
            postCount: postCount, minFilterCount: 3, maxFilterCount: 5,
            idleBaselineBytes: 2_936_012, afterLoadBytes: 73_096_000,
            physFootprintPeakBytes: peakBytes, physFootprintPeakMiB: peakMiB,
            afterUnloadBytes: 6_312_000, loadMS: 640.0, ruMajfltDelta: ruMajfltDelta,
            taskPageinsDelta: 35_071, duringPostsRuMajfltDelta: 120,
            duringPostsTaskPageinsDelta: 120, prefillP50MS: 610.0, prefillP95MS: 920.0,
            perQuestionP50MS: 185.0, perQuestionP95MS: 225.0,
            crashLogAudit: IOSRealLoadCrashLogAudit(
                jetsamKills: jetsamKills, unmatchedTerminations: 0,
                inFlightMarkerCleared: true, uiTestPassed: uiTestPassed,
                preRunLogCount: 72, postRunLogCount: 72,
                newCrashLogs: [], unreadableCrashLogs: unreadableLogs
            ),
            freshPIDRuns: runs, items: items
        )
    }
}
