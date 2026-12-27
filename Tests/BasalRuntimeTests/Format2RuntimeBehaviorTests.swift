import BasalRuntime
import DecisionContract
import Foundation
import RuntimeExperiments
import Testing

extension Tag {
    @Tag static var task067: Self
    @Tag static var reqBasalModels: Self
    @Tag static var reqRuntimePrompts: Self
    @Tag static var integration: Self
}

private struct MockFormat2Tokenizer: Format2Tokenizer, Sendable {
    var customCodeSplits: [String: [Int32]] = [:]

    func tokenize(_ text: String) throws(BasalRuntimeError) -> [Int32] {
        let prefill = Format2OptionCodes.prefill
        if let range = text.range(of: prefill, options: .backwards) {
            let suffix = String(text[range.upperBound...])
            let base = String(text[..<range.upperBound]).utf8.map(Int32.init)
            if suffix.isEmpty {
                return base
            }
            if let override = customCodeSplits[suffix] {
                return base + override
            }
            if let idx = Format2OptionCodes.codes.firstIndex(of: suffix) {
                return base + [Int32(10_000 + idx)]
            }
            return base + suffix.utf8.map(Int32.init)
        }
        return text.utf8.map(Int32.init)
    }
}

private enum Format2GoldenLoader {
    struct Metadata {
        let specialNames: [String]
        let codeIDs: [Int32]
        let templateSpecialTokenCount: Int
    }

    struct GoldenPromptCase {
        let question: String
        let kind: Format2QuestionKind
        let lang: Format2Language
        let optionOrder: [Int]
        let keys: [String]
        let options: [String]
        let prompt: String
        let inputIDs: [Int32]
        let specialTokenCount: Int
    }

    struct GoldenRequestCase {
        let id: String
        let orders: Int
        let request: OrderedJSONValue
        let prompts: [GoldenPromptCase]
    }

    static func contractDir() -> URL? {
        let candidates: [URL] = [
            URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("contract/basal-format2"),
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent("contract/basal-format2"),
        ]
        return candidates.first {
            FileManager.default.fileExists(
                atPath: $0.appendingPathComponent("pico-golden-prompts.jsonl").path
            )
        }
    }

    static func loadMetadata(from dir: URL) throws -> Metadata {
        let data = try Data(contentsOf: dir.appendingPathComponent("pico-tokenizer-metadata.json"))
        let root = try OrderedJSONValue.parse(data)
        let specials = try #require(root.field("special_names")?.arrayElements)
            .compactMap(\.stringValue)
        let codeIDs = try #require(root.field("code_ids")?.arrayElements).compactMap {
            $0.intValue.map(Int32.init)
        }
        let templateCount = try #require(root.field("template_special_token_count")?.intValue)
        return Metadata(
            specialNames: specials,
            codeIDs: codeIDs,
            templateSpecialTokenCount: templateCount
        )
    }

    static func loadRequests(from dir: URL) throws -> [GoldenRequestCase] {
        let raw = try String(
            contentsOf: dir.appendingPathComponent("pico-golden-prompts.jsonl"),
            encoding: .utf8
        )
        var out: [GoldenRequestCase] = []
        for line in raw.split(separator: "\n") where !line.isEmpty {
            let root = try OrderedJSONValue.parse(String(line))
            let reqID = try #require(root.field("id")?.stringValue)
            let orders = try #require(root.field("orders")?.intValue)
            let request = try #require(root.field("request"))
            let promptObjs = try #require(root.field("prompts")?.arrayElements)
            let prompts = try promptObjs.map(parsePromptCase)
            out.append(
                GoldenRequestCase(id: reqID, orders: orders, request: request, prompts: prompts)
            )
        }
        return out
    }

    private static func parsePromptCase(_ obj: OrderedJSONValue) throws -> GoldenPromptCase {
        let questionName = try #require(obj.field("question")?.stringValue)
        let kindRaw = try #require(obj.field("type")?.stringValue)
        let kind = try #require(Format2QuestionKind(rawValue: kindRaw))
        let langRaw = try #require(obj.field("lang")?.stringValue)
        let lang = try #require(Format2Language(rawValue: langRaw))
        let order = try #require(obj.field("option_order")?.arrayElements).compactMap(\.intValue)
        let keys = try #require(obj.field("keys")?.arrayElements).compactMap(\.stringValue)
        let opts = try #require(obj.field("options")?.arrayElements).compactMap(\.stringValue)
        let prompt = try #require(obj.field("prompt")?.stringValue)
        let inputIDs = try #require(obj.field("input_ids")?.arrayElements).compactMap {
            $0.intValue.map(Int32.init)
        }
        let specialCount = try #require(obj.field("special_token_count")?.intValue)
        return GoldenPromptCase(
            question: questionName,
            kind: kind,
            lang: lang,
            optionOrder: order,
            keys: keys,
            options: opts,
            prompt: prompt,
            inputIDs: inputIDs,
            specialTokenCount: specialCount
        )
    }
}

