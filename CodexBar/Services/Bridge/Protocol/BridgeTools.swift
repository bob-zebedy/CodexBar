import Foundation

nonisolated struct BridgeSubmission {
    enum Target {
        case workspace(String)
        case task(String, turn: String?)
    }

    let target: Target
    let message: String
    let operationID: String
    /// 重试时用完整参数的摘要核对 operationId, 防止把另一条消息当作原提交重放
    let argumentsDigest: Data
    var interactive = false
}

nonisolated enum BridgeCommand {
    case submit(BridgeSubmission)
    case wait(task: String, turn: String?, after: String?, seconds: Int)
    case respond(task: String, request: String, options: BridgeApprovalOptions)
    case interrupt(task: String, turn: String)
    case list(workspace: String?, status: String?, cursor: String?)
}

/// 工具声明和入参校验共用一份字段清单, 新增可选参数时两处都能识别
nonisolated enum BridgeTool: String, CaseIterable {
    case start = "codex_start"
    case wait = "codex_wait"
    case reply = "codex_reply"
    case respond = "codex_respond"
    case interrupt = "codex_interrupt"
    case list = "codex_list"

    var definition: BridgeJSON {
        let declaration = declaration
        let properties = Dictionary(uniqueKeysWithValues: declaration.inputs.map { ($0.rawValue, $0.schema(for: self)) })
        return [
            "name": .string(rawValue),
            "description": .string(declaration.description),
            "inputSchema": Self.objectSchema(
                properties,
                required: declaration.required.map(\.rawValue),
                keywords: ["additionalProperties": .bool(false)]
            ),
            "outputSchema": declaration.outputSchema
        ]
    }

    func parse(_ args: BridgeJSON) throws -> BridgeCommand {
        let declaration = declaration
        let allowed = Set(declaration.inputs.map(\.rawValue))
        guard let values = args.fields, values.keys.allSatisfy(allowed.contains) else { throw BridgeFailure("invalid_arguments") }
        if let missing = declaration.required.first(where: { values[$0.rawValue] == nil }) {
            throw BridgeFailure("invalid_argument", missing.rawValue)
        }
        func text(_ field: Field) throws -> String {
            try args.required(field.rawValue, maxBytes: field.maxBytes)
        }
        func optionalText(_ field: Field) throws -> String? {
            try values[field.rawValue].map { _ in try text(field) }
        }
        func submit(to target: BridgeSubmission.Target, message: Field) throws -> BridgeCommand {
            var submission = try BridgeSubmission(
                target: target,
                message: text(message),
                operationID: text(.operationID),
                argumentsDigest: BridgeStore.digest(args.data())
            )
            if let value = values["interactive"] {
                guard case let .bool(interactive) = value else { throw BridgeFailure("invalid_argument", "interactive") }
                submission.interactive = interactive
            }
            return .submit(submission)
        }
        switch self {
        case .start:
            return try submit(to: .workspace(text(.workspace)), message: .prompt)
        case .reply:
            return try submit(to: .task(text(.taskID), turn: optionalText(.turnID)), message: .message)
        case .respond:
            let options = try BridgeApprovalOptions(locale: optionalText(.locale))
            return try .respond(task: text(.taskID), request: text(.requestID), options: options)
        case .interrupt: return try .interrupt(task: text(.taskID), turn: text(.turnID))
        case .list: return try .list(workspace: optionalText(.workspace), status: optionalText(.status), cursor: optionalText(.cursor))
        case .wait:
            let seconds = try values[Field.timeoutSeconds.rawValue].map { value in
                guard let seconds = value.int, Field.waitRange.contains(seconds) else { throw BridgeFailure("invalid_argument", Field.waitConstraint) }
                return seconds
            }
            return try .wait(
                task: text(.taskID),
                turn: optionalText(.turnID),
                after: optionalText(.after),
                seconds: seconds ?? Field.waitRange.upperBound
            )
        }
    }
}

// MARK: - 工具声明

