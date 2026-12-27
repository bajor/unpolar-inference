#if os(macOS)
    import BasalRuntime
    import DecisionContract
    import DecisionsCheckSupport
    import Foundation
    import RuntimeExperiments

    /// `decisions serve` handler wiring `LoopbackHTTPServer` to live `BasalRuntime` (`067`, B4).
    final class BasalServeHandler: LoopbackDecisionHandler, @unchecked Sendable {
        private let runtime: BasalRuntime
        private let orders: Int
        private let modeLabel: String

        init(runtime: BasalRuntime, orders: Int, modeLabel: String = "llamacpp-metal") {
            self.runtime = runtime
            self.orders = orders
            self.modeLabel = modeLabel
        }

        func handleModels() -> LoopbackHTTPResponse {
            let (primTemps, bucketTemps) = runtime.calibration.modelsJSONTemperatures()
            let entry = OrderedJSONValue.object([
                ("name", .string(runtime.modelDirectory.modelName)),
                ("mode", .string(modeLabel)),
                ("prompt_format", .int(Int64(runtime.modelDirectory.promptFormat))),
                ("orders", .int(Int64(orders))),
                ("context", .int(Int64(runtime.settings.nCtx))),
                ("temperature_per_prim", primTemps),
                ("temperature_per_bucket", bucketTemps),
            ])
            let payload = OrderedJSONValue.object([("models", .array([entry]))])
            return .ok(payload.jsonString())
        }

        func handleSystemOne(body: Data) -> LoopbackHTTPResponse {
            let started = DispatchTime.now().uptimeNanoseconds
            let parsed: OrderedJSONValue
            do {
                parsed = try OrderedJSONValue.parse(body)
            } catch {
                return .unprocessable("the request body is not valid JSON: \(error.description)")
            }

            let stateText: String
            let questions: [Format2Question]
            do {
                (stateText, questions) = try parseSystemOneRequest(parsed)
            } catch {
                return .unprocessable(error.description)
            }

            return evaluateSystemOne(
                stateText: stateText,
                questions: questions,
                startedNanoseconds: started
            )
        }

        private func evaluateSystemOne(
            stateText: String,
            questions: [Format2Question],
            startedNanoseconds: UInt64
        ) -> LoopbackHTTPResponse {
            do {
                let evaluated = try runtime.withStateSession(stateText: stateText) { session in
                    var answers: [(String, OrderedJSONValue)] = []
                    answers.reserveCapacity(questions.count)
                    var totalInputTokens = 0
                    var longestPrompt = 0
                    for question in questions {
                        let res = try session.ask(question: question, orders: orders)
                        answers.append((question.name, res.answer.toOrderedJSON()))
                        totalInputTokens += res.inputTokenCount
                        if res.longestPromptTokens > longestPrompt {
                            longestPrompt = res.longestPromptTokens
                        }
                    }
                    return (answers, totalInputTokens, longestPrompt)
                }

                let elapsedMs =
                    Double(DispatchTime.now().uptimeNanoseconds - startedNanoseconds) / 1_000_000.0
                let roundedMs = (elapsedMs * 100.0).rounded() / 100.0
                let usage = OrderedJSONValue.object([
                    ("input_tokens", .int(Int64(evaluated.1))),
                    ("output_tokens", .int(0)),
                    ("questions", .int(Int64(questions.count))),
                    ("branches", .int(Int64(questions.count * orders))),
                    ("latency_ms", .double(roundedMs)),
                    ("longest_prompt_tokens", .int(Int64(evaluated.2))),
                ])
                let response = OrderedJSONValue.object([
                    ("model", .string(runtime.modelDirectory.modelName)),
                    ("answers", .object(evaluated.0)),
                    ("usage", usage),
                ])
                return .ok(response.jsonString())
            } catch let err as BasalRuntimeError {
                switch err {
                case .promptExceedsContext, .promptError:
                    return .unprocessable(err.description)
                default:
                    return .internalError(err.description)
                }
            } catch {
                return .internalError(error.localizedDescription)
            }
        }

        private func parseSystemOneRequest(
            _ root: OrderedJSONValue
        ) throws(Format2PromptError) -> (state: String, questions: [Format2Question]) {
            guard case .object = root else {
                throw .invalidRequest("the request body must be a JSON object")
            }
            guard let rawState = root.field("state") else {
                throw .invalidRequest("missing field 'state'")
            }
            guard let rawQuestions = root.field("questions"),
                case .object(let entries) = rawQuestions
            else {
                throw .invalidRequest("missing or invalid field 'questions'")
            }
            guard !entries.isEmpty else {
                throw .invalidRequest("'questions' must name at least one question")
            }
            let forcedLang: Format2Language?
            if let rawLang = root.field("lang"), rawLang != .null {
                guard let langStr = rawLang.stringValue,
                    let parsedLang = Format2Language(rawValue: langStr)
                else {
                    throw .invalidRequest("invalid 'lang' value")
                }
                forcedLang = parsedLang
            } else {
                forcedLang = nil
            }
            let stateText = rawState.pythonTextValue()
            let questions = try entries.map { name, qJSON throws(Format2PromptError) in
                try Format2Question.parse(
                    name: name,
                    json: qJSON,
                    stateText: stateText,
                    forcedLanguage: forcedLang
                )
            }
            return (stateText, questions)
        }
    }

    /// CLI argument parser and runner for `decisions serve` (`067` Deliver 3).
    enum DecisionsServeCommand {
        static let usage =
            "Usage: decisions serve --model-dir <dir> [--gguf <path>] [--host 127.0.0.1] "
            + "[--port <port>] [--no-calibration] [--calibration <file>] [--orders 1|2] "
            + "[--n-ctx <int>] [--n-ubatch <int>] [--ready-file <path>]"

        struct Options {
            var modelDir: String?
            var ggufPath: String?
            var host = LoopbackHTTPServer.allowedBindHost
            var port: UInt16 = 8000
            var calibrationMode: BasalCalibrationMode = .directoryDefault
            var orders = 1
            var nCtx: Int?
            var nUbatch: Int?
            var readyFile: String?
        }

        static func run(_ args: [String], writeError: (String) -> Void) -> Int32 {
            guard let options = parseArgs(args) else {
                writeError(usage)
                return 2
            }
            guard let modelDirPath = options.modelDir else {
                writeError("decisions serve: missing required --model-dir. \(usage)")
                return 2
            }
            guard options.host == LoopbackHTTPServer.allowedBindHost else {
                writeError(LoopbackServerError.forbiddenBindHost(options.host).description)
                return 2
            }
            guard options.orders == 1 || options.orders == 2 else {
                writeError("decisions serve: --orders must be 1 or 2")
                return 2
            }
            return startServing(
                modelDirPath: modelDirPath, options: options, writeError: writeError)
        }

        private static func startServing(
            modelDirPath: String,
            options: Options,
            writeError: (String) -> Void
        ) -> Int32 {
            do {
                let modelDir = try BasalModelDirectory.load(
                    directoryPath: modelDirPath,
                    explicitGGUFPath: options.ggufPath,
                    calibrationMode: options.calibrationMode
                )
                let settings = try resolveRuntimeSettings(options: options)
                let runtime = try BasalRuntime.load(modelDirectory: modelDir, settings: settings)
                let handler = BasalServeHandler(runtime: runtime, orders: options.orders)
                let server = try LoopbackHTTPServer(
                    host: options.host,
                    port: options.port,
                    handler: handler
                )
                try emitReady(
                    server: server,
                    modelName: modelDir.modelName,
                    nCtx: settings.nCtx,
                    uncalibrated: runtime.calibration.isUncalibrated,
                    readyFile: options.readyFile
                )
                server.runAcceptLoop()
                return 0
            } catch {
                writeError("\(error)")
                return 1
            }
        }

        private static func emitReady(
            server: LoopbackHTTPServer,
            modelName: String,
            nCtx: Int,
            uncalibrated: Bool,
            readyFile: String?
        ) throws {
            let readyPayload = OrderedJSONValue.object([
                ("status", .string("ready")),
                ("host", .string(server.boundHost)),
                ("port", .int(Int64(server.boundPort))),
                ("model", .string(modelName)),
                ("n_ctx", .int(Int64(nCtx))),
                ("uncalibrated", .bool(uncalibrated)),
            ]).jsonString()
            if let readyFile {
                try Data((readyPayload + "\n").utf8).write(
                    to: URL(fileURLWithPath: readyFile),
                    options: .atomic
                )
            }
            print(readyPayload)
            fflush(stdout)
        }

        private static func resolveRuntimeSettings(options: Options) throws -> RuntimeSettings {
            let baseEnvelope = ProfileContractSpec.defaultR1Spec(for: .macosDecision).envelope
            let defaults = ExperimentalEnvelopeOverride.preQualificationDefaults(
                for: .macosDecision
            )
            let hasExplicitShape = options.nCtx != nil || options.nUbatch != nil
            let override: ExperimentalEnvelopeOverride
            if hasExplicitShape {
                override = ExperimentalEnvelopeOverride(
                    mode: .experiment(experimentFlag: true),
                    nCtx: options.nCtx ?? defaults.nCtx,
                    nBatch: defaults.nBatch,
                    nUbatch: options.nUbatch ?? defaults.nUbatch,
                    nSeqMax: defaults.nSeqMax,
                    nOutputsMax: defaults.nOutputsMax,
                    nThreads: defaults.nThreads
                )
            } else {
                override = defaults
            }
            return try override.resolveSettings(
                for: .macosDecision,
                slice: .macosArm64,
                baseEnvelope: baseEnvelope
            )
        }

        private static func parseArgs(_ args: [String]) -> Options? {
            var opts = Options()
            var idx = 0
            while idx < args.count {
                let flag = args[idx]
                if flag == "--no-calibration" {
                    opts.calibrationMode = .uncalibrated
                    idx += 1
                    continue
                }
                guard idx + 1 < args.count else { return nil }
                let value = args[idx + 1]
                guard applyFlag(flag, value: value, to: &opts) else { return nil }
                idx += 2
            }
            return opts
        }

        private static func applyFlag(
            _ flag: String,
            value: String,
            to opts: inout Options
        ) -> Bool {
            if applyStringFlag(flag, value: value, to: &opts) {
                return true
            }
            return applyNumericFlag(flag, value: value, to: &opts)
        }

        private static func applyStringFlag(
            _ flag: String,
            value: String,
            to opts: inout Options
        ) -> Bool {
            switch flag {
            case "--model-dir": opts.modelDir = value
            case "--gguf": opts.ggufPath = value
            case "--host": opts.host = value
            case "--calibration": opts.calibrationMode = .file(value)
            case "--ready-file": opts.readyFile = value
            default: return false
            }
            return true
        }

        private static func applyNumericFlag(
            _ flag: String,
            value: String,
            to opts: inout Options
        ) -> Bool {
            switch flag {
            case "--port":
                guard let port = UInt16(value) else { return false }
                opts.port = port
            case "--orders":
                guard let orders = Int(value) else { return false }
                opts.orders = orders
            case "--n-ctx":
                guard let ctxVal = Int(value) else { return false }
                opts.nCtx = ctxVal
            case "--n-ubatch":
                guard let ubatchVal = Int(value) else { return false }
                opts.nUbatch = ubatchVal
            default:
                return false
            }
            return true
        }
    }
#endif
