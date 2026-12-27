import BasalRuntime
import DecisionContract
import Foundation
import Testing

extension Tag {
    @Tag static var task072: Self
}

/// Deterministic fake `LlamaContextSession` that simulates token-dependent logits identically
/// across reused (`seq 0` + `seq_cp` + `seq 1`) and fresh (`seq 0`) paths while recording every
/// boundary call (`072-bdd` B1, B2, B3, B4, B6, B7, A3).
private final class RecordingFakeContextSession: LlamaContextSession, @unchecked Sendable {
    let supportsSequenceCopy: Bool
    var failCopyAtRuntime = false
    var decodeDelayMicroseconds: UInt32 = 0

    private let lock = NSLock()
    private(set) var decodeSteps: [LlamaDecodeStep] = []
    private(set) var copyCalls: [(from: Int32, to: Int32)] = []
    private(set) var clearCalls = 0
    private(set) var seq0PrefillEvents = 0
    private(set) var maxConcurrentDecodes = 0
    private var activeDecodes = 0
    private var sequences: [Int32: [Int32]] = [:]
    private var lastDecodedSeq: Int32 = 0

    init(supportsSequenceCopy: Bool = true) {
        self.supportsSequenceCopy = supportsSequenceCopy
    }

    func tokenize(_ text: String, normalizeNFC: Bool) throws(BasalRuntimeError) -> [Int32] {
        let prepared = normalizeNFC ? text.precomposedStringWithCanonicalMapping : text
        let prefill = Format2OptionCodes.prefill
        if let range = prepared.range(of: prefill, options: .backwards) {
            let suffix = String(prepared[range.upperBound...])
            let base = String(prepared[..<range.upperBound]).utf8.map(Int32.init)
            if suffix.isEmpty {
                return base
            }
            if let idx = Format2OptionCodes.codes.firstIndex(of: suffix) {
                return base + [Int32(10_000 + idx)]
            }
            return base + suffix.utf8.map(Int32.init)
        }
        return prepared.utf8.map(Int32.init)
    }

    func clearMemory() throws(BasalRuntimeError) {
        lock.lock()
        clearCalls += 1
        sequences.removeAll()
        lock.unlock()
    }

    func removeSequence(_ seqID: Int32) throws(BasalRuntimeError) {
        lock.lock()
        sequences.removeValue(forKey: seqID)
        lock.unlock()
    }

    func copySequence(from sourceSeqID: Int32, to destSeqID: Int32) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        copyCalls.append((sourceSeqID, destSeqID))
        guard supportsSequenceCopy && !failCopyAtRuntime else {
            return false
        }
        sequences[destSeqID] = sequences[sourceSeqID] ?? []
        return true
    }

    func decode(_ step: LlamaDecodeStep) throws(BasalRuntimeError) {
        lock.lock()
        activeDecodes += 1
        maxConcurrentDecodes = max(maxConcurrentDecodes, activeDecodes)
        decodeSteps.append(step)
        if step.seqID == 0 && step.startPosition == 0 && !step.requestLogitsOnLastToken {
            seq0PrefillEvents += 1
        }
        var existing = sequences[step.seqID] ?? []
        let start = Int(step.startPosition)
        if start < existing.count {
            existing.removeLast(existing.count - start)
        }
        existing.append(contentsOf: step.tokens)
        sequences[step.seqID] = existing
        lastDecodedSeq = step.seqID
        lock.unlock()

        if decodeDelayMicroseconds > 0 {
            usleep(decodeDelayMicroseconds)
        }

        lock.lock()
        activeDecodes -= 1
        lock.unlock()
    }

    func readLogits(for tokenIDs: [Int32]) throws(BasalRuntimeError) -> [Float] {
        lock.lock()
        let activeTokens = sequences[lastDecodedSeq] ?? []
        lock.unlock()
        // Deterministic polynomial hash over exact decoded token sequence so reused and fresh
        // decodes of the exact same token sequence yield identical logits.
        var acc: UInt64 = 14_695_981_039_346_656_037
        for token in activeTokens {
            acc ^= UInt64(bitPattern: Int64(token))
            acc &*= 1_099_511_628_211
        }
        return tokenIDs.enumerated().map { idx, tid in
            let mixed = (acc ^ UInt64(tid) ^ UInt64(idx * 131)) % 1000
            return Float(mixed) / 250.0 - 2.0
        }
    }

    func close() {}
}

