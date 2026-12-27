import Foundation

/// Errors thrown while validating calibration files or computing format-2 readouts.
public enum Format2CalibrationError: Error, Equatable, Sendable, CustomStringConvertible {
    case invalidJSON(String)
    case wrongPromptFormat(expected: Int, actual: Int)
    case invalidBucketKey(String)
    case invalidTemperature(String)
    case emptyLogits
    case nonFiniteLogits
    case mismatchedOrderLengths(forward: Int, reversed: Int)

    public var description: String {
        switch self {
        case .invalidJSON(let detail):
            return "DEC-01 calibration error: \(detail)"
        case .wrongPromptFormat(let expected, let actual):
            return "DEC-01 calibration error: prompt format \(actual) != expected \(expected)"
        case .invalidBucketKey(let key):
            return "DEC-01 calibration error: invalid bucket key '\(key)' (expected 'lo-hi')"
        case .invalidTemperature(let detail):
            return "DEC-01 calibration error: invalid temperature (\(detail))"
        case .emptyLogits:
            return "DEC-01 readout error: code logits array is empty"
        case .nonFiniteLogits:
            return "DEC-01 readout error: non-finite (NaN/Inf) code logits"
        case .mismatchedOrderLengths(let forward, let reversed):
            return "DEC-01 readout error: order lengths differ (\(forward) vs \(reversed))"
        }
    }
}

/// Option-count range bucket `"lo-hi"` inside `CALIBRATION.json` (`FORMAT2.md` §7.1).
public struct Format2OptionBucket: Equatable, Hashable, Sendable {
    public let low: Int
    public let high: Int
    public let temperature: Float

    public init(low: Int, high: Int, temperature: Float) throws(Format2CalibrationError) {
        guard low >= 1, low <= high, high <= Format2OptionCodes.maxOptions else {
            throw .invalidBucketKey("\(low)-\(high)")
        }
        guard temperature.isFinite && temperature > 0 else {
            throw .invalidTemperature("bucket \(low)-\(high) has T=\(temperature)")
        }
        self.low = low
        self.high = high
        self.temperature = temperature
    }

    public static func parse(
        key: String,
        temperature: Float
    ) throws(Format2CalibrationError) -> Format2OptionBucket {
        let parts = key.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2,
            parts[0].allSatisfy(\.isNumber),
            parts[1].allSatisfy(\.isNumber),
            let lowBound = Int(parts[0]),
            let highBound = Int(parts[1])
        else {
            throw .invalidBucketKey(key)
        }
        return try Format2OptionBucket(low: lowBound, high: highBound, temperature: temperature)
    }

    public func contains(optionCount: Int) -> Bool {
        optionCount >= low && optionCount <= high
    }

    public var keyString: String {
        "\(low)-\(high)"
    }
}

/// Pure float32 readout math: softmax over option-code logits, order averaging, temperature scaling.
public enum Format2Readout: Sendable {
    public static let minProbabilityClamp: Float = 1e-12

    /// Float32 softmax over the k option-code logits at the last token position (`FORMAT2.md` §3.7).
    public static func softmax(codeLogits: [Float]) throws(Format2CalibrationError) -> [Float] {
        guard !codeLogits.isEmpty else {
            throw .emptyLogits
        }
        var maxVal: Float = -.infinity
        for logit in codeLogits {
            guard logit.isFinite else {
                throw .nonFiniteLogits
            }
            if logit > maxVal { maxVal = logit }
        }
        var exps = [Float](repeating: 0, count: codeLogits.count)
        var sum: Float = 0
        for idx in codeLogits.indices {
            let expVal = expf(codeLogits[idx] - maxVal)
            exps[idx] = expVal
            sum += expVal
        }
        guard sum.isFinite && sum > 0 else {
            throw .nonFiniteLogits
        }
        return exps.map { $0 / sum }
    }

