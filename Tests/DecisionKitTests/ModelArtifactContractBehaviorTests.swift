import DecisionContract
import ModelAdmission
import Testing

@Suite("066 Model artifact contract refusal checks (B1-B4)", .tags(.task066))
struct ModelArtifactContractBehaviorTests {
    @Test(
        "@task-066 @REQ-MODEL-CHOICE @REQ-MODEL-ATOMIC B1 refuses manifest one byte over cap",
        .tags(.reqModelChoice, .reqModelAtomic),
        arguments: ModelProfileKind.allCases
    )
    func refusesOneByteOverProfileCap(profile: ModelProfileKind) {
        let spec = ProfileContractSpec.defaultR1Spec(for: profile)
        let overCapBytes = spec.modelArtifactCapBytes + 1
        let input = ModelArtifactFixture.makeBundledInput(targetProfile: profile) {
            $0.spec = spec
            $0.modelBytes = overCapBytes
        }

        let result = ArtifactValidation.validate(input, against: spec)
        #expect(
            result
                == .refused([
                    .artifactBytesOverCap(
                        profile: profile,
                        actualBytes: overCapBytes,
                        capBytes: spec.modelArtifactCapBytes
                    )
                ])
        )
    }

    @Test(
        "@task-066 @REQ-MODEL-CHOICE @REQ-MODEL-ATOMIC B2 refuses wrong profile",
        .tags(.reqModelChoice, .reqModelAtomic)
    )
    func refusesWrongProfile() {
        let spec = ProfileContractSpec.defaultR1Spec(for: .iosDecision)
        let input = ModelArtifactFixture.makeBundledInput(targetProfile: .iosDecision) {
            $0.spec = spec
            $0.profileNameOverride = ModelProfileKind.macosDecision.rawValue
        }

        let result = ArtifactValidation.validate(input, against: spec)
        #expect(
            result
                == .refused([
                    .wrongProfile(
                        expected: .iosDecision,
                        actual: ModelProfileKind.macosDecision.rawValue
                    )
                ])
        )
    }

    @Test(
        "@task-066 @REQ-MODEL-CHOICE @REQ-MODEL-ATOMIC B2 refuses missing contract field",
        .tags(.reqModelChoice, .reqModelAtomic)
    )
    func refusesMissingOrContradictingContractField() {
        let spec = ProfileContractSpec.defaultR1Spec(for: .iosDecision)
        let input = ModelArtifactFixture.makeBundledInput(targetProfile: .iosDecision) {
            $0.spec = spec
            $0.minOSVersions = MinOSVersions(ios: "26.0", ipados: nil)
        }

        let result = ArtifactValidation.validate(input, against: spec)
        guard case .refused(let reasons) = result else {
            Issue.record("Expected refusal for missing ipados min_os_versions")
            return
        }
        #expect(reasons.count == 1)
        if case .missingOrContradictingContractField(let field, _) = reasons[0] {
            #expect(field == "min_os_versions")
        } else {
            Issue.record("Expected missingOrContradictingContractField, got \(reasons[0])")
        }
    }

    @Test(
        "@task-066 @REQ-MODEL-CHOICE @REQ-MODEL-ATOMIC B2 refuses multi-token option code",
        .tags(.reqModelChoice, .reqModelAtomic)
    )
    func refusesMultiTokenOptionCode() {
        let spec = ProfileContractSpec.defaultR1Spec(for: .iosDecision)
        let input = ModelArtifactFixture.makeBundledInput(targetProfile: .iosDecision) {
            $0.spec = spec
            $0.basalMetadata = ModelArtifactFixture.validBasalMetadata(
                optionCodeTokenCounts: ["A": 1, "B": 1, "C": 2, "D": 1, "E": 1]
            )
        }

        let result = ArtifactValidation.validate(input, against: spec)
        guard case .refused(let reasons) = result else {
            Issue.record("Expected refusal for multi-token option code")
            return
        }
        #expect(reasons.count == 1)
        if case .optionCodeNotSingleToken(let code, _) = reasons[0] {
            #expect(code == "C")
        } else {
            Issue.record("Expected optionCodeNotSingleToken, got \(reasons[0])")
        }
    }

    @Test(
        "@task-066 @REQ-MODEL-CHOICE @REQ-MODEL-ATOMIC B2 refuses wrong calibration format",
        .tags(.reqModelChoice, .reqModelAtomic)
    )
    func refusesNonFormat2CalibrationFile() {
        let spec = ProfileContractSpec.defaultR1Spec(for: .iosDecision)
        let input = ModelArtifactFixture.makeBundledInput(targetProfile: .iosDecision) {
            $0.spec = spec
            $0.basalMetadata = ModelArtifactFixture.validBasalMetadata(calibrationPromptFormat: 1)
        }

        let result = ArtifactValidation.validate(input, against: spec)
        guard case .refused(let reasons) = result else {
            Issue.record("Expected refusal for format-1 calibration file")
            return
        }
        #expect(reasons.count == 1)
        guard case .invalidCalibrationFormat = reasons[0] else {
            Issue.record("Expected invalidCalibrationFormat, got \(reasons[0])")
            return
        }
    }

    @Test(
        "@task-066 @REQ-RUNTIME-PROMPTS B3 refuses manifest declaring a category head",
        .tags(.reqRuntimePrompts)
    )
    func refusesCategoryHead() {
        let spec = ProfileContractSpec.defaultR1Spec(for: .macosDecision)
        let input = ModelArtifactFixture.makeBundledInput(targetProfile: .macosDecision) {
            $0.spec = spec
            $0.basalMetadata = ModelArtifactFixture.validBasalMetadata(
                declaredCategoryHead: "toxicity-head-v1"
            )
        }

        let result = ArtifactValidation.validate(input, against: spec)
        #expect(result == .refused([.categoryHeadForbidden(name: "toxicity-head-v1")]))
    }

    @Test(
        "@task-066 @REQ-RUNTIME-PROMPTS B3 refuses manifest with a baked question list",
        .tags(.reqRuntimePrompts)
    )
    func refusesBakedQuestionList() {
        let spec = ProfileContractSpec.defaultR1Spec(for: .macosDecision)
        let input = ModelArtifactFixture.makeBundledInput(targetProfile: .macosDecision) {
            $0.spec = spec
            $0.basalMetadata = ModelArtifactFixture.validBasalMetadata(
                bakedQuestions: ["Is this spam?", "Is this clickbait?"]
            )
        }

        let result = ArtifactValidation.validate(input, against: spec)
        #expect(result == .refused([.bakedQuestionListForbidden(count: 2)]))
    }

    @Test(
        "@task-066 @REQ-RUNTIME-PROMPTS B3 refuses manifest with prompt text of its own",
        .tags(.reqRuntimePrompts)
    )
    func refusesOwnPromptText() {
        let spec = ProfileContractSpec.defaultR1Spec(for: .macosDecision)
        let input = ModelArtifactFixture.makeBundledInput(targetProfile: .macosDecision) {
            $0.spec = spec
            $0.basalMetadata = ModelArtifactFixture.validBasalMetadata(
                ownPromptText: "Classify every post into fixed buckets."
            )
        }

        let result = ArtifactValidation.validate(input, against: spec)
        #expect(result == .refused([.ownPromptTextForbidden]))
    }

    @Test(
        "@task-066 @REQ-BASAL-MODELS B4 refuses runtime not contained in DecisionKit",
        .tags(.reqBasalModels)
    )
    func refusesUnsupportedRuntime() {
        let spec = ProfileContractSpec.defaultR1Spec(for: .macosDecision)
        let input = ModelArtifactFixture.makeBundledInput(targetProfile: .macosDecision) {
            $0.spec = spec
            $0.runtime = "onnxruntime-webgpu"
        }

        let result = ArtifactValidation.validate(input, against: spec)
        #expect(result == .refused([.unsupportedRuntime(runtime: "onnxruntime-webgpu")]))
    }

    @Test(
        "@task-066 @REQ-BASAL-MODELS B4 refuses lineage not ending at a registered basal base",
        .tags(.reqBasalModels)
    )
    func refusesUnregisteredBasalBase() {
        let spec = ProfileContractSpec.defaultR1Spec(for: .iosDecision)
        let unknownBase = ModelArtifactFixture.digest("unregistered-non-basal-model")
        let input = ModelArtifactFixture.makeBundledInput(targetProfile: .iosDecision) {
            $0.spec = spec
            $0.basalBaseSHA256 = unknownBase
        }

        let result = ArtifactValidation.validate(input, against: spec)
        #expect(result == .refused([.unregisteredBasalBase(digest: unknownBase)]))
    }
}

