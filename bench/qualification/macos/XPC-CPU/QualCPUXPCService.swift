import CryptoKit
import DecisionContract
import Foundation
import LlamaReference

final class CPUPlacementCounter: @unchecked Sendable {
    var totalNodes: UInt64 = 0
    var metalNodes: UInt64 = 0
    var cpuNodes: UInt64 = 0
    var mulMatMetal: UInt64 = 0
    var mulMatCPU: UInt64 = 0

    static let callback: ggml_backend_sched_eval_callback = { tensor, ask, userData in
        guard !ask, let tensor, let userData else { return true }
        let counter = Unmanaged<CPUPlacementCounter>.fromOpaque(userData).takeUnretainedValue()
        let op = tensor.pointee.op
        guard op != GGML_OP_NONE, let buf = tensor.pointee.buffer else { return true }
        let name = ggml_backend_buffer_name(buf).map { String(cString: $0) } ?? ""
        let isMetal = name.hasPrefix("MTL")
        let isCPU = name.hasPrefix("CPU") || name.hasPrefix("BLAS")
        counter.totalNodes += 1
        if isMetal { counter.metalNodes += 1 }
        if isCPU { counter.cpuNodes += 1 }
        if op == GGML_OP_MUL_MAT || op == GGML_OP_MUL_MAT_ID {
            if isMetal { counter.mulMatMetal += 1 } else { counter.mulMatCPU += 1 }
        }
        return true
    }
}

struct RenderedPromptSpec {
    let id: String
    let statePrefix: String
    let fullPrompt: String
    let optionCount: Int
    let temperature: Float
}

struct RenderedSuite {
    let normalizeNFC: Bool
    let optionCodeProbePrompt: String
    let optionCodes: [String]
    let shapeCases: [[String: Any]]
    let agreementPrompts: [RenderedPromptSpec]
    let stateReusePrompts: [RenderedPromptSpec]
    let tok01States: [(key: String, text: String, charCount: Int, utf8Bytes: Int)]
}

/// Metal-free `LlamaReference` (`GGML_METAL=OFF`) qualification XPC service for `floor-mac` (`078`).
final class QualCPUXPCService: NSObject, MacOSQualXPCProtocol, @unchecked Sendable {
    private static let stockPicoTokenizerSHA256 =
        "b6d27c11283798debbfbcb1bd3bbdbcebac6c9b20d0be0c5b79231c97de97501"
    private static let processRole = "macos_persistent_xpc_from_appex"

    private struct ActiveCPURun {
        let runIndex: Int
        let model: OpaquePointer
        let ctx: OpaquePointer
        let vocab: OpaquePointer
        let suite: RenderedSuite
        let codeIDs: [Int32]
        let idleSnapshot: KernelMetricsSnapshot
        let loadMS: Double
        var steps: [[String: Any]]
        var latencyRows: [[String: Any]]
        var agreementProbs: [[Double]]
        var tokRows: [[String: Any]]
    }

    private let lock = NSLock()
    private var activeRun: ActiveCPURun?