@Suite("067 Format-2 golden prompt, neutralization, and NFD checks (B1-B3)", .tags(.task067))
struct Format2PromptRenderingBehaviorTests {
    @Test(
        "@task-067 @REQ-BASAL-MODELS B1 renders all 31 vendored DEC-01 golden cases byte-for-byte",
        .tags(.reqBasalModels)
    )
    func rendersAllVendoredGoldenPromptsByteForByte() throws {
        #if os(macOS)
            let dir = try #require(Format2GoldenLoader.contractDir())
        #else
            guard let dir = Format2GoldenLoader.contractDir() else { return }
        #endif
        let metadata = try Format2GoldenLoader.loadMetadata(from: dir)
        let requests = try Format2GoldenLoader.loadRequests(from: dir)
        #expect(requests.count == 32)
        #expect(metadata.codeIDs.count == 255)

        let renderer = Format2PromptRenderer(
            chatTemplate: .qwen35NoThinking,
            neutralizer: Format2Neutralizer(specialTokenNames: metadata.specialNames)
        )

        var renderedCount = 0
        for reqCase in requests {
            let stateText = try #require(reqCase.request.field("state")).pythonTextValue()
            let questionEntries = try #require(reqCase.request.field("questions")?.objectEntries)
            var actualPrompts: [(Format2Question, Format2RenderedPrompt)] = []
            for (qName, qJSON) in questionEntries {
                let question = try Format2Question.parse(
                    name: qName,
                    json: qJSON,
                    stateText: stateText
                )
                let orders = try renderer.renderOrders(
                    state: stateText,
                    question: question,
                    orders: reqCase.orders
                )
                for rendered in orders {
                    actualPrompts.append((question, rendered))
                }
            }

            #expect(actualPrompts.count == reqCase.prompts.count)
            for (actualPair, expected) in zip(actualPrompts, reqCase.prompts) {
                let (question, actual) = actualPair
                #expect(question.name == expected.question)
                #expect(question.kind == expected.kind)
                #expect(actual.language == expected.lang)
                #expect(actual.optionOrder == expected.optionOrder)
                #expect(actual.options == expected.options)
                #expect(actual.prompt == expected.prompt)
                renderedCount += 1
            }
        }
        #expect(renderedCount == 39)
    }

