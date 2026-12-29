import BasalRuntime
import DecisionContract
import Foundation

/// Renders `bench/fixtures/qualification-fixtures.json` using production `BasalRuntime`'s
/// `Format2PromptRenderer` so the macOS CPU reference XPC service evaluates 100% identical
/// prompts, state prefixes, and calibration temperatures without duplicating format-2 code (`078`).
enum QualificationPromptRenderer {
    private struct QuestionEntry {
        let identifier: String
        let question: String
        let answers: [String]
    }

    private struct RenderContext {
        let renderer: Format2PromptRenderer
        let calibration: Format2Calibration
    }

    private struct PromptInput {
        let identifier: String
        let state: String
        let question: String
        let answers: [String]
        let kind: Format2QuestionKind
        let language: Format2Language?
    }

    static func renderSuite(
        modelDirPath: String,
        fixturesPath: String,
        outPath: String
    ) throws {
        let modelDir = try BasalModelDirectory.load(
            directoryPath: modelDirPath,
            tokenizerBindingPolicy: .unboundHarness
        )
        let context = RenderContext(
            renderer: Format2PromptRenderer(
                chatTemplate: modelDir.chatTemplate,
                neutralizer: Format2Neutralizer(specialTokenNames: modelDir.specialTokenNames)
            ),
            calibration: modelDir.calibration
        )
        let rawData = try Data(contentsOf: URL(fileURLWithPath: fixturesPath))
        guard let root = try JSONSerialization.jsonObject(with: rawData) as? [String: Any],
            let states = root["states"] as? [String: String],
            let rawTypical = root["typical_questions"] as? [[String: Any]],
            let rawWorst = root["worst_case_pl_5ans_questions"] as? [[String: Any]],
            let rawF2 = root["format2_type_fixtures"] as? [[String: Any]]
        else {
            throw NSError(domain: "QualificationPromptRenderer", code: 1, userInfo: nil)
        }

        let typicalQs = rawTypical.compactMap(parseQuestion)
        let worstQs = rawWorst.compactMap(parseQuestion)
        let shapeCases = try buildShapeCases(
            states: states,
            typicalQs: typicalQs,
            worstQs: worstQs,
            context: context
        )
        let agreementPrompts = try buildAgreementPrompts(
            states: states,
            typicalQs: typicalQs,
            rawFormat2: rawF2,
            context: context
        )
        let output: [String: Any] = [
            "normalize_nfc": modelDir.requiresNFCBeforeTokenize,
            "option_code_probe_prompt": context.renderer.optionCodeProbePrompt(),
            "option_codes": Format2OptionCodes.codes,
            "shape_cases": shapeCases,
            "agreement_prompts": agreementPrompts,
            "state_reuse_prompts": Array(agreementPrompts.prefix(6)),
            "tok01_states": buildTokenizerStates(states: states, renderer: context.renderer),
        ]
        let outData = try JSONSerialization.data(
            withJSONObject: output,
            options: [.prettyPrinted, .sortedKeys]
        )
        try outData.write(to: URL(fileURLWithPath: outPath), options: .atomic)
    }

    private static func buildShapeCases(
        states: [String: String],
        typicalQs: [QuestionEntry],
        worstQs: [QuestionEntry],
        context: RenderContext
    ) throws -> [[String: Any]] {
        var shapeCases: [[String: Any]] = []
        for stateKey in ["median_pl", "window_pl", "median_en", "window_en"] {
            guard let stateText = states[stateKey] else { continue }
            for qCount in [0, 1, 3, 9] {
                let prompts = try renderQuestionBatch(
                    Array(typicalQs.prefix(qCount)),
                    state: stateText,
                    context: context
                )
                shapeCases.append([
                    "questionCount": qCount,
                    "fixtureProfile": "typical",
                    "stateLengthKind": stateKey,
                    "prompts": prompts,
                ])
            }
        }
        if let windowPL = states["window_pl"], !worstQs.isEmpty {
            let expanded = (0..<9).map { idx in
                let src = worstQs[idx % worstQs.count]
                return QuestionEntry(
                    identifier: "\(src.identifier)_\(idx + 1)",
                    question: src.question,
                    answers: src.answers
                )
            }
            for qCount in [1, 3, 9] {
                let prompts = try renderQuestionBatch(
                    Array(expanded.prefix(qCount)),
                    state: windowPL,
                    context: context
                )
                shapeCases.append([
                    "questionCount": qCount,
                    "fixtureProfile": "worst_case_pl_5ans",
                    "stateLengthKind": "window_pl",
                    "prompts": prompts,
                ])
            }
        }
        return shapeCases
    }

