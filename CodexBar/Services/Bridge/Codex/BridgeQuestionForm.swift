import Foundation

nonisolated struct BridgeQuestionForm {
    struct Option {
        let label: String
        var description: String?

        var choice: BridgeJSON {
            let title = description.flatMap { $0.isEmpty ? nil : label + " — " + $0 } ?? label
            return ["const": .string(label), "title": .string(title)]
        }
    }

    struct Question {
        let key: String
        let title: String
        let options: [Option]
        let allowsOther: Bool

        private var otherValue: String? {
            guard allowsOther, !options.isEmpty else { return nil }
            var value = "__codexbar_other__"
            while options.contains(where: { $0.label == value }) {
                value += "_"
            }
            return value
        }

        func selection(in content: BridgeJSON) throws -> String? {
            let answer = try content.required(key, maxBytes: 8192)
            if answer == otherValue {
                return nil
            }
            guard options.isEmpty || options.contains(where: { $0.label == answer }) else { throw BridgeFailure("invalid_form_response") }
            return answer
        }

        func field(title: String, options language: BridgeApprovalOptions, textOnly: Bool) -> BridgeJSON {
            var field: [String: BridgeJSON] = ["type": "string", "title": .string(title)]
            if textOnly || options.isEmpty {
                field["minLength"] = .integer(1)
            } else {
                var choices = options.map(\.choice)
                if let otherValue {
                    choices.append(["const": .string(otherValue), "title": .string(language.otherAnswerTitle)])
                }
                field["oneOf"] = .array(choices)
            }
            return .object(field)
        }
    }

    let questions: [Question]

    init(_ questions: [Question]) {
        self.questions = questions
    }

    init?(userInput: BridgeJSON) {
        var questions: [Question] = []
        var keys = Set<String>()
        for question in userInput.elements {
            guard question["isSecret"] != .bool(true), let key = try? question.required("id"),
                  let title = question["question"].text, keys.insert(key).inserted else { return nil }
            var seen = Set<String>()
            let options = question["options"].elements.compactMap { option -> Option? in
                guard let label = option["label"].text, seen.insert(label).inserted else { return nil }
                return Option(label: label, description: option["description"].text)
            }
            questions.append(.init(key: key, title: title, options: options, allowsOther: question["isOther"] == .bool(true)))
        }
        guard !questions.isEmpty else { return nil }
        self.init(questions)
    }

    func indices(excluding answered: Set<Int>) -> [Int] {
        questions.indices.filter { !answered.contains($0) }
    }

    func summary(excluding answered: Set<Int> = []) -> String {
        indices(excluding: answered).map { questions[$0].title }.joined(separator: "\n")
    }

    func presentation(excluding answered: Set<Int> = [], options: BridgeApprovalOptions) -> BridgeJSON? {
        presentation(indices(excluding: answered), options: options, textOnly: false)
    }

    func customTextForm(for content: BridgeJSON, excluding answered: Set<Int>, options: BridgeApprovalOptions) throws -> BridgeJSON? {
        let indices = try indices(excluding: answered).filter { try questions[$0].selection(in: content) == nil }
        return presentation(indices, options: options, textOnly: true)
    }

    private func presentation(_ indices: [Int], options: BridgeApprovalOptions, textOnly: Bool) -> BridgeJSON? {
        guard let first = indices.first else { return nil }
        var fields: [String: BridgeJSON] = [:]
        var required: [BridgeJSON] = []
        for index in indices {
            let question = questions[index]
            fields[question.key] = question.field(title: indices.count == 1 ? "" : question.title, options: options, textOnly: textOnly)
            required.append(.string(question.key))
        }
        // 单题显示在表单标题, 多题分别显示在对应字段上方
        return [
            "message": .string(indices.count == 1 ? questions[first].title : ""),
            "requestedSchema": ["type": "object", "properties": .object(fields), "required": .array(required)]
        ]
    }

    func answer(_ question: Question, in content: BridgeJSON, customText: BridgeJSON) throws -> String {
        try question.selection(in: content) ?? customText.required(question.key, maxBytes: 8192)
    }
}
