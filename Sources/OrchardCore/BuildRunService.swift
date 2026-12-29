import Foundation

public final class BuildRunService: @unchecked Sendable {
    private var runningProcess: Process?
    private var launchedApp: RunnableApp?
    private var isStopping = false
    private var shouldStop = false

    public init() {}

    public func stop() {
        isStopping = true
        shouldStop = true
        runningProcess?.terminate()
        runningProcess = nil
    }

    public func stopCompletely(
        destination: XcodeDestination,
        log: @Sendable @escaping (String) -> Void
    ) async {
        stop()

        guard let launchedApp else {
            log("\nNo launched app is recorded for this run.\n")
            return
        }

        do {
            switch destination.kind {
            case .device:
                try await terminateOnDevice(app: launchedApp, destination: destination)
            case .simulator:
                try await terminateOnSimulator(app: launchedApp, destination: destination)
            }
        } catch {
            log("\nStop app failed: \(error.localizedDescription)\n")
        }
    }

    /// The launch attaches to the app's console and blocks until the app exits,
    /// so the app's lifetime is tied to this process.
    public func buildAndRun(
        project: XcodeProject,
        scheme: String,
        destination: XcodeDestination,
        progress: @Sendable @escaping (String) -> Void,
        consoleLog: @Sendable @escaping (String) -> Void,
        commandLog: @Sendable @escaping (String) -> Void = { _ in },
        launched: @Sendable @escaping () -> Void = {}
    ) async throws {
        shouldStop = false
        isStopping = false

        let activity = try await ArtifactActivity.begin(project: project, destination: destination)
        defer { activity?.finish() }
        let slimTask = destination.kind == .simulator
            ? SimSlimService.slimTaskIfNeeded(udid: destination.id, log: commandLog)
            : nil

        let app: RunnableApp
        if let xcslot = await XcslotBuilder.forProject(project) {
            app = try await buildWithXcslot(
                xcslot, project: project, scheme: scheme, destination: destination,
                progress: progress, commandLog: commandLog
            )
        } else {
            app = try await buildWithPackageCache(
                project: project, scheme: scheme, destination: destination,
                progress: progress, commandLog: commandLog
            )
        }
        try throwIfStopped()

        launchedApp = app

        switch destination.kind {
        case .device:
            try await installAndLaunchOnDevice(
                app: app,
                destination: destination,
                progress: progress,
                consoleLog: consoleLog,
                commandLog: commandLog,
                activity: activity,
                launched: launched
            )
        case .simulator:
            try await installAndLaunchOnSimulator(
                app: app,
                destination: destination,
                progress: progress,
                consoleLog: consoleLog,
                commandLog: commandLog,
                slimTask: slimTask,
                activity: activity,
                launched: launched
            )
        }
    }

