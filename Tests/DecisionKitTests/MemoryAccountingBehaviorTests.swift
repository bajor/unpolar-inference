import DecisionContract
import ModelAdmission
import Testing

struct OverCapArtifactCase: Sendable, CustomTestStringConvertible {
    let profile: ModelProfileKind
    let overCapBytes: UInt64
    let expectedCapBytes: UInt64
    let label: String

    var testDescription: String {
        "\(profile.rawValue) (\(label))"
    }
}

struct FootprintBoundaryCase: Sendable, CustomTestStringConvertible {
    let profile: ModelProfileKind
    let peakBytes: UInt64
    let label: String

    var testDescription: String {
        "\(profile.rawValue): \(label)"
    }
}

struct RealLoadBoundaryCase: Sendable, CustomTestStringConvertible {
    let peakBytes: UInt64
    let expectedCompliant: Bool
    let label: String

    var testDescription: String {
        label
    }
}

struct InvalidCapValueCase: Sendable, CustomTestStringConvertible {
    let key: String
    let rawValue: String
    let label: String

    var testDescription: String {
        label
    }
}

struct MarkdownDecimalMBCase: Sendable, CustomTestStringConvertible {
    let rowText: String
    let label: String

    var testDescription: String {
        label
    }
}

struct InvalidCLIArgsCase: Sendable, CustomTestStringConvertible {
    let arguments: [String]
    let expectedErrorFragment: String
    let label: String

    var testDescription: String {
        label
    }
}

@Suite("066m Binary MiB memory accounting behavior checks", .tags(.task066m, .reqEfficiency))
struct MemoryAccountingBehaviorTests {
    private static let audit334PeakBytes: UInt64 = 113_130_906
    private static let iosPeakCapBytes: UInt64 = 130_023_424
    private static let macosPeakCapBytes: UInt64 = 765_460_480
    private static let iosArtifactCapBytes: UInt64 = 599_785_472
    private static let macosArtifactCapBytes: UInt64 = 899_678_208

    @Test("@task-066m @REQ-EFFICIENCY B1 computes binary MiB peak and headrooms for 33.4 fixture")
    func computesBinaryMiBHeadroomsForAudit334Fixture() {
        let report = MemoryBudgetReport(
            peakBytes: Self.audit334PeakBytes,
            budget: .iosDecision
        )

        #expect(abs(report.peakMiB.rawValue - 107.89) < 0.01)
        #expect(abs(report.capHeadroomMiB.rawValue - 16.11) < 0.01)
        #expect(abs(report.jetsamHeadroomMiB.rawValue - 72.11) < 0.01)
    }

    @Test("@task-066m @REQ-EFFICIENCY 33.4 fixture with 2.0 MiB result cache yields 14.11 MiB")
    func audit334FixtureWithResultCacheReducesCapHeadroomByTwoMiB() throws {
        let baseReport = MemoryBudgetReport(
            peakBytes: Self.audit334PeakBytes,
            budget: .iosDecision
        )
        let withCache = try #require(
            baseReport.addingAllocationBytes(ProfileMemoryBudget.standardResultCacheBytes)
        )