@Suite("066 Model artifact admission and DEC-02 checks (B5)", .tags(.task066))
struct ModelArtifactAdmissionTests {
    @Test(
        "@task-066 @REQ-MODEL-CHOICE @REQ-MODEL-ATOMIC B5 admits compliant bundled-default",
        .tags(.reqModelChoice, .reqModelAtomic),
        arguments: ModelProfileKind.allCases
    )
    func admitsCompliantBundledDefaultManifest(profile: ModelProfileKind) {
        let spec = ProfileContractSpec.defaultR1Spec(for: profile)
        let input = ModelArtifactFixture.makeBundledInput(targetProfile: profile) {
            $0.spec = spec
        }

        let result = ArtifactValidation.validate(input, against: spec)
        guard case .admitted(let admitted) = result else {
            Issue.record("Expected admission for compliant \(profile.rawValue), got \(result)")
            return
        }
        #expect(admitted.profile == profile)
        #expect(admitted.releaseKind == .bundledDefault)
        #expect(admitted.basalBase.id == "basal-omni-pico-q8_0")
    }

    @Test(
        "@task-066 @REQ-MODEL-CHOICE @REQ-MODEL-ATOMIC B5 refuses envelope digest mismatch",
        .tags(.reqModelChoice, .reqModelAtomic)
    )
    func refusesRuntimeEnvelopeMismatch() {
        let spec = ProfileContractSpec.defaultR1Spec(for: .iosDecision)
        let mismatchedDigest = ModelArtifactFixture.digest("wrong-runtime-envelope")
        let input = ModelArtifactFixture.makeBundledInput(targetProfile: .iosDecision) {
            $0.spec = spec
            $0.runtimeEnvelopeSHA256Override = mismatchedDigest
        }

        let result = ArtifactValidation.validate(input, against: spec)
        #expect(
            result
                == .refused([
                    .runtimeEnvelopeMismatch(
                        expected: spec.expectedRuntimeEnvelopeSHA256,
                        actual: mismatchedDigest
                    )
                ])
        )
    }

    @Test(
        "@task-066 @REQ-MODEL-CHOICE @REQ-MODEL-ATOMIC B5 refuses basal.json prompt != 2",
        .tags(.reqModelChoice, .reqModelAtomic)
    )
    func refusesBasalJsonNotPromptFormat2() {
        let spec = ProfileContractSpec.defaultR1Spec(for: .iosDecision)
        let input = ModelArtifactFixture.makeBundledInput(targetProfile: .iosDecision) {
            $0.spec = spec
            $0.basalMetadata = ModelArtifactFixture.validBasalMetadata(promptFormat: 1)
        }

        let result = ArtifactValidation.validate(input, against: spec)
        guard case .refused(let reasons) = result else {
            Issue.record("Expected refusal for basal.json prompt != 2")
            return
        }
        #expect(reasons.count == 1)
        if case .missingOrContradictingContractField(let field, _) = reasons[0] {
            #expect(field == "basal.json.prompt")
        } else {
            Issue.record("Expected basal.json.prompt field refusal, got \(reasons[0])")
        }
    }

    @Test(
        "@task-066 @REQ-MODEL-CHOICE @REQ-MODEL-ATOMIC B5 checks ledger_load_increment parity",
        .tags(.reqModelChoice, .reqModelAtomic)
    )
    func enforcesLedgerLoadIncrementContractParity() {
        let baseSpec = ProfileContractSpec.defaultR1Spec(for: .iosDecision)
        let pinnedSpec = ProfileContractSpec(
            profile: baseSpec.profile,
            contractVersion: baseSpec.contractVersion,
            modelArtifactCapBytes: baseSpec.modelArtifactCapBytes,
            engineLoadIncrementBytes: 110_226_309,
            inputContract: baseSpec.inputContract,
            envelope: baseSpec.envelope
        )
        let input = ModelArtifactFixture.makeBundledInput(targetProfile: .iosDecision) {
            $0.spec = pinnedSpec
            $0.ledgerLoadIncrement = 99_000_000
        }

        let result = ArtifactValidation.validate(input, against: pinnedSpec)
        guard case .refused(let reasons) = result else {
            Issue.record("Expected refusal for contradicting ledger_load_increment")
            return
        }
        #expect(reasons.count == 1)
        if case .missingOrContradictingContractField(let field, _) = reasons[0] {
            #expect(field == "ledger_load_increment")
        } else {
            Issue.record("Expected ledger_load_increment refusal, got \(reasons[0])")
        }
    }

    @Test(
        "@task-066 @REQ-MODEL-CHOICE @REQ-MODEL-ATOMIC B5 admission ignores measurement record",
        .tags(.reqModelChoice, .reqModelAtomic)
    )
    func admissionDoesNotDependOnMeasurementRecordPresence() {
        let spec = ProfileContractSpec.defaultR1Spec(for: .macosDecision)
        let withoutMeasurement = ModelArtifactFixture.makeBundledInput(
            targetProfile: .macosDecision
        ) {
            $0.spec = spec
            $0.measurementRecordSHA256 = nil
        }
        let withMeasurement = ModelArtifactFixture.makeBundledInput(
            targetProfile: .macosDecision
        ) {
            $0.spec = spec
            $0.measurementRecordSHA256 = ModelArtifactFixture.digest("measurement-record-blob")
        }

        guard case .admitted = ArtifactValidation.validate(withoutMeasurement, against: spec),
            case .admitted = ArtifactValidation.validate(withMeasurement, against: spec)
        else {
            Issue.record("Expected both manifests to be admitted regardless of measurement record")
            return
        }
    }

    @Test(
        "@task-066 @REQ-MODEL-CHOICE @REQ-MODEL-ATOMIC B5 refuses user-import missing key_id",
        .tags(.reqModelChoice, .reqModelAtomic)
    )
    func refusesUserImportWithoutKeyID() {
        let spec = ProfileContractSpec.defaultR1Spec(for: .macosDecision)
        let base = ModelArtifactFixture.makeBundledInput(targetProfile: .macosDecision) {
            $0.spec = spec
        }
        let userImportManifest = ReleaseArtifactManifest(
            releaseKind: .userImport,
            releaseID: base.manifest.releaseID,
            sequence: 1,
            keyID: nil,
            audience: "owner-opaque-1",
            streamID: "personal-stream",
            blobs: base.manifest.blobs,
            profiles: base.manifest.profiles
        )
        let input = ArtifactInspectionInput(
            manifest: userImportManifest,
            targetProfile: .macosDecision,
            fileDigests: base.fileDigests,
            basalMetadata: base.basalMetadata
        )

        let result = ArtifactValidation.validate(input, against: spec)
        guard case .refused(let reasons) = result else {
            Issue.record("Expected refusal for user-import without key_id")
            return
        }
        #expect(reasons.count == 1)
        guard case .missingOrContradictingContractField(let field, _) = reasons[0] else {
            Issue.record("Expected key_id field error, got \(reasons[0])")
            return
        }
        #expect(field == "key_id")
    }

    @Test(
        "@task-066 @REQ-MODEL-CHOICE @REQ-MODEL-ATOMIC B5 admits artifact at exact profile cap",
        .tags(.reqModelChoice, .reqModelAtomic)
    )
    func admitsArtifactAtExactProfileCap() {
        let spec = ProfileContractSpec.defaultR1Spec(for: .iosDecision)
        let input = ModelArtifactFixture.makeBundledInput(targetProfile: .iosDecision) {
            $0.spec = spec
            $0.modelBytes = spec.modelArtifactCapBytes
        }

        guard case .admitted(let admitted) = ArtifactValidation.validate(input, against: spec)
        else {
            Issue.record("Expected admission at exact 572 MiB cap")
            return
        }
        #expect(admitted.modelBytes == spec.modelArtifactCapBytes)
    }

    @Test(
        "@task-066 @REQ-MODEL-CHOICE @REQ-MODEL-ATOMIC B5 refuses duplicate profile entries",
        .tags(.reqModelChoice, .reqModelAtomic)
    )
    func refusesDuplicateProfile() {
        let spec = ProfileContractSpec.defaultR1Spec(for: .iosDecision)
        let base = ModelArtifactFixture.makeBundledInput(targetProfile: .iosDecision) {
            $0.spec = spec
        }
        let duplicateManifest = ReleaseArtifactManifest(
            releaseKind: .userImport,
            releaseID: base.manifest.releaseID,
            sequence: 1,
            keyID: "user-key-1",
            audience: "owner-opaque-1",
            streamID: "personal-stream",
            blobs: base.manifest.blobs,
            profiles: [base.manifest.profiles[0], base.manifest.profiles[0]]
        )
        let input = ArtifactInspectionInput(
            manifest: duplicateManifest,
            targetProfile: .iosDecision,
            fileDigests: base.fileDigests,
            basalMetadata: base.basalMetadata
        )

        let result = ArtifactValidation.validate(input, against: spec)
        #expect(result == .refused([.duplicateProfile(profile: .iosDecision)]))
    }

    @Test(
        "@task-066 @REQ-MODEL-CHOICE @REQ-MODEL-ATOMIC B5 refuses unexpected unlisted file",
        .tags(.reqModelChoice, .reqModelAtomic)
    )
    func refusesUnexpectedFileNotListedInManifest() {
        let spec = ProfileContractSpec.defaultR1Spec(for: .iosDecision)
        let base = ModelArtifactFixture.makeBundledInput(targetProfile: .iosDecision) {
            $0.spec = spec
        }
        var extraDigests = base.fileDigests
        extraDigests["ios/unexpected.bin"] = BlobDigestSnapshot(
            bytes: 16,
            sha256: ModelArtifactFixture.digest("unexpected-file")
        )
        let input = ArtifactInspectionInput(
            manifest: base.manifest,
            targetProfile: .iosDecision,
            fileDigests: extraDigests,
            basalMetadata: base.basalMetadata
        )

        let result = ArtifactValidation.validate(input, against: spec)
        guard case .refused(let reasons) = result else {
            Issue.record("Expected refusal for unexpected unlisted file")
            return
        }
        #expect(reasons.count == 1)
        guard case .missingOrContradictingContractField(let field, _) = reasons[0] else {
            Issue.record("Expected blobs field error, got \(reasons[0])")
            return
        }
        #expect(field == "blobs")
    }
}