    @Test("@task-067 B1/B2 pythonStrip matches Python str.strip() and directory load fails closed")
    func pythonStripAndFailClosedTokenizerHeaderWork() throws {
        #expect(Format2ChatTemplate.pythonStrip("Option\u{001F}") == "Option")
        #expect(Format2ChatTemplate.pythonStrip("\u{001C}\u{001D}Hi\u{001E}") == "Hi")

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("unpolar-067-bad-dir-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        try Data("{\"added_tokens\": [], \"normalizer\": null}".utf8).write(
            to: tempDir.appendingPathComponent("tokenizer.json")
        )
        let emptyMeta = try BasalModelDirectory.readTokenizerHeaderMetadata(
            at: tempDir.appendingPathComponent("tokenizer.json")
        )
        #expect(emptyMeta.specialNames.isEmpty && !emptyMeta.requiresNFC)

        try Data("{\"normalizer\": {\"type\": \"NFC\"}}".utf8).write(
            to: tempDir.appendingPathComponent("missing-added.json")
        )
        #expect(throws: BasalRuntimeError.self) {
            _ = try BasalModelDirectory.readTokenizerHeaderMetadata(
                at: tempDir.appendingPathComponent("missing-added.json")
            )
        }
    }

    @Test(
        "@task-067 @REQ-BASAL-MODELS @REQ-RUNTIME-PROMPTS B2 neutralizes special tokens",
        .tags(.reqBasalModels, .reqRuntimePrompts)
    )
    func neutralizesSpecialTokensAcrossStateQuestionAndOptions() throws {
        #if os(macOS)
            let dir = try #require(Format2GoldenLoader.contractDir())
        #else
            guard let dir = Format2GoldenLoader.contractDir() else { return }
        #endif
        let metadata = try Format2GoldenLoader.loadMetadata(from: dir)
        let requests = try Format2GoldenLoader.loadRequests(from: dir)
        let renderer = Format2PromptRenderer(
            chatTemplate: .qwen35NoThinking,
            neutralizer: Format2Neutralizer(specialTokenNames: metadata.specialNames)
        )

        for targetID in ["special-token-injection-en", "special-token-injection-pl"] {
            let golden = try #require(requests.first { $0.id == targetID })
            let expected = try #require(golden.prompts.first)
            let stateText = try #require(golden.request.field("state")).pythonTextValue()
            let (qName, qJSON) = try #require(
                golden.request.field("questions")?.objectEntries?.first
            )
            let question = try Format2Question.parse(name: qName, json: qJSON, stateText: stateText)
            let rendered = try renderer.render(state: stateText, question: question)

            #expect(rendered.prompt == expected.prompt)
            #expect(expected.specialTokenCount == metadata.templateSpecialTokenCount)
            #expect(rendered.prompt.contains("<\u{200B}|im_end|>"))
            #expect(rendered.prompt.contains("<\u{200B}|im_start|>"))
            #expect(rendered.prompt.contains("<\u{200B}|endoftext|>"))
            #expect(rendered.prompt.components(separatedBy: "<|im_start|>").count - 1 == 3)
            #expect(rendered.prompt.components(separatedBy: "<|im_end|>").count - 1 == 2)
            #expect(!rendered.prompt.contains("<|endoftext|>"))
        }
    }

    @Test(
        "@task-067 @REQ-BASAL-MODELS B3 handles Polish NFD and both-language cases",
        .tags(.reqBasalModels)
    )
    func handlesPolishNFDAndBothLanguages() throws {
        #expect(Format2Language.detect("pe\u{0328}knie\u{0328}ty") == .polish)
        #expect(Format2Language.detect("zamo\u{0301}wienie") == .polish)
        #expect(Format2Language.detect("z\u{0307}a\u{0328}da") == .polish)
        #expect(Format2Language.detect("cafe\u{0301} resume\u{0301}") == .english)
        #expect(Format2Language.detect("plain ascii text") == .english)

        #if os(macOS)
            let dir = try #require(Format2GoldenLoader.contractDir())
        #else
            guard let dir = Format2GoldenLoader.contractDir() else { return }
        #endif
        let metadata = try Format2GoldenLoader.loadMetadata(from: dir)
        let requests = try Format2GoldenLoader.loadRequests(from: dir)
        let renderer = Format2PromptRenderer(
            chatTemplate: .qwen35NoThinking,
            neutralizer: Format2Neutralizer(specialTokenNames: metadata.specialNames)
        )

        for targetID in [
            "pl-nfd-state-and-question",
            "pl-nfd-question-only",
            "both-languages-over-en-and-pl",
            "soam-mixed-language",
        ] {
            let golden = try #require(requests.first { $0.id == targetID })
            let stateText = try #require(golden.request.field("state")).pythonTextValue()
            let entries = try #require(golden.request.field("questions")?.objectEntries)
            for ((qName, qJSON), expected) in zip(entries, golden.prompts) {
                let question = try Format2Question.parse(
                    name: qName,
                    json: qJSON,
                    stateText: stateText
                )
                let rendered = try renderer.render(state: stateText, question: question)
                #expect(rendered.language == expected.lang)
                #expect(rendered.prompt == expected.prompt)
            }
        }
    }
}

