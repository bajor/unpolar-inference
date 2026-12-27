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
        let prompt: String
        let fixtureHFInputIDs: [Int32]
        let picoHFInputIDs: [Int32]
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

    static func loadCorpus(from dir: URL) throws -> [CorpusCase] {
        let raw = try String(
            contentsOf: dir.appendingPathComponent("corpus.jsonl"), encoding: .utf8)
        var cases: [CorpusCase] = []
        for line in raw.split(separator: "\n") where !line.isEmpty {
            let obj = try OrderedJSONValue.parse(String(line))
            let id = try #require(obj.field("id")?.stringValue)
            let cls = try #require(obj.field("fixture_class")?.stringValue)
            let prompt = try #require(obj.field("prompt")?.stringValue)
            let fixIDs = try #require(obj.field("fixture_hf_input_ids")?.arrayElements)
                .compactMap { $0.intValue.map(Int32.init) }
            let picoIDs = try #require(obj.field("pico_hf_input_ids")?.arrayElements)
                .compactMap { $0.intValue.map(Int32.init) }
            cases.append(
                CorpusCase(
                    id: id,
                    fixtureClass: cls,
                    prompt: prompt,
                    fixtureHFInputIDs: fixIDs,
                    picoHFInputIDs: picoIDs
                )
            )
        }
        return cases
    }

    struct FixtureManifestInfo {
        let sha256: SHA256Digest
        let bytes: UInt64
        let codeIDs: [Int32]
    }

    static func loadFixtureManifest(from dir: URL) throws -> FixtureManifestInfo {
        let data = try Data(contentsOf: dir.appendingPathComponent("manifest.json"))
        let root = try OrderedJSONValue.parse(data)
        let fix = try #require(root.field("fixture_tokenizer"))
        let shaStr = try #require(fix.field("sha256")?.stringValue)
        let sha = try #require(SHA256Digest(rawValue: shaStr))
        let bytes = UInt64(try #require(fix.field("bytes")?.intValue))
        let codeIDs = try #require(fix.field("code_ids")?.arrayElements)
            .compactMap { $0.intValue.map(Int32.init) }
        return FixtureManifestInfo(sha256: sha, bytes: bytes, codeIDs: codeIDs)
    }
}

@Suite(
    "068 Pure-Swift Qwen3.5 BPE parity, mutations, option codes, and prompt fit", .tags(.task068))
struct TokenizerBindingBehaviorTests {
    @Test("@task-068 B1 pure-Swift BPE matches Hugging Face token IDs on full TOK-01 corpus")
    func pureSwiftBPEMatchesHuggingFaceOnFixtureCorpus() throws {
        #if os(macOS)
            let dir = try #require(Tok01CorpusLoader.parityDir())
        #else
            guard let dir = Tok01CorpusLoader.parityDir() else { return }
        #endif
        let manifestInfo = try Tok01CorpusLoader.loadFixtureManifest(from: dir)
        let tokenizerURL = dir.appendingPathComponent("fixture-tokenizer.json")
        let tokenizer = try Qwen35BPETokenizer.load(
            fromTokenizerJSON: tokenizerURL,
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
        let codeIDs = try counter.validateOptionCodes()
        #expect(codeIDs == manifestInfo.codeIDs)
    }

    @Test("@task-068 B2 mutating one vocab entry or one token ID fails Swift parity")
    func mutatedVocabEntryOrTokenIDFailsSwiftParity() throws {
        #if os(macOS)
            let dir = try #require(Tok01CorpusLoader.parityDir())
        #else
            guard let dir = Tok01CorpusLoader.parityDir() else { return }
        #endif
        let corpus = try Tok01CorpusLoader.loadCorpus(from: dir)
        let sample = try #require(corpus.first)
        let rawData = try Data(contentsOf: dir.appendingPathComponent("fixture-tokenizer.json"))
        let baseObj = try #require(
            JSONSerialization.jsonObject(with: rawData) as? [String: Any]
        )

        // Mutation 1: change one vocabulary entry key ("State" -> "State_MUTATED").
        var mutatedVocab = baseObj
        var model1 = try #require(mutatedVocab["model"] as? [String: Any])
        var vocab1 = try #require(model1["vocab"] as? [String: Int])
        let removedStateID = vocab1.removeValue(forKey: "State")
        let oldStateID = try #require(removedStateID)
        vocab1["State_MUTATED"] = oldStateID
        model1["vocab"] = vocab1
        mutatedVocab["model"] = model1
        let mutatedVocabData = try JSONSerialization.data(withJSONObject: mutatedVocab)
        let vocabRejectedOrChanged: Bool
        do {
            let tok = try Qwen35BPETokenizer.load(tokenizerJSONData: mutatedVocabData)
            vocabRejectedOrChanged = (try tok.tokenize(sample.prompt)) != sample.fixtureHFInputIDs
        } catch {
            vocabRejectedOrChanged = true
        }
        #expect(vocabRejectedOrChanged)

        // Mutation 2: change one token ID ("A" -> max + 100).
        var mutatedID = baseObj
        var model2 = try #require(mutatedID["model"] as? [String: Any])
        var vocab2 = try #require(model2["vocab"] as? [String: Int])
        let nextID = (vocab2.values.max() ?? 0) + 100
        vocab2["A"] = nextID
        model2["vocab"] = vocab2
        mutatedID["model"] = model2
        let mutatedIDData = try JSONSerialization.data(withJSONObject: mutatedID)
        let idTok = try Qwen35BPETokenizer.load(tokenizerJSONData: mutatedIDData)
        #expect(try idTok.tokenize(sample.prompt) != sample.fixtureHFInputIDs)
    }