private final class RecordingFakeExecutionBoundary: LlamaExecutionBoundary, @unchecked Sendable {
    let backends: [RegisteredBackendInfo]
    var supportsSequenceCopy: Bool
    var failCopyAtRuntime = false
    var decodeDelayMicroseconds: UInt32 = 0
    var footprintBytes: (currentBytes: UInt64, peakBytes: UInt64) = (
        48 * 1_048_576, 64 * 1_048_576
    )

    private let lock = NSLock()
    private(set) var loadCallCount = 0
    private(set) var freeCallCount = 0
    private(set) var createdSettings: [RuntimeSettings] = []
    private(set) var allContexts: [RecordingFakeContextSession] = []
    private(set) var lastContext: RecordingFakeContextSession?
    private(set) var loadTimestamps: [UInt64] = []

    init(
        backends: [RegisteredBackendInfo],
        supportsSequenceCopy: Bool = true
    ) {
        self.backends = backends
        self.supportsSequenceCopy = supportsSequenceCopy
    }

    func registeredBackends() -> [RegisteredBackendInfo] {
        backends
    }

    func loadModel(
        at path: String,
        settings: RuntimeSettings,
        deadline: MonotonicDeadline?
    ) throws -> LoadedModelHandle {
        lock.lock()
        loadCallCount += 1
        loadTimestamps.append(DispatchTime.now().uptimeNanoseconds)
        lock.unlock()
        return LoadedModelHandle(rawPointer: OpaquePointer(bitPattern: 0x1000 + loadCallCount)!)
    }

    func freeModel(_ handle: LoadedModelHandle) {
        lock.lock()
        freeCallCount += 1
        lock.unlock()
    }

    func createContext(
        model: LoadedModelHandle,
        settings: RuntimeSettings,
        placementProbe: PlacementEvalProbe?
    ) throws(BasalRuntimeError) -> any LlamaContextSession {
        let session = RecordingFakeContextSession(supportsSequenceCopy: supportsSequenceCopy)
        session.failCopyAtRuntime = failCopyAtRuntime
        session.decodeDelayMicroseconds = decodeDelayMicroseconds
        lock.lock()
        createdSettings.append(settings)
        allContexts.append(session)
        lastContext = session
        lock.unlock()
        return session
    }

    func reportFootprintBytes() -> (currentBytes: UInt64, peakBytes: UInt64) {
        footprintBytes
    }
}

private enum DecisionEngineFixtures {
    static let iosArm64Digest = PureSHA256.hashUTF8("072-ios-arm64-slice")
    static let macArm64Digest = PureSHA256.hashUTF8("072-macos-arm64-slice")

    static let iosBackends: [RegisteredBackendInfo] = [
        RegisteredBackendInfo(name: "CPU", description: "Apple Silicon", deviceType: .cpu),
        RegisteredBackendInfo(name: "BLAS", description: "Accelerate", deviceType: .accelerator),
    ]

    static let macBackends: [RegisteredBackendInfo] = [
        RegisteredBackendInfo(name: "CPU", description: "Apple Silicon", deviceType: .cpu),
        RegisteredBackendInfo(name: "BLAS", description: "Accelerate", deviceType: .accelerator),
        RegisteredBackendInfo(name: "MTL0", description: "Apple Metal GPU", deviceType: .gpu),
    ]