    /// Resolves packages in the slot only: neither the build nor its settings
    /// touch the worktree's packages, so `SourcePackageCache` is not involved.
    private func buildWithXcslot(
        _ xcslot: XcslotBuilder,
        project: XcodeProject,
        scheme: String,
        destination: XcodeDestination,
        progress: @Sendable @escaping (String) -> Void,
        commandLog: @Sendable @escaping (String) -> Void
    ) async throws -> RunnableApp {
        try throwIfStopped()
        progress("Building")
        xcslot.pruneStaleProducts(keeping: destination)
        let arguments = xcslot.arguments(
            project: project, scheme: scheme, destination: destination,
            buildSettings: await CompilationCache.slotBuildSettings()
        )
        try throwIfStopped()
        commandLog("$ xcslot \(arguments.joined(separator: " "))\n")
        do {
            try await runStreamingCapturingFailure(
                executableURL: xcslot.executableURL,
                arguments: arguments,
                currentDirectoryURL: project.rootURL,
                log: commandLog
            )
        } catch let failure as CommandFailure {
            throw failure.orchardError(prefix: "xcslot:")
        }
        try throwIfStopped()

        progress("Resolving build product")
        let settingsArguments = xcslot.buildSettingsArguments(project: project, scheme: scheme, destination: destination)
        commandLog("$ xcslot \(settingsArguments.joined(separator: " "))\n")
        let outputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("OrchardBuildSettings-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: outputURL) }
        do {
            try await runStreamingCapturingFailure(
                executableURL: xcslot.executableURL,
                arguments: settingsArguments,
                currentDirectoryURL: project.rootURL,
                log: commandLog,
                standardOutputURL: outputURL
            )
        } catch let failure as CommandFailure {
            throw failure.orchardError(prefix: "xcslot:")
        }
        try throwIfStopped()

        let settings = try XcodeBuildSettings(json: Data(contentsOf: outputURL))
        guard let app = settings.runnableApp(
            inProducts: xcslot.productsDirectory(for: destination),
            scheme: scheme,
            launchTarget: XcodeSchemeFile.launchTarget(project: project, scheme: scheme)
        ) else {
            throw Self.missingAppError
        }
        guard FileManager.default.fileExists(atPath: app.appURL.path) else {
            throw OrchardError.message("ビルド成果物 \(app.appURL.path) が見つかりませんでした。")
        }
        return app
    }

    private func buildWithPackageCache(
        project: XcodeProject,
        scheme: String,
        destination: XcodeDestination,
        progress: @Sendable @escaping (String) -> Void,
        commandLog: @Sendable @escaping (String) -> Void
    ) async throws -> RunnableApp {
        progress("Preparing Swift packages")
        return try await SourcePackageCache().withCache(
            project: project,
            checkCancellation: { try self.throwIfStopped() },
            log: commandLog
        ) { packageArguments -> RunnableApp in
            try self.throwIfStopped()
            progress("Building")
            let buildArguments = project.xcodebuildArguments + packageArguments + [
                "-scheme", scheme,
                "-destination", destination.xcodebuildDestination,
                "build"
            ]
            commandLog("$ xcodebuild \(buildArguments.joined(separator: " "))\n")
            try await self.runStreaming(
                executableURL: URL(fileURLWithPath: "/usr/bin/xcodebuild"),
                arguments: buildArguments,
                currentDirectoryURL: project.rootURL,
                log: commandLog
            )
            try self.throwIfStopped()
            progress("Resolving build product")
            let settings = try await XcodeService().buildSettings(
                project: project, scheme: scheme, destination: destination,
                packageArguments: packageArguments
            )
            guard let app = settings.firstRunnableApp else {
                throw Self.missingAppError
            }
            return app
        }
    }

    private static let missingAppError = OrchardError.message(
        "ビルド成果物の .app と bundle identifier を特定できませんでした。"
    )

    /// Xcode 27 replaced Simulator.app with Device Hub, which opens a window
    /// only for the device named in its URL. Older Xcodes still ship
    /// Simulator.app, which opens a window for every booted device.
    /// `-g` keeps the frontmost app focused. Failures are logged but not fatal,
    /// since the app still runs on the booted device.
    private func showSimulatorWindow(
        udid: String,
        commandLog: @Sendable @escaping (String) -> Void
    ) async {
        let openURL = URL(fileURLWithPath: "/usr/bin/open")
        var attempts: [[String]] = [["-g", "-a", "Simulator"]]
        if let developerDir = try? await ProcessRunner.run(
            executableURL: URL(fileURLWithPath: "/usr/bin/xcode-select"),
            arguments: ["-p"],
            currentDirectoryURL: nil
        ) {
            // Resolved from the selected Xcode rather than by bundle id, so a
            // second installed Xcode's Device Hub isn't picked by LaunchServices.
            let deviceHub = URL(fileURLWithPath: developerDir)
                .deletingLastPathComponent()
                .appendingPathComponent("Applications/DeviceHub.app")
            if FileManager.default.fileExists(atPath: deviceHub.path) {
                await DeviceWindowCloser.unhide()
                await DeviceWindowCloser.restoreMinimized(udid: udid)
                attempts.insert(["-g", "-a", deviceHub.path, "devices://device/open?id=\(udid)"], at: 0)
            }
        }

        for arguments in attempts {
            commandLog("$ open \(arguments.joined(separator: " "))\n")
            do {
                _ = try await ProcessRunner.run(executableURL: openURL, arguments: arguments, currentDirectoryURL: nil)
                return
            } catch {
                commandLog("\(error.localizedDescription)\n")
            }
        }
    }

    private func installAndLaunchOnSimulator(
        app: RunnableApp,
        destination: XcodeDestination,
        progress: @Sendable @escaping (String) -> Void,
        consoleLog: @Sendable @escaping (String) -> Void,
        commandLog: @Sendable @escaping (String) -> Void,
        slimTask: Task<Void, Never>?,
        activity: ArtifactActivity?,
        launched: @Sendable @escaping () -> Void
    ) async throws {
        if let slimTask {
            progress("Slimming simulator")
            await slimTask.value
        }
        progress("Booting simulator")
        commandLog("$ xcrun simctl boot \(destination.id)\n")
        _ = try? await ProcessRunner.run(
            executableURL: URL(fileURLWithPath: "/usr/bin/xcrun"),
            arguments: ["simctl", "boot", destination.id],
            currentDirectoryURL: nil
        )
        try throwIfStopped()

        // `simctl boot` only boots the device headlessly, so the app would
        // install and launch with no window on screen.
        await showSimulatorWindow(udid: destination.id, commandLog: commandLog)
        try throwIfStopped()

        progress("Installing")
        commandLog("$ xcrun simctl install \(destination.id) \(app.appURL.path)\n")
        try await runStreaming(
            executableURL: URL(fileURLWithPath: "/usr/bin/xcrun"),
            arguments: ["simctl", "install", destination.id, app.appURL.path],
            currentDirectoryURL: nil,
            log: commandLog
        )
        try throwIfStopped()

        activity?.finish()
        progress("Launching")
        try await runStreaming(
            executableURL: URL(fileURLWithPath: "/usr/bin/xcrun"),
            // A PTY (line-buffered) instead of a plain pipe captures the app's
            // stdout/print() output; a plain --console pipe is block-buffered
            // and drops print output.
            arguments: ["simctl", "launch", "--terminate-running-process", "--console-pty",
                        destination.id, app.bundleIdentifier],
            currentDirectoryURL: nil,
            log: consoleLog,
            // simctl prints "<bundle id>: <pid>" to stdout on success only;
            // failures write to stderr.
            onStandardOutput: launched
        )
        try throwIfStopped()
    }

    private func installAndLaunchOnDevice(
        app: RunnableApp,
        destination: XcodeDestination,
        progress: @Sendable @escaping (String) -> Void,
        consoleLog: @Sendable @escaping (String) -> Void,
        commandLog: @Sendable @escaping (String) -> Void,
        activity: ArtifactActivity?,
        launched: @Sendable @escaping () -> Void
    ) async throws {
        commandLog("$ xcrun devicectl device install app --device \(destination.id) \(app.appURL.path)\n")
        try await runStreamingWaitingForDeviceUnlock(
            arguments: [
                "devicectl",
                "device",
                "--quiet",
                "install",
                "app",
                "--device",
                destination.id,
                app.appURL.path
            ],
            phase: "Installing",
            log: commandLog,
            progress: progress,
            commandLog: commandLog
        )
        try throwIfStopped()

        activity?.finish()
        progress("Launching")

        // `devicectl process launch --console` prints nothing unless the app
        // writes to stdout, so a new app process is the only launch signal for
        // quiet apps. PIDs from before the launch are excluded because
        // `--terminate-existing` has not yet killed them.
        let appURL = try? await installedDeviceAppURL(
            bundleIdentifier: app.bundleIdentifier,
            destination: destination
        )
        var pollingTask: Task<Void, Never>?
        if let appURL {
            if let baselineIDs = try? await runningDeviceProcessIDs(
                appURL: appURL,
                destination: destination,
                mainExecutableOnly: true
            ) {
                let baseline = Set(baselineIDs)
                pollingTask = Task { [self] in
                    while !Task.isCancelled {
                        try? await Task.sleep(nanoseconds: 2_000_000_000)
                        guard !Task.isCancelled else { return }
                        let current = try? await runningDeviceProcessIDs(
                            appURL: appURL,
                            destination: destination,
                            mainExecutableOnly: true
                        )
                        guard !Task.isCancelled else { return }
                        if let current, DeviceLaunchDetector.hasNewLaunch(baseline: baseline, current: current) {
                            launched()
                            return
                        }
                    }
                }
            }
        }
        defer { pollingTask?.cancel() }

        try await runStreamingWaitingForDeviceUnlock(
            arguments: [
                "devicectl", "device", "--quiet", "process", "launch",
                "--device", destination.id, "--terminate-existing", "--console", app.bundleIdentifier
            ],
            phase: "Launching",
            log: consoleLog,
            progress: progress,
            commandLog: commandLog,
            onStandardOutput: launched
        )
        try throwIfStopped()
    }

    /// Retries indefinitely while the device reports being locked: the user
    /// unlocking the phone is the only thing that can clear it, and Stop, the
    /// CLI's Ctrl-C and `--timeout` already provide the ways out.
    private func runStreamingWaitingForDeviceUnlock(
        arguments: [String],
        phase: String,
        log: @Sendable @escaping (String) -> Void,
        progress: @Sendable @escaping (String) -> Void,
        commandLog: @Sendable @escaping (String) -> Void,
        onStandardOutput: (@Sendable () -> Void)? = nil
    ) async throws {
        var announcedWait = false

        while true {
            try throwIfStopped()
            progress(phase)

            do {
                try await runStreamingCapturingFailure(
                    executableURL: URL(fileURLWithPath: "/usr/bin/xcrun"),
                    arguments: arguments,
                    currentDirectoryURL: nil,
                    log: log,
                    onStandardOutput: onStandardOutput
                )
                return
            } catch let failure as CommandFailure {
                guard DeviceLockDetector.isDeviceLockedFailure(failure.outputTail) else {
                    throw failure.orchardError
                }
                try throwIfStopped()

                if !announcedWait {
                    commandLog("Device is locked. Waiting for unlock...\n")
                    announcedWait = true
                }
                progress("Waiting for device unlock")
                try await Task.sleep(nanoseconds: 3_000_000_000)
            }
        }
    }

    private func terminateOnSimulator(app: RunnableApp, destination: XcodeDestination) async throws {
        try await runStreaming(
            executableURL: URL(fileURLWithPath: "/usr/bin/xcrun"),
            arguments: ["simctl", "terminate", destination.id, app.bundleIdentifier],
            currentDirectoryURL: nil,
            log: { _ in }
        )
    }

    private func terminateOnDevice(app: RunnableApp, destination: XcodeDestination) async throws {
        let appURL = try await installedDeviceAppURL(
            bundleIdentifier: app.bundleIdentifier,
            destination: destination
        )
        let processIDs = try await runningDeviceProcessIDs(
            appURL: appURL,
            destination: destination
        )

        if processIDs.isEmpty {
            return
        }

        for processID in processIDs {
            try await runStreaming(
                executableURL: URL(fileURLWithPath: "/usr/bin/xcrun"),
                arguments: [
                    "devicectl",
                    "device",
                    "--quiet",
                    "process",
                    "terminate",
                    "--device",
                    destination.id,
                    "--pid",
                    String(processID)
                ],
                currentDirectoryURL: nil,
                log: { _ in }
            )
        }
    }

    private func installedDeviceAppURL(
        bundleIdentifier: String,
        destination: XcodeDestination
    ) async throws -> URL {
        let outputURL = FileManager.default
            .temporaryDirectory
            .appendingPathComponent("OrchardDeviceApps-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: outputURL) }

        _ = try await ProcessRunner.run(
            executableURL: URL(fileURLWithPath: "/usr/bin/xcrun"),
            arguments: [
                "devicectl",
                "device",
                "info",
                "apps",
                "--device",
                destination.id,
                "--json-output",
                outputURL.path,
                "--quiet"
            ],
            currentDirectoryURL: nil
        )

        let data = try Data(contentsOf: outputURL)
        let response = try JSONDecoder().decode(DeviceAppsResponse.self, from: data)

        guard let app = response.result.apps.first(where: { $0.bundleIdentifier == bundleIdentifier }),
              let url = URL(string: app.url) else {
            throw OrchardError.message("実機上のアプリ \(bundleIdentifier) を特定できませんでした。")
        }

        return url
    }

    private func runningDeviceProcessIDs(
        appURL: URL,
        destination: XcodeDestination,
        mainExecutableOnly: Bool = false
    ) async throws -> [Int] {
        let outputURL = FileManager.default
            .temporaryDirectory
            .appendingPathComponent("OrchardDeviceProcesses-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: outputURL) }

        _ = try await ProcessRunner.run(
            executableURL: URL(fileURLWithPath: "/usr/bin/xcrun"),
            arguments: [
                "devicectl",
                "device",
                "info",
                "processes",
                "--device",
                destination.id,
                "--json-output",
                outputURL.path,
                "--quiet"
            ],
            currentDirectoryURL: nil
        )

        let data = try Data(contentsOf: outputURL)
        let response = try JSONDecoder().decode(DeviceProcessesResponse.self, from: data)
        let appPath = appURL.path.hasSuffix("/") ? appURL.path : "\(appURL.path)/"

        if mainExecutableOnly {
            return DeviceLaunchDetector.mainProcessIDs(
                appPath: appPath,
                processes: response.result.runningProcesses.map { ($0.executable, $0.processIdentifier) }
            )
        }

        return response.result.runningProcesses.compactMap { process in
            guard let executableURL = URL(string: process.executable),
                  executableURL.path.hasPrefix(appPath) else {
                return nil
            }
            return process.processIdentifier
        }
    }

    private func runStreaming(
        executableURL: URL,
        arguments: [String],
        currentDirectoryURL: URL?,
        log: @Sendable @escaping (String) -> Void,
        onStandardOutput: (@Sendable () -> Void)? = nil
    ) async throws {
        do {
            try await runStreamingCapturingFailure(
                executableURL: executableURL,
                arguments: arguments,
                currentDirectoryURL: currentDirectoryURL,
                log: log,
                onStandardOutput: onStandardOutput
            )
        } catch let failure as CommandFailure {
            throw failure.orchardError
        }
    }

    private func runStreamingCapturingFailure(
        executableURL: URL,
        arguments: [String],
        currentDirectoryURL: URL?,
        log: @Sendable @escaping (String) -> Void,
        onStandardOutput: (@Sendable () -> Void)? = nil,
        standardOutputURL: URL? = nil
    ) async throws {
        let outputTail = OutputTail()
        let outputFile: FileHandle?
        if let standardOutputURL {
            FileManager.default.createFile(atPath: standardOutputURL.path, contents: nil)
            outputFile = try FileHandle(forWritingTo: standardOutputURL)
        } else {
            outputFile = nil
        }
        defer { try? outputFile?.close() }

        try await withCheckedThrowingContinuation { continuation in
            let process = Process()
            process.executableURL = executableURL
            process.arguments = arguments
            process.currentDirectoryURL = currentDirectoryURL
            // Into a pipe, simctl block-buffers its own stdout, so its
            // "<bundle id>: <pid>" launch line would only arrive at exit.
            // The launched app does not inherit this (only SIMCTL_CHILD_/DEVICECTL_CHILD_ vars pass through).
            process.environment = ProcessInfo.processInfo.environment.merging(["NSUnbufferedIO": "YES"]) { _, new in new }

            let outputPipe = Pipe()
            let errorPipe = Pipe()
            process.standardOutput = outputFile ?? outputPipe
            process.standardError = errorPipe

            if outputFile == nil {
                outputPipe.fileHandleForReading.readabilityHandler = { handle in
                    let data = handle.availableData
                    guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }
                    let normalized = text.strippingCarriageReturns()
                    outputTail.append(normalized)
                    onStandardOutput?()
                    log(normalized)
                }
            }
            errorPipe.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }
                let normalized = text.strippingCarriageReturns()
                outputTail.append(normalized)
                log(normalized)
            }

            process.terminationHandler = { [weak self] process in
                outputPipe.fileHandleForReading.readabilityHandler = nil
                errorPipe.fileHandleForReading.readabilityHandler = nil
                let stopped = self?.isStopping == true
                self?.runningProcess = nil
                self?.isStopping = false

                if process.terminationStatus == 0 || stopped {
                    continuation.resume()
                } else {
                    continuation.resume(
                        throwing: CommandFailure(
                            exitCode: process.terminationStatus,
                            outputTail: outputTail.text
                        )
                    )
                }
            }

            runningProcess = process

            do {
                try process.run()
            } catch {
                outputPipe.fileHandleForReading.readabilityHandler = nil
                errorPipe.fileHandleForReading.readabilityHandler = nil
                runningProcess = nil
                continuation.resume(throwing: error)
            }
        }
    }