    @Test("@task-068 B4 compact .utok binary table round-trips bit-identically and enforces digest")
    func compactBinaryTableRoundTripsAndEnforcesDigest() throws {
        #if os(macOS)
            let dir = try #require(Tok01CorpusLoader.parityDir())
        #else
            guard let dir = Tok01CorpusLoader.parityDir() else { return }
        #endif
        let manifestInfo = try Tok01CorpusLoader.loadFixtureManifest(from: dir)
        let tokenizer = try Qwen35BPETokenizer.load(
            fromTokenizerJSON: dir.appendingPathComponent("fixture-tokenizer.json"),
            expectedSHA256: manifestInfo.sha256,
            expectedBytes: manifestInfo.bytes
        )
        let tableData = tokenizer.serializeCompactTable()
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tok01-utok-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let tableURL = tmpDir.appendingPathComponent("fixture.utok")
        try tableData.write(to: tableURL)

        let reloaded = try Qwen35BPETokenizer.loadCompactTable(
            from: tableURL,
            expectedTokenizerSHA256: manifestInfo.sha256,
            expectedTokenizerBytes: manifestInfo.bytes
        )
        let corpus = try Tok01CorpusLoader.loadCorpus(from: dir)
        for item in corpus {
            #expect(try reloaded.tokenize(item.prompt) == item.fixtureHFInputIDs)
        }

        let wrongSHA = PureSHA256.hashUTF8("wrong-tokenizer-digest")
        #expect(throws: BasalRuntimeError.self) {
            _ = try Qwen35BPETokenizer.loadCompactTable(
                from: tableURL,
                expectedTokenizerSHA256: wrongSHA,
                expectedTokenizerBytes: manifestInfo.bytes
            )
        }
        #expect(throws: BasalRuntimeError.self) {
            _ = try Qwen35BPETokenizer.loadCompactTable(
                from: tableURL,
                expectedTokenizerSHA256: nil,
                expectedTokenizerBytes: manifestInfo.bytes + 1
            )
        }
    }

    @Test(
        "@task-068 Deliver-4 Format2PromptTokenCounter enforces minPostTokenAllowance (ADR-0064 #6)"
    )
    func promptTokenCounterEvaluatesPromptFitAccurately() throws {
        #if os(macOS)
            let dir = try #require(Tok01CorpusLoader.parityDir())
        #else
            guard let dir = Tok01CorpusLoader.parityDir() else { return }
        #endif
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
        #if os(macOS)
            let dir = try #require(Tok01CorpusLoader.parityDir())
        #else
            guard let dir = Tok01CorpusLoader.parityDir() else { return }
        #endif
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
            #expect(item.prompt.contains("\u{200B}"))
        }
    }

    #if os(macOS)
        @Test(
            "@task-068 B1/B4 live stock pico pure-Swift BPE matches HF on all 49 prompts and 255 codes"
        )
        func liveStockPicoPureSwiftBPEMatchesHuggingFaceAndAll255Codes() throws {
            guard let picoDirPath = ProcessInfo.processInfo.environment["UNPOLAR_PICO_DIR"],
                !picoDirPath.isEmpty
            else { return }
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
            let meta = try OrderedJSONValue.parse(
                Data(contentsOf: goldenDir.appendingPathComponent("pico-tokenizer-metadata.json"))
            )
            let expectedCodes = try #require(meta.field("code_ids")?.arrayElements)
                .compactMap { $0.intValue.map(Int32.init) }
            let counter = Format2PromptTokenCounter(tokenizer: tokenizer)
            #expect(try counter.validateOptionCodes() == expectedCodes)
        }
    #endif
}
