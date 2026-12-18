import DecisionContract
import Foundation
import Testing

@Suite("066m Binary MiB memory accounting architecture checks", .tags(.task066m, .reqEfficiency))
struct MemoryAccountingArchitectureTests {
    @Test("@task-066m @REQ-EFFICIENCY A1 DecisionContract MiB sources pass PURE-01 analyzer")
    func decisionContractMiBSourcesPassPure01Analyzer() throws {
        let script = """
            import pathlib, sys
            sys.path.insert(0, "tools")
            from lib.source_checks import check_swift_purity_source
            files = [
                "Sources/DecisionContract/MemoryAccounting.swift",
                "Sources/DecisionContract/MemoryContractValidator.swift",
                "Sources/DecisionContract/RuntimeEnvelope.swift",
            ]
            errors = []
            for rel in files:
                errors.extend(check_swift_purity_source(rel, pathlib.Path(rel).read_text("utf-8")))
            if errors:
                print("\\n".join(errors), file=sys.stderr)
                sys.exit(1)
            """
        let check = try RepositoryFixture.run(
            "/usr/bin/python3",
            arguments: ["-c", script],
            in: RepositoryFixture.repoRoot
        )
        #expect(check.status == 0, "\(check.combinedOutput)")
    }

    @Test("@task-066m @REQ-EFFICIENCY A2 canonical profiles schema passes MiB validator")
    func canonicalProfilesSchemaPassesMiBValidator() {
        let yaml = ProfileMemoryBudget.canonicalProfilesYAMLFragment()
        #expect(MemoryContractValidator.validateProfilesYAML(yaml).isEmpty)
    }

    @Test("@task-066m @REQ-EFFICIENCY default R1 profile memory budgets match ADR-0072 caps")
    func defaultR1ProfileMemoryBudgetsMatchADR0072Caps() {
        let ios = ProfileMemoryBudget.iosDecision
        #expect(ios.peakFootprintCapKey == "peak_handler_footprint_mib")
        #expect(ios.peakFootprintCapMiB == 124)
        #expect(ios.kernelLimitMiB == MiB(180.0))
        #expect(ios.realLoadQualificationPeakMaxMiB == 115)
        #expect(ios.modelArtifactCapMiB == 572)

        let mac = ProfileMemoryBudget.macosDecision
        #expect(mac.peakFootprintCapKey == "peak_service_footprint_mib")
        #expect(mac.peakFootprintCapMiB == 730)
        #expect(mac.kernelLimitMiB == MiB(1000.0))
        #expect(mac.realLoadQualificationPeakMaxMiB == nil)
        #expect(mac.modelArtifactCapMiB == 858)
    }

    @Test(
        "@task-066m @REQ-EFFICIENCY A2 bench JSON report emits MiB-only fields for profile",
        arguments: ModelProfileKind.allCases
    )
    func benchJSONReportEmitsExclusivelyMiBFields(profile: ModelProfileKind) {
        let sampleBytes: UInt64 = profile == .iosDecision ? 113_130_906 : 235_824_742
        let report = MemoryBudgetReport(
            peakBytes: sampleBytes,
            budget: ProfileMemoryBudget.defaultR1(for: profile)
        )

        let json = report.renderJSON()
        #expect(MemoryContractValidator.validateBenchJSONReport(json).isEmpty)
    }

    @Test("@task-066m @REQ-EFFICIENCY A2 bench Markdown report emits MiB-only columns and units")
    func benchMarkdownReportEmitsExclusivelyMiBUnits() {
        let reports = [
            MemoryBudgetReport(peakBytes: 113_130_906, budget: .iosDecision),
            MemoryBudgetReport(peakBytes: 235_824_742, budget: .macosDecision),
        ]

        let markdown = MemoryBudgetReport.renderMarkdownTable(reports)
        #expect(MemoryContractValidator.validateBenchMarkdownReport(markdown).isEmpty)
    }
}