        #expect(abs(withCache.peakMiB.rawValue - 109.89) < 0.01)
        #expect(abs(withCache.capHeadroomMiB.rawValue - 14.11) < 0.01)
        #expect(abs(withCache.jetsamHeadroomMiB.rawValue - 70.11) < 0.01)
    }

    @Test("@task-066m @REQ-EFFICIENCY addingAllocationBytes returns nil on UInt64 overflow")
    func addingAllocationBytesReturnsNilOnOverflow() {
        let report = MemoryBudgetReport(peakBytes: UInt64.max, budget: .iosDecision)
        #expect(report.addingAllocationBytes(1) == nil)
    }

    @Test("@task-066m @REQ-EFFICIENCY MiB formatting handles extreme finite values without trap")
    func mibFormattingHandlesExtremeFiniteValuesSafely() {
        let formatted = MiB(bytes: UInt64.max).formatted(decimalPlaces: 6)
        #expect(!formatted.isEmpty)
    }

    @Test("@task-066m @REQ-EFFICIENCY renderMarkdownTable omits trailing newline")
    func renderMarkdownTableOmitsTrailingNewline() {
        let report = MemoryBudgetReport(peakBytes: Self.audit334PeakBytes, budget: .iosDecision)
        let table = MemoryBudgetReport.renderMarkdownTable([report])
        #expect(!table.hasSuffix("\n"))
    }

    @Test(
        "@task-066m @REQ-EFFICIENCY B2 refuses artifact one byte over literal binary MiB cap",
        arguments: [
            OverCapArtifactCase(
                profile: .iosDecision,
                overCapBytes: iosArtifactCapBytes + 1,
                expectedCapBytes: iosArtifactCapBytes,
                label: "572 MiB + 1 B"
            ),
            OverCapArtifactCase(
                profile: .macosDecision,
                overCapBytes: macosArtifactCapBytes + 1,
                expectedCapBytes: macosArtifactCapBytes,
                label: "858 MiB + 1 B"
            ),
        ]
    )
    func refusesArtifactOneByteOverBinaryMiBCap(testCase: OverCapArtifactCase) {
        let spec = ProfileContractSpec.defaultR1Spec(for: testCase.profile)
        let input = ModelArtifactFixture.makeBundledInput(targetProfile: testCase.profile) {
            $0.spec = spec
            $0.modelBytes = testCase.overCapBytes
        }

        let result = ArtifactValidation.validate(input, against: spec)
        #expect(
            result
                == .refused([
                    .artifactBytesOverCap(
                        profile: testCase.profile,
                        actualBytes: testCase.overCapBytes,
                        capBytes: testCase.expectedCapBytes
                    )
                ])
        )
    }

    @Test("@task-066m @REQ-EFFICIENCY overCapMiB converts refusal byte counts to binary MiB")
    func overCapMiBConvertsRefusalBytesToBinaryMiB() throws {
        let reason = ArtifactRefusalReason.artifactBytesOverCap(
            profile: .iosDecision,
            actualBytes: Self.iosArtifactCapBytes + MiB.bytesPerMiB,
            capBytes: Self.iosArtifactCapBytes
        )
        let mib = try #require(reason.overCapMiB)

        #expect(mib.actual == MiB(573.0))
        #expect(mib.cap == MiB(572.0))
    }

    @Test(
        "@task-066m @REQ-EFFICIENCY B3 fails compliance when peak footprint exceeds MiB cap",
        arguments: [
            FootprintBoundaryCase(
                profile: .iosDecision,
                peakBytes: iosPeakCapBytes + 1,
                label: "124 MiB + 1 B"
            ),
            FootprintBoundaryCase(
                profile: .macosDecision,
                peakBytes: macosPeakCapBytes + 1,
                label: "730 MiB + 1 B"
            ),
        ]
    )
    func failsComplianceWhenPeakExceedsProfileMiBCap(testCase: FootprintBoundaryCase) {
        let report = MemoryBudgetReport(
            peakBytes: testCase.peakBytes,
            budget: ProfileMemoryBudget.defaultR1(for: testCase.profile)
        )

        #expect(report.capHeadroomMiB.rawValue < 0.0)
        #expect(!report.isCapCompliant)
    }

    @Test(
        "@task-066m @REQ-EFFICIENCY passes compliance at exact profile MiB cap",
        arguments: [
            FootprintBoundaryCase(
                profile: .iosDecision,
                peakBytes: iosPeakCapBytes,
                label: "exact 124 MiB"
            ),
            FootprintBoundaryCase(
                profile: .macosDecision,
                peakBytes: macosPeakCapBytes,
                label: "exact 730 MiB"
            ),
        ]
    )
    func passesComplianceAtExactProfileMiBCap(testCase: FootprintBoundaryCase) {
        let report = MemoryBudgetReport(
            peakBytes: testCase.peakBytes,
            budget: ProfileMemoryBudget.defaultR1(for: testCase.profile)
        )

        #expect(report.capHeadroomMiB.rawValue == 0.0)
        #expect(report.isCapCompliant)
    }

    @Test(
        "@task-066m @REQ-EFFICIENCY evaluates iOS real-load qualification against 115 MiB ceiling",
        arguments: [
            RealLoadBoundaryCase(
                peakBytes: 115 * MiB.bytesPerMiB - 1,
                expectedCompliant: true,
                label: "115 MiB - 1 B passes"
            ),
            RealLoadBoundaryCase(
                peakBytes: 115 * MiB.bytesPerMiB,
                expectedCompliant: false,
                label: "exact 115 MiB fails"
            ),
        ]
    )
    func evaluatesIOSRealLoadQualificationBoundary(testCase: RealLoadBoundaryCase) {
        let report = MemoryBudgetReport(peakBytes: testCase.peakBytes, budget: .iosDecision)
        #expect(report.isRealLoadQualificationCompliant == testCase.expectedCompliant)
    }
}

