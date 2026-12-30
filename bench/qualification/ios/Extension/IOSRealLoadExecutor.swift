import BasalRuntime
import DecisionContract
import Foundation
import ModelAdmission

/// Boundary decorator timing exact `seq 0` prefill decode and post-`llama_memory_seq_cp`
/// per-question decode/readout without altering `DecisionEngine` or `BasalRuntime` (`078p`, `A2`).
final class TimingLlamaContextSession: LlamaContextSession, @unchecked Sendable {
    private let inner: any LlamaContextSession
    private let recorder: TimingRecorder

    init(inner: any LlamaContextSession, recorder: TimingRecorder) {
        self.inner = inner
        self.recorder = recorder
    }

    var supportsSequenceCopy: Bool { inner.supportsSequenceCopy }

    func tokenize(_ text: String, normalizeNFC: Bool) throws(BasalRuntimeError) -> [Int32] {
        try inner.tokenize(text, normalizeNFC: normalizeNFC)
    }

    func clearMemory() throws(BasalRuntimeError) {
        try inner.clearMemory()
    }

    func copySequence(from sourceSeqID: Int32, to destSeqID: Int32) -> Bool {
        let copied = inner.copySequence(from: sourceSeqID, to: destSeqID)
        if copied {
            recorder.markPostCopyStart()
        }
        return copied
    }

    func decode(_ step: LlamaDecodeStep) throws(BasalRuntimeError) {
        if step.seqID == 0 {
            let t0 = DispatchTime.now().uptimeNanoseconds
            try inner.decode(step)
            recorder.addPrefillNanoseconds(DispatchTime.now().uptimeNanoseconds &- t0)
            return
        }
        try inner.decode(step)
    }

    func readLogits(for tokenIDs: [Int32]) throws(BasalRuntimeError) -> [Float] {
        let logits = try inner.readLogits(for: tokenIDs)
        recorder.finishPostCopyQuestionIfActive()
        return logits
    }

    func close() {
        inner.close()
    }
}

final class TimingRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var prefillNS: UInt64 = 0
    private var postCopyStartNS: UInt64?
    private var postCopyQuestionMS: [Double] = []
    private var seqCopyCount = 0

    func resetForPost() {
        lock.lock()
        defer { lock.unlock() }
        prefillNS = 0
        postCopyStartNS = nil
        postCopyQuestionMS = []
        seqCopyCount = 0
    }

    func addPrefillNanoseconds(_ delta: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        prefillNS &+= delta
    }

    func markPostCopyStart() {
        lock.lock()
        defer { lock.unlock() }
        seqCopyCount += 1
        postCopyStartNS = DispatchTime.now().uptimeNanoseconds
    }

    func finishPostCopyQuestionIfActive() {
        lock.lock()
        defer { lock.unlock() }
        guard let startNS = postCopyStartNS else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        let elapsedMS = now >= startNS ? Double(now - startNS) / 1_000_000.0 : 0.0
        postCopyQuestionMS.append(elapsedMS)
        postCopyStartNS = nil
    }

    func snapshot() -> (prefillMS: Double, perQuestionMS: [Double], seqCopyCount: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (
            Double(prefillNS) / 1_000_000.0,
            postCopyQuestionMS,
            seqCopyCount
        )
    }
}

final class TimingLlamaExecutionBoundary: LlamaExecutionBoundary, @unchecked Sendable {
    private let inner: LiveLlamaBackendBoundary
    let recorder: TimingRecorder

    init(inner: LiveLlamaBackendBoundary = LiveLlamaBackendBoundary(), recorder: TimingRecorder = TimingRecorder()) {
        self.inner = inner
        self.recorder = recorder
    }

    func registeredBackends() -> [RegisteredBackendInfo] {
        inner.registeredBackends()
    }

    func loadModel(
        at path: String,
        settings: RuntimeSettings,
        deadline: MonotonicDeadline?
    ) throws -> LoadedModelHandle {
        try inner.loadModel(at: path, settings: settings, deadline: deadline)
    }

    func freeModel(_ handle: LoadedModelHandle) {
        inner.freeModel(handle)
    }

    func createContext(
        model: LoadedModelHandle,
        settings: RuntimeSettings,
        placementProbe: PlacementEvalProbe?
    ) throws(BasalRuntimeError) -> any LlamaContextSession {
        let baseSession = try inner.createContext(
            model: model,
            settings: settings,
            placementProbe: placementProbe
        )
        return TimingLlamaContextSession(inner: baseSession, recorder: recorder)
    }

    func reportFootprintBytes() -> (currentBytes: UInt64, peakBytes: UInt64) {
        inner.reportFootprintBytes()
    }
}