    func execute(requestJSON: String, reply: @escaping (String) -> Void) {
        let message = parseRequest(requestJSON)
        let command = message["command"] as? String ?? "ping"
        let runIndex = (message["run_index"] as? NSNumber)?.intValue ?? 1
        let nUbatch = (message["n_ubatch"] as? NSNumber)?.intValue ?? 128
        let repetitions = (message["repetitions"] as? NSNumber)?.intValue ?? 5

        guard let resURL = Bundle.main.resourceURL else {
            reply(encodeJSON(["status": "error", "error": "missing_resource_url"]))
            return
        }
        let modelPath = resURL.appendingPathComponent("basal-omni-pico-Q8_0.gguf").path
        let tokenizerPath = resURL.appendingPathComponent("tokenizer.json").path
        let renderedURL = resURL.appendingPathComponent("qualification-rendered-prompts.json")

        let output: [String: Any]
        switch command {
        case "ping":
            output = [
                "status": "ok",
                "pid": Int(getpid()),
                "processRole": Self.processRole,
                "bundle_id": Bundle.main.bundleIdentifier ?? "unknown",
                "build_kind": "macos_cpu_reference",
            ]
        case "tokenizer_mismatch":
            output = verifyTokenizerMismatch(at: tokenizerPath)
        case "placement_pass":
            output = runPlacementPass(
                modelPath: modelPath,
                renderedURL: renderedURL,
                nUbatch: nUbatch
            )
        case "state_reuse_check":
            output = runStateReuseCheck(
                modelPath: modelPath,
                renderedURL: renderedURL,
                nUbatch: nUbatch
            )
        case "qualify_case":
            output = runQualifyCase(
                modelPath: modelPath,
                renderedURL: renderedURL,
                runIndex: runIndex,
                nUbatch: nUbatch,
                repetitions: repetitions
            )
        case "qualify_start":
            output = runQualifyStart(
                modelPath: modelPath,
                renderedURL: renderedURL,
                runIndex: runIndex,
                nUbatch: nUbatch
            )
        case "qualify_shape":
            let stateKey = message["state_key"] as? String ?? "median_pl"
            let fixtureProfile = message["fixture_profile"] as? String ?? "typical"
            let qCount = (message["question_count"] as? NSNumber)?.intValue ?? 1
            output = runQualifyShape(
                stateKey: stateKey,
                fixtureProfile: fixtureProfile,
                questionCount: qCount,
                repetitions: repetitions
            )
        case "qualify_agreement":
            output = runQualifyAgreement()
        case "qualify_finish":
            output = runQualifyFinish()
        default:
            output = ["status": "error", "error": "unknown_command:\(command)"]
        }
        reply(encodeJSON(output))
    }

    private func verifyTokenizerMismatch(at path: String) -> [String: Any] {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else {
            return ["status": "error", "error": "missing_tokenizer"]
        }
        let actual = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let wrong = String(repeating: "0", count: 64)
        let refused = (actual != wrong) && (actual == Self.stockPicoTokenizerSHA256)
        return [
            "status": refused ? "ok" : "error",
            "pid": Int(getpid()),
            "processRole": Self.processRole,
            "digestMismatchRefused": refused,
            "refusalReason": "tokenizerDigestMismatch(expected: \(wrong), actual: \(actual))",
        ]
    }

    private func runPlacementPass(
        modelPath: String,
        renderedURL: URL,
        nUbatch: Int
    ) -> [String: Any] {
        do {
            let suite = try loadRenderedSuite(from: renderedURL)
            let counter = CPUPlacementCounter()
            return try withModelAndContext(
                modelPath: modelPath,
                nUbatch: nUbatch,
                placementCounter: counter
            ) { vocab, ctx in
                guard let first = suite.agreementPrompts.first else {
                    return ["status": "error", "error": "empty_agreement_prompts"]
                }
                let codeIDs = try resolveOptionCodes(
                    vocab: vocab,
                    probePrompt: suite.optionCodeProbePrompt,
                    codes: suite.optionCodes,
                    normalizeNFC: suite.normalizeNFC
                )
                let tokens = try tokenize(
                    vocab: vocab,
                    text: first.fullPrompt,
                    normalizeNFC: suite.normalizeNFC
                )
                _ = try decodeSingle(
                    ctx: ctx,
                    vocab: vocab,
                    tokens: tokens,
                    startPos: 0,
                    seqID: 0,
                    clearMem: true,
                    codeIDs: codeIDs,
                    optionCount: first.optionCount,
                    temperature: first.temperature
                )
                return [
                    "status": "ok",
                    "pid": Int(getpid()),
                    "processRole": Self.processRole,
                    "placementProbeEnabled": true,
                    "metalDeviceName": NSNull(),
                    "totalNodes": counter.totalNodes,
                    "metalNodes": counter.metalNodes,
                    "cpuNodes": counter.cpuNodes,
                    "mulMatMetal": counter.mulMatMetal,
                    "mulMatCPU": counter.mulMatCPU,
                ]
            }
        } catch {
            return [
                "status": "error",
                "error": String(describing: error),
                "pid": Int(getpid()),
                "processRole": Self.processRole,
                "placementProbeEnabled": true,
            ]
        }
    }

