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
        case autoReview = "auto_review"
    }

    private static let profileName = "codexbar-bridge"

    var sandbox = Sandbox.readOnly
    var network = Network.deny
    var approval = Approval.ask
    var approvalsReviewer = Reviewer.user
    var writableRoots: [String] = []

    var effectiveNetwork: Network {
        sandbox == .fullAccess ? .allow : network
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

    func threadOptions(project: String, bridgeDirectory: URL) throws -> [String: BridgeJSON] {
        var options: [String: BridgeJSON] = [
            "cwd": .string(project), "approvalPolicy": .string(approval.rawValue), "approvalsReviewer": .string(approvalsReviewer.rawValue)
        ]
        if sandbox == .fullAccess {
            options["sandbox"] = .string(sandbox.rawValue)
            return options
        }

        let protected = CodexPaths.canonicalPath(bridgeDirectory.path)
        var filesystem: [String: BridgeJSON] = ["/": "read", protected: "none"]
        if sandbox == .workspaceWrite {
            filesystem[":project_roots"] = "write"
            for root in writableRoots {
                guard CodexPaths.canonicalPath(root) == root, root != protected, !root.hasPrefix(protected + "/"),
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

    func validate(_ result: BridgeJSON, project: String) throws {
        let policy = result["sandbox"]
        guard result["cwd"].text.map(CodexPaths.canonicalPath) == project, result["approvalPolicy"].text == approval.rawValue,
              result["approvalsReviewer"].text == approvalsReviewer.rawValue, policy["type"].text == sandbox.policyType else {
            throw BridgeFailure("policy_mismatch")
        }
        guard sandbox != .fullAccess else { return }
        guard policy["networkAccess"] == .bool(network == .allow) else { throw BridgeFailure("policy_mismatch") }
        if sandbox == .workspaceWrite {
            guard policy["excludeTmpdirEnvVar"] == .bool(true), policy["excludeSlashTmp"] == .bool(true),
                  case let .array(roots) = policy["writableRoots"] else { throw BridgeFailure("policy_mismatch") }
            let paths = roots.compactMap(\.text)
            // Codex 可以省略已由工作区隐含授权的项目根目录
            guard paths.count == roots.count, paths.allSatisfy({ $0.hasPrefix("/") }),
                  Set(paths.map(CodexPaths.canonicalPath)).subtracting([project]) == Set(writableRoots).subtracting([project]) else {
                throw BridgeFailure("policy_mismatch")
            }
        }
    }
}
