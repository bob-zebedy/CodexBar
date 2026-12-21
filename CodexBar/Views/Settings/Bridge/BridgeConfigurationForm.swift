import SwiftUI
import UniformTypeIdentifiers

struct BridgeConfigurationForm: View {
    let configuration: BridgeConfiguration?
    let errorMessage: String?
    let save: (String, BridgePermissions) -> Void
    @FocusState private var nameFocused: Bool
    @State private var choosingDirectories = false
    @State private var name: String
    @State private var permissions: BridgePermissions

    init(configuration: BridgeConfiguration?, errorMessage: String?, save: @escaping (String, BridgePermissions) -> Void) {
        self.configuration = configuration
        self.errorMessage = errorMessage
        self.save = save
        _name = State(initialValue: configuration?.name ?? "")
        _permissions = State(initialValue: configuration?.permissions ?? .init())
    }

    var body: some View {
        BridgeSettingsPage(errorMessage: errorMessage) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("bridge.configuration.name")
                        TextField(text: $name) { EmptyView() }
                            .textFieldStyle(.roundedBorder)
                            .focused($nameFocused)
                            .onChange(of: name, initial: true) { _, value in
                                if value.count > BridgeConfiguration.maximumNameLength {
                                    name = String(value.prefix(BridgeConfiguration.maximumNameLength))
                                }
                            }
                            .onSubmit(submit)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Text("bridge.permissions.title")
                        VStack(spacing: 0) {
                            permission("bridge.permissions.sandbox.title", hint: "bridge.permissions.sandbox.description", selection: $permissions.sandbox) {
                                ForEach(BridgePermissions.Sandbox.allCases, id: \.self) { mode in
                                    Text(mode.title).tag(mode)
                                }
                            }
                            if permissions.sandbox == .workspaceWrite {
                                nestedPermission { directories }
                            }
                            Divider()
                            permission("bridge.permissions.network.title", hint: "bridge.permissions.network.description", selection: networkSelection) {
                                ForEach(BridgePermissions.Network.allCases, id: \.self) { network in
                                    Text(network.title).tag(network)
                                }
                            }
                            .disabled(permissions.sandbox == .fullAccess)
                            Divider()
                            permission("bridge.permissions.approval.title", hint: "bridge.permissions.approval.description", selection: $permissions.approval) {
                                ForEach(BridgePermissions.Approval.allCases, id: \.self) { approval in
                                    Text(approval.title).tag(approval)
                                }
                            }
                            if permissions.supportsInputException {
                                nestedPermission {
                                    permission("bridge.permissions.interactive.title", hint: "bridge.permissions.interactive.description", selection: interactiveInputSelection) {
                                        Text("bridge.permissions.interactive.deny").tag(false)
                                        Text("bridge.permissions.interactive.allow").tag(true)
                                    }
                                }
                            }
                            Divider()
                            permission("bridge.permissions.reviewer.title", hint: "bridge.permissions.reviewer.description", selection: $permissions.approvalsReviewer) {
                                ForEach(BridgePermissions.Reviewer.allCases, id: \.self) { reviewer in
                                    Text(reviewer.title).tag(reviewer)
                                }
                            }
                            .disabled(permissions.approval == .deny)
                        }
                        .padding(.horizontal, 14)
                        .bridgeSettingsGroup()
                    }
                }
                .padding(4)
            }
            .scrollBounceBehavior(.basedOnSize)
        } actions: {
            Button(action: submit) {
                if configuration == nil {
                    Text("common.action.create")
                } else {
                    Text("common.action.save")
                }
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(!canSave)
        }
        .onAppear { nameFocused = true }
    }

    // MARK: - 权限选项与可写目录

    private func permission(
        _ title: LocalizedStringResource, hint: LocalizedStringResource, selection: Binding<some Hashable>,
        @ViewBuilder options: () -> some View
    ) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(title)
                    .font(.system(size: 14, weight: .semibold))
                Spacer(minLength: 12)
                Picker(selection: selection, content: options) { Text(title) }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .fixedSize()
            }
            Text(hint)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 10)
    }

    /// 完全访问时显示实际生效的网络权限, 切回沙盒后仍沿用用户原来的选择
    private var networkSelection: Binding<BridgePermissions.Network> {
        Binding(get: { permissions.effectiveNetwork }, set: { permissions.network = $0 })
    }

    private var interactiveInputSelection: Binding<Bool> {
        // 关闭交互输入时省略该字段, 让 Bridge 按普通线程处理
        Binding(get: { permissions.allowsInteractiveInput == true }, set: { permissions.allowsInteractiveInput = $0 ? true : nil })
    }

    private func nestedPermission(@ViewBuilder content: () -> some View) -> some View {
        VStack(spacing: 0) {
            Divider()
            content()
        }
        .padding(.leading, 14)
    }

    private var directories: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text("bridge.permissions.directories.title")
                        .font(.system(size: 14, weight: .semibold))
                    Spacer()
                    Button("bridge.permissions.directories.add") { choosingDirectories = true }
                }
                Text("bridge.permissions.directories.description")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !permissions.writableRoots.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(permissions.writableRoots, id: \.self) { path in
                        HStack(spacing: 6) {
                            Button(role: .destructive) {
                                permissions.writableRoots.removeAll { $0 == path }
                            } label: {
                                Label("bridge.permissions.directories.remove", systemImage: "minus.circle.fill")
                                    .labelStyle(.iconOnly)
                                    .foregroundStyle(.red)
                                    .frame(width: 20, height: 20)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            Text(verbatim: path)
                                .font(.caption)
                                .textSelection(.enabled)
                        }
                    }
                }
            }
        }
        .padding(.vertical, 10)
        .fileImporter(isPresented: $choosingDirectories, allowedContentTypes: [.folder], allowsMultipleSelection: true) { result in
            guard case let .success(urls) = result else { return }
            for url in urls {
                let path = url.standardizedFileURL.path
                if !permissions.writableRoots.contains(path) {
                    permissions.writableRoots.append(path)
                }
            }
        }
    }

    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var canSave: Bool {
        !trimmedName.isEmpty && (configuration?.name != trimmedName || configuration?.permissions != permissions)
    }

    private func submit() {
        guard canSave else { return }
        save(trimmedName, permissions)
    }
}

// MARK: - 权限选项名称

extension BridgePermissions.Sandbox {
    var title: LocalizedStringResource {
        switch self {
        case .readOnly: "bridge.permissions.sandbox.read-only"
        case .workspaceWrite: "bridge.permissions.sandbox.workspace-write"
        case .fullAccess: "bridge.permissions.sandbox.full-access"
        }
    }
}

extension BridgePermissions.Network {
    var title: LocalizedStringResource {
        switch self {
        case .deny: "bridge.permissions.network.deny"
        case .allow: "bridge.permissions.network.allow"
        }
    }
}

extension BridgePermissions.Approval {
    var title: LocalizedStringResource {
        switch self {
        case .ask: "bridge.permissions.approval.ask"
        case .deny: "bridge.permissions.approval.deny"
        }
    }
}

extension BridgePermissions.Reviewer {
    var title: LocalizedStringResource {
        switch self {
        case .user: "bridge.permissions.reviewer.user"
        case .autoReview: "bridge.permissions.reviewer.auto-review"
        }
    }
}