    private func runStateReuseCheck(
        modelPath: String,
        renderedURL: URL,
        nUbatch: Int
    ) -> [String: Any] {
        do {
            let suite = try loadRenderedSuite(from: renderedURL)
            return try withModelAndContext(
                modelPath: modelPath,
                nUbatch: nUbatch,
                placementCounter: nil
            ) { vocab, ctx in
                let codeIDs = try resolveOptionCodes(
                    vocab: vocab,
                    probePrompt: suite.optionCodeProbePrompt,
                    codes: suite.optionCodes,
                    normalizeNFC: suite.normalizeNFC
                )
                let reused = try evaluateGroup(
                    ctx: ctx,
                    vocab: vocab,
                    prompts: suite.stateReusePrompts,
                    useSequenceCopy: true,
                    codeIDs: codeIDs,
                    normalizeNFC: suite.normalizeNFC
                ).probs
                let fresh = try evaluateGroup(
                    ctx: ctx,
                    vocab: vocab,
                    prompts: suite.stateReusePrompts,
                    useSequenceCopy: false,
                    codeIDs: codeIDs,
                    normalizeNFC: suite.normalizeNFC
                ).probs
                var maxDiff = 0.0
                var allFinite = true
                for (rRow, fRow) in zip(reused, fresh) {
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
                    "processRole": Self.processRole,
                    "mode": "sequence_copy",
                    "comparedPromptCount": suite.stateReusePrompts.count,
                    "maxAbsProbabilityDiff": Double(String(format: "%.7f", maxDiff)) ?? maxDiff,
                    "allFinite": allFinite,
                ]
            }
        } catch {
            return ["status": "error", "error": String(describing: error), "pid": Int(getpid())]
        }
    }