@Suite("067 Option-code validation and state capping (B5-B6)", .tags(.task067))
struct Format2BudgetAndOptionCodeBehaviorTests {
    @Test("@task-067 B5 refuses model load when an option code is not a distinct single token")
    func refusesMultiTokenOrDuplicateOptionCodes() throws {
        let renderer = Format2PromptRenderer(
            chatTemplate: .qwen35NoThinking,
            neutralizer: Format2Neutralizer(specialTokenNames: [])
        )
        let probe = renderer.optionCodeProbePrompt()

        let validIDs = try Format2OptionCodeValidator.validate(
            tokenizer: MockFormat2Tokenizer(),
            probePrompt: probe
        )
        #expect(validIDs.count == 255)
        #expect(Set(validIDs).count == 255)

        let multiTokenTokenizer = MockFormat2Tokenizer(customCodeSplits: ["C": [10_002, 99_999]])
        assertOptionCodeRefused(code: "C", tokenizer: multiTokenTokenizer, probe: probe)

        let duplicateTokenizer = MockFormat2Tokenizer(customCodeSplits: ["B": [10_000]])
        assertOptionCodeRefused(code: "B", tokenizer: duplicateTokenizer, probe: probe)
    }

    private func assertOptionCodeRefused(
        code expectedCode: String,
        tokenizer: MockFormat2Tokenizer,
        probe: String
    ) {
        do {
            _ = try Format2OptionCodeValidator.validate(tokenizer: tokenizer, probePrompt: probe)
            Issue.record("Expected code \(expectedCode) to fail validation")
        } catch {
            guard case .optionCodeNotSingleToken(let actualCode, _) = error else {
                Issue.record("Unexpected error: \(error)")
                return
            }
            #expect(actualCode == expectedCode)
        }
    }

    @Test(
        "@task-067 @integration B6 deterministically caps dense non-EN/PL Unicode state",
        .tags(.integration)
    )
    func capsDenseUnicodeStateDeterministicallyInsideProfileBounds() throws {
        let iosMaxState = Format2StateCapper.defaultMaxStateTokens(for: .iosDecision, nCtx: 1024)
        let macMaxState = Format2StateCapper.defaultMaxStateTokens(for: .macosDecision, nCtx: 2048)
        #expect(iosMaxState == 600 && macMaxState == 600)

        let tokenizer = MockFormat2Tokenizer()
        let neutralizer = Format2Neutralizer(specialTokenNames: ["<|im_end|>"])
        let renderer = Format2PromptRenderer(
            chatTemplate: .qwen35NoThinking,
            neutralizer: neutralizer
        )

        let denseUnicodeState = String(repeating: "👨‍👩‍👧‍👦漢", count: 160)
        #expect(denseUnicodeState.count < 1200)
        #expect(try tokenizer.tokenize(denseUnicodeState).count > 1024)

        let cappedFirst = try Format2StateCapper.capStateOnce(
            stateText: denseUnicodeState,
            maxStateTokens: iosMaxState,
            neutralizer: neutralizer,
            tokenizer: tokenizer
        )
        let cappedSecond = try Format2StateCapper.capStateOnce(
            stateText: denseUnicodeState,
            maxStateTokens: iosMaxState,
            neutralizer: neutralizer,
            tokenizer: tokenizer
        )
        #expect(cappedFirst == cappedSecond && cappedFirst.wasCapped)
        #expect(cappedFirst.cappedTokenCount <= iosMaxState && cappedFirst.cappedTokenCount > 0)

        let polishFilter = try Format2Question(
            name: "f1",
            kind: .choice,
            instructions: "Czy wpis dotyczy polityki lub reklamy finansowej?",
            language: .polish,
            keys: ["a", "b", "c", "d", "e"],
            options: [
                "a: Polityka krajowa", "b: Reklama kredytowa", "c: Informacja techniczna",
                "d: Dyskusja sportowa", "e: Inna treść",
            ]
        )
        let rendered = try renderer.render(state: cappedFirst.stateText, question: polishFilter)
        #expect(try tokenizer.tokenize(rendered.prompt).count <= 1024)

        let normalProse = "Klient zgłasza pęknięty ekran laptopa po dostawie kurierem."
        let uncapped = try Format2StateCapper.capStateOnce(
            stateText: normalProse,
            maxStateTokens: iosMaxState,
            neutralizer: neutralizer,
            tokenizer: tokenizer
        )
        #expect(!uncapped.wasCapped && uncapped.stateText == normalProse)
    }
}

