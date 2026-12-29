import BasalRuntime
import DecisionContract
import Foundation
import ModelAdmission

/// Loaded fixture suite parsed from bundled `qualification-fixtures.json` with zero static state.
struct LoadedQualificationFixtures: Sendable {
    struct QuestionSpec: Sendable {
        let id: String
        let question: String
        let answers: [String]
    }

    struct Format2TypeSpec: Sendable {
        let id: String
        let kind: Format2QuestionKind
        let language: Format2Language
        let stateKey: String
        let question: String
        let answers: [String]
    }

    let states: [String: String]
    let typicalQuestions: [QuestionSpec]
    let worstCasePLQuestions: [QuestionSpec]
    let format2TypeFixtures: [Format2TypeSpec]

    static func load(from url: URL) throws -> LoadedQualificationFixtures {
        let data = try Data(contentsOf: url)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            let states = root["states"] as? [String: String],
            let rawTypical = root["typical_questions"] as? [[String: Any]],
            let rawWorst = root["worst_case_pl_5ans_questions"] as? [[String: Any]],
            let rawF2 = root["format2_type_fixtures"] as? [[String: Any]]
        else {
            throw NSError(
                domain: "QualificationFixtures",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "malformed qualification-fixtures.json"]
            )
        }
        let typical = try rawTypical.map(parseQuestion)
        let worst = try rawWorst.map(parseQuestion)
        let f2 = try rawF2.map(parseFormat2Spec)
        return LoadedQualificationFixtures(
            states: states,
            typicalQuestions: typical,
            worstCasePLQuestions: worst,
            format2TypeFixtures: f2
        )
    }

    private static func parseQuestion(_ dict: [String: Any]) throws -> QuestionSpec {
        guard let id = dict["id"] as? String,
            let question = dict["question"] as? String,
            let answers = dict["answers"] as? [String],
            answers.count >= 2
        else {
            throw NSError(
                domain: "QualificationFixtures",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "malformed question spec"]
            )
        }
        return QuestionSpec(id: id, question: question, answers: answers)
    }

    private static func parseFormat2Spec(_ dict: [String: Any]) throws -> Format2TypeSpec {
        guard let id = dict["id"] as? String,
            let kindRaw = dict["kind"] as? String,
            let kind = Format2QuestionKind(rawValue: kindRaw),
            let langRaw = dict["language"] as? String,
            let lang = Format2Language(rawValue: langRaw),
            let stateKey = dict["state_key"] as? String,
            let question = dict["question"] as? String,
            let answers = dict["answers"] as? [String]
        else {
            throw NSError(
                domain: "QualificationFixtures",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "malformed format2 type fixture"]
            )
        }
        return Format2TypeSpec(
            id: id,
            kind: kind,
            language: lang,
            stateKey: stateKey,
            question: question,
            answers: answers
        )
    }
}

/// Configuration for one qualification execution inside production `BasalRuntime` (`078`).
struct QualificationRunConfig: Sendable {
    let profile: ModelProfileKind
    let slice: RuntimeSlice
    let processRole: String
    let modelDirectoryURL: URL
    let ggufFilename: String
    let tokenizerFilename: String
    let expectedTokenizerSHA256: SHA256Digest
    let expectedTokenizerBytes: UInt64
    let fixturesURL: URL
    let nCtx: Int
    let nBatch: Int
    let nUbatch: Int
    let nThreads: Int
    let nSeqMax: Int
    let nOutputsMax: Int
    let repetitions: Int
}

/// Production `BasalRuntime` qualification executor shared by macOS `ExtXPC` and iOS `.appex`.
final class QualificationBasalExecutor: @unchecked Sendable {
    private let lock = NSLock()
    private var persistentEngine: BasalRuntime?
    private var persistentTuple: ModelTuple?
    private var sessionBeforeLoadWiredMiB: Double?
    private var sessionMaxStateTokens: Int = 600

    private struct ActiveQualifyRun {
        let runIndex: Int
        let config: QualificationRunConfig
        let includeGPUStats: Bool
        let fixtures: LoadedQualificationFixtures
        let engine: BasalRuntime
        let tuple: ModelTuple
        let maxStateTokens: Int
        let idleSnapshot: KernelMetricsSnapshot
        let idlePreGPU: Double?
        let loadMS: Double
        var steps: [[String: Any]]
        var latencyRows: [[String: Any]]
        var optionProbs: [[Double]]
        var f2TypeRows: [[String: Any]]
        var tokRows: [[String: Any]]
    }

