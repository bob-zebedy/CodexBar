#!/usr/bin/env swift

import Darwin
import Foundation

#if CODEXBAR_CLEANUP_EXECUTABLE
    import AppKit
    import IOKit
    import IOKit.pwr_mgt
    import ServiceManagement
#endif

private func cleanupRepositoryURL() -> URL {
    URL(fileURLWithPath: #filePath).resolvingSymlinksInPath()
        .deletingLastPathComponent().deletingLastPathComponent()
}

#if CODEXBAR_CLEANUP_EXECUTABLE
    private final class WakeScheduleCancellationState: @unchecked Sendable {
        private let lock = NSLock()
        private var isCompleted = false
        private var errorMessage: String?

        func complete(errorMessage: String?) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard !isCompleted else {
                return false
            }

            isCompleted = true
            self.errorMessage = errorMessage
            return true
        }

        func completedErrorMessage() -> String? {
            lock.lock()
            defer { lock.unlock() }
            return errorMessage
        }
    }

    private enum CleanupBuildConfiguration: String, CaseIterable {
        case release = "Release"
        case debug = "Debug"

        var managerBundleName: String {
            switch self {
            case .release:
                "CodexBar Power Helper.app"
            case .debug:
                "CodexBar Power Helper Debug.app"
            }
        }

        var bundleIdentifier: String {
            switch self {
            case .release:
                "app.zabrian.codexbar"
            case .debug:
                "app.zabrian.codexbar.debug"
            }
        }
    }

    private struct CleanupTarget {
        let appURL: URL
        let bundleIdentifier: String
        let buildConfiguration: CleanupBuildConfiguration

        var plistName: String {
            switch buildConfiguration {
            case .release:
                "CodexBarPowerHelper.plist"
            case .debug:
                "CodexBarPowerHelperDebug.plist"
            }
        }

        var serviceIdentifier: String {
            switch buildConfiguration {
            case .release:
                "app.zabrian.codexbar.helper.power"
            case .debug:
                "app.zabrian.codexbar.helper.power.debug"
            }
        }
    }

    private struct CommandOutput {
        let status: Int32
        let text: String
    }

    private enum CleanupError: LocalizedError {
        case message(String)
        case commandFailed(executable: String, arguments: [String], status: Int32, output: String)
        case codeSigningValidationFailed(String)

        var errorDescription: String? {
            switch self {
            case let .message(message):
                message
            case let .commandFailed(executable, arguments, status, output):
                "Command failed, status=\(status), command=\(([executable] + arguments).joined(separator: " "))\n\(output)"
            case let .codeSigningValidationFailed(reason):
                "Code signature validation failed, \(reason)"
            }
        }
    }

    private struct CleanupOptions {
        var selectedConfigurations: Set<CleanupBuildConfiguration> = []
        var signingIdentity = ProcessInfo.processInfo.environment["CODEXBAR_CLEANUP_SIGN_IDENTITY"]
            ?? "Apple Development"
        var isCheckOnly = false

        func includes(_ configuration: CleanupBuildConfiguration) -> Bool {
            selectedConfigurations.isEmpty || selectedConfigurations.contains(configuration)
        }
    }

    private final class PowerHelperCleanupCommand {
        private let fileManager = FileManager.default
        private let projectURL = cleanupRepositoryURL()

        func run(arguments: [String]) throws {
            let options = try parseOptions(arguments)
            let targets = try makeTargets(options: options)

            guard !targets.isEmpty else {
                print("Cleanup complete: no targets found")
                return
            }

            let runningTargets = runningTargets(in: targets)
            if !options.isCheckOnly, !runningTargets.isEmpty {
                let bundleIdentifiers = runningTargets.map(\.bundleIdentifier).joined(separator: ", ")
                throw CleanupError.message("CodexBar is still running, bundle=\(bundleIdentifiers)")
            }

            let temporaryRoot = fileManager.temporaryDirectory
                .appending(path: "codexbar-keep-alive-cleanup.\(UUID().uuidString)", directoryHint: .isDirectory)
            try fileManager.createDirectory(at: temporaryRoot, withIntermediateDirectories: true)
            defer { try? fileManager.removeItem(at: temporaryRoot) }

            let cleanupExecutableURL = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL

            for target in targets {
                try prepareAndRun(
                    target: target,
                    cleanupExecutableURL: cleanupExecutableURL,
                    temporaryRoot: temporaryRoot,
                    signingIdentity: options.signingIdentity,
                    isCheckOnly: options.isCheckOnly
                )
            }
        }

        private func parseOptions(_ arguments: [String]) throws -> CleanupOptions {
            var options = CleanupOptions()

            for argument in arguments {
                switch argument {
                case "--release":
                    options.selectedConfigurations.insert(.release)
                case "--debug":
                    options.selectedConfigurations.insert(.debug)
                case "--check":
                    options.isCheckOnly = true
                case "-h", "--help":
                    printUsage()
                    Darwin.exit(EXIT_SUCCESS)
                default:
                    throw CleanupError.message("Unknown option, value=\(argument)")
                }
            }

            return options
        }

        private func printUsage() {
            print(
                """
                usage: Scripts/cleanup.swift [options]

                Unregister only the Release and Debug KeepAlive LaunchDaemons for CodexBar

                Options:
                  --release       Remove only the Release Power Helper
                  --debug         Remove only the Debug Power Helper
                  --check         Check targets without removing them
                  -h, --help      Show help

                Requires the Power Helper manager app in Contents/Helpers
                Processes both targets when neither --release nor --debug is specified
                Quit the CodexBar instances you want to clean up before running cleanup
                """
            )
        }

        // MARK: - Locating installed apps

        private func makeTargets(options: CleanupOptions) throws -> [CleanupTarget] {
            try CleanupBuildConfiguration.allCases
                .filter(options.includes)
                .compactMap { configuration in
                    let bundleIdentifier = configuration.bundleIdentifier
                    guard let appURL = try resolveAppURL(configuration: configuration) else {
                        print("Cleanup skipped: bundle=\(bundleIdentifier), reason=App not found")
                        return nil
                    }

                    print("Cleanup target: bundle=\(bundleIdentifier), path=\(appURL.path)")
                    return CleanupTarget(
                        appURL: appURL,
                        bundleIdentifier: bundleIdentifier,
                        buildConfiguration: configuration
                    )
                }
        }

        /// Check candidates in order and match CFBundleIdentifier in Info.plist against the selected configuration
        private func resolveAppURL(configuration: CleanupBuildConfiguration) throws -> URL? {
            let bundleIdentifier = configuration.bundleIdentifier
            var candidates: [URL] = []
            if configuration == .release {
                candidates.append(URL(fileURLWithPath: "/Applications/CodexBar.app"))
            }
            if let registeredURL = NSWorkspace.shared.urlForApplication(
                withBundleIdentifier: bundleIdentifier
            ) {
                candidates.append(registeredURL)
            }
            if configuration == .release {
                candidates.append(projectURL.appending(path: "Build/CodexBar.app"))
            }

            for candidate in candidates where try appBundleIdentifier(at: candidate) == bundleIdentifier {
                return candidate
            }

            // A build lookup can fail even when the installed app is intact
            guard let builtAppURL = try? resolveBuiltAppURL(configuration: configuration) else {
                return nil
            }
            return try appBundleIdentifier(at: builtAppURL) == bundleIdentifier ? builtAppURL : nil
        }

        /// A missing Info.plist or a non-string CFBundleIdentifier means this candidate does not match
        /// Report read and parse errors so a damaged installation cannot go unnoticed
        private func appBundleIdentifier(at appURL: URL) throws -> String? {
            let infoURL = appURL.appending(path: "Contents/Info.plist")
            guard fileManager.fileExists(atPath: infoURL.path) else {
                return nil
            }

            return try propertyListDictionary(at: infoURL)["CFBundleIdentifier"] as? String
        }

        private func resolveBuiltAppURL(configuration: CleanupBuildConfiguration) throws -> URL {
            let output = try runChecked(
                "/usr/bin/xcodebuild",
                [
                    "-project", projectURL.appending(path: "CodexBar.xcodeproj").path,
                    "-target", "CodexBar",
                    "-configuration", configuration.rawValue,
                    "-destination", "generic/platform=macOS",
                    "-showBuildSettings"
                ],
                capturesOutput: true,
                timeout: 90,
                maximumOutputBytes: 1024 * 1024
            ).text

            guard let targetBuildDirectory = buildSetting("TARGET_BUILD_DIR", in: output),
                  let wrapperName = buildSetting("WRAPPER_NAME", in: output) else {
                throw CleanupError.message(
                    "Cannot locate App from Xcode build settings, configuration=\(configuration.rawValue)"
                )
            }
            return URL(fileURLWithPath: targetBuildDirectory).appending(path: wrapperName)
        }

        private func buildSetting(_ name: String, in output: String) -> String? {
            let prefix = "\(name) = "
            return output.split(whereSeparator: \.isNewline)
                .lazy
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .first { $0.hasPrefix(prefix) }
                .map { String($0.dropFirst(prefix.count)) }
        }

        private func runningTargets(in targets: [CleanupTarget]) -> [CleanupTarget] {
            targets.filter { target in
                !NSRunningApplication.runningApplications(
                    withBundleIdentifier: target.bundleIdentifier
                ).isEmpty
            }
        }

        // MARK: - Preparing the signed cleanup executable

        private func prepareAndRun(
            target: CleanupTarget,
            cleanupExecutableURL: URL,
            temporaryRoot: URL,
            signingIdentity: String,
            isCheckOnly: Bool
        ) throws {
            let managerURL = target.appURL.appending(path: "Contents/Helpers/\(target.buildConfiguration.managerBundleName)")
            let managerExecutableURL = managerURL.appending(path: "Contents/MacOS/CodexBarPowerHelperManager")
            let daemonPlistURL = managerURL.appending(path: "Contents/Library/LaunchDaemons/\(target.plistName)")
            guard fileManager.isExecutableFile(atPath: managerExecutableURL.path),
                  fileManager.fileExists(atPath: daemonPlistURL.path) else {
                throw CleanupError.message("Power Helper manager app is missing or has an invalid structure, path=\(managerURL.path)")
            }

            let teamIdentifier = try signingTeamIdentifier(for: target.appURL)
            try runCodeSigningChecked(["--verify", "--deep", "--strict", managerURL.path], failureReason: "Cannot verify manager app signature")
            guard try signingTeamIdentifier(for: managerURL) == teamIdentifier else {
                throw CleanupError.codeSigningValidationFailed("Manager app and main App have different Team IDs")
            }

            // Power Helper validates the XPC client, so the cleanup process needs the main app's signing identity
            let cleanupAppURL = temporaryRoot
                .appending(path: "\(target.bundleIdentifier).app", directoryHint: .isDirectory)
            let contentsURL = cleanupAppURL.appending(path: "Contents", directoryHint: .isDirectory)
            let macOSURL = contentsURL.appending(path: "MacOS", directoryHint: .isDirectory)
            try fileManager.createDirectory(at: macOSURL, withIntermediateDirectories: true)

            var info = try propertyListDictionary(at: target.appURL.appending(path: "Contents/Info.plist"))
            info["CFBundleExecutable"] = "KeepAliveCleanup"
            info["CFBundleName"] = "CodexBar KeepAlive Cleanup"
            try writePropertyList(info, to: contentsURL.appending(path: "Info.plist"))

            let destinationExecutableURL = macOSURL.appending(path: "KeepAliveCleanup")
            try fileManager.copyItem(at: cleanupExecutableURL, to: destinationExecutableURL)
            try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: destinationExecutableURL.path)

            try runCodeSigningChecked(
                [
                    "--force",
                    "--options", "runtime",
                    "--timestamp=none",
                    "--sign", signingIdentity,
                    cleanupAppURL.path
                ],
                failureReason: "Cannot sign App"
            )

            let cleanupTeamIdentifier = try signingTeamIdentifier(for: cleanupAppURL)
            guard cleanupTeamIdentifier == teamIdentifier else {
                throw CleanupError.codeSigningValidationFailed(
                    "Team ID mismatch, actual=\(cleanupTeamIdentifier), expected=\(teamIdentifier)"
                )
            }
            try runCodeSigningChecked(
                ["--verify", "--strict", "--verbose=2", cleanupAppURL.path],
                failureReason: "Cannot verify App signature"
            )

            if isCheckOnly {
                print("Target verified: bundle=\(target.bundleIdentifier)")
                return
            }

            try runChecked(
                destinationExecutableURL.path,
                ["--unregister-child", target.serviceIdentifier, managerExecutableURL.path],
                timeout: 60
            )
            for key in ["KeepAlive.isEnabled", "AutoReset.isEnabled"] {
                try runChecked(
                    "/usr/bin/defaults",
                    ["write", target.bundleIdentifier, key, "-bool", "false"]
                )
            }
            _ = try run(
                "/usr/bin/defaults",
                ["delete", target.bundleIdentifier, "PowerHelper.registrationFingerprint"],
                capturesOutput: true
            )

            let serviceStatus = try run(
                "/bin/launchctl",
                ["print", "system/\(target.serviceIdentifier)"],
                capturesOutput: true
            )
            guard serviceStatus.status != 0 else {
                throw CleanupError.message("Background service is still running, service=\(target.serviceIdentifier)")
            }
        }

        private func propertyListDictionary(at url: URL) throws -> [String: Any] {
            let data = try Data(contentsOf: url)
            guard let dictionary = try PropertyListSerialization.propertyList(from: data, format: nil)
                as? [String: Any] else {
                throw CleanupError.message("Invalid plist contents, path=\(url.path)")
            }
            return dictionary
        }

        private func writePropertyList(_ dictionary: [String: Any], to url: URL) throws {
            let data = try PropertyListSerialization.data(
                fromPropertyList: dictionary,
                format: .xml,
                options: 0
            )
            try data.write(to: url, options: .atomic)
        }

        private func signingTeamIdentifier(for appURL: URL) throws -> String {
            let output = try runCodeSigningChecked(
                ["-dvv", appURL.path],
                failureReason: "Cannot read code signature, path=\(appURL.path)",
                capturesOutput: true
            ).text
            guard let line = output.split(whereSeparator: \.isNewline)
                .first(where: { $0.hasPrefix("TeamIdentifier=") }) else {
                throw CleanupError.codeSigningValidationFailed(
                    "Missing Team ID, path=\(appURL.path)"
                )
            }
            let teamIdentifier = String(line.dropFirst("TeamIdentifier=".count))
            guard !teamIdentifier.isEmpty else {
                throw CleanupError.codeSigningValidationFailed(
                    "Empty Team ID, path=\(appURL.path)"
                )
            }
            guard teamIdentifier.unicodeScalars.allSatisfy(CharacterSet.alphanumerics.contains) else {
                throw CleanupError.codeSigningValidationFailed(
                    "Invalid Team ID format, actual=\(teamIdentifier), expected=alphanumeric"
                )
            }
            return teamIdentifier
        }

        @discardableResult
        private func runCodeSigningChecked(
            _ arguments: [String],
            failureReason: String,
            capturesOutput: Bool = false
        ) throws -> CommandOutput {
            let output: CommandOutput
            do {
                output = try run(
                    "/usr/bin/codesign",
                    arguments,
                    capturesOutput: capturesOutput
                )
            } catch {
                throw CleanupError.codeSigningValidationFailed(
                    "\(failureReason), detail=\(error.localizedDescription)"
                )
            }
            guard output.status == 0 else {
                let detail = output.text.trimmingCharacters(in: .whitespacesAndNewlines)
                let detailSuffix = detail.isEmpty ? "" : ", detail=\(detail)"
                throw CleanupError.codeSigningValidationFailed(
                    "\(failureReason), status=\(output.status)\(detailSuffix)"
                )
            }
            return output
        }

        @discardableResult
        private func runChecked(
            _ executable: String,
            _ arguments: [String],
            capturesOutput: Bool = false,
            timeout: TimeInterval = 30,
            maximumOutputBytes: Int = 64 * 1024
        ) throws -> CommandOutput {
            let output = try run(executable, arguments, capturesOutput: capturesOutput, timeout: timeout, maximumOutputBytes: maximumOutputBytes)
            guard output.status == 0 else {
                throw CleanupError.commandFailed(
                    executable: executable,
                    arguments: arguments,
                    status: output.status,
                    output: output.text
                )
            }
            return output
        }

        private func run(
            _ executable: String,
            _ arguments: [String],
            capturesOutput: Bool,
            timeout: TimeInterval = 30,
            maximumOutputBytes: Int = 64 * 1024
        ) throws -> CommandOutput {
            let result = try runCleanupProcess(
                executable, arguments, timeout: timeout,
                configuration: .init(outputMode: capturesOutput ? .merged : .inherited, maximumOutputBytes: maximumOutputBytes)
            )
            return CommandOutput(status: result.exitCode, text: result.output)
        }
    }

    private func runCleanupProcess(
        _ executable: String,
        _ arguments: [String],
        timeout: TimeInterval,
        configuration: BoundedProcess.Configuration
    ) throws -> BoundedProcess.Result {
        let result = BoundedProcess.run(
            executable: URL(fileURLWithPath: executable), arguments: arguments,
            timeout: timeout, configuration: configuration
        )
        if result.timedOut {
            throw CleanupError.message("Command timed out after \(Int(timeout)) seconds, command=\(([executable] + arguments).joined(separator: " "))")
        }
        guard result.completion == .exited else {
            let detail = result.output.isEmpty ? String(describing: result.completion) : result.output
            throw CleanupError.commandFailed(executable: executable, arguments: arguments, status: result.exitCode, output: detail)
        }
        guard result.standardOutput.reachedEOF, !result.standardOutput.isTruncated else {
            throw CleanupError.message("Incomplete command output, command=\(([executable] + arguments).joined(separator: " "))")
        }
        return result
    }

    // MARK: - Unregistering the helper

    private func runUnregisterChild(serviceIdentifier: String, managerExecutable: String) -> Never {
        guard cancelAutoResetWakeScheduleBeforeUnregister(serviceIdentifier: serviceIdentifier) else {
            Darwin.exit(EXIT_FAILURE)
        }
        do {
            let initialStatus = try runPowerHelperManager(command: .status, executable: managerExecutable)
            if initialStatus == .notRegistered || initialStatus == .notFound {
                print("Background service is not registered: service=\(serviceIdentifier)")
                Darwin.exit(EXIT_SUCCESS)
            }
            let status = try runPowerHelperManager(command: .unregister, executable: managerExecutable)
            guard status == .notRegistered || status == .notFound else {
                throw CleanupError.message("Manager app did not confirm Power Helper was unregistered, status=\(status.rawValue)")
            }
            print("Background service unregistered: service=\(serviceIdentifier)")
            Darwin.exit(EXIT_SUCCESS)
        } catch {
            FileHandle.standardError.write(Data("Failed to unregister Power Helper: \(error.localizedDescription)\n".utf8))
            Darwin.exit(EXIT_FAILURE)
        }
    }

    private func runPowerHelperManager(command: PowerHelperManagement.Command, executable: String) throws -> SMAppService.Status {
        let commandName = command.rawValue
        let result = try runCleanupProcess(executable, [commandName], timeout: 15, configuration: .init(outputMode: .standardOutput))
        guard result.exitCode == 0 else {
            throw CleanupError.message("Manager app process failed, command=\(commandName), exit=\(result.exitCode)")
        }

        let reply: PowerHelperManagement.Reply
        do {
            reply = try JSONDecoder().decode(PowerHelperManagement.Reply.self, from: result.standardOutput.data)
        } catch {
            throw CleanupError.message("Invalid manager app response, command=\(commandName), detail=\(error.localizedDescription)")
        }
        if let domain = reply.errorDomain, let code = reply.errorCode {
            throw CleanupError.message(
                "Manager app command failed, command=\(commandName), status=\(reply.status), domain=\(domain), code=\(code)"
            )
        }
        guard reply.errorDomain == nil, reply.errorCode == nil else {
            throw CleanupError.message("Incomplete manager app error details, command=\(commandName)")
        }
        guard let status = SMAppService.Status(rawValue: reply.status) else {
            throw CleanupError.message("Invalid manager app status, command=\(commandName), status=\(reply.status)")
        }
        switch status {
        case .notRegistered, .enabled, .requiresApproval, .notFound:
            return status
        @unknown default:
            throw CleanupError.message("Unknown manager app status, command=\(commandName), status=\(reply.status)")
        }
    }

    private func cancelAutoResetWakeScheduleBeforeUnregister(serviceIdentifier: String) -> Bool {
        let owner = serviceIdentifier + ".auto-reset"
        guard hasScheduledWakeEvent(owner: owner) else {
            return true
        }

        let state = WakeScheduleCancellationState()
        let semaphore = DispatchSemaphore(value: 0)
        let connection = NSXPCConnection(machServiceName: serviceIdentifier, options: .privileged)
        connection.remoteObjectInterface = NSXPCInterface(with: CodexBarPowerHelperProtocol.self)
        let finish: @Sendable (String?) -> Void = { errorMessage in
            if state.complete(errorMessage: errorMessage) {
                semaphore.signal()
            }
        }
        connection.interruptionHandler = {
            finish("Connection interrupted")
        }
        connection.invalidationHandler = {
            finish("Connection invalidated")
        }
        connection.resume()

        let errorHandler: @Sendable (Error) -> Void = { error in
            finish(error.localizedDescription)
        }
        guard let powerHelper = connection.remoteObjectProxyWithErrorHandler(errorHandler)
            as? CodexBarPowerHelperProtocol else {
            connection.invalidate()
            reportWakeScheduleCancellationFailure(owner: owner, detail: "Invalid service interface")
            return false
        }

        powerHelper.setAutoResetWakeSchedule(0) { exitCode in
            finish(exitCode == 0 ? nil : "code=\(exitCode)")
        }
        let waitResult = semaphore.wait(timeout: .now() + 10)
        connection.invalidationHandler = nil
        connection.interruptionHandler = nil
        connection.invalidate()

        let errorMessage = waitResult == .timedOut
            ? "Request timed out"
            : state.completedErrorMessage()
        // The reply can be lost after the daemon cancels the event, so check the system schedule before unregistering
        guard !hasScheduledWakeEvent(owner: owner) else {
            reportWakeScheduleCancellationFailure(
                owner: owner,
                detail: errorMessage ?? "Wake event is still present in the system schedule"
            )
            return false
        }

        print("Auto-reset wake schedule canceled: owner=\(owner)")
        return true
    }

    private func hasScheduledWakeEvent(owner: String) -> Bool {
        guard let events = IOPMCopyScheduledPowerEvents()?.takeRetainedValue() else {
            return false
        }

        return (events as NSArray).contains { value in
            guard let event = value as? NSDictionary else {
                return false
            }
            return event[kIOPMPowerEventAppNameKey] as? String == owner
                && event[kIOPMPowerEventTypeKey] as? String == kIOPMAutoWake
        }
    }

    private func reportWakeScheduleCancellationFailure(owner: String, detail: String) {
        FileHandle.standardError.write(
            Data(
                "Cannot cancel auto-reset wake schedule; unregister aborted: owner=\(owner), detail=\(detail)\n".utf8
            )
        )
    }

    private enum CleanupMain {
        static func main() {
            let arguments = Array(CommandLine.arguments.dropFirst())
            if arguments.first == "--unregister-child" {
                guard arguments.count == 3 else {
                    FileHandle.standardError.write(
                        Data("Invalid internal arguments: expected=3, actual=\(arguments.count)\n".utf8)
                    )
                    Darwin.exit(EXIT_FAILURE)
                }
                runUnregisterChild(serviceIdentifier: arguments[1], managerExecutable: arguments[2])
            }

            do {
                try PowerHelperCleanupCommand().run(arguments: arguments)
            } catch {
                FileHandle.standardError.write(Data("Cleanup failed: \(error.localizedDescription)\n".utf8))
                Darwin.exit(EXIT_FAILURE)
            }
        }
    }

    CleanupMain.main()
