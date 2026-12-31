import Foundation
import Testing

#if os(macOS)
    private struct ChartFixtureEntry {
        let recordedAt: String
        let commit: String
        let peakMiB: Double
        let decodeMS: Double
        let baselineDecode: Double?
        let outcome: String
    }

    private enum PerfChartsFixtureHelper {
        static func profilesYAML(iosPeakBound: Double, version: Int = 6) -> String {
            let peakStr = String(
                format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), iosPeakBound
            )
            return """
                schema: 1
                contract_version: \(version)
                profiles:
                  ios-decision:
                    model_artifact_mib: 572
                    engine_peak_mib:
                      value: \(peakStr)
                      cites: docs/measurements/2026-12-29-decision-runtime-qualification/report.json
                  macos-decision:
                    model_artifact_mib: 858
                    engine_peak_mib:
                      value: 245.19
                      cites: docs/measurements/2026-12-29-decision-runtime-qualification/report.json
                """
        }

        static func makeRepo(iosPeakBound: Double) throws -> URL {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("perf-charts-078a-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let profilesYAML = profilesYAML(iosPeakBound: iosPeakBound)
            for args in [
                ["init", "-b", "main"],
                ["config", "user.name", "Test Bot"],
                ["config", "user.email", "test@unpolar.invalid"],
            ] {
                let res = try RepositoryFixture.run("/usr/bin/git", arguments: args, in: root)
                try #require(res.status == 0, "\(res.combinedOutput)")
            }
            try RepositoryFixture.commitFile(
                "contract/profiles.yaml", content: profilesYAML, message: "Init", in: root
            )
            return root
        }

        static func revParseHead(in repo: URL) throws -> String {
            let res = try RepositoryFixture.run(
                "/usr/bin/git", arguments: ["rev-parse", "HEAD"], in: repo
            )
            try #require(res.status == 0, "\(res.combinedOutput)")
            return res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        private static func makeValues(_ spec: ChartFixtureEntry) -> [[String: Any]] {
            var decodeVal: [String: Any] = [
                "metric": "decode_ms", "statistic": "p95", "unit": "ms",
                "value": spec.decodeMS, "min_value": spec.decodeMS - 2.0,
                "max_value": spec.decodeMS + 2.0, "profile": "ios-decision",
                "workload": "bench:ios-qualification", "command": "bench ios",
                "threshold_pct": 5.0, "outcome": spec.outcome,
            ]
            if let base = spec.baselineDecode { decodeVal["baseline_value"] = base }
            let peakVal: [String: Any] = [
                "metric": "engine_peak_mib", "statistic": "peak", "unit": "MiB",
                "value": spec.peakMiB, "min_value": spec.peakMiB - 0.1,
                "max_value": spec.peakMiB, "profile": "ios-decision",
                "workload": "bench:ios-qualification", "command": "bench ios",
                "threshold_pct": 1.0, "outcome": spec.outcome,
            ]
            return [peakVal, decodeVal]
        }

        static func writeEntry(_ spec: ChartFixtureEntry, in repo: URL) throws {
            let stamp = spec.recordedAt.replacingOccurrences(of: ":", with: "")
                .replacingOccurrences(of: "T", with: "-")
            let fileName = "\(stamp)-floor-mobile-\(spec.commit.prefix(7)).json"
            let entry: [String: Any] = [
                "schema": 1, "record_id": fileName.replacingOccurrences(of: ".json", with: ""),
                "recorded_at_utc": spec.recordedAt, "measured_commit": spec.commit,
                "code_tree_hash": "sha256:" + String(repeating: "a", count: 64),
                "device_or_host": "floor-mobile", "build": "ios-cpu-blas",
                "os_version": ["name": "iPadOS", "version": "27.2.1", "build": "24B156"],
                "tool_versions": ["swift": "6.3.3"], "outcome": spec.outcome,
                "values": makeValues(spec),
            ]
            let historyDir = repo.appendingPathComponent(
                "docs/measurements/history", isDirectory: true)
            try FileManager.default.createDirectory(
                at: historyDir, withIntermediateDirectories: true)
            let data = try JSONSerialization.data(
                withJSONObject: entry, options: [.prettyPrinted, .sortedKeys]
            )
            try data.write(to: historyDir.appendingPathComponent(fileName))
        }

        static func runCharts(
            repo: URL,
            chartsDir: URL,
            check: Bool = false
        ) throws -> CommandResult {
            let bin = try RepositoryFixture.perfChartsBinaryPath()
            let historyDir = repo.appendingPathComponent(
                "docs/measurements/history", isDirectory: true)
            var args = [
                "--repo-root", repo.path, "--history-dir", historyDir.path,
                "--charts-dir", chartsDir.path,
            ]
            if check { args.append("--check") }
            return try RepositoryFixture.run(bin, arguments: args, in: repo)
        }

        static func collectFiles(in directory: URL) throws -> [String: Data] {
            var found: [String: Data] = [:]
            let base = directory.standardizedFileURL.path
            let enumerator = try #require(
                FileManager.default.enumerator(
                    at: directory, includingPropertiesForKeys: [.isRegularFileKey],
                    options: [.skipsHiddenFiles]
                )
            )
            for case let url as URL in enumerator {
                let vals = try url.resourceValues(forKeys: [.isRegularFileKey])
                guard vals.isRegularFile == true else { continue }
                let full = url.standardizedFileURL.path
                let rel =
                    full.hasPrefix(base + "/")
                    ? String(full.dropFirst(base.count + 1)) : url.lastPathComponent
                found[rel] = try Data(contentsOf: url)
            }
            return found
        }

        static func setupTwoCommitHistory(in repo: URL) throws -> (String, String) {
            let commit1 = try revParseHead(in: repo)
            let tagRes = try RepositoryFixture.run(
                "/usr/bin/git", arguments: ["tag", "-a", "v6.0.0", "-m", "v6.0.0", commit1],
                in: repo
            )
            try #require(tagRes.status == 0, "\(tagRes.combinedOutput)")
            try RepositoryFixture.commitFile(
                "Sources/Engine.swift", content: "public enum Engine { public static let v = 2 }\n",
                message: "Second commit", in: repo
            )
            let commit2 = try revParseHead(in: repo)
            try writeEntry(
                ChartFixtureEntry(
                    recordedAt: "2026-12-30T10:00:00Z", commit: commit1,
                    peakMiB: 106.50, decodeMS: 180.0, baselineDecode: nil, outcome: "pass"
                ), in: repo
            )
            try writeEntry(
                ChartFixtureEntry(
                    recordedAt: "2026-12-30T11:00:00Z", commit: commit2,
                    peakMiB: 107.20, decodeMS: 205.0, baselineDecode: 180.0, outcome: "pass"
                ), in: repo
            )
            return (commit1, commit2)
        }
    }

    @Suite(
        "078a perf-charts deterministic SVG rendering and HIST-02 (B4, B5, A1)", .tags(.task078a))
    struct PerfChartsTests {
        @Test("@task-078a B4 two renders are byte-identical with axis, unit, tags, and noise band")
        func twoRendersAreByteIdenticalAndRenderAxisUnitAndTags() throws {
            let tempRoot = try PerfChartsFixtureHelper.makeRepo(iosPeakBound: 108.41)
            defer { try? FileManager.default.removeItem(at: tempRoot) }
            let (commit1, commit2) = try PerfChartsFixtureHelper.setupTwoCommitHistory(in: tempRoot)

            let charts1 = tempRoot.appendingPathComponent("charts-1", isDirectory: true)
            let charts2 = tempRoot.appendingPathComponent("charts-2", isDirectory: true)
            #expect(
                try PerfChartsFixtureHelper.runCharts(repo: tempRoot, chartsDir: charts1).status
                    == 0)
            #expect(
                try PerfChartsFixtureHelper.runCharts(repo: tempRoot, chartsDir: charts2).status
                    == 0)

            let files1 = try PerfChartsFixtureHelper.collectFiles(in: charts1)
            #expect(files1 == (try PerfChartsFixtureHelper.collectFiles(in: charts2)))
            #expect(files1.keys.contains("README.md"))
            #expect(files1.keys.contains("ios-decision/engine_peak_mib.svg"))

            let decodeData = try #require(files1["ios-decision/decode_ms.svg"])
            let decodeSVG = try #require(String(bytes: decodeData, encoding: .utf8))
            let idx1 = try #require(
                decodeSVG.range(of: "data-commit=\"\(commit1.prefix(7))\"")?.lowerBound
            )
            let idx2 = try #require(
                decodeSVG.range(of: "data-commit=\"\(commit2.prefix(7))\"")?.lowerBound
            )
            #expect(idx1 < idx2)
            #expect(decodeSVG.contains("data-unit=\"ms\""))
            #expect(decodeSVG.contains("data-release-tag=\"v6.0.0\""))
            #expect(decodeSVG.contains("class=\"noise-band\""))
            #expect(decodeSVG.contains("data-above-noise-band=\"true\""))
        }

        @Test("@task-078a B5 hand-edited chart fails HIST-02 naming the chart")
        func handEditedChartFailsHist02NamingChart() throws {
            let tempRoot = try PerfChartsFixtureHelper.makeRepo(iosPeakBound: 108.41)
            defer { try? FileManager.default.removeItem(at: tempRoot) }
            let commit = try PerfChartsFixtureHelper.revParseHead(in: tempRoot)
            try PerfChartsFixtureHelper.writeEntry(
                ChartFixtureEntry(
                    recordedAt: "2026-12-30T10:00:00Z", commit: commit,
                    peakMiB: 106.50, decodeMS: 180.0, baselineDecode: nil, outcome: "pass"
                ), in: tempRoot
            )

            let chartsDir = tempRoot.appendingPathComponent(
                "docs/measurements/charts", isDirectory: true)
            #expect(
                try PerfChartsFixtureHelper.runCharts(repo: tempRoot, chartsDir: chartsDir).status
                    == 0)
            #expect(
                try PerfChartsFixtureHelper.runCharts(
                    repo: tempRoot, chartsDir: chartsDir, check: true
                )
                .status == 0
            )

            let peakURL = chartsDir.appendingPathComponent("ios-decision/engine_peak_mib.svg")
            let edited = try String(contentsOf: peakURL, encoding: .utf8) + "<!-- hand-edited -->\n"
            try edited.write(to: peakURL, atomically: true, encoding: .utf8)

            let failCheck = try PerfChartsFixtureHelper.runCharts(
                repo: tempRoot, chartsDir: chartsDir, check: true
            )
            #expect(failCheck.status != 0)
            #expect(failCheck.combinedOutput.contains("ios-decision/engine_peak_mib.svg"))
        }

        @Test(
            "@task-078a A1 engine peak chart draws contract/profiles.yaml bound with zero product budgets"
        )
        func enginePeakChartUsesContractBoundWithoutProductBudgets() throws {
            let tempRoot = try PerfChartsFixtureHelper.makeRepo(iosPeakBound: 109.75)
            defer { try? FileManager.default.removeItem(at: tempRoot) }
            let commit = try PerfChartsFixtureHelper.revParseHead(in: tempRoot)
            try PerfChartsFixtureHelper.writeEntry(
                ChartFixtureEntry(
                    recordedAt: "2026-12-30T10:00:00Z", commit: commit,
                    peakMiB: 107.10, decodeMS: 180.0, baselineDecode: nil, outcome: "pass"
                ), in: tempRoot
            )

            let chartsDir = tempRoot.appendingPathComponent(
                "docs/measurements/charts", isDirectory: true)
            #expect(
                try PerfChartsFixtureHelper.runCharts(repo: tempRoot, chartsDir: chartsDir).status
                    == 0)

            let peakSVG = try String(
                contentsOf: chartsDir.appendingPathComponent("ios-decision/engine_peak_mib.svg"),
                encoding: .utf8
            )
            #expect(peakSVG.contains("data-limit=\"109.75\""))
            #expect(peakSVG.contains("data-limit-source=\"contract/profiles.yaml\""))
            for forbidden in ["124 MiB", "115 MiB", "180 MiB", "730 MiB", "5000 ms", "5,000 ms"] {
                #expect(!peakSVG.contains(forbidden))
            }
        }

        @Test(
            "@task-078a A1 per-commit contract limits and evidence-commit release tags render accurately"
        )
        func perCommitLimitsAndEvidenceCommitTagsRenderAccurately() throws {
            let tempRoot = try PerfChartsFixtureHelper.makeRepo(iosPeakBound: 108.00)
            defer { try? FileManager.default.removeItem(at: tempRoot) }
            let commit1 = try PerfChartsFixtureHelper.revParseHead(in: tempRoot)
            try PerfChartsFixtureHelper.writeEntry(
                ChartFixtureEntry(
                    recordedAt: "2026-12-30T10:00:00Z", commit: commit1,
                    peakMiB: 108.50, decodeMS: 180.0, baselineDecode: nil, outcome: "pass"
                ), in: tempRoot
            )
            // Commit evidence-only commit and tag THAT evidence commit (production two-commit flow).
            let addRes = try RepositoryFixture.run(
                "/usr/bin/git", arguments: ["add", "docs/measurements/history"], in: tempRoot
            )
            try #require(addRes.status == 0, "\(addRes.combinedOutput)")
            let evCommit = try RepositoryFixture.run(
                "/usr/bin/git", arguments: ["commit", "-m", "Evidence commit 1"], in: tempRoot
            )
            try #require(evCommit.status == 0, "\(evCommit.combinedOutput)")
            let tagRes = try RepositoryFixture.run(
                "/usr/bin/git", arguments: ["tag", "-a", "v6.1.0", "-m", "v6.1.0", "HEAD"],
                in: tempRoot
            )
            try #require(tagRes.status == 0, "\(tagRes.combinedOutput)")

            try RepositoryFixture.commitFile(
                "contract/profiles.yaml",
                content: PerfChartsFixtureHelper.profilesYAML(iosPeakBound: 110.00, version: 7),
                message: "Raise bound", in: tempRoot
            )
            let commit2 = try PerfChartsFixtureHelper.revParseHead(in: tempRoot)
            try PerfChartsFixtureHelper.writeEntry(
                ChartFixtureEntry(
                    recordedAt: "2026-12-30T11:00:00Z", commit: commit2,
                    peakMiB: 109.20, decodeMS: 182.0, baselineDecode: 180.0, outcome: "pass"
                ), in: tempRoot
            )

            let chartsDir = tempRoot.appendingPathComponent(
                "docs/measurements/charts", isDirectory: true)
            #expect(
                try PerfChartsFixtureHelper.runCharts(repo: tempRoot, chartsDir: chartsDir).status
                    == 0)
            let peakSVG = try String(
                contentsOf: chartsDir.appendingPathComponent("ios-decision/engine_peak_mib.svg"),
                encoding: .utf8
            )
            #expect(peakSVG.contains("data-release-tag=\"v6.1.0\""))
            #expect(peakSVG.contains("data-commit=\"\(commit1.prefix(7))\""))
            #expect(peakSVG.contains("data-outcome=\"fail\""))
            #expect(peakSVG.contains("<polyline fill=\"none\" stroke=\"#dc2626\""))
        }

        @Test(
            "@task-078a HIST-02 resolves contract/profiles.yaml limits via code_tree_hash after rebase-merge"
        )
        func resolvesContractLimitsViaCodeTreeHashAfterRebaseMerge() throws {
            let tempRoot = try PerfChartsFixtureHelper.makeRepo(iosPeakBound: 110.00)
            defer { try? FileManager.default.removeItem(at: tempRoot) }
            let treeHashProc = try RepositoryFixture.run(
                "/usr/bin/python3",
                arguments: [
                    "-c",
                    "import hashlib, subprocess, sys; "
                        + "raw = subprocess.check_output(['git', '-C', sys.argv[1], 'ls-tree', '-r', '-z', 'HEAD']); "
                        + "rows = sorted(x.decode() for x in raw.split(b'\\0') if x); "
                        + "print('sha256:' + hashlib.sha256('\\n'.join(rows).encode()).hexdigest())",
                    tempRoot.path,
                ],
                in: tempRoot
            )
            try #require(treeHashProc.status == 0, "\(treeHashProc.combinedOutput)")
            let treeHash = treeHashProc.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            let historyDir = tempRoot.appendingPathComponent(
                "docs/measurements/history", isDirectory: true)
            try FileManager.default.createDirectory(
                at: historyDir, withIntermediateDirectories: true)
            let json = """
                {"schema":1,"record_id":"2026-12-31-090000Z-floor-mobile-ddddddd",\
                "recorded_at_utc":"2026-12-31T09:00:00Z",\
                "measured_commit":"\(String(repeating: "d", count: 40))",\
                "code_tree_hash":"\(treeHash)","device_or_host":"floor-mobile",\
                "build":"ios-cpu-blas","outcome":"pass",\
                "os_version":{"name":"iPadOS","version":"27.2.1","build":"24B156"},\
                "tool_versions":{"swift":"6.3.3"},\
                "values":[{"metric":"artifact_bytes","statistic":"exact","unit":"bytes",\
                "value":575628192,"profile":"ios-decision","workload":"bench:ios-qualification",\
                "command":"bench ios","threshold_pct":0.0,"outcome":"pass"}]}
                """
            try Data(json.utf8).write(
                to: historyDir.appendingPathComponent(
                    "2026-12-31-090000Z-floor-mobile-ddddddd.json"))
            let chartsDir = tempRoot.appendingPathComponent(
                "docs/measurements/charts", isDirectory: true)
            let render = try PerfChartsFixtureHelper.runCharts(repo: tempRoot, chartsDir: chartsDir)
            #expect(render.status == 0, "\(render.combinedOutput)")
            let artifactSVG = try String(
                contentsOf: chartsDir.appendingPathComponent("ios-decision/artifact_bytes.svg"),
                encoding: .utf8
            )
            #expect(artifactSVG.contains("data-limit=\"599785472\""))
            #expect(artifactSVG.contains("data-limit-source=\"contract/profiles.yaml\""))
        }
    }
#endif
