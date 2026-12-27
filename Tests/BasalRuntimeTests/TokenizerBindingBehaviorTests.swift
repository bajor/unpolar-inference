import BasalRuntime
import DecisionContract
import Foundation
import Testing

extension Tag {
    @Tag static var task068: Self
}

private enum Tok01CorpusLoader {
    struct CorpusCase {
        let id: String
        let fixtureClass: String
        let state: String
        let prompt: String
        let fixtureHFInputIDs: [Int32]
        let picoHFInputIDs: [Int32]
    }

    struct FixtureManifestInfo {
        let sha256: SHA256Digest
        let bytes: UInt64
        let codeIDs: [Int32]
    }

    static func parityDir() -> URL? {
        let candidates: [URL] = [
            URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("contract/tok01-parity"),
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent("contract/tok01-parity"),
        ]
        return candidates.first {
            FileManager.default.fileExists(atPath: $0.appendingPathComponent("manifest.json").path)
        }
    }

    static func requireInt32Array(_ value: OrderedJSONValue?) throws -> [Int32] {
        let elements = try #require(value?.arrayElements)
        return try elements.map { elem in
            let raw = try #require(elem.intValue)
            return try #require(Int32(exactly: raw))
        }
    }

    static func loadCorpus(from dir: URL) throws -> [CorpusCase] {
        let raw = try String(
            contentsOf: dir.appendingPathComponent("corpus.jsonl"), encoding: .utf8)
        var cases: [CorpusCase] = []
        for line in raw.split(separator: "\n") where !line.isEmpty {
            let obj = try OrderedJSONValue.parse(String(line))
            cases.append(
                CorpusCase(
                    id: try #require(obj.field("id")?.stringValue),
                    fixtureClass: try #require(obj.field("fixture_class")?.stringValue),
                    state: try #require(obj.field("state")?.stringValue),
                    prompt: try #require(obj.field("prompt")?.stringValue),
                    fixtureHFInputIDs: try requireInt32Array(obj.field("fixture_hf_input_ids")),
                    picoHFInputIDs: try requireInt32Array(obj.field("pico_hf_input_ids"))
                )
            )
        }
        return cases
    }

    static func loadGoldenPrompts(from goldenDir: URL) throws -> [(String, [Int32])] {
        let raw = try String(
            contentsOf: goldenDir.appendingPathComponent("pico-golden-prompts.jsonl"),
            encoding: .utf8
        )
        var out: [(String, [Int32])] = []
        for line in raw.split(separator: "\n") where !line.isEmpty {
            let obj = try OrderedJSONValue.parse(String(line))
            let prompts = try #require(obj.field("prompts")?.arrayElements)
            for item in prompts {
                let prompt = try #require(item.field("prompt")?.stringValue)
                let ids = try requireInt32Array(item.field("input_ids"))
                out.append((prompt, ids))
            }
        }
        return out
    }

    static func loadFixtureManifest(from dir: URL) throws -> FixtureManifestInfo {
        let data = try Data(contentsOf: dir.appendingPathComponent("manifest.json"))
        let root = try OrderedJSONValue.parse(data)
        let fix = try #require(root.field("fixture_tokenizer"))
        let shaStr = try #require(fix.field("sha256")?.stringValue)
        let sha = try #require(SHA256Digest(rawValue: shaStr))
        let bytes = UInt64(try #require(fix.field("bytes")?.intValue))
        let codeIDs = try requireInt32Array(fix.field("code_ids"))
        return FixtureManifestInfo(sha256: sha, bytes: bytes, codeIDs: codeIDs)
    }
}

@Suite(
    "068 Pure-Swift Qwen3.5 BPE parity, mutations, option codes, and prompt fit",
    .tags(.task068)
)
struct TokenizerBindingBehaviorTests {
    @Test("@task-068 B1 pure-Swift BPE matches Hugging Face token IDs on full TOK-01 corpus")
    func pureSwiftBPEMatchesHuggingFaceOnFixtureCorpus() throws {
        guard let dir = try resolveParityDir() else { return }
        let manifestInfo = try Tok01CorpusLoader.loadFixtureManifest(from: dir)
        let tokenizer = try Qwen35BPETokenizer.load(
            fromTokenizerJSON: dir.appendingPathComponent("fixture-tokenizer.json"),
            expectedSHA256: manifestInfo.sha256,
            expectedBytes: manifestInfo.bytes
        )
        let corpus = try Tok01CorpusLoader.loadCorpus(from: dir)
        #expect(corpus.count >= 10)
        for item in corpus {
            let swiftIDs = try tokenizer.tokenize(item.prompt)
            #expect(
                swiftIDs == item.fixtureHFInputIDs,
                "Swift BPE token IDs diverged on case \(item.id)"
            )
        }

