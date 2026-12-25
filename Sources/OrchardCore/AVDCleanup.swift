import Darwin
import Foundation

struct AndroidToolchain: Sendable {
    let avdHome: URL
    let sdk: URL
    let java: String?

    init(home: URL = FileManager.default.homeDirectoryForCurrentUser,
         environment: [String: String] = ProcessInfo.processInfo.environment) {
        avdHome = URL(fileURLWithPath: environment["ANDROID_AVD_HOME"] ?? home.appendingPathComponent(".android/avd").path)
        sdk = URL(fileURLWithPath: environment["ANDROID_HOME"] ?? environment["ANDROID_SDK_ROOT"]
            ?? home.appendingPathComponent("Library/Android/sdk").path)
        let studioJava = "/Applications/Android Studio.app/Contents/jbr/Contents/Home"
        java = environment["JAVA_HOME"] ?? (FileManager.default.fileExists(atPath: studioJava) ? studioJava : nil)
    }

    var adb: String { sdk.appendingPathComponent("platform-tools/adb").path }
    var avdmanager: String { sdk.appendingPathComponent("cmdline-tools/latest/bin/avdmanager").path }
    func ini(_ name: String) -> URL { avdHome.appendingPathComponent(name + ".ini") }
    func directory(_ name: String) -> URL { avdHome.appendingPathComponent(name + ".avd") }

    /// avdmanager reads ANDROID_AVD_HOME/JAVA_HOME and may prompt on stdin.
    func avdmanagerArguments(_ arguments: [String]) -> [String] {
        var environment = ["ANDROID_AVD_HOME=\(avdHome.path)"]
        if let java { environment.append("JAVA_HOME=\(java)") }
        return ["-c", "printf 'no\\n' | \"$@\"", "sh", "/usr/bin/env"] + environment + [avdmanager] + arguments
    }

    static func isValidName(_ name: String) -> Bool {
        !name.isEmpty && name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "-_.".contains($0)) }
    }
}

/// Written by the tool that uses the AVD for a worktree, inside `<name>.avd/`.
/// Orchard never creates AVDs and never infers ownership from an AVD's name or
/// from the directory it was launched from. Without `branch` only the
/// missing-worktree rule applies.
struct AVDOwnerMarker: Codable, Equatable, Sendable {
    static let fileName = "orchard-owner.json"
    let worktreePath: String
    var branch: String? = nil
    var lastUsedAt: Double? = nil
}

/// Stops and removes marked AVDs on the same terms as branch Simulators: the
/// owner worktree no longer exists, was reused for another branch or left on a
/// detached HEAD, its branch was merged into the cached origin default branch,
/// or a shut-down AVD has not been used for a day.
struct AVDCleanup: Sendable {
    typealias Command = ArtifactCleanup.Command
    let toolchain: AndroidToolchain
    let command: Command
    let isMissing: @Sendable (String) throws -> Bool
    let shutdownTimeout: Duration
    let shutdownPollInterval: Duration
    let now: @Sendable () -> Date

    init(toolchain: AndroidToolchain, command: @escaping Command,
         isMissing: @escaping @Sendable (String) throws -> Bool = MissingWorktree.check,
         // An emulator saves its quickboot snapshot on `emu kill`; that alone took 12 s under load.
         shutdownTimeout: Duration = .seconds(60), shutdownPollInterval: Duration = .milliseconds(250),
         now: @escaping @Sendable () -> Date = { Date() }) {
        self.toolchain = toolchain
        self.command = command
        self.isMissing = isMissing
        self.shutdownTimeout = shutdownTimeout
        self.shutdownPollInterval = shutdownPollInterval
        self.now = now
    }