    private static func buildAgreementPrompts(
        states: [String: String],
        typicalQs: [QuestionEntry],
        rawFormat2: [[String: Any]],
        context: RenderContext
    ) throws -> [[String: Any]] {
        var prompts: [[String: Any]] = []
        if let medianPL = states["median_pl"] {
            prompts.append(
                contentsOf: try renderQuestionBatch(typicalQs, state: medianPL, context: context)
            )
        }
        for raw in rawFormat2 {
            guard let identifier = raw["id"] as? String,
                let kindRaw = raw["kind"] as? String,
                let kind = Format2QuestionKind(rawValue: kindRaw),
                let langRaw = raw["language"] as? String,
                let language = Format2Language(rawValue: langRaw),
                let stateKey = raw["state_key"] as? String,
                let stateText = states[stateKey],
                let question = raw["question"] as? String,
                let answers = raw["answers"] as? [String]
            else { continue }
            let input = PromptInput(
                identifier: identifier,
                state: stateText,
                question: question,
                answers: answers,
                kind: kind,
                language: language
            )
            prompts.append(try renderPrompt(input, context: context))
        }
        return prompts
    }

    private static func buildTokenizerStates(
        states: [String: String],
        renderer: Format2PromptRenderer
    ) -> [[String: Any]] {
        let keys = [
            "median_pl", "window_pl", "median_en", "window_en", "special_token_neutralization",
        ]
        return keys.compactMap { stateKey in
            guard let text = states[stateKey] else { return nil }
            return [
                "stateKey": stateKey,
                "text": renderer.neutralizer.neutralize(text),
                "charCount": text.count,
                "utf8Bytes": text.utf8.count,
            ]
        }
    }

    private static func renderQuestionBatch(
        _ entries: [QuestionEntry],
        state: String,
        context: RenderContext
    ) throws -> [[String: Any]] {
        try entries.map { entry in
            try renderPrompt(
                PromptInput(
                    identifier: entry.identifier,
                    state: state,
                    question: entry.question,
                    answers: entry.answers,
                    kind: .choice,
                    language: nil
                ),
                context: context
            )
        }
    }

    private static func parseQuestion(_ dict: [String: Any]) -> QuestionEntry? {
        guard let identifier = dict["id"] as? String,
            let question = dict["question"] as? String,
            let answers = dict["answers"] as? [String]
        else { return nil }
        return QuestionEntry(identifier: identifier, question: question, answers: answers)
    }

    private static func renderPrompt(
        _ input: PromptInput,
        context: RenderContext
    ) throws -> [String: Any] {
        let resolvedLang =
            input.language
            ?? Format2Language.detect(state: input.state, instructions: input.question)
        let f2Question = try Format2Question(
            name: input.identifier,
            kind: input.kind,
            instructions: input.question,
            language: resolvedLang,
            keys: input.answers,
            options: input.answers
        )
        let rendered = try context.renderer.render(state: input.state, question: f2Question)
        let temp = context.calibration.temperature(
            for: input.kind,
            optionCount: input.answers.count
        )
        return [
            "id": input.identifier,
            "state_prefix": rendered.statePrefix ?? "",
            "full_prompt": rendered.prompt,
            "option_count": input.answers.count,
            "temperature": Double(temp),
        ]
    }
}