        // B4: every one of the 255 format-2 option codes is a distinct single token.
        let counter = Format2PromptTokenCounter(tokenizer: tokenizer)
        #expect(try counter.validateOptionCodes() == manifestInfo.codeIDs)

        // NB-7: O(n log n) BPE handles adversarial 10,000-character repeated runs promptly.
        let repeated = String(repeating: "=", count: 10_000)
        let repeatedIDs = try tokenizer.tokenize(repeated)
        #expect(!repeatedIDs.isEmpty)
    }

    @Test("@task-068 B2 mutating one vocab entry or one token ID fails Swift parity")
    func mutatedVocabEntryOrTokenIDFailsSwiftParity() throws {
        guard let dir = try resolveParityDir() else { return }
        let corpus = try Tok01CorpusLoader.loadCorpus(from: dir)
        let sample = try #require(corpus.first)
        let rawData = try Data(contentsOf: dir.appendingPathComponent("fixture-tokenizer.json"))
        let baseObj = try #require(JSONSerialization.jsonObject(with: rawData) as? [String: Any])

        // Mutation 1a: change a merge-referenced vocab entry key -> fails load/parity.
        var mutMerge = baseObj
        var model1 = try #require(mutMerge["model"] as? [String: Any])
        var vocab1 = try #require(model1["vocab"] as? [String: Int])
        let removedStateID = vocab1.removeValue(forKey: "State")
        let stateID = try #require(removedStateID)
        vocab1["State_MUTATED"] = stateID
        model1["vocab"] = vocab1
        mutMerge["model"] = model1
        let mutMergeData = try JSONSerialization.data(withJSONObject: mutMerge)
        #expect(throws: BasalRuntimeError.self) {
            _ = try Qwen35BPETokenizer.load(tokenizerJSONData: mutMergeData)
        }

