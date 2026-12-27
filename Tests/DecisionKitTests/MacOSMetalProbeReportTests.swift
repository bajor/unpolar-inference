import Foundation
import Testing

@Suite("069p sandboxed macOS Metal probe report checks", .tags(.task069p, .reqEfficiency))
struct MacOSMetalProbeReportTests {
    private static let reportRelativePath =
        "docs/measurements/2026-12-27-macos-appex-metal-probe/report.json"

    @Test("@task-069p @REQ-EFFICIENCY A1 committed report passes deterministic evaluator")
    func committedReportPassesEvaluator() throws {
        let check = try RepositoryFixture.run(
            "/usr/bin/python3",
            arguments: [
                "bench/macos-metal-probe/evaluate_probe.py",
                "--report",
                Self.reportRelativePath,
            ],
            in: RepositoryFixture.repoRoot
        )
        #expect(check.status == 0, "\(check.combinedOutput)")
    }

    @Test("@task-069p @REQ-EFFICIENCY B1 B2 committed verdicts satisfy stop conditions and handoff")
    func committedReportRecordsValidVerdicts() throws {
        let reportURL = RepositoryFixture.repoRoot.appendingPathComponent(Self.reportRelativePath)
        let data = try Data(contentsOf: reportURL)
        let report = try #require(
            JSONSerialization.jsonObject(with: data) as? [String: Any]
        )

        #expect(report["task_id"] as? String == "069p")
        #expect(report["hardware_model"] as? String == "Mac16,12")
        #expect(report["probe_git_dirty"] as? Bool == false)

        let wired = try #require(report["wired_memory_verdict"] as? [String: Any])
        #expect(wired["macos_xpc_cap_mib"] as? Double == 730.0)
        #expect(wired["default_xpc_pid_persisted_200s"] as? Bool == true)
        #expect(wired["opt_out_xpc_pid_persisted_200s"] as? Bool == true)
        let defaultPeak = try #require(wired["default_peak_footprint_mib"] as? Double)
        let optOutPeak = try #require(wired["opt_out_peak_footprint_mib"] as? Double)
        #expect(defaultPeak > 0.0 && defaultPeak <= 730.0)
        #expect(optOutPeak > 0.0 && optOutPeak <= 730.0)
        #expect(wired["residency_set_opt_out_required"] as? Bool == true)
        #expect(wired["selected_variant_for_069"] as? String == "no-residency")

        let gpu = try #require(report["gpu_signal_verdict"] as? [String: Any])
        #expect(gpu["selected_perf08_signal"] as? String == "mtl_command_buffer_gpu_time")
        let decodeMtlMs = try #require(gpu["decode_mtl_gpu_time_ms"] as? Double)
        #expect(decodeMtlMs > 0.0)
        let optOutDecodeMtlMs = try #require(gpu["opt_out_decode_mtl_gpu_time_ms"] as? Double)
        #expect(optOutDecodeMtlMs > 0.0)
        #expect(gpu["idle_pre_decode_mtl_gpu_time_ms"] as? Double == 0.0)
        #expect(gpu["idle_post_decode_mtl_gpu_time_ms"] as? Double == 0.0)

        let shader = try #require(report["shader_compile_verdict"] as? [String: Any])
        let coldMs = try #require(shader["cold_pristine_cache_shader_compile_ms"] as? Double)
        #expect(coldMs > 0.0)
        let optOutSamples = try #require(
            shader["opt_out_warm_restart_total_ms_samples"] as? [Double]
        )
        #expect(optOutSamples.count == 3)
        #expect(shader["plan_b_precompiled_shaders_required"] as? Bool == false)
        let warmTotalMs = try #require(shader["warm_restart_total_ms"] as? Double)
        let warmMaxMs = try #require(shader["warm_restart_total_max_ms"] as? Double)
        #expect(warmTotalMs > 0.0 && warmTotalMs < 500.0)
        #expect(warmMaxMs > 0.0 && warmMaxMs < 500.0)

        let devices = try #require(report["device_list_verdict"] as? [String: Any])
        #expect(devices["explicit_metal_device_list_supported"] as? Bool == true)

        let xpc = try #require(report["xpc_sandbox_wiring_verdict"] as? [String: Any])
        #expect(xpc["app_xpc_from_appex_connected"] as? Bool == false)
        #expect(xpc["ext_xpc_from_appex_connected"] as? Bool == true)
        #expect(xpc["recommended_topology"] as? String == "ext_xpc")
    }
}
