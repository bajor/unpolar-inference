import Foundation
import SafariServices

private final class ReplyBox: @unchecked Sendable {
    private let lock = NSLock()
    private var completed = false
    private var payload: [String: Any]

    init(initial: [String: Any] = [:]) {
        self.payload = initial
    }

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if completed {
            return false
        }
        completed = true
        return true
    }

    func finish(with value: [String: Any]) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if completed {
            return false
        }
        completed = true
        payload = value
        return true
    }

    func finishError(_ message: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if completed {
            return false
        }
        completed = true
        payload["error"] = message
        return true
    }

    func snapshot() -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        return payload
    }
}

final class SafariWebExtensionHandler: NSObject, NSExtensionRequestHandling {
    private static let appXPCServiceName = "org.unpolar.MacOSMetalProbe.AppXPC"
    private static let extXPCServiceName = "org.unpolar.MacOSMetalProbe.ExtXPC"
    private static let sharedLock = NSLock()
    private nonisolated(unsafe) static var sharedConnection: NSXPCConnection?
    private nonisolated(unsafe) static var sharedServiceName: String?

    private static func persistentConnection(serviceName: String) -> NSXPCConnection {
        sharedLock.lock()
        defer { sharedLock.unlock() }
        if let existing = sharedConnection, sharedServiceName == serviceName {
            return existing
        }
        sharedConnection?.invalidate()
        let conn = NSXPCConnection(serviceName: serviceName)
        conn.remoteObjectInterface = NSXPCInterface(with: MacOSMetalProbeXPCProtocol.self)
        conn.invalidationHandler = {
            sharedLock.lock()
            if sharedServiceName == serviceName {
                sharedConnection = nil
                sharedServiceName = nil
            }
            sharedLock.unlock()
        }
        conn.resume()
        sharedConnection = conn
        sharedServiceName = serviceName
        return conn
    }

    func beginRequest(with context: NSExtensionContext) {
        let item = context.inputItems.first as? NSExtensionItem
        let message = item?.userInfo?[SFExtensionMessageKey] as? [String: Any] ?? [:]
        let command = message["command"] as? String ?? "xpc_wiring"

        switch command {
        case "xpc_wiring":
            handleXPCWiring(context: context)
        case "run_probe":
            handleRunProbe(message: message, context: context)
        case "session_start":
            handleSessionStart(message: message, context: context)
        case "session_sample":
            handleSessionSample(message: message, context: context)
        case "session_unload":
            handleSessionUnload(message: message, context: context)
        default:
            complete(
                context: context,
                payload: [
                    "status": "error",
                    "error": "unknown_command",
                    "command": command,
                    "appex_pid": Int(getpid()),
                ]
            )
        }
    }

    private func handleXPCWiring(context: NSExtensionContext) {
        let appResult = probeXPCPing(serviceName: Self.appXPCServiceName)
        let extResult = probeXPCPing(serviceName: Self.extXPCServiceName)
        let payload: [String: Any] = [
            "status": "ok",
            "invoked_via": "safari_web_extension",
            "appex_pid": Int(getpid()),
            "appex_bundle_id": Bundle.main.bundleIdentifier ?? "unknown",
            "appex_sandbox_container_present":
                ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil,
            "app_xpc_from_appex": appResult,
            "ext_xpc_from_appex": extResult,
        ]
        complete(context: context, payload: payload)
    }

    private func handleRunProbe(message: [String: Any], context: NSExtensionContext) {
        let target = message["target"] as? String ?? "ext_xpc"
        let variant = message["variant"] as? String ?? "default"
        let deviceMode = message["device_mode"] as? String ?? "metal_explicit"
        let idleHold = Int32((message["idle_hold_seconds"] as? NSNumber)?.intValue ?? 0)
        let runPlacement = (message["run_placement_pass"] as? Bool) ?? false

        if target == "appex" {
            let result = runDirectInAppex(
                variant: variant,
                deviceMode: deviceMode,
                idleHoldSeconds: idleHold,
                runPlacementPass: runPlacement
            )
            complete(context: context, payload: result)
            return
        }

        let serviceName = target == "app_xpc" ? Self.appXPCServiceName : Self.extXPCServiceName
        let result = runViaXPC(
            serviceName: serviceName,
            variant: variant,
            deviceMode: deviceMode,
            idleHoldSeconds: idleHold,
            runPlacementPass: runPlacement
        )
        complete(context: context, payload: result)
    }

