#if os(macOS)
    import Darwin
    import Foundation

    /// Response emitted by a `LoopbackDecisionHandler` for `GET /v1/models` or `POST /v1/systemone`.
    package struct LoopbackHTTPResponse: Equatable, Sendable {
        package let statusCode: Int
        package let reasonPhrase: String
        package let body: Data

        package init(statusCode: Int, reasonPhrase: String, jsonString: String) {
            self.statusCode = statusCode
            self.reasonPhrase = reasonPhrase
            self.body = Data(jsonString.utf8)
        }

        package static func ok(_ jsonString: String) -> LoopbackHTTPResponse {
            LoopbackHTTPResponse(statusCode: 200, reasonPhrase: "OK", jsonString: jsonString)
        }

        package static func unprocessable(_ message: String) -> LoopbackHTTPResponse {
            LoopbackHTTPResponse(
                statusCode: 422,
                reasonPhrase: "Unprocessable Entity",
                jsonString: errorJSON(message)
            )
        }

        package static func notFound() -> LoopbackHTTPResponse {
            LoopbackHTTPResponse(
                statusCode: 404,
                reasonPhrase: "Not Found",
                jsonString: errorJSON("not found")
            )
        }

        package static func methodNotAllowed() -> LoopbackHTTPResponse {
            LoopbackHTTPResponse(
                statusCode: 405,
                reasonPhrase: "Method Not Allowed",
                jsonString: errorJSON("method not allowed")
            )
        }

        package static func payloadTooLarge() -> LoopbackHTTPResponse {
            LoopbackHTTPResponse(
                statusCode: 413,
                reasonPhrase: "Payload Too Large",
                jsonString: errorJSON("request body too large")
            )
        }

        package static func internalError(_ message: String) -> LoopbackHTTPResponse {
            LoopbackHTTPResponse(
                statusCode: 500,
                reasonPhrase: "Internal Server Error",
                jsonString: errorJSON(message)
            )
        }

        private static func errorJSON(_ message: String) -> String {
            let escaped =
                message
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
                .replacingOccurrences(of: "\n", with: "\\n")
                .replacingOccurrences(of: "\r", with: "\\r")
            return "{\"error\":\"\(escaped)\"}"
        }
    }

    /// Handler invoked serially by `LoopbackHTTPServer` for the two allowed routes (`A2`).
    package protocol LoopbackDecisionHandler: Sendable {
        func handleModels() -> LoopbackHTTPResponse
        func handleSystemOne(body: Data) -> LoopbackHTTPResponse
    }

    /// Errors thrown while binding or running `LoopbackHTTPServer`.
    package enum LoopbackServerError: Error, Equatable, Sendable, CustomStringConvertible {
        case forbiddenBindHost(String)
        case socketFailed(Int32)
        case bindFailed(Int32)
        case listenFailed(Int32)
        case getsocknameFailed(Int32)

        package var description: String {
            switch self {
            case .forbiddenBindHost(let host):
                return "REQ-LOCAL-INFERENCE: decisions serve binds only to 127.0.0.1 "
                    + "(refused '\(host)')"
            case .socketFailed(let code):
                return "decisions serve: socket() failed (errno \(code))"
            case .bindFailed(let code):
                return "decisions serve: bind(127.0.0.1) failed (errno \(code))"
            case .listenFailed(let code):
                return "decisions serve: listen() failed (errno \(code))"
            case .getsocknameFailed(let code):
                return "decisions serve: getsockname() failed (errno \(code))"
            }
        }
    }

    /// Minimal HTTP/1.1 server strictly bound to `127.0.0.1` serving ONLY `GET /v1/models` and
    /// `POST /v1/systemone` (`REQ-LOCAL-INFERENCE`, `067-bdd` A2).
    package final class LoopbackHTTPServer: @unchecked Sendable {
        package static let allowedBindHost = "127.0.0.1"
        package static let allowedRoutes: [(method: String, path: String)] = [
            ("GET", "/v1/models"),
            ("POST", "/v1/systemone"),
        ]
        private static let maxHeaderBytes = 64 * 1024
        private static let maxBodyBytes = 16 * 1024 * 1024

        private let listenFD: Int32
        private let handler: any LoopbackDecisionHandler
        private let stateLock = NSLock()
        private var stopped = false

        package let boundHost: String
        package let boundPort: UInt16

        package init(
            host: String = LoopbackHTTPServer.allowedBindHost,
            port: UInt16,
            handler: any LoopbackDecisionHandler
        ) throws(LoopbackServerError) {
            guard host == Self.allowedBindHost else {
                throw .forbiddenBindHost(host)
            }
            let (sockFD, bound) = try Self.openLoopbackSocket(port: port)
            self.listenFD = sockFD
            self.handler = handler
            self.boundHost = Self.formatIPv4(bound.sin_addr)
            self.boundPort = UInt16(bigEndian: bound.sin_port)
        }

        deinit {
            stop()
        }

        private static func openLoopbackSocket(
            port: UInt16
        ) throws(LoopbackServerError) -> (Int32, sockaddr_in) {
            let sockFD = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            guard sockFD >= 0 else { throw .socketFailed(errno) }
            var reuse: Int32 = 1
            _ = Darwin.setsockopt(
                sockFD,
                SOL_SOCKET,
                SO_REUSEADDR,
                &reuse,
                socklen_t(MemoryLayout<Int32>.size)
            )
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            addr.sin_addr = in_addr(s_addr: INADDR_LOOPBACK.bigEndian)

            let bindStatus = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.bind(sockFD, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard bindStatus == 0 else {
                let err = errno
                Darwin.close(sockFD)
                throw .bindFailed(err)
            }
            guard Darwin.listen(sockFD, 16) == 0 else {
                let err = errno
                Darwin.close(sockFD)
                throw .listenFailed(err)
            }
            var resolved = sockaddr_in()
            var resolvedLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let nameStatus = withUnsafeMutablePointer(to: &resolved) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.getsockname(sockFD, sockPtr, &resolvedLen)
                }
            }
            guard nameStatus == 0 else {
                let err = errno
                Darwin.close(sockFD)
                throw .getsocknameFailed(err)
            }
            return (sockFD, resolved)
        }

        package func stop() {
            stateLock.lock()
            let shouldClose = !stopped
            stopped = true
            stateLock.unlock()
            if shouldClose {
                _ = Darwin.shutdown(listenFD, SHUT_RDWR)
                Darwin.close(listenFD)
            }
        }

        package func runAcceptLoop() {
            while !isStopped() {
                var clientAddr = sockaddr_in()
                var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                        Darwin.accept(listenFD, sockPtr, &clientLen)
                    }
                }
                if clientFD < 0 {
                    if errno == EINTR { continue }
                    break
                }
                handleClient(socketFD: clientFD)
                Darwin.close(clientFD)
            }
        }

        private func isStopped() -> Bool {
            stateLock.lock()
            defer { stateLock.unlock() }
            return stopped
        }

        private func handleClient(socketFD: Int32) {
            var noSigPipe: Int32 = 1
            _ = Darwin.setsockopt(
                socketFD,
                SOL_SOCKET,
                SO_NOSIGPIPE,
                &noSigPipe,
                socklen_t(MemoryLayout<Int32>.size)
            )
            var timeout = timeval(tv_sec: 30, tv_usec: 0)
            _ = Darwin.setsockopt(
                socketFD,
                SOL_SOCKET,
                SO_RCVTIMEO,
                &timeout,
                socklen_t(MemoryLayout<timeval>.size)
            )
            let response = readAndDispatch(socketFD: socketFD)
            writeResponse(socketFD: socketFD, response: response)
        }

        private func readAndDispatch(socketFD: Int32) -> LoopbackHTTPResponse {
            guard let raw = readHTTPMessage(socketFD: socketFD) else {
                return .unprocessable("malformed or incomplete HTTP request")
            }
            if raw.payloadTooLarge {
                return .payloadTooLarge()
            }
            return route(method: raw.method, path: raw.path, body: raw.body)
        }

        private func route(method: String, path: String, body: Data) -> LoopbackHTTPResponse {
            switch path {
            case "/v1/models":
                guard method == "GET" else { return .methodNotAllowed() }
                return handler.handleModels()
            case "/v1/systemone":
                guard method == "POST" else { return .methodNotAllowed() }
                return handler.handleSystemOne(body: body)
            default:
                return .notFound()
            }
        }
    }

    extension LoopbackHTTPServer {
        private struct ParsedHTTPRequest {
            let method: String
            let path: String
            let body: Data
            let payloadTooLarge: Bool
        }

        private func readHTTPMessage(socketFD: Int32) -> ParsedHTTPRequest? {
            guard let (headerText, initialBody) = readHeaders(socketFD: socketFD) else {
                return nil
            }
            let lines = headerText.components(separatedBy: "\r\n")
            guard let requestLine = lines.first else { return nil }
            let parts = requestLine.split(separator: " ")
            guard parts.count >= 2 else { return nil }
            let method = String(parts[0])
            let path = String(parts[1])

            guard let contentLength = parseContentLength(lines: lines.dropFirst()) else {
                return nil
            }
            if contentLength > Self.maxBodyBytes {
                return ParsedHTTPRequest(
                    method: method,
                    path: path,
                    body: Data(),
                    payloadTooLarge: true
                )
            }
            guard
                let body = readBody(
                    socketFD: socketFD,
                    initial: initialBody,
                    contentLength: contentLength
                )
            else {
                return nil
            }
            return ParsedHTTPRequest(
                method: method,
                path: path,
                body: body,
                payloadTooLarge: false
            )
        }

        private func readHeaders(socketFD: Int32) -> (String, Data)? {
            var buffer = Data()
            var scratch = [UInt8](repeating: 0, count: 8192)
            let headerDelimiter = Data([0x0D, 0x0A, 0x0D, 0x0A])
            var headerEndRange: Range<Data.Index>?

            while headerEndRange == nil {
                let bytesRead = Darwin.recv(socketFD, &scratch, scratch.count, 0)
                if bytesRead <= 0 { return nil }
                buffer.append(scratch, count: bytesRead)
                headerEndRange = buffer.range(of: headerDelimiter)
                if headerEndRange == nil && buffer.count > Self.maxHeaderBytes { return nil }
            }
            guard let delimRange = headerEndRange,
                let headerText = String(data: buffer[..<delimRange.lowerBound], encoding: .utf8)
            else {
                return nil
            }
            return (headerText, Data(buffer[delimRange.upperBound...]))
        }

        private func parseContentLength(lines: ArraySlice<String>) -> Int? {
            var contentLength = 0
            for line in lines {
                guard let colon = line.firstIndex(of: ":") else { continue }
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                if key == "content-length" {
                    let val = line[line.index(after: colon)...]
                        .trimmingCharacters(in: .whitespaces)
                    guard let parsed = Int(val), parsed >= 0 else { return nil }
                    contentLength = parsed
                }
            }
            return contentLength
        }

        private func readBody(socketFD: Int32, initial: Data, contentLength: Int) -> Data? {
            var body = initial
            var scratch = [UInt8](repeating: 0, count: 8192)
            while body.count < contentLength {
                let remaining = min(scratch.count, contentLength - body.count)
                let bytesRead = Darwin.recv(socketFD, &scratch, remaining, 0)
                if bytesRead <= 0 { return nil }
                body.append(scratch, count: bytesRead)
            }
            return body.count > contentLength ? body.prefix(contentLength) : body
        }

        private func writeResponse(socketFD: Int32, response: LoopbackHTTPResponse) {
            let header =
                "HTTP/1.1 \(response.statusCode) \(response.reasonPhrase)\r\n"
                + "Content-Type: application/json\r\n"
                + "Content-Length: \(response.body.count)\r\n"
                + "Connection: close\r\n\r\n"
            var payload = Data(header.utf8)
            payload.append(response.body)
            payload.withUnsafeBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return }
                var written = 0
                while written < payload.count {
                    let sent = Darwin.send(
                        socketFD,
                        base.advanced(by: written),
                        payload.count - written,
                        0
                    )
                    if sent <= 0 { break }
                    written += sent
                }
            }
        }

        private static func formatIPv4(_ addr: in_addr) -> String {
            var copy = addr
            var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &copy, &buf, socklen_t(INET_ADDRSTRLEN)) != nil else {
                return ""
            }
            let bytes = buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
            return String(bytes: bytes, encoding: .utf8) ?? ""
        }
    }
#endif
