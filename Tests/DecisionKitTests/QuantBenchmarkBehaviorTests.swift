import BasalRuntime
import DecisionContract
import Foundation
import QuantBenchmark
import Testing

#if os(macOS)
    @Suite(
        "071b pico-t quantization & Polish vocab benchmark harness (B1-B5, A1-A2)",
        .tags(.task071b)
    )
    struct QuantBenchmarkBehaviorTests {
        @Test(
            "@task-071b @REQ-ONE-TRAINING @REQ-BASAL-MODELS B1 deterministic CLI JSON/Markdown",
            .tags(.reqOneTraining, .reqBasalModels)
        )
        func benchmarkQuantProducesByteIdenticalSplitReferenceReports() throws {
            let tempRoot = try makeTempDir(prefix: "071b-b1-cli")
            defer { try? FileManager.default.removeItem(at: tempRoot) }

            let modelDir = try writeSyntheticModelDirectory(in: tempRoot, withPolishMerges: true)
            let picoGGUF = modelDir.appendingPathComponent("pico.gguf")
            let picotQ8 = modelDir.appendingPathComponent("pico-t-Q8_0.gguf")
            let picotQ5 = modelDir.appendingPathComponent("pico-t-Q5_K_M.gguf")
            let picotQ4 = modelDir.appendingPathComponent("pico-t-Q4_K_M.gguf")
            try FileManager.default.copyItem(at: picoGGUF, to: picotQ8)
            try FileManager.default.copyItem(at: picoGGUF, to: picotQ5)
            try FileManager.default.copyItem(at: picoGGUF, to: picotQ4)

            let datasetURL = RepositoryFixture.repoRoot
                .appendingPathComponent("bench/fixtures/picot-golden-synthetic-pl-en.jsonl")
            let outJSON1 = tempRoot.appendingPathComponent("run1/report.json")
            let outMD1 = tempRoot.appendingPathComponent("run1/report.md")
            let outJSON2 = tempRoot.appendingPathComponent("run2/report.json")
            let outMD2 = tempRoot.appendingPathComponent("run2/report.md")

            let commonArgs = [
                "benchmark-quant",
                "--pico-reference", picoGGUF.path,
                "--picot-q8", picotQ8.path,
                "--quant-variants", "Q5_K_M=\(picotQ5.path),Q4_K_M=\(picotQ4.path)",
                "--dataset", datasetURL.path,
                "--reference-bin", try RepositoryFixture.decisionsReferenceBinaryPath(),
            ]
            let bin = try RepositoryFixture.decisionsBinaryPath()
            let run1 = try RepositoryFixture.run(
                bin,
                arguments: commonArgs + ["--out-json", outJSON1.path, "--out-md", outMD1.path],
                in: RepositoryFixture.repoRoot
            )
            let run2 = try RepositoryFixture.run(
                bin,
                arguments: commonArgs + ["--out-json", outJSON2.path, "--out-md", outMD2.path],
                in: RepositoryFixture.repoRoot
            )
            #expect(run1.status == 0, "\(run1.combinedOutput)")
            #expect(run2.status == 0, "\(run2.combinedOutput)")
            try assertByteIdenticalSplitOutputs(
                json1URL: outJSON1,
                json2URL: outJSON2,
                md1URL: outMD1,
                md2URL: outMD2
            )
        }

        @Test(
            "@task-071b @REQ-ONE-TRAINING @REQ-BASAL-MODELS B2 split gates & seeded deviations",
            .tags(.reqOneTraining, .reqBasalModels)
        )
        func splitGatesEnforceFourHardThresholdsIndependentlyWithoutPreGatingVocabDrift() throws {
            let base = try makeUnitEvaluationInput()
            let passReport = try QuantBenchmarkEvaluator.evaluate(base)
            #expect(passReport.allGatesPassed)
            #expect(passReport.vocabTrimReport.tokenizerGatesPassed)
            let allQuantPassed = passReport.quantizationVariants.allSatisfy {
                $0.quantizationGatesPassed
            }
            #expect(allQuantPassed)

            try assertTokenizerGatesFailIndependently(base)
            try assertQuantizationGatesFailIndependently(base)
            try assertVocabDriftIsReportedNotPreGatedAndSeededDeviationDetected(base)
        }

        @Test(
            "@task-071b @REQ-ONE-TRAINING @REQ-BASAL-MODELS B2 CLI exits non-zero naming breached tokenizer gate",
            .tags(.reqOneTraining, .reqBasalModels)
        )
        func benchmarkQuantCLIExitsNonZeroWhenTokenizerGateBreaches() throws {
            let tempRoot = try makeTempDir(prefix: "071b-b2-cli-fail")
            defer { try? FileManager.default.removeItem(at: tempRoot) }

            let modelDir = try writeSyntheticModelDirectory(in: tempRoot, withPolishMerges: false)
            let picoGGUF = modelDir.appendingPathComponent("pico.gguf")
            let picotQ8 = modelDir.appendingPathComponent("pico-t-Q8_0.gguf")
            let picotQ5 = modelDir.appendingPathComponent("pico-t-Q5_K_M.gguf")
            try FileManager.default.copyItem(at: picoGGUF, to: picotQ8)
            try FileManager.default.copyItem(at: picoGGUF, to: picotQ5)

            // Strip all merges from picot tokenizer so Polish diacritics fall back to raw UTF-8 bytes (> 1%).
            let baseTokURL = modelDir.appendingPathComponent("tokenizer.json")
            let degradedTokURL = tempRoot.appendingPathComponent("degraded-picot-tokenizer.json")
            try writeMergeStrippedTokenizer(from: baseTokURL, to: degradedTokURL)

            let datasetURL = RepositoryFixture.repoRoot
                .appendingPathComponent("bench/fixtures/picot-golden-synthetic-pl-en.jsonl")
            let outJSON = tempRoot.appendingPathComponent("fail-report.json")
            let outMD = tempRoot.appendingPathComponent("fail-report.md")
            let run = try RepositoryFixture.run(
                try RepositoryFixture.decisionsBinaryPath(),
                arguments: [
                    "benchmark-quant",
                    "--pico-reference", picoGGUF.path,
                    "--picot-q8", picotQ8.path,
                    "--picot-tokenizer", degradedTokURL.path,
                    "--quant-variants", "Q5_K_M=\(picotQ5.path)",
                    "--dataset", datasetURL.path,
                    "--out-json", outJSON.path,
                    "--out-md", outMD.path,
                    "--reference-bin", try RepositoryFixture.decisionsReferenceBinaryPath(),
                ],
                in: RepositoryFixture.repoRoot
            )
            #expect(run.status == 1, "Expected non-zero exit on breached tokenizer gate")
            #expect(run.stderr.contains("GATE FAILED:"))
            #expect(
                run.stderr.contains("pl_byte_fallback_rate")
                    || run.stderr.contains("pl_token_inflation_ratio")
            )
            let root = try parseJSONObject(try Data(contentsOf: outJSON))
            let vocab = try #require(root["vocab_trim_report"] as? [String: Any])
            #expect(vocab["tokenizer_gates_passed"] as? Bool == false)
            #expect(FileManager.default.fileExists(atPath: outMD.path))
        }

        @Test(
            "@task-071b @REQ-ONE-TRAINING @REQ-BASAL-MODELS B3 Polish diacritics inflation & UTF-8 byte-fallback",
            .tags(.reqOneTraining, .reqBasalModels)
        )
        func polishTokenizerMetricsComputeExactInflationAndByteFallbackRate() throws {
            let tempRoot = try makeTempDir(prefix: "071b-b3-tok")
            defer { try? FileManager.default.removeItem(at: tempRoot) }

            let fixtureTokURL = RepositoryFixture.repoRoot
                .appendingPathComponent("contract/tok01-parity/fixture-tokenizer.json")
            let degradedTokURL = tempRoot.appendingPathComponent("no-merges-tokenizer.json")
            try writeMergeStrippedTokenizer(from: fixtureTokURL, to: degradedTokURL)

            let fullTok = try Qwen35BPETokenizer.load(fromTokenizerJSON: fixtureTokURL)
            let degradedTok = try Qwen35BPETokenizer.load(fromTokenizerJSON: degradedTokURL)
            let polishSamples = [
                "Zażółć gęślą jaźń — ąćęłńóśźż ĄĆĘŁŃÓŚŹŻ.",
                "Pociąg z Łodzi do Gdańska przyjechał punktualnie.",
            ]
            let refCounts = try polishSamples.map { try fullTok.tokenize($0).count }
            let candIDs = try polishSamples.map { try degradedTok.tokenize($0) }
            let fallbackSet = Set(degradedTok.byteToTokenID[128..<256])

            let result = try PolishTokenizerMetrics.compute(
                referencePLTokenCounts: refCounts,
                candidatePLTokenIDs: candIDs,
                byteFallbackTokenIDs: fallbackSet
            )
            let expectedRefTotal = refCounts.reduce(0, +)
            let expectedCandTotal = candIDs.reduce(0) { $0 + $1.count }
            let expectedFallbacks = candIDs.flatMap { $0 }.filter { fallbackSet.contains($0) }.count

            #expect(result.referenceTotalTokens == expectedRefTotal)
            #expect(result.candidateTotalTokens == expectedCandTotal)
            #expect(result.byteFallbackTokens == expectedFallbacks)
            #expect(
                result.byteFallbackTokens > 0,
                "Merge-stripped Polish diacritics must hit byte fallback"
            )
            #expect(result.inflationRatio == Double(expectedCandTotal) / Double(expectedRefTotal))
            #expect(
                result.byteFallbackRate == Double(expectedFallbacks) / Double(expectedCandTotal)
            )
        }

        @Test(
            "@task-071b @REQ-ONE-TRAINING @REQ-BASAL-MODELS B4 FilterGate.covers strict > boundary at 0.7",
            .tags(.reqOneTraining, .reqBasalModels)
        )
        func filterGateCoversEnforcesStrictGreaterThanAt070() {
            #expect(
                !FilterGatePolicy.covers(
                    probabilities: [0.7, 0.3],
                    hidingAnswerIndices: [0],
                    threshold: 0.7
                )
            )
            #expect(
                !FilterGatePolicy.covers(
                    probabilities: [0.5, 0.2, 0.3],
                    hidingAnswerIndices: [0, 1],
                    threshold: 0.7
                )
            )
            #expect(
                FilterGatePolicy.covers(
                    probabilities: [0.7001, 0.2999],
                    hidingAnswerIndices: [0],
                    threshold: 0.7
                )
            )
            #expect(
                CalibrationMetrics.flipRate(
                    candidateProbs: [0.7001],
                    referenceProbs: [0.7],
                    threshold: 0.7
                ) == 1.0
            )
            #expect(
                CalibrationMetrics.flipRate(
                    candidateProbs: [0.6999],
                    referenceProbs: [0.7],
                    threshold: 0.7
                ) == 0.0
            )
        }

        @Test("@task-071b B5 committed Apache-2.0 PL+EN dataset passes schema & content invariants")
        func committedAuthorGoldenDatasetMatchesSchemaAndContentInvariants() throws {
            let datasetURL = RepositoryFixture.repoRoot
                .appendingPathComponent("bench/fixtures/picot-golden-pl-en.jsonl")
            let rawText = try String(contentsOf: datasetURL, encoding: .utf8)
            let records = try GoldenDatasetParser.parseJSONL(rawText)

            #expect((200...300).contains(records.count))
            let plRecords = records.filter { $0.language == .polish }
            let enRecords = records.filter { $0.language == .english }
            #expect(plRecords.count >= 100 && enRecords.count >= 100)

            let requiredDiacritics = Set("ąćęłńóśźż".unicodeScalars)
            let observedScalars = Set(
                plRecords.flatMap { $0.stateText.lowercased().unicodeScalars }
            )
            #expect(requiredDiacritics.isSubset(of: observedScalars))

            let arities = Set(records.map(\.answers.count))
            #expect(arities == Set([2, 3, 4, 5]))

            // Bench CLI validate-golden also passes --require-author-range.
            let benchBin = try benchBinaryPath()
            let check = try RepositoryFixture.run(
                benchBin,
                arguments: [
                    "validate-golden",
                    "--dataset", datasetURL.path,
                    "--require-author-range",
                ],
                in: RepositoryFixture.repoRoot
            )
            #expect(check.status == 0, "\(check.combinedOutput)")

            let badExtraField =
                "{\"id\":\"bad-1\",\"language\":\"en\",\"site_id\":\"x\",\"state_text\":\"hi\","
                + "\"question\":\"q?\",\"answers\":[\"Yes\",\"No\"],"
                + "\"hiding_answer_indices\":[0],\"extra\":1}\n"
            #expect(throws: GoldenDatasetParser.ParseError.self) {
                _ = try GoldenDatasetParser.parseJSONL(badExtraField)
            }
            let badHiding =
                "{\"id\":\"bad-2\",\"language\":\"en\",\"site_id\":\"x\",\"state_text\":\"hi\","
                + "\"question\":\"q?\",\"answers\":[\"Yes\",\"No\"],"
                + "\"hiding_answer_indices\":[2]}\n"
            #expect(throws: GoldenDatasetParser.ParseError.self) {
                _ = try GoldenDatasetParser.parseJSONL(badHiding)
            }
        }
    }

    @Suite("071b architecture and repository invariants (A1-A2)", .tags(.task071b))
    struct QuantBenchmarkArchitectureTests {
        @Test("@task-071b A1/A2 QuantBenchmark purity, DecisionKit isolation, and HYG-01")
        func quantBenchmarkStaysPureIsolatedAndDocumented() throws {
            let repoRoot = RepositoryFixture.repoRoot
            let quantDir = repoRoot.appendingPathComponent("Sources/QuantBenchmark")
            let swiftFiles = try FileManager.default.contentsOfDirectory(atPath: quantDir.path)
                .filter { $0.hasSuffix(".swift") }
                .sorted()
            #expect(!swiftFiles.isEmpty)

            let forbiddenSnippets = [
                "import Foundation", "import LlamaRuntime", "import LlamaReference",
                "import Metal", "FileManager", "URLSession", "Date(", "UUID(",
            ]
            for file in swiftFiles {
                let text = try String(
                    contentsOf: quantDir.appendingPathComponent(file),
                    encoding: .utf8
                )
                for forbidden in forbiddenSnippets {
                    #expect(!text.contains(forbidden), "PURE-01: \(file) must not use \(forbidden)")
                }
            }

            // DecisionKit library product must not export QuantBenchmark (policy stays in harness only).
            let manifest = try RepositoryFixture.dumpPackageJSON()
            let products = try #require(manifest["products"] as? [[String: Any]])
            let decisionKit = try #require(
                products.first { ($0["name"] as? String) == "DecisionKit" }
            )
            let exportedTargets = try #require(decisionKit["targets"] as? [String])
            #expect(!exportedTargets.contains("QuantBenchmark"))

            // A2: bench/README.md documents Apache-2.0 fixtures and git tracks zero .gguf files.
            let benchReadme = try String(
                contentsOf: repoRoot.appendingPathComponent("bench/README.md"),
                encoding: .utf8
            )
            #expect(benchReadme.contains("picot-golden-pl-en.jsonl"))
            #expect(benchReadme.contains("Apache-2.0"))

            let lsFiles = try RepositoryFixture.run(
                "/usr/bin/git",
                arguments: ["ls-files", "*.gguf"],
                in: repoRoot
            )
            #expect(lsFiles.status == 0)
            #expect(lsFiles.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    extension QuantBenchmarkBehaviorTests {
        private static let digestA = SHA256Digest(rawValue: String(repeating: "a", count: 64))!
        private static let digestB = SHA256Digest(rawValue: String(repeating: "b", count: 64))!
        private static let digestC = SHA256Digest(rawValue: String(repeating: "c", count: 64))!
        private static let digestD = SHA256Digest(rawValue: String(repeating: "d", count: 64))!

        private func assertByteIdenticalSplitOutputs(
            json1URL: URL,
            json2URL: URL,
            md1URL: URL,
            md2URL: URL
        ) throws {
            let json1 = try Data(contentsOf: json1URL)
            let json2 = try Data(contentsOf: json2URL)
            let md1 = try Data(contentsOf: md1URL)
            let md2 = try Data(contentsOf: md2URL)
            #expect(json1 == json2, "Repeated benchmark-quant JSON outputs must be byte-identical")
            #expect(md1 == md2, "Repeated benchmark-quant Markdown outputs must be byte-identical")

            let root = try parseJSONObject(json1)
            #expect(root["schema_version"] as? Int == 1)
            #expect(root["dataset_kind"] as? String == "synthetic-scaffold")
            #expect((root["dataset_sha256"] as? String)?.count == 64)
            let vocab = try #require(root["vocab_trim_report"] as? [String: Any])
            #expect(vocab["quantization"] as? String == "Q8_0")
            #expect(vocab["tokenizer_gates_passed"] as? Bool == true)
            #expect(vocab["drift_vs_pico_248k"] is [String: Any])
            let variants = try #require(root["quantization_variants"] as? [[String: Any]])
            #expect(variants.count == 2)
            for item in variants {
                #expect(item["drift_vs_picot_q8"] is [String: Any])
                #expect(item["quantization_gates_passed"] as? Bool == true)
            }
            let mdText = try #require(String(data: md1, encoding: .utf8))
            #expect(mdText.contains("## Vocab-Trim Drift"))
            #expect(mdText.contains("## Quantization Drift"))
        }

        private func assertTokenizerGatesFailIndependently(
            _ base: QuantBenchmarkEvaluationInput
        ) throws {
            let highInflation = makeCustomInput(
                records: base.records,
                refProbs: base.referenceModel.optionProbabilities,
                picotProbs: base.picotQ8.optionProbabilities,
                quantProbs: base.quantizationVariants[0].optionProbabilities,
                refPLCounts: [100, 100],
                picotPLIDs: [
                    Array(repeating: Int32(5), count: 126),
                    Array(repeating: Int32(5), count: 126),
                ]
            )
            let inflationReport = try QuantBenchmarkEvaluator.evaluate(highInflation)
            #expect(!inflationReport.vocabTrimReport.tokenizerGatesPassed)
            #expect(!inflationReport.allGatesPassed)
            #expect(
                inflationReport.breachedGates.contains {
                    if case .vocabTrimPLTokenInflation = $0 { return true }
                    return false
                }
            )

            let highFallback = makeCustomInput(
                records: base.records,
                refProbs: base.referenceModel.optionProbabilities,
                picotProbs: base.picotQ8.optionProbabilities,
                quantProbs: base.quantizationVariants[0].optionProbabilities,
                refPLCounts: [100, 100],
                picotPLIDs: [
                    [999, 999] + Array(repeating: Int32(5), count: 98),
                    [999] + Array(repeating: Int32(5), count: 99),
                ]
            )
            let fallbackReport = try QuantBenchmarkEvaluator.evaluate(highFallback)
            #expect(!fallbackReport.vocabTrimReport.tokenizerGatesPassed)
            #expect(
                fallbackReport.breachedGates.contains {
                    if case .vocabTrimPLByteFallback = $0 { return true }
                    return false
                }
            )
        }

        private func assertQuantizationGatesFailIndependently(
            _ base: QuantBenchmarkEvaluationInput
        ) throws {
            let highFlip = makeCustomInput(
                records: base.records,
                refProbs: base.referenceModel.optionProbabilities,
                picotProbs: base.picotQ8.optionProbabilities,
                quantProbs: [[0.2, 0.8], [0.85, 0.15], [0.85, 0.15], [0.15, 0.85]],
                quantKind: .q5KM
            )
            let flipReport = try QuantBenchmarkEvaluator.evaluate(highFlip)
            #expect(flipReport.vocabTrimReport.tokenizerGatesPassed)
            #expect(!flipReport.quantizationVariants[0].quantizationGatesPassed)
            #expect(
                flipReport.breachedGates.contains {
                    if case .quantizationFlipRateAt070 = $0 { return true }
                    return false
                }
            )

            let highDeltaECE = makeCustomInput(
                records: base.records,
                refProbs: base.referenceModel.optionProbabilities,
                picotProbs: base.picotQ8.optionProbabilities,
                quantProbs: [[0.99, 0.01], [0.01, 0.99], [0.99, 0.01], [0.01, 0.99]],
                quantKind: .q4KM
            )
            let eceReport = try QuantBenchmarkEvaluator.evaluate(highDeltaECE)
            #expect(eceReport.quantizationVariants[0].driftVsPicotQ8.flipRateAt070 == 0.0)
            #expect(eceReport.quantizationVariants[0].driftVsPicotQ8.deltaECE > 0.02)
            #expect(!eceReport.quantizationVariants[0].quantizationGatesPassed)
            #expect(
                eceReport.breachedGates.contains {
                    if case .quantizationDeltaECE = $0 { return true }
                    return false
                }
            )
        }

        private func assertVocabDriftIsReportedNotPreGatedAndSeededDeviationDetected(
            _ base: QuantBenchmarkEvaluationInput
        ) throws {
            let shiftedProbs = [[0.2, 0.8], [0.8, 0.2], [0.2, 0.8], [0.8, 0.2]]
            let shiftedVocab = makeCustomInput(
                records: base.records,
                refProbs: base.referenceModel.optionProbabilities,
                picotProbs: shiftedProbs,
                quantProbs: shiftedProbs
            )
            let vocabDriftReport = try QuantBenchmarkEvaluator.evaluate(shiftedVocab)
            #expect(vocabDriftReport.vocabTrimReport.driftVsPico248k.flipRateAt070 == 1.0)
            #expect(vocabDriftReport.vocabTrimReport.tokenizerGatesPassed)
            #expect(vocabDriftReport.quantizationVariants[0].quantizationGatesPassed)
            #expect(vocabDriftReport.allGatesPassed)

            let fortyRecords = try makeRepeatedRecords(count: 40)
            let refProbs = Array(repeating: [0.85, 0.15], count: 40)
            var flipOneProbs = refProbs
            flipOneProbs[0] = [0.2, 0.8]
            let strictRes = try QuantBenchmarkEvaluator.evaluate(
                makeCustomInput(
                    records: fortyRecords,
                    refProbs: refProbs,
                    picotProbs: refProbs,
                    quantProbs: flipOneProbs,
                    thresholds: .defaultR1
                )
            )
            #expect(!strictRes.quantizationVariants[0].quantizationGatesPassed)
            let relaxedRes = try QuantBenchmarkEvaluator.evaluate(
                makeCustomInput(
                    records: fortyRecords,
                    refProbs: refProbs,
                    picotProbs: refProbs,
                    quantProbs: flipOneProbs,
                    thresholds: QuantBenchmarkGateThresholds(
                        maxQuantFlipRateAt070: 0.03,
                        maxQuantDeltaECE: 0.02,
                        maxPLTokenInflationRatio: 1.25,
                        maxPLByteFallbackRate: 0.01
                    )
                )
            )
            #expect(relaxedRes.quantizationVariants[0].quantizationGatesPassed)
        }

        private func makeTempDir(prefix: String) throws -> URL {
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir
        }

        private func parseJSONObject(_ data: Data) throws -> [String: Any] {
            try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        }

        private func benchBinaryPath() throws -> String {
            let decisionsPath = try RepositoryFixture.decisionsBinaryPath()
            let sibling = URL(fileURLWithPath: decisionsPath)
                .deletingLastPathComponent()
                .appendingPathComponent("bench").path
            if FileManager.default.isExecutableFile(atPath: sibling) {
                return sibling
            }
            let build = try RepositoryFixture.run(
                "/usr/bin/env",
                arguments: ["swift", "build", "--disable-keychain", "--product", "bench"],
                in: RepositoryFixture.repoRoot
            )
            try #require(build.status == 0, "\(build.combinedOutput)")
            return sibling
        }

        private func writeSyntheticModelDirectory(
            in tempRoot: URL,
            withPolishMerges: Bool
        ) throws -> URL {
            let dir = tempRoot.appendingPathComponent("model-dir", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let fixtureTokURL = RepositoryFixture.repoRoot
                .appendingPathComponent("contract/tok01-parity/fixture-tokenizer.json")
            let tokURL = dir.appendingPathComponent("tokenizer.json")
            if withPolishMerges {
                try writePolishMergedTokenizer(from: fixtureTokURL, to: tokURL)
            } else {
                try FileManager.default.copyItem(at: fixtureTokURL, to: tokURL)
            }
            let ggufData = try SyntheticQwen35GGUFBuilder.buildGGUFData(
                fromFixtureTokenizerURL: tokURL
            )
            try ggufData.write(to: dir.appendingPathComponent("pico.gguf"), options: .atomic)
            let basalJSON =
                "{\"name\":\"basal-omni-pico\",\"prompt\":2,"
                + "\"readout\":{\"kind\":\"code logits\",\"codes\":255,"
                + "\"prefill\":\"{\\\"answer\\\": \\\"\"}}\n"
            try basalJSON.write(
                to: dir.appendingPathComponent("basal.json"),
                atomically: true,
                encoding: .utf8
            )
            try SyntheticQwen35GGUFBuilder.defaultTokenizerConfigJSON.write(
                to: dir.appendingPathComponent("tokenizer_config.json"),
                atomically: true,
                encoding: .utf8
            )
            try SyntheticQwen35GGUFBuilder.qwen35ChatTemplate.write(
                to: dir.appendingPathComponent("chat_template.jinja"),
                atomically: true,
                encoding: .utf8
            )
            return dir
        }

        private func writePolishMergedTokenizer(from src: URL, to dst: URL) throws {
            var root = try parseJSONObject(try Data(contentsOf: src))
            var model = try #require(root["model"] as? [String: Any])
            var vocab = try #require(model["vocab"] as? [String: Int])
            var merges = try #require(model["merges"] as? [[String]])
            let byteMap = gpt2ByteEncoder()
            var nextID = (vocab.values.max() ?? 0) + 1
            for added in (root["added_tokens"] as? [[String: Any]]) ?? [] {
                if let aid = added["id"] as? Int { nextID = max(nextID, aid + 1) }
            }
            for char in "ąćęłńóśźżĄĆĘŁŃÓŚŹŻ—" {
                let bytes = Array(String(char).utf8)
                var current = byteMap[bytes[0]]!
                for byte in bytes.dropFirst() {
                    let rhs = byteMap[byte]!
                    let merged = current + rhs
                    if vocab[merged] == nil {
                        vocab[merged] = nextID
                        nextID += 1
                        merges.append([current, rhs])
                    }
                    current = merged
                }
            }
            model["vocab"] = vocab
            model["merges"] = merges
            root["model"] = model
            let out = try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
            try out.write(to: dst, options: .atomic)
        }

        private func gpt2ByteEncoder() -> [UInt8: String] {
            var raw: [Int] = Array(33...126) + Array(161...172) + Array(174...255)
            var mapped = raw
            var offset = 0
            for byte in 0..<256 where !raw.contains(byte) {
                raw.append(byte)
                mapped.append(256 + offset)
                offset += 1
            }
            var table: [UInt8: String] = [:]
            for (byte, scalarVal) in zip(raw, mapped) {
                table[UInt8(byte)] = String(UnicodeScalar(scalarVal)!)
            }
            return table
        }

        private func writeMergeStrippedTokenizer(from src: URL, to dst: URL) throws {
            let data = try Data(contentsOf: src)
            var root = try parseJSONObject(data)
            var model = try #require(root["model"] as? [String: Any])
            model["merges"] = []
            root["model"] = model
            let out = try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
            try out.write(to: dst, options: .atomic)
        }

        private func makeUnitEvaluationInput() throws -> QuantBenchmarkEvaluationInput {
            let records = [
                try GoldenRecord(
                    id: "u-pl-1", language: .polish, siteID: .synthetic,
                    stateText: "Promocja z kodem zniżkowym", question: "Reklama?",
                    answers: ["Tak", "Nie"], hidingAnswerIndices: [0], referenceLabel: true
                ),
                try GoldenRecord(
                    id: "u-pl-2", language: .polish, siteID: .synthetic,
                    stateText: "Żółć i gęśla jaźń w Łodzi", question: "Reklama?",
                    answers: ["Tak", "Nie"], hidingAnswerIndices: [0], referenceLabel: false
                ),
                try GoldenRecord(
                    id: "u-en-1", language: .english, siteID: .synthetic,
                    stateText: "Limited flash sale today", question: "Ad?",
                    answers: ["Yes", "No"], hidingAnswerIndices: [0], referenceLabel: true
                ),
                try GoldenRecord(
                    id: "u-en-2", language: .english, siteID: .synthetic,
                    stateText: "Quiet morning train ride", question: "Ad?",
                    answers: ["Yes", "No"], hidingAnswerIndices: [0], referenceLabel: false
                ),
            ]
            let probs = [[0.85, 0.15], [0.15, 0.85], [0.85, 0.15], [0.15, 0.85]]
            return makeCustomInput(
                records: records,
                refProbs: probs,
                picotProbs: probs,
                quantProbs: probs,
                thresholds: .defaultR1
            )
        }

        private func makeRepeatedRecords(count: Int) throws -> [GoldenRecord] {
            try (0..<count).map { idx in
                let isPL = idx.isMultiple(of: 2)
                return try GoldenRecord(
                    id: "rec-\(idx)",
                    language: isPL ? .polish : .english,
                    siteID: .synthetic,
                    stateText: isPL ? "Żółty pociąg \(idx)" : "Commuter train \(idx)",
                    question: isPL ? "Reklama?" : "Ad?",
                    answers: isPL ? ["Tak", "Nie"] : ["Yes", "No"],
                    hidingAnswerIndices: [0],
                    referenceLabel: true
                )
            }
        }

        private func makeCustomInput(
            records: [GoldenRecord],
            refProbs: [[Double]],
            picotProbs: [[Double]],
            quantProbs: [[Double]],
            quantKind: QuantizationKind = .q5KM,
            refPLCounts: [Int]? = nil,
            picotPLIDs: [[Int32]]? = nil,
            thresholds: QuantBenchmarkGateThresholds = .defaultR1
        ) -> QuantBenchmarkEvaluationInput {
            let plCount = records.filter { $0.language == .polish }.count
            return QuantBenchmarkEvaluationInput(
                datasetKind: .syntheticScaffold,
                datasetSHA256: Self.digestA,
                records: records,
                referenceModel: .init(
                    variant: "basal-omni-pico",
                    sha256: Self.digestB,
                    artifactBytes: 811_843_104,
                    optionProbabilities: refProbs
                ),
                picotQ8: .init(
                    variant: "pico-t-Q8_0",
                    sha256: Self.digestC,
                    artifactBytes: 575_619_136,
                    optionProbabilities: picotProbs
                ),
                referencePLTokenCounts: refPLCounts ?? Array(repeating: 100, count: plCount),
                picotPLTokenIDs: picotPLIDs
                    ?? Array(
                        repeating: Array(repeating: Int32(5), count: 110),
                        count: plCount
                    ),
                picotByteFallbackTokenIDs: [999],
                quantizationVariants: [
                    .init(
                        variant: "pico-t-\(quantKind.rawValue)",
                        quantization: quantKind,
                        sha256: Self.digestD,
                        artifactBytes: 393_216_000,
                        optionProbabilities: quantProbs
                    )
                ],
                thresholds: thresholds
            )
        }
    }
#endif