private nonisolated extension BridgeTool {
    nonisolated struct Declaration: Sendable {
        let description: String
        let required: [Field]
        let optional: [Field]
        let outputSchema: BridgeJSON

        var inputs: [Field] {
            required + optional
        }
    }

    var declaration: Declaration {
        switch self {
        case .start: Self.startDeclaration
        case .wait: Self.waitDeclaration
        case .reply: Self.replyDeclaration
        case .respond: Self.respondDeclaration
        case .interrupt: Self.interruptDeclaration
        case .list: Self.listDeclaration
        }
    }

    static let submissionReceiptSchema = resultSchema([
        "taskId": fieldSchema("ID of the task."),
        "turnId": fieldSchema("ID of the turn that received the prompt or message."),
        "cursor": fieldSchema("Pass as after to codex_wait with the returned taskId and turnId.")
    ], required: ["taskId", "turnId", "cursor"])

    static let startDeclaration = Declaration(
        description: "Use when the user asks Codex to work on a new task in a workspace directory. Reuse operationId when retrying. Call codex_wait with the returned cursor.",
        required: [.workspace, .prompt, .operationID],
        optional: [.interactive],
        outputSchema: submissionReceiptSchema
    )

    static let replyDeclaration = Declaration(
        description: "Send instructions to the active turn or start a follow-up turn. Reuse operationId on retry. Call codex_wait with the returned cursor.",
        required: [.taskID, .message, .operationID],
        optional: [.turnID],
        outputSchema: submissionReceiptSchema
    )

    static let waitDeclaration = Declaration(
        description: "Read turn progress. Follow nextAction even after completion. Show formRequired instructions to the user. Call again with nextCursor as after while the turn is running or hasMore is true."
            + " On cursor_expired, discard previously collected result text and process this page's result and events."
            + " Honor retryAfterSeconds and report history_unavailable. After an outcome_unknown submission, check again with taskId only. A later turn alone cannot confirm delivery.",
        required: [.taskID],
        optional: [.turnID, .after, .timeoutSeconds],
        outputSchema: resultSchema([
            "taskId": fieldSchema("ID of the task."),
            "turnId": fieldSchema("ID of the turn described by this page."),
            "status": enumSchema("Current status of the turn. A blocking question or approval can report waiting.", BridgeTurnStatus.allCases.map(\.rawValue)),
            "events": fieldSchema("One page of progress events. The other fields depend on each event's type.", type: "array", keywords: [
                "items": objectSchema([
                    "type": fieldSchema("Type of progress event."),
                    "summary": fieldSchema("Short progress text, when available.")
                ], required: ["type"])
            ]),
            "nextCursor": fieldSchema("Pass as after to codex_wait for the same task and turn."),
            "hasMore": fieldSchema("Whether more events, answer text, or history recovery remain to be read.", type: "boolean"),
            "pendingRequests": fieldSchema("Open questions and approvals for this turn.", type: "array", keywords: [
                "items": objectSchema([
                    "requestId": fieldSchema("ID of the question or approval."),
                    "kind": enumSchema("Whether the request is an approval or needs input.", ["approval", "input"]),
                    "summary": fieldSchema("Summary of what the request asks the user to do."),
                    "status": enumSchema("Present when delivery of a previous response could not be confirmed.", ["outcome_unknown"])
                ], required: ["requestId", "kind", "summary"])
            ]),
            "freshness": enumSchema("Whether this page reflects current state or history is still being reconciled.", ["current", "reconciling"]),
            "retryAfterSeconds": fieldSchema("Delay in seconds before calling codex_wait again, when returned.", type: "integer"),
            "warning": enumSchema("cursor_expired means previously collected answer text must be discarded before reading this page.", ["cursor_expired"]),
            "result": fieldSchema("One page of final answer text for a completed turn. Append pages in cursor order. Null means no text was returned on this page.", type: ["string", "null"]),
            "resultAvailable": fieldSchema("Whether final answer text is available for the completed turn.", type: "boolean"),
            "resultWarning": enumSchema("Reason the result or its history could not be read.", ["history_unavailable", "result_too_large"]),
            "pendingRequestWarning": enumSchema("Some questions are deferred because the pending request capacity was reached.", ["question_capacity_reached"]),
            "failureMessage": fieldSchema("Error reported for a failed turn, when available."),
            "nextAction": objectSchema([
                "tool": enumSchema("Tool to call for the next question or approval.", ["codex_respond"]),
                "arguments": objectSchema([
                    "taskId": fieldSchema("Task that owns the request."),
                    "requestId": fieldSchema("Request to present to the user.")
                ], required: ["taskId", "requestId"])
            ], required: ["tool", "arguments"]),
            "formRequired": fieldSchema("Instructions to show the user when the next request requires a capability or handoff the client cannot provide.")
        ], required: ["taskId", "turnId", "status", "events", "nextCursor", "hasMore", "pendingRequests", "freshness"])
    )

    static let respondDeclaration = Declaration(
        description: "Open a pending question or approval in this client's MCP form. Submit the answer through the form. Pass any returned cursor to codex_wait.",
        required: [.taskID, .requestID],
        optional: [.locale],
        outputSchema: resultSchema([
            "status": enumSchema("Whether the response was submitted or the user dismissed a non-blocking question. Use codex_wait to confirm the outcome.", ["submitted", "dismissed"]),
            "requestId": fieldSchema("ID of the question or approval."),
            "taskId": fieldSchema("Task ID when the response is sent as a task message."),
            "turnId": fieldSchema("Turn that received the response when it was sent as a task message."),
            "cursor": fieldSchema("Pass as after to codex_wait with the returned taskId and turnId. When absent, continue with the previous codex_wait nextCursor.")
        ], required: ["status", "requestId"])
    )

    static let interruptDeclaration = Declaration(
        description: "Request interruption of one specific turn. Check codex_wait for the confirmed outcome.",
        required: [.taskID, .turnID],
        optional: [],
        outputSchema: resultSchema([
            "status": enumSchema(
                "interrupt_requested means the request was sent. Otherwise this is the turn's confirmed terminal status.",
                ["interrupt_requested"] + BridgeTurnStatus.allCases.filter(\.isTerminal).map(\.rawValue)
            ),
            "turnId": fieldSchema("ID of the target turn when the interruption request was sent.")
        ], required: ["status"])
    )

    static let listDeclaration = Declaration(
        description: "Find tasks created with the current Bridge token, optionally filtering by workspace and latest turn status.",
        required: [],
        optional: [.workspace, .status, .cursor],
        outputSchema: resultSchema([
            "tasks": fieldSchema("One page of tasks from the current Bridge token.", type: "array", keywords: [
                "items": objectSchema([
                    "taskId": fieldSchema("ID of the task."),
                    "workspace": fieldSchema("Absolute path to the task's workspace on the Mac running CodexBar."),
                    "title": fieldSchema("Title recorded for the task."),
                    "turnId": fieldSchema("Latest turn ID, or null before a turn is known.", type: ["string", "null"]),
                    "status": enumSchema("Status of the latest turn.", BridgeTurnStatus.allCases.map(\.rawValue)),
                    "updatedAt": fieldSchema("Last update time in Unix seconds.", type: "number")
                ], required: ["taskId", "workspace", "title", "turnId", "status", "updatedAt"])
            ]),
            "nextCursor": fieldSchema("Pass as cursor to codex_list with the same token and filters. Null marks the last page.", type: ["string", "null"])
        ], required: ["tasks", "nextCursor"])
    )

    // MARK: - JSON Schema 构造

    /// 成功时各工具有自己的必填字段, 失败时只要求 error 和 message
    static func resultSchema(_ successProperties: [String: BridgeJSON], required: [String]) -> BridgeJSON {
        var properties = successProperties
        properties["error"] = fieldSchema("Bridge error code when the tool call fails.")
        properties["message"] = fieldSchema("Details about the error.")
        return objectSchema(properties, keywords: [
            "anyOf": [
                ["required": .array(required.map(BridgeJSON.string))],
                ["required": ["error", "message"]]
            ]
        ])
    }

    static func fieldSchema(_ description: String, type: BridgeJSON = "string", keywords: [String: BridgeJSON] = [:]) -> BridgeJSON {
        var schema = keywords
        schema["type"] = type
        schema["description"] = .string(description)
        return .object(schema)
    }

    static func enumSchema(_ description: String, _ values: [String]) -> BridgeJSON {
        fieldSchema(description, keywords: ["enum": .array(values.map(BridgeJSON.string))])
    }

    static func objectSchema(
        _ properties: [String: BridgeJSON],
        required: [String]? = nil,
        keywords: [String: BridgeJSON] = [:]
    ) -> BridgeJSON {
        var schema = keywords
        schema["type"] = "object"
        schema["properties"] = .object(properties)
        schema["required"] = required.map { .array($0.map(BridgeJSON.string)) }
        return .object(schema)
    }
}

