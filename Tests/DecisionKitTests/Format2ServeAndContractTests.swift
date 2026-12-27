#if os(macOS)
    import BasalRuntime
    import DecisionContract
    import DecisionsCheckSupport
    import Foundation
    import Testing

    extension Tag {
        @Tag static var task067Serve: Self
        @Tag static var reqLocalInference: Self
    }

    private struct FakeDecisionServeHandler: LoopbackDecisionHandler {
        func handleModels() -> LoopbackHTTPResponse {
            .ok(
                #"{"models":[{"name":"tiny-fixture","mode":"fixture","prompt_format":2,"#
                    + #""temperature_per_prim":{},"temperature_per_bucket":{}}]}"#
            )
        }

        func handleSystemOne(body: Data) -> LoopbackHTTPResponse {
            guard (try? OrderedJSONValue.parse(body)) != nil else {
                return .unprocessable("invalid JSON")
            }
            return .ok(
                #"{"model":"tiny-fixture","answers":{"q":{"type":"noul","noul":0.9,"#
                    + #""probabilities":{"true":0.9,"false":0.1},"confidence":0.9}},"#
                    + #""usage":{"input_tokens":12,"output_tokens":0,"questions":1,"branches":1}}"#
            )
        }
    }

    @Suite("067 decisions serve loopback and route isolation (A2)", .tags(.task067Serve))
    struct Format2ServeArchitectureTests {
        @Test(
            "@task-067 @REQ-LOCAL-INFERENCE A2 binds only 127.0.0.1 and serves only two routes",
            .tags(.reqLocalInference)
        )
        func servesOnlyLoopbackAndTwoAllowedRoutes() async throws {
            assertNonLoopbackRejected()

            let server = try LoopbackHTTPServer(
                host: "127.0.0.1",
                port: 0,
                handler: FakeDecisionServeHandler()
            )
            defer { server.stop() }
            #expect(server.boundHost == "127.0.0.1" && server.boundPort > 0)

            let acceptTask = Task.detached { server.runAcceptLoop() }
            defer { acceptTask.cancel() }

            try assertListeningSocketIsLoopbackOnly(port: server.boundPort)

            let baseURL = "http://127.0.0.1:\(server.boundPort)"
            let modelsResp = try await sendHTTP(method: "GET", urlString: "\(baseURL)/v1/models")
            #expect(modelsResp.status == 200 && modelsResp.body.contains("\"prompt_format\":2"))

            let sysOneResp = try await sendHTTP(
                method: "POST",
                urlString: "\(baseURL)/v1/systemone",
                body: Data(#"{"state":"hi","questions":{"q":{"type":"noul"}}}"#.utf8)
            )
            #expect(sysOneResp.status == 200 && sysOneResp.body.contains("\"answers\""))

            for (method, path, expectedStatus) in [
                ("GET", "/health", 404),
                ("POST", "/v1/basal", 404),
                ("GET", "/", 404),
                ("POST", "/v1/models", 405),
                ("GET", "/v1/systemone", 405),
            ] {
                let res = try await sendHTTP(
                    method: method,
                    urlString: "\(baseURL)\(path)",
                    body: method == "POST" ? Data("{}".utf8) : nil
                )
                #expect(res.status == expectedStatus)
            }
        }

        private func assertNonLoopbackRejected() {
            #expect(throws: LoopbackServerError.forbiddenBindHost("0.0.0.0")) {
                _ = try LoopbackHTTPServer(
                    host: "0.0.0.0",
                    port: 0,
                    handler: FakeDecisionServeHandler()
                )
            }
            #expect(throws: LoopbackServerError.forbiddenBindHost("::")) {
                _ = try LoopbackHTTPServer(
                    host: "::",
                    port: 0,
                    handler: FakeDecisionServeHandler()
                )
            }
        }

        private func assertListeningSocketIsLoopbackOnly(port: UInt16) throws {
            let lsof = try RepositoryFixture.run(
                "/usr/sbin/lsof",
                arguments: [
                    "-nP", "-p", String(ProcessInfo.processInfo.processIdentifier),
                    "-a", "-iTCP:\(port)", "-sTCP:LISTEN",
                ],
                in: RepositoryFixture.repoRoot
            )
            #expect(lsof.status == 0)
            #expect(lsof.stdout.contains("127.0.0.1:\(port)"))
            #expect(!lsof.stdout.contains("*:\(port)") && !lsof.stdout.contains("0.0.0.0:\(port)"))
        }

        private func sendHTTP(
            method: String,
            urlString: String,
            body: Data? = nil
        ) async throws -> (status: Int, body: String) {
            let url = try #require(URL(string: urlString))
            var request = URLRequest(url: url)
            request.httpMethod = method
            request.httpBody = body
            if body != nil {
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            }
            let (data, response) = try await URLSession.shared.data(for: request)
            let http = try #require(response as? HTTPURLResponse)
            let text = String(data: data, encoding: .utf8) ?? ""
            return (http.statusCode, text)
        }
    }
#endif
