import DecisionContract
import ModelAdmission
import Testing

struct OverCapArtifactCase: Sendable, CustomTestStringConvertible {
    let profile: ModelProfileKind
    let overCapBytes: UInt64
    let expectedCapBytes: UInt64
    let expectedCapMiB: UInt64

    var testDescription: String {
        "\(profile.rawValue) (\(expectedCapMiB) MiB + 1 B)"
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

@Suite("066m Binary MiB memory accounting behavior checks", .tags(.task066m, .reqEfficiency))
struct MemoryAccountingBehaviorTests {
    private static let audit334PeakBytes: UInt64 = 113_130_906
    private static let iosPeakCapBytes: UInt64 = 124 * MiB.bytesPerMiB
    private static let macosPeakCapBytes: UInt64 = 730 * MiB.bytesPerMiB
    private static let iosArtifactCapBytes: UInt64 = 572 * MiB.bytesPerMiB
    private static let macosArtifactCapBytes: UInt64 = 858 * MiB.bytesPerMiB

    @Test("@task-066m @REQ-EFFICIENCY B1 computes binary MiB peak and headrooms for 33.4 fixture")
    func computesBinaryMiBHeadroomsForAudit334Fixture() {
        let report = MemoryBudgetReport(
            peakBytes: Self.audit334PeakBytes,
            budget: .iosDecision
        )

        #expect(abs(report.peakMiB.rawValue - 107.89) < 0.01)
        #expect(abs(report.capHeadroomMiB.rawValue - 16.11) < 0.01)
        #expect(abs(report.jetsamHeadroomMiB.rawValue - 72.11) < 0.01)
        #expect(report.capHeadroomMiB != report.jetsamHeadroomMiB)
        #expect(report.isCapCompliant)
        #expect(report.isWithinKernelLimit)
    }

    @Test("@task-066m @REQ-EFFICIENCY 33.4 fixture with 2.0 MiB result cache yields 14.11 MiB")
    func audit334FixtureWithResultCacheReducesCapHeadroomByTwoMiB() {
        let baseReport = MemoryBudgetReport(
            peakBytes: Self.audit334PeakBytes,
            budget: .iosDecision
        )
        let withCache = baseReport.addingAllocationBytes(
            ProfileMemoryBudget.standardResultCacheBytes
        )

        #expect(abs(withCache.peakMiB.rawValue - 109.89) < 0.01)
        #expect(abs(withCache.capHeadroomMiB.rawValue - 14.11) < 0.01)
        #expect(abs(withCache.jetsamHeadroomMiB.rawValue - 70.11) < 0.01)
        #expect(withCache.isCapCompliant)
        #expect(withCache.isRealLoadQualificationCompliant)
    }

    @Test(
        "@task-066m @REQ-EFFICIENCY B2 refuses artifact one byte over binary MiB cap",
        arguments: [
            OverCapArtifactCase(
                profile: .iosDecision,
                overCapBytes: iosArtifactCapBytes + 1,
                expectedCapBytes: iosArtifactCapBytes,
                expectedCapMiB: 572
            ),
            OverCapArtifactCase(
                profile: .macosDecision,
                overCapBytes: macosArtifactCapBytes + 1,
                expectedCapBytes: macosArtifactCapBytes,
                expectedCapMiB: 858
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
        let expectedReason = ArtifactRefusalReason.artifactBytesOverCap(
            profile: testCase.profile,
            actualBytes: testCase.overCapBytes,
            capBytes: testCase.expectedCapBytes
        )
        #expect(result == .refused([expectedReason]))
        #expect(expectedReason.overCapMiB?.cap == MiB(exactMiB: testCase.expectedCapMiB))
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

    @Test("@task-066m @REQ-EFFICIENCY fails iOS real-load qualification at 115 MiB ceiling")
    func failsIOSRealLoadQualificationAt115MiB() {
        let report = MemoryBudgetReport(
            peakBytes: 115 * MiB.bytesPerMiB,
            budget: .iosDecision
        )

        #expect(report.isCapCompliant)
        #expect(!report.isRealLoadQualificationCompliant)
    }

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

    @Test("@task-066m @REQ-EFFICIENCY rejects raising iOS footprint cap above 124 MiB")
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

    @Test("@task-066m @REQ-EFFICIENCY rejects decimal MB unit in bench Markdown report")
    func rejectsDecimalMBUnitInBenchMarkdown() {
        let badMarkdown = """
            | Profile | Peak (MB) | Cap (MiB) | Cap Headroom (MiB) | Jetsam Headroom (MiB) |
            | --- | ---: | ---: | ---: | ---: |
            | ios-decision | 113.13 MB | 124.00 | 16.11 | 72.11 |
            """

        let violations = MemoryContractValidator.validateBenchMarkdownReport(badMarkdown)
        #expect(violations.count == 2)
        for violation in violations {
            guard case .decimalMBUnitInMarkdown = violation else {
                Issue.record("Expected decimalMBUnitInMarkdown, got \(violation)")
                return
            }
        }
    }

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
}
