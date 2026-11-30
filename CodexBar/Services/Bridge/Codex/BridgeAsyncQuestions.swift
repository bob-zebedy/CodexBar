import Foundation

nonisolated struct BridgeAsyncQuestions {
    static let maximumBytes = 32 * 1024
    let itemID: String
    let form: BridgeQuestionForm

    init?(_ item: BridgeJSON) {
        let input = item["questions"]
        guard item["type"] == "agentMessage", item["delivery"] == "async",
              let id = try? item.required("id"), !input.elements.isEmpty,
              let size = try? input.data().count, size <= Self.maximumBytes else { return nil }
        var questions: [BridgeQuestionForm.Question] = []
        for (index, value) in input.elements.enumerated() {
            guard value["isSecret"] != .bool(true), let title = try? value.required("title", maxBytes: 8192) else { return nil }
            var options: [BridgeQuestionForm.Option] = []
            if value["options"] != .null {
                guard case let .array(choices) = value["options"] else { return nil }
                var seen = Set<String>()
                for choice in choices {
                    guard let label = choice.text, !label.isEmpty else { return nil }
                    if seen.insert(label).inserted {
                        options.append(.init(label: label))
                    }
                }
            }
            questions.append(.init(key: "q\(index + 1)", title: title, options: options, allowsOther: true))
        }
        itemID = id
        form = BridgeQuestionForm(questions)
    }

    static func replyIndices(in item: BridgeJSON) -> [String: Set<Int>] {
        guard item["type"] == "userMessage", let data = try? item.data(),
              let decoded = try? JSONDecoder().decode(ActivityItem.self, from: data), let replies = decoded.questionReplies else { return [:] }
        // 正文有大小上限, 超出该范围的序号不可能属于有效表单
        return Dictionary(grouping: replies, by: \.itemID).mapValues { group in
            Set(group.lazy.map(\.index).filter { $0 < maximumBytes })
        }
    }

    func isAnswered(by indices: Set<Int>) -> Bool {
        form.questions.indices.allSatisfy(indices.contains)
    }

    func reply(to content: BridgeJSON, customText: BridgeJSON = .null, excluding answered: Set<Int>) throws -> String {
        let remaining = form.indices(excluding: answered)
        guard !remaining.isEmpty else { throw BridgeFailure("request_closed") }
        let answers: [BridgeJSON] = try remaining.map { index in
            let question = form.questions[index]
            let answer = try form.answer(question, in: content, customText: customText)
            // Codex 客户端用工具名, 消息 ID 和问题序号关联异步答复
            let key: BridgeJSON = ["request_user_input_async", .string(itemID), .integer(index)]
            return try ["questionItemId": .string(key.jsonText()), "question": .string(question.title), "answer": .string(answer)]
        }
        let payload = try BridgeJSON.array(answers).jsonText().replacingOccurrences(of: "<", with: #"\u003c"#)
        return "<send_user_message_question_reply>\n" + payload + "\n</send_user_message_question_reply>\n"
    }
}