    private func probeXPCPing(serviceName: String) -> [String: Any] {
        let semaphore = DispatchSemaphore(value: 0)
        let replyBox = ReplyBox()
        var output: [String: Any] = ["connected": false, "service_name": serviceName]

        let connection = NSXPCConnection(serviceName: serviceName)
        connection.remoteObjectInterface = NSXPCInterface(with: MacOSMetalProbeXPCProtocol.self)
        connection.invalidationHandler = {
            if replyBox.claim() {
                output["error"] = "xpc_invalidated"
                semaphore.signal()
            }
        }
        connection.resume()

        let proxy = connection.remoteObjectProxyWithErrorHandler { error in
            if replyBox.claim() {
                let nsErr = error as NSError
                output["error"] = nsErr.localizedDescription
                output["error_domain"] = nsErr.domain
                output["error_code"] = nsErr.code
                semaphore.signal()
            }
        } as? MacOSMetalProbeXPCProtocol

        proxy?.ping { rawJSON in
            if replyBox.claim() {
                output["connected"] = true
                if let data = rawJSON.data(using: .utf8),
                    let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                {
                    output["reply"] = parsed
                } else {
                    output["reply_raw"] = rawJSON
                }
                semaphore.signal()
            }
        }

        if semaphore.wait(timeout: .now() + .seconds(15)) == .timedOut {
            if replyBox.claim() {
                output["error"] = "xpc_ping_timeout"
            }
        }
        connection.invalidate()
        return output
    }

    private func runViaXPC(
        serviceName: String,
        variant: String,
        deviceMode: String,
        idleHoldSeconds: Int32,
        runPlacementPass: Bool
    ) -> [String: Any] {
        let semaphore = DispatchSemaphore(value: 0)
        let replyBox = ReplyBox()
        var output: [String: Any] = [
            "status": "error",
            "invoked_via": "safari_web_extension",
            "appex_pid": Int(getpid()),
            "appex_bundle_id": Bundle.main.bundleIdentifier ?? "unknown",
            "xpc_service_name": serviceName,
        ]

        let connection = NSXPCConnection(serviceName: serviceName)
        connection.remoteObjectInterface = NSXPCInterface(with: MacOSMetalProbeXPCProtocol.self)
        connection.resume()

        let proxy = connection.remoteObjectProxyWithErrorHandler { error in
            if replyBox.claim() {
                let nsErr = error as NSError
                output["error"] = nsErr.localizedDescription
                output["error_domain"] = nsErr.domain
                output["error_code"] = nsErr.code
                semaphore.signal()
            }
        } as? MacOSMetalProbeXPCProtocol

        proxy?.runProbe(
            variant: variant,
            deviceMode: deviceMode,
            idleHoldSeconds: idleHoldSeconds,
            runPlacementPass: runPlacementPass
        ) { rawJSON in
            if replyBox.claim() {
                if let data = rawJSON.data(using: .utf8),
                    var parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                {
                    parsed["invoked_via"] = "safari_web_extension"
                    parsed["appex_pid"] = Int(getpid())
                    parsed["appex_bundle_id"] = Bundle.main.bundleIdentifier ?? "unknown"
                    parsed["xpc_service_name"] = serviceName
                    output = parsed
                } else {
                    output["error"] = "invalid_xpc_json"
                    output["raw"] = rawJSON
                }
                semaphore.signal()
            }
        }

        let waitSeconds = Int(idleHoldSeconds) + 180
        if semaphore.wait(timeout: .now() + .seconds(waitSeconds)) == .timedOut {
            if replyBox.claim() {
                output["error"] = "xpc_probe_timeout"
            }
        }
        connection.invalidate()
        return output
    }

    private func runDirectInAppex(
        variant: String,
        deviceMode: String,
        idleHoldSeconds: Int32,
        runPlacementPass: Bool
    ) -> [String: Any] {
        guard let modelURL = Bundle.main.url(
            forResource: "basal-omni-pico-Q8_0",
            withExtension: "gguf"
        ) else {
            return [
                "status": "error",
                "error": "bundled_model_missing",
                "invoked_via": "safari_web_extension",
                "appex_pid": Int(getpid()),
            ]
        }
        let bundleID = Bundle.main.bundleIdentifier ?? "unknown"
        let role = "appex"
        let modelPath = modelURL.path
        var rawJSON: UnsafeMutablePointer<CChar>?
        _ = modelPath.withCString { modelPtr in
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
        guard
            let rawJSON,
            let data = String(cString: rawJSON).data(using: .utf8),
            var parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return ["status": "error", "error": "direct_probe_failed", "appex_pid": Int(getpid())]
        }
        parsed["invoked_via"] = "safari_web_extension"
        parsed["appex_pid"] = Int(getpid())
        parsed["appex_bundle_id"] = bundleID
        return parsed
    }