    static func makeFixtureDirectory(in root: URL) throws -> BasalModelDirectory {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let basalJSON =
            #"{"name":"fixture-basal","prompt":2,"readout":{"kind":"code logits","codes":255,"#
            + #""prefill":"{\"answer\": \""}}"#
        try Data(basalJSON.utf8).write(to: root.appendingPathComponent("basal.json"))
        try Data("synthetic-weights".utf8).write(to: root.appendingPathComponent("fixture.gguf"))
        let tokenizerJSON =
            #"{"added_tokens":[{"content":"<|im_start|>","special":true},"#
            + #"{"content":"<|im_end|>","special":true}],"normalizer":{"type":"NFC"}}"#
        try Data(tokenizerJSON.utf8).write(to: root.appendingPathComponent("tokenizer.json"))
        try Data(
            """
            {"bos_token":null,"additional_special_tokens":["<|im_start|>","<|im_end|>"]}
            """.utf8
        ).write(to: root.appendingPathComponent("tokenizer_config.json"))
        try Data(
            "<|im_start|>system\n<|im_end|>\n<think>\n\n</think>\n\n".utf8
        ).write(to: root.appendingPathComponent("chat_template.jinja"))
        try Data(
            """
            {"prompt":2,"orders":1,"temperature_per_prim":{"choice":1.15,"noul":1.0,"score":1.0}}
            """.utf8
        ).write(to: root.appendingPathComponent("CALIBRATION.json"))
        return try BasalModelDirectory.load(
            directoryPath: root.path,
            tokenizerBindingPolicy: .unboundHarness
        )
    }

    static func makeEnvelope(
        profile: ModelProfileKind,
        nCtx: Int? = nil,
        nBatch: Int? = 512,
        nUbatch: Int? = nil,
        nSeqMax: Int? = 2,
        nOutputsMax: Int? = 2,
        nRsSeq: Int = 0,
        sequencesPerDecode: Int = 1,
        stateReuse: StateReuseMode? = .sequenceCopy
    ) -> RuntimeEnvelope {
        let isIOS = profile == .iosDecision
        let binaryMap: [String: SHA256Digest?] =
            isIOS ? ["ios-arm64": iosArm64Digest] : ["macos-arm64": macArm64Digest]
        let gpuOffload: GPUOffloadEnvelope? =
            isIOS
            ? nil
            : GPUOffloadEnvelope(
                devices: ["metal"],
                nGPULayers: -1,
                splitMode: "none",
                mainGPU: 0,
                offloadKQV: true,
                opOffload: true
            )
        return RuntimeEnvelope(
            runtime: "llama.cpp",
            runtimeVersion: "b12110",
            buildBinarySHA256: binaryMap,
            backend: isIOS ? .cpu : .metal,
            metal: isIOS ? .forbidden : .required,
            gpuOffload: gpuOffload,
            loadMode: "mmap",
            useExtraBufts: false,
            kvUnified: true,
            flashAttnType: "disabled",
            lazyMode: "off",
            sequencesPerDecode: sequencesPerDecode,
            nRsSeq: nRsSeq,
            nSeqMax: nSeqMax,
            nCtx: nCtx ?? (isIOS ? 1024 : 2048),
            nBatch: nBatch,
            nUbatch: nUbatch ?? (isIOS ? 64 : 128),
            nOutputsMax: nOutputsMax,
            nThreads: 4,
            stateReuse: stateReuse
        )
    }

    static func makeLoadRequest(
        profile: ModelProfileKind,
        modelDir: BasalModelDirectory,
        envelope: RuntimeEnvelope,
        requestedShape: RuntimeShapeRequest? = nil
    ) throws -> PreparedModelLoadRequest {
        let slice: RuntimeSlice = profile == .iosDecision ? .iosArm64 : .macosArm64
        let binaryDigest = profile == .iosDecision ? iosArm64Digest : macArm64Digest
        let nUbatch = envelope.nUbatch ?? (profile == .iosDecision ? 64 : 128)
        let tuple = try ModelTuple(
            profile: profile,
            tupleSHA256: PureSHA256.hashUTF8("tuple-\(profile.rawValue)"),
            tokenizerDigest: modelDir.tokenizerBinding.sha256,
            runtimeBinaryDigest: binaryDigest,
            nUbatch: nUbatch
        )
        return PreparedModelLoadRequest(
            modelTuple: tuple,
            modelDirectory: modelDir,
            envelope: envelope,
            slice: slice,
            requestedShape: requestedShape
        )
    }