    /// Maps forward and reversed order distributions back to request order and averages (`§5.1`).
    public static func averageOrders(
        forward: [Float],
        reversed: [Float]
    ) throws(Format2CalibrationError) -> [Float] {
        guard forward.count == reversed.count else {
            throw .mismatchedOrderLengths(forward: forward.count, reversed: reversed.count)
        }
        let optionCount = forward.count
        var averaged = [Float](repeating: 0, count: optionCount)
        for idx in 0..<optionCount {
            averaged[idx] = (forward[idx] + reversed[optionCount - 1 - idx]) / 2.0
        }
        return averaged
    }

    /// Applies calibration temperature in float32: `softmax(log(max(p, 1e-12)) / T)` (`§5.2`).
    public static func applyTemperature(
        _ probabilities: [Float],
        temperature: Float
    ) throws(Format2CalibrationError) -> [Float] {
        guard !probabilities.isEmpty else {
            throw .emptyLogits
        }
        guard temperature.isFinite && temperature > 0 else {
            throw .invalidTemperature("T=\(temperature)")
        }
        if temperature == 1.0 {
            for prob in probabilities where !prob.isFinite {
                throw .nonFiniteLogits
            }
            return probabilities
        }
        let scaled = probabilities.map { prob -> Float in
            let clamped = max(prob, minProbabilityClamp)
            return logf(clamped) / temperature
        }
        return try softmax(codeLogits: scaled)
    }
}

/// Validated format-2 calibration file (`FORMAT2.md` §7).
public struct Format2Calibration: Equatable, Hashable, Sendable {
    public let promptFormat: Int
    public let orders: Int?
    public let temperaturePerPrim: [Format2QuestionKind: Float]
    public let temperaturePerBucket: [Format2QuestionKind: [Format2OptionBucket]]

    public static let uncalibrated = Format2Calibration(
        promptFormat: 2,
        orders: nil,
        temperaturePerPrim: [:],
        temperaturePerBucket: [:]
    )

    public init(
        promptFormat: Int = 2,
        orders: Int? = nil,
        temperaturePerPrim: [Format2QuestionKind: Float],
        temperaturePerBucket: [Format2QuestionKind: [Format2OptionBucket]] = [:]
    ) {
        self.promptFormat = promptFormat
        self.orders = orders
        self.temperaturePerPrim = temperaturePerPrim
        self.temperaturePerBucket = temperaturePerBucket
    }

    /// Parses and validates `CALIBRATION.json` / `CALIBRATION.gguf.json` (`FORMAT2.md` §7.1–7.2).
    public static func parse(
        jsonData: Data,
        expectedPromptFormat: Int = 2
    ) throws(Format2CalibrationError) -> Format2Calibration {
        let root: OrderedJSONValue
        do {
            root = try OrderedJSONValue.parse(jsonData)
        } catch {
            throw .invalidJSON(error.description)
        }
        guard case .object = root else {
            throw .invalidJSON("calibration root must be a JSON object")
        }
        let promptFormat: Int
        if let rawPrompt = root.field("prompt"), rawPrompt != .null {
            guard let parsedPrompt = rawPrompt.intValue else {
                throw .invalidJSON("'prompt' must be an integer")
            }
            guard parsedPrompt == expectedPromptFormat else {
                throw .wrongPromptFormat(expected: expectedPromptFormat, actual: parsedPrompt)
            }
            promptFormat = parsedPrompt
        } else {
            promptFormat = expectedPromptFormat
        }

        let orders =
            root.field("orders")?.intValue
            ?? root.field("fitted_on")?.field("orders")?.intValue
        let perPrim = try parsePerPrim(root.field("temperature_per_prim"))
        let perBucket = try parsePerBucket(root.field("temperature_per_bucket"))
        return Format2Calibration(
            promptFormat: promptFormat,
            orders: orders,
            temperaturePerPrim: perPrim,
            temperaturePerBucket: perBucket
        )
    }

    /// Resolves temperature `T` for `(kind, optionCount)` (`FORMAT2.md` §7.1).
    public func temperature(for kind: Format2QuestionKind, optionCount: Int) -> Float {
        if let buckets = temperaturePerBucket[kind] {
            for bucket in buckets where bucket.contains(optionCount: optionCount) {
                return bucket.temperature
            }
        }
        return temperaturePerPrim[kind] ?? 1.0
    }

