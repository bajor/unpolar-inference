import BasalRuntime
import BenchBundledModel
import DecisionContract
import Foundation
import SafariServices

final class SafariWebExtensionHandler: NSObject, NSExtensionRequestHandling {
    private static let picotTokenizerSHA256 = SHA256Digest(
        rawValue: "09cd1dc3b7e0505f49b131995b459c7426f91c0cae0a9a606a766a6b9d21ce72"
    )!
    private static let picotTokenizerBytes: UInt64 = 1_365_219
    private static let appGroupID = "group.org.unpolar.HandlerMemoryProbe"
    private static let sharedExecutor = QualificationBasalExecutor()

    func beginRequest(with context: NSExtensionContext) {
        let item = context.inputItems.first as? NSExtensionItem
        let message = item?.userInfo?[SFExtensionMessageKey] as? [String: Any] ?? [:]
        let command = message["command"] as? String ?? "ping"
        let runIndex = (message["run_index"] as? NSNumber)?.intValue ?? 1
        let repetitions = (message["repetitions"] as? NSNumber)?.intValue ?? 3
        let freshPIDExit = (message["fresh_pid_exit"] as? Bool) ?? false
        let resultFile = message["result_file"] as? String
        let executor = Self.sharedExecutor

        let processRole = "safari_web_extension_handler"
        let modelBundle = Bundle(for: BenchBundledModelMarker.self)
        guard let resourceURL = modelBundle.resourceURL else {
            finish(
                context: context,
                payload: ["status": "error", "error": "missing_bundled_model_framework_resources"],
                resultFile: resultFile,
                freshPIDExit: false
            )
            return
        }
        let fixturesURL = resourceURL.appendingPathComponent("qualification-fixtures.json")
        let config = QualificationRunConfig(
            profile: .iosDecision,
            slice: .iosArm64,
            processRole: processRole,
            modelDirectoryURL: resourceURL,
            ggufFilename: "pico-t-Q8_0.gguf",
            tokenizerFilename: "tokenizer.json",
            expectedTokenizerSHA256: Self.picotTokenizerSHA256,
            expectedTokenizerBytes: Self.picotTokenizerBytes,
            fixturesURL: fixturesURL,
            nCtx: 1024,
            nBatch: 512,
            nUbatch: 64,
            nThreads: 4,
            nSeqMax: 2,
            nOutputsMax: 2,
            repetitions: repetitions
        )

        var output: [String: Any]
        switch command {
        case "ping":
            output = executor.runPing(processRole: processRole)
        case "qualify_case":
            output = executor.runQualifyCase(
                config: config,
                runIndex: runIndex,
                includeGPUStats: false
            )
        case "qualify_start":
            output = executor.runQualifyStart(
                config: config,
                runIndex: runIndex,
                includeGPUStats: false
            )
        case "qualify_shape":
            let stateKey = message["state_key"] as? String ?? "median_pl"
            let fixtureProfile = message["fixture_profile"] as? String ?? "typical"
            let qCount = (message["question_count"] as? NSNumber)?.intValue ?? 1
            output = executor.runQualifyShape(
                stateKey: stateKey,
                fixtureProfile: fixtureProfile,
                questionCount: qCount,
                repetitions: repetitions
            )
        case "qualify_agreement":
            output = executor.runQualifyAgreement()
        case "qualify_finish":
            output = executor.runQualifyFinish()
        case "tokenizer_mismatch":
            output = executor.runTokenizerMismatchCheck(config: config)
        case "state_reuse_check":
            output = executor.runStateReuseCheck(config: config)
        default:
            output = ["status": "error", "error": "unknown_command:\(command)"]
        }
        output["invoked_via"] = "safari_web_extension"
        output["appex_bundle_id"] = Bundle.main.bundleIdentifier ?? "unknown"
        finish(
            context: context,
            payload: output,
            resultFile: resultFile,
            freshPIDExit: freshPIDExit
        )
    }

    private func finish(
        context: NSExtensionContext,
        payload: [String: Any],
        resultFile: String?,
        freshPIDExit: Bool
    ) {
        if let resultFile, !resultFile.isEmpty, !resultFile.contains("/") {
            writeToAppGroup(filename: resultFile, payload: payload)
        }
        let response = NSExtensionItem()
        response.userInfo = [SFExtensionMessageKey: payload]
        context.completeRequest(returningItems: [response]) { _ in
            if freshPIDExit {
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .milliseconds(350)) {
                    _exit(0)
                }
            }
        }
    }

    private func writeToAppGroup(filename: String, payload: [String: Any]) {
        let fm = FileManager.default
        guard let container = fm.containerURL(forSecurityApplicationGroupIdentifier: Self.appGroupID)
        else { return }
        let dir = container.appendingPathComponent("Library/Caches/qualify-078", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let target = dir.appendingPathComponent(filename)
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) {
            try? data.write(to: target, options: .atomic)
        }
    }
}
