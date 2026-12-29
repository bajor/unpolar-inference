import BasalRuntime
import DecisionContract
import Foundation

private final class QualMetalXPCService: NSObject, MacOSQualXPCProtocol, Sendable {
    private static let stockPicoTokenizerSHA256 = SHA256Digest(
        rawValue: "b6d27c11283798debbfbcb1bd3bbdbcebac6c9b20d0be0c5b79231c97de97501"
    )!
    private static let stockPicoTokenizerBytes: UInt64 = 19_989_493
    private let executor = QualificationBasalExecutor()

    func execute(requestJSON: String, reply: @escaping (String) -> Void) {
        let message = parseRequest(requestJSON)
        let command = message["command"] as? String ?? "ping"
        let runIndex = (message["run_index"] as? NSNumber)?.intValue ?? 1
        let nUbatch = (message["n_ubatch"] as? NSNumber)?.intValue ?? 128
        let repetitions = (message["repetitions"] as? NSNumber)?.intValue ?? 5
        let elapsedSeconds = (message["elapsed_seconds"] as? NSNumber)?.intValue ?? 0
        let runDecode = (message["run_decode"] as? Bool) ?? false

        let processRole = "macos_persistent_xpc_from_appex"
        guard let resourceURL = Bundle.main.resourceURL else {
            reply(encodeJSON(["status": "error", "error": "missing_resource_url"]))
            return
        }
        let fixturesURL = resourceURL.appendingPathComponent("qualification-fixtures.json")
        let config = QualificationRunConfig(
            profile: .macosDecision,
            slice: .macosArm64,
            processRole: processRole,
            modelDirectoryURL: resourceURL,
            ggufFilename: "basal-omni-pico-Q8_0.gguf",
            tokenizerFilename: "tokenizer.json",
            expectedTokenizerSHA256: Self.stockPicoTokenizerSHA256,
            expectedTokenizerBytes: Self.stockPicoTokenizerBytes,
            fixturesURL: fixturesURL,
            nCtx: 2048,
            nBatch: 512,
            nUbatch: nUbatch,
            nThreads: 4,
            nSeqMax: 2,
            nOutputsMax: 2,
            repetitions: repetitions
        )

        var output: [String: Any]
        switch command {
        case "ping":
            output = executor.runPing(processRole: processRole)
        case "shader_check":
            output = [
                "status": "ok",
                "pid": Int(getpid()),
                "processRole": processRole,
                "shader_check": MacOSMetalShaderCheck.verifyInSandbox(),
            ]
        case "qualify_case":
            let shaderCheck = MacOSMetalShaderCheck.verifyInSandbox()
            output = executor.runQualifyCase(
                config: config,
                runIndex: runIndex,
                includeGPUStats: true
            )
            output["shader_check"] = shaderCheck
        case "qualify_start":
            let shaderCheck = MacOSMetalShaderCheck.verifyInSandbox()
            output = executor.runQualifyStart(
                config: config,
                runIndex: runIndex,
                includeGPUStats: true
            )
            output["shader_check"] = shaderCheck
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
        case "placement_pass":
            output = executor.runPlacementPass(config: config)
        case "tokenizer_mismatch":
            output = executor.runTokenizerMismatchCheck(config: config)
        case "state_reuse_check":
            output = executor.runStateReuseCheck(config: config)
        case "session_start":
            output = executor.runSessionStart(config: config)
        case "session_sample":
            output = executor.runSessionSample(
                elapsedSeconds: elapsedSeconds,
                runDecode: runDecode,
                fixturesURL: fixturesURL
            )
        case "session_unload":
            output = executor.runSessionUnload()
        default:
            output = ["status": "error", "error": "unknown_command:\(command)"]
        }
        reply(encodeJSON(output))
    }

    private func parseRequest(_ raw: String) -> [String: Any] {
        guard let data = raw.data(using: .utf8),
            let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return [:]
        }
        return obj
    }

    private func encodeJSON(_ dict: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]),
            let text = String(data: data, encoding: .utf8)
        else {
            return "{\"status\":\"error\",\"error\":\"json_encode_failed\"}"
        }
        return text
    }
}

private final class QualMetalXPCDelegate: NSObject, NSXPCListenerDelegate, Sendable {
    private let service = QualMetalXPCService()

    func listener(
        _ listener: NSXPCListener,
        shouldAcceptNewConnection newConnection: NSXPCConnection
    ) -> Bool {
        newConnection.exportedInterface = NSXPCInterface(with: MacOSQualXPCProtocol.self)
        newConnection.exportedObject = service
        newConnection.resume()
        return true
    }
}

@main
private enum QualMetalXPCMain {
    static func main() {
        let delegate = QualMetalXPCDelegate()
        let listener = NSXPCListener.service()
        listener.delegate = delegate
        listener.resume()
    }
}