    private func callPersistentXPC(
        serviceName: String,
        timeoutSeconds: Int,
        invalidateAfter: Bool = false,
        invoke: (MacOSMetalProbeXPCProtocol, @escaping (String) -> Void) -> Void
    ) -> [String: Any] {
        let semaphore = DispatchSemaphore(value: 0)
        let replyBox = ReplyBox(initial: [
            "status": "error",
            "invoked_via": "safari_web_extension",
            "appex_pid": Int(getpid()),
            "appex_bundle_id": Bundle.main.bundleIdentifier ?? "unknown",
            "xpc_service_name": serviceName,
        ])
        let conn = Self.persistentConnection(serviceName: serviceName)
        let proxy = conn.remoteObjectProxyWithErrorHandler { error in
            if replyBox.finishError(error.localizedDescription) {
                semaphore.signal()
            }
        } as? MacOSMetalProbeXPCProtocol

        if let proxy {
            invoke(proxy) { rawJSON in
                if let data = rawJSON.data(using: .utf8),
                    var parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                {
                    parsed["invoked_via"] = "safari_web_extension"
                    parsed["appex_pid"] = Int(getpid())
                    parsed["appex_bundle_id"] = Bundle.main.bundleIdentifier ?? "unknown"
                    parsed["xpc_service_name"] = serviceName
                    if replyBox.finish(with: parsed) {
                        semaphore.signal()
                    }
                } else if replyBox.finishError("invalid_xpc_json") {
                    semaphore.signal()
                }
            }
            if semaphore.wait(timeout: .now() + .seconds(timeoutSeconds)) == .timedOut {
                _ = replyBox.finishError("xpc_timeout")
            }
        } else {
            _ = replyBox.finishError("xpc_proxy_unavailable")
        }
        if invalidateAfter {
            Self.sharedLock.lock()
            Self.sharedConnection?.invalidate()
            Self.sharedConnection = nil
            Self.sharedServiceName = nil
            Self.sharedLock.unlock()
        }
        return replyBox.snapshot()
    }

    private func handleSessionStart(message: [String: Any], context: NSExtensionContext) {
        let serviceName = (message["target"] as? String) == "app_xpc"
            ? Self.appXPCServiceName
            : Self.extXPCServiceName
        let variant = message["variant"] as? String ?? "default"
        let deviceMode = message["device_mode"] as? String ?? "metal_explicit"
        let runPlacement = (message["run_placement_pass"] as? Bool) ?? false
        let output = callPersistentXPC(serviceName: serviceName, timeoutSeconds: 25) { proxy, done in
            proxy.sessionStart(
                variant: variant,
                deviceMode: deviceMode,
                runPlacementPass: runPlacement,
                reply: done
            )
        }
        complete(context: context, payload: output)
    }

    private func handleSessionSample(message: [String: Any], context: NSExtensionContext) {
        let serviceName = (message["target"] as? String) == "app_xpc"
            ? Self.appXPCServiceName
            : Self.extXPCServiceName
        let elapsed = Int32((message["elapsed_seconds"] as? NSNumber)?.intValue ?? 0)
        let output = callPersistentXPC(serviceName: serviceName, timeoutSeconds: 15) { proxy, done in
            proxy.sessionSample(elapsedSeconds: elapsed, reply: done)
        }
        complete(context: context, payload: output)
    }

    private func handleSessionUnload(message: [String: Any], context: NSExtensionContext) {
        let serviceName = (message["target"] as? String) == "app_xpc"
            ? Self.appXPCServiceName
            : Self.extXPCServiceName
        let output = callPersistentXPC(
            serviceName: serviceName,
            timeoutSeconds: 15,
            invalidateAfter: true
        ) { proxy, done in
            proxy.sessionUnload(reply: done)
        }
        complete(context: context, payload: output)
    }

    private func complete(context: NSExtensionContext, payload: [String: Any]) {
        let response = NSExtensionItem()
        response.userInfo = [SFExtensionMessageKey: payload]
        context.completeRequest(returningItems: [response], completionHandler: nil)
    }
}