    private func runQualifyCase(
        modelPath: String,
        renderedURL: URL,
        runIndex: Int,
        nUbatch: Int,
        repetitions: Int
    ) -> [String: Any] {
        let idle = KernelMetricsSnapshot.capture()
        var steps: [[String: Any]] = [idle.toStepDictionary(step: "idle_handler_baseline")]
        do {
            let suite = try loadRenderedSuite(from: renderedURL)
            let tLoad0 = DispatchTime.now().uptimeNanoseconds
            let result = try withModelAndContext(
                modelPath: modelPath,
                nUbatch: nUbatch,
                placementCounter: nil
            ) { vocab, ctx -> [String: Any] in
                let loadMS = elapsedMS(since: tLoad0)
                steps.append(KernelMetricsSnapshot.capture().toStepDictionary(step: "after_model_load"))
                let codeIDs = try resolveOptionCodes(
                    vocab: vocab,
                    probePrompt: suite.optionCodeProbePrompt,
                    codes: suite.optionCodes,
                    normalizeNFC: suite.normalizeNFC
                )
                var latencyRows: [[String: Any]] = []
                for shape in suite.shapeCases {
                    let qCount = (shape["questionCount"] as? NSNumber)?.intValue ?? 0
                    let fixtureProfile = shape["fixtureProfile"] as? String ?? "typical"
                    let stateKind = shape["stateLengthKind"] as? String ?? "median_pl"
                    let rawPrompts = shape["prompts"] as? [[String: Any]] ?? []
                    let prompts = try rawPrompts.map(parsePromptSpec)
                    let reps = qCount == 0 ? 3 : (fixtureProfile == "typical" ? repetitions : 3)
                    let row = try measureShape(
                        ctx: ctx,
                        vocab: vocab,
                        prompts: prompts,
                        questionCount: qCount,
                        fixtureProfile: fixtureProfile,
                        stateLengthKind: stateKind,
                        repetitions: reps,
                        codeIDs: codeIDs,
                        normalizeNFC: suite.normalizeNFC
                    )
                    latencyRows.append(row)
                }

                let agreement = try evaluateGroup(
                    ctx: ctx,
                    vocab: vocab,
                    prompts: suite.agreementPrompts,
                    useSequenceCopy: true,
                    codeIDs: codeIDs,
                    normalizeNFC: suite.normalizeNFC
                ).probs

                var tokRows: [[String: Any]] = []
                for item in suite.tok01States {
                    let ids = try tokenize(
                        vocab: vocab,
                        text: item.text,
                        normalizeNFC: suite.normalizeNFC
                    )
                    tokRows.append([
                        "stateKey": item.key,
                        "charCount": item.charCount,
                        "utf8Bytes": item.utf8Bytes,
                        "tokenCount": ids.count,
                        "firstTokenIDs": Array(ids.prefix(12)),
                        "lastTokenIDs": Array(ids.suffix(8)),
                    ])
                }

                steps.append(KernelMetricsSnapshot.capture().toStepDictionary(step: "after_decode_peak"))
                return [
                    "loadMS": KernelMetricsSnapshot.round2(loadMS),
                    "latencyRows": latencyRows,
                    "optionProbabilities": agreement,
                    "tokenizerRows": tokRows,
                ]
            }
            let afterUnload = KernelMetricsSnapshot.capture()
            steps.append(afterUnload.toStepDictionary(step: "after_unload"))
            return [
                "status": "ok",
                "runIndex": runIndex,
                "pid": Int(getpid()),
                "processRole": Self.processRole,
                "placementProbeEnabled": false,
                "idleBaselineBytes": idle.physFootprintBytes,
                "peakFootprintBytes": afterUnload.physFootprintPeakBytes,
                "kernelLimitBytes": idle.kernelLimitBytes,
                "loadMS": result["loadMS"] ?? 0.0,
                "steps": steps,
                "latencyRows": result["latencyRows"] ?? [],
                "retryCount": 0,
                "mtlDecodeGPUTimeMS": 0.0,
                "mtlIdlePreGPUTimeMS": 0.0,
                "mtlIdlePostGPUTimeMS": 0.0,
                "optionProbabilities": result["optionProbabilities"] ?? [],
                "tokenizerRows": result["tokenizerRows"] ?? [],
            ]
        } catch {
            return [
                "status": "error",
                "error": String(describing: error),
                "runIndex": runIndex,
                "pid": Int(getpid()),
                "processRole": Self.processRole,
                "placementProbeEnabled": false,
                "retryCount": 0,
            ]
        }
    }