    public var isUncalibrated: Bool {
        let primAllOne = temperaturePerPrim.values.allSatisfy { $0 == 1.0 }
        let bucketAllOne = temperaturePerBucket.values.allSatisfy { buckets in
            buckets.allSatisfy { $0.temperature == 1.0 }
        }
        return primAllOne && bucketAllOne
    }

    /// JSON metadata dictionaries for `GET /v1/models`.
    public func modelsJSONTemperatures() -> (prim: OrderedJSONValue, buckets: OrderedJSONValue) {
        let primEntries: [(String, OrderedJSONValue)] = Format2QuestionKind.allCases.compactMap {
            guard let temp = temperaturePerPrim[$0] else { return nil }
            return ($0.rawValue, .double(Double(temp)))
        }
        let bucketEntries: [(String, OrderedJSONValue)] = Format2QuestionKind.allCases.compactMap {
            guard let list = temperaturePerBucket[$0], !list.isEmpty else { return nil }
            let inner = list.map { ($0.keyString, OrderedJSONValue.double(Double($0.temperature))) }
            return ($0.rawValue, .object(inner))
        }
        return (.object(primEntries), .object(bucketEntries))
    }

    private static func parsePerPrim(
        _ value: OrderedJSONValue?
    ) throws(Format2CalibrationError) -> [Format2QuestionKind: Float] {
        guard let value, value != .null else { return [:] }
        guard case .object(let entries) = value else {
            throw .invalidJSON("temperature_per_prim must be a JSON object")
        }
        var out: [Format2QuestionKind: Float] = [:]
        for (key, rawTemp) in entries {
            guard let dbl = rawTemp.doubleValue, dbl.isFinite, dbl > 0 else {
                throw .invalidTemperature("temperature_per_prim[\(key)] must be positive finite")
            }
            if let kind = Format2QuestionKind(rawValue: key) {
                out[kind] = Float(dbl)
            }
        }
        return out
    }

    private static func parsePerBucket(
        _ value: OrderedJSONValue?
    ) throws(Format2CalibrationError) -> [Format2QuestionKind: [Format2OptionBucket]] {
        guard let value, value != .null else { return [:] }
        guard case .object(let entries) = value else {
            throw .invalidJSON("temperature_per_bucket must be a JSON object")
        }
        var out: [Format2QuestionKind: [Format2OptionBucket]] = [:]
        for (primKey, rawMap) in entries {
            guard case .object(let bucketEntries) = rawMap else {
                throw .invalidJSON("temperature_per_bucket[\(primKey)] must be a JSON object")
            }
            var parsedBuckets: [Format2OptionBucket] = []
            for (bucketKey, rawTemp) in bucketEntries {
                guard let dbl = rawTemp.doubleValue, dbl.isFinite, dbl > 0 else {
                    throw .invalidTemperature(
                        "temperature_per_bucket[\(primKey)][\(bucketKey)] must be positive finite"
                    )
                }
                let bucket = try Format2OptionBucket.parse(key: bucketKey, temperature: Float(dbl))
                parsedBuckets.append(bucket)
            }
            if let kind = Format2QuestionKind(rawValue: primKey) {
                out[kind] = parsedBuckets
            }
        }
        return out
    }
}

/// Assembled answer for `noul`, `choice`, or `score` (`FORMAT2.md` §6.1–6.3).
public enum Format2Answer: Equatable, Sendable {
    case noul(
        probability: Float,
        probabilities: [(String, Float)],
        confidence: Float
    )
    case choice(
        selectedKey: String,
        probabilities: [(String, Float)],
        confidence: Float
    )
    case score(
        expectedLevel: Double,
        legend: [(String, String)],
        probabilities: [(String, Float)],
        confidence: Float
    )