    static func withTempDir(_ name: String, _ body: (URL) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("072-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try body(dir)
    }

    static func withTempDirAsync(_ name: String, _ body: (URL) async throws -> Void) async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("072-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try await body(dir)
    }
}

@Suite("072 DecisionEngine state reuse, fallback, and serial execution", .tags(.task072))
struct DecisionEngineBehaviorTests {
    @Test(
        "@task-072 @REQ-RUNTIME-PROMPTS B1 decodes state once across 3 iOS and 9 macOS questions",
        .tags(.reqRuntimePrompts)
    )
    func decodesStateOnceAcrossMultiQuestionFiltersWithEarlyExitAndChunkedPrefill() throws {
        try DecisionEngineFixtures.withTempDir("b1-ios-mac") { root in
            let dir = try DecisionEngineFixtures.makeFixtureDirectory(in: root)
            try assertIOSThreeQuestionEarlyExit(dir: dir)
            try assertMacOSNineQuestionChunkedPrefill(dir: dir)
        }
    }

    private func assertIOSThreeQuestionEarlyExit(dir: BasalModelDirectory) throws {
        let boundary = RecordingFakeExecutionBoundary(backends: DecisionEngineFixtures.iosBackends)
        let engine: any DecisionEngine = BasalRuntime(boundary: boundary)
        let req = try DecisionEngineFixtures.makeLoadRequest(
            profile: .iosDecision,
            modelDir: dir,
            envelope: DecisionEngineFixtures.makeEnvelope(profile: .iosDecision)
        )
        try engine.load(req)
        defer { engine.unload() }

        let state = String(repeating: "City bus route 14 arrives at noon. ", count: 17)
        #expect(state.utf8.count > 512 && state.utf8.count < 600)
        let questions = try (1...3).map {
            try PromptQuestion(
                questionText: "Is this post category \($0)?", answers: ["Yes", "No", "Unclear"])
        }
        var asked: [SHA256Digest] = []
        try engine.withStateSession(
            stateText: state,
            maxStateTokens: 600,
            modelTuple: req.modelTuple
        ) { session in
            for (idx, question) in questions.enumerated() {
                guard
                    case .answered(let probs, let digest, let prov) = session.ask(
                        question: question)
                else {
                    Issue.record("Expected answered observation for iOS Q\(idx + 1)")
                    return
                }
                #expect(
                    probs.count == 3 && digest == question.questionDigest && prov.stateReuseUsed)
                asked.append(digest)
                if idx == 1 { break }
            }
        }
        let ctx = try #require(boundary.lastContext)
        #expect(asked == [questions[0].questionDigest, questions[1].questionDigest])
        #expect(ctx.seq0PrefillEvents == 1 && ctx.copyCalls.count == 2)
        #expect(ctx.decodeSteps.contains { $0.seqID == 0 && $0.tokens.count == 512 })
        #expect(ctx.decodeSteps.allSatisfy { $0.tokens.count <= 512 })
        let report = engine.footprintReport()
        #expect(
            report.isLoaded && report.profile == .iosDecision
                && report.physicalFootprintBytes == 48 * 1_048_576)
    }

    private func assertMacOSNineQuestionChunkedPrefill(dir: BasalModelDirectory) throws {
        let boundary = RecordingFakeExecutionBoundary(backends: DecisionEngineFixtures.macBackends)
        let engine: any DecisionEngine = BasalRuntime(boundary: boundary)
        let req = try DecisionEngineFixtures.makeLoadRequest(
            profile: .macosDecision,
            modelDir: dir,
            envelope: DecisionEngineFixtures.makeEnvelope(profile: .macosDecision)
        )
        try engine.load(req)
        defer { engine.unload() }

        let state = String(repeating: "Municipal transit notice update. ", count: 36)
        #expect(state.utf8.count > 1024 && state.utf8.count < 1400)
        let questions = try (1...9).map {
            try PromptQuestion(
                questionText: "Does this post match rule \($0)?", answers: ["Yes", "No"])
        }
        let answered = try engine.withStateSession(
            stateText: state,
            maxStateTokens: 1400,
            modelTuple: req.modelTuple
        ) { session -> Int in
            questions.filter { question in
                if case .answered(let probs, _, let prov) = session.ask(question: question) {
                    return probs.count == 2 && prov.stateReuseUsed
                }
                return false
            }.count
        }
        let ctx = try #require(boundary.lastContext)
        #expect(answered == 9 && ctx.seq0PrefillEvents == 1 && ctx.copyCalls.count == 9)
        #expect(ctx.decodeSteps.filter { $0.seqID == 0 }.count >= 3)
        #expect(ctx.decodeSteps.allSatisfy { $0.tokens.count <= 512 })
    }

    @Test(
        "@task-072 @REQ-RUNTIME-PROMPTS B2/B3 reused matches fresh within 0.01 and falls back without seq_cp",
        .tags(.reqRuntimePrompts)
    )
    func reusedStateMatchesFreshAndFallsBackWhenSequenceCopyUnsupported() throws {
        try DecisionEngineFixtures.withTempDir("b2-b3") { root in
            let dir = try DecisionEngineFixtures.makeFixtureDirectory(in: root)
            let questions = try [
                PromptQuestion(questionText: "Is this an ad?", answers: ["Yes", "No", "Unclear"]),
                PromptQuestion(questionText: "Does this attack someone?", answers: ["Yes", "No"]),
                PromptQuestion(questionText: "Czy ten wpis to reklama?", answers: ["Tak", "Nie"]),
            ]
            let state = "Daily museum hours start at ten in the morning."
            let req = try DecisionEngineFixtures.makeLoadRequest(
                profile: .iosDecision,
                modelDir: dir,
                envelope: DecisionEngineFixtures.makeEnvelope(profile: .iosDecision)
            )
            let reused = try evaluateBatch(
                req: req, state: state, questions: questions, mode: .sequenceCopy
            )
            let fallback = try evaluateBatch(
                req: req, state: state, questions: questions, mode: .unsupportedCopy
            )
            #expect(fallback.context.seq0PrefillEvents == 0 && fallback.context.copyCalls.isEmpty)
            #expect(fallback.context.decodeSteps.allSatisfy { $0.seqID == 0 })
            assertProbabilitiesWithinTolerance(reused.probs, fallback.probs, tolerance: 0.01)

            let runtimeFallback = try evaluateBatch(
                req: req, state: state, questions: questions, mode: .runtimeCopyFailure
            )
            assertProbabilitiesWithinTolerance(reused.probs, runtimeFallback.probs, tolerance: 0.01)
        }
    }

    private enum CopyMode { case sequenceCopy, unsupportedCopy, runtimeCopyFailure }

    private func evaluateBatch(
        req: PreparedModelLoadRequest,
        state: String,
        questions: [PromptQuestion],
        mode: CopyMode
    ) throws -> (probs: [[Float]], context: RecordingFakeContextSession) {
        let boundary = RecordingFakeExecutionBoundary(
            backends: DecisionEngineFixtures.iosBackends,
            supportsSequenceCopy: mode != .unsupportedCopy
        )
        boundary.failCopyAtRuntime = mode == .runtimeCopyFailure
        let engine = BasalRuntime(boundary: boundary)
        try engine.load(req)
        defer { engine.unload() }
        let probs: [[Float]] = try engine.withStateSession(
            stateText: state, maxStateTokens: 600, modelTuple: req.modelTuple
        ) { session in
            questions.compactMap { question in
                guard case .answered(let values, _, let prov) = session.ask(question: question)
                else { return nil }
                #expect(prov.stateReuseUsed == (mode == .sequenceCopy))
                return values
            }
        }
        #expect(probs.count == questions.count)
        return (probs, try #require(boundary.lastContext))
    }

    private func assertProbabilitiesWithinTolerance(
        _ lhs: [[Float]],
        _ rhs: [[Float]],
        tolerance: Float
    ) {
        #expect(lhs.count == rhs.count)
        for (rowA, rowB) in zip(lhs, rhs) {
            #expect(rowA.count == rowB.count)
            for (lhsVal, rhsVal) in zip(rowA, rowB) {
                #expect(abs(lhsVal - rhsVal) <= tolerance)
            }
        }
    }

    @Test("@task-072 B4 serializes concurrent item and load requests with single-sequence decode")
    func serializesConcurrentItemAndLoadWithSingleSequencePerDecode() throws {
        try DecisionEngineFixtures.withTempDir("b4-serial") { root in
            let dir = try DecisionEngineFixtures.makeFixtureDirectory(in: root)
            let boundary = RecordingFakeExecutionBoundary(
                backends: DecisionEngineFixtures.iosBackends)
            boundary.decodeDelayMicroseconds = 15_000
            let engine = BasalRuntime(boundary: boundary)
            let req = try DecisionEngineFixtures.makeLoadRequest(
                profile: .iosDecision,
                modelDir: dir,
                envelope: DecisionEngineFixtures.makeEnvelope(profile: .iosDecision)
            )
            try engine.load(req)
            defer { engine.unload() }

            let trace = try runConcurrentItemAndReload(engine: engine, req: req)
            let item1Start = try #require(trace.firstIndex(of: "item1-start"))
            let item1End = try #require(trace.firstIndex(of: "item1-end"))
            let item2Start = try #require(trace.firstIndex(of: "item2-start"))
            let item2End = try #require(trace.firstIndex(of: "item2-end"))
            let reloadDone = try #require(trace.firstIndex(of: "reload-done"))
            #expect(item1Start < item1End && item1End < item2Start && item2Start < item2End)
            #expect(reloadDone > item1End && (reloadDone < item2Start || reloadDone > item2End))
            #expect(boundary.loadCallCount == 2)
            let allSteps = boundary.allContexts.flatMap(\.decodeSteps)
            #expect(!allSteps.isEmpty)
            #expect(boundary.allContexts.allSatisfy { $0.maxConcurrentDecodes <= 1 })
            #expect(allSteps.allSatisfy { $0.sequenceCountPerToken == 1 })
        }
    }

    private func runConcurrentItemAndReload(
        engine: BasalRuntime,
        req: PreparedModelLoadRequest
    ) throws -> [String] {
        let question = try PromptQuestion(
            questionText: "Is this promotional?", answers: ["Yes", "No"])
        let events = SerialEventLog()
        let item1Started = DispatchSemaphore(value: 0)
        let group = DispatchGroup()
        let queue = DispatchQueue(label: "test.072.b4.concurrent", attributes: .concurrent)

        group.enter()
        queue.async {
            defer { group.leave() }
            try? engine.withStateSession(
                stateText: "First item text for serialization check.",
                maxStateTokens: 600,
                modelTuple: req.modelTuple
            ) { session in
                events.record("item1-start")
                item1Started.signal()
                _ = session.ask(question: question)
                _ = session.ask(question: question)
                events.record("item1-end")
            }
        }
        item1Started.wait()

        group.enter()
        queue.async {
            defer { group.leave() }
            try? engine.withStateSession(
                stateText: "Second item text queued behind item one.",
                maxStateTokens: 600,
                modelTuple: req.modelTuple
            ) { session in
                events.record("item2-start")
                _ = session.ask(question: question)
                events.record("item2-end")
            }
        }
        group.enter()
        queue.async {
            defer { group.leave() }
            try? engine.load(req)
            events.record("reload-done")
        }
        group.wait()
        return events.snapshot()
    }
}

