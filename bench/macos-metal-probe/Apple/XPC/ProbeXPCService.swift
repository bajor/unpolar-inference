import Foundation

private final class ProbeXPCService: NSObject, MacOSMetalProbeXPCProtocol, Sendable {
    func ping(reply: @escaping (String) -> Void) {
        let bundleID = Bundle.main.bundleIdentifier ?? "unknown"
        let role = bundleID.hasSuffix(".ExtXPC") ? "xpc_in_appex" : "xpc_in_app"
        let hasContainer = ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil
        let payload: [String: Any] = [
            "status": "ok",
            "pid": Int(getpid()),
            "bundle_id": bundleID,
            "process_role": role,
            "sandbox_container_present": hasContainer,
        ]
        reply(encodeJSON(payload))
    }

    func runProbe(
        variant: String,
        deviceMode: String,
        idleHoldSeconds: Int32,
        runPlacementPass: Bool,
        reply: @escaping (String) -> Void
    ) {
        guard let modelURL = Bundle.main.url(
            forResource: "basal-omni-pico-Q8_0",
            withExtension: "gguf"
        ) else {
            reply(encodeJSON(["status": "error", "error": "bundled_model_missing"]))
            return
        }
        let bundleID = Bundle.main.bundleIdentifier ?? "unknown"
        let role = bundleID.hasSuffix(".ExtXPC") ? "xpc_in_appex" : "xpc_in_app"
        let modelPath = modelURL.path
        var rawJSON: UnsafeMutablePointer<CChar>?
        let status: Int32 = modelPath.withCString { modelPtr in
            variant.withCString { variantPtr in
                deviceMode.withCString { modePtr in
                    role.withCString { rolePtr in
                        bundleID.withCString { bundlePtr in
                            var config = UnpolarMetalProbeConfig(
                                model_path: modelPtr,
                                variant_name: variantPtr,
                                device_mode: modePtr,
                                process_role: rolePtr,
                                bundle_id: bundlePtr,
                                idle_hold_seconds: idleHoldSeconds,
                                run_placement_pass: runPlacementPass
                            )
                            return unpolar_run_metal_probe(&config, &rawJSON)
                        }
                    }
                }
            }
        }
        defer {
            if let rawJSON {
                unpolar_free_probe_json(rawJSON)
            }
        }
        if let rawJSON {
            reply(String(cString: rawJSON))
        } else {
            reply(encodeJSON(["status": "error", "error": "probe_returned_null", "code": Int(status)]))
        }
    }

    func sessionStart(
        variant: String,
        deviceMode: String,
        runPlacementPass: Bool,
        reply: @escaping (String) -> Void
    ) {
        guard let modelURL = Bundle.main.url(
            forResource: "basal-omni-pico-Q8_0",
            withExtension: "gguf"
        ) else {
            reply(encodeJSON(["status": "error", "error": "bundled_model_missing"]))
            return
        }
        let bundleID = Bundle.main.bundleIdentifier ?? "unknown"
        let role = bundleID.hasSuffix(".ExtXPC") ? "xpc_in_appex" : "xpc_in_app"
        let modelPath = modelURL.path
        var rawJSON: UnsafeMutablePointer<CChar>?
        let status: Int32 = modelPath.withCString { modelPtr in
            variant.withCString { variantPtr in
                deviceMode.withCString { modePtr in
                    role.withCString { rolePtr in
                        bundleID.withCString { bundlePtr in
                            var config = UnpolarMetalProbeConfig(
                                model_path: modelPtr,
                                variant_name: variantPtr,
                                device_mode: modePtr,
                                process_role: rolePtr,
                                bundle_id: bundlePtr,
                                idle_hold_seconds: 0,
                                run_placement_pass: runPlacementPass
                            )
                            return unpolar_probe_session_start(&config, &rawJSON)
                        }
                    }
                }
            }
        }
        defer {
            if let rawJSON {
                unpolar_free_probe_json(rawJSON)
            }
        }
        if let rawJSON {
            reply(String(cString: rawJSON))
        } else {
            reply(encodeJSON(["status": "error", "error": "session_start_null", "code": Int(status)]))
        }
    }

    func sessionSample(elapsedSeconds: Int32, reply: @escaping (String) -> Void) {
        var rawJSON: UnsafeMutablePointer<CChar>?
        let status = unpolar_probe_session_sample(elapsedSeconds, &rawJSON)
        defer {
            if let rawJSON {
                unpolar_free_probe_json(rawJSON)
            }
        }
        if let rawJSON {
            reply(String(cString: rawJSON))
        } else {
            reply(encodeJSON(["status": "error", "error": "session_sample_null", "code": Int(status)]))
        }
    }

    func sessionUnload(reply: @escaping (String) -> Void) {
        var rawJSON: UnsafeMutablePointer<CChar>?
        let status = unpolar_probe_session_unload(&rawJSON)
        defer {
            if let rawJSON {
                unpolar_free_probe_json(rawJSON)
            }
        }
        if let rawJSON {
            reply(String(cString: rawJSON))
        } else {
            reply(encodeJSON(["status": "error", "error": "session_unload_null", "code": Int(status)]))
        }
    }

    private func encodeJSON(_ dict: [String: Any]) -> String {
        guard
            let data = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]),
            let text = String(data: data, encoding: .utf8)
        else {
            return "{\"status\":\"error\",\"error\":\"encoding_failed\"}"
        }
        return text
    }
}

private final class ProbeXPCServiceDelegate: NSObject, NSXPCListenerDelegate, Sendable {
    private let service = ProbeXPCService()

    func listener(
        _ listener: NSXPCListener,
        shouldAcceptNewConnection newConnection: NSXPCConnection
    ) -> Bool {
        newConnection.exportedInterface = NSXPCInterface(with: MacOSMetalProbeXPCProtocol.self)
        newConnection.exportedObject = service
        newConnection.resume()
        return true
    }
}

@main
private enum ProbeXPCMain {
    static func main() {
        let delegate = ProbeXPCServiceDelegate()
        let listener = NSXPCListener.service()
        listener.delegate = delegate
        listener.resume()
    }
}