        // Mutation 1b: change an added_tokens entry ("<|im_start|>") -> loads, fails parity.
        var mutAdded = baseObj
        var addedList = try #require(mutAdded["added_tokens"] as? [[String: Any]])
        let imStartIdx = try #require(
            addedList.firstIndex { ($0["content"] as? String) == "<|im_start|>" }
        )
        addedList[imStartIdx]["content"] = "<|im_start_MUTATED|>"
        mutAdded["added_tokens"] = addedList
        let addedTok = try Qwen35BPETokenizer.load(
            tokenizerJSONData: try JSONSerialization.data(withJSONObject: mutAdded)
        )
        #expect(try addedTok.tokenize(sample.prompt) != sample.fixtureHFInputIDs)

        // Mutation 2: change one token ID ("A" -> max + 100) -> loads, fails parity.
        var mutID = baseObj
        var model2 = try #require(mutID["model"] as? [String: Any])
        var vocab2 = try #require(model2["vocab"] as? [String: Int])
        vocab2["A"] = (vocab2.values.max() ?? 0) + 100
        model2["vocab"] = vocab2
        mutID["model"] = model2
        let idTok = try Qwen35BPETokenizer.load(
            tokenizerJSONData: try JSONSerialization.data(withJSONObject: mutID)
        )
        #expect(try idTok.tokenize(sample.prompt) != sample.fixtureHFInputIDs)
    }

    @Test("@task-068 B1/B4 compact .utok binary table round-trips and enforces both bindings")
    func compactBinaryTableRoundTripsAndEnforcesDigest() throws {
        guard let dir = try resolveParityDir() else { return }
        let manifestInfo = try Tok01CorpusLoader.loadFixtureManifest(from: dir)
        let sourceBinding = TokenizerDigestBinding(
            path: "fixture-tokenizer.json",
            bytes: manifestInfo.bytes,
            sha256: manifestInfo.sha256
        )
        let tokenizer = try Qwen35BPETokenizer.load(
            fromTokenizerJSON: dir.appendingPathComponent("fixture-tokenizer.json"),
            expectedSHA256: manifestInfo.sha256,
            expectedBytes: manifestInfo.bytes
        )
        let tableData = try tokenizer.serializeCompactTable()
        let tableBinding = TokenizerDigestBinding(
            path: "fixture.utok",
            bytes: UInt64(tableData.count),
            sha256: PureSHA256.hash(Array(tableData))
        )
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tok01-utok-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let tableURL = tmpDir.appendingPathComponent("fixture.utok")
        try tableData.write(to: tableURL)

        let reloaded = try Qwen35BPETokenizer.loadCompactTable(
            from: tableURL,
            expectedTableBinding: tableBinding,
            expectedSourceTokenizer: sourceBinding
        )
        let corpus = try Tok01CorpusLoader.loadCorpus(from: dir)
        for item in corpus {
            #expect(try reloaded.tokenize(item.prompt) == item.fixtureHFInputIDs)
        }

        // B-1: forged table binding or wrong source binding must be refused.
        assertCompactTableRefusesWrongBindings(
            tableURL: tableURL,
            tableBinding: tableBinding,
            sourceBinding: sourceBinding
        )
    }

    @Test("@task-068 Deliver-4 Format2PromptTokenCounter enforces minPostTokenAllowance")
    func promptTokenCounterEvaluatesPromptFitAccurately() throws {
        guard let dir = try resolveParityDir() else { return }
        let tokenizer = try Qwen35BPETokenizer.load(
            fromTokenizerJSON: dir.appendingPathComponent("fixture-tokenizer.json")
        )
        let counter = Format2PromptTokenCounter(tokenizer: tokenizer)
        let iosSpec = ProfileContractSpec.defaultR1Spec(for: .iosDecision)

        let normalQuestion = try Format2Question(
            name: "promo",
            kind: .noul,
            instructions: "Does this post promote a paid product?",
            language: .english,
            keys: ["true", "false"],
            options: ["Yes", "No"]
        )
        let normalFit = try counter.evaluatePromptFit(
            question: normalQuestion,
            spec: iosSpec,
            nCtx: 1024
        )
        #expect(normalFit.fits)
        #expect(
            normalFit.remainingPostTokenAllowance >= iosSpec.inputContract.minPostTokenAllowance)

        let oversizedQuestion = try Format2Question(
            name: "dense",
            kind: .choice,
            instructions: String(repeating: "ŹĆŃŚĄĘŁÓŻ ", count: 35),
            language: .polish,
            keys: ["a", "b", "c", "d", "e"],
            options: Array(repeating: String(repeating: "ŹĆŃŚĄĘ", count: 10), count: 5)
        )
        let oversizedFit = try counter.evaluatePromptFit(
            question: oversizedQuestion,
            spec: iosSpec,
            nCtx: 1024
        )
        #expect(!oversizedFit.fits)
        #expect(
            oversizedFit.remainingPostTokenAllowance < iosSpec.inputContract.minPostTokenAllowance
        )
    }

    @Test("@task-068 A2 parity corpus contains every required gate-catalog fixture class")
    func parityCorpusContainsAllRequiredGateCatalogClasses() throws {
        guard let dir = try resolveParityDir() else { return }
        let corpus = try Tok01CorpusLoader.loadCorpus(from: dir)
        let present = Set(corpus.map(\.fixtureClass))
        let goldenURL = dir.deletingLastPathComponent()
            .appendingPathComponent("basal-format2/pico-golden-prompts.jsonl")
        #expect(FileManager.default.fileExists(atPath: goldenURL.path))
        let required: Set<String> = [
            "longest-post",
            "polish-nfd",
            "emoji-cjk",
            "placeholders",
            "special-tokens",
            "empty-and-one-char",
            "longest-filter",
        ]
        #expect(required.isSubset(of: present))
        let specialCases = corpus.filter { $0.fixtureClass == "special-tokens" }
        #expect(!specialCases.isEmpty)
        for item in specialCases {
            #expect(item.state.contains("<|im_end|>"))
            #expect(item.prompt.contains("<\u{200B}|im_end|>"))
        }
    }

    private func resolveParityDir() throws -> URL? {
        #if os(macOS)
            let dir = try #require(Tok01CorpusLoader.parityDir())
            return dir
        #else
            return Tok01CorpusLoader.parityDir()
        #endif
    }
}

