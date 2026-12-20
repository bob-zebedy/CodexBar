import Darwin
import Foundation
import os
import Testing

@Suite(.tags(.integration))
struct AppServerStartupTests {
    @Test func reusesRunningServiceWithoutAnInstalledCLI() async throws {
        let server = try AppServerWebSocketFixture { _ in }
        defer { server.close() }
        let startup = AppServerStartup(
            socketURL: server.url, environment: [:],
            installations: CodexInstallations(standalonePath: nil, bundledPath: nil)
        )
        try await startup.ensureStarted()
        try server.finish()
    }

    @Test(arguments: [false, true])
    func relocatedDesktopProvidesCLIForVersionAndStartup(usesFallback: Bool) async throws {
        let directory = try TestDirectory()
        defer { try? directory.remove() }
        let name = "Applications/Renamed Desktop.app"
        let app = directory.url.appendingPathComponent(name, isDirectory: true)
        let missing = directory.url.appendingPathComponent("missing.app")
        let info = try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "com.openai.codex"], format: .xml, options: 0)
        _ = try directory.write(info, to: "\(name)/Contents/Info.plist")
        let executable = try Self.executable(in: directory, """
        if [ "$4" = '--help' ]; then printf 'daemon start'; exit 0; fi
        [ "$*" = 'app-server daemon start' ] || exit 1
        printf ready > "$HOME/ready"
        """, named: "\(name)/Contents/Resources/codex")

        let bundle = try #require(CodexPaths.desktopApplication(registeredURL: usesFallback ? missing : app, fallbackURL: usesFallback ? app : missing))
        #expect(bundle.bundleURL.path == app.path)
        let environment = ["PATH": "", "HOME": directory.url.path]
        let installations = CodexPaths.resolveInstallations(environment: environment, bundledResourceURL: bundle.resourceURL)
        try #require(installations == .init(standalonePath: nil, bundledPath: executable.path))
        let versions = await CodexVersionService(environment: environment, installations: installations).fetchSnapshot()
        #expect(versions.installedItems.first?.result == .success(CodexVersionReader.minimumAppServerVersion))

        let ready = directory.url.appendingPathComponent("ready")
        let startup = AppServerStartup(environment: environment, installations: installations, probeConnection: {
            guard FileManager.default.fileExists(atPath: ready.path) else { throw AppServerConnectionError(code: ENOENT) }
        })
        try await startup.ensureStarted()
        #expect(FileManager.default.fileExists(atPath: ready.path))
    }

    @Test func startsMissingServiceWithResolvedEnvironmentAndBundledFallback() async throws {
        let directory = try TestDirectory()
        defer { try? directory.remove() }
        let unsupported = try Self.executable(in: directory, "exit 2", named: "old codex")
        let supported = try Self.executable(in: directory, """
        printf '%s\\n' "$*" >> "$HOME/calls"
        if [ "$4" = '--help' ]; then
            printf 'Usage: codex app-server daemon start [OPTIONS]'
        elif [ "$*" = 'app-server daemon start' ]; then
            /bin/mkdir -p "$CODEX_HOME/app-server-control" || exit 5
            /bin/ln -s "$TEST_SERVER_SOCKET" "$CODEX_HOME/app-server-control/app-server-control.sock" || exit 6
            printf '%s' "$CODEX_HOME" > "$HOME/started"
        else
            exit 4
        fi
        """, named: "fake codex")
        let server = try AppServerWebSocketFixture { _ in }
        defer { server.close() }
        let marker = directory.url.appendingPathComponent("started")
        let home = directory.url.appendingPathComponent("custom codex " + String(repeating: "x", count: 100), isDirectory: true)
        let socket = CodexPaths.appServerSocket(in: home)
        try #require(socket.path.utf8.count >= MemoryLayout.size(ofValue: sockaddr_un().sun_path))
        let environment = ["HOME": directory.url.path, "CODEX_HOME": home.path, "TEST_SERVER_SOCKET": server.url.path]
        let startup = AppServerStartup(
            socketURL: socket, environment: environment,
            installations: CodexInstallations(standalonePath: unsupported.path, bundledPath: supported.path)
        )
        try await startup.ensureStarted()
        try server.finish()
        let replacement = try AppServerWebSocketFixture { _ in }
        defer { replacement.close() }
        try FileManager.default.removeItem(at: socket)
        try FileManager.default.createSymbolicLink(at: socket, withDestinationURL: replacement.url)
        try await startup.ensureStarted()
        try replacement.finish()
        #expect(try String(contentsOf: marker, encoding: .utf8) == environment["CODEX_HOME"])
        #expect(try String(contentsOf: directory.url.appendingPathComponent("calls"), encoding: .utf8) == """
        app-server daemon start --help
        app-server daemon start

        """)
    }

    @Test(arguments: [EACCES, EPERM, ENOTSOCK])
    func doesNotStartServiceForOtherConnectionErrors(_ code: Int32) async throws {
        let startup = AppServerStartup(
            environment: [:], installations: CodexInstallations(standalonePath: nil, bundledPath: nil),
            probeConnection: { throw AppServerConnectionError(code: code) }
        )
        do {
            try await startup.ensureStarted()
            Issue.record("Expected connection failure")
        } catch let error as AppServerConnectionError {
            #expect(error.code == code)
        }
    }

    @Test func reportsMissingAndUnsupportedInstallations() async throws {
        let directory = try TestDirectory()
        defer { try? directory.remove() }
        let unsupported = try Self.executable(in: directory, "exit 2", named: "fake codex")
        for path in [nil, unsupported.path] {
            let startup = AppServerStartup(
                environment: [:], installations: CodexInstallations(standalonePath: path, bundledPath: nil),
                probeConnection: { throw AppServerConnectionError(code: ECONNREFUSED) }
            )
            do {
                try await startup.ensureStarted()
                Issue.record("Expected startup failure")
            } catch let error as AppServerStartup.StartupError {
                switch error {
                case .notInstalled: #expect(path == nil)
                case .unsupportedCommand: #expect(path != nil)
                default: Issue.record("Unexpected error: \(error)")
                }
            }
        }
    }

    // MARK: - 启动失败与并发启动

    @Test(arguments: ["exit 7", "exit 0", "trap '' TERM; while :; do :; done"])
    func boundsFailedStartsAndReadinessRetries(_ body: String) async throws {
        let directory = try TestDirectory()
        defer { try? directory.remove() }
        let command = try Self.executable(in: directory, """
        if [ "$4" = '--help' ]; then
            printf 'Usage: codex app-server daemon start [OPTIONS]'
            exit 0
        fi
        printf 'start\\n' >> "$HOME/calls"
        \(body)
        """, named: "fake codex")
        let startup = AppServerStartup(
            environment: ["HOME": directory.url.path],
            installations: CodexInstallations(standalonePath: command.path, bundledPath: nil),
            commandTimeout: 0.3, readinessAttempts: 2,
            probeConnection: { throw AppServerConnectionError(code: ECONNREFUSED) }
        )
        let started = ContinuousClock.now
        do {
            try await startup.ensureStarted()
            Issue.record("Expected startup failure")
        } catch let error as AppServerStartup.StartupError {
            switch error {
            case let .commandFailed(code): #expect(body == "exit 7" && code == 7)
            case .notReady: #expect(body == "exit 0")
            case .timeout: #expect(body.hasPrefix("trap"))
            default: Issue.record("Unexpected error: \(error)")
            }
        }
        #expect(started.duration(to: .now) < .seconds(3))
        #expect(try String(contentsOf: directory.url.appendingPathComponent("calls"), encoding: .utf8) == "start\n")
    }

    @Test func rechecksConnectionBeforeIssuingStart() async throws {
        let directory = try TestDirectory()
        defer { try? directory.remove() }
        let command = try Self.executable(in: directory, """
        if [ "$4" != '--help' ]; then
            printf 'unexpected start' > "$HOME/started"
            exit 1
        fi
        printf 'Usage: codex app-server daemon start [OPTIONS]'
        """, named: "fake codex")
        let probes = OSAllocatedUnfairLock(initialState: 0)
        let startup = AppServerStartup(
            environment: ["HOME": directory.url.path],
            installations: CodexInstallations(standalonePath: command.path, bundledPath: nil),
            probeConnection: {
                let count = probes.withLock { $0 += 1
                    return $0
                }
                if count == 1 {
                    throw AppServerConnectionError(code: ENOENT)
                }
            }
        )
        try await startup.ensureStarted()
        #expect(probes.withLock { $0 } == 2)
        #expect(!FileManager.default.fileExists(atPath: directory.url.appendingPathComponent("started").path))
    }

    @Test func reusesServiceEvenWhenTheStartCommandFails() async throws {
        let directory = try TestDirectory()
        defer { try? directory.remove() }
        let command = try Self.executable(in: directory, """
        if [ "$4" = '--help' ]; then printf 'daemon start'; exit 0; fi
        printf ready > "$PROCESS_TEST_DIR/started"
        exit 7
        """)
        let marker = directory.url.appendingPathComponent("started")
        let startup = AppServerStartup(
            environment: ["PROCESS_TEST_DIR": directory.url.path],
            installations: .init(standalonePath: command.path, bundledPath: nil),
            probeConnection: {
                if !FileManager.default.fileExists(atPath: marker.path) {
                    throw AppServerConnectionError(code: ENOENT)
                }
            }
        )
        try await startup.ensureStarted()
        #expect(FileManager.default.fileExists(atPath: marker.path))
    }

    @Test(arguments: ["help", "start"])
    func preventsOverlappingCommandsAndAllowsRetryAfterCancellation(_ stage: String) async throws {
        let directory = try TestDirectory()
        defer { try? directory.remove() }
        let command = try Self.executable(in: directory, """
        if [ -f "$PROCESS_TEST_DIR/retry" ]; then
            if [ "$4" = '--help' ]; then printf 'daemon start'
            else printf ready > "$PROCESS_TEST_DIR/started"; fi
            exit 0
        fi
        if [ "$4" = '--help' ] && [ "$PROCESS_TEST_STAGE" = 'start' ]; then printf 'daemon start'; exit 0; fi
        trap '' TERM
        printf blocked >> "$PROCESS_TEST_DIR/calls"
        printf ready > "$PROCESS_TEST_DIR/blocked"
        while :; do :; done
        """)
        let marker = directory.url.appendingPathComponent("started")
        let startup = AppServerStartup(
            environment: ["PROCESS_TEST_DIR": directory.url.path, "PROCESS_TEST_STAGE": stage],
            installations: .init(standalonePath: command.path, bundledPath: nil),
            probeConnection: {
                if !FileManager.default.fileExists(atPath: marker.path) {
                    throw AppServerConnectionError(code: ENOENT)
                }
            }
        )
        let task = Task { try await startup.ensureStarted() }
        defer { task.cancel() }
        try await directory.waitForFile("blocked")
        let joined = Task { try await startup.ensureStarted() }
        await Task.yield()
        joined.cancel()
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        await #expect(throws: CancellationError.self) { try await joined.value }
        #expect(!FileManager.default.fileExists(atPath: marker.path))
        #expect(try String(contentsOf: directory.url.appendingPathComponent("calls"), encoding: .utf8) == "blocked")
        _ = try directory.write("retry", to: "retry")
        try await startup.ensureStarted(trigger: .manual)
        #expect(FileManager.default.fileExists(atPath: marker.path))
    }

    // MARK: - 可执行文件与版本选择

    @Test func prefersStandaloneCLIWhenBothSupportStartup() async throws {
        let directory = try TestDirectory()
        defer { try? directory.remove() }
        func executable(named name: String) throws -> URL {
            try Self.executable(in: directory, """
            if [ "$4" = '--help' ]; then printf 'daemon start'; exit 0; fi
            [ "$*" = 'app-server daemon start' ] || exit 1
            printf '%s' '\(name)' > "$PROCESS_TEST_DIR/started"
            """, named: name)
        }
        let standalone = try executable(named: "standalone")
        let bundled = try executable(named: "bundled")
        let started = directory.url.appendingPathComponent("started")
        let startup = AppServerStartup(
            environment: ["PROCESS_TEST_DIR": directory.url.path],
            installations: .init(standalonePath: standalone.path, bundledPath: bundled.path),
            probeConnection: {
                guard FileManager.default.fileExists(atPath: started.path) else { throw AppServerConnectionError(code: ENOENT) }
            }
        )
        try await startup.ensureStarted()
        #expect(try String(contentsOf: started, encoding: .utf8) == "standalone")
    }

    @Test(arguments: ["0.164.0", "0.165.0-alpha.17.2", "unrecognized", "absent"])
    func selectsSupportedBundledVersionBeforeLaunching(cliVersion: String) async throws {
        let directory = try TestDirectory()
        defer { try? directory.remove() }
        let cli = try directory.executable("""
        if [ "$1" = '--version' ]; then printf '%s' '\(cliVersion)'; exit 0; fi
        printf unexpected > "$PROCESS_TEST_DIR/cli-command"
        exit 0
        """, named: "cli")
        let bundled = try Self.executable(in: directory, """
        if [ "$4" = '--help' ]; then printf 'daemon start'; exit 0; fi
        printf ready > "$PROCESS_TEST_DIR/ready"
        """, named: "bundled")
        let ready = directory.url.appendingPathComponent("ready")
        let startup = AppServerStartup(
            environment: ["PROCESS_TEST_DIR": directory.url.path],
            installations: .init(standalonePath: cliVersion == "absent" ? nil : cli.path, bundledPath: bundled.path),
            probeConnection: {
                guard FileManager.default.fileExists(atPath: ready.path) else { throw AppServerConnectionError(code: ENOENT) }
            }
        )
        try await startup.ensureStarted()
        #expect(FileManager.default.fileExists(atPath: ready.path))
        #expect(!FileManager.default.fileExists(atPath: directory.url.appendingPathComponent("cli-command").path))
    }

    @Test func rejectsOldVersionsBeforeCapabilityChecksOrStartup() async throws {
        let directory = try TestDirectory()
        defer { try? directory.remove() }
        let command = try directory.executable("""
        if [ "$1" = '--version' ]; then printf 'codex-cli 0.164.0'; exit 0; fi
        printf unexpected > "$PROCESS_TEST_DIR/called"
        """)
        let startup = AppServerStartup(
            environment: ["PROCESS_TEST_DIR": directory.url.path], installations: .init(standalonePath: command.path, bundledPath: command.path),
            probeConnection: { throw AppServerConnectionError(code: ECONNREFUSED) }
        )
        do {
            try await startup.ensureStarted()
            Issue.record("Expected minimum version rejection")
        } catch let AppServerError.unsupportedVersion(minimum) {
            #expect(minimum == "0.165.0")
        }
        #expect(!FileManager.default.fileExists(atPath: directory.url.appendingPathComponent("called").path))
    }

    // MARK: - 重试限制与请求合并

    @Test func automaticRetriesAreBoundedManualBypassesAndConnectionResetsBudget() async throws {
        let directory = try TestDirectory()
        defer { try? directory.remove() }
        let clock = OSAllocatedUnfairLock(initialState: ContinuousClock.now)
        let ready = OSAllocatedUnfairLock(initialState: false)
        let command = try Self.executable(in: directory, """
        if [ "$4" = '--help' ]; then printf 'daemon start'; exit 0; fi
        printf 'start\\n' >> "$PROCESS_TEST_DIR/calls"
        exit 7
        """)
        let startup = AppServerStartup(
            environment: ["PROCESS_TEST_DIR": directory.url.path], installations: .init(standalonePath: command.path, bundledPath: nil),
            probeConnection: {
                if !ready.withLock({ $0 }) {
                    throw AppServerConnectionError(code: ENOENT)
                }
            },
            now: { clock.withLock { $0 } }
        )
        for index in 0 ..< 3 {
            if index > 0 {
                clock.withLock { $0 = $0.advanced(by: .seconds(60)) }
            }
            do { try await startup.ensureStarted()
                Issue.record("Expected command failure")
            } catch let error as AppServerStartup.StartupError {
                guard case .commandFailed(7) = error else { throw error }
            }
            do { try await startup.ensureStarted()
                Issue.record("Expected automatic retry limit")
            } catch let error as AppServerStartup.StartupError {
                if index < 2 {
                    guard case .retryDeferred = error else { throw error }
                } else {
                    guard case .retryExhausted = error else { throw error }
                }
            }
        }
        await #expect(throws: AppServerStartup.StartupError.self) { try await startup.ensureStarted(trigger: .manual) }
        ready.withLock { $0 = true }
        try await startup.ensureStarted()
        ready.withLock { $0 = false }
        do { try await startup.ensureStarted()
            Issue.record("Expected a fresh automatic attempt")
        } catch let error as AppServerStartup.StartupError { guard case .commandFailed(7) = error else { throw error } }
        let calls = try String(contentsOf: directory.url.appendingPathComponent("calls"), encoding: .utf8)
        #expect(calls.split(separator: "\n").count == 5)
    }

    @Test func concurrentRequestsShareOneStartAndOneCancellationDoesNotCancelOthers() async throws {
        let directory = try TestDirectory()
        defer { try? directory.remove() }
        let command = try Self.executable(in: directory, """
        if [ "$4" = '--help' ]; then printf 'daemon start'; exit 0; fi
        printf 'start\\n' >> "$PROCESS_TEST_DIR/calls"
        printf waiting > "$PROCESS_TEST_DIR/waiting"
        while [ ! -f "$PROCESS_TEST_DIR/release" ]; do /bin/sleep 0.01; done
        printf ready > "$PROCESS_TEST_DIR/ready"
        """)
        let ready = directory.url.appendingPathComponent("ready")
        let startup = AppServerStartup(
            environment: ["PROCESS_TEST_DIR": directory.url.path], installations: .init(standalonePath: command.path, bundledPath: nil),
            probeConnection: {
                if !FileManager.default.fileExists(atPath: ready.path) {
                    throw AppServerConnectionError(code: ENOENT)
                }
            }
        )
        let first = Task { try await startup.ensureStarted() }
        defer { first.cancel() }
        try await directory.waitForFile("waiting")
        let second = Task { try await startup.ensureStarted(trigger: .manual) }
        defer { second.cancel() }
        try await Task.sleep(for: .milliseconds(50))
        first.cancel()
        _ = try directory.write("release", to: "release")
        await #expect(throws: CancellationError.self) { try await first.value }
        try await second.value
        #expect(try String(contentsOf: directory.url.appendingPathComponent("calls"), encoding: .utf8) == "start\n")
    }

    @Test func missingInstallationRemainsDistinctDuringCooldownAndAfterRetryLimit() async throws {
        let directory = try TestDirectory()
        defer { try? directory.remove() }
        let preferences = try TestPreferences()
        defer { preferences.remove() }
        let clock = OSAllocatedUnfairLock(initialState: ContinuousClock.now)
        let ready = OSAllocatedUnfairLock(initialState: false)
        let server = try AppServerWebSocketFixture { peer in
            try peer.completeInitialization()
            let account = try peer.readMessage()
            try peer.reply(to: account, result: ["account": NSNull()])
        }
        defer { server.close() }
        let startup = AppServerStartup(
            environment: [:], installations: .init(standalonePath: nil, bundledPath: nil),
            probeConnection: {
                if !ready.withLock({ $0 }) {
                    throw AppServerConnectionError(code: ENOENT)
                }
            },
            now: { clock.withLock { $0 } }
        )
        let service = CodexStatusService(socketURL: server.url, logStorage: nil, startup: startup)
        for _ in 0 ..< 4 {
            for _ in 0 ..< 2 {
                guard case .notInstalled = await service.fetchOutcome().outcome else {
                    Issue.record("Expected missing installation to survive retry throttling")
                    return
                }
            }
            clock.withLock { $0 = $0.advanced(by: .seconds(60)) }
        }
        let model = CodexStatusViewModel(service: service, defaults: preferences.defaults)
        model.refresh(trigger: .manual)
        #expect(try await waitForCondition(timeout: .seconds(2), pollInterval: .milliseconds(5)) { !model.isRefreshing })
        #expect(model.loadState == .notInstalled)
        #expect(model.snapshot == nil)
        await model.performConnectionAction(.reconnect)
        #expect(model.loadState == .notInstalled)
        let failure = CodexConnectionFailure.reconnect(AppServerStartup.StartupError.notInstalled.localizedDescription)
        #expect(model.connectionFailure == failure)
        ready.withLock { $0 = true }
        model.refresh(trigger: .manual)
        #expect(try await waitForCondition(timeout: .seconds(2), pollInterval: .milliseconds(5)) { !model.isRefreshing })
        #expect(model.loadState == .notLoggedIn)
        #expect(model.connectionFailure == failure)
        model.clearConnectionFailure()
        #expect(model.connectionFailure == nil)
        try server.finish()
    }

    // MARK: - 设置页重连与重启

    @Test func reconnectReplacesPreviousFailureAndClearsOnSuccess() async throws {
        let directory = try TestDirectory()
        defer { try? directory.remove() }
        let preferences = try TestPreferences()
        defer { preferences.remove() }
        let denied = OSAllocatedUnfairLock(initialState: true)
        let server = try AppServerWebSocketFixture { peer in
            try peer.completeInitialization()
            for _ in 0 ..< 2 {
                let account = try peer.readMessage()
                try peer.reply(to: account, result: ["account": NSNull()])
            }
        }
        defer { server.close() }
        let startup = AppServerStartup(
            environment: ["HOME": directory.url.path], installations: .init(standalonePath: nil, bundledPath: nil),
            probeConnection: {
                if denied.withLock({ $0 }) { throw AppServerConnectionError(code: EACCES) }
            }
        )
        let service = CodexStatusService(socketURL: server.url, logStorage: nil, startup: startup)
        let model = CodexStatusViewModel(service: service, defaults: preferences.defaults)
        await model.performConnectionAction(.restart)
        #expect(model.connectionFailure == .restart(AppServerStartup.StartupError.notInstalled.localizedDescription))
        await model.performConnectionAction(.reconnect)
        #expect(model.connectionFailure == .reconnect(String(localized: "settings.codex.connection.error.permission")))
        #expect(model.loadState == .initializationFailed)
        denied.withLock { $0 = false }
        await model.performConnectionAction(.reconnect)
        try #require(try await waitForCondition(timeout: .seconds(3), pollInterval: .milliseconds(5)) { !model.isRefreshing })
        #expect(model.connectionFailure == nil)
        #expect(model.codexConnectionInfo != nil)
        #expect(model.loadState == .notLoggedIn)
        try server.finish()
    }

    @Test func confirmedRestartRunsOnceAndRefreshesFromNewConnection() async throws {
        let directory = try TestDirectory()
        defer { try? directory.remove() }
        let preferences = try TestPreferences()
        defer { preferences.remove() }
        let command = try Self.executable(in: directory, """
        printf '%s\\n' "$*" >> "$HOME/calls"
        if [ "$*" = 'app-server daemon restart --help' ]; then printf 'daemon restart'; exit 0; fi
        [ "$*" = 'app-server daemon restart' ] || exit 7
        printf ready > "$HOME/entered"
        while [ ! -f "$HOME/release" ]; do /bin/sleep 0.01; done
        """)
        let release = directory.url.appendingPathComponent("release")
        let server = try AppServerWebSocketFixture(connections: 2) { peer in
            let restarted = FileManager.default.fileExists(atPath: release.path)
            let request = try peer.readMessage()
            try #require(request["method"] as? String == "initialize")
            try peer.reply(to: request, result: ["userAgent": restarted ? "codex/0.179.0" : "codex/0.165.0"])
            let initialized = try peer.readMessage()
            try #require(initialized["method"] as? String == "initialized")
            let account = try peer.readMessage()
            try #require(account["method"] as? String == "account/read")
            try peer.reply(to: account, result: ["account": NSNull()])
            if !restarted {
                let close = try peer.readPayload(opcode: 8)
                try peer.sendRaw(close, opcode: 8)
            }
        }
        defer { server.close() }
        var phases: [AppServerStartup.RestartPhase] = []
        let startup = AppServerStartup(
            environment: ["HOME": directory.url.path], installations: .init(standalonePath: command.path, bundledPath: nil),
            restartTimeout: 5, probeConnection: {}, onDaemonRestart: { phases.append($0) }
        )
        let service = CodexStatusService(socketURL: server.url, logStorage: nil, startup: startup)
        let model = CodexStatusViewModel(service: service, defaults: preferences.defaults)
        model.refresh(trigger: .manual)
        try #require(try await waitForCondition(timeout: .seconds(3), pollInterval: .milliseconds(5)) { !model.isRefreshing })
        #expect(model.codexConnectionInfo?.version == "0.165.0")
        #expect(phases.isEmpty)
        let restart = Task { await model.performConnectionAction(.restart) }
        defer { restart.cancel() }
        try await directory.waitForFile("entered")
        #expect(model.connectionAction == .restart)
        await model.performConnectionAction(.restart)
        await #expect(throws: AppServerStartup.StartupError.self) { try await startup.ensureStarted(trigger: .confirmedRestart) }
        await model.performConnectionAction(.reconnect)
        #expect(model.connectionAction == .restart)
        model.refresh(trigger: .auto)
        #expect(!model.isRefreshing)
        #expect(phases == [.started])
        _ = try directory.write("ready", to: "release")
        await restart.value
        #expect(phases == [.started, .succeeded])
        try #require(try await waitForCondition(timeout: .seconds(3), pollInterval: .milliseconds(5)) { !model.isRefreshing })
        #expect(model.connectionAction == nil)
        #expect(model.connectionFailure == nil)
        #expect(model.codexConnectionInfo?.version == "0.179.0")
        #expect(model.loadState == .notLoggedIn)
        #expect(try String(contentsOf: directory.url.appendingPathComponent("calls"), encoding: .utf8) == """
        app-server daemon restart --help
        app-server daemon restart

        """)
        try server.finish()
    }

    @Test(arguments: [true, false])
    func restartAndConnectionFailuresShareOneBadge(restarted: Bool) async throws {
        let directory = try TestDirectory()
        defer { try? directory.remove() }
        let preferences = try TestPreferences()
        defer { preferences.remove() }
        let command = try Self.executable(in: directory, """
        if [ "$4" = '--help' ]; then printf 'daemon restart'; exit 0; fi
        exit \(restarted ? 0 : 7)
        """)
        let server = try AppServerWebSocketFixture { peer in
            let request = try peer.readMessage()
            try peer.reply(to: request, result: ["userAgent": "codex/0.164.0"])
        }
        defer { server.close() }
        let startup = AppServerStartup(
            environment: ["HOME": directory.url.path], installations: .init(standalonePath: command.path, bundledPath: nil),
            probeConnection: {}
        )
        let service = CodexStatusService(socketURL: server.url, logStorage: nil, startup: startup)
        let model = CodexStatusViewModel(service: service, defaults: preferences.defaults)
        let restartReason = AppServerStartup.StartupError.restartFailed(7).localizedDescription
        let connectionReason = AppServerError.unsupportedVersion(minimum: CodexVersionReader.minimumAppServerVersion).localizedDescription
        await model.performConnectionAction(.restart)
        if !restarted {
            #expect(!model.isRefreshing)
            #expect(model.connectionFailure == .restart(restartReason))
            model.refresh(trigger: .accountNotification)
        }
        try #require(try await waitForCondition(timeout: .seconds(3), pollInterval: .milliseconds(5)) { !model.isRefreshing })
        #expect(model.codexConnectionInfo == nil)
        #expect(model.loadState == .unsupportedVersion(minimum: CodexVersionReader.minimumAppServerVersion))
        if restarted {
            #expect(model.connectionFailure == .reconnect(connectionReason, afterRestart: true))
        } else {
            #expect(model.connectionFailure == .restart(restartReason, reconnect: connectionReason))
            #expect(model.connectionFailure?.message == restartReason + "\n" + connectionReason)
        }
        try server.finish()
    }

    @Test(arguments: ["unsupported", "failure", "timeout", "unavailable", "cancelled"])
    func restartFailureDoesNotRetryOrFallBackToStart(_ scenario: String) async throws {
        let directory = try TestDirectory()
        defer { try? directory.remove() }
        let command = try Self.executable(in: directory, """
        if [ "$4" = '--help' ]; then
            if [ "$SCENARIO" = unsupported ]; then printf 'daemon start'; else printf 'daemon restart'; fi
            exit 0
        fi
        printf '%s\\n' "$*" >> "$HOME/calls"
        if [ "$SCENARIO" = timeout ] || [ "$SCENARIO" = cancelled ]; then exec /bin/sleep 5; fi
        if [ "$SCENARIO" = failure ]; then exit 7; fi
        """)
        var phases: [AppServerStartup.RestartPhase] = []
        let startup = AppServerStartup(
            environment: ["HOME": directory.url.path, "SCENARIO": scenario],
            installations: .init(standalonePath: command.path, bundledPath: nil),
            restartTimeout: scenario == "cancelled" ? 5 : 0.5,
            probeConnection: {
                if scenario == "unavailable" { throw AppServerConnectionError(code: ECONNREFUSED) }
            },
            onDaemonRestart: { phases.append($0) }
        )
        let restart = Task { try await startup.ensureStarted(trigger: .confirmedRestart) }
        defer { restart.cancel() }
        if scenario == "cancelled" {
            try await directory.waitForFile("calls")
            restart.cancel()
        }
        do {
            try await restart.value
            Issue.record("Expected restart failure")
        } catch is CancellationError {
            #expect(scenario == "cancelled")
        } catch AppServerStartup.StartupError.unsupportedRestart {
            #expect(scenario == "unsupported")
        } catch AppServerStartup.StartupError.restartFailed(7) {
            #expect(scenario == "failure")
        } catch AppServerStartup.StartupError.restartTimeout {
            #expect(scenario == "timeout")
        } catch let error as AppServerConnectionError {
            #expect(scenario == "unavailable" && error.serverIsAbsent)
        }
        let calls = directory.url.appendingPathComponent("calls")
        if scenario == "unsupported" {
            #expect(phases.isEmpty)
            #expect(!FileManager.default.fileExists(atPath: calls.path))
        } else {
            #expect(phases == [.started, .failed])
            #expect(try String(contentsOf: calls, encoding: .utf8) == "app-server daemon restart\n")
        }
    }

    // MARK: - 账户恢复与握手版本

    @Test(arguments: [false, true])
    func accountRecoveryCanStartAfterInitialFailure(manual: Bool) async throws {
        let directory = try TestDirectory()
        defer { try? directory.remove() }
        let clock = OSAllocatedUnfairLock(initialState: ContinuousClock.now)
        let command = try Self.executable(in: directory, """
        if [ "$4" = '--help' ]; then printf 'daemon start'; exit 0; fi
        printf 'start\\n' >> "$PROCESS_TEST_DIR/calls"
        if [ ! -f "$PROCESS_TEST_DIR/allow" ]; then exit 7; fi
        printf ready > "$PROCESS_TEST_DIR/ready"
        """)
        let ready = directory.url.appendingPathComponent("ready")
        let startup = AppServerStartup(
            environment: ["PROCESS_TEST_DIR": directory.url.path], installations: .init(standalonePath: command.path, bundledPath: nil),
            probeConnection: {
                if !FileManager.default.fileExists(atPath: ready.path) {
                    throw AppServerConnectionError(code: ENOENT)
                }
            },
            now: { clock.withLock { $0 } }
        )
        await #expect(throws: AppServerStartup.StartupError.self) { try await startup.ensureStarted() }
        let server = try AppServerWebSocketFixture { peer in
            try peer.completeInitialization()
            let account = try peer.readMessage()
            try peer.reply(to: account, result: ["account": NSNull()])
        }
        defer { server.close() }
        let service = CodexStatusService(socketURL: server.url, logStorage: nil, startup: startup)
        let deferred = await service.fetchOutcome()
        guard case .initializationFailed = deferred.outcome else { Issue.record("Expected deferred retry")
            return
        }
        _ = try directory.write("allow", to: "allow")
        if manual {
            #expect(try await service.reconnect().version == CodexVersionReader.minimumAppServerVersion)
        } else {
            clock.withLock { $0 = $0.advanced(by: .seconds(60)) }
            let recovered = await service.fetchOutcome()
            guard case .notLoggedIn = recovered.outcome else { Issue.record("Expected successful account read")
                return
            }
        }
        let calls = try String(contentsOf: directory.url.appendingPathComponent("calls"), encoding: .utf8)
        #expect(calls.split(separator: "\n").count == 2)
        try server.finish()
    }

    @Test(arguments: [false, true])
    func existingOldDaemonIsRejectedWithoutStartingAnother(manual: Bool) async throws {
        let server = try AppServerWebSocketFixture { peer in
            let initialize = try peer.readMessage()
            try peer.reply(to: initialize, result: ["userAgent": "codex/0.164.0"])
        }
        defer { server.close() }
        let startup = AppServerStartup(environment: [:], installations: .init(standalonePath: nil, bundledPath: nil), probeConnection: {})
        let service = CodexStatusService(socketURL: server.url, logStorage: nil, startup: startup)
        if manual {
            do {
                _ = try await service.reconnect()
                Issue.record("Expected actual server version check")
            } catch let error as AppServerError {
                guard case let .unsupportedVersion(minimum) = error else { throw error }
                #expect(minimum == "0.165.0")
            }
        } else {
            let result = await service.fetchOutcome()
            guard case let .unsupportedVersion(minimum) = result.outcome else { Issue.record("Expected actual server version check")
                return
            }
            #expect(minimum == "0.165.0")
        }
        #expect(await service.currentConnectionInfo() == nil)
        try server.finish()
    }

    @Test func manualReconnectRejectsInvalidHandshakeVersion() async throws {
        let server = try AppServerWebSocketFixture { peer in
            let initialize = try peer.readMessage()
            try peer.reply(to: initialize, result: ["userAgent": "codex/invalid"])
        }
        defer { server.close() }
        let service = CodexStatusService(socketURL: server.url, logStorage: nil)
        do {
            _ = try await service.reconnect()
            Issue.record("Expected invalid version rejection")
        } catch let error as AppServerError {
            guard case .serverConnectionClosed = error else { throw error }
        }
        #expect(await service.currentConnectionInfo() == nil)
        try server.finish()
    }

    private static func executable(in directory: TestDirectory, _ body: String, named name: String = "fake codex") throws -> URL {
        try directory.executable("""
        if [ "$1" = '--version' ]; then printf 'codex-cli \(CodexVersionReader.minimumAppServerVersion)'; exit 0; fi
        \(body)
        """, named: name)
    }
}