@Suite("072 DecisionEngine Unicode cap, language runs, and envelope guards", .tags(.task072))
struct DecisionEngineGuardBehaviorTests {

    @Test("@task-072 B6 caps dense non-EN/PL Unicode once per item across multi-question session")
    func capsDenseUnicodeOncePerItemAcrossMultiQuestionSession() throws {
        try DecisionEngineFixtures.withTempDir("b6-unicode") { root in
            let dir = try DecisionEngineFixtures.makeFixtureDirectory(in: root)
            let boundary = RecordingFakeExecutionBoundary(
                backends: DecisionEngineFixtures.iosBackends)
            let engine = BasalRuntime(boundary: boundary)
            let req = try DecisionEngineFixtures.makeLoadRequest(
                profile: .iosDecision,
                modelDir: dir,
                envelope: DecisionEngineFixtures.makeEnvelope(profile: .iosDecision)
            )
            try engine.load(req)
            defer { engine.unload() }

            let denseState = String(repeating: "👨‍👩‍👧‍👦漢", count: 160)
            #expect(denseState.utf8.count > 1024)
            let questions = try (1...3).map { idx in
                try PromptQuestion(
                    questionText: "Check dense post \(idx)?", answers: ["Yes", "No"])
            }
            let maxStateTokens = Format2StateCapper.defaultMaxStateTokens(
                for: .iosDecision,
                nCtx: 1024
            )
            try engine.withStateSession(
                stateText: denseState,
                maxStateTokens: maxStateTokens,
                modelTuple: req.modelTuple
            ) { session in
                #expect(session.stateWasCapped)
                for question in questions {
                    guard case .answered(let probs, _, let prov) = session.ask(question: question)
                    else {
                        Issue.record("Expected dense Unicode prompt to stay within n_ctx after cap")
                        return
                    }
                    #expect(probs.count == 2 && prov.stateWasCapped && prov.stateReuseUsed)
                }
            }
            let ctx = try #require(boundary.lastContext)
            #expect(ctx.seq0PrefillEvents == 1)
            #expect(ctx.decodeSteps.allSatisfy { Int($0.startPosition) + $0.tokens.count <= 1024 })
        }
    }

