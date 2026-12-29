import Foundation
import SafariServices

private final class ReplyBox: @unchecked Sendable {
    private let lock = NSLock()
    private var completed = false
    private var payload: [String: Any]

    init(initial: [String: Any] = [:]) {
        self.payload = initial
    }

    func finish(with value: [String: Any]) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if completed { return false }
        completed = true
        payload = value
        return true
    }

    func finishError(_ message: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if completed { return false }
        completed = true
        payload["status"] = "error"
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
    private static let xpcServiceName = "org.unpolar.MacOSMetalProbe.ExtXPC"
    private static let connLock = NSLock()
    private nonisolated(unsafe) static var sharedConnection: NSXPCConnection?

    private static func persistentConnection() -> NSXPCConnection {
        connLock.lock()
        defer { connLock.unlock() }
        if let existing = sharedConnection {
            return existing
        }
        let conn = NSXPCConnection(serviceName: xpcServiceName)
        conn.remoteObjectInterface = NSXPCInterface(with: MacOSQualXPCProtocol.self)
        conn.interruptionHandler = {
            connLock.lock()
            sharedConnection?.invalidate()
            sharedConnection = nil
            connLock.unlock()
        }
        conn.invalidationHandler = {
            connLock.lock()
            sharedConnection = nil
            connLock.unlock()
        }
        conn.resume()
        sharedConnection = conn
        return conn
    }

    func beginRequest(with context: NSExtensionContext) {
        let item = context.inputItems.first as? NSExtensionItem
        let message = item?.userInfo?[SFExtensionMessageKey] as? [String: Any] ?? [:]
        let command = message["command"] as? String ?? "ping"
        let keepConnection = (message["keep_connection"] as? Bool) ?? false
        let timeoutSec = (message["timeout_seconds"] as? NSNumber)?.intValue ?? 300

        let requestData = (try? JSONSerialization.data(withJSONObject: message, options: [])) ?? Data("{}".utf8)
        let requestJSON = String(data: requestData, encoding: .utf8) ?? "{}"

        let result = callXPC(
            requestJSON: requestJSON,
            keepConnection: keepConnection,
            invalidateAfter: command == "session_unload" || command == "qualify_finish",
            timeoutSeconds: timeoutSec
        )
        let response = NSExtensionItem()
        response.userInfo = [SFExtensionMessageKey: result]
        context.completeRequest(returningItems: [response], completionHandler: nil)
    }

    private func callXPC(
        requestJSON: String,
        keepConnection: Bool,
        invalidateAfter: Bool,
        timeoutSeconds: Int
    ) -> [String: Any] {
        let semaphore = DispatchSemaphore(value: 0)
        let replyBox = ReplyBox(initial: [
            "status": "error",
            "invoked_via": "safari_web_extension",
            "appex_pid": Int(getpid()),
            "appex_bundle_id": Bundle.main.bundleIdentifier ?? "unknown",
            "xpc_service_name": Self.xpcServiceName,
        ])

        let conn: NSXPCConnection
        if keepConnection {
            conn = Self.persistentConnection()
        } else {
            let fresh = NSXPCConnection(serviceName: Self.xpcServiceName)
            fresh.remoteObjectInterface = NSXPCInterface(with: MacOSQualXPCProtocol.self)
            fresh.resume()
            conn = fresh
        }

        let proxy = conn.remoteObjectProxyWithErrorHandler { error in
            if replyBox.finishError(error.localizedDescription) {
                semaphore.signal()
            }
        } as? MacOSQualXPCProtocol

        if let proxy {
            proxy.execute(requestJSON: requestJSON) { rawJSON in
                if let data = rawJSON.data(using: .utf8),
                    var parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                {
                    parsed["invoked_via"] = "safari_web_extension"
                    parsed["appex_pid"] = Int(getpid())
                    parsed["appex_bundle_id"] = Bundle.main.bundleIdentifier ?? "unknown"
                    parsed["xpc_service_name"] = Self.xpcServiceName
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

        if !keepConnection {
            conn.invalidate()
        } else if invalidateAfter {
            Self.connLock.lock()
            Self.sharedConnection?.invalidate()
            Self.sharedConnection = nil
            Self.connLock.unlock()
        }
        return replyBox.snapshot()
    }
}