    func git(_ path: String, _ arguments: [String]) async throws -> String {
        try await command("/usr/bin/git", ["--no-optional-locks", "-C", path, "-c", "core.fsmonitor=false"] + arguments)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Like `ArtifactCleanup.mergedOwner`, but the marker has no repository path:
    /// the worktree must be a linked worktree root on the marked branch, clean,
    /// and its HEAD an ancestor of the cached `origin/HEAD` or squash-merged into
    /// it (`ArtifactCleanup.contentMerged`). With `ownCommits`,
    /// HEAD must also have reached the base off its first-parent line, so a
    /// fresh worktree with no commits of its own does not count. Git errors
    /// never establish a merge.
    func merged(_ marker: AVDOwnerMarker, ownCommits: Bool) async -> Bool {
        guard let branch = marker.branch, !branch.isEmpty,
              let paths = try? await git(marker.worktreePath, ["rev-parse", "--path-format=absolute", "--show-toplevel",
                  "--git-dir", "--git-common-dir", "--symbolic-full-name", "HEAD"]).split(whereSeparator: \.isNewline),
              paths.count == 4, paths[0] == marker.worktreePath, paths[1] != paths[2],
              paths[3] == "refs/heads/" + branch,
              let base = try? await git(marker.worktreePath, ["symbolic-ref", "-q", "refs/remotes/origin/HEAD"]),
              base.hasPrefix("refs/remotes/origin/"), branch != base.dropFirst("refs/remotes/origin/".count),
              let head = try? await git(marker.worktreePath, ["rev-parse", "HEAD"]), !head.isEmpty else { return false }
        if (try? await git(marker.worktreePath, ["merge-base", head, base])) != head {
            guard await ArtifactCleanup.contentMerged(head: head, base: base,
                                                      git: { try await git(marker.worktreePath, $0) }) else { return false }
        }
        // Last: a full status of a large worktree is the slowest query.
        guard (try? await git(marker.worktreePath, ["status", "--porcelain", "--untracked-files=all",
                  "--ignore-submodules=none"]))?.isEmpty == true else { return false }
        guard ownCommits else { return true }
        guard let chain = try? await git(marker.worktreePath, ["rev-list", "--first-parent", "--parents", "\(head)..\(base)"]),
              let oldest = chain.split(separator: "\n").last?.split(separator: " "), oldest.count >= 2 else { return false }
        return oldest[1] != head
    }

    /// The marker is only rewritten when a tool starts using the AVD; the
    /// emulator keeps writing its disk images until it shuts down.
    func lastUse(_ candidate: Candidate) -> Double? {
        guard let marked = candidate.marker.lastUsedAt else { return nil }
        let entries = (try? FileManager.default.contentsOfDirectory(
            at: toolchain.directory(candidate.name), includingPropertiesForKeys: [.contentModificationDateKey]
        )) ?? []
        return entries.compactMap { try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate?
            .timeIntervalSince1970 }.reduce(marked, max)
    }

    /// A booted AVD is collected only for a missing worktree, a switched branch,
    /// or a merge of the branch's own commits with no use for an hour: Orchard
    /// has no record of what is attached to an emulator.
    func reason(_ candidate: Candidate, booted: Bool) async throws -> String? {
        if try isMissing(candidate.marker.worktreePath) { return "missing-worktree" }
        if await branchSwitched(candidate.marker) { return "branch-switched" }
        let lastUse = lastUse(candidate)
        let current = now().timeIntervalSince1970
        if booted {
            guard let lastUse, lastUse < current - ArtifactCleanup.bootedMergedGrace,
                  await merged(candidate.marker, ownCommits: true) else { return nil }
            return "merged-into-cached-origin-default"
        }
        // A tool marks the AVD before launching it, so a fresh worktree's AVD is
        // Shutdown and merged until the emulator appears. The marker value, not
        // disk writes, is used so stopping an emulator does not reset it.
        let justMarked = candidate.marker.lastUsedAt.map { $0 >= current - ArtifactCleanup.bootedMergedGrace } ?? false
        if !justMarked, await merged(candidate.marker, ownCommits: false) { return "merged-into-cached-origin-default" }
        if let lastUse, lastUse < current - ArtifactCleanup.simulatorRetention { return "unused-over-1-day" }
        return nil
    }

    /// Per-worktree Git state of operations that detach HEAD while the branch is
    /// still being worked on.
    static let detachingOperations = ["rebase-merge", "rebase-apply", "BISECT_LOG", "CHERRY_PICK_HEAD", "REVERT_HEAD", "sequencer"]

    /// A detached HEAD counts as a switch unless a `detachingOperations` entry
    /// exists. Non-root paths and Git errors never count as a switch.
    func branchSwitched(_ marker: AVDOwnerMarker) async -> Bool {
        guard let branch = marker.branch, !branch.isEmpty,
              let output = try? await command("/usr/bin/git", ["--no-optional-locks", "-C", marker.worktreePath,
                  "-c", "core.fsmonitor=false", "rev-parse", "--show-toplevel", "--absolute-git-dir",
                  "--symbolic-full-name", "HEAD"]) else { return false }
        let lines = output.split(whereSeparator: \.isNewline).map(String.init)
        guard lines.count == 3, lines[0] == marker.worktreePath else { return false }
        if lines[2].hasPrefix("refs/heads/") { return lines[2] != "refs/heads/" + branch }
        let gitDirectory = URL(fileURLWithPath: lines[1])
        return lines[2] == "HEAD" && !Self.detachingOperations.contains {
            FileManager.default.fileExists(atPath: gitDirectory.appendingPathComponent($0).path)
        }
    }

    struct Candidate { let name: String; let marker: AVDOwnerMarker }

    /// Only an ordinary `<name>.avd` directory beside `<name>.ini` with an
    /// ordinary marker file qualifies; links and unreadable markers are skipped.
    func marked() throws -> [Candidate] {
        guard FileManager.default.fileExists(atPath: toolchain.avdHome.path) else { return [] }
        // contentsOfDirectory(at:) fails on a symlink URL.
        return try FileManager.default.contentsOfDirectory(at: toolchain.avdHome.resolvingSymlinksInPath(), includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "avd" }
            .compactMap { directory in
                let name = directory.deletingPathExtension().lastPathComponent
                let marker = directory.appendingPathComponent(AVDOwnerMarker.fileName)
                guard AndroidToolchain.isValidName(name), Self.isOrdinary(directory, directory: true),
                      Self.isOrdinary(marker, directory: false), Self.isOrdinary(toolchain.ini(name), directory: false),
                      let data = try? Data(contentsOf: marker),
                      let value = try? JSONDecoder().decode(AVDOwnerMarker.self, from: data) else { return nil }
                return Candidate(name: name, marker: value)
            }
    }

    static func isOrdinary(_ url: URL, directory: Bool) -> Bool {
        var value = stat()
        guard lstat(url.path, &value) == 0 else { return false }
        return value.st_mode & mode_t(S_IFMT) == mode_t(directory ? S_IFDIR : S_IFREG)
    }

    func adb(_ arguments: [String]) async throws -> String { try await command(toolchain.adb, arguments) }

    func runningAVDs() async throws -> [String: String] {
        let output = try await adb(["devices"])
        var result: [String: String] = [:]
        for line in output.split(whereSeparator: \.isNewline).dropFirst() {
            let columns = line.split(whereSeparator: { $0.isWhitespace })
            guard columns.count >= 2, columns[0].hasPrefix("emulator-") else { continue }
            guard columns[1] == "device" else { throw OrchardError.message("Offline emulator; its identity cannot be checked") }
            let serial = String(columns[0])
            let name = try await adb(["-s", serial, "emu", "avd", "name"]).split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            guard name.count == 2, name[1] == "OK", !name[0].isEmpty else { throw OrchardError.message("Unknown emulator identity") }
            result[serial] = name[0]
        }
        return result
    }

    func connectedEmulatorSerials() async throws -> Set<String> {
        let lines = try await adb(["devices"]).split(whereSeparator: \.isNewline)
        guard lines.first?.hasPrefix("List of devices attached") == true else {
            throw OrchardError.message("Unable to confirm emulator disconnect")
        }
        // During targeted shutdown ADB can temporarily report offline or lose
        // its console identity. Wait for the already-verified serial to vanish;
        // do not query a dying emulator's name or mistake offline for absence.
        return Set(lines.dropFirst().compactMap { line in
            let columns = line.split(whereSeparator: { $0.isWhitespace })
            guard let serial = columns.first, serial.hasPrefix("emulator-") else { return nil }
            return String(serial)
        })
    }

    func waitForShutdown(_ serial: String) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                while try await self.connectedEmulatorSerials().contains(serial) {
                    try await Task.sleep(for: self.shutdownPollInterval)
                }
            }
            group.addTask {
                try await Task.sleep(for: self.shutdownTimeout)
                throw OrchardError.message("Emulator shutdown not confirmed before deadline; no retry or delete")
            }
            defer { group.cancelAll() }
            try await group.next()
        }
    }

    func run(apply: Bool, excluded: @escaping (String) -> Bool, report: inout CleanupReport) async {
        let candidates: [Candidate]
        do { candidates = try marked() } catch {
            report.error = report.error ?? String(describing: error)
            return
        }
        var running: [String: String]?
        for candidate in candidates {
            let name = candidate.name
            let worktree = candidate.marker.worktreePath
            let directory = toolchain.directory(name)
            var outcome = "preserved"
            func action(_ reason: String, _ result: String, state: String? = nil) -> CleanupReport.Action {
                .init(target: directory.path, reason: reason, outcome: result, name: name,
                      state: state, requiresShutdown: state.map { $0 == "Booted" })
            }
            do {
                guard !excluded(worktree) else { continue }
                // Booted rules are a subset of these, so ADB is only asked about eligible AVDs.
                guard try await self.reason(candidate, booted: false) != nil else { continue }
                guard FileManager.default.isExecutableFile(atPath: toolchain.avdmanager),
                      FileManager.default.isExecutableFile(atPath: toolchain.adb) else {
                    throw OrchardError.message("Android tooling unavailable")
                }
                if running == nil { running = try await runningAVDs() }
                let serials = (running ?? [:]).filter { $0.value == name }.map(\.key)
                guard serials.count <= 1 else { throw OrchardError.message("Multiple running instances of AVD") }
                let booted = !serials.isEmpty
                let state = booted ? "Booted" : "Shutdown"
                guard let reason = try await self.reason(candidate, booted: booted) else { continue }
                if !apply {
                    report.actions.append(action(reason, "would-remove", state: state)); continue
                }
                if let serial = serials.first {
                    outcome = "shutdown-unconfirmed"
                    _ = try await adb(["-s", serial, "emu", "kill"])
                    try await waitForShutdown(serial)
                    outcome = "stopped-preserved"
                }
                running = nil
                // Rechecked as shut down: stopping the emulator rewrites its disk images.
                guard try await self.reason(candidate, booted: false) == reason, try marked().contains(where: { $0.name == name && $0.marker == candidate.marker }),
                      try await !runningAVDs().values.contains(name) else {
                    throw OrchardError.message("Emulator still running or AVD/worktree changed")
                }
                outcome = "deletion-unconfirmed"
                _ = try await command("/bin/sh", toolchain.avdmanagerArguments(["delete", "avd", "-n", name]))
                guard !FileManager.default.fileExists(atPath: toolchain.ini(name).path),
                      !FileManager.default.fileExists(atPath: directory.path) else {
                    throw OrchardError.message("AVD removal not confirmed; no filesystem fallback or retry")
                }
                report.actions.append(action(reason, "removed", state: state))
            } catch {
                report.error = report.error ?? String(describing: error)
                report.actions.append(action(String(describing: error), outcome))
            }
        }
    }
}
