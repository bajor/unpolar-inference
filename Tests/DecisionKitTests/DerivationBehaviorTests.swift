import BasalRuntime
import DecisionContract
import DecisionsCheckSupport
import Foundation
import ModelAdmission
import Testing

#if os(macOS)
    @Suite(
        "071 iOS default derivation, balanced trim, MODEL-05, TOK-01, and sweep STOP (B1-B5, B7, A1-A2)",
        .tags(.task071)
    )
    struct DerivationBehaviorTests {
        @Test(
            "@task-071 @REQ-ONE-TRAINING @REQ-BASAL-MODELS @REQ-MODEL-ATOMIC B1/B2/B3/B4/B5 derive & check",
            .tags(.reqOneTraining, .reqBasalModels, .reqModelAtomic)
        )
        func deriveReproducibleTrimPassesModel05ReportsCorpusDivergenceAndTok01() throws {
            let tempRoot = try makeTempDir(prefix: "071-b1-b5-derive")
            defer { try? FileManager.default.removeItem(at: tempRoot) }

            let parentDir = tempRoot.appendingPathComponent("parent-fixture", isDirectory: true)
            let parentGGUF = try writeTinyParentFixture(in: parentDir)
            let outDir1 = tempRoot.appendingPathComponent("derived-run-1", isDirectory: true)
            let outDir2 = tempRoot.appendingPathComponent("derived-run-2", isDirectory: true)
            let decisionsBin = try RepositoryFixture.decisionsBinaryPath()

            let targetTokens = 655
            let req1 = DeriveRunRequest(
                decisionsBin: decisionsBin, parentGGUF: parentGGUF,
                parentDir: parentDir, outDir: outDir1, targetTokens: targetTokens
            )
            let req2 = DeriveRunRequest(
                decisionsBin: decisionsBin, parentGGUF: parentGGUF,
                parentDir: parentDir, outDir: outDir2, targetTokens: targetTokens
            )
            #expect(try runDerive(req1).status == 0)
            #expect(try runDerive(req2).status == 0)

            let rec1URL = outDir1.appendingPathComponent("pico-t-derivation-record.prequal.json")
            let rec2URL = outDir2.appendingPathComponent("pico-t-derivation-record.prequal.json")
            let rec1 = try DerivationRecordCodec.decode(try Data(contentsOf: rec1URL))
            let rec2 = try DerivationRecordCodec.decode(try Data(contentsOf: rec2URL))

            try assertB1AndB2Invariants(
                rec1: rec1, rec2: rec2, outDir: outDir1, targetTokens: targetTokens
            )
            try assertB3B4B5DecisionsCheck(
                decisionsBin: decisionsBin,
                parentGGUF: parentGGUF,
                outDir: outDir1,
                rec1: rec1,
                tempRoot: tempRoot
            )
        }

        @Test(
            "@task-071 B7 quota sweep failure writes full table and stops non-zero with no fallback"
        )
        func quotaSweepFailureStopsNonZeroWithoutGlobalRankFallback() throws {
            let tempRoot = try makeTempDir(prefix: "071-b7-sweep-stop")
            defer { try? FileManager.default.removeItem(at: tempRoot) }

            let parentDir = tempRoot.appendingPathComponent("parent-fixture", isDirectory: true)
            let parentGGUF = try writeTinyParentFixture(in: parentDir)
            let outDir = tempRoot.appendingPathComponent("stopped-out", isDirectory: true)
            let decisionsBin = try RepositoryFixture.decisionsBinaryPath()

            let run = try RepositoryFixture.run(
                decisionsBin,
                arguments: [
                    "derive", "--source", parentGGUF.path, "--reference-dir", parentDir.path,
                    "--out-dir", outDir.path, "--target-tokens", "655", "--pl-quota-sweep", "10,25",
                    "--n-ctx", "16", "--max-post-tokens", "8", "--max-empty-state-tokens", "8",
                ],
                in: RepositoryFixture.repoRoot
            )
            #expect(run.status == 3, "Expected STOP exit code 3, got \(run.status)")
            #expect(run.stderr.contains("STOP"))

            let sweepURL = outDir.appendingPathComponent("pico-t-sweep-table.json")
            let sweepObj = try parseJSONObject(try Data(contentsOf: sweepURL))
            #expect(sweepObj["global_rank_fallback_allowed"] as? Bool == false)
            #expect(sweepObj["selected_polish_quota"] is NSNull)
            let rows = try #require(sweepObj["rows"] as? [[String: Any]])
            #expect(rows.count == 2)
            #expect(rows.allSatisfy { ($0["passed"] as? Bool) == false })
            for row in rows {
                #expect((row["tokenizer_sha256"] as? String)?.count == 64)
                let m05 = try #require(row["model_05"] as? [String: Any])
                #expect(m05["exact_pieces_max_abs_diff"] is String)
                #expect(
                    m05["corpus_divergence_status"] as? String
                        == CorpusDivergenceReportStatus.reportedForOwnerDecision.rawValue
                )
            }
            for forbidden in [
                "pico-t-Q8_0.gguf", "pico-t-tokenizer.json", "tokenizer.json",
                "pico-t-derivation-record.prequal.json",
            ] {
                #expect(
                    !FileManager.default.fileExists(
                        atPath: outDir.appendingPathComponent(forbidden).path
                    )
                )
            }
        }

        @Test(
            "@task-071 @REQ-BASAL-MODELS @REQ-ONE-TRAINING A1/A2/B4 lineage and seeded deviations",
            .tags(.reqBasalModels, .reqOneTraining)
        )
        func lineageChecksAndSeededDeviationsFailInValidatorAndCLI() throws {
            let tempRoot = try makeTempDir(prefix: "071-a1-a2-b4")
            defer { try? FileManager.default.removeItem(at: tempRoot) }

            let baseEntry = BasalBaseRegister.defaultR1.entries[0]
            let validRecord = makeSyntheticValidRecord(parentBaseSHA: baseEntry.sha256)
            #expect(
                DerivationRecordValidator.validate(validRecord, basalRegister: .defaultR1).isEmpty
            )
            let validURL = tempRoot.appendingPathComponent("valid-record.json")
            try (validRecord.canonicalJSON().canonicalString() + "\n")
                .write(to: validURL, atomically: true, encoding: .utf8)
            let decisionsBin = try RepositoryFixture.decisionsBinaryPath()
            let contractDir = RepositoryFixture.repoRoot.appendingPathComponent("contract").path

            let okCheck = try RepositoryFixture.run(
                decisionsBin,
                arguments: [
                    "check", "--derivation-record", validURL.path,
                    "--contract-dir", contractDir, "--require-registered-base",
                ],
                in: RepositoryFixture.repoRoot
            )
            #expect(okCheck.status == 0, "\(okCheck.combinedOutput)")

            try assertSeededDeviationsFail(
                decisionsBin: decisionsBin,
                validURL: validURL,
                tempRoot: tempRoot
            )
        }

        @Test("@task-071 A2 TYPE-01 compile check rejects dataset/goldAnswers on DecisionContract")
        func swiftTypeCheckRejectsDatasetOrGoldAnswerFieldsOnDerivationTypes() throws {
            let tempRoot = try makeTempDir(prefix: "071-a2-type01")
            defer { try? FileManager.default.removeItem(at: tempRoot) }

            let binDir = URL(fileURLWithPath: try RepositoryFixture.decisionsBinaryPath())
                .deletingLastPathComponent()
            let modulesDir = binDir.appendingPathComponent("Modules")
            let probeSwift = tempRoot.appendingPathComponent("BadDerivationUsage.swift")
            let snippet = """
                import DecisionContract

                func forbiddenCall() -> DerivationInput {
                    DerivationInput(
                        parentModelID: "basal-omni-pico-q8_0",
                        sourceGGUFPath: "/tmp/p.gguf",
                        referenceDirPath: "/tmp",
                        outputDirPath: "/tmp/out",
                        goldAnswers: ["A"]
                    )
                }
                """
            try snippet.write(to: probeSwift, atomically: true, encoding: .utf8)

            let check = try RepositoryFixture.run(
                "/usr/bin/swiftc",
                arguments: [
                    "-typecheck", "-swift-version", "6",
                    "-I", binDir.path, "-I", modulesDir.path, probeSwift.path,
                ],
                in: RepositoryFixture.repoRoot
            )
            #expect(check.status != 0, "TYPE-01 must fail when goldAnswers is passed")
            #expect(check.combinedOutput.contains("goldAnswers"))
        }
    }

    extension DerivationBehaviorTests {
        private struct DeriveRunRequest {
            let decisionsBin: String
            let parentGGUF: URL
            let parentDir: URL
            let outDir: URL
            let targetTokens: Int
        }

        private func assertB1AndB2Invariants(
            rec1: DerivationRecord,
            rec2: DerivationRecord,
            outDir: URL,
            targetTokens: Int
        ) throws {
            #expect(rec1.recordSHA256() == rec2.recordSHA256())
            #expect(rec1.recipeSHA256 == rec1.recipe.recipeSHA256())

            #expect(rec1.keptTokens <= targetTokens && rec1.keptTokens < rec1.sourceTokens)
            #expect(rec1.byteTokensKept == 256 && rec1.optionCodesKept == 255)
            #expect(rec1.polishDiacriticTokensKept > 0)
            #expect(rec1.parentArchitecture == "qwen35" && rec1.derivedArchitecture == "qwen35")

            let tokData = try Data(
                contentsOf: outDir.appendingPathComponent("pico-t-tokenizer.json"))
            let modelObj = try #require((try parseJSONObject(tokData))["model"] as? [String: Any])
            let vocab = try #require(modelObj["vocab"] as? [String: Any])
            let merges = try #require(modelObj["merges"] as? [[String]])
            for pair in merges {
                #expect(pair.count == 2)
                #expect(vocab[pair[0]] != nil && vocab[pair[1]] != nil)
                #expect(vocab[pair[0] + pair[1]] != nil)
            }

            let m05 = try #require(rec1.model05)
            #expect(m05.exactPiecesPassed)
            #expect((try #require(Double(m05.exactPiecesMaxAbsDiff))) <= 0.01)
            #expect(m05.corpusDivergenceStatus == .reportedForOwnerDecision)
        }

        private func assertB3B4B5DecisionsCheck(
            decisionsBin: String,
            parentGGUF: URL,
            outDir: URL,
            rec1: DerivationRecord,
            tempRoot: URL
        ) throws {
            let rec1URL = outDir.appendingPathComponent("pico-t-derivation-record.prequal.json")
            let contractCopy = try makeContractDirRegisteringBase(
                parentGGUF: parentGGUF, parentSHA: rec1.parentBaseSHA256, under: tempRoot
            )
            let releaseDir = tempRoot.appendingPathComponent("derived-release", isDirectory: true)
            let manifestURL = try writeDerivedReleaseManifest(
                derivedDir: outDir, record: rec1, into: releaseDir
            )
            let checkRun = try RepositoryFixture.run(
                decisionsBin,
                arguments: [
                    "check", "--manifest", manifestURL.path,
                    "--contract-dir", contractCopy.path,
                    "--derivation-record", rec1URL.path,
                    "--parent-model", parentGGUF.path,
                ],
                in: RepositoryFixture.repoRoot
            )
            #expect(checkRun.status == 0, "\(checkRun.combinedOutput)")
            let root = try parseJSONObject(Data(checkRun.stdout.utf8))
            let profiles = try #require(root["profiles"] as? [[String: Any]])
            let checks = try #require(profiles.first?["device_checks"] as? [String: Any])
            let tok01 = try #require(checks["tok_01"] as? [String: Any])
            #expect(tok01["status"] as? String == "pass")
            #expect(tok01["option_codes_checked"] as? Int == 255)

            let deriv = try #require(checks["derivation"] as? [String: Any])
            let m05 = try #require(deriv["model_05_derivation"] as? [String: Any])
            let exact = try #require(m05["exact_pieces"] as? [String: Any])
            #expect(exact["status"] as? String == "pass")
            #expect((try #require((exact["max_abs_diff"] as? String).flatMap(Double.init))) <= 0.01)

            let corpus = try #require(m05["corpus_divergence"] as? [String: Any])
            let expectedStatus = CorpusDivergenceReportStatus.reportedForOwnerDecision.rawValue
            #expect(corpus["status"] as? String == expectedStatus)

            try assertTupleBindingRefusals(
                TupleBindingRequest(
                    decisionsBin: decisionsBin,
                    manifestURL: manifestURL,
                    contractDir: contractCopy,
                    rec1URL: rec1URL,
                    rec1: rec1,
                    parentGGUF: parentGGUF,
                    derivedGGUF: outDir.appendingPathComponent("pico-t-Q8_0.gguf"),
                    tempRoot: tempRoot
                )
            )
        }

        private struct TupleBindingRequest {
            let decisionsBin: String
            let manifestURL: URL
            let contractDir: URL
            let rec1URL: URL
            let rec1: DerivationRecord
            let parentGGUF: URL
            let derivedGGUF: URL
            let tempRoot: URL
        }

        private func assertTupleBindingRefusals(_ req: TupleBindingRequest) throws {
            let badParentRun = try RepositoryFixture.run(
                req.decisionsBin,
                arguments: [
                    "check", "--manifest", req.manifestURL.path,
                    "--contract-dir", req.contractDir.path,
                    "--derivation-record", req.rec1URL.path,
                    "--parent-model", req.derivedGGUF.path,
                ],
                in: RepositoryFixture.repoRoot
            )
            #expect(badParentRun.status != 0 && badParentRun.combinedOutput.contains("MODEL-04"))

            let wrongRecURL = req.tempRoot.appendingPathComponent("wrong-record.json")
            try mutateJSON(req.rec1URL) { $0["kept_merges"] = req.rec1.keptMerges - 1 }.write(
                to: wrongRecURL
            )
            let badRecRun = try RepositoryFixture.run(
                req.decisionsBin,
                arguments: [
                    "check", "--manifest", req.manifestURL.path,
                    "--contract-dir", req.contractDir.path,
                    "--derivation-record", wrongRecURL.path,
                    "--parent-model", req.parentGGUF.path,
                ],
                in: RepositoryFixture.repoRoot
            )
            #expect(badRecRun.status != 0 && badRecRun.combinedOutput.contains("MODEL-04"))

            // M-1: --manifest-only must refuse --derivation-record / --parent-model (fail-closed).
            let manifestOnlyRec = try RepositoryFixture.run(
                req.decisionsBin,
                arguments: [
                    "check", "--manifest", req.manifestURL.path,
                    "--manifest-only", "--derivation-record", wrongRecURL.path,
                ],
                in: RepositoryFixture.repoRoot
            )
            #expect(manifestOnlyRec.status == 2)
            #expect(manifestOnlyRec.stderr.contains("--manifest-only"))

            let manifestOnlyParent = try RepositoryFixture.run(
                req.decisionsBin,
                arguments: [
                    "check", "--manifest", req.manifestURL.path,
                    "--manifest-only", "--parent-model", req.parentGGUF.path,
                ],
                in: RepositoryFixture.repoRoot
            )
            #expect(manifestOnlyParent.status == 2)
            #expect(manifestOnlyParent.stderr.contains("--manifest-only"))
        }

        private func makeContractDirRegisteringBase(
            parentGGUF: URL,
            parentSHA: SHA256Digest,
            under tempRoot: URL
        ) throws -> URL {
            let srcContract = RepositoryFixture.repoRoot.appendingPathComponent("contract")
            let dstContract = tempRoot.appendingPathComponent("contract-copy", isDirectory: true)
            try FileManager.default.copyItem(at: srcContract, to: dstContract)
            let regURL = dstContract.appendingPathComponent("basal-register.json")
            var regObj = try parseJSONObject(try Data(contentsOf: regURL))
            var entries = (regObj["entries"] as? [[String: Any]]) ?? []
            let parentBytes = try Data(contentsOf: parentGGUF).count
            entries.append([
                "id": "synthetic-parent-fixture",
                "source": "https://example.invalid/synthetic-parent",
                "revision": "0000000000000000000000000000000000000000",
                "filename": parentGGUF.lastPathComponent,
                "sha256": parentSHA.rawValue,
                "bytes": parentBytes,
                "architecture": "qwen35",
                "prompt_format": 2,
                "option_codes": 255,
                "license": "Apache-2.0",
                "allowed_profiles": ["macos-decision", "ios-decision"],
            ])
            regObj["entries"] = entries
            let regData = try JSONSerialization.data(
                withJSONObject: regObj, options: [.prettyPrinted, .sortedKeys]
            )
            try regData.write(to: regURL, options: .atomic)
            return dstContract
        }

        private func assertSeededDeviationsFail(
            decisionsBin: String,
            validURL: URL,
            tempRoot: URL
        ) throws {
            let overURL = tempRoot.appendingPathComponent("over-tokens.json")
            try mutateJSON(validURL) { $0["kept_tokens"] = 40_001 }.write(to: overURL)
            let overCheck = try RepositoryFixture.run(
                decisionsBin, arguments: ["check", "--derivation-record", overURL.path],
                in: RepositoryFixture.repoRoot
            )
            #expect(overCheck.status != 0 && overCheck.stderr.contains("kept_tokens"))

            let tolURL = tempRoot.appendingPathComponent("within-tolerance.json")
            try mutateJSON(validURL) { dict in
                var m05 = (dict["model_05"] as? [String: Any]) ?? [:]
                m05["corpus_divergence_status"] = "within_tolerance"
                dict["model_05"] = m05
            }.write(to: tolURL)
            let tolCheck = try RepositoryFixture.run(
                decisionsBin, arguments: ["check", "--derivation-record", tolURL.path],
                in: RepositoryFixture.repoRoot
            )
            #expect(tolCheck.status != 0 && tolCheck.stderr.contains("within tolerance"))

            let datasetURL = tempRoot.appendingPathComponent("with-dataset.json")
            try mutateJSON(validURL) {
                $0["training_dataset_sha256"] = PureSHA256.hashUTF8("forbidden-dataset").rawValue
            }.write(to: datasetURL)
            let dsCheck = try RepositoryFixture.run(
                decisionsBin, arguments: ["check", "--derivation-record", datasetURL.path],
                in: RepositoryFixture.repoRoot
            )
            #expect(dsCheck.status != 0 && dsCheck.stderr.contains("MODEL-04"))

            let deriveBad = try RepositoryFixture.run(
                decisionsBin,
                arguments: [
                    "derive", "--source", "/tmp/x.gguf", "--reference-dir", "/tmp",
                    "--out-dir", "/tmp/out", "--gold-answers", "/tmp/gold.jsonl",
                ],
                in: RepositoryFixture.repoRoot
            )
            #expect(deriveBad.status != 0 && deriveBad.stderr.contains("MODEL-04"))

            let missingM05URL = tempRoot.appendingPathComponent("missing-model05.json")
            try mutateJSON(validURL) { $0.removeValue(forKey: "model_05") }.write(to: missingM05URL)
            let m05Check = try RepositoryFixture.run(
                decisionsBin, arguments: ["check", "--derivation-record", missingM05URL.path],
                in: RepositoryFixture.repoRoot
            )
            #expect(m05Check.status != 0 && m05Check.stderr.contains("model_05"))
        }

        private func runDerive(_ req: DeriveRunRequest) throws -> CommandResult {
            try RepositoryFixture.run(
                req.decisionsBin,
                arguments: [
                    "derive", "--source", req.parentGGUF.path, "--reference-dir",
                    req.parentDir.path,
                    "--out-dir", req.outDir.path, "--target-tokens", String(req.targetTokens),
                    "--pl-quota-sweep", "10,25", "--n-ctx", "4096", "--max-post-tokens", "4096",
                    "--max-empty-state-tokens", "4096", "--max-pl-inflation", "10.0",
                    "--max-pl-byte-fallback", "1.0",
                ],
                in: RepositoryFixture.repoRoot
            )
        }

        private func writeTinyParentFixture(in dir: URL) throws -> URL {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let fixtureTokURL = RepositoryFixture.repoRoot
                .appendingPathComponent("contract/tok01-parity/fixture-tokenizer.json")
            let tokData = try Data(contentsOf: fixtureTokURL)
            let ggufData = try SyntheticQwen35GGUFBuilder.buildGGUFData(
                fromFixtureTokenizerURL: fixtureTokURL
            )
            let ggufURL = dir.appendingPathComponent("parent-fixture.gguf")
            try ggufData.write(to: ggufURL)
            try tokData.write(to: dir.appendingPathComponent("tokenizer.json"))
            try Data(SyntheticQwen35GGUFBuilder.defaultTokenizerConfigJSON.utf8)
                .write(to: dir.appendingPathComponent("tokenizer_config.json"))
            let basalJSON =
                #"{"name":"synthetic-qwen35","prompt":2,"architecture":"qwen35","#
                + #""readout":{"kind":"code logits","codes":255,"prefill":"{\"answer\": \""}}"#
                + "\n"
            try Data(basalJSON.utf8).write(to: dir.appendingPathComponent("basal.json"))
            try Data(SyntheticQwen35GGUFBuilder.qwen35ChatTemplate.utf8)
                .write(to: dir.appendingPathComponent("chat_template.jinja"))
            let calJSON =
                "{\"prompt\":2,\"orders\":1,"
                + "\"temperature_per_prim\":{\"choice\":1.1,\"noul\":1.9,\"score\":1.4},"
                + "\"temperature_per_bucket\":{\"choice\":{\"2-10\":1.1}}}\n"
            try Data(calJSON.utf8).write(to: dir.appendingPathComponent("CALIBRATION.gguf.json"))
            try Data(calJSON.utf8).write(to: dir.appendingPathComponent("CALIBRATION.json"))
            return ggufURL
        }

        private func writeDerivedReleaseManifest(
            derivedDir: URL,
            record: DerivationRecord,
            into releaseDir: URL
        ) throws -> URL {
            let iosDir = releaseDir.appendingPathComponent("ios", isDirectory: true)
            try FileManager.default.createDirectory(at: iosDir, withIntermediateDirectories: true)
            let blobs = try copyDerivedBlobs(from: derivedDir, to: iosDir)
            let profile = buildDerivedProfile(blobs: blobs, record: record)
            let url = releaseDir.appendingPathComponent("release.json")
            try writeManifestFile(profile: profile, blobs: blobs, record: record, to: url)
            return url
        }

        private func copyDerivedBlobs(from derivedDir: URL, to iosDir: URL) throws -> [BlobEntry] {
            let files = [
                "pico-t-Q8_0.gguf", "tokenizer.json", "tokenizer_config.json",
                "basal.json", "chat_template.jinja", "CALIBRATION.gguf.json",
            ]
            var blobs: [BlobEntry] = []
            for name in files {
                let data = try Data(contentsOf: derivedDir.appendingPathComponent(name))
                try data.write(to: iosDir.appendingPathComponent(name))
                blobs.append(
                    BlobEntry(
                        path: "ios/\(name)",
                        bytes: UInt64(data.count),
                        sha256: PureSHA256.hash(Array(data))
                    )
                )
            }
            let provData = Data("{\"schema\":1,\"kind\":\"release-record\"}\n".utf8)
            try provData.write(to: iosDir.appendingPathComponent("provenance.json"))
            blobs.append(
                BlobEntry(
                    path: "ios/provenance.json",
                    bytes: UInt64(provData.count),
                    sha256: PureSHA256.hash(Array(provData))
                )
            )
            return blobs
        }

        private func buildDerivedProfile(
            blobs: [BlobEntry],
            record: DerivationRecord
        ) -> ProfileArtifactManifest {
            let spec = ProfileContractSpec.defaultR1Spec(for: .iosDecision)
            let baseSHA = record.parentBaseSHA256
            let derivedFrom = PureSHA256.hashUTF8("mac-parent-prequal")
            func makeProfile(_ tupleSHA: SHA256Digest) -> ProfileArtifactManifest {
                ProfileArtifactManifest(
                    profile: ModelProfileKind.iosDecision.rawValue,
                    format: "gguf",
                    runtime: "llama.cpp",
                    derivation: .trim,
                    ledgerLoadIncrement: spec.engineLoadIncrementBytes
                        ?? ProfileContractSpec.iosQualifiedLoadIncrementBytes,
                    tupleSHA256: tupleSHA,
                    modelPath: "ios/pico-t-Q8_0.gguf",
                    tokenizerPath: "ios/tokenizer.json",
                    basalJSONPath: "ios/basal.json",
                    chatTemplatePath: "ios/chat_template.jinja",
                    calibrationPath: "ios/CALIBRATION.gguf.json",
                    provenancePath: "ios/provenance.json",
                    basalBaseSHA256: baseSHA,
                    inputContractSHA256: spec.expectedInputContractSHA256,
                    runtimeEnvelopeSHA256: spec.expectedRuntimeEnvelopeSHA256,
                    minAppVersion: "1.0.0",
                    minOSVersions: MinOSVersions(ios: "26.0", ipados: "26.0"),
                    derivedFrom: derivedFrom,
                    derivationRecipeSHA256: record.recipeSHA256,
                    derivationRecordSHA256: record.recordSHA256()
                )
            }
            let draft = makeProfile(PureSHA256.hashUTF8("placeholder"))
            let referenced = blobs.filter { entry in
                draft.referencedPaths.contains { $0.path == entry.path }
            }
            return makeProfile(draft.computeTupleSHA256(referencedBlobs: referenced))
        }

        private func writeManifestFile(
            profile: ProfileArtifactManifest,
            blobs: [BlobEntry],
            record: DerivationRecord,
            to url: URL
        ) throws {
            let manifest = CanonicalJSONValue.object([
                "audience": .string("public"),
                "blobs": .array(blobs.map { $0.canonicalJSON() }),
                "kind": .string("release"),
                "profiles": .array([
                    .object([
                        "basal_base_sha256": .string(profile.basalBaseSHA256.rawValue),
                        "basal_json_path": .string(profile.basalJSONPath),
                        "calibration_path": .string(profile.calibrationPath),
                        "chat_template_path": .string(profile.chatTemplatePath),
                        "derivation": .string(profile.derivation.rawValue),
                        "derivation_recipe_sha256": .string(record.recipeSHA256.rawValue),
                        "derivation_record_sha256": .string(record.recordSHA256().rawValue),
                        "derived_from": .string(PureSHA256.hashUTF8("mac-parent-prequal").rawValue),
                        "format": .string(profile.format),
                        "input_contract_sha256": .string(profile.inputContractSHA256.rawValue),
                        "ledger_load_increment": .uint(profile.ledgerLoadIncrement),
                        "min_app_version": .string(profile.minAppVersion),
                        "min_os_versions": profile.minOSVersions.canonicalJSON(),
                        "model_path": .string(profile.modelPath),
                        "profile": .string(profile.profile),
                        "provenance_path": .string(profile.provenancePath),
                        "runtime": .string(profile.runtime),
                        "runtime_envelope_sha256": .string(profile.runtimeEnvelopeSHA256.rawValue),
                        "tokenizer_path": .string(profile.tokenizerPath),
                        "tuple_sha256": .string(profile.tupleSHA256.rawValue),
                    ])
                ]),
                "release_id": .string("071-derived-fixture-1"),
                "release_kind": .string("bundled-default"),
                "schema": .int(1),
                "sequence": .uint(1),
                "stream_id": .string("r1-default"),
                "trained_filters": .array([]),
            ])
            try (manifest.canonicalString() + "\n").write(
                to: url, atomically: true, encoding: .utf8)
        }

        private func makeSyntheticValidRecord(parentBaseSHA: SHA256Digest) -> DerivationRecord {
            let recipe = DerivationRecipeDescriptor(
                scriptSHA256: PureSHA256.hashUTF8("trim-script"),
                enPlQuotaParams: EnPlQuotaParameters(
                    targetTokens: 40_000, polishDiacriticQuota: 6_000),
                protectedTokensSHA256: PureSHA256.hashUTF8("protected")
            )
            return DerivationRecord(
                parentModelID: "basal-omni-pico-q8_0",
                parentBaseSHA256: parentBaseSHA,
                parentArchitecture: "qwen35",
                derivedArchitecture: "qwen35",
                parentStockDigests: ["basal.json": PureSHA256.hashUTF8("basal")],
                recipe: recipe,
                recipeSHA256: recipe.recipeSHA256(),
                cutoffMergeRank: 39_000,
                sourceTokens: 248_320,
                keptTokens: 40_000,
                sourceMerges: 247_587,
                keptMerges: 39_400,
                byteTokensKept: 256,
                controlTokensKept: 33,
                optionCodesKept: 255,
                polishDiacriticTokensKept: 6_000,
                asciiTokensKept: 33_456,
                tokenEmbdBytesBefore: 270_172_160,
                tokenEmbdBytesAfter: 43_520_000,
                artifactBytes: 575_628_128,
                artifactSHA256: PureSHA256.hashUTF8("picot-gguf"),
                tokenizerBytes: 4_100_000,
                tokenizerSHA256: PureSHA256.hashUTF8("picot-tok"),
                calibrationBytes: 5_680,
                calibrationSHA256: PureSHA256.hashUTF8("picot-cal"),
                model05: DerivationModel05Report(
                    exactPiecesMaxAbsDiff: "0.0000000",
                    exactPiecesPassed: true,
                    exactPiecesPromptCount: 6,
                    corpusDivergenceMaxAbsDiff: "0.1842000",
                    corpusDivergenceMeanAbsDiff: "0.0412000",
                    corpusDivergenceEnMaxAbsDiff: "0.1100000",
                    corpusDivergencePlMaxAbsDiff: "0.1842000",
                    corpusDivergencePromptCount: 6
                )
            )
        }

        private func mutateJSON(
            _ url: URL,
            mutate: (inout [String: Any]) -> Void
        ) throws -> Data {
            var dict = try parseJSONObject(try Data(contentsOf: url))
            mutate(&dict)
            return try JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys])
        }

        private func parseJSONObject(_ data: Data) throws -> [String: Any] {
            try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        }

        private func makeTempDir(prefix: String) throws -> URL {
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir
        }
    }
#endif