    private var activeQualifyRun: ActiveQualifyRun?

    func runPing(processRole: String) -> [String: Any] {
        [
            "status": "ok",
            "pid": Int(getpid()),
            "processRole": processRole,
            "bundle_id": Bundle.main.bundleIdentifier ?? "unknown",
            "sandbox_container_present":
                ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil,
        ]
    }

    /// Executes one full fresh-PID timed qualification case through production `BasalRuntime`.
    /// Never installs `PlacementEvalProbe` (`B8`).
    func runQualifyCase(
        config: QualificationRunConfig,
        runIndex: Int,
        includeGPUStats: Bool
    ) -> [String: Any] {
        let idle = KernelMetricsSnapshot.capture()
        var steps: [[String: Any]] = [idle.toStepDictionary(step: "idle_handler_baseline")]

        var idlePreGPU: Double?
        if includeGPUStats {
            MetalGPUExecutionStats.reset()
            Thread.sleep(forTimeInterval: 1.0)
            idlePreGPU = MetalGPUExecutionStats.read().gpuTimeMilliseconds
        }

        do {
            let fixtures = try LoadedQualificationFixtures.load(from: config.fixturesURL)
            let (modelDir, tuple, envelope) = try loadDirectoryAndEnvelope(
                config: config,
                stateReuse: .sequenceCopy
            )
            let engine = BasalRuntime()
            let tLoadStart = DispatchTime.now().uptimeNanoseconds
            try engine.load(
                PreparedModelLoadRequest(
                    modelTuple: tuple,
                    modelDirectory: modelDir,
                    envelope: envelope,
                    slice: config.slice,
                    placementProbe: nil
                )
            )
            let loadMS = elapsedMS(since: tLoadStart)
            let afterLoad = KernelMetricsSnapshot.capture()
            steps.append(afterLoad.toStepDictionary(step: "after_model_load"))

            if includeGPUStats {
                MetalGPUExecutionStats.reset()
            }

            let maxStateTokens = Format2StateCapper.defaultMaxStateTokens(
                for: config.profile,
                nCtx: config.nCtx
            )
            let questionCounts = config.profile == .iosDecision ? [0, 1, 3] : [0, 1, 3, 9]
            let wcCounts = config.profile == .iosDecision ? [1, 3] : [1, 3, 9]

            var latencyRows: [[String: Any]] = []
            for stateKey in ["median_pl", "window_pl", "median_en", "window_en"] {
                guard let stateText = fixtures.states[stateKey] else { continue }
                for qCount in questionCounts {
                    let row = try measureShape(
                        engine: engine,
                        tuple: tuple,
                        stateText: stateText,
                        maxStateTokens: maxStateTokens,
                        questions: Array(fixtures.typicalQuestions.prefix(qCount)),
                        fixtureProfile: "typical",
                        stateLengthKind: stateKey,
                        repetitions: qCount == 0 ? 3 : config.repetitions
                    )
                    latencyRows.append(row)
                }
            }

            if let windowPL = fixtures.states["window_pl"] {
                let expandedWC = buildWorstCaseQuestions(
                    fixtures.worstCasePLQuestions,
                    maxCount: wcCounts.max() ?? 3
                )
                for qCount in wcCounts {
                    let row = try measureShape(
                        engine: engine,
                        tuple: tuple,
                        stateText: windowPL,
                        maxStateTokens: maxStateTokens,
                        questions: Array(expandedWC.prefix(qCount)),
                        fixtureProfile: "worst_case_pl_5ans",
                        stateLengthKind: "window_pl",
                        repetitions: 3
                    )
                    latencyRows.append(row)
                }
            }

            let (optionProbs, f2TypeRows, tokRows) = try evaluateAgreementAndTokenizerRows(
                engine: engine,
                tuple: tuple,
                fixtures: fixtures,
                maxStateTokens: maxStateTokens
            )

            let decodeGPU: Double? =
                includeGPUStats ? MetalGPUExecutionStats.read().gpuTimeMilliseconds : nil
            let afterDecode = KernelMetricsSnapshot.capture()
            steps.append(afterDecode.toStepDictionary(step: "after_decode_peak"))

            var idlePostGPU: Double?
            if includeGPUStats {
                MetalGPUExecutionStats.reset()
                Thread.sleep(forTimeInterval: 1.0)
                idlePostGPU = MetalGPUExecutionStats.read().gpuTimeMilliseconds
            }

            engine.unload()
            let afterUnload = KernelMetricsSnapshot.capture()
            steps.append(afterUnload.toStepDictionary(step: "after_unload"))

            let backends = LiveLlamaBackendBoundary().registeredBackends().map {
                ["name": $0.name, "description": $0.description, "type": $0.deviceType.rawValue]
            }
            var payload: [String: Any] = [
                "status": "ok",
                "runIndex": runIndex,
                "pid": Int(getpid()),
                "processRole": config.processRole,
                "placementProbeEnabled": false,
                "idleBaselineBytes": idle.physFootprintBytes,
                "peakFootprintBytes": afterUnload.physFootprintPeakBytes,
                "kernelLimitBytes": idle.kernelLimitBytes,
                "loadMS": KernelMetricsSnapshot.round2(loadMS),
                "steps": steps,
                "latencyRows": latencyRows,
                "retryCount": 0,
                "optionProbabilities": optionProbs,
                "format2TypeResults": f2TypeRows,
                "tokenizerRows": tokRows,
                "registeredBackends": backends,
            ]
            if let decodeGPU { payload["mtlDecodeGPUTimeMS"] = round3(decodeGPU) }
            if let idlePreGPU { payload["mtlIdlePreGPUTimeMS"] = round3(idlePreGPU) }
            if let idlePostGPU { payload["mtlIdlePostGPUTimeMS"] = round3(idlePostGPU) }
            return payload
        } catch {
            return [
                "status": "error",
                "error": String(describing: error),
                "runIndex": runIndex,
                "pid": Int(getpid()),
                "processRole": config.processRole,
                "placementProbeEnabled": false,
                "retryCount": 0,
            ]
        }
    }