extension TokenizerBindingBehaviorTests {
    private func assertCompactTableRefusesWrongBindings(
        tableURL: URL,
        tableBinding: TokenizerDigestBinding,
        sourceBinding: TokenizerDigestBinding
    ) {
        let wrongTableBinding = TokenizerDigestBinding(
            path: "fixture.utok",
            bytes: tableBinding.bytes,
            sha256: PureSHA256.hashUTF8("wrong-table-digest")
        )
        #expect(throws: BasalRuntimeError.self) {
            _ = try Qwen35BPETokenizer.loadCompactTable(
                from: tableURL,
                expectedTableBinding: wrongTableBinding,
                expectedSourceTokenizer: sourceBinding
            )
        }
        let wrongSourceBinding = TokenizerDigestBinding(
            path: "fixture-tokenizer.json",
            bytes: sourceBinding.bytes,
            sha256: PureSHA256.hashUTF8("wrong-source-digest")
        )
        #expect(throws: BasalRuntimeError.self) {
            _ = try Qwen35BPETokenizer.loadCompactTable(
                from: tableURL,
                expectedTableBinding: tableBinding,
                expectedSourceTokenizer: wrongSourceBinding
            )
        }
    }

    @Test("@task-068 NB-1 refuses unsupported pre_tokenizer or ignore_merges=true")
    func refusesUnsupportedPreTokenizerOrIgnoreMerges() throws {
        guard let dir = try resolveParityDir() else { return }
        let rawData = try Data(contentsOf: dir.appendingPathComponent("fixture-tokenizer.json"))
        let baseObj = try #require(JSONSerialization.jsonObject(with: rawData) as? [String: Any])

        var badPre = baseObj
        badPre["pre_tokenizer"] = ["type": "Whitespace"]
        #expect(throws: BasalRuntimeError.self) {
            _ = try Qwen35BPETokenizer.load(
                tokenizerJSONData: try JSONSerialization.data(withJSONObject: badPre)
            )
        }

        var badModel = baseObj
        var model = try #require(badModel["model"] as? [String: Any])
        model["ignore_merges"] = true
        badModel["model"] = model
        #expect(throws: BasalRuntimeError.self) {
            _ = try Qwen35BPETokenizer.load(
                tokenizerJSONData: try JSONSerialization.data(withJSONObject: badModel)
            )
        }
    }

    #if os(macOS)
        @Test(
            "@task-068 B1/B4 live stock pico pure-Swift BPE matches HF on all 49 prompts and 255 codes",
            .enabled(if: ProcessInfo.processInfo.environment["UNPOLAR_PICO_DIR"] != nil)
        )
        func liveStockPicoPureSwiftBPEMatchesHuggingFaceAndAll255Codes() throws {
            let picoDirPath = try #require(ProcessInfo.processInfo.environment["UNPOLAR_PICO_DIR"])
            let picoDir = URL(fileURLWithPath: picoDirPath, isDirectory: true)
            let parityDir = try #require(Tok01CorpusLoader.parityDir())
            let manifestData = try Data(
                contentsOf: parityDir.appendingPathComponent("manifest.json"))
            let manifest = try OrderedJSONValue.parse(manifestData)
            let shipped = try #require(manifest.field("shipped_tokenizers")?.arrayElements?.first)
            let expectedSHA = try #require(
                shipped.field("sha256")?.stringValue.flatMap(SHA256Digest.init(rawValue:))
            )
            let expectedBytes = UInt64(try #require(shipped.field("bytes")?.intValue))

            let tokenizer = try Qwen35BPETokenizer.load(
                fromTokenizerJSON: picoDir.appendingPathComponent("tokenizer.json"),
                expectedSHA256: expectedSHA,
                expectedBytes: expectedBytes
            )
            let corpus = try Tok01CorpusLoader.loadCorpus(from: parityDir)
            for item in corpus {
                #expect(try tokenizer.tokenize(item.prompt) == item.picoHFInputIDs)
            }
            let goldenDir =
                parityDir
                .deletingLastPathComponent()
                .appendingPathComponent("basal-format2")
            let goldenPrompts = try Tok01CorpusLoader.loadGoldenPrompts(from: goldenDir)
            #expect(goldenPrompts.count + corpus.count == 49)
            for (prompt, expectedIDs) in goldenPrompts {
                #expect(try tokenizer.tokenize(prompt) == expectedIDs)
            }

            let meta = try OrderedJSONValue.parse(
                Data(contentsOf: goldenDir.appendingPathComponent("pico-tokenizer-metadata.json"))
            )
            let expectedCodes = try Tok01CorpusLoader.requireInt32Array(meta.field("code_ids"))
            let counter = Format2PromptTokenCounter(tokenizer: tokenizer)
            #expect(try counter.validateOptionCodes() == expectedCodes)
        }
    #endif
}
