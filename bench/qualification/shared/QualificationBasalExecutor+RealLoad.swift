import BasalRuntime
import DecisionContract
import Foundation
import ModelAdmission

struct ActiveRealLoadRun {
    let config: QualificationRunConfig
    let fixtures: LoadedQualificationFixtures
    let engine: BasalRuntime
    let tuple: ModelTuple
    let maxStateTokens: Int
    let inFlightMarkerURL: URL?
    let idleSnapshot: KernelMetricsSnapshot
    let afterLoadSnapshot: KernelMetricsSnapshot
    let loadMS: Double
    let expectedPosts: Int
    let minFilters: Int
    let maxFilters: Int
    let safariTabsOpen: Int
    var items: [[String: Any]]
    var prefillSamples: [Double]
    var postSeqCPSamples: [Double]
}

extension QualificationBasalExecutor {
    /// Starts a `078p` real-load session inside `SafariWebExtensionHandler` with atomic in-flight marker.
    func runRealLoadStart(
        config: QualificationRunConfig,
        postCount: Int,
        minFilters: Int,
        maxFilters: Int,
        safariTabsOpen: Int,
        inFlightMarkerURL: URL?
    ) -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        activeRealLoadRun?.engine.unload()
        activeRealLoadRun = nil

        let pid = Int(getpid())
        let idle = KernelMetricsSnapshot.capture()
        writeInFlightMarker(
            url: inFlightMarkerURL,
            payload: [
                "pid": pid,
                "completed": false,
                "started_at_utc": iso8601UTCNow(),
                "expected_posts": postCount,
                "safari_tabs_open": safariTabsOpen,
            ]
        )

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
            let maxStateTokens = Format2StateCapper.defaultMaxStateTokens(
                for: config.profile,
                nCtx: config.nCtx
            )
            activeRealLoadRun = ActiveRealLoadRun(
                config: config,
                fixtures: fixtures,
                engine: engine,
                tuple: tuple,
                maxStateTokens: maxStateTokens,
                inFlightMarkerURL: inFlightMarkerURL,
                idleSnapshot: idle,
                afterLoadSnapshot: afterLoad,
                loadMS: loadMS,
                expectedPosts: postCount,
                minFilters: minFilters,
                maxFilters: maxFilters,
                safariTabsOpen: safariTabsOpen,
                items: [],
                prefillSamples: [],
                postSeqCPSamples: []
            )
            return [
                "status": "ok",
                "pid": pid,
                "process_role": config.processRole,
                "load_ms": KernelMetricsSnapshot.round2(loadMS),
                "idle_baseline_bytes": idle.physFootprintBytes,
                "after_load_bytes": afterLoad.physFootprintBytes,
            ]
        } catch {
            return [
                "status": "error",
                "error": String(describing: error),
                "pid": pid,
                "process_role": config.processRole,
            ]
        }
    }

    /// Evaluates one sequential post x `filterCount` (`3..5`) and logs per-item footprint/faults/latency.
    func runRealLoadPost(
        itemIndex: Int,
        stateKey: String,
        filterCount: Int
    ) -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        guard var run = activeRealLoadRun else {
            return [
                "status": "error",
                "error": "no_active_real_load_run",
                "pid": Int(getpid()),
            ]
        }
        guard let stateText = run.fixtures.states[stateKey] else {
            return [
                "status": "error",
                "error": "unknown_state_key:\(stateKey)",
                "pid": Int(getpid()),
            ]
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
            let tItemStart = DispatchTime.now().uptimeNanoseconds

            var qTimes: [Double] = []
            var stateReuseHits = 0
            var allFinite = true

            try run.engine.withStateSession(
                stateText: stateText,
                maxStateTokens: run.maxStateTokens,
                modelTuple: run.tuple
            ) { session in
                for pq in promptQuestions {
                    let tqStart = DispatchTime.now().uptimeNanoseconds
                    let obs = session.ask(question: pq)
                    let tqMS = elapsedMS(since: tqStart)
                    switch obs {
                    case .answered(let probs, _, let provenance):
                        if probs.contains(where: { !$0.isFinite }) {
                            allFinite = false
                        }
                        if provenance.stateReuseUsed {
                            stateReuseHits += 1
                        }
                        qTimes.append(tqMS)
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

            let itemTotalMS = elapsedMS(since: tItemStart)
            let after = KernelMetricsSnapshot.capture()
            let postSeqCPTimes = qTimes.count >= 2 ? Array(qTimes.dropFirst()) : []
            let prefillMS: Double
            if !postSeqCPTimes.isEmpty {
                let tailMed = percentile(postSeqCPTimes, 0.50)
                prefillMS = max(0.0, qTimes[0] - tailMed)
            } else {
                prefillMS = qTimes.first ?? 0.0
            }
            let majfltDelta =
                after.majorPageFaults >= before.majorPageFaults
                ? after.majorPageFaults - before.majorPageFaults
                : 0
            let pageinsDelta =
                after.pageins >= before.pageins ? after.pageins - before.pageins : 0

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
                "prefill_ms": KernelMetricsSnapshot.round2(prefillMS),
                "per_question_ms": postSeqCPTimes.map(KernelMetricsSnapshot.round2),
                "item_total_ms": KernelMetricsSnapshot.round2(itemTotalMS),
                "state_reuse_hits": stateReuseHits,
                "all_finite": allFinite,
            ]
            run.items.append(itemRecord)
            run.prefillSamples.append(prefillMS)
            run.postSeqCPSamples.append(contentsOf: postSeqCPTimes)
            activeRealLoadRun = run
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

    /// Finalizes the `078p` real-load session, clears the atomic in-flight marker, and unloads.
    func runRealLoadFinish(safariTabsOpen: Int?) -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        guard let run = activeRealLoadRun else {
            return [
                "status": "error",
                "error": "no_active_real_load_run",
                "pid": Int(getpid()),
            ]
        }
        activeRealLoadRun = nil

        let pid = Int(getpid())
        let afterPosts = KernelMetricsSnapshot.capture()
        run.engine.unload()
        let afterUnload = KernelMetricsSnapshot.capture()

        let peakBytes = max(afterPosts.physFootprintPeakBytes, afterUnload.physFootprintPeakBytes)
        let peakMiB = KernelMetricsSnapshot.round2(
            Double(peakBytes) / KernelMetricsSnapshot.bytesPerMiB
        )
        let sessionMajflt =
            afterPosts.majorPageFaults >= run.idleSnapshot.majorPageFaults
            ? afterPosts.majorPageFaults - run.idleSnapshot.majorPageFaults
            : 0
        let sessionPageins =
            afterPosts.pageins >= run.idleSnapshot.pageins
            ? afterPosts.pageins - run.idleSnapshot.pageins
            : 0
        let duringPostsMajflt =
            afterPosts.majorPageFaults >= run.afterLoadSnapshot.majorPageFaults
            ? afterPosts.majorPageFaults - run.afterLoadSnapshot.majorPageFaults
            : 0
        let duringPostsPageins =
            afterPosts.pageins >= run.afterLoadSnapshot.pageins
            ? afterPosts.pageins - run.afterLoadSnapshot.pageins
            : 0

        let tabs = safariTabsOpen ?? run.safariTabsOpen
        let finishedAt = iso8601UTCNow()
        writeInFlightMarker(
            url: run.inFlightMarkerURL,
            payload: [
                "pid": pid,
                "completed": true,
                "finished_at_utc": finishedAt,
                "completed_posts": run.items.count,
                "safari_tabs_open": tabs,
            ]
        )

        return [
            "status": "ok",
            "schema": 1,
            "measured_at_utc": finishedAt,
            "profile": run.config.profile.rawValue,
            "process_role": run.config.processRole,
            "pid": pid,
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
            "ru_majflt_delta": sessionMajflt,
            "task_pageins_delta": sessionPageins,
            "during_posts_ru_majflt_delta": duringPostsMajflt,
            "during_posts_task_pageins_delta": duringPostsPageins,
            "prefill_p50_ms": KernelMetricsSnapshot.round2(percentile(run.prefillSamples, 0.50)),
            "prefill_p95_ms": KernelMetricsSnapshot.round2(percentile(run.prefillSamples, 0.95)),
            "per_question_p50_ms": KernelMetricsSnapshot.round2(
                percentile(run.postSeqCPSamples, 0.50)
            ),
            "per_question_p95_ms": KernelMetricsSnapshot.round2(
                percentile(run.postSeqCPSamples, 0.95)
            ),
            "items": run.items,
        ]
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

    private func writeInFlightMarker(url: URL?, payload: [String: Any]) {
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

    private func iso8601UTCNow() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: Date())
    }
}