    public static func == (lhs: Format2Answer, rhs: Format2Answer) -> Bool {
        switch (lhs, rhs) {
        case (
            .noul(let probA, let mapA, let confA),
            .noul(let probB, let mapB, let confB)
        ):
            return probA == probB && confA == confB && pairsEqual(mapA, mapB)
        case (
            .choice(let selA, let mapA, let confA),
            .choice(let selB, let mapB, let confB)
        ):
            return selA == selB && confA == confB && pairsEqual(mapA, mapB)
        case (
            .score(let expA, let legA, let mapA, let confA),
            .score(let expB, let legB, let mapB, let confB)
        ):
            return expA == expB && confA == confB
                && stringPairsEqual(legA, legB) && pairsEqual(mapA, mapB)
        default:
            return false
        }
    }

    private static func pairsEqual(
        _ lhs: [(String, Float)],
        _ rhs: [(String, Float)]
    ) -> Bool {
        lhs.count == rhs.count && zip(lhs, rhs).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 }
    }

    private static func stringPairsEqual(
        _ lhs: [(String, String)],
        _ rhs: [(String, String)]
    ) -> Bool {
        lhs.count == rhs.count && zip(lhs, rhs).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 }
    }

    public var probabilities: [(String, Float)] {
        switch self {
        case .noul(_, let probs, _), .choice(_, let probs, _), .score(_, _, let probs, _):
            return probs
        }
    }

    public var confidence: Float {
        switch self {
        case .noul(_, _, let conf), .choice(_, _, let conf), .score(_, _, _, let conf):
            return conf
        }
    }

    /// Assembles a typed format-2 answer from calibrated probabilities in request option order.
    public static func assemble(
        question: Format2Question,
        calibratedProbabilities: [Float]
    ) throws(Format2CalibrationError) -> Format2Answer {
        guard calibratedProbabilities.count == question.keys.count, !calibratedProbabilities.isEmpty
        else {
            throw .emptyLogits
        }
        let pairs = Array(zip(question.keys, calibratedProbabilities))
        var bestIdx = 0
        var bestProb = calibratedProbabilities[0]
        for idx in 1..<calibratedProbabilities.count where calibratedProbabilities[idx] > bestProb {
            bestProb = calibratedProbabilities[idx]
            bestIdx = idx
        }
        switch question.kind {
        case .noul:
            let pTrue = pairs.first(where: { $0.0 == "true" })?.1 ?? calibratedProbabilities[0]
            return .noul(probability: pTrue, probabilities: pairs, confidence: bestProb)
        case .choice:
            return .choice(
                selectedKey: question.keys[bestIdx],
                probabilities: pairs,
                confidence: bestProb
            )
        case .score:
            let expected = calibratedProbabilities.enumerated().reduce(0.0) { acc, item in
                acc + Double(item.offset) * Double(item.element)
            }
            let legend = Array(zip(question.keys, question.options))
            return .score(
                expectedLevel: expected,
                legend: legend,
                probabilities: pairs,
                confidence: bestProb
            )
        }
    }

    /// Serializes the answer in `/v1/systemone` response shape (`FORMAT2.md` §6 & §8).
    public func toOrderedJSON() -> OrderedJSONValue {
        let probsJSON = OrderedJSONValue.object(
            probabilities.map { ($0.0, .double(Double($0.1))) }
        )
        switch self {
        case .noul(let pTrue, _, let conf):
            return .object([
                ("type", .string("noul")),
                ("noul", .double(Double(pTrue))),
                ("probabilities", probsJSON),
                ("confidence", .double(Double(conf))),
            ])
        case .choice(let selectedKey, _, let conf):
            return .object([
                ("type", .string("choice")),
                ("choice", .string(selectedKey)),
                ("probabilities", probsJSON),
                ("confidence", .double(Double(conf))),
            ])
        case .score(let expectedLevel, let legend, _, let conf):
            let legendJSON = OrderedJSONValue.object(
                legend.map { ($0.0, .string($0.1)) }
            )
            return .object([
                ("type", .string("score")),
                ("score", .double(expectedLevel)),
                ("legend", legendJSON),
                ("probabilities", probsJSON),
                ("confidence", .double(Double(conf))),
            ])
        }
    }
}