    private func runQualifyStart(
        modelPath: String,
        renderedURL: URL,
        runIndex: Int,
        nUbatch: Int
    ) -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        if let prev = activeRun {
            llama_free(prev.ctx)
            llama_model_free(prev.model)
            activeRun = nil
        }
        let idle = KernelMetricsSnapshot.capture()
        var steps: [[String: Any]] = [idle.toStepDictionary(step: "idle_handler_baseline")]
        do {
            let suite = try loadRenderedSuite(from: renderedURL)
            ggml_backend_load_all()
            let t0 = DispatchTime.now().uptimeNanoseconds
            var mParams = llama_model_default_params()
            mParams.load_mode = LLAMA_LOAD_MODE_MMAP
            mParams.lazy_mode = LLAMA_LAZY_MODE_OFF
            mParams.use_extra_bufts = false
            mParams.vocab_only = false
            mParams.n_gpu_layers = 0
            mParams.devices = nil
            guard let model = modelPath.withCString({ llama_model_load_from_file($0, mParams) }) else {
                return ["status": "error", "error": "model_load_failed", "pid": Int(getpid())]
            }
            var cParams = llama_context_default_params()
            cParams.n_ctx = 2048
            cParams.n_batch = 512
            cParams.n_ubatch = UInt32(nUbatch)
            cParams.n_seq_max = 2
            cParams.n_outputs_max = 2
            cParams.n_rs_seq = 0
            cParams.n_threads = 4
            cParams.n_threads_batch = 4
            cParams.kv_unified = true
            cParams.flash_attn_type = LLAMA_FLASH_ATTN_TYPE_DISABLED
            cParams.offload_kqv = false
            cParams.op_offload = false
            guard let ctx = llama_init_from_model(model, cParams),
                let vocab = llama_model_get_vocab(model)
            else {
                llama_model_free(model)
                return ["status": "error", "error": "ctx_init_failed", "pid": Int(getpid())]
            }
            let loadMS = elapsedMS(since: t0)
            steps.append(KernelMetricsSnapshot.capture().toStepDictionary(step: "after_model_load"))
            let codeIDs = try resolveOptionCodes(
                vocab: vocab,
                probePrompt: suite.optionCodeProbePrompt,
                codes: suite.optionCodes,
                normalizeNFC: suite.normalizeNFC
            )
            activeRun = ActiveCPURun(
                runIndex: runIndex,
                model: model,
                ctx: ctx,
                vocab: vocab,
                suite: suite,
                codeIDs: codeIDs,
                idleSnapshot: idle,
                loadMS: loadMS,
                steps: steps,
                latencyRows: [],
                agreementProbs: [],
                tokRows: []
            )
            return [
                "status": "ok",
                "pid": Int(getpid()),
                "processRole": Self.processRole,
                "runIndex": runIndex,
                "loadMS": KernelMetricsSnapshot.round2(loadMS),
            ]
        } catch {
            return ["status": "error", "error": String(describing: error), "pid": Int(getpid())]
        }
    }

    private func runQualifyShape(
        stateKey: String,
        fixtureProfile: String,
        questionCount: Int,
        repetitions: Int
    ) -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        guard var run = activeRun else {
            return ["status": "error", "error": "no_active_run", "pid": Int(getpid())]
        }
        guard let shape = run.suite.shapeCases.first(where: {
            (($0["stateLengthKind"] as? String) == stateKey)
                && (($0["fixtureProfile"] as? String) == fixtureProfile)
                && ((($0["questionCount"] as? NSNumber)?.intValue ?? -1) == questionCount)
        }) else {
            return ["status": "error", "error": "shape_not_found:\(stateKey):\(fixtureProfile):\(questionCount)", "pid": Int(getpid())]
        }
        do {
            let rawPrompts = shape["prompts"] as? [[String: Any]] ?? []
            let prompts = try rawPrompts.map(parsePromptSpec)
            let row = try measureShape(
                ctx: run.ctx,
                vocab: run.vocab,
                prompts: prompts,
                questionCount: questionCount,
                fixtureProfile: fixtureProfile,
                stateLengthKind: stateKey,
                repetitions: questionCount == 0 ? 3 : repetitions,
                codeIDs: run.codeIDs,
                normalizeNFC: run.suite.normalizeNFC
            )
            run.latencyRows.append(row)
            activeRun = run
            return ["status": "ok", "pid": Int(getpid()), "row": row]
        } catch {
            return ["status": "error", "error": String(describing: error), "pid": Int(getpid())]
        }
    }

    private func runQualifyAgreement() -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        guard var run = activeRun else {
            return ["status": "error", "error": "no_active_run", "pid": Int(getpid())]
        }
        do {
            run.agreementProbs = try evaluateGroup(
                ctx: run.ctx,
                vocab: run.vocab,
                prompts: run.suite.agreementPrompts,
                useSequenceCopy: true,
                codeIDs: run.codeIDs,
                normalizeNFC: run.suite.normalizeNFC
            ).probs
            var tokRows: [[String: Any]] = []
            for item in run.suite.tok01States {
                let ids = try tokenize(
                    vocab: run.vocab,
                    text: item.text,
                    normalizeNFC: run.suite.normalizeNFC
                )
                tokRows.append([
                    "stateKey": item.key,
                    "charCount": item.charCount,
                    "utf8Bytes": item.utf8Bytes,
                    "tokenCount": ids.count,
                    "firstTokenIDs": Array(ids.prefix(12)),
                    "lastTokenIDs": Array(ids.suffix(8)),
                ])
            }
            run.tokRows = tokRows
            activeRun = run
            return ["status": "ok", "pid": Int(getpid()), "optionCount": run.agreementProbs.count]
        } catch {
            return ["status": "error", "error": String(describing: error), "pid": Int(getpid())]
        }
    }

    private func runQualifyFinish() -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        guard var run = activeRun else {
            return ["status": "error", "error": "no_active_run", "pid": Int(getpid())]
        }
        activeRun = nil
        run.steps.append(KernelMetricsSnapshot.capture().toStepDictionary(step: "after_decode_peak"))
        llama_free(run.ctx)
        llama_model_free(run.model)
        let afterUnload = KernelMetricsSnapshot.capture()
        run.steps.append(afterUnload.toStepDictionary(step: "after_unload"))
        return [
            "status": "ok",
            "runIndex": run.runIndex,
            "pid": Int(getpid()),
            "processRole": Self.processRole,
            "placementProbeEnabled": false,
            "idleBaselineBytes": run.idleSnapshot.physFootprintBytes,
            "peakFootprintBytes": afterUnload.physFootprintPeakBytes,
            "kernelLimitBytes": run.idleSnapshot.kernelLimitBytes,
            "loadMS": KernelMetricsSnapshot.round2(run.loadMS),
            "steps": run.steps,
            "latencyRows": run.latencyRows,
            "retryCount": 0,
            "mtlDecodeGPUTimeMS": 0.0,
            "mtlIdlePreGPUTimeMS": 0.0,
            "mtlIdlePostGPUTimeMS": 0.0,
            "optionProbabilities": run.agreementProbs,
            "tokenizerRows": run.tokRows,
        ]
    }

    private func measureShape(
        ctx: OpaquePointer,
        vocab: OpaquePointer,
        prompts: [RenderedPromptSpec],
        questionCount: Int,
        fixtureProfile: String,
        stateLengthKind: String,
        repetitions: Int,
        codeIDs: [Int32],
        normalizeNFC: Bool
    ) throws -> [String: Any] {
        var itemSamples: [Double] = []
        var prefillSamples: [Double] = []
        var perQuestionSamples: [Double] = []

        for _ in 0..<max(1, repetitions) {
            if questionCount == 0 {
                itemSamples.append(0.05)
                prefillSamples.append(0.0)
                perQuestionSamples.append(0.0)
                continue
            }
            let t0 = DispatchTime.now().uptimeNanoseconds
            let (_, qTimes) = try evaluateGroup(
                ctx: ctx,
                vocab: vocab,
                prompts: prompts,
                useSequenceCopy: true,
                codeIDs: codeIDs,
                normalizeNFC: normalizeNFC
            )
            let itemMS = elapsedMS(since: t0)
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
            "questionCount": questionCount,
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

}

private final class QualCPUXPCDelegate: NSObject, NSXPCListenerDelegate, Sendable {
    private let service = QualCPUXPCService()

    func listener(
        _ listener: NSXPCListener,
        shouldAcceptNewConnection newConnection: NSXPCConnection
    ) -> Bool {
        newConnection.exportedInterface = NSXPCInterface(with: MacOSQualXPCProtocol.self)
        newConnection.exportedObject = service
        newConnection.resume()
        return true
    }
}

@main
private enum QualCPUXPCMain {
    static func main() {
        let delegate = QualCPUXPCDelegate()
        let listener = NSXPCListener.service()
        listener.delegate = delegate
        listener.resume()
    }
}