@Suite("066 Model artifact lineage (B6) and canonical digests", .tags(.task066))
struct ModelArtifactLineageAndDigestTests {
    @Test(
        "@task-066 @REQ-ONE-TRAINING B6 refuses ios-decision derived manifest missing derived_from",
        .tags(.reqOneTraining),
        arguments: [ModelDerivationKind.trim, ModelDerivationKind.student]
    )
    func refusesDerivedIOSMissingDerivedFrom(derivation: ModelDerivationKind) {
        let spec = ProfileContractSpec.defaultR1Spec(for: .iosDecision)
        let input = ModelArtifactFixture.makeBundledInput(targetProfile: .iosDecision) {
            $0.spec = spec
            $0.derivation = derivation
            $0.derivedFrom = .some(nil)
        }

        let result = ArtifactValidation.validate(input, against: spec)
        #expect(result == .refused([.missingDerivationLineage(field: "derived_from")]))
    }

    @Test(
        "@task-066 @REQ-ONE-TRAINING B6 refuses ios-decision derived manifest missing recipe",
        .tags(.reqOneTraining)
    )
    func refusesDerivedIOSMissingRecipeDigest() {
        let spec = ProfileContractSpec.defaultR1Spec(for: .iosDecision)
        let input = ModelArtifactFixture.makeBundledInput(targetProfile: .iosDecision) {
            $0.spec = spec
            $0.derivation = .trim
            $0.derivationRecipeSHA256 = .some(nil)
        }

        let result = ArtifactValidation.validate(input, against: spec)
        #expect(
            result == .refused([.missingDerivationLineage(field: "derivation_recipe_sha256")])
        )
    }

    @Test(
        "@task-066 @REQ-ONE-TRAINING B6 refuses ios-decision derived manifest missing record",
        .tags(.reqOneTraining)
    )
    func refusesDerivedIOSMissingRecordDigest() {
        let spec = ProfileContractSpec.defaultR1Spec(for: .iosDecision)
        let input = ModelArtifactFixture.makeBundledInput(targetProfile: .iosDecision) {
            $0.spec = spec
            $0.derivation = .student
            $0.derivationRecordSHA256 = .some(nil)
        }

        let result = ArtifactValidation.validate(input, against: spec)
        #expect(
            result == .refused([.missingDerivationLineage(field: "derivation_record_sha256")])
        )
    }

    @Test(
        "@task-066 @REQ-ONE-TRAINING B6 refuses ios-decision carrying training_dataset_sha256",
        .tags(.reqOneTraining),
        arguments: [ModelDerivationKind.trim, ModelDerivationKind.student]
    )
    func refusesDerivedIOSWithTrainingDataset(derivation: ModelDerivationKind) {
        let spec = ProfileContractSpec.defaultR1Spec(for: .iosDecision)
        let input = ModelArtifactFixture.makeBundledInput(targetProfile: .iosDecision) {
            $0.spec = spec
            $0.derivation = derivation
            $0.trainingDatasetSHA256 = ModelArtifactFixture.digest("forbidden-ios-training-data")
        }

        let result = ArtifactValidation.validate(input, against: spec)
        #expect(
            result
                == .refused([
                    .trainingDatasetForbiddenOnDerivedOrIOS(
                        profile: .iosDecision,
                        derivation: derivation
                    )
                ])
        )
    }

    @Test(
        "@task-066 @REQ-ONE-TRAINING B6 refuses ios-decision with mismatched parent architecture",
        .tags(.reqOneTraining)
    )
    func refusesMismatchedParentArchitecture() {
        let spec = ProfileContractSpec.defaultR1Spec(for: .iosDecision)
        let input = ModelArtifactFixture.makeBundledInput(targetProfile: .iosDecision) {
            $0.spec = spec
            $0.derivation = .student
            $0.basalMetadata = ModelArtifactFixture.validBasalMetadata(modelArchitecture: "gemma4")
        }

        let result = ArtifactValidation.validate(input, against: spec)
        #expect(
            result
                == .refused([
                    .mismatchedParentArchitecture(expected: "qwen35", actual: "gemma4")
                ])
        )
    }

    @Test(
        "@task-066 @REQ-ONE-TRAINING B6 refuses missing inspected model architecture",
        .tags(.reqOneTraining)
    )
    func refusesMissingInspectedArchitecture() {
        let spec = ProfileContractSpec.defaultR1Spec(for: .iosDecision)
        let input = ModelArtifactFixture.makeBundledInput(targetProfile: .iosDecision) {
            $0.spec = spec
            $0.derivation = .trim
            $0.basalMetadata = ModelArtifactFixture.validBasalMetadata(modelArchitecture: nil)
        }

        let result = ArtifactValidation.validate(input, against: spec)
        guard case .refused(let reasons) = result else {
            Issue.record("Expected refusal for missing inspected architecture")
            return
        }
        #expect(reasons.count == 1)
        guard case .missingOrContradictingContractField(let field, _) = reasons[0] else {
            Issue.record("Expected model.architecture field error, got \(reasons[0])")
            return
        }
        #expect(field == "model.architecture")
    }

    @Test(
        "@task-066 @REQ-ONE-TRAINING B6 refuses macos-decision with non-none derivation",
        .tags(.reqOneTraining)
    )
    func refusesMacOSWithTrimDerivation() {
        let spec = ProfileContractSpec.defaultR1Spec(for: .macosDecision)
        let input = ModelArtifactFixture.makeBundledInput(targetProfile: .macosDecision) {
            $0.spec = spec
            $0.derivation = .trim
        }

        let result = ArtifactValidation.validate(input, against: spec)
        #expect(
            result
                == .refused([
                    .invalidDerivationForProfile(profile: .macosDecision, derivation: .trim)
                ])
        )
    }

    @Test("@task-066 PureSHA256 matches FIPS 180-4 single and multi-block vectors")
    func pureSHA256MatchesKnownVector() {
        #expect(
            PureSHA256.hashUTF8("abc").rawValue
                == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        )
        #expect(
            PureSHA256.hashUTF8("").rawValue
                == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        )
        let multiBlock = "abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq"
        #expect(
            PureSHA256.hashUTF8(multiBlock).rawValue
                == "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"
        )
    }

    @Test("@task-066 CanonicalJSONValue sorts object keys by RFC 8785 UTF-16 order")
    func canonicalJSONSortsKeysDeterministically() {
        let value = CanonicalJSONValue.object([
            "z": .int(1),
            "\u{E000}": .int(2),
            "\u{10000}": .int(3),
            "a": .string("hello\n\"world\""),
            "m": .array([.bool(true), .null]),
        ])
        let expected =
            "{\"a\":\"hello\\n\\\"world\\\"\",\"m\":[true,null],\"z\":1,"
            + "\"\u{10000}\":3,\"\u{E000}\":2}"
        #expect(value.canonicalString() == expected)
    }
}
