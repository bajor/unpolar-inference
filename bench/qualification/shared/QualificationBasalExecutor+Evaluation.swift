import BasalRuntime
import DecisionContract
import Foundation
import ModelAdmission

extension QualificationBasalExecutor {
    func loadDirectoryAndEnvelope(
        config: QualificationRunConfig,
        stateReuse: StateReuseMode
    ) throws -> (BasalModelDirectory, ModelTuple, RuntimeEnvelope) {
        let binding = TokenizerDigestBinding(
            path: config.tokenizerFilename,
            bytes: config.expectedTokenizerBytes,
            sha256: config.expectedTokenizerSHA256
        )
        let modelDir = try BasalModelDirectory.load(
            directoryPath: config.modelDirectoryURL.path,
            explicitGGUFPath: config.modelDirectoryURL
                .appendingPathComponent(config.ggufFilename).path,
            explicitTokenizerPath: config.modelDirectoryURL
                .appendingPathComponent(config.tokenizerFilename).path,
            tokenizerBindingPolicy: .bound(binding)
        )
        let baseSpec = ProfileContractSpec.defaultR1Spec(for: config.profile)
        let env = RuntimeEnvelope(
            runtime: baseSpec.envelope.runtime,
            runtimeVersion: baseSpec.envelope.runtimeVersion,
            buildBinarySHA256: baseSpec.envelope.buildBinarySHA256,
            backend: baseSpec.envelope.backend,
            metal: baseSpec.envelope.metal,
            gpuOffload: baseSpec.envelope.gpuOffload,
            loadMode: baseSpec.envelope.loadMode,
            useExtraBufts: baseSpec.envelope.useExtraBufts,
            kvUnified: baseSpec.envelope.kvUnified,
            flashAttnType: baseSpec.envelope.flashAttnType,
            lazyMode: baseSpec.envelope.lazyMode,
            sequencesPerDecode: baseSpec.envelope.sequencesPerDecode,
            nRsSeq: baseSpec.envelope.nRsSeq,
            nSeqMax: config.nSeqMax,
            nCtx: config.nCtx,
            nBatch: config.nBatch,
            nUbatch: config.nUbatch,
            nOutputsMax: config.nOutputsMax,
            nThreads: config.nThreads,
            stateReuse: stateReuse
        )
        guard let sliceDigest = baseSpec.envelope.buildBinarySHA256[config.slice.rawValue] ?? nil else {
            throw NSError(
                domain: "QualificationBasalExecutor",
                code: 9,
                userInfo: [
                    NSLocalizedDescriptionKey: "missing pinned binary digest for \(config.slice.rawValue)"
                ]
            )
        }
        let tuple = try ModelTuple(
            profile: config.profile,
            tupleSHA256: config.expectedTokenizerSHA256,
            tokenizerDigest: config.expectedTokenizerSHA256,
            runtimeBinaryDigest: sliceDigest,
            nUbatch: config.nUbatch
        )
        return (modelDir, tuple, env)
    }

    func evalQuestionsWithMode(
        config: QualificationRunConfig,
        stateReuse: StateReuseMode,
        stateText: String,
        maxStateTokens: Int,
        questions: [LoadedQualificationFixtures.QuestionSpec]
    ) throws -> [[Double]] {
        let (modelDir, tuple, env) = try loadDirectoryAndEnvelope(
            config: config,
            stateReuse: stateReuse
        )
        let engine = BasalRuntime()
        try engine.load(
            PreparedModelLoadRequest(
                modelTuple: tuple,
                modelDirectory: modelDir,
                envelope: env,
                slice: config.slice
            )
        )
        defer { engine.unload() }
        return try engine.withStateSession(
            stateText: stateText,
            maxStateTokens: maxStateTokens,
            modelTuple: tuple
        ) { session in
            var probs: [[Double]] = []
            for spec in questions {
                let q = try PromptQuestion(questionText: spec.question, answers: spec.answers)
                switch session.ask(question: q) {
                case .answered(let values, _, _):
                    probs.append(values.map(Double.init))
                case .unavailable(let reason):
                    throw NSError(
                        domain: "QualificationBasalExecutor",
                        code: 10,
                        userInfo: [NSLocalizedDescriptionKey: "ask failed: \(reason)"]
                    )
                }
            }
            return probs
        }
    }