/// iOS-only `078p` real-load session executor (kept strictly out of macOS qualification targets).
final class IOSRealLoadExecutor: @unchecked Sendable {
    private struct ActiveSession {
        let runIndex: Int
        let processStartTimeMicros: Int64
        let config: QualificationRunConfig
        let fixtures: LoadedQualificationFixtures
        let boundary: TimingLlamaExecutionBoundary
        let engine: BasalRuntime
        let tuple: ModelTuple
        let maxStateTokens: Int
        let inFlightMarkerURL: URL?
        let idleSnapshot: KernelMetricsSnapshot
        let afterLoadSnapshot: KernelMetricsSnapshot
        let loadMS: Double
        let minFilters: Int
        let maxFilters: Int
        let safariTabsOpen: Int
        var items: [[String: Any]]
        var prefillSamples: [Double]
        var postSeqCPSamples: [Double]
    }

    private let lock = NSLock()
    private let helper = QualificationBasalExecutor()
    private var activeSession: ActiveSession?

    func runRealLoadStart(
        config: QualificationRunConfig,
        runIndex: Int,
        postCount: Int,
        minFilters: Int,
        maxFilters: Int,
        safariTabsOpen: Int,
        inFlightMarkerURL: URL?
    ) -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        activeSession?.engine.unload()
        activeSession = nil

        let pid = Int(getpid())
        guard let startTimeMicros = KernelMetricsSnapshot.readProcessStartTimeMicros() else {
            return [
                "status": "error",
                "error": "process_start_time_unavailable",
                "run_index": runIndex,
                "pid": pid,
                "process_role": config.processRole,
            ]
        }
        let idle = KernelMetricsSnapshot.capture()
        Self.writeJSONAtomically(
            to: inFlightMarkerURL,
            payload: [
                "run_index": runIndex,
                "pid": pid,
                "process_start_time_micros": startTimeMicros,
                "completed": false,
                "started_at_utc": Date().ISO8601Format(),
                "expected_posts": postCount,
                "safari_tabs_open": safariTabsOpen,
            ]
        )

