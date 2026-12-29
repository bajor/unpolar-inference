import BasalRuntime
import DecisionContract
import Foundation
import ModelAdmission
import RuntimeExperiments
import Testing

#if os(macOS)
    @Suite(
        "072 Real llama.cpp MODEL-05, DEC-01, TOK-01, and decisions check (B2, B5, B6, A2)",
        .tags(.task072)
    )
    struct DecisionsCheckDeviceTests {
        @Test(
            "@task-072 @REQ-RUNTIME-PROMPTS B2/B5/B6 decisions check runs runtime device checks",
            .tags(.reqRuntimePrompts)
        )
        func decisionsCheckRunsAllDeviceChecksOnTinyQwen35FixtureRelease() throws {
            let tempRoot = try makeTempDir(prefix: "072-b5-decisions-check")
            defer { try? FileManager.default.removeItem(at: tempRoot) }

            let releaseDir = tempRoot.appendingPathComponent("fixture-release", isDirectory: true)
            let fixture = try writeRunnableFixtureRelease(in: releaseDir, profile: .iosDecision)
            let decisionsBin = try RepositoryFixture.decisionsBinaryPath()
            let contractDir = RepositoryFixture.repoRoot.appendingPathComponent("contract")
            let reportURL = tempRoot.appendingPathComponent("report.json")

            let run = try RepositoryFixture.run(
                decisionsBin,
                arguments: [
                    "check",
                    "--manifest", fixture.manifestURL.path,
                    "--contract-dir", contractDir.path,
                    "--report", reportURL.path,
                ],
                in: RepositoryFixture.repoRoot
            )
            #expect(run.status == 0, "\(run.combinedOutput)")

            let root = try parseJSONObject(run.stdout)
            #expect(root["status"] as? String == "admitted")
            let profiles = try #require(root["profiles"] as? [[String: Any]])
            let iosProfile = try #require(profiles.first)
            let checks = try #require(iosProfile["device_checks"] as? [String: Any])

            let dec01 = try #require(checks["dec_01"] as? [String: Any])
            #expect(dec01["status"] as? String == "pass")
            #expect(dec01["option_codes_validated"] as? Int == 255)
            #expect(dec01["golden_request_count"] as? Int == 32)
            #expect(dec01["golden_prompt_count"] as? Int == 39)

            let tok01 = try #require(checks["tok_01"] as? [String: Any])
            #expect(tok01["status"] as? String == "pass")
            #expect(tok01["backend"] as? String == "cpu-reference")
            #expect(tok01["option_codes_checked"] as? Int == 255)
            #expect((tok01["corpus_cases_checked"] as? Int ?? 0) >= 10)

            let model05 = try #require(checks["model_05"] as? [String: Any])
            #expect(model05["status"] as? String == "pass")
            #expect(model05["all_finite"] as? Bool == true)
            #expect(model05["backend"] as? String == "cpu-reference")
            let maxDiff = try #require((model05["max_abs_diff"] as? String).flatMap(Double.init))
            #expect(maxDiff <= 0.01)

            let loadInc = try #require(checks["host_load_increment"] as? [String: Any])
            #expect(loadInc["status"] as? String == "pass")
            #expect(loadInc["memory_unit"] as? String == "MiB")
            #expect(loadInc["backend"] as? String == "cpu-reference")
            #expect(loadInc["increment_bytes"] != nil)
            #expect(loadInc["peak_bytes"] != nil)
            #expect(FileManager.default.fileExists(atPath: reportURL.path))
        }

        @Test(
            "@task-072 @REQ-RUNTIME-PROMPTS B2/B6 live Metal engine matches fresh and caps Unicode",
            .tags(.reqRuntimePrompts)
        )
        func liveLlamaCppMetalEngineMatchesFreshWithinToleranceAndCapsDenseUnicode() throws {
            guard (try? BasalRuntimeModule.inspectStartupBackends()) != nil else {
                return
            }
            let tempRoot = try makeTempDir(prefix: "072-b2-b6-live-metal")
            defer { try? FileManager.default.removeItem(at: tempRoot) }

            let releaseDir = tempRoot.appendingPathComponent("mac-release", isDirectory: true)
            let fixture = try writeRunnableFixtureRelease(in: releaseDir, profile: .macosDecision)
            let modelDir = try BasalModelDirectory.loadBound(
                releaseDirectory: releaseDir,
                profile: fixture.profile,
                blobs: fixture.blobs,
                calibrationMode: .directoryDefault
            )
            let defaults = ExperimentalEnvelopeOverride.preQualificationDefaults(
                for: .macosDecision
            )
            let spec = ProfileContractSpec.defaultR1Spec(for: .macosDecision)
            let tuple = try makeMacTuple(
                fixture: fixture, modelDir: modelDir, spec: spec, defaults: defaults)
            let questions = try [
                PromptQuestion(
                    questionText: "Is this post an ad?", answers: ["Yes", "No", "Unclear"]),
                PromptQuestion(questionText: "Is this post hostile?", answers: ["Yes", "No"]),
                PromptQuestion(questionText: "Czy ten wpis to reklama?", answers: ["Tak", "Nie"]),
            ]
            let reusedEnv = materialize(
                base: spec.envelope, defaults: defaults, stateReuse: .sequenceCopy)
            let freshEnv = materialize(base: spec.envelope, defaults: defaults, stateReuse: .none)
            let reusedProbs = try runLiveMetalEvaluation(
                LiveMetalEvalConfig(
                    tuple: tuple, modelDir: modelDir, envelope: reusedEnv,
                    questions: questions, checkDenseUnicodeCap: true, nCtx: defaults.nCtx
                )
            )
            let freshProbs = try runLiveMetalEvaluation(
                LiveMetalEvalConfig(
                    tuple: tuple, modelDir: modelDir, envelope: freshEnv,
                    questions: questions, checkDenseUnicodeCap: false, nCtx: defaults.nCtx
                )
            )
            #expect(reusedProbs.count == questions.count && freshProbs.count == questions.count)
            for (lhs, rhs) in zip(reusedProbs, freshProbs) {
                for (lhsVal, rhsVal) in zip(lhs, rhs) {
                    #expect(abs(lhsVal - rhsVal) <= 0.01)
                }
            }
        }

        private struct LiveMetalEvalConfig {
            let tuple: ModelTuple
            let modelDir: BasalModelDirectory
            let envelope: RuntimeEnvelope
            let questions: [PromptQuestion]
            let checkDenseUnicodeCap: Bool
            let nCtx: Int
        }

        private func makeMacTuple(
            fixture: WrittenFixture,
            modelDir: BasalModelDirectory,
            spec: ProfileContractSpec,
            defaults: ExperimentalEnvelopeOverride
        ) throws -> ModelTuple {
            let macDigest = try #require(spec.envelope.buildBinarySHA256["macos-arm64"] ?? nil)
            return try ModelTuple(
                profile: .macosDecision,
                tupleSHA256: fixture.profile.tupleSHA256,
                tokenizerDigest: modelDir.tokenizerBinding.sha256,
                runtimeBinaryDigest: macDigest,
                nUbatch: defaults.nUbatch
            )
        }

        private func runLiveMetalEvaluation(_ config: LiveMetalEvalConfig) throws -> [[Float]] {
            let engine = BasalRuntime()
            try engine.load(
                PreparedModelLoadRequest(
                    modelTuple: config.tuple,
                    modelDirectory: config.modelDir,
                    envelope: config.envelope,
                    slice: .macosArm64
                )
            )
            defer { engine.unload() }
            let expectReuse = config.envelope.stateReuse == .sequenceCopy
            let probs: [[Float]] = try engine.withStateSession(
                stateText: "The city library opens at nine every morning.",
                maxStateTokens: 600,
                modelTuple: config.tuple
            ) { session in
                config.questions.compactMap { question in
                    guard case .answered(let values, _, let prov) = session.ask(question: question)
                    else { return nil }
                    #expect(prov.stateReuseUsed == expectReuse)
                    return values
                }
            }
            if config.checkDenseUnicodeCap {
                let denseUnicode = String(repeating: "👨‍👩‍👧‍👦漢", count: 400)
                #expect(try engine.tokenize(denseUnicode).count > config.nCtx)
                try engine.withStateSession(
                    stateText: denseUnicode,
                    maxStateTokens: 600,
                    modelTuple: config.tuple
                ) { session in
                    #expect(session.stateWasCapped)
                    for question in config.questions {
                        guard
                            case .answered(let values, _, let prov) = session.ask(
                                question: question)
                        else {
                            Issue.record("Expected dense Unicode prompt to decode after capping")
                            return
                        }
                        #expect(values.count == question.answers.count && prov.stateWasCapped)
                    }
                }
            }
            return probs
        }

        @Test("@task-072 A2 standalone checkout runs full decisions check with no consumer repo")
        func standaloneCheckoutRunsAllDeviceChecksWithoutProductOrTrainingCheckout() throws {
            let tempRoot = try makeTempDir(prefix: "072-a2-standalone")
            defer { try? FileManager.default.removeItem(at: tempRoot) }

            let standaloneRepo = tempRoot.appendingPathComponent(
                "unpolar-inference", isDirectory: true)
            try FileManager.default.createDirectory(
                at: standaloneRepo, withIntermediateDirectories: true)
            try RepositoryFixture.copyWorkingTree(
                from: RepositoryFixture.repoRoot, to: standaloneRepo)

            let releaseDir = tempRoot.appendingPathComponent(
                "standalone-release", isDirectory: true)
            let fixture = try writeRunnableFixtureRelease(in: releaseDir, profile: .iosDecision)
            let decisionsBin = try RepositoryFixture.decisionsBinaryPath()

            let run = try RepositoryFixture.run(
                decisionsBin,
                arguments: ["check", "--manifest", fixture.manifestURL.path],
                in: standaloneRepo
            )
            #expect(run.status == 0, "\(run.combinedOutput)")
            #expect(run.stdout.contains("\"dec_01\""))
            #expect(run.stdout.contains("\"tok_01\""))
            #expect(run.stdout.contains("\"model_05\""))
            #expect(run.stdout.contains("\"host_load_increment\""))
        }

        @Test(
            "@task-072 @REQ-RUNTIME-PROMPTS live stock basal-omni-pico decisions check",
            .tags(.reqRuntimePrompts),
            .enabled(if: ProcessInfo.processInfo.environment["UNPOLAR_PICO_DIR"] != nil)
        )
        func liveStockPicoPassesFullDecisionsCheck() throws {
            let picoDir = URL(
                fileURLWithPath: try #require(
                    ProcessInfo.processInfo.environment["UNPOLAR_PICO_DIR"]),
                isDirectory: true
            )
            let tempRoot = try makeTempDir(prefix: "072-live-pico-check")
            defer { try? FileManager.default.removeItem(at: tempRoot) }

            let releaseDir = tempRoot.appendingPathComponent("pico-release", isDirectory: true)
            let manifestURL = try writeLivePicoRelease(from: picoDir, into: releaseDir)
            let decisionsBin = try RepositoryFixture.decisionsBinaryPath()
            let contractDir = RepositoryFixture.repoRoot.appendingPathComponent("contract")

            let run = try RepositoryFixture.run(
                decisionsBin,
                arguments: [
                    "check",
                    "--manifest", manifestURL.path,
                    "--contract-dir", contractDir.path,
                ],
                in: RepositoryFixture.repoRoot
            )
            #expect(run.status == 0, "\(run.combinedOutput)")
            let root = try parseJSONObject(run.stdout)
            #expect(root["status"] as? String == "admitted")
            let profiles = try #require(root["profiles"] as? [[String: Any]])
            let checks = try #require(profiles.first?["device_checks"] as? [String: Any])
            #expect((checks["dec_01"] as? [String: Any])?["status"] as? String == "pass")
            #expect((checks["tok_01"] as? [String: Any])?["status"] as? String == "pass")
            #expect((checks["model_05"] as? [String: Any])?["status"] as? String == "pass")
            #expect(
                (checks["host_load_increment"] as? [String: Any])?["status"] as? String == "pass")
        }
    }

    extension DecisionsCheckDeviceTests {
        private struct WrittenFixture {
            let manifestURL: URL
            let profile: ProfileArtifactManifest
            let blobs: [BlobEntry]
        }

        private func writeRunnableFixtureRelease(
            in releaseDir: URL,
            profile kind: ModelProfileKind
        ) throws -> WrittenFixture {
            let prefix = kind == .iosDecision ? "ios" : "macos"
            let blobs = try writeFixtureBlobs(in: releaseDir, prefix: prefix)
            let profile = buildSignedProfile(kind: kind, prefix: prefix, blobs: blobs)
            let manifestURL = releaseDir.appendingPathComponent("release.json")
            try writeManifestJSON(profile: profile, blobs: blobs, to: manifestURL)
            return WrittenFixture(manifestURL: manifestURL, profile: profile, blobs: blobs)
        }

        private func writeFixtureBlobs(in releaseDir: URL, prefix: String) throws -> [BlobEntry] {
            let fixtureTokURL = RepositoryFixture.repoRoot
                .appendingPathComponent("contract/tok01-parity/fixture-tokenizer.json")
            let tokData = try Data(contentsOf: fixtureTokURL)
            let ggufData = try SyntheticQwen35GGUFBuilder.buildGGUFData(
                fromFixtureTokenizerURL: fixtureTokURL
            )
            let basalJSON =
                #"{"name":"synthetic-qwen35","prompt":2,"architecture":"qwen35","#
                + #""readout":{"kind":"code logits","codes":255,"prefill":"{\"answer\": \""}}"#
                + "\n"
            let calibrationJSON =
                "{\"prompt\":2,\"orders\":1,"
                + "\"temperature_per_prim\":{\"choice\":1.1,\"noul\":1.9,\"score\":1.4},"
                + "\"temperature_per_bucket\":{\"choice\":{\"2-10\":1.1}}}\n"
            let files: [(String, Data)] = [
                ("\(prefix)/model.gguf", ggufData),
                ("\(prefix)/tokenizer.json", tokData),
                (
                    "\(prefix)/tokenizer_config.json",
                    Data(SyntheticQwen35GGUFBuilder.defaultTokenizerConfigJSON.utf8)
                ),
                ("\(prefix)/basal.json", Data(basalJSON.utf8)),
                (
                    "\(prefix)/chat_template.jinja",
                    Data(SyntheticQwen35GGUFBuilder.qwen35ChatTemplate.utf8)
                ),
                ("\(prefix)/CALIBRATION.json", Data(calibrationJSON.utf8)),
                (
                    "\(prefix)/provenance.json",
                    Data("{\"schema\":1,\"kind\":\"release-record\"}\n".utf8)
                ),
            ]
            return try writeDataBlobs(files, in: releaseDir)
        }

        private func writeDataBlobs(
            _ files: [(String, Data)],
            in releaseDir: URL
        ) throws -> [BlobEntry] {
            var blobs: [BlobEntry] = []
            for (relPath, data) in files {
                let fileURL = releaseDir.appendingPathComponent(relPath)
                try FileManager.default.createDirectory(
                    at: fileURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try data.write(to: fileURL)
                blobs.append(
                    BlobEntry(
                        path: relPath,
                        bytes: UInt64(data.count),
                        sha256: PureSHA256.hash(Array(data))
                    )
                )
            }
            return blobs
        }

        private func buildSignedProfile(
            kind: ModelProfileKind,
            prefix: String,
            blobs: [BlobEntry],
            modelName: String = "model.gguf",
            calibrationName: String = "CALIBRATION.json",
            loadIncrement: UInt64? = nil
        ) -> ProfileArtifactManifest {
            let spec = ProfileContractSpec.defaultR1Spec(for: kind)
            let resolvedIncrement =
                loadIncrement
                ?? spec.engineLoadIncrementBytes
                ?? ProfileContractSpec.iosQualifiedLoadIncrementBytes
            let baseSHA = BasalBaseRegister.defaultR1.entries[0].sha256
            let derivation: ModelDerivationKind = kind == .iosDecision ? .trim : .none
            let minOS =
                kind == .iosDecision
                ? MinOSVersions(ios: "26.0", ipados: "26.0")
                : MinOSVersions(macos: "26.0")
            func make(_ tupleSHA: SHA256Digest) -> ProfileArtifactManifest {
                ProfileArtifactManifest(
                    profile: kind.rawValue,
                    format: "gguf",
                    runtime: "llama.cpp",
                    derivation: derivation,
                    ledgerLoadIncrement: resolvedIncrement,
                    tupleSHA256: tupleSHA,
                    modelPath: "\(prefix)/\(modelName)",
                    tokenizerPath: "\(prefix)/tokenizer.json",
                    basalJSONPath: "\(prefix)/basal.json",
                    chatTemplatePath: "\(prefix)/chat_template.jinja",
                    calibrationPath: "\(prefix)/\(calibrationName)",
                    provenancePath: "\(prefix)/provenance.json",
                    basalBaseSHA256: baseSHA,
                    inputContractSHA256: spec.expectedInputContractSHA256,
                    runtimeEnvelopeSHA256: spec.expectedRuntimeEnvelopeSHA256,
                    minAppVersion: "1.0.0",
                    minOSVersions: minOS,
                    derivedFrom: derivation == .none
                        ? nil : PureSHA256.hashUTF8("mac-parent-fixture"),
                    derivationRecipeSHA256: derivation == .none
                        ? nil : PureSHA256.hashUTF8("trim-recipe"),
                    derivationRecordSHA256: derivation == .none
                        ? nil : PureSHA256.hashUTF8("trim-record")
                )
            }
            let draft = make(PureSHA256.hashUTF8("placeholder"))
            let referenced = blobs.filter { entry in
                draft.referencedPaths.contains { $0.path == entry.path }
            }
            return make(draft.computeTupleSHA256(referencedBlobs: referenced))
        }

        private func writeLivePicoRelease(from picoDir: URL, into releaseDir: URL) throws -> URL {
            let macDir = releaseDir.appendingPathComponent("macos", isDirectory: true)
            try FileManager.default.createDirectory(at: macDir, withIntermediateDirectories: true)
            let fileNames = [
                "basal-omni-pico-Q8_0.gguf",
                "tokenizer.json",
                "tokenizer_config.json",
                "basal.json",
                "chat_template.jinja",
                "CALIBRATION.gguf.json",
            ]
            var blobs: [BlobEntry] = []
            for name in fileNames {
                let src = picoDir.appendingPathComponent(name)
                let dst = macDir.appendingPathComponent(name)
                do {
                    try FileManager.default.linkItem(at: src, to: dst)
                } catch {
                    try FileManager.default.copyItem(at: src, to: dst)
                }
                let snap = try streamHash(url: dst)
                blobs.append(BlobEntry(path: "macos/\(name)", bytes: snap.bytes, sha256: snap.sha))
            }
            let provData = Data("{\"schema\":1,\"kind\":\"release-record\"}\n".utf8)
            try provData.write(to: macDir.appendingPathComponent("provenance.json"))
            blobs.append(
                BlobEntry(
                    path: "macos/provenance.json",
                    bytes: UInt64(provData.count),
                    sha256: PureSHA256.hash(Array(provData))
                )
            )
            let profile = buildSignedProfile(
                kind: .macosDecision,
                prefix: "macos",
                blobs: blobs,
                modelName: "basal-omni-pico-Q8_0.gguf",
                calibrationName: "CALIBRATION.gguf.json"
            )
            let manifestURL = releaseDir.appendingPathComponent("release.json")
            try writeManifestJSON(profile: profile, blobs: blobs, to: manifestURL)
            return manifestURL
        }

        private func writeManifestJSON(
            profile: ProfileArtifactManifest,
            blobs: [BlobEntry],
            to url: URL
        ) throws {
            var pDict: [String: CanonicalJSONValue] = [
                "basal_base_sha256": .string(profile.basalBaseSHA256.rawValue),
                "basal_json_path": .string(profile.basalJSONPath),
                "calibration_path": .string(profile.calibrationPath),
                "chat_template_path": .string(profile.chatTemplatePath),
                "derivation": .string(profile.derivation.rawValue),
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
            ]
            if let derivedFrom = profile.derivedFrom {
                pDict["derived_from"] = .string(derivedFrom.rawValue)
            }
            if let recipe = profile.derivationRecipeSHA256 {
                pDict["derivation_recipe_sha256"] = .string(recipe.rawValue)
            }
            if let record = profile.derivationRecordSHA256 {
                pDict["derivation_record_sha256"] = .string(record.rawValue)
            }
            let release = CanonicalJSONValue.object([
                "audience": .string("public"),
                "blobs": .array(blobs.map { $0.canonicalJSON() }),
                "kind": .string("release"),
                "profiles": .array([.object(pDict)]),
                "release_id": .string("072-fixture-\(profile.profile)-1"),
                "release_kind": .string("bundled-default"),
                "schema": .int(1),
                "sequence": .uint(1),
                "stream_id": .string("r1-default"),
                "trained_filters": .array([]),
            ])
            try (release.canonicalString() + "\n").write(to: url, atomically: true, encoding: .utf8)
        }

        private func materialize(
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
                nSeqMax: defaults.nSeqMax,
                nCtx: defaults.nCtx,
                nBatch: defaults.nBatch,
                nUbatch: defaults.nUbatch,
                nOutputsMax: defaults.nOutputsMax,
                nThreads: defaults.nThreads,
                stateReuse: stateReuse
            )
        }

        private func streamHash(url: URL) throws -> (bytes: UInt64, sha: SHA256Digest) {
            let proc = try RepositoryFixture.run(
                "/usr/bin/shasum",
                arguments: ["-a", "256", url.path],
                in: url.deletingLastPathComponent()
            )
            let hex = String(proc.stdout.prefix(64))
            let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
            let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
            return (size, try #require(SHA256Digest(rawValue: hex)))
        }

        private func parseJSONObject(_ text: String) throws -> [String: Any] {
            let data = try #require(text.data(using: .utf8))
            return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        }

        private func makeTempDir(prefix: String) throws -> URL {
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir
        }
    }
#endif