// MARK: - 输入参数

private nonisolated extension BridgeTool {
    enum Field: String, Sendable {
        case taskID = "taskId"
        case turnID = "turnId"
        case requestID = "requestId"
        case operationID = "operationId"
        case workspace, prompt, message, after, cursor, status, timeoutSeconds, locale, interactive

        static let waitRange = 0 ... 30
        static var waitConstraint: String {
            "timeoutSeconds must be an integer from \(waitRange.lowerBound) to \(waitRange.upperBound) seconds, inclusive."
        }

        var maxBytes: Int {
            switch self {
            case .taskID, .turnID, .requestID, .operationID: 512
            case .workspace: Int(PATH_MAX)
            case .prompt, .message: 256 * 1024
            case .after, .cursor, .status: 8192
            case .locale: 128
            case .timeoutSeconds, .interactive: 0
            }
        }

        func description(for tool: BridgeTool) -> String {
            switch self {
            case .interactive: "Only for a person starting a task in an interactive session with the configured input exception. Ask them before creating a user thread. Omit for automation and delegated subtasks."
            case .workspace: "Absolute path to an existing workspace directory on the Mac running CodexBar. Expand ~ before calling. Paths cannot contain NUL."
            case .prompt: "Initial instructions for the new Codex task."
            case .message: "Instructions for the specified Codex task."
            case .operationID: "Choose a new ID per submission. Retry with the same token, tool and arguments, including this ID. Changed arguments cause operation_conflict."
            case .taskID: "ID of a task created with the current Bridge token. Use the taskId from codex_start or codex_list."
            case .turnID where tool == .wait: "Must match the turn in after if given. Omit to read that cursor's turn, or the latest turn when after is also omitted."
            case .turnID where tool == .reply: "Pass the current running or waiting turnId to steer it. Omit to start a follow-up when task status is known and no turn is active."
            case .turnID: "Exact turnId of the task to interrupt. Use the turnId returned by codex_start, codex_reply or codex_wait."
            case .after: "Use cursor from codex_start, codex_reply or codex_respond, or nextCursor from codex_wait, for the same task and turn. Omit for a snapshot at the current position."
            case .requestID: "Use requestId from this task's codex_wait.pendingRequests while the request is open. The form collects the user's answer."
            case .locale: "BCP 47 tag of the current conversation, such as zh-CN. Simplified Chinese tags select Chinese approval and custom-answer labels. Other or omitted tags use English."
            case .cursor: "Omit for the first page. For the next page, pass nextCursor from codex_list unchanged with the same token and filters. A null nextCursor ends the list."
            case .status: "Match the latest turn status exactly (\(BridgeTurnStatus.allCases.map(\.rawValue).joined(separator: ", "))). Omit for all statuses. Other values match no tasks."
            case .timeoutSeconds: "\(Self.waitConstraint) Defaults to \(Self.waitRange.upperBound). Use 0 to return immediately. For longer waits, call again with nextCursor as after."
            }
        }

        func schema(for tool: BridgeTool) -> BridgeJSON {
            let description = description(for: tool)
            if self == .interactive {
                return BridgeTool.fieldSchema(description, type: "boolean", keywords: ["default": .bool(false)])
            }
            if self == .timeoutSeconds {
                return BridgeTool.fieldSchema(description, type: "integer", keywords: [
                    "minimum": .integer(Self.waitRange.lowerBound),
                    "maximum": .integer(Self.waitRange.upperBound),
                    "default": .integer(Self.waitRange.upperBound)
                ])
            }
            // maxLength 按字符计数, 这里的上限按 UTF-8 字节计算, 由解析入口检查
            return BridgeTool.fieldSchema("\(description) Use 1 to \(maxBytes) UTF-8 bytes.", keywords: ["minLength": .integer(1)])
        }
    }
}