    func measureShape(
        engine: BasalRuntime,
        tuple: ModelTuple,
        stateText: String,
        maxStateTokens: Int,
        questions: [LoadedQualificationFixtures.QuestionSpec],
        fixtureProfile: String,
        stateLengthKind: String,
        repetitions: Int
    ) throws -> [String: Any] {
        var itemSamples: [Double] = []
        var prefillSamples: [Double] = []
        var perQuestionSamples: [Double] = []

        let promptQuestions = try questions.map {
            try PromptQuestion(questionText: $0.question, answers: $0.answers)
        }

        for _ in 0..<max(1, repetitions) {
            let tItemStart = DispatchTime.now().uptimeNanoseconds
            if promptQuestions.isEmpty {
                _ = try engine.withStateSession(
                    stateText: stateText,
                    maxStateTokens: maxStateTokens,
                    modelTuple: tuple
                ) { _ in }
                let ms = elapsedMS(since: tItemStart)
                itemSamples.append(ms)
                prefillSamples.append(0.0)
                perQuestionSamples.append(0.0)
                continue
            }

            var qTimes: [Double] = []
            try engine.withStateSession(
                stateText: stateText,
                maxStateTokens: maxStateTokens,
                modelTuple: tuple
            ) { session in
                for pq in promptQuestions {
                    let tq0 = DispatchTime.now().uptimeNanoseconds
                    let obs = session.ask(question: pq)
                    let tqMS = elapsedMS(since: tq0)
                    guard case .answered = obs else {
                        throw NSError(
                            domain: "QualificationBasalExecutor",
                            code: 11,
                            userInfo: [NSLocalizedDescriptionKey: "ask returned unavailable"]
                        )
                    }
                    qTimes.append(tqMS)
                }
            }
            let itemMS = elapsedMS(since: tItemStart)
            itemSamples.append(itemMS)
            if qTimes.count >= 2 {
                let tailQ = Array(qTimes.dropFirst())
                let tailMed = percentile(tailQ, 0.50)
                prefillSamples.append(max(0.0, qTimes[0] - tailMed))
                perQuestionSamples.append(contentsOf: tailQ)
            } else if let first = qTimes.first {
                prefillSamples.append(first)
                perQuestionSamples.append(first)
            }
        }

        return [
            "questionCount": promptQuestions.count,
            "fixtureProfile": fixtureProfile,
            "stateLengthKind": stateLengthKind,
            "p50ItemMS": KernelMetricsSnapshot.round2(percentile(itemSamples, 0.50)),
            "p95ItemMS": KernelMetricsSnapshot.round2(percentile(itemSamples, 0.95)),
            "prefillP50MS": KernelMetricsSnapshot.round2(percentile(prefillSamples, 0.50)),
            "prefillP95MS": KernelMetricsSnapshot.round2(percentile(prefillSamples, 0.95)),
            "perQuestionP50MS": KernelMetricsSnapshot.round2(percentile(perQuestionSamples, 0.50)),
            "perQuestionP95MS": KernelMetricsSnapshot.round2(percentile(perQuestionSamples, 0.95)),
            "placementProbeEnabled": false,
        ]
    }

    func evaluateAgreementAndTokenizerRows(
        engine: BasalRuntime,
        tuple: ModelTuple,
        fixtures: LoadedQualificationFixtures,
        maxStateTokens: Int
    ) throws -> ([[Double]], [[String: Any]], [[String: Any]]) {
        var allProbs: [[Double]] = []
        var tokRows: [[String: Any]] = []

        if let medianPL = fixtures.states["median_pl"] {
            let probs = try engine.withStateSession(
                stateText: medianPL,
                maxStateTokens: maxStateTokens,
                modelTuple: tuple
            ) { session in
                var rows: [[Double]] = []
                for spec in fixtures.typicalQuestions {
                    let q = try PromptQuestion(questionText: spec.question, answers: spec.answers)
                    if case .answered(let values, _, _) = session.ask(question: q) {
                        rows.append(values.map { Double(String(format: "%.6f", $0)) ?? Double($0) })
                    }
                }
                return rows
            }
            allProbs.append(contentsOf: probs)
        }

        var f2Rows: [[String: Any]] = []
        for f2 in fixtures.format2TypeFixtures {
            let stateText = fixtures.states[f2.stateKey] ?? ""
            let f2Q = try Format2Question(
                name: f2.id,
                kind: f2.kind,
                instructions: f2.question,
                language: f2.language,
                keys: f2.answers,
                options: f2.answers
            )
            let res: Format2EvaluationResult = try engine.withStateSession(
                stateText: stateText,
                maxStateTokens: maxStateTokens
            ) { session in
                try session.ask(question: f2Q, orders: 1)
            }
            let probs = res.calibratedProbabilities.map {
                Double(String(format: "%.6f", $0)) ?? Double($0)
            }
            allProbs.append(probs)
            f2Rows.append([
                "id": f2.id,
                "kind": f2.kind.rawValue,
                "language": f2.language.rawValue,
                "inputTokens": res.inputTokenCount,
                "probabilities": probs,
            ])
        }

        for stateKey in ["median_pl", "window_pl", "median_en", "window_en", "special_token_neutralization"] {
            guard let text = fixtures.states[stateKey] else { continue }
            let renderedText =
                engine.loadedRenderer?.neutralizer.neutralize(text) ?? text
            let tokenIDs = try engine.tokenize(renderedText)
            tokRows.append([
                "stateKey": stateKey,
                "charCount": text.count,
                "utf8Bytes": text.utf8.count,
                "tokenCount": tokenIDs.count,
                "firstTokenIDs": Array(tokenIDs.prefix(12)),
                "lastTokenIDs": Array(tokenIDs.suffix(8)),
            ])
        }

        return (allProbs, f2Rows, tokRows)
    }

    func buildWorstCaseQuestions(
        _ base: [LoadedQualificationFixtures.QuestionSpec],
        maxCount: Int
    ) -> [LoadedQualificationFixtures.QuestionSpec] {
        guard !base.isEmpty else { return [] }
        var out: [LoadedQualificationFixtures.QuestionSpec] = []
        for idx in 0..<maxCount {
            let src = base[idx % base.count]
            out.append(
                LoadedQualificationFixtures.QuestionSpec(
                    id: "\(src.id)_\(idx + 1)",
                    question: src.question,
                    answers: src.answers
                )
            )
        }
        return out
    }

    func elapsedMS(since startNS: UInt64) -> Double {
        let now = DispatchTime.now().uptimeNanoseconds
        guard now >= startNS else { return 0.0 }
        return Double(now - startNS) / 1_000_000.0
    }

    func round3(_ value: Double) -> Double {
        (value * 1000.0).rounded() / 1000.0
    }

    func percentile(_ values: [Double], _ p: Double) -> Double {
        guard !values.isEmpty else { return 0.0 }
        let sorted = values.sorted()
        let rank = Int(ceil(p * Double(sorted.count))) - 1
        let clamped = max(0, min(sorted.count - 1, rank))
        return sorted[clamped]
    }
}
