import BasalRuntime
import DecisionContract
import DecisionsCheckSupport
import Foundation
import ModelAdmission
import RuntimeExperiments

/// Executes runtime device checks (`DEC-01`, `TOK-01`, `MODEL-05`, and host load increment)
/// for `decisions check --manifest` (`072` Deliver 3, `B5`/`A2`).
///
/// Routes host-side `ios-decision` and `TOK-01` checks through Metal-free `decisions-reference`
/// (`GGML_METAL=OFF`) so headless CI runs cleanly without Metal.
enum DecisionsCheckRuntimeRunner {
    static let model05Tolerance: Double = 0.01

    private static let fixtureState = "The city library opens at nine every morning."
    private static let model05Questions: [(question: String, answers: [String])] = [
        ("Is this post a promotional advertisement?", ["Yes", "No", "Unclear"]),
        ("Does this post contain hostile personal attacks?", ["Yes", "No", "Unclear"]),
        ("Czy ten wpis jest reklamą lub ofertą sprzedaży?", ["Tak", "Nie", "Niejasne"]),
    ]

    static func run(context: StaticManifestCheckContext) -> ManifestCheckOutcome {
        if context.manifestOnly {
            return ManifestReportFormatter.admittedOutcome(
                context: context,
                deviceChecksByProfile: [:]
            )
        }
        #if os(macOS)
            return runMacOSHostChecks(context: context)
        #else
            return ManifestReportFormatter.runtimeFailureOutcome(
                context: context,
                failures: ["decisions check runtime verification is supported on macOS hosts only"],
                deviceChecksByProfile: [:]
            )
        #endif
    }
}