#else
    let repositoryURL = cleanupRepositoryURL()
    let compileAndRun = #"""
    set -euo pipefail
    build_dir="$(mktemp -d)"
    trap 'rm -f "$build_dir/main.swift" "$build_dir/cleanup"; rmdir "$build_dir"' EXIT
    # Swift requires main.swift as the entry point when compiling multiple source files
    /bin/ln -s "$0/Scripts/cleanup.swift" "$build_dir/main.swift"
    helper_shared="$0/CodexBarHelper/Power/Shared"
    # Build one executable for both the initial run and signed relaunch
    /usr/bin/perl -e 'alarm shift; exec @ARGV or die "$!\n"' 120 \
        /usr/bin/xcrun swiftc -swift-version 6 -D CODEXBAR_CLEANUP_EXECUTABLE \
        "$build_dir/main.swift" "$0/Shared/BoundedProcess.swift" \
        "$helper_shared/CodexBarPowerHelperXPC.swift" "$helper_shared/PowerHelperManagement.swift" \
        -o "$build_dir/cleanup"
    "$build_dir/cleanup" "$@"
    """#
    let command = ["/bin/bash", "-c", compileAndRun, repositoryURL.path] + CommandLine.arguments.dropFirst()
    var argv = command.map { strdup($0) }
    if argv.allSatisfy({ $0 != nil }) {
        argv.append(nil)
        argv.withUnsafeMutableBufferPointer { arguments in
            if let baseAddress = arguments.baseAddress {
                _ = execv("/bin/bash", baseAddress)
            }
        }
    }

    FileHandle.standardError.write(Data("Cannot launch the cleanup tool: \(String(cString: strerror(errno)))\n".utf8))
    Darwin.exit(EXIT_FAILURE)
#endif