    /// Chunked fresh-PID qualification start (keeps each `sendNativeMessage` < 10 s).
    func runQualifyStart(
        config: QualificationRunConfig,
        runIndex: Int,
        includeGPUStats: Bool
    ) -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        activeQualifyRun?.engine.unload()
        activeQualifyRun = nil

        let idle = KernelMetricsSnapshot.capture()
        var steps: [[String: Any]] = [idle.toStepDictionary(step: "idle_handler_baseline")]

        var idlePreGPU: Double?
        if includeGPUStats {
            MetalGPUExecutionStats.reset()
            Thread.sleep(forTimeInterval: 1.0)
            idlePreGPU = MetalGPUExecutionStats.read().gpuTimeMilliseconds
        }

        do {
            let fixtures = try LoadedQualificationFixtures.load(from: config.fixturesURL)
            let (modelDir, tuple, envelope) = try loadDirectoryAndEnvelope(
                config: config,
                stateReuse: .sequenceCopy
            )
            let engine = BasalRuntime()
            let tLoadStart = DispatchTime.now().uptimeNanoseconds
            try engine.load(
                PreparedModelLoadRequest(
                    modelTuple: tuple,
                    modelDirectory: modelDir,
                    envelope: envelope,
                    slice: config.slice,
                    placementProbe: nil
                )
            )
            let loadMS = elapsedMS(since: tLoadStart)
            let afterLoad = KernelMetricsSnapshot.capture()
            steps.append(afterLoad.toStepDictionary(step: "after_model_load"))

            if includeGPUStats {
                MetalGPUExecutionStats.reset()
            }

            let maxStateTokens = Format2StateCapper.defaultMaxStateTokens(
                for: config.profile,
                nCtx: config.nCtx
            )
            activeQualifyRun = ActiveQualifyRun(
                runIndex: runIndex,
                config: config,
                includeGPUStats: includeGPUStats,
                fixtures: fixtures,
                engine: engine,
                tuple: tuple,
                maxStateTokens: maxStateTokens,
                idleSnapshot: idle,
                idlePreGPU: idlePreGPU,
                loadMS: loadMS,
                steps: steps,
                latencyRows: [],
                optionProbs: [],
                f2TypeRows: [],
                tokRows: []
            )
            return [
                "status": "ok",
                "pid": Int(getpid()),
                "processRole": config.processRole,
                "runIndex": runIndex,
                "loadMS": KernelMetricsSnapshot.round2(loadMS),
            ]
        } catch {
            return [
                "status": "error",
                "error": String(describing: error),
                "pid": Int(getpid()),
                "processRole": config.processRole,
                "runIndex": runIndex,
            ]
        }
    }

    /// Evaluates one `(stateKey, fixtureProfile, questionCount)` shape in the active qualification PID.
    func runQualifyShape(
        stateKey: String,
        fixtureProfile: String,
        questionCount: Int,
        repetitions: Int
    ) -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        guard var run = activeQualifyRun else {
            return ["status": "error", "error": "no_active_qualify_run", "pid": Int(getpid())]
        }
        guard let stateText = run.fixtures.states[stateKey] else {
            return ["status": "error", "error": "unknown_state_key:\(stateKey)", "pid": Int(getpid())]
        }
        do {
            let questions: [LoadedQualificationFixtures.QuestionSpec]
            if fixtureProfile == "worst_case_pl_5ans" {
                questions = Array(
                    buildWorstCaseQuestions(
                        run.fixtures.worstCasePLQuestions,
                        maxCount: max(questionCount, 1)
                    ).prefix(questionCount)
                )
            } else {
                questions = Array(run.fixtures.typicalQuestions.prefix(questionCount))
            }
            let row = try measureShape(
                engine: run.engine,
                tuple: run.tuple,
                stateText: stateText,
                maxStateTokens: run.maxStateTokens,
                questions: questions,
                fixtureProfile: fixtureProfile,
                stateLengthKind: stateKey,
                repetitions: questionCount == 0 ? 3 : repetitions
            )
            run.latencyRows.append(row)
            activeQualifyRun = run
            return [
                "status": "ok",
                "pid": Int(getpid()),
                "row": row,
            ]
        } catch {
            return ["status": "error", "error": String(describing: error), "pid": Int(getpid())]
        }
    }

    /// Evaluates agreement option probabilities, format-2 type fixtures, and `TOK-01` token rows.
    func runQualifyAgreement() -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        guard var run = activeQualifyRun else {
            return ["status": "error", "error": "no_active_qualify_run", "pid": Int(getpid())]
        }
        do {
            let (optionProbs, f2Rows, tokRows) = try evaluateAgreementAndTokenizerRows(
                engine: run.engine,
                tuple: run.tuple,
                fixtures: run.fixtures,
                maxStateTokens: run.maxStateTokens
            )
            run.optionProbs = optionProbs
            run.f2TypeRows = f2Rows
            run.tokRows = tokRows
            activeQualifyRun = run
            return [
                "status": "ok",
                "pid": Int(getpid()),
                "optionCount": optionProbs.count,
                "tokRowCount": tokRows.count,
            ]
        } catch {
            return ["status": "error", "error": String(describing: error), "pid": Int(getpid())]
        }
    }

    /// Finalizes the active qualification PID, unloads the model, and emits the complete record.
    func runQualifyFinish() -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        guard var run = activeQualifyRun else {
            return ["status": "error", "error": "no_active_qualify_run", "pid": Int(getpid())]
        }
        activeQualifyRun = nil
        let decodeGPU: Double? =
            run.includeGPUStats ? MetalGPUExecutionStats.read().gpuTimeMilliseconds : nil
        let afterDecode = KernelMetricsSnapshot.capture()
        run.steps.append(afterDecode.toStepDictionary(step: "after_decode_peak"))

        var idlePostGPU: Double?
        if run.includeGPUStats {
            MetalGPUExecutionStats.reset()
            Thread.sleep(forTimeInterval: 1.0)
            idlePostGPU = MetalGPUExecutionStats.read().gpuTimeMilliseconds
        }

        run.engine.unload()
        let afterUnload = KernelMetricsSnapshot.capture()
        run.steps.append(afterUnload.toStepDictionary(step: "after_unload"))

        let backends = LiveLlamaBackendBoundary().registeredBackends().map {
            ["name": $0.name, "description": $0.description, "type": $0.deviceType.rawValue]
        }
        var payload: [String: Any] = [
            "status": "ok",
            "runIndex": run.runIndex,
            "pid": Int(getpid()),
            "processRole": run.config.processRole,
            "placementProbeEnabled": false,
            "idleBaselineBytes": run.idleSnapshot.physFootprintBytes,
            "peakFootprintBytes": afterUnload.physFootprintPeakBytes,
            "kernelLimitBytes": run.idleSnapshot.kernelLimitBytes,
            "loadMS": KernelMetricsSnapshot.round2(run.loadMS),
            "steps": run.steps,
            "latencyRows": run.latencyRows,
            "retryCount": 0,
            "optionProbabilities": run.optionProbs,
            "format2TypeResults": run.f2TypeRows,
            "tokenizerRows": run.tokRows,
            "registeredBackends": backends,
        ]
        if let decodeGPU { payload["mtlDecodeGPUTimeMS"] = round3(decodeGPU) }
        if let idlePre = run.idlePreGPU { payload["mtlIdlePreGPUTimeMS"] = round3(idlePre) }
        if let idlePostGPU { payload["mtlIdlePostGPUTimeMS"] = round3(idlePostGPU) }
        return payload
    }

    /// Dedicated `cb_eval` placement pass (`B8`); strictly excluded from latency/footprint/agreement.
    func runPlacementPass(config: QualificationRunConfig) -> [String: Any] {
        do {
            let fixtures = try LoadedQualificationFixtures.load(from: config.fixturesURL)
            let (modelDir, tuple, envelope) = try loadDirectoryAndEnvelope(
                config: config,
                stateReuse: .sequenceCopy
            )
            let probe = PlacementEvalProbe()
            let engine = BasalRuntime()
            try engine.load(
                PreparedModelLoadRequest(
                    modelTuple: tuple,
                    modelDirectory: modelDir,
                    envelope: envelope,
                    slice: config.slice,
                    placementProbe: probe
                )
            )
            defer { engine.unload() }
            let stateText = fixtures.states["median_pl"] ?? "Synthetic placement state."
            let qSpec = fixtures.typicalQuestions[0]
            let q = try PromptQuestion(questionText: qSpec.question, answers: qSpec.answers)
            let maxState = Format2StateCapper.defaultMaxStateTokens(
                for: config.profile,
                nCtx: config.nCtx
            )
            _ = try engine.withStateSession(
                stateText: stateText,
                maxStateTokens: maxState,
                modelTuple: tuple
            ) { session in
                session.ask(question: q)
            }
            let snap = probe.snapshot()
            let metalBackend = LiveLlamaBackendBoundary().registeredBackends().first {
                $0.isMetalBackend
            }
            return [
                "status": "ok",
                "pid": Int(getpid()),
                "processRole": config.processRole,
                "placementProbeEnabled": true,
                "metalDeviceName": metalBackend?.description ?? metalBackend?.name ?? NSNull(),
                "totalNodes": snap.totalNodes,
                "metalNodes": snap.metalNodes,
                "cpuNodes": snap.cpuNodes,
                "mulMatMetal": snap.mulMatMetal,
                "mulMatCPU": snap.mulMatCPU,
                "getRowsMetal": snap.getRowsMetal,
                "getRowsCPU": snap.getRowsCPU,
                "deltaNetMetal": snap.deltaNetMetal,
                "deltaNetCPU": snap.deltaNetCPU,
            ]
        } catch {
            return [
                "status": "error",
                "error": String(describing: error),
                "pid": Int(getpid()),
                "processRole": config.processRole,
                "placementProbeEnabled": true,
            ]
        }
    }

    /// Verifies `B6`: a mismatched tokenizer digest is refused by `BasalModelDirectory` on device.
    func runTokenizerMismatchCheck(config: QualificationRunConfig) -> [String: Any] {
        let wrongDigest = SHA256Digest(rawValue: String(repeating: "0", count: 64))!
        let badBinding = TokenizerDigestBinding(
            path: config.tokenizerFilename,
            bytes: config.expectedTokenizerBytes,
            sha256: wrongDigest
        )
        do {
            _ = try BasalModelDirectory.load(
                directoryPath: config.modelDirectoryURL.path,
                explicitGGUFPath: config.modelDirectoryURL
                    .appendingPathComponent(config.ggufFilename).path,
                explicitTokenizerPath: config.modelDirectoryURL
                    .appendingPathComponent(config.tokenizerFilename).path,
                tokenizerBindingPolicy: .bound(badBinding)
            )
            return [
                "status": "error",
                "pid": Int(getpid()),
                "processRole": config.processRole,
                "digestMismatchRefused": false,
                "error": "B6 violation: mismatched tokenizer digest was unexpectedly accepted",
            ]
        } catch let err {
            let refused: Bool
            if case .tokenizerDigestMismatch = err {
                refused = true
            } else {
                refused = false
            }
            return [
                "status": refused ? "ok" : "error",
                "pid": Int(getpid()),
                "processRole": config.processRole,
                "digestMismatchRefused": refused,
                "refusalReason": err.description,
            ]
        }
    }

    /// Verifies `B7`: `sequence_copy` vs fresh whole-prompt decode (`none`) matches within `<= 0.01`.
    func runStateReuseCheck(config: QualificationRunConfig) -> [String: Any] {
        do {
            let fixtures = try LoadedQualificationFixtures.load(from: config.fixturesURL)
            let maxState = Format2StateCapper.defaultMaxStateTokens(
                for: config.profile,
                nCtx: config.nCtx
            )
            let testQuestions = Array(fixtures.typicalQuestions.prefix(6))
            let stateText = fixtures.states["median_pl"] ?? ""

            let reusedProbs = try evalQuestionsWithMode(
                config: config,
                stateReuse: .sequenceCopy,
                stateText: stateText,
                maxStateTokens: maxState,
                questions: testQuestions
            )
            let freshProbs = try evalQuestionsWithMode(
                config: config,
                stateReuse: .none,
                stateText: stateText,
                maxStateTokens: maxState,
                questions: testQuestions
            )
            var maxDiff = 0.0
            var allFinite = true
            for (rRow, fRow) in zip(reusedProbs, freshProbs) {
                for (rVal, fVal) in zip(rRow, fRow) {
                    if !rVal.isFinite || !fVal.isFinite {
                        allFinite = false
                    } else {
                        maxDiff = max(maxDiff, abs(rVal - fVal))
                    }
                }
            }
            return [
                "status": (allFinite && maxDiff <= 0.01) ? "ok" : "error",
                "pid": Int(getpid()),
                "processRole": config.processRole,
                "mode": "sequence_copy",
                "comparedPromptCount": testQuestions.count,
                "maxAbsProbabilityDiff": Double(String(format: "%.7f", maxDiff)) ?? maxDiff,
                "allFinite": allFinite,
                "reusedProbabilities": reusedProbs,
                "freshProbabilities": freshProbs,
            ]
        } catch {
            return [
                "status": "error",
                "error": String(describing: error),
                "pid": Int(getpid()),
                "processRole": config.processRole,
            ]
        }
    }

    /// Persistent XPC session start for macOS `.appex` recycle, 200 s wired hold, and `33.13` pressure.
    func runSessionStart(config: QualificationRunConfig) -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        let before = KernelMetricsSnapshot.capture()
        sessionBeforeLoadWiredMiB = before.hostWiredMiB
        do {
            let fixtures = try LoadedQualificationFixtures.load(from: config.fixturesURL)
            let (modelDir, tuple, envelope) = try loadDirectoryAndEnvelope(
                config: config,
                stateReuse: .sequenceCopy
            )
            let engine = BasalRuntime()
            let t0 = DispatchTime.now().uptimeNanoseconds
            try engine.load(
                PreparedModelLoadRequest(
                    modelTuple: tuple,
                    modelDirectory: modelDir,
                    envelope: envelope,
                    slice: config.slice
                )
            )
            let loadMS = elapsedMS(since: t0)
            let maxState = Format2StateCapper.defaultMaxStateTokens(
                for: config.profile,
                nCtx: config.nCtx
            )
            let qSpec = fixtures.typicalQuestions[0]
            let q = try PromptQuestion(questionText: qSpec.question, answers: qSpec.answers)
            _ = try engine.withStateSession(
                stateText: fixtures.states["median_pl"] ?? "",
                maxStateTokens: maxState,
                modelTuple: tuple
            ) { session in
                session.ask(question: q)
            }
            persistentEngine = engine
            persistentTuple = tuple
            sessionMaxStateTokens = maxState
            let afterFirst = KernelMetricsSnapshot.capture()
            return [
                "status": "ok",
                "pid": Int(getpid()),
                "processRole": config.processRole,
                "session_active": true,
                "load_ms": KernelMetricsSnapshot.round2(loadMS),
                "wired_before_load_mib": KernelMetricsSnapshot.round2(before.hostWiredMiB ?? 0),
                "wired_after_first_item_mib": KernelMetricsSnapshot.round2(
                    afterFirst.hostWiredMiB ?? 0
                ),
                "phys_footprint_mib": KernelMetricsSnapshot.round2(afterFirst.physFootprintMiB),
                "peak_footprint_mib": KernelMetricsSnapshot.round2(afterFirst.physFootprintPeakMiB),
            ]
        } catch {
            return ["status": "error", "error": String(describing: error), "pid": Int(getpid())]
        }
    }

    func runSessionSample(
        elapsedSeconds: Int,
        runDecode: Bool,
        fixturesURL: URL?
    ) -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        guard let engine = persistentEngine, let tuple = persistentTuple else {
            return [
                "status": "error",
                "error": "session_not_active",
                "pid": Int(getpid()),
                "session_active": false,
            ]
        }
        var decodeMS: Double?
        if runDecode, let fixturesURL,
            let fixtures = try? LoadedQualificationFixtures.load(from: fixturesURL),
            let qSpec = fixtures.typicalQuestions.first,
            let q = try? PromptQuestion(questionText: qSpec.question, answers: qSpec.answers)
        {
            let t0 = DispatchTime.now().uptimeNanoseconds
            _ = try? engine.withStateSession(
                stateText: fixtures.states["median_pl"] ?? "",
                maxStateTokens: sessionMaxStateTokens,
                modelTuple: tuple
            ) { session in
                session.ask(question: q)
            }
            decodeMS = elapsedMS(since: t0)
        }
        let snap = KernelMetricsSnapshot.capture()
        let beforeWired = sessionBeforeLoadWiredMiB ?? 0
        var out: [String: Any] = [
            "status": "ok",
            "pid": Int(getpid()),
            "session_active": true,
            "elapsed_seconds": elapsedSeconds,
            "host_wired_mib": KernelMetricsSnapshot.round2(snap.hostWiredMiB ?? 0),
            "wired_delta_vs_before_load_mib": KernelMetricsSnapshot.round2(
                (snap.hostWiredMiB ?? 0) - beforeWired
            ),
            "phys_footprint_mib": KernelMetricsSnapshot.round2(snap.physFootprintMiB),
            "peak_footprint_mib": KernelMetricsSnapshot.round2(snap.physFootprintPeakMiB),
            "major_page_faults": snap.majorPageFaults,
            "pageins": snap.pageins,
        ]
        if let decodeMS { out["decode_ms"] = KernelMetricsSnapshot.round2(decodeMS) }
        return out
    }

    func runSessionUnload() -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        persistentEngine?.unload()
        persistentEngine = nil
        persistentTuple = nil
        let snap = KernelMetricsSnapshot.capture()
        let beforeWired = sessionBeforeLoadWiredMiB ?? 0
        return [
            "status": "ok",
            "pid": Int(getpid()),
            "session_active": false,
            "host_wired_mib": KernelMetricsSnapshot.round2(snap.hostWiredMiB ?? 0),
            "wired_delta_after_unload_mib": KernelMetricsSnapshot.round2(
                (snap.hostWiredMiB ?? 0) - beforeWired
            ),
            "phys_footprint_mib": KernelMetricsSnapshot.round2(snap.physFootprintMiB),
            "peak_footprint_mib": KernelMetricsSnapshot.round2(snap.physFootprintPeakMiB),
        ]
    }
}
