import Foundation

nonisolated struct BridgePermissions: Codable, Equatable, Sendable {
    enum Sandbox: String, CaseIterable, Codable, Sendable {
        case readOnly = "read-only"
        case workspaceWrite = "workspace-write"
        case fullAccess = "danger-full-access"

        var policyType: String {
            switch self {
            case .readOnly: "readOnly"
            case .workspaceWrite: "workspaceWrite"
            case .fullAccess: "dangerFullAccess"
            }
        }
    }

    enum Network: String, CaseIterable, Codable, Sendable {
        case deny, allow
    }

    enum Approval: String, CaseIterable, Codable, Sendable {
        case ask = "on-request"
        case deny = "never"
    }

    enum Reviewer: String, CaseIterable, Codable, Sendable {
        case user
        case autoReview = "auto-review"

        var appServerValue: String {
            switch self {
            case .user: "user"
            case .autoReview: "auto_review"
            }
        }
    }

    private static let profileName = "codexbar-bridge"

    var sandbox = Sandbox.readOnly
    var network = Network.deny
    var approval = Approval.ask
    var approvalsReviewer = Reviewer.user
    var writableRoots: [String] = []
    /// 完全访问且自动拒绝审批时, 只有显式开启此选项才允许提问
    /// 旧配置缺少此字段时仍按普通线程处理
    var allowsInteractiveInput: Bool?

    var supportsInputException: Bool {
        sandbox == .fullAccess && approval == .deny
    }

    var usesInteractiveInput: Bool {
        supportsInputException && allowsInteractiveInput == true
    }

    var standardFormInput: Bool {
        approval != .deny || usesInteractiveInput
    }

    var effectiveNetwork: Network {
        sandbox == .fullAccess ? .allow : network
    }

    func hasSamePolicy(as other: Self) -> Bool {
        sandbox == other.sandbox && effectiveNetwork == other.effectiveNetwork
            && approval == other.approval && approvalsReviewer == other.approvalsReviewer
            && (sandbox != .workspaceWrite || Set(writableRoots) == Set(other.writableRoots))
    }

    var isValid: Bool {
        writableRoots.allSatisfy { $0.hasPrefix("/") && !$0.utf8.contains(0) } && Set(writableRoots).count == writableRoots.count
    }

    func jsonText() throws -> String {
        guard isValid else { throw BridgeFailure("invalid_configuration") }
        return try JSONEncoder().encodeString(self)
    }

    static func decode(_ json: String) throws -> Self {
        guard let permissions = try? JSONDecoder().decode(Self.self, from: Data(json.utf8)), permissions.isValid else {
            throw BridgeFailure("invalid_configuration")
        }
        return permissions
    }

    func hasProtectedWritableRoot(under protected: String) -> Bool {
        sandbox == .workspaceWrite && writableRoots.contains { $0 == protected || $0.hasPrefix(protected + "/") }
    }

    func threadOptions(workspace: String, protectedDirectories: [String]) throws -> [String: BridgeJSON] {
        var options: [String: BridgeJSON] = [
            "cwd": .string(workspace), "approvalPolicy": .string(approval.rawValue), "approvalsReviewer": .string(approvalsReviewer.appServerValue)
        ]
        if sandbox == .fullAccess {
            options["sandbox"] = .string(sandbox.rawValue)
            return options
        }

        var filesystem: [String: BridgeJSON] = ["/": "read"]
        for path in protectedDirectories {
            filesystem[path] = "none"
        }
        if sandbox == .workspaceWrite {
            guard !protectedDirectories.contains(where: hasProtectedWritableRoot) else {
                throw BridgeFailure("invalid_configuration", "An additional writable directory is unavailable or protected.")
            }
            filesystem[":project_roots"] = "write"
            if protectedDirectories.contains(where: { workspace.hasPrefix($0 + "/") }) {
                filesystem[workspace] = "none"
            }
            // 保存配置后目录可能被替换成符号链接, 使用前重新核对实际路径
            for root in writableRoots {
                guard CodexPaths.canonicalPath(root) == root,
                      (try? URL(fileURLWithPath: root).resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
                    throw BridgeFailure("invalid_configuration", "An additional writable directory is unavailable or protected.")
                }
                filesystem[root] = "write"
            }
        }
        options["config"] = [
            "default_permissions": .string(Self.profileName),
            "permissions.\(Self.profileName)": [
                "filesystem": .object(filesystem),
                "network": ["enabled": .bool(network == .allow)]
            ]
        ]
        return options
    }

    /// 以上游返回的工作目录和实际权限为准, 配置写入成功仍可能有策略未生效
    func validate(_ result: BridgeJSON, workspace: String) throws {
        let policy = result["sandbox"]
        guard result["cwd"].text.map(CodexPaths.canonicalPath) == workspace, result["approvalPolicy"].text == approval.rawValue,
              result["approvalsReviewer"].text == approvalsReviewer.appServerValue, policy["type"].text == sandbox.policyType else {
            throw BridgeFailure("policy_mismatch")
        }
        guard sandbox != .fullAccess else { return }
        guard policy["networkAccess"] == .bool(network == .allow) else { throw BridgeFailure("policy_mismatch") }
        if sandbox == .workspaceWrite {
            guard policy["excludeTmpdirEnvVar"] == .bool(true), policy["excludeSlashTmp"] == .bool(true),
                  case let .array(roots) = policy["writableRoots"] else { throw BridgeFailure("policy_mismatch") }
            let paths = roots.compactMap(\.text)
            // Codex 可以从额外可写目录中省略已获授权的工作区根目录
            guard paths.count == roots.count, paths.allSatisfy({ $0.hasPrefix("/") }),
                  Set(paths.map(CodexPaths.canonicalPath)).subtracting([workspace]) == Set(writableRoots).subtracting([workspace]) else {
                throw BridgeFailure("policy_mismatch")
            }
        }
    }
}