@Suite("067 Calibration, answer assembly, chunking, and live pico checks", .tags(.task067))
struct Format2CalibrationChunkingAndLiveTests {
    @Test("@task-067 calibration temperatures and validation match FORMAT2 §7")
    func calibrationLookupAndValidationMatchSpec() throws {
        let calJSON = Data(
            """
            {
              "prompt": 2,
              "orders": 1,
              "temperature_per_prim": {"choice": 1.2, "noul": 2.0, "score": 1.5},
              "temperature_per_bucket": {
                "choice": {"2-10": 1.1, "11-26": 1.25, "27-255": 0.95}
              }
            }
            """.utf8
        )
        let cal = try Format2Calibration.parse(jsonData: calJSON)
        #expect(cal.temperature(for: .choice, optionCount: 3) == 1.1)
        #expect(cal.temperature(for: .choice, optionCount: 15) == 1.25)
        #expect(cal.temperature(for: .choice, optionCount: 255) == 0.95)
        #expect(cal.temperature(for: .noul, optionCount: 2) == 2.0)
        #expect(cal.temperature(for: .score, optionCount: 3) == 1.5)
        #expect(Format2Calibration.uncalibrated.temperature(for: .choice, optionCount: 4) == 1.0)

        let wrongPrompt = Data(#"{"prompt": 1, "temperature_per_prim": {"choice": 1.0}}"#.utf8)
        #expect(throws: Format2CalibrationError.wrongPromptFormat(expected: 2, actual: 1)) {
            _ = try Format2Calibration.parse(jsonData: wrongPrompt)
        }
        let badBucket = Data(
            #"{"prompt": 2, "temperature_per_bucket": {"choice": {"10-2": 1.1}}}"#.utf8
        )
        #expect(throws: Format2CalibrationError.invalidBucketKey("10-2")) {
            _ = try Format2Calibration.parse(jsonData: badBucket)
        }
    }

    @Test(
        "@task-067 float32 readout, order averaging, and noul/choice/score assembly match FORMAT2 §5-6"
    )
    func readoutAndAnswerAssemblyMatchSpec() throws {
        #expect(throws: Format2CalibrationError.nonFiniteLogits) {
            _ = try Format2Readout.softmax(codeLogits: [1.0, .nan])
        }
        let probs = try Format2Readout.softmax(codeLogits: [2.0, 0.0])
        #expect(abs((probs[0] + probs[1]) - 1.0) < 1e-6 && probs[0] > 0.88 && probs[0] < 0.89)

        let averaged = try Format2Readout.averageOrders(forward: [0.8, 0.2], reversed: [0.4, 0.6])
        #expect(abs(averaged[0] - 0.7) < 1e-6 && abs(averaged[1] - 0.3) < 1e-6)
        #expect(try Format2Readout.applyTemperature(averaged, temperature: 1.0) == averaged)
        let softened = try Format2Readout.applyTemperature(averaged, temperature: 2.0)
        #expect(softened[0] < averaged[0] && abs((softened[0] + softened[1]) - 1.0) < 1e-6)

        let noulQ = try Format2Question(
            name: "n", kind: .noul, instructions: "Q?", language: .english,
            keys: ["true", "false"], options: ["Yes", "No"]
        )
        if case .noul(let probTrue, _, let conf) = try Format2Answer.assemble(
            question: noulQ, calibratedProbabilities: [0.75, 0.25]
        ) {
            #expect(probTrue == 0.75 && conf == 0.75)
        } else {
            Issue.record("Expected noul answer")
        }

        let choiceQ = try Format2Question(
            name: "c", kind: .choice, instructions: "Pick?", language: .english,
            keys: ["first", "second"], options: ["first: A", "second: B"]
        )
        if case .choice(let key, _, let conf) = try Format2Answer.assemble(
            question: choiceQ, calibratedProbabilities: [0.5, 0.5]
        ) {
            #expect(key == "first" && conf == 0.5)
        } else {
            Issue.record("Expected choice answer")
        }

        let scoreQ = try Format2Question(
            name: "s", kind: .score, instructions: "Rate?", language: .english,
            keys: ["0", "1", "2"], options: ["low", "mid", "high"]
        )
        if case .score(let expected, let legend, _, let conf) = try Format2Answer.assemble(
            question: scoreQ, calibratedProbabilities: [0.1, 0.3, 0.6]
        ) {
            #expect(abs(expected - 1.5) < 1e-6 && abs(conf - 0.6) < 1e-6)
            #expect(legend.map(\.0) == ["0", "1", "2"])
        } else {
            Issue.record("Expected score answer")
        }
    }

    @Test("@task-067 chunks >512-token prefills canonically (588 iOS and 1280 macOS tokens)")
    func chunksPrefillsCanonicallyWithinNBatchLimit() throws {
        let iosTokens = (0..<588).map(Int32.init)
        let iosChunks = try Format2PrefillPlanner.planChunks(
            tokens: iosTokens,
            startPosition: 0,
            seqID: 0,
            batchLimit: 512,
            requestLogitsAtEnd: true
        )
        #expect(iosChunks.count == 2)
        #expect(iosChunks[0].tokens.count == 512 && !iosChunks[0].requestLogitsOnLastToken)
        #expect(iosChunks[1].tokens.count == 76 && iosChunks[1].startPosition == 512)
        #expect(iosChunks[1].requestLogitsOnLastToken)

        let macTokens = (0..<1280).map(Int32.init)
        let macChunks = try Format2PrefillPlanner.planChunks(
            tokens: macTokens,
            startPosition: 100,
            seqID: 1,
            batchLimit: 512,
            requestLogitsAtEnd: true
        )
        #expect(macChunks.map(\.tokens.count) == [512, 512, 256])
        #expect(macChunks.map(\.startPosition) == [100, 612, 1124])
        #expect(macChunks.map(\.requestLogitsOnLastToken) == [false, false, true])

        #expect(throws: BasalRuntimeError.invalidBatchLimit(0)) {
            _ = try Format2PrefillPlanner.planChunks(
                tokens: iosTokens,
                batchLimit: 0,
                requestLogitsAtEnd: true
            )
        }
    }

    #if os(macOS)
        @Test(
            "@task-067 @REQ-BASAL-MODELS B1-B3+B6 live pico token IDs, 255 codes, chunking, and cap",
            .tags(.reqBasalModels, .integration),
            .enabled(if: ProcessInfo.processInfo.environment["UNPOLAR_PICO_DIR"] != nil)
        )
        func livePicoMatchesAllGoldenTokenIDsAndEvaluatesCappedPrompts() throws {
            let picoDirPath = try #require(
                ProcessInfo.processInfo.environment["UNPOLAR_PICO_DIR"]
            )
            let contractDir = try #require(Format2GoldenLoader.contractDir())
            let metadata = try Format2GoldenLoader.loadMetadata(from: contractDir)
            let requests = try Format2GoldenLoader.loadRequests(from: contractDir)
            let runtime = try loadLivePicoRuntime(picoDirPath: picoDirPath)
            defer { runtime.unload() }

            let modelDirectory = try #require(runtime.loadedModelDirectory)
            #expect(runtime.optionCodeTokenIDs == metadata.codeIDs)
            #expect(modelDirectory.specialTokenNames == metadata.specialNames)
            try verifyGoldenTokenIDs(runtime: runtime, requests: requests)
            try verifyLiveDenseUnicodeCap(runtime: runtime)
        }

        private func loadLivePicoRuntime(picoDirPath: String) throws -> BasalRuntime {
            let modelDir = try BasalModelDirectory.load(
                directoryPath: picoDirPath,
                tokenizerBindingPolicy: .unboundHarness,
                calibrationMode: .uncalibrated
            )
            let baseEnvelope = ProfileContractSpec.defaultR1Spec(for: .macosDecision).envelope
            let settings =
                try ExperimentalEnvelopeOverride
                .preQualificationDefaults(for: .macosDecision)
                .resolveSettings(
                    for: .macosDecision,
                    slice: .macosArm64,
                    baseEnvelope: baseEnvelope
                )
            return try BasalRuntime.load(modelDirectory: modelDir, settings: settings)
        }

        private func verifyGoldenTokenIDs(
            runtime: BasalRuntime,
            requests: [Format2GoldenLoader.GoldenRequestCase]
        ) throws {
            let renderer = try #require(runtime.loadedRenderer)
            for reqCase in requests {
                let stateText = try #require(reqCase.request.field("state")).pythonTextValue()
                let entries = try #require(reqCase.request.field("questions")?.objectEntries)
                var actualPrompts: [Format2RenderedPrompt] = []
                for (qName, qJSON) in entries {
                    let question = try Format2Question.parse(
                        name: qName,
                        json: qJSON,
                        stateText: stateText
                    )
                    actualPrompts.append(
                        contentsOf: try renderer.renderOrders(
                            state: stateText,
                            question: question,
                            orders: reqCase.orders
                        )
                    )
                }
                #expect(actualPrompts.count == reqCase.prompts.count)
                for (actual, expected) in zip(actualPrompts, reqCase.prompts) {
                    #expect(actual.prompt == expected.prompt)
                    #expect(try runtime.tokenize(actual.prompt) == expected.inputIDs)
                }
            }
        }

        private func verifyLiveDenseUnicodeCap(runtime: BasalRuntime) throws {
            let settings = try #require(runtime.loadedSettings)
            let denseState = String(repeating: "👨‍👩‍👧‍👦龍🐉🚀", count: 400)
            #expect(try runtime.tokenize(denseState).count > settings.nCtx)
            let maxState = Format2StateCapper.defaultMaxStateTokens(
                for: .macosDecision,
                nCtx: settings.nCtx
            )
            let question = try Format2Question(
                name: "check",
                kind: .noul,
                instructions: "Does the state contain emojis?",
                language: .english,
                keys: ["true", "false"],
                options: ["Yes", "No"]
            )
            let evalRes = try runtime.withStateSession(
                stateText: denseState,
                maxStateTokens: maxState
            ) { session in
                try session.ask(question: question)
            }
            #expect(evalRes.stateWasCapped)
            #expect(evalRes.longestPromptTokens <= settings.nCtx)
            #expect(evalRes.longestPromptTokens > 512)
        }
    #endif
}