    private func throwIfStopped() throws {
        if shouldStop {
            throw OrchardError.message("Stopped.")
        }
    }
}

private struct CommandFailure: Error {
    let exitCode: Int32
    let outputTail: String

    var orchardError: OrchardError {
        OrchardError.message("Command failed with exit code \(exitCode).")
    }

    /// A wrapper's own setup failures (as opposed to the wrapped build failing)
    /// are explained only by its prefixed lines, which quiet runs don't show.
    func orchardError(prefix: String) -> OrchardError {
        let lines = outputTail.split(separator: "\n").filter { $0.hasPrefix(prefix) }.suffix(3)
        guard !lines.isEmpty else { return orchardError }
        return OrchardError.message("Command failed with exit code \(exitCode).\n" + lines.joined(separator: "\n"))
    }
}

/// Keeps the last `limit` characters of a command's combined output so a
/// failure can be classified. Both pipe readability handlers write to it from
/// their own queues, hence the lock.
private final class OutputTail: @unchecked Sendable {
    private let limit = 4000
    private let lock = NSLock()
    private var buffer = ""

    var text: String {
        lock.lock()
        defer { lock.unlock() }
        return buffer
    }

    func append(_ chunk: String) {
        lock.lock()
        defer { lock.unlock() }
        buffer += chunk
        if buffer.count > limit {
            buffer = String(buffer.suffix(limit))
        }
    }
}

private extension String {
    /// Normalizes PTY-style line endings ("\r\n") to "\n" and drops any
    /// remaining stray "\r" (e.g. from --console-pty output).
    ///
    /// Checked via `unicodeScalars`, not `contains("\r")`: Swift's Character
    /// (grapheme cluster) view merges "\r\n" into a single Character, so a
    /// Character-based check for "\r" silently returns false even when a
    /// literal CR byte is present right before a LF.
    func strippingCarriageReturns() -> String {
        guard unicodeScalars.contains(where: { $0 == "\r" }) else { return self }
        return replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "")
    }
}

private struct DeviceAppsResponse: Decodable {
    let result: Result

    struct Result: Decodable {
        let apps: [DeviceApp]
    }
}

private struct DeviceApp: Decodable {
    let bundleIdentifier: String
    let url: String
}

private struct DeviceProcessesResponse: Decodable {
    let result: Result

    struct Result: Decodable {
        let runningProcesses: [DeviceProcess]
    }
}

private struct DeviceProcess: Decodable {
    let executable: String
    let processIdentifier: Int
}