@Suite("066m YAML contract validator checks", .tags(.task066m, .reqEfficiency))
struct MemoryYAMLContractValidatorTests {
    @Test("@task-066m @REQ-EFFICIENCY rejects ambiguous decimal _mb keys in contract YAML")
    func rejectsAmbiguousDecimalMBKeysInContractYAML() {
        let yaml = """
            memory_unit: MiB
            profiles:
              ios-decision:
                model_artifact_mb: 600
                peak_handler_footprint_mib: 124
            """

        let violations = MemoryContractValidator.validateProfilesYAML(yaml)
        #expect(violations == [.ambiguousDecimalMBKey(key: "model_artifact_mb", line: 4)])
    }

    @Test("@task-066m @REQ-EFFICIENCY rejects raising iOS footprint cap above 124 MiB in YAML")
    func rejectsRaisingIOSFootprintCapAbove124MiB() {
        let yaml = """
            memory_unit: MiB
            profiles:
              ios-decision:
                peak_handler_footprint_mib: 125
                model_artifact_mib: 572
            """

        let violations = MemoryContractValidator.validateProfilesYAML(yaml)
        #expect(
            violations == [
                .capExceedsStandardR1Limit(
                    profile: .iosDecision,
                    key: "peak_handler_footprint_mib",
                    actualMiB: 125.0,
                    maxAllowedMiB: 124.0
                )
            ]
        )
    }

    @Test("@task-066m @REQ-EFFICIENCY rejects flow-mapping cap value exceeding R1 limit in YAML")
    func rejectsFlowMappingOverCapValueInYAML() {
        let yaml = """
            memory_unit: MiB
            profiles:
              ios-decision:
                peak_handler_footprint_mib: {value: 130}
            """

        let violations = MemoryContractValidator.validateProfilesYAML(yaml)
        #expect(
            violations == [
                .capExceedsStandardR1Limit(
                    profile: .iosDecision,
                    key: "peak_handler_footprint_mib",
                    actualMiB: 130.0,
                    maxAllowedMiB: 124.0
                )
            ]
        )
    }

    @Test("@task-066m @REQ-EFFICIENCY rejects block-mapping cap value exceeding R1 limit in YAML")
    func rejectsBlockMappingOverCapValueInYAML() {
        let yaml = """
            memory_unit: MiB
            profiles:
              ios-decision:
                peak_handler_footprint_mib:
                  value: 200
            """

        let violations = MemoryContractValidator.validateProfilesYAML(yaml)
        #expect(
            violations == [
                .capExceedsStandardR1Limit(
                    profile: .iosDecision,
                    key: "peak_handler_footprint_mib",
                    actualMiB: 200.0,
                    maxAllowedMiB: 124.0
                )
            ]
        )
    }

    @Test(
        "@task-066m @REQ-EFFICIENCY rejects malformed hard-cap metric values in YAML",
        arguments: [
            InvalidCapValueCase(key: "model_artifact_mib", rawValue: "nan", label: "nan value"),
            InvalidCapValueCase(
                key: "real_load_qualification_peak_max_mib",
                rawValue: "-5",
                label: "negative value"
            ),
            InvalidCapValueCase(
                key: "peak_handler_footprint_mib",
                rawValue: "null",
                label: "null hard cap"
            ),
            InvalidCapValueCase(
                key: "peak_handler_footprint_mib",
                rawValue: "{limit: 200}",
                label: "flow mapping without value key"
            ),
        ]
    )
    func rejectsMalformedHardCapValuesInYAML(testCase: InvalidCapValueCase) {
        let yaml = """
            memory_unit: MiB
            profiles:
              ios-decision:
                \(testCase.key): \(testCase.rawValue)
            """

        let violations = MemoryContractValidator.validateProfilesYAML(yaml)
        #expect(
            violations == [
                .invalidMemoryMetricValue(
                    key: testCase.key,
                    rawValue: testCase.rawValue,
                    line: 4
                )
            ]
        )
    }

    @Test("@task-066m @REQ-EFFICIENCY ignores apostrophes before comments in contract YAML")
    func ignoresApostrophesBeforeHashCommentsInYAML() {
        let yaml = """
            memory_unit: MiB
            profiles:
              ios-decision:
                source: pico's 40,000 tokens # model_artifact_mb: 600 in comment
                model_artifact_mib: 572
            """

        #expect(MemoryContractValidator.validateProfilesYAML(yaml).isEmpty)
    }

    @Test("@task-066m @REQ-EFFICIENCY rejects profiles YAML missing profile sections")
    func rejectsProfilesYAMLWithNoProfileSections() {
        let violations = MemoryContractValidator.validateProfilesYAML("memory_unit: MiB\n")
        #expect(violations == [.missingRequiredField(field: "profiles")])
    }

    @Test("@task-066m @REQ-EFFICIENCY rejects nested flow-mapping profiles exceeding R1 caps")
    func rejectsNestedFlowMappingProfilesOverCapInYAML() {
        let yaml = """
            memory_unit: MiB
            profiles: {ios-decision: {peak_handler_footprint_mib: 999}}
            """

        let violations = MemoryContractValidator.validateProfilesYAML(yaml)
        #expect(
            violations == [
                .capExceedsStandardR1Limit(
                    profile: .iosDecision,
                    key: "peak_handler_footprint_mib",
                    actualMiB: 999.0,
                    maxAllowedMiB: 124.0
                )
            ]
        )
    }

    @Test("@task-066m @REQ-EFFICIENCY rejects flow-nested memory_unit when top-level unit missing")
    func rejectsFlowNestedMemoryUnitWhenTopLevelUnitMissing() {
        let yaml = """
            metadata: {memory_unit: MiB}
            profiles:
              ios-decision:
                model_artifact_mib: 572
            """

        let violations = MemoryContractValidator.validateProfilesYAML(yaml)
        #expect(violations == [.missingBinaryMemoryUnitDeclaration])
    }

    @Test("@task-066m @REQ-EFFICIENCY rejects over-cap entry after apostrophe in flow mapping")
    func rejectsOverCapAfterApostropheInFlowMappingYAML() {
        let yaml = """
            memory_unit: MiB
            profiles:
              ios-decision: {note: pico's budget, peak_handler_footprint_mib: 999}
            """

        let violations = MemoryContractValidator.validateProfilesYAML(yaml)
        #expect(
            violations == [
                .capExceedsStandardR1Limit(
                    profile: .iosDecision,
                    key: "peak_handler_footprint_mib",
                    actualMiB: 999.0,
                    maxAllowedMiB: 124.0
                )
            ]
        )
    }

    @Test("@task-066m @REQ-EFFICIENCY rejects quoted flow-mapping string as profile value")
    func rejectsQuotedFlowMappingProfileInYAML() {
        let yaml = """
            memory_unit: MiB
            profiles:
              ios-decision: "{peak_handler_footprint_mib: 999}"
            """

        let violations = MemoryContractValidator.validateProfilesYAML(yaml)
        #expect(
            violations == [
                .invalidMemoryMetricValue(
                    key: "ios-decision",
                    rawValue: "{peak_handler_footprint_mib: 999}",
                    line: 3
                ),
                .missingRequiredField(field: "profiles"),
            ]
        )
    }

    @Test("@task-066m @REQ-EFFICIENCY rejects over-cap after escaped backslash quote in YAML")
    func rejectsOverCapAfterEscapedBackslashQuoteInFlowYAML() {
        let yaml = """
            memory_unit: MiB
            profiles:
              ios-decision: {note: "path\\\\", peak_handler_footprint_mib: 999}
            """

        let violations = MemoryContractValidator.validateProfilesYAML(yaml)
        #expect(
            violations == [
                .capExceedsStandardR1Limit(
                    profile: .iosDecision,
                    key: "peak_handler_footprint_mib",
                    actualMiB: 999.0,
                    maxAllowedMiB: 124.0
                )
            ]
        )
    }

    @Test("@task-066m @REQ-EFFICIENCY rejects multiple empty cap entries in flow mapping YAML")
    func rejectsMultipleEmptyCapEntriesInFlowMappingYAML() {
        let yaml = """
            memory_unit: MiB
            profiles:
              ios-decision: {peak_handler_footprint_mib: , model_artifact_mib: }
            """

        let violations = MemoryContractValidator.validateProfilesYAML(yaml)
        #expect(
            violations == [
                .invalidMemoryMetricValue(
                    key: "peak_handler_footprint_mib",
                    rawValue: "",
                    line: 3
                ),
                .invalidMemoryMetricValue(
                    key: "model_artifact_mib",
                    rawValue: "",
                    line: 3
                ),
            ]
        )
    }
}