#if os(macOS)
    extension DecisionsCheckRuntimeRunner {
        private struct Dec01GoldenSummary {
            let requestCount: Int
            let promptCount: Int
        }

        private struct ReferencePayload {
            let optionCodeIDs: [Int32]
            let tok01Batch: [[Int32]]
            let model05AllFinite: Bool
            let model05Passed: Bool
            let model05MaxAbsDiff: Double
            let model05QuestionCount: Int
            let model05ReusedPrefills: Int
            let model05ReusedProbs: [[Float]]
            let hostBeforeBytes: UInt64
            let hostAfterBytes: UInt64
            let hostIncrementBytes: UInt64
            let hostPeakBytes: UInt64
        }

        private struct PreparedProfileRuntimeInputs {
            let profile: ProfileArtifactManifest
            let modelDir: BasalModelDirectory
            let renderer: Format2PromptRenderer
            let swiftTokenizer: Qwen35BPETokenizer
            let swiftCodeIDs: [Int32]
            let tok01Texts: [String]
            let tok01CorpusCount: Int
            let model05Cases: [PreparedModel05Case]
        }

        private struct PreparedModel05Case {
            let question: PromptQuestion
            let rendered: Format2RenderedPrompt
            let temperature: Float
        }

        private struct MetalCheckSummary {
            let maxAbsDiffVsFresh: Double
            let maxAbsDiffVsCPU: Double
            let beforeBytes: UInt64
            let afterBytes: UInt64
            let incrementBytes: UInt64
            let peakBytes: UInt64
        }

        struct ProcessOutput {
            let status: Int32
            let stdout: String
            let stderr: String
        }

        private struct CheckError: Error, CustomStringConvertible {
            let description: String
        }

        private static func runMacOSHostChecks(
            context: StaticManifestCheckContext
        ) -> ManifestCheckOutcome {
            let referenceBin: String
            do {
                referenceBin = try resolveReferenceBinary(explicit: context.referenceBinaryPath)
            } catch {
                return ManifestReportFormatter.runtimeFailureOutcome(
                    context: context,
                    failures: ["\(error)"],
                    deviceChecksByProfile: [:]
                )
            }

            let goldenSummary: Dec01GoldenSummary
            do {
                goldenSummary = try verifyVendoredFormat2Golden(
                    contractDir: context.contractPackage.contractDir
                )
            } catch {
                return ManifestReportFormatter.runtimeFailureOutcome(
                    context: context,
                    failures: ["DEC-01: \(error)"],
                    deviceChecksByProfile: [:]
                )
            }

            var checksByProfile: [ModelProfileKind: CanonicalJSONValue] = [:]
            var failures = missingTrimProfileFailures(for: context)
            for admitted in context.admitted {
                do {
                    let report = try runProfileChecks(
                        admitted: admitted,
                        context: context,
                        referenceBin: referenceBin,
                        golden: goldenSummary
                    )
                    checksByProfile[admitted.profile] = report
                } catch {
                    failures.append("\(admitted.profile.rawValue): \(error)")
                }
            }

            if !failures.isEmpty {
                return ManifestReportFormatter.runtimeFailureOutcome(
                    context: context,
                    failures: failures,
                    deviceChecksByProfile: checksByProfile
                )
            }
            return ManifestReportFormatter.admittedOutcome(
                context: context,
                deviceChecksByProfile: checksByProfile
            )
        }

        static func resolveReferenceBinary(explicit: String?) throws -> String {
            if let explicit {
                guard FileManager.default.isExecutableFile(atPath: explicit) else {
                    throw CheckError(
                        description: "PERF-08: --reference-bin '\(explicit)' is not executable"
                    )
                }
                return explicit
            }
            let selfURL = URL(fileURLWithPath: CommandLine.arguments[0])
                .resolvingSymlinksInPath()
                .standardizedFileURL
            let sibling = selfURL.deletingLastPathComponent()
                .appendingPathComponent("decisions-reference")
            guard FileManager.default.isExecutableFile(atPath: sibling.path) else {
                throw CheckError(
                    description: "PERF-08: missing sibling Metal-free 'decisions-reference' "
                        + "beside '\(selfURL.lastPathComponent)'; build decisions-reference or "
                        + "pass --reference-bin"
                )
            }
            return sibling.path
        }

        private static func verifyVendoredFormat2Golden(
            contractDir: URL
        ) throws -> Dec01GoldenSummary {
            let format2Dir = contractDir.appendingPathComponent("basal-format2", isDirectory: true)
            let metaURL = format2Dir.appendingPathComponent("pico-tokenizer-metadata.json")
            let promptsURL = format2Dir.appendingPathComponent("pico-golden-prompts.jsonl")
            let metaData = try Data(contentsOf: metaURL)
            let metaRoot = try OrderedJSONValue.parse(metaData)
            guard let rawSpecials = metaRoot.field("special_names")?.arrayElements else {
                throw CheckError(description: "invalid pico-tokenizer-metadata.json")
            }
            let specials = rawSpecials.compactMap(\.stringValue)
            let renderer = Format2PromptRenderer(
                chatTemplate: .qwen35NoThinking,
                neutralizer: Format2Neutralizer(specialTokenNames: specials)
            )
            let rawLines = try String(contentsOf: promptsURL, encoding: .utf8)
                .split(separator: "\n")
                .filter { !$0.isEmpty }
            var promptCount = 0
            for line in rawLines {
                promptCount += try verifySingleGoldenLine(String(line), renderer: renderer)
            }
            guard !rawLines.isEmpty, promptCount > 0 else {
                throw CheckError(description: "empty contract/basal-format2 golden corpus")
            }
            return Dec01GoldenSummary(requestCount: rawLines.count, promptCount: promptCount)
        }

        private static func verifySingleGoldenLine(
            _ line: String,
            renderer: Format2PromptRenderer
        ) throws -> Int {
            let root = try OrderedJSONValue.parse(line)
            guard let reqID = root.field("id")?.stringValue,
                let orders = root.field("orders")?.intValue,
                let request = root.field("request"),
                let stateText = request.field("state")?.pythonTextValue(),
                let entries = request.field("questions")?.objectEntries,
                let expectedPrompts = root.field("prompts")?.arrayElements
            else {
                throw CheckError(description: "malformed golden prompt row")
            }
            var actual: [Format2RenderedPrompt] = []
            for (qName, qJSON) in entries {
                let question = try Format2Question.parse(
                    name: qName,
                    json: qJSON,
                    stateText: stateText
                )
                actual.append(
                    contentsOf: try renderer.renderOrders(
                        state: stateText,
                        question: question,
                        orders: orders
                    )
                )
            }
            guard actual.count == expectedPrompts.count else {
                throw CheckError(
                    description: "golden case '\(reqID)' rendered \(actual.count) prompts, "
                        + "expected \(expectedPrompts.count)"
                )
            }
            for (rendered, expObj) in zip(actual, expectedPrompts) {
                guard let expPrompt = expObj.field("prompt")?.stringValue,
                    rendered.prompt == expPrompt
                else {
                    throw CheckError(description: "golden prompt mismatch in case '\(reqID)'")
                }
            }
            return actual.count
        }

        private static func runProfileChecks(
            admitted: AdmittedArtifact,
            context: StaticManifestCheckContext,
            referenceBin: String,
            golden: Dec01GoldenSummary
        ) throws -> CanonicalJSONValue {
            guard
                let profileManifest = context.manifest.profiles.first(where: {
                    $0.profile == admitted.profile.rawValue
                }),
                let spec = context.contractPackage.profiles[admitted.profile]
            else {
                throw CheckError(description: "missing profile spec in contract")
            }
            let inputs = try prepareProfileInputs(
                admitted: admitted,
                profile: profileManifest,
                context: context
            )
            let settings = try resolveHostSettings(
                profile: admitted.profile,
                baseEnvelope: spec.envelope
            )
            let reference = try runReferenceRuntimeCheck(
                referenceBin: referenceBin,
                inputs: inputs,
                settings: settings
            )
            try verifyOptionCodeAndTok01Parity(inputs: inputs, reference: reference)
            guard reference.model05AllFinite, reference.model05Passed else {
                let diffText = String(format: "%.6f", reference.model05MaxAbsDiff)
                throw CheckError(
                    description: "MODEL-05: CPU reference state-reuse diff \(diffText) "
                        + "exceeds tolerance \(model05Tolerance)"
                )
            }
            let derivationChecks = try runDerivationChecksIfTrimmed(
                context: context,
                profile: profileManifest,
                inputs: inputs,
                referenceBin: referenceBin
            )
            return try finalizeProfileDeviceChecks(
                ProfileChecksFinalizeInput(
                    admitted: admitted,
                    inputs: inputs,
                    spec: spec,
                    golden: golden,
                    reference: reference,
                    derivationChecks: derivationChecks
                )
            )
        }

        private static func missingTrimProfileFailures(
            for context: StaticManifestCheckContext
        ) -> [String] {
            guard context.derivationRecordPath != nil || context.parentModelPath != nil else {
                return []
            }
            let hasTrimProfile = context.admitted.contains { item in
                context.manifest.profiles.contains {
                    $0.profile == item.profile.rawValue && $0.derivation == .trim
                }
            }
            return hasTrimProfile
                ? []
                : ["MODEL-04: --derivation-record/--parent-model requires a trim profile"]
        }

        private static func runDerivationChecksIfTrimmed(
            context: StaticManifestCheckContext,
            profile: ProfileArtifactManifest,
            inputs: PreparedProfileRuntimeInputs,
            referenceBin: String
        ) throws -> CanonicalJSONValue? {
            guard profile.derivation == .trim else { return nil }
            return try DecisionsCheckDerivationRunner.validateAndCompare(
                DecisionsCheckDerivationRunner.ValidationRequest(
                    context: context,
                    profile: profile,
                    modelDir: inputs.modelDir,
                    renderer: inputs.renderer,
                    referenceBin: referenceBin
                )
            )
        }

        private struct ProfileChecksFinalizeInput {
            let admitted: AdmittedArtifact
            let inputs: PreparedProfileRuntimeInputs
            let spec: ProfileContractSpec
            let golden: Dec01GoldenSummary
            let reference: ReferencePayload
            let derivationChecks: CanonicalJSONValue?
        }

        private static func finalizeProfileDeviceChecks(
            _ data: ProfileChecksFinalizeInput
        ) throws -> CanonicalJSONValue {
            if data.admitted.profile == .macosDecision {
                let metal = try runMacOSMetalChecks(
                    admitted: data.admitted,
                    inputs: data.inputs,
                    spec: data.spec,
                    reference: data.reference
                )
                return buildMacOSDeviceChecksJSON(data, metal: metal)
            }
            return buildIOSDeviceChecksJSON(data)
        }

        private static func prepareProfileInputs(
            admitted: AdmittedArtifact,
            profile: ProfileArtifactManifest,
            context: StaticManifestCheckContext
        ) throws -> PreparedProfileRuntimeInputs {
            let modelDir = try BasalModelDirectory.loadBound(
                releaseDirectory: context.releaseDir,
                profile: profile,
                blobs: context.manifest.blobs,
                calibrationMode: .directoryDefault
            )
            let tokenizerURL = context.releaseDir.appendingPathComponent(profile.tokenizerPath)
            let swiftTokenizer = try Qwen35BPETokenizer.load(
                fromTokenizerJSON: tokenizerURL,
                pathLabel: profile.tokenizerPath,
                expectedSHA256: admitted.tokenizerBinding.sha256,
                expectedBytes: admitted.tokenizerBinding.bytes
            )
            let renderer = Format2PromptRenderer(
                chatTemplate: modelDir.chatTemplate,
                neutralizer: Format2Neutralizer(specialTokenNames: modelDir.specialTokenNames)
            )
            let swiftCodeIDs = try Format2OptionCodeValidator.validate(
                tokenizer: swiftTokenizer,
                probePrompt: renderer.optionCodeProbePrompt()
            )
            let model05Cases = try buildModel05Cases(
                renderer: renderer,
                calibration: modelDir.calibration
            )
            let corpusTexts = try loadTok01CorpusTexts(
                contractDir: context.contractPackage.contractDir
            )
            let tok01Texts = corpusTexts + model05Cases.map(\.rendered.prompt)
            return PreparedProfileRuntimeInputs(
                profile: profile,
                modelDir: modelDir,
                renderer: renderer,
                swiftTokenizer: swiftTokenizer,
                swiftCodeIDs: swiftCodeIDs,
                tok01Texts: tok01Texts,
                tok01CorpusCount: corpusTexts.count,
                model05Cases: model05Cases
            )
        }

        private static func buildModel05Cases(
            renderer: Format2PromptRenderer,
            calibration: Format2Calibration
        ) throws -> [PreparedModel05Case] {
            var out: [PreparedModel05Case] = []
            for spec in model05Questions {
                let promptQ = try PromptQuestion(
                    questionText: spec.question,
                    answers: spec.answers
                )
                let lang = Format2Language.detect(
                    state: fixtureState,
                    instructions: promptQ.questionText
                )
                let f2Q = try Format2Question(
                    name: promptQ.questionDigest.rawValue,
                    kind: .choice,
                    instructions: promptQ.questionText,
                    language: lang,
                    keys: promptQ.answers,
                    options: promptQ.answers
                )
                let rendered = try renderer.render(state: fixtureState, question: f2Q)
                let temp = calibration.temperature(for: .choice, optionCount: promptQ.answers.count)
                out.append(
                    PreparedModel05Case(
                        question: promptQ,
                        rendered: rendered,
                        temperature: temp
                    )
                )
            }
            return out
        }

        private static func loadTok01CorpusTexts(contractDir: URL) throws -> [String] {
            let corpusURL =
                contractDir
                .appendingPathComponent("tok01-parity", isDirectory: true)
                .appendingPathComponent("corpus.jsonl")
            let raw = try String(contentsOf: corpusURL, encoding: .utf8)
            var texts: [String] = []
            for line in raw.split(separator: "\n") where !line.isEmpty {
                let obj = try OrderedJSONValue.parse(String(line))
                guard let prompt = obj.field("prompt")?.stringValue else {
                    throw CheckError(
                        description: "TOK-01: malformed row in tok01-parity/corpus.jsonl")
                }
                texts.append(prompt)
            }
            guard !texts.isEmpty else {
                throw CheckError(description: "TOK-01: empty contract/tok01-parity/corpus.jsonl")
            }
            return texts
        }

        private static func resolveHostSettings(
            profile: ModelProfileKind,
            baseEnvelope: RuntimeEnvelope
        ) throws -> RuntimeSettings {
            let slice: RuntimeSlice = profile == .iosDecision ? .iosArm64 : .macosArm64
            let defaults = ExperimentalEnvelopeOverride.preQualificationDefaults(for: profile)
            return try defaults.resolveSettings(
                for: profile,
                slice: slice,
                baseEnvelope: baseEnvelope
            )
        }

        private static func runReferenceRuntimeCheck(
            referenceBin: String,
            inputs: PreparedProfileRuntimeInputs,
            settings: RuntimeSettings
        ) throws -> ReferencePayload {
            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent(
                    "decisions-ref-check-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }

            let inputURL = tempDir.appendingPathComponent("runtime-check-input.json")
            let inputPayload: [String: Any] = [
                "n_ctx": settings.nCtx,
                "n_batch": settings.nBatch,
                "n_ubatch": settings.nUbatch,
                "n_seq_max": settings.nSeqMax,
                "n_outputs_max": settings.nOutputsMax,
                "n_threads": settings.nThreads,
                "normalize_nfc": inputs.modelDir.requiresNFCBeforeTokenize,
                "option_code_probe_prompt": inputs.renderer.optionCodeProbePrompt(),
                "option_codes": Format2OptionCodes.codes,
                "tok01_texts": inputs.tok01Texts,
                "model05_cases": inputs.model05Cases.map { item -> [String: Any] in
                    [
                        "state_prefix": item.rendered.statePrefix ?? "",
                        "full_prompt": item.rendered.prompt,
                        "option_count": item.question.answers.count,
                        "temperature": Double(item.temperature),
                    ]
                },
            ]
            let jsonData = try JSONSerialization.data(withJSONObject: inputPayload, options: [])
            try jsonData.write(to: inputURL, options: .atomic)

            let output = try spawnProcess(
                executable: referenceBin,
                arguments: [
                    "runtime-check",
                    "--model", inputs.modelDir.ggufPath,
                    "--input", inputURL.path,
                ]
            )
            guard output.status == 0 else {
                let detail = output.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                throw CheckError(
                    description:
                        "decisions-reference runtime-check failed (exit \(output.status)): "
                        + (detail.isEmpty ? "no diagnostic output" : detail)
                )
            }
            return try parseReferenceOutput(output.stdout)
        }

        static func spawnProcess(
            executable: String,
            arguments: [String]
        ) throws -> ProcessOutput {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments

            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("decisions-proc-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }

            let stdoutURL = tempDir.appendingPathComponent("stdout")
            let stderrURL = tempDir.appendingPathComponent("stderr")
            FileManager.default.createFile(atPath: stdoutURL.path, contents: nil)
            FileManager.default.createFile(atPath: stderrURL.path, contents: nil)
            let outHandle = try FileHandle(forWritingTo: stdoutURL)
            let errHandle = try FileHandle(forWritingTo: stderrURL)
            process.standardOutput = outHandle
            process.standardError = errHandle

            try process.run()
            process.waitUntilExit()
            try outHandle.close()
            try errHandle.close()

            let stdout =
                String(data: (try? Data(contentsOf: stdoutURL)) ?? Data(), encoding: .utf8) ?? ""
            let stderr =
                String(data: (try? Data(contentsOf: stderrURL)) ?? Data(), encoding: .utf8) ?? ""
            return ProcessOutput(
                status: process.terminationStatus,
                stdout: stdout,
                stderr: stderr
            )
        }

        private static func parseReferenceOutput(_ raw: String) throws -> ReferencePayload {
            guard let data = raw.data(using: .utf8),
                let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                let rawCodeIDs = root["option_code_ids"] as? [Any],
                let rawBatch = root["tok01_batch"] as? [[Any]],
                let m05 = root["model_05"] as? [String: Any],
                let host = root["host_load_increment"] as? [String: Any]
            else {
                throw CheckError(description: "invalid JSON from decisions-reference runtime-check")
            }
            let codeIDs = rawCodeIDs.compactMap(StrictJSON.int).map(Int32.init)
            let tok01Batch = rawBatch.map { row in row.compactMap(StrictJSON.int).map(Int32.init) }
            guard let allFinite = m05["all_finite"] as? Bool,
                let passed = m05["passed"] as? Bool,
                let maxDiffStr = m05["max_abs_diff"] as? String,
                let maxDiff = Double(maxDiffStr),
                let questionCount = StrictJSON.int(m05["question_count"]),
                let reusedPrefills = StrictJSON.int(m05["reused_prefill_count"]),
                let rawReusedProbs = m05["reused_probabilities"] as? [[String]],
                let beforeBytes = StrictJSON.uint64(host["before_bytes"]),
                let afterBytes = StrictJSON.uint64(host["after_bytes"]),
                let incrementBytes = StrictJSON.uint64(host["increment_bytes"]),
                let peakBytes = StrictJSON.uint64(host["peak_bytes"])
            else {
                throw CheckError(description: "missing fields in decisions-reference output")
            }
            let reusedProbs = rawReusedProbs.map { row in row.compactMap(Float.init) }
            return ReferencePayload(
                optionCodeIDs: codeIDs,
                tok01Batch: tok01Batch,
                model05AllFinite: allFinite,
                model05Passed: passed,
                model05MaxAbsDiff: maxDiff,
                model05QuestionCount: questionCount,
                model05ReusedPrefills: reusedPrefills,
                model05ReusedProbs: reusedProbs,
                hostBeforeBytes: beforeBytes,
                hostAfterBytes: afterBytes,
                hostIncrementBytes: incrementBytes,
                hostPeakBytes: peakBytes
            )
        }

        private static func verifyOptionCodeAndTok01Parity(
            inputs: PreparedProfileRuntimeInputs,
            reference: ReferencePayload
        ) throws {
            guard reference.optionCodeIDs.count == Format2OptionCodes.maxOptions else {
                throw CheckError(
                    description: "DEC-01: expected \(Format2OptionCodes.maxOptions) option codes, "
                        + "got \(reference.optionCodeIDs.count)"
                )
            }
            guard reference.optionCodeIDs == inputs.swiftCodeIDs else {
                throw CheckError(
                    description: "TOK-01: option-code token IDs diverged between Swift BPE "
                        + "and Metal-free llama_tokenize"
                )
            }
            guard reference.tok01Batch.count == inputs.tok01Texts.count else {
                throw CheckError(
                    description: "TOK-01: llama_tokenize returned \(reference.tok01Batch.count) "
                        + "sequences for \(inputs.tok01Texts.count) prompts"
                )
            }
            for (idx, text) in inputs.tok01Texts.enumerated() {
                let swiftIDs = try inputs.swiftTokenizer.tokenize(text)
                let llamaIDs = reference.tok01Batch[idx]
                if swiftIDs != llamaIDs {
                    throw CheckError(
                        description: "TOK-01: token ID mismatch on prompt index \(idx) "
                            + "(swift=\(swiftIDs.count) tokens vs llama=\(llamaIDs.count) tokens)"
                    )
                }
            }
        }

        private static func runMacOSMetalChecks(
            admitted: AdmittedArtifact,
            inputs: PreparedProfileRuntimeInputs,
            spec: ProfileContractSpec,
            reference: ReferencePayload
        ) throws -> MetalCheckSummary {
            let defaults = ExperimentalEnvelopeOverride.preQualificationDefaults(
                for: .macosDecision
            )
            let tuple = try ModelTuple(
                profile: .macosDecision,
                tupleSHA256: admitted.tupleSHA256,
                tokenizerDigest: admitted.tokenizerBinding.sha256,
                runtimeBinaryDigest: try requireMacOSBinaryDigest(spec.envelope),
                nUbatch: defaults.nUbatch
            )
            let maxState = Format2StateCapper.defaultMaxStateTokens(
                for: .macosDecision,
                nCtx: defaults.nCtx
            )
            let reusedRun = try runSingleMetalPass(
                tuple: tuple,
                inputs: inputs,
                envelope: materializeEnvelope(
                    base: spec.envelope,
                    defaults: defaults,
                    stateReuse: .sequenceCopy
                ),
                maxStateTokens: maxState
            )
            let freshRun = try runSingleMetalPass(
                tuple: tuple,
                inputs: inputs,
                envelope: materializeEnvelope(
                    base: spec.envelope,
                    defaults: defaults,
                    stateReuse: .none
                ),
                maxStateTokens: maxState
            )
            return try summarizeMetalAgreement(
                reusedRun: reusedRun,
                freshProbs: freshRun.probs,
                cpuReferenceProbs: reference.model05ReusedProbs
            )
        }

        private struct MetalPassOutput {
            let probs: [[Float]]
            let beforeBytes: UInt64
            let afterBytes: UInt64
            let peakBytes: UInt64
        }

        private static func runSingleMetalPass(
            tuple: ModelTuple,
            inputs: PreparedProfileRuntimeInputs,
            envelope: RuntimeEnvelope,
            maxStateTokens: Int
        ) throws -> MetalPassOutput {
            let before = DarwinFootprintReader.readFootprintBytes()
            let engine = BasalRuntime()
            try engine.load(
                PreparedModelLoadRequest(
                    modelTuple: tuple,
                    modelDirectory: inputs.modelDir,
                    envelope: envelope,
                    slice: .macosArm64
                )
            )
            defer { engine.unload() }
            let afterLoad = engine.footprintReport()
            let probs = try evaluateOnEngine(
                engine: engine,
                tuple: tuple,
                maxStateTokens: maxStateTokens,
                cases: inputs.model05Cases
            )
            let postEvalPeak = engine.footprintReport().physicalFootprintPeakBytes
            return MetalPassOutput(
                probs: probs,
                beforeBytes: before.currentBytes,
                afterBytes: afterLoad.physicalFootprintBytes,
                peakBytes: max(postEvalPeak, afterLoad.physicalFootprintPeakBytes)
            )
        }

        private static func summarizeMetalAgreement(
            reusedRun: MetalPassOutput,
            freshProbs: [[Float]],
            cpuReferenceProbs: [[Float]]
        ) throws -> MetalCheckSummary {
            let (diffVsFresh, finiteA) = computeMaxAbsDiff(reusedRun.probs, freshProbs)
            let (diffVsCPU, finiteB) = computeMaxAbsDiff(reusedRun.probs, cpuReferenceProbs)
            guard finiteA && finiteB else {
                throw CheckError(description: "MODEL-05: Metal readout produced non-finite value")
            }
            guard diffVsFresh <= model05Tolerance else {
                throw CheckError(
                    description: "MODEL-05: Metal state-reuse diff "
                        + "\(String(format: "%.6f", diffVsFresh)) exceeds \(model05Tolerance)"
                )
            }
            guard diffVsCPU <= model05Tolerance else {
                throw CheckError(
                    description: "MODEL-05: Metal vs CPU reference diff "
                        + "\(String(format: "%.6f", diffVsCPU)) exceeds \(model05Tolerance)"
                )
            }
            let inc =
                reusedRun.afterBytes > reusedRun.beforeBytes
                ? reusedRun.afterBytes - reusedRun.beforeBytes
                : 0
            return MetalCheckSummary(
                maxAbsDiffVsFresh: diffVsFresh,
                maxAbsDiffVsCPU: diffVsCPU,
                beforeBytes: reusedRun.beforeBytes,
                afterBytes: reusedRun.afterBytes,
                incrementBytes: inc,
                peakBytes: reusedRun.peakBytes
            )
        }

        private static func evaluateOnEngine(
            engine: BasalRuntime,
            tuple: ModelTuple,
            maxStateTokens: Int,
            cases: [PreparedModel05Case]
        ) throws -> [[Float]] {
            try engine.withStateSession(
                stateText: fixtureState,
                maxStateTokens: maxStateTokens,
                modelTuple: tuple
            ) { session in
                var probs: [[Float]] = []
                for item in cases {
                    switch session.ask(question: item.question) {
                    case .answered(let values, _, _):
                        probs.append(values)
                    case .unavailable(let reason):
                        throw CheckError(
                            description: "MODEL-05: Metal evaluation failed: \(reason)")
                    }
                }
                return probs
            }
        }

        private static func computeMaxAbsDiff(
            _ lhs: [[Float]],
            _ rhs: [[Float]]
        ) -> (maxDiff: Double, allFinite: Bool) {
            guard lhs.count == rhs.count else { return (.infinity, false) }
            var maxDiff = 0.0
            var allFinite = true
            for (rowA, rowB) in zip(lhs, rhs) {
                guard rowA.count == rowB.count else { return (.infinity, false) }
                for (valA, valB) in zip(rowA, rowB) {
                    if !valA.isFinite || !valB.isFinite {
                        allFinite = false
                        continue
                    }
                    maxDiff = max(maxDiff, abs(Double(valA) - Double(valB)))
                }
            }
            return (maxDiff, allFinite)
        }

        private static func requireMacOSBinaryDigest(
            _ envelope: RuntimeEnvelope
        ) throws -> SHA256Digest {
            guard let digest = envelope.buildBinarySHA256[RuntimeSlice.macosArm64.rawValue] ?? nil
            else {
                throw CheckError(description: "PERF-08: missing macos-arm64 binary digest")
            }
            return digest
        }

        private static func materializeEnvelope(
            base: RuntimeEnvelope,
            defaults: ExperimentalEnvelopeOverride,
            stateReuse: StateReuseMode
        ) -> RuntimeEnvelope {
            RuntimeEnvelope(
                runtime: base.runtime,
                runtimeVersion: base.runtimeVersion,
                buildBinarySHA256: base.buildBinarySHA256,
                backend: base.backend,
                metal: base.metal,
                gpuOffload: base.gpuOffload,
                loadMode: base.loadMode,
                useExtraBufts: base.useExtraBufts,
                kvUnified: base.kvUnified,
                flashAttnType: base.flashAttnType,
                lazyMode: base.lazyMode,
                sequencesPerDecode: base.sequencesPerDecode,
                nRsSeq: base.nRsSeq,
                nSeqMax: base.nSeqMax ?? defaults.nSeqMax,
                nCtx: base.nCtx ?? defaults.nCtx,
                nBatch: base.nBatch ?? defaults.nBatch,
                nUbatch: base.nUbatch ?? defaults.nUbatch,
                nOutputsMax: base.nOutputsMax ?? defaults.nOutputsMax,
                nThreads: base.nThreads ?? defaults.nThreads,
                stateReuse: stateReuse
            )
        }

        private static func buildDeviceChecksJSON(
            _ data: ProfileChecksFinalizeInput,
            overrides: (hostLoadIncrement: CanonicalJSONValue, model05: CanonicalJSONValue)
        ) -> CanonicalJSONValue {
            var entries: [String: CanonicalJSONValue] = [
                "dec_01": .object([
                    "golden_prompt_count": .int(Int64(data.golden.promptCount)),
                    "golden_request_count": .int(Int64(data.golden.requestCount)),
                    "option_codes_validated": .int(Int64(data.reference.optionCodeIDs.count)),
                    "status": .string("pass"),
                ]),
                "host_load_increment": overrides.hostLoadIncrement,
                "model_05": overrides.model05,
                "tok_01": .object([
                    "backend": .string("cpu-reference"),
                    "corpus_cases_checked": .int(Int64(data.inputs.tok01CorpusCount)),
                    "matched_prompts": .int(Int64(data.inputs.tok01Texts.count)),
                    "option_codes_checked": .int(Int64(data.reference.optionCodeIDs.count)),
                    "status": .string("pass"),
                    "tokenizer_sha256": .string(data.admitted.tokenizerBinding.sha256.rawValue),
                ]),
            ]
            if let derivationChecks = data.derivationChecks {
                entries["derivation"] = derivationChecks
            }
            return .object(entries)
        }

        private static func buildIOSDeviceChecksJSON(
            _ data: ProfileChecksFinalizeInput
        ) -> CanonicalJSONValue {
            buildDeviceChecksJSON(
                data,
                overrides: (
                    hostLoadIncrement: .object([
                        "after_bytes": .uint(data.reference.hostAfterBytes),
                        "backend": .string("cpu-reference"),
                        "before_bytes": .uint(data.reference.hostBeforeBytes),
                        "increment_bytes": .uint(data.reference.hostIncrementBytes),
                        "increment_mib": .string(
                            MiB(bytes: data.reference.hostIncrementBytes).formatted()),
                        "memory_unit": .string(ProfileMemoryBudget.binaryMemoryUnit),
                        "peak_bytes": .uint(data.reference.hostPeakBytes),
                        "peak_mib": .string(MiB(bytes: data.reference.hostPeakBytes).formatted()),
                        "status": .string("pass"),
                    ]),
                    model05: .object([
                        "all_finite": .bool(data.reference.model05AllFinite),
                        "backend": .string("cpu-reference"),
                        "max_abs_diff": .string(
                            String(format: "%.7f", data.reference.model05MaxAbsDiff)),
                        "question_count": .int(Int64(data.reference.model05QuestionCount)),
                        "reused_prefill_count": .int(Int64(data.reference.model05ReusedPrefills)),
                        "state_reuse": .string(StateReuseMode.sequenceCopy.rawValue),
                        "status": .string("pass"),
                        "tolerance": .string(String(format: "%.2f", model05Tolerance)),
                    ])
                )
            )
        }

        private static func buildMacOSDeviceChecksJSON(
            _ data: ProfileChecksFinalizeInput,
            metal: MetalCheckSummary
        ) -> CanonicalJSONValue {
            buildDeviceChecksJSON(
                data,
                overrides: (
                    hostLoadIncrement: .object([
                        "after_bytes": .uint(metal.afterBytes),
                        "backend": .string("metal"),
                        "before_bytes": .uint(metal.beforeBytes),
                        "cpu_reference_increment_bytes": .uint(data.reference.hostIncrementBytes),
                        "increment_bytes": .uint(metal.incrementBytes),
                        "increment_mib": .string(MiB(bytes: metal.incrementBytes).formatted()),
                        "memory_unit": .string(ProfileMemoryBudget.binaryMemoryUnit),
                        "peak_bytes": .uint(metal.peakBytes),
                        "peak_mib": .string(MiB(bytes: metal.peakBytes).formatted()),
                        "status": .string("pass"),
                    ]),
                    model05: .object([
                        "all_finite": .bool(data.reference.model05AllFinite),
                        "backend": .string("metal-vs-cpu-reference"),
                        "max_abs_diff": .string(String(format: "%.7f", metal.maxAbsDiffVsFresh)),
                        "max_abs_diff_vs_cpu_reference": .string(
                            String(format: "%.7f", metal.maxAbsDiffVsCPU)
                        ),
                        "question_count": .int(Int64(data.reference.model05QuestionCount)),
                        "reused_prefill_count": .int(Int64(data.reference.model05ReusedPrefills)),
                        "state_reuse": .string(StateReuseMode.sequenceCopy.rawValue),
                        "status": .string("pass"),
                        "tolerance": .string(String(format: "%.2f", model05Tolerance)),
                    ])
                )
            )
        }
    }
#endif