    @Test("@task-072 B7 caches prefix lazily per contiguous EN/PL language run under n_seq_max=2")
    func cachesPrefixLazilyPerContiguousLanguageRun() throws {
        try DecisionEngineFixtures.withTempDir("b7-lang-runs") { root in
            let dir = try DecisionEngineFixtures.makeFixtureDirectory(in: root)
            let boundary = RecordingFakeExecutionBoundary(
                backends: DecisionEngineFixtures.iosBackends)
            let engine = BasalRuntime(boundary: boundary)
            let req = try DecisionEngineFixtures.makeLoadRequest(
                profile: .iosDecision,
                modelDir: dir,
                envelope: DecisionEngineFixtures.makeEnvelope(profile: .iosDecision)
            )
            try engine.load(req)
            defer { engine.unload() }

            let diacriticFreePost = "Plain ascii post discussing local bus schedules and routes."
            let en1 = try PromptQuestion(
                questionText: "Is this promotional?", answers: ["Yes", "No"])
            let en2 = try PromptQuestion(questionText: "Is this hostile?", answers: ["Yes", "No"])
            let pl1 = try PromptQuestion(
                questionText: "Czy ten wpis zawiera reklamę?", answers: ["Tak", "Nie"])
            let pl2 = try PromptQuestion(
                questionText: "Czy wpis obraża użytkownika?", answers: ["Tak", "Nie"])

            let langs1 = try askLanguages(
                engine: engine,
                post: diacriticFreePost,
                tuple: req.modelTuple,
                questions: [en1, en2, pl1, pl2]
            )
            #expect(langs1 == [.english, .english, .polish, .polish])
            let ctx = try #require(boundary.lastContext)
            #expect(ctx.seq0PrefillEvents == 2)

            let beforeInterleaved = ctx.seq0PrefillEvents
            let langs2 = try askLanguages(
                engine: engine,
                post: diacriticFreePost,
                tuple: req.modelTuple,
                questions: [en1, pl1, en2]
            )
            #expect(langs2 == [.english, .polish, .english])
            #expect(ctx.seq0PrefillEvents - beforeInterleaved == 3)
        }
    }