        do {
            let fixtures = try LoadedQualificationFixtures.load(from: config.fixturesURL)
            let (modelDir, tuple, envelope) = try helper.loadDirectoryAndEnvelope(
                config: config,
                stateReuse: .sequenceCopy
            )
            let boundary = TimingLlamaExecutionBoundary()
            let engine = BasalRuntime(boundary: boundary)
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
            let loadMS = helper.elapsedMS(since: tLoadStart)
            let afterLoad = KernelMetricsSnapshot.capture()
            let maxStateTokens = Format2StateCapper.defaultMaxStateTokens(
                for: config.profile,
                nCtx: config.nCtx
            )
            activeSession = ActiveSession(
                runIndex: runIndex,
                processStartTimeMicros: startTimeMicros,
                config: config,
                fixtures: fixtures,
                boundary: boundary,
                engine: engine,
                tuple: tuple,
                maxStateTokens: maxStateTokens,
                inFlightMarkerURL: inFlightMarkerURL,
                idleSnapshot: idle,
                afterLoadSnapshot: afterLoad,
                loadMS: loadMS,
                minFilters: minFilters,
                maxFilters: maxFilters,
                safariTabsOpen: safariTabsOpen,
                items: [],
                prefillSamples: [],
                postSeqCPSamples: []
            )
            return [
                "status": "ok",
                "run_index": runIndex,
                "pid": pid,
                "process_start_time_micros": startTimeMicros,
                "process_role": config.processRole,
                "load_ms": KernelMetricsSnapshot.round2(loadMS),
                "idle_baseline_bytes": idle.physFootprintBytes,
                "after_load_bytes": afterLoad.physFootprintBytes,
            ]
        } catch {
            return [
                "status": "error",
                "error": String(describing: error),
                "run_index": runIndex,
                "pid": pid,
                "process_role": config.processRole,
            ]
        }
    }

    func runRealLoadPost(
        itemIndex: Int,
        stateKey: String,
        filterCount: Int
    ) -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        guard var run = activeSession else {
            return ["status": "error", "error": "no_active_real_load_run", "pid": Int(getpid())]
        }
        guard let stateText = run.fixtures.states[stateKey] else {
            return ["status": "error", "error": "unknown_state_key:\(stateKey)", "pid": Int(getpid())]
        }
        do {
            let questions = selectLanguageMatchedQuestions(
                fixtures: run.fixtures,
                stateKey: stateKey,
                count: filterCount
            )
            let promptQuestions = try questions.map {
                try PromptQuestion(questionText: $0.question, answers: $0.answers)
            }
            let before = KernelMetricsSnapshot.capture()
            run.boundary.recorder.resetForPost()
            let tItemStart = DispatchTime.now().uptimeNanoseconds

            var allFinite = true
            try run.engine.withStateSession(
                stateText: stateText,
                maxStateTokens: run.maxStateTokens,
                modelTuple: run.tuple
            ) { session in
                for pq in promptQuestions {
                    let obs = session.ask(question: pq)
                    switch obs {
                    case .answered(let probs, _, _):
                        if probs.contains(where: { !$0.isFinite }) {
                            allFinite = false
                        }
                    case .unavailable(let reason):
                        throw NSError(
                            domain: "QualificationRealLoad",
                            code: 21,
                            userInfo: [
                                NSLocalizedDescriptionKey: "ask returned unavailable: \(reason)"
                            ]
                        )
                    }
                }
            }

            let itemTotalMS = helper.elapsedMS(since: tItemStart)
            let after = KernelMetricsSnapshot.capture()
            let timing = run.boundary.recorder.snapshot()

            guard after.vmInfoValid, before.vmInfoValid else {
                return [
                    "status": "error",
                    "error": "task_vm_info_failed",
                    "pid": Int(getpid()),
                    "item_index": itemIndex,
                ]
            }
            guard timing.prefillMS > 0.0,
                timing.seqCopyCount == promptQuestions.count,
                timing.perQuestionMS.count == promptQuestions.count
            else {
                return [
                    "status": "error",
                    "error": "missing_boundary_timing_samples",
                    "pid": Int(getpid()),
                    "item_index": itemIndex,
                ]
            }
            let majfltDelta = validatedDelta(
                beforeValid: before.majorPageFaultsValid,
                afterValid: after.majorPageFaultsValid,
                before: before.majorPageFaults,
                after: after.majorPageFaults
            )
            let pageinsDelta = validatedDelta(
                beforeValid: before.pageinsValid,
                afterValid: after.pageinsValid,
                before: before.pageins,
                after: after.pageins
            )
            guard let majfltDelta, let pageinsDelta else {
                return [
                    "status": "error",
                    "error": "counter_read_invalid_or_regressed",
                    "pid": Int(getpid()),
                    "item_index": itemIndex,
                ]
            }

            let itemRecord: [String: Any] = [
                "item_index": itemIndex,
                "state_key": stateKey,
                "filter_count": promptQuestions.count,
                "phys_footprint_bytes": after.physFootprintBytes,
                "phys_footprint_mib": KernelMetricsSnapshot.round2(after.physFootprintMiB),
                "phys_footprint_peak_bytes": after.physFootprintPeakBytes,
                "phys_footprint_peak_mib": KernelMetricsSnapshot.round2(after.physFootprintPeakMiB),
                "ru_majflt_delta": majfltDelta,
                "task_pageins_delta": pageinsDelta,
                "prefill_ms": KernelMetricsSnapshot.round2(timing.prefillMS),
                "per_question_ms": timing.perQuestionMS.map(KernelMetricsSnapshot.round2),
                "item_total_ms": KernelMetricsSnapshot.round2(itemTotalMS),
                "state_reuse_hits": timing.seqCopyCount,
                "all_finite": allFinite,
            ]
            run.items.append(itemRecord)
            run.prefillSamples.append(timing.prefillMS)
            run.postSeqCPSamples.append(contentsOf: timing.perQuestionMS)
            activeSession = run
            return [
                "status": "ok",
                "pid": Int(getpid()),
                "item_index": itemIndex,
                "phys_footprint_peak_mib": KernelMetricsSnapshot.round2(after.physFootprintPeakMiB),
                "ru_majflt_delta": majfltDelta,
                "task_pageins_delta": pageinsDelta,
            ]
        } catch {
            return [
                "status": "error",
                "error": String(describing: error),
                "pid": Int(getpid()),
                "item_index": itemIndex,
            ]
        }
    }

    func runRealLoadFinish(safariTabsOpen: Int?) -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        guard let run = activeSession else {
            return ["status": "error", "error": "no_active_real_load_run", "pid": Int(getpid())]
        }
        activeSession = nil

        let pid = Int(getpid())
        let afterPosts = KernelMetricsSnapshot.capture()
        run.engine.unload()
        let afterUnload = KernelMetricsSnapshot.capture()
        guard run.idleSnapshot.vmInfoValid, afterPosts.vmInfoValid, afterUnload.vmInfoValid else {
            return [
                "status": "error",
                "error": "task_vm_info_failed",
                "pid": pid,
            ]
        }

        let peakBytes = max(afterPosts.physFootprintPeakBytes, afterUnload.physFootprintPeakBytes)
        let peakMiB = KernelMetricsSnapshot.round2(
            Double(peakBytes) / KernelMetricsSnapshot.bytesPerMiB
        )
        let sessionMajflt = validatedDelta(
            beforeValid: run.idleSnapshot.majorPageFaultsValid,
            afterValid: afterPosts.majorPageFaultsValid,
            before: run.idleSnapshot.majorPageFaults,
            after: afterPosts.majorPageFaults
        )
        let sessionPageins = validatedDelta(
            beforeValid: run.idleSnapshot.pageinsValid,
            afterValid: afterPosts.pageinsValid,
            before: run.idleSnapshot.pageins,
            after: afterPosts.pageins
        )
        let duringPostsMajflt = validatedDelta(
            beforeValid: run.afterLoadSnapshot.majorPageFaultsValid,
            afterValid: afterPosts.majorPageFaultsValid,
            before: run.afterLoadSnapshot.majorPageFaults,
            after: afterPosts.majorPageFaults
        )
        let duringPostsPageins = validatedDelta(
            beforeValid: run.afterLoadSnapshot.pageinsValid,
            afterValid: afterPosts.pageinsValid,
            before: run.afterLoadSnapshot.pageins,
            after: afterPosts.pageins
        )

        let tabs = safariTabsOpen ?? run.safariTabsOpen
        let finishedAt = Date().ISO8601Format()
        Self.writeJSONAtomically(
            to: run.inFlightMarkerURL,
            payload: [
                "run_index": run.runIndex,
                "pid": pid,
                "process_start_time_micros": run.processStartTimeMicros,
                "completed": true,
                "finished_at_utc": finishedAt,
                "completed_posts": run.items.count,
                "safari_tabs_open": tabs,
            ]
        )

        var payload: [String: Any] = [
            "status": "ok",
            "schema": 1,
            "run_index": run.runIndex,
            "measured_at_utc": finishedAt,
            "profile": run.config.profile.rawValue,
            "process_role": run.config.processRole,
            "pid": pid,
            "process_start_time_micros": run.processStartTimeMicros,
            "memory_unit": "MiB",
            "cap_mib": 124.0,
            "kernel_limit_mib": KernelMetricsSnapshot.round2(
                Double(run.idleSnapshot.kernelLimitBytes) / KernelMetricsSnapshot.bytesPerMiB
            ),
            "safari_tabs_open": tabs,
            "post_count": run.items.count,
            "min_filter_count": run.minFilters,
            "max_filter_count": run.maxFilters,
            "idle_baseline_bytes": run.idleSnapshot.physFootprintBytes,
            "after_load_bytes": run.afterLoadSnapshot.physFootprintBytes,
            "phys_footprint_peak_bytes": peakBytes,
            "phys_footprint_peak_mib": peakMiB,
            "after_unload_bytes": afterUnload.physFootprintBytes,
            "load_ms": KernelMetricsSnapshot.round2(run.loadMS),
            "prefill_p50_ms": KernelMetricsSnapshot.round2(
                helper.percentile(run.prefillSamples, 0.50)
            ),
            "prefill_p95_ms": KernelMetricsSnapshot.round2(
                helper.percentile(run.prefillSamples, 0.95)
            ),
            "per_question_p50_ms": KernelMetricsSnapshot.round2(
                helper.percentile(run.postSeqCPSamples, 0.50)
            ),
            "per_question_p95_ms": KernelMetricsSnapshot.round2(
                helper.percentile(run.postSeqCPSamples, 0.95)
            ),
            "items": run.items,
        ]
        if let sessionMajflt { payload["ru_majflt_delta"] = sessionMajflt }
        if let sessionPageins { payload["task_pageins_delta"] = sessionPageins }
        if let duringPostsMajflt { payload["during_posts_ru_majflt_delta"] = duringPostsMajflt }
        if let duringPostsPageins { payload["during_posts_task_pageins_delta"] = duringPostsPageins }
        return payload
    }

    static func writeJSONAtomically(to url: URL?, payload: [String: Any]) {
        guard let url else { return }
        let fm = FileManager.default
        try? fm.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) {
            try? data.write(to: url, options: .atomic)
        }
    }

    private func validatedDelta(
        beforeValid: Bool,
        afterValid: Bool,
        before: UInt64,
        after: UInt64
    ) -> UInt64? {
        guard beforeValid, afterValid, after >= before else { return nil }
        return after - before
    }

    private func selectLanguageMatchedQuestions(
        fixtures: LoadedQualificationFixtures,
        stateKey: String,
        count: Int
    ) -> [LoadedQualificationFixtures.QuestionSpec] {
        let isEnglish = stateKey.hasSuffix("_en")
        let pool = fixtures.typicalQuestions.filter { spec in
            isEnglish ? spec.id.contains("_en_") : spec.id.contains("_pl_")
        }
        let source = pool.isEmpty ? fixtures.typicalQuestions : pool
        return (0..<max(1, count)).map { idx in
            let base = source[idx % source.count]
            if idx < source.count {
                return base
            }
            return LoadedQualificationFixtures.QuestionSpec(
                id: "\(base.id)_stress_\(idx + 1)",
                question: base.question,
                answers: Array(base.answers.reversed())
            )
        }
    }
}