@Suite("066m Bench report validator checks", .tags(.task066m, .reqEfficiency))
struct MemoryBenchReportValidatorTests {
    private static let audit334PeakBytes: UInt64 = 113_130_906

    @Test("@task-066m @REQ-EFFICIENCY rejects decimal byte conversion in bench JSON report")
    func rejectsDecimalByteConversionInBenchJSON() {
        let badJSON = """
            {
              "memory_unit": "MiB",
              "profile": "ios-decision",
              "peak_bytes": 113130906,
              "peak_mib": 113.13,
              "cap_mib": 124.00,
              "kernel_limit_mib": 180.00,
              "cap_headroom_mib": 10.87,
              "jetsam_headroom_mib": 66.87
            }
            """

        let violations = MemoryContractValidator.validateBenchJSONReport(badJSON)
        #expect(
            violations == [
                .decimalByteConversionDetected(
                    peakBytes: Self.audit334PeakBytes,
                    expectedMiB: "107.89",
                    reportedMiB: "113.13"
                )
            ]
        )
    }

    @Test("@task-066m @REQ-EFFICIENCY rejects jetsam headroom reported as cap headroom")
    func rejectsJetsamHeadroomReportedAsCapHeadroom() {
        let badJSON = """
            {
              "memory_unit": "MiB",
              "profile": "ios-decision",
              "peak_bytes": 113130906,
              "peak_mib": 107.89,
              "cap_mib": 124.00,
              "kernel_limit_mib": 180.00,
              "cap_headroom_mib": 72.11,
              "jetsam_headroom_mib": 72.11
            }
            """

        let violations = MemoryContractValidator.validateBenchJSONReport(badJSON)
        #expect(
            violations == [
                .mixedUnitHeadroomArithmetic(
                    field: "cap_headroom_mib",
                    expectedMiB: "16.11",
                    actualMiB: "72.11"
                )
            ]
        )
    }

    @Test("@task-066m @REQ-EFFICIENCY rejects nested _mb keys inside single-line bench JSON")
    func rejectsNestedDecimalMBKeyInSingleLineBenchJSON() {
        let nestedJSON =
            "{\"memory_unit\":\"MiB\",\"peak_bytes\":113130906,\"peak_mib\":107.89,"
            + "\"cap_mib\":124.00,\"kernel_limit_mib\":180.00,\"cap_headroom_mib\":16.11,"
            + "\"jetsam_headroom_mib\":72.11,\"nested\":{\"peak_mb\":113.13}}"

        let violations = MemoryContractValidator.validateBenchJSONReport(nestedJSON)
        #expect(violations == [.ambiguousDecimalMBKey(key: "peak_mb", line: 1)])
    }

    @Test("@task-066m @REQ-EFFICIENCY rejects nested memory_unit when top-level unit is missing")
    func rejectsNestedMemoryUnitWhenTopLevelUnitMissing() {
        let maskedJSON = """
            {
              "peak_bytes": 113130906,
              "peak_mib": 107.89,
              "cap_mib": 124.00,
              "kernel_limit_mib": 180.00,
              "cap_headroom_mib": 16.11,
              "jetsam_headroom_mib": 72.11,
              "reference": {
                "memory_unit": "MiB"
              }
            }
            """

        let violations = MemoryContractValidator.validateBenchJSONReport(maskedJSON)
        #expect(violations == [.missingBinaryMemoryUnitDeclaration])
    }

    @Test("@task-066m @REQ-EFFICIENCY ignores nested peak_mib without overwriting valid top-level")
    func ignoresNestedPeakMiBWithoutOverwritingValidTopLevel() {
        let nestedJSON = """
            {
              "memory_unit": "MiB",
              "peak_bytes": 113130906,
              "peak_mib": 107.89,
              "cap_mib": 124.00,
              "kernel_limit_mib": 180.00,
              "cap_headroom_mib": 16.11,
              "jetsam_headroom_mib": 72.11,
              "reference": {
                "peak_mib": 999.99
              }
            }
            """

        #expect(MemoryContractValidator.validateBenchJSONReport(nestedJSON).isEmpty)
    }

    @Test("@task-066m @REQ-EFFICIENCY rejects malformed numeric metric in bench JSON")
    func rejectsMalformedNumericMetricInBenchJSON() {
        let badJSON = """
            {
              "memory_unit": "MiB",
              "peak_bytes": 113130906,
              "peak_mib": "NaN",
              "cap_mib": 124.00,
              "kernel_limit_mib": 180.00,
              "cap_headroom_mib": 16.11,
              "jetsam_headroom_mib": 72.11
            }
            """

        let violations = MemoryContractValidator.validateBenchJSONReport(badJSON)
        #expect(
            violations == [.invalidMemoryMetricValue(key: "peak_mib", rawValue: "NaN", line: 4)]
        )
    }

    @Test("@task-066m @REQ-EFFICIENCY rejects duplicate top-level keys in bench JSON")
    func rejectsDuplicateTopLevelKeysInBenchJSON() {
        let duplicateJSON = """
            {
              "memory_unit": "MiB",
              "peak_bytes": 113130906,
              "peak_mib": 107.89,
              "peak_mib": 107.89,
              "cap_mib": 124.00,
              "kernel_limit_mib": 180.00,
              "cap_headroom_mib": 16.11,
              "jetsam_headroom_mib": 72.11
            }
            """

        let violations = MemoryContractValidator.validateBenchJSONReport(duplicateJSON)
        #expect(
            violations
                == [.invalidMemoryMetricValue(key: "peak_mib", rawValue: "duplicate", line: 5)]
        )
    }

    @Test("@task-066m @REQ-EFFICIENCY handles overflowing headroom difference in bench JSON")
    func handlesOverflowingHeadroomDifferenceInBenchJSONWithoutCrash() {
        let overflowJSON =
            "{\"memory_unit\":\"MiB\",\"peak_bytes\":113130906,\"peak_mib\":-1e308,"
            + "\"cap_mib\":1e308,\"kernel_limit_mib\":1e308,\"cap_headroom_mib\":16.11,"
            + "\"jetsam_headroom_mib\":72.11}"

        let violations = MemoryContractValidator.validateBenchJSONReport(overflowJSON)
        #expect(
            violations.contains {
                if case .mixedUnitHeadroomArithmetic(let field, _, _) = $0 {
                    return field == "cap_headroom_mib"
                }
                return false
            }
        )
    }

    @Test(
        "@task-066m @REQ-EFFICIENCY rejects decimal MB token in bench Markdown",
        arguments: [
            MarkdownDecimalMBCase(rowText: "| ios-decision | peak_mb |", label: "snake_case _mb"),
            MarkdownDecimalMBCase(rowText: "| ios-decision | 130MB |", label: "compact 130MB"),
            MarkdownDecimalMBCase(rowText: "| macos-decision | 224.9 mb |", label: "lowercase mb"),
            MarkdownDecimalMBCase(
                rowText: "| peak_mb_ipad | 107.89 MiB |",
                label: "snake_case _mb_"
            ),
        ]
    )
    func rejectsDecimalMBUnitInBenchMarkdown(testCase: MarkdownDecimalMBCase) {
        let badMarkdown = """
            | Profile | Cap Headroom (MiB) | Jetsam Headroom (MiB) |
            | --- | ---: | ---: |
            \(testCase.rowText)
            """

        let violations = MemoryContractValidator.validateBenchMarkdownReport(badMarkdown)
        #expect(violations.count == 1)
        guard case .decimalMBUnitInMarkdown(let line, _) = violations.first else {
            Issue.record("Expected decimalMBUnitInMarkdown, got \(violations)")
            return
        }
        #expect(line == 3)
    }
}