    private func askLanguages(
        engine: BasalRuntime,
        post: String,
        tuple: ModelTuple,
        questions: [PromptQuestion]
    ) throws -> [DecisionLanguage] {
        try engine.withStateSession(
            stateText: post,
            maxStateTokens: 600,
            modelTuple: tuple
        ) { session in
            questions.compactMap { question in
                guard case .answered(_, _, let prov) = session.ask(question: question) else {
                    Issue.record("Expected answered observation in language-run test")
                    return nil
                }
                return prov.language
            }
        }
    }

    @Test("@task-072 A1 refuses loading prepared tuple whose settings fall outside its envelope")
    func refusesLoadOutsideEnvelopeBeforeTouchingBoundary() throws {
        try DecisionEngineFixtures.withTempDir("a1-envelope") { root in
            let dir = try DecisionEngineFixtures.makeFixtureDirectory(in: root)
            let boundary = RecordingFakeExecutionBoundary(
                backends: DecisionEngineFixtures.iosBackends)
            let engine = BasalRuntime(boundary: boundary)

            let outOfEnvelopeShape = try DecisionEngineFixtures.makeLoadRequest(
                profile: .iosDecision,
                modelDir: dir,
                envelope: DecisionEngineFixtures.makeEnvelope(profile: .iosDecision),
                requestedShape: RuntimeShapeRequest(nCtx: 4096)
            )
            #expect(
                throws: DecisionEngineError.envelopeViolation(
                    .shapeOutsideEnvelope(field: "n_ctx", requested: 4096, allowed: 1024)
                )
            ) {
                try engine.load(outOfEnvelopeShape)
            }

            let badNRSeq = try DecisionEngineFixtures.makeLoadRequest(
                profile: .iosDecision,
                modelDir: dir,
                envelope: DecisionEngineFixtures.makeEnvelope(profile: .iosDecision, nRsSeq: 1)
            )
            #expect(
                throws: DecisionEngineError.envelopeViolation(.invalidRecurrentStateSnapshots(1))
            ) {
                try engine.load(badNRSeq)
            }

