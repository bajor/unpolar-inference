import DecisionContract
import Foundation
import Testing

@Suite("066m Binary MiB memory accounting architecture checks", .tags(.task066m, .reqEfficiency))
struct MemoryAccountingArchitectureTests {
    @Test(
        "@task-066m @REQ-EFFICIENCY A1 DecisionContract MiB sources pass PURE-01 with zero imports")
    func decisionContractMiBSourcesPassPure01WithZeroImports() throws {
        let pureFiles = [
            "Sources/DecisionContract/MemoryAccounting.swift",
            "Sources/DecisionContract/MemoryContractValidator.swift",
        ]
        for relPath in pureFiles {
            let fileURL = RepositoryFixture.repoRoot.appendingPathComponent(relPath)
            let source = try String(contentsOf: fileURL, encoding: .utf8)
            let hasImport = source.split(separator: "\n").contains {
                $0.trimmingCharacters(in: .whitespaces).hasPrefix("import ")
            }
            #expect(!hasImport, "\(relPath) must declare zero module imports")
        }

        let check = try RepositoryFixture.runInference(
            ["check-purity"],
            in: RepositoryFixture.repoRoot
        )
        #expect(check.status == 0, "\(check.combinedOutput)")
    }

    @Test("@task-066m @REQ-EFFICIENCY A2 canonical profiles schema emits exclusively _mib keys")
    func canonicalProfilesSchemaEmitsExclusivelyMiBKeys() {
        let yaml = ProfileMemoryBudget.canonicalProfilesYAMLFragment()
        #expect(MemoryContractValidator.validateProfilesYAML(yaml).isEmpty)
        #expect(yaml.contains("peak_handler_footprint_mib: 124"))
        #expect(yaml.contains("kernel_limit_mib: 180.0"))
        #expect(yaml.contains("real_load_qualification_peak_max_mib: 115"))
        #expect(yaml.contains("model_artifact_mib: 572"))
        #expect(yaml.contains("peak_service_footprint_mib: 730"))
        #expect(yaml.contains("kernel_limit_mib: 1000.0"))
        #expect(yaml.contains("model_artifact_mib: 858"))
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