@Suite("066m Profile spec cap and CLI command checks", .tags(.task066m, .reqEfficiency))
struct MemoryReportSpecAndCLITests {
    private static let iosPeakCapBytes: UInt64 = 130_023_424

    @Test("@task-066m @REQ-EFFICIENCY refuses ProfileContractSpec raising binary artifact cap")
    func refusesSpecRaisingArtifactCapAboveR1Limit() {
        let baseSpec = ProfileContractSpec.defaultR1Spec(for: .iosDecision)
        let inflatedSpec = ProfileContractSpec(
            profile: .iosDecision,
            contractVersion: baseSpec.contractVersion,
            modelArtifactCapBytes: 600_000_000,
            engineLoadIncrementBytes: nil,
            inputContract: baseSpec.inputContract,
            envelope: baseSpec.envelope
        )
        let input = ModelArtifactFixture.makeBundledInput(targetProfile: .iosDecision) {
            $0.spec = inflatedSpec
        }

        let result = ArtifactValidation.validate(input, against: inflatedSpec)
        guard case .refused(let reasons) = result else {
            Issue.record("Expected refusal for inflated 600 MB artifact cap")
            return
        }
        #expect(
            reasons.contains {
                if case .missingOrContradictingContractField(let field, _) = $0 {
                    return field == "model_artifact_mib"
                }
                return false
            }
        )
    }

    @Test("@task-066m @REQ-EFFICIENCY refuses ProfileContractSpec raising iOS footprint cap")
    func refusesSpecRaisingIOSPeakFootprintCapAbove124MiB() {
        let baseSpec = ProfileContractSpec.defaultR1Spec(for: .iosDecision)
        let inflatedBudget = ProfileMemoryBudget(
            profile: .iosDecision,
            peakFootprintCapMiB: 125,
            kernelLimitMiB: MiB(180.0),
            realLoadQualificationPeakMaxMiB: 115,
            modelArtifactCapMiB: 572
        )
        let inflatedSpec = ProfileContractSpec(
            profile: .iosDecision,
            contractVersion: baseSpec.contractVersion,
            memoryBudget: inflatedBudget,
            engineLoadIncrementBytes: nil,
            inputContract: baseSpec.inputContract,
            envelope: baseSpec.envelope
        )
        let input = ModelArtifactFixture.makeBundledInput(targetProfile: .iosDecision) {
            $0.spec = inflatedSpec
        }

        let result = ArtifactValidation.validate(input, against: inflatedSpec)
        guard case .refused(let reasons) = result else {
            Issue.record("Expected refusal for inflated 125 MiB iOS footprint cap")
            return
        }
        #expect(
            reasons.contains {
                if case .missingOrContradictingContractField(let field, _) = $0 {
                    return field == "peak_handler_footprint_mib"
                }
                return false
            }
        )
    }

    @Test("@task-066m @REQ-EFFICIENCY MemoryReportCommand emits valid MiB JSON")
    func memoryReportCommandEmitsValidMiBJSON() throws {
        let result = MemoryReportCommand.execute(
            arguments: ["--profile", "ios-decision", "--peak-bytes", "113130906"],
            usage: "usage"
        )

        #expect(result.exitCode == 0)
        let stdout = try #require(result.stdout)
        #expect(MemoryContractValidator.validateBenchJSONReport(stdout).isEmpty)
    }

    @Test("@task-066m @REQ-EFFICIENCY MemoryReportCommand emits valid MiB Markdown")
    func memoryReportCommandEmitsValidMiBMarkdown() throws {
        let result = MemoryReportCommand.execute(
            arguments: [
                "--profile", "ios-decision",
                "--peak-bytes", "113130906",
                "--format", "markdown",
            ],
            usage: "usage"
        )

        #expect(result.exitCode == 0)
        let stdout = try #require(result.stdout)
        #expect(MemoryContractValidator.validateBenchMarkdownReport(stdout).isEmpty)
    }

    @Test("@task-066m @REQ-EFFICIENCY MemoryReportCommand exits 1 when peak exceeds cap")
    func memoryReportCommandExitsOneWhenPeakExceedsCap() {
        let result = MemoryReportCommand.execute(
            arguments: [
                "--profile", "ios-decision",
                "--peak-bytes", String(Self.iosPeakCapBytes + 1),
            ],
            usage: "usage"
        )

        #expect(result.exitCode == 1)
    }

    @Test("@task-066m @REQ-EFFICIENCY MemoryReportCommand rejects byte-sum overflow")
    func memoryReportCommandRejectsByteSumOverflow() throws {
        let result = MemoryReportCommand.execute(
            arguments: [
                "--profile", "ios-decision",
                "--peak-bytes", String(UInt64.max),
                "--cache-bytes", "1",
            ],
            usage: "usage"
        )

        #expect(result.exitCode == 2)
        let stderr = try #require(result.stderr)
        #expect(stderr.contains("overflows UInt64"))
    }

    @Test(
        "@task-066m @REQ-EFFICIENCY MemoryReportCommand rejects invalid CLI flags",
        arguments: [
            InvalidCLIArgsCase(
                arguments: ["--profile", "ios-decision", "--peak-mb", "107"],
                expectedErrorFragment: "Unknown argument '--peak-mb'",
                label: "unknown --peak-mb flag"
            ),
            InvalidCLIArgsCase(
                arguments: ["--profile", "ios-decision", "--peak-bytes", "100", "--format"],
                expectedErrorFragment: "Missing value for '--format'",
                label: "dangling --format flag"
            ),
            InvalidCLIArgsCase(
                arguments: [
                    "--profile", "ios-decision", "--peak-bytes", "100", "--peak-bytes", "200",
                ],
                expectedErrorFragment: "Duplicate flag '--peak-bytes'",
                label: "duplicate --peak-bytes flag"
            ),
        ]
    )
    func memoryReportCommandRejectsInvalidFlags(testCase: InvalidCLIArgsCase) throws {
        let result = MemoryReportCommand.execute(arguments: testCase.arguments, usage: "usage")

        #expect(result.exitCode == 2)
        let stderr = try #require(result.stderr)
        #expect(stderr.contains(testCase.expectedErrorFragment))
    }
}