            let savedStateOnIOS = try DecisionEngineFixtures.makeLoadRequest(
                profile: .iosDecision,
                modelDir: dir,
                envelope: DecisionEngineFixtures.makeEnvelope(
                    profile: .iosDecision,
                    stateReuse: .savedSequenceState
                )
            )
            #expect(throws: DecisionEngineError.envelopeViolation(.iosSavedSequenceStateForbidden))
            {
                try engine.load(savedStateOnIOS)
            }
            #expect(boundary.loadCallCount == 0)
        }
    }

    @Test("@task-072 A3 iOS state reuse keeps n_rs_seq at 0 and makes zero saved-state calls")
    func iosStateReuseKeepsNRSeqZeroAndNeverUsesSavedSequenceState() throws {
        try DecisionEngineFixtures.withTempDir("a3-ios-nrsseq") { root in
            let dir = try DecisionEngineFixtures.makeFixtureDirectory(in: root)
            let boundary = RecordingFakeExecutionBoundary(
                backends: DecisionEngineFixtures.iosBackends)
            let engine = BasalRuntime(boundary: boundary)
            let req = try DecisionEngineFixtures.makeLoadRequest(
                profile: .iosDecision,
                modelDir: dir,
                envelope: DecisionEngineFixtures.makeEnvelope(profile: .iosDecision)
            )
            try engine.load(req)
            defer { engine.unload() }

            let loadedSettings = try #require(engine.loadedSettings)
            #expect(loadedSettings.nRsSeq == 0)
            #expect(loadedSettings.stateReuse == .sequenceCopy)
            #expect(
                boundary.createdSettings.allSatisfy {
                    $0.nRsSeq == 0 && $0.stateReuse == .sequenceCopy
                })

            let question = try PromptQuestion(
                questionText: "Is this sponsored?", answers: ["Yes", "No"])
            try engine.withStateSession(
                stateText: "Synthetic post for A3 check.",
                maxStateTokens: 600,
                modelTuple: req.modelTuple
            ) { session in
                guard case .answered(_, _, let prov) = session.ask(question: question) else {
                    Issue.record("Expected answered observation")
                    return
                }
                #expect(prov.stateReuseUsed)
            }
            let ctx = try #require(boundary.lastContext)
            #expect(ctx.copyCalls.count == 1)
            #expect(ctx.decodeSteps.allSatisfy { $0.sequenceCountPerToken == 1 })
        }
    }
}

private final class SerialEventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []

    func record(_ event: String) {
        lock.lock()
        entries.append(event)
        lock.unlock()
    }

    func snapshot() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }
}
