import Darwin
import Foundation

public struct CleanupReport: Codable, Sendable {
    public struct Action: Codable, Sendable {
        public let target: String
        public let reason: String
        public let outcome: String
        public var name: String? = nil
        public var lastUsedAt: String? = nil
        public var estimatedBytes: Int64? = nil
        public var state: String? = nil
        public var requiresShutdown: Bool? = nil
    }
    public var actions: [Action] = []
    public var alreadyRunning = false
    public var error: String?
}

public struct ArtifactCleanup: Sendable {
    public enum Scope: String, Sendable {
        case all, devices, simulators, emulators, derivedData = "derived-data", sourcePackages = "source-packages"
    }
    typealias Command = @Sendable (String, [String]) async throws -> String
    let store: ArtifactStore
    let derivedData: URL
    let devices: URL
    let sourcePackages: URL?
    let products: URL?
    let toolchain: AndroidToolchain
    let command: Command
    let now: @Sendable () -> Date
    let closeWindow: @Sendable (String, String, String?, Bool) async throws -> Void
    let closeDeletedWindows: @Sendable (String) async throws -> Void
    let windowAccess: (@Sendable () async -> CleanupReport.Action?)?
    let runtimeMaintenance: (@Sendable () async -> CleanupReport.Action?)?
    let activeRuns: @Sendable () -> [LiveRun]
    let stopRun: @Sendable (LiveRun) async -> Bool
    static let retention: TimeInterval = 7 * 86400
    static let templateRetention: TimeInterval = 30 * 86400
    static let simulatorRetention: TimeInterval = 86400
    static let bootedMergedGrace: TimeInterval = 3600
    static let bootedIdleGrace: TimeInterval = 1800
    static let managedDerivedDataGrace: TimeInterval = 3600
    static let squashSearchLimit = 300
    static let fullPassInterval: TimeInterval = 3600

    struct LiveRun: Sendable, Equatable {
        let id: String
        let pid: Int32
        let destination: String
        let projectFilePath: String
    }

    static func liveRuns() -> [LiveRun] {
        RunStore.shared.loadAll().compactMap { record in
            guard record.status == .running, let pid = record.pid, kill(pid, 0) == 0 || errno == EPERM else { return nil }
            return LiveRun(id: record.id, pid: pid, destination: record.destination.id, projectFilePath: record.projectFilePath)
        }
    }

    /// Same as `orchard stop`: the run's SIGTERM handler terminates the launched app.
    static func stop(_ run: LiveRun) async -> Bool {
        // A recycled PID must not receive the signal.
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard proc_pidpath(run.pid, &buffer, UInt32(buffer.count)) > 0,
              URL(fileURLWithPath: String(cString: buffer)).lastPathComponent == "orchard",
              kill(run.pid, SIGTERM) == 0 else { return false }
        let deadline = Date().addingTimeInterval(60)
        while kill(run.pid, 0) == 0 {
            guard Date() < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(200))
        }
        return true
    }

    public init() {
        self.init(store: ArtifactStore(),
                  derivedData: ManagedDerivedData.standardRoot,
                  devices: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Developer/CoreSimulator/Devices"),
                  sourcePackages: SourcePackageCache.defaultRoot,
                  products: BuildProducts.defaultRoot,
                  runtimeMaintenance: { await SimulatorBaseService().maintain() },
                  closeWindow: { try await DeviceWindowCloser.close(name: $0, runtime: $1, deviceType: $2, uniqueDevice: $3) },
                  closeDeletedWindows: { try await DeviceWindowCloser.closeDeleted(name: $0) },
                  windowAccess: { DeviceWindowCloser.accessReport() })
    }

    init(store: ArtifactStore, derivedData: URL, devices: URL, sourcePackages: URL? = nil, products: URL? = nil,
         toolchain: AndroidToolchain = AndroidToolchain(),
         now: @escaping @Sendable () -> Date = { Date() },
         runtimeMaintenance: (@Sendable () async -> CleanupReport.Action?)? = nil,
         closeWindow: @escaping @Sendable (String, String, String?, Bool) async throws -> Void = { _, _, _, _ in },
         closeDeletedWindows: @escaping @Sendable (String) async throws -> Void = { _ in },
         windowAccess: (@Sendable () async -> CleanupReport.Action?)? = nil,
         activeRuns: @escaping @Sendable () -> [LiveRun] = { ArtifactCleanup.liveRuns() },
         stopRun: @escaping @Sendable (LiveRun) async -> Bool = { await ArtifactCleanup.stop($0) },
         command: @escaping Command = { executable, arguments in
             // Every command is a short query cleanup waits on while holding its locks.
             // At background QoS under load, CoreSimulator, ADB and avdmanager IPC
             // stalled indefinitely, and git, ps and lsof calls that take 10-300 ms at
             // utility took 3-48 s. The collector's own deletions stay low priority.
             try await SimulatorProcess.execute(executable: executable, arguments: arguments, timeout: 60,
                 processQualityOfService: .utility)
         }) {
        self.store = store
        self.derivedData = derivedData
        self.devices = devices
        self.sourcePackages = sourcePackages
        self.products = products
        self.toolchain = toolchain
        self.now = now
        self.command = command
        self.closeWindow = closeWindow
        self.closeDeletedWindows = closeDeletedWindows
        self.windowAccess = windowAccess
        self.runtimeMaintenance = runtimeMaintenance
        self.activeRuns = activeRuns
        self.stopRun = stopRun
    }

    struct Settings: Codable { var excludedPaths: [String] = [] }
    struct Device: Decodable, Sendable {
        let udid: String
        let name: String
        let state: String
        let lastBootedAt: String?
        let lastUsedAt: String?
        let dataPathSize: Int64?
        let deviceTypeIdentifier: String?
        var runtimeIdentifier: String? = nil
    }
    struct DeviceList: Decodable { let devices: [String: [Device]] }
    struct Trash: Codable { let path: String }

    public func run(apply: Bool, directories: [URL] = [], discover: Bool = true, scope: Scope = .all) async -> CleanupReport {
        var report = CleanupReport()
        do {
            guard let lease = try ArtifactLease.tryAcquire(store.root.appendingPathComponent("cleanup.lock")) else {
                report.alreadyRunning = true
                return report
            }
            defer { lease.close() }
            let settings = try store.read(Settings.self, at: store.root.appendingPathComponent("settings.json")) ?? Settings()
            if discover { try await discoverOwners(directories: directories) }
            let owners = try store.all(ArtifactProject.self, in: "projects")
            if scope == .all || scope == .derivedData {
                if apply { try drainTrash(report: &report) }
                try await cleanDerivedData(owners: owners, settings: settings, apply: apply, report: &report)
            }
            if [.all, .devices, .simulators].contains(scope) {
                if let windowAccess, let access = await windowAccess() { report.actions.append(access) }
                if apply, let runtimeMaintenance, let action = await runtimeMaintenance() { report.actions.append(action) }
                try await cleanSimulators(settings: settings, apply: apply, report: &report)
                try await cleanProducts(apply: apply, report: &report)
            }
            if [.all, .devices, .emulators].contains(scope) {
                await AVDCleanup(toolchain: toolchain, command: command, now: now)
                    .run(apply: apply, excluded: { excluded(path: $0, settings: settings) }, report: &report)
            }
            if scope == .all || scope == .sourcePackages {
                for root in [sourcePackages, ManagedDerivedData.packageTemplates(root: derivedData)].compactMap({ $0 }) {
                    try await cleanSourcePackages(in: root, owners: owners, settings: settings, apply: apply, report: &report)
                }
            }
        } catch {
            report.error = String(describing: error)
        }
        if !report.alreadyRunning {
            if apply, scope == .all, report.error == nil {
                try? store.write(FullPass(completedAt: now()), to: fullPassURL)
            }
            try? store.write(report, to: store.root.appendingPathComponent("last-report.json"))
        }
        return report
    }

    struct FullPass: Codable { let completedAt: Date }
    private var fullPassURL: URL { store.root.appendingPathComponent("full-pass.json") }

    /// A full collection is skipped while a devices-only pass holds the lock, and
    /// frequent commands keep such passes running, so the drain has to run it.
    func fullPassIsDue() -> Bool {
        guard let last = try? store.read(FullPass.self, at: fullPassURL) else { return true }
        return now().timeIntervalSince(last.completedAt) >= Self.fullPassInterval
    }

    private func discoverOwners(directories: [URL]) async throws {
        let existing = try store.all(ArtifactProject.self, in: "projects")
        let roots = Set(directories + existing.map { URL(fileURLWithPath: $0.owner.repositoryPath) })
        let contexts = await WorktreeContextResolver().resolve(fromConfiguredDirectoryURLs: Array(roots))
        for context in contexts {
            guard let owner = try? await ArtifactOwner.resolve(context.project),
                  let lease = try ArtifactLease.tryAcquire(store.projectLock(owner.projectPath)) else { continue }
            defer { lease.close() }
            if try store.read(ArtifactProject.self, at: store.projectURL(owner.projectPath)) == nil {
                // Discovery is not usage. Otherwise opening Orchard would keep
                // every stale worktree's artifacts alive forever.
                try store.write(ArtifactProject(owner: owner, lastUsedAt: 0), to: store.projectURL(owner.projectPath))
            }
        }
        // Existing run records provide a UDID-to-project association; a branch
        // shaped name alone never establishes ownership of another app's data.
        let known = try store.all(ArtifactProject.self, in: "projects")
        for run in RunStore.shared.loadAll() where run.destination.kind == "simulator" {
            guard !ArtifactStore.isStandardSimulator(run.destination.name),
                  UUID(uuidString: run.destination.id) != nil,
                  let owner = known.first(where: { $0.owner.projectPath == run.projectFilePath })?.owner,
                  let lease = try ArtifactLease.tryAcquire(store.simulatorLock(run.destination.id)) else { continue }
            defer { lease.close() }
            let url = store.simulatorURL(run.destination.id)
            var record = try store.read(ArtifactSimulator.self, at: url)
                ?? ArtifactSimulator(udid: run.destination.id, name: run.destination.name, owners: [], lastUsedAt: 0)
            guard record.name == run.destination.name else { continue }
            record.owners.insert(owner)
            record.lastUsedAt = max(record.lastUsedAt, run.updatedAt)
            try store.write(record, to: url)
        }
    }

    static func contains(_ path: String, in parent: String) -> Bool {
        path == parent || path.hasPrefix(parent.hasSuffix("/") ? parent : parent + "/")
    }

    private func excluded(_ owner: ArtifactOwner, settings: Settings) -> Bool {
        excluded(path: owner.projectPath, settings: settings) || excluded(path: owner.worktreePath, settings: settings)
    }

    private func excluded(path: String, settings: Settings) -> Bool {
        settings.excludedPaths.contains {
            Self.contains(path, in: URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath).resolvingSymlinksInPath().path)
        }
    }

    func owner(for workspace: String, known: [ArtifactProject]) -> ArtifactOwner? {
        if let exact = known.first(where: { $0.owner.projectPath == workspace }) { return exact.owner }
        if let parent = known.map(\.owner).filter({ Self.contains(workspace, in: $0.worktreePath) })
            .max(by: { $0.worktreePath.count < $1.worktreePath.count }) {
            // The main checkout contains .claude worktrees, so inspect those
            // boundaries before treating a missing child as the main project.
            for component in [".claude/worktrees", ".worktrees"] {
                let prefix = URL(fileURLWithPath: parent.repositoryPath).appendingPathComponent(component).path + "/"
                if workspace.hasPrefix(prefix), let name = workspace.dropFirst(prefix.count).split(separator: "/").first {
                    return ArtifactOwner(projectPath: workspace, worktreePath: prefix + name,
                                         repositoryPath: parent.repositoryPath)
                }
            }
            return ArtifactOwner(projectPath: workspace, worktreePath: parent.worktreePath, repositoryPath: parent.repositoryPath)
        }
        // Missing Codex/external worktrees need a recorded association. Their
        // directory basename is insufficient evidence of repository ownership.
        return nil
    }

    private func worktreeExists(_ owner: ArtifactOwner) throws -> Bool {
        // ENOENT is different from a permission or I/O failure.
        do {
            let values = try URL(fileURLWithPath: owner.worktreePath).resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink != true else {
                throw OrchardError.message("Worktree is no longer an ordinary directory: \(owner.worktreePath)")
            }
            return true
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile { return false }
    }

    private func workspace(in directory: URL) throws -> String? {
        let info = directory.appendingPathComponent("info.plist")
        guard FileManager.default.fileExists(atPath: info.path),
              let value = try PropertyListSerialization.propertyList(from: Data(contentsOf: info), format: nil) as? [String: Any],
              let path = value["WorkspacePath"] as? String, path.hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    }

    private func lastBuild(in directory: URL, owner: ArtifactOwner) throws -> Double? {
        var dates: [Double] = []
        if let record = try store.read(ArtifactProject.self, at: store.projectURL(owner.projectPath)), record.lastUsedAt > 0 {
            dates.append(record.lastUsedAt)
        }
        for relative in ["", "Logs/Build", "Build/Intermediates.noindex/XCBuildData/build.db"] {
            let url = relative.isEmpty ? directory : directory.appendingPathComponent(relative)
            if FileManager.default.fileExists(atPath: url.path),
               let date = try url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate {
                dates.append(date.timeIntervalSince1970)
            }
        }
        return dates.max()
    }

    private func packagesAreUnmodified(in directory: URL) async throws -> Bool {
        let root = directory.appendingPathComponent("SourcePackages/checkouts")
        guard FileManager.default.fileExists(atPath: root.path) else { return true }
        for checkout in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isSymbolicLinkKey]) {
            guard try checkout.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else { return false }
            // Matching mode reports even empty ignored directories such as Xcode's .swiftpm/xcode.
            let status = try await command("/usr/bin/git", ["--no-optional-locks", "-C", checkout.path,
                "-c", "core.fsmonitor=false", "status", "--porcelain", "--untracked-files=all",
                "--ignored=traditional", "--ignore-submodules=none"])
            if !status.isEmpty { return false }
        }
        return true
    }

    private static let buildServiceNames: Set<String> = ["XCBBuildService", "XCBuildService", "SWBBuildService"]

    private func processes() async throws -> [(pid: String, path: String)] {
        try await command("/bin/ps", ["-axo", "pid=,comm="]).split(separator: "\n").compactMap {
            let pieces = $0.trimmingCharacters(in: .whitespaces).split(maxSplits: 1, whereSeparator: { $0.isWhitespace })
            return pieces.count == 2 ? (String(pieces[0]), String(pieces[1])) : nil
        }
    }

    /// Only Orchard builds in a managed directory, and its lease already covers
    /// those, so an unrelated `xcodebuild` does not postpone the collection.
    private func externallyUsed(_ directory: URL, managed: Bool) async throws -> Bool {
        var buildServices: [String] = []
        for process in try await processes() {
            let name = URL(fileURLWithPath: process.path).lastPathComponent
            if name == "xcodebuild", !managed { return true }
            if Self.buildServiceNames.contains(name) { buildServices.append(process.pid) }
        }
        guard !buildServices.isEmpty else { return false }
        let files = try await command("/usr/sbin/lsof", ["-nP", "-a", "-p", buildServices.joined(separator: ","), "-F", "n"])
        return files.split(separator: "\n").contains { $0.hasPrefix("n") && Self.contains(String($0.dropFirst()), in: directory.path) }
    }

    private func cleanDerivedData(owners: [ArtifactProject], settings: Settings, apply: Bool,
                                  report: inout CleanupReport) async throws {
        // The root may be a symlink to another volume. FileManager cannot enumerate
        // a symlink URL, and lsof reports open files by their real path.
        let derivedData = derivedData.resolvingSymlinksInPath()
        guard FileManager.default.fileExists(atPath: derivedData.path) else { return }
        let managedOwners = Dictionary(owners.map { (ManagedDerivedData.name(forProjectPath: $0.owner.projectPath), $0.owner) },
                                       uniquingKeysWith: { first, _ in first })
        let overLimit = try managedOverLimit(in: derivedData, owners: managedOwners)
        for directory in try FileManager.default.contentsOfDirectory(at: derivedData,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles]) {
            do {
                let values = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                guard values.isDirectory == true, values.isSymbolicLink != true,
                      let owner = try managedOwners[directory.lastPathComponent]
                          ?? workspace(in: directory).flatMap({ owner(for: $0, known: owners) }),
                      !excluded(owner, settings: settings) else { continue }
                guard let lease = try ArtifactLease.tryAcquire(store.projectLock(owner.projectPath)) else {
                    report.actions.append(.init(target: directory.path, reason: "active-build", outcome: "preserved")); continue
                }
                defer { lease.close() }
                let managed = managedOwners[directory.lastPathComponent] != nil
                // The usage may have changed since the limit was evaluated, so
                // it is checked again under the lease.
                func currentReason() throws -> String? {
                    guard try managed || workspace(in: directory) == owner.projectPath else { return nil }
                    guard try worktreeExists(owner) else { return "missing-worktree" }
                    guard let age = try lastBuild(in: directory, owner: owner).map({ now().timeIntervalSince1970 - $0 }) else { return nil }
                    if age >= Self.retention { return "unused-7-days" }
                    return overLimit.contains(directory.lastPathComponent) && age >= Self.managedDerivedDataGrace ? "over-limit" : nil
                }
                guard let reason = try currentReason() else { continue }
                guard try await !externallyUsed(directory, managed: managed) else {
                    report.actions.append(.init(target: directory.path, reason: "external-build", outcome: "preserved")); continue
                }
                guard try await packagesAreUnmodified(in: directory) else {
                    report.actions.append(.init(target: directory.path, reason: "modified-packages", outcome: "preserved")); continue
                }
                if apply {
                    guard try await !externallyUsed(directory, managed: managed) else {
                        report.actions.append(.init(target: directory.path, reason: "external-build", outcome: "preserved")); continue
                    }
                    // Recheck after subprocesses. Moving aside under the lease
                    // is fast; slow recursive removal runs after releasing it.
                    guard try currentReason() != nil else { continue }
                    let trash = derivedData.appendingPathComponent(".orchard-cleanup-\(UUID().uuidString)")
                    let receipt = store.root.appendingPathComponent("trash/\(trash.lastPathComponent).json")
                    try store.write(Trash(path: trash.path), to: receipt)
                    try FileManager.default.moveItem(at: directory, to: trash)
                    lease.close()
                    try FileManager.default.removeItem(at: trash)
                    try FileManager.default.removeItem(at: receipt)
                }
                report.actions.append(.init(target: directory.path, reason: reason, outcome: apply ? "removed" : "would-remove"))
            } catch {
                report.actions.append(.init(target: directory.path, reason: String(describing: error), outcome: "preserved"))
            }
        }
    }

    private func managedOverLimit(in root: URL, owners: [String: ArtifactOwner]) throws -> Set<String> {
        let used = try owners.compactMap { name, owner -> (name: String, at: Double)? in
            let directory = root.appendingPathComponent(name)
            guard FileManager.default.fileExists(atPath: directory.path) else { return nil }
            return (name, try lastBuild(in: directory, owner: owner) ?? 0)
        }
        return Set(used.sorted { $0.at > $1.at }.dropFirst(ManagedDerivedData.limit).map(\.name))
    }

    /// Branch Simulators are deleted per worktree, so keying products by
    /// destination alone left a copy per deleted device until the 7-day prune.
    private func cleanProducts(apply: Bool, report: inout CleanupReport) async throws {
        guard let products, FileManager.default.fileExists(atPath: products.path) else { return }
        let names = try FileManager.default.contentsOfDirectory(atPath: products.path).filter { $0.count == 64 }.sorted()
        guard !names.isEmpty else { return }
        let destinations = try await deviceList().map(\.udid) + activeRuns().map(\.destination)
        let keep = Set(destinations.map { ArtifactStore.key($0) })
        for name in names where !keep.contains(name) {
            let directory = products.appendingPathComponent(name)
            if apply {
                do {
                    try FileManager.default.removeItem(at: directory)
                } catch {
                    report.actions.append(.init(target: directory.path, reason: String(describing: error), outcome: "preserved"))
                    continue
                }
            }
            report.actions.append(.init(target: directory.path, reason: "missing-destination", outcome: apply ? "removed" : "would-remove"))
        }
    }

    private func drainTrash(report: inout CleanupReport) throws {
        for item in try store.all(Trash.self, in: "trash") {
            let path = URL(fileURLWithPath: item.path)
            guard path.deletingLastPathComponent().resolvingSymlinksInPath().path == derivedData.resolvingSymlinksInPath().path,
                  path.lastPathComponent.hasPrefix(".orchard-cleanup-"),
                  UUID(uuidString: String(path.lastPathComponent.dropFirst(".orchard-cleanup-".count))) != nil else { continue }
            if FileManager.default.fileExists(atPath: path.path) {
                guard try path.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else { continue }
                try FileManager.default.removeItem(at: path)
                report.actions.append(.init(target: path.path, reason: "interrupted-cleanup", outcome: "removed"))
            }
            try FileManager.default.removeItem(at: store.root.appendingPathComponent("trash/\(path.lastPathComponent).json"))
        }
    }

    private func simctl(_ arguments: [String]) async throws -> String {
        try await command("/usr/bin/xcrun", ["simctl", "--set", devices.path] + arguments)
    }

    private func deviceList() async throws -> [Device] {
        let output = try await simctl(["list", "devices", "-j"])
        return try JSONDecoder().decode(DeviceList.self, from: Data(output.utf8)).devices.flatMap { runtime, devices in
            devices.map { device in var value = device; value.runtimeIdentifier = runtime; return value }
        }
    }

    static func epoch(_ text: String?) -> Double? {
        guard let text else { return nil }
        let format = ISO8601DateFormatter()
        format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = format.date(from: text) { return date.timeIntervalSince1970 }
        format.formatOptions = [.withInternetDateTime]
        return format.date(from: text)?.timeIntervalSince1970
    }

    // CoreSimulator/Orchard usage metadata only; directory mtimes are not usage.
    // An unreadable activity receipt is treated as current use.
    private func lastUse(_ record: ArtifactSimulator, _ device: Device) -> Double? {
        let receipt: Double?
        do { receipt = try DeviceActivity.latest(store: store, device: record.udid) } catch { receipt = now().timeIntervalSince1970 }
        return [record.lastUsedAt > 0 ? record.lastUsedAt : nil, receipt,
                Self.epoch(device.lastUsedAt), Self.epoch(device.lastBootedAt)].compactMap { $0 }.max()
    }

    private func git(_ path: String, _ args: [String]) async throws -> String {
        try await command("/usr/bin/git", ["--no-optional-locks", "-C", path,
            "-c", "core.fsmonitor=false"] + args).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// True only when every existing owner worktree is a worktree root whose
    /// checked-out branch maps to another Simulator name: the folder was reused
    /// for a different branch. Detached HEADs and Git errors never qualify.
    private func branchSwitched(_ record: ArtifactSimulator) async -> Bool {
        var live = 0
        for owner in record.owners {
            guard let exists = try? worktreeExists(owner) else { return false }
            guard exists else { continue }
            live += 1
            guard (try? await git(owner.worktreePath, ["rev-parse", "--show-toplevel"])) == owner.worktreePath,
                  let branch = try? await git(owner.worktreePath, ["symbolic-ref", "-q", "HEAD"]),
                  branch.hasPrefix("refs/heads/"),
                  SimulatorBaseService.simulatorName(forBranch: String(branch.dropFirst("refs/heads/".count))) != record.name else {
                return false
            }
        }
        return live > 0
    }

    private func mergedOwner(_ owner: ArtifactOwner, simulatorName: String) async throws -> Bool {
        guard owner.worktreePath != owner.repositoryPath, try worktreeExists(owner) else { return false }
        guard try await git(owner.worktreePath, ["rev-parse", "--show-toplevel"]) == owner.worktreePath else { return false }
        let branch = try await git(owner.worktreePath, ["symbolic-ref", "-q", "HEAD"])
        let base = try await git(owner.repositoryPath, ["symbolic-ref", "-q", "refs/remotes/origin/HEAD"])
        guard branch.hasPrefix("refs/heads/"), base.hasPrefix("refs/remotes/origin/"),
              SimulatorBaseService.simulatorName(forBranch: String(branch.dropFirst("refs/heads/".count))) == simulatorName,
              branch != "refs/heads/" + base.dropFirst("refs/remotes/origin/".count) else { return false }
        let head = try await git(owner.worktreePath, ["rev-parse", "HEAD"])
        guard !head.isEmpty else { return false }
        if try await git(owner.repositoryPath, ["merge-base", head, base]) != head {
            guard await Self.contentMerged(head: head, base: base, git: { try await git(owner.repositoryPath, $0) }) else { return false }
        }
        // Last: a full status of a large worktree is the slowest query.
        return try await git(owner.worktreePath, ["status", "--porcelain", "--untracked-files=all",
            "--ignore-submodules=none"]).isEmpty
    }

    /// A squash or rebase merge leaves HEAD off the base. It is merged when a base
    /// commit that changed every file the branch changed already holds the branch:
    /// merging HEAD into that commit changes nothing. The current base tip would
    /// conflict once those files change again after the merge. A conflict or Git
    /// error is never a merge.
    static func contentMerged(head: String, base: String, git: ([String]) async throws -> String) async -> Bool {
        guard let mergeBase = try? await git(["merge-base", head, base]), !mergeBase.isEmpty,
              let changed = try? await git(["diff", "--name-only", "--no-renames", mergeBase, head]), !changed.isEmpty,
              let log = try? await git(["log", "--first-parent", "--diff-merges=first-parent", "--no-renames", "--name-only",
                                        "--format=%x00%H", "--max-count=\(squashSearchLimit)", "\(mergeBase)..\(base)"])
        else { return false }
        let files = Set(changed.split(separator: "\n"))
        for entry in log.split(separator: "\0") {
            let lines = entry.split(separator: "\n")
            guard let commit = lines.first.map(String.init), files.isSubset(of: Set(lines.dropFirst())),
                  let merged = try? await git(["merge-tree", "--write-tree", "--no-messages", commit, head]),
                  let tree = merged.split(separator: "\n").first,
                  let commitTree = try? await git(["rev-parse", "--verify", "\(commit)^{tree}"]) else { continue }
            if String(tree) == commitTree { return true }
        }
        return false
    }

    /// A worktree just created from the default branch is merged too. Only a HEAD
    /// that reached the base through a merge commit, off its first-parent line,
    /// or a squashed HEAD that is not on that line at all, shows that the
    /// branch's own work was merged.
    private func ownCommitsMerged(_ owner: ArtifactOwner, simulatorName: String) async throws -> Bool {
        guard try await mergedOwner(owner, simulatorName: simulatorName) else { return false }
        let head = try await git(owner.worktreePath, ["rev-parse", "HEAD"])
        let base = try await git(owner.repositoryPath, ["symbolic-ref", "-q", "refs/remotes/origin/HEAD"])
        let chain = try await git(owner.repositoryPath, ["rev-list", "--first-parent", "--parents", "\(head)..\(base)"])
        guard let oldest = chain.split(separator: "\n").last?.split(separator: " "), oldest.count >= 2 else { return false }
        return oldest[1] != head
    }

    private func allOwnersMerged(_ record: ArtifactSimulator, ownCommits: Bool = false) async throws -> Bool {
        var live = 0
        for owner in record.owners where try worktreeExists(owner) {
            live += 1
            let merged = ownCommits ? try? await ownCommitsMerged(owner, simulatorName: record.name)
                                    : try? await mergedOwner(owner, simulatorName: record.name)
            guard merged == true else { return false }
        }
        return live > 0
    }

    /// Returns the attached runs to stop before collection, or nil to keep the device.
    private func bootedMergedRuns(_ record: ArtifactSimulator, _ device: Device) async throws -> [LiveRun]? {
        guard let lastUse = lastUse(record, device),
              lastUse < now().timeIntervalSince1970 - Self.bootedMergedGrace,
              try await allOwnersMerged(record) else { return nil }
        let runs = activeRuns().filter { $0.destination == record.udid }
        guard !runs.isEmpty else { return [] }
        let projects = Set(record.owners.map(\.projectPath))
        guard runs.allSatisfy({ projects.contains($0.projectFilePath) }),
              try await allOwnersMerged(record, ownCommits: true) else { return nil }
        return runs
    }

    /// UI automation and manual use leave no usage metadata, but the device's own
    /// backboardd logs every touch and key event. CPU time is no substitute: a
    /// looping video or animation keeps it rising with nobody at the device.
    /// Merged owners are left to the merged rule, which deletes the device afterwards.
    private func idleCandidate(_ record: ArtifactSimulator, _ device: Device) async throws -> Bool {
        guard let lastUse = lastUse(record, device),
              lastUse < now().timeIntervalSince1970 - Self.bootedIdleGrace,
              try await !allOwnersMerged(record) else { return false }
        return try await !recentInput(device)
    }

    /// Returns the first run whose stop was not confirmed.
    private func stopRuns(_ runs: [LiveRun], reason: String, name: String, report: inout CleanupReport) async -> LiveRun? {
        for run in runs {
            guard await stopRun(run) else { return run }
            report.actions.append(.init(target: run.id, reason: reason, outcome: "stopped", name: name))
        }
        return nil
    }

    /// An unreadable log counts as input.
    private func recentInput(_ device: Device) async throws -> Bool {
        guard let log = try? await simctl(["spawn", device.udid, "log", "show", "--style", "compact",
            "--last", "\(Int(Self.bootedIdleGrace / 60))m", "--predicate",
            #"subsystem == "com.apple.BackBoard" AND category IN {"TouchEvents", "EventDelivery"}"#]) else { return true }
        return log.split(separator: "\n").contains { $0.first?.isNumber == true }
    }

    private func simulatorReason(_ record: ArtifactSimulator, device: Device) async throws -> String? {
        guard !record.owners.isEmpty else { return nil }
        if try record.owners.allSatisfy({ try !worktreeExists($0) }) { return "missing-worktree" }
        if await branchSwitched(record) { return "branch-switched" }
        // No fetch/prune or GitHub requests. Missing refs, detached HEAD,
        // dirty/unmerged owners and uncertain Git results never establish a merge.
        if try await allOwnersMerged(record) { return "merged-into-cached-origin-default" }
        if let lastUse = lastUse(record, device), lastUse < now().timeIntervalSince1970 - Self.simulatorRetention {
            return "unused-over-1-day"
        }
        return nil
    }

    struct ExternalUsage {
        let buildRunning: Bool
        let openPaths: [(pid: String?, path: String)]
        func contains(_ paths: [String], ignoring pids: Set<String> = []) -> Bool {
            buildRunning || openPaths.contains { file in
                !(file.pid.map(pids.contains) ?? false) && paths.contains { ArtifactCleanup.contains(file.path, in: $0) }
            }
        }
    }

    private func externalUsage() async throws -> ExternalUsage {
        // Build services stay resident while Xcode is open, so only the files they
        // hold, which the system-wide lsof below already reports, count as use.
        let buildRunning = try await processes().contains {
            URL(fileURLWithPath: $0.path).lastPathComponent == "xcodebuild"
        }
        if buildRunning { return ExternalUsage(buildRunning: true, openPaths: []) }
        let files = try await command("/usr/sbin/lsof", ["-nP", "-F", "pn"])
        var pid: String?
        var openPaths: [(pid: String?, path: String)] = []
        for line in files.split(separator: "\n") {
            if line.hasPrefix("p") { pid = String(line.dropFirst()) }
            else if line.hasPrefix("n") { openPaths.append((pid, String(line.dropFirst()))) }
        }
        return ExternalUsage(buildRunning: false, openPaths: openPaths)
    }

    // A Shutdown device has no launchd_sim, so any process still running from its
    // data directory was orphaned by an earlier teardown. Such processes have been
    // seen spinning at several cores' worth of CPU for days after their device was deleted.
    private func deviceProcesses(_ device: Device) async throws -> [String] {
        // ps reports executables by their real path, which differs when the device set is a symlink.
        let roots = Set([devices, devices.resolvingSymlinksInPath()].map { $0.appendingPathComponent(device.udid).path })
        return try await processes().filter { process in roots.contains { Self.contains(process.path, in: $0) } }.map(\.pid)
    }

    private func terminateDeviceProcesses(_ device: Device) async throws -> Bool {
        for signal in ["-TERM", "-KILL"] {
            let pids = try await deviceProcesses(device)
            if pids.isEmpty { return true }
            _ = try? await command("/bin/kill", [signal] + pids)
            for _ in 0..<10 {
                if try await deviceProcesses(device).isEmpty { return true }
                try await Task.sleep(nanoseconds: 300_000_000)
            }
        }
        return try await deviceProcesses(device).isEmpty
    }

    /// Files open in an owner worktree are not evidence that this device is in use:
    /// agent sessions, shells and daemons keep one as their working directory for
    /// days, and the main checkout also contains every nested worktree.
    private func simulatorPaths(_ device: Device) -> [String] {
        [devices, devices.resolvingSymlinksInPath()].map { $0.appendingPathComponent(device.udid).path }
    }

    /// A booted device counts as current use, except when every owner worktree
    /// is gone: then it is stopped and collected like a shut-down one. When the
    /// owner folders were reused for another branch it is only stopped; the
    /// shut-down rules collect it later.
    private func ownersMissing(_ record: ArtifactSimulator) throws -> Bool {
        guard !record.owners.isEmpty else { return false }
        return try record.owners.allSatisfy { try !worktreeExists($0) }
    }

    @discardableResult
    private func closeWindow(of device: Device, report: inout CleanupReport) async -> Bool {
        guard let runtime = device.runtimeIdentifier else { return false }
        func title(_ device: Device) -> String? {
            device.runtimeIdentifier.flatMap {
                try? DeviceWindowCloser.title(name: device.name, runtime: $0, deviceType: device.deviceTypeIdentifier)
            }
        }
        do {
            // Read fresh: a device deleted earlier in this pass no longer competes for the title.
            let unique = try await deviceList().filter { $0.name == device.name && title($0) == title(device) }.count == 1
            try await closeWindow(device.name, runtime, device.deviceTypeIdentifier, unique)
            return true
        } catch {
            report.actions.append(.init(target: device.udid, reason: "window-left-open: \(error)", outcome: "skipped", name: device.name))
            return false
        }
    }

    /// A device deleted outside Orchard (a direct `simctl delete`) never went
    /// through the removal path, so its Device Hub window and record remain.
    private func forgetDeleted(_ entry: ArtifactSimulator, apply: Bool, report: inout CleanupReport) async {
        func action(_ reason: String, _ outcome: String) -> CleanupReport.Action {
            .init(target: entry.udid, reason: reason, outcome: outcome, name: entry.name)
        }
        guard apply else { report.actions.append(action("deleted-outside-orchard", "would-forget")); return }
        do {
            guard let lease = try ArtifactLease.tryAcquire(store.simulatorLock(entry.udid)) else { return }
            defer { lease.close() }
            guard let record = try store.read(ArtifactSimulator.self, at: store.simulatorURL(entry.udid)),
                  record.name == entry.name else { return }
            let devices = try await deviceList()
            guard !devices.contains(where: { $0.udid == record.udid }) else { return }
            // A live device of the same name may own any of those windows.
            if !devices.contains(where: { $0.name == record.name }) {
                try await closeDeletedWindows(record.name)
            }
            try FileManager.default.removeItem(at: store.simulatorURL(record.udid))
            report.actions.append(action("deleted-outside-orchard", "forgotten"))
        } catch {
            report.actions.append(action("window-left-open: \(error)", "skipped"))
        }
    }

    private func cleanSimulators(settings: Settings, apply: Bool, report: inout CleanupReport) async throws {
        let records = try store.all(ArtifactSimulator.self, in: "simulators")
        guard !records.isEmpty else { return }
        let inventory = try await deviceList()
        var cachedUsage: ExternalUsage?
        for entry in records {
            var current: Device?
            var deletionRequested = false
            var deletionConfirmed = false
            var shutdownRequested = false
            func action(_ reason: String, _ outcome: String) -> CleanupReport.Action {
                .init(target: entry.udid, reason: reason, outcome: outcome, name: entry.name,
                      lastUsedAt: current.flatMap { lastUse(entry, $0) }
                        .map { ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: $0)) },
                      estimatedBytes: current?.dataPathSize, state: current?.state,
                      requiresShutdown: current.map { $0.state == "Booted" })
            }
            do {
                guard UUID(uuidString: entry.udid) != nil, !ArtifactStore.isStandardSimulator(entry.name),
                      !entry.owners.contains(where: { excluded($0, settings: settings) }) else { continue }
                guard let initial = inventory.first(where: { $0.udid == entry.udid }) else {
                    await forgetDeleted(entry, apply: apply, report: &report); continue
                }
                guard initial.name == entry.name else { continue }
                current = initial
                let orphanedBoot = initial.state == "Booted" ? try ownersMissing(entry) : false
                let switchedBoot = initial.state == "Booted" && !orphanedBoot ? await branchSwitched(entry) : false
                let mergedBoot = initial.state == "Booted" && !orphanedBoot && !switchedBoot ? try await allOwnersMerged(entry) : false
                let idleBoot = initial.state == "Booted" && !orphanedBoot && !switchedBoot && !mergedBoot
                    ? try await idleCandidate(entry, initial) : false
                guard initial.state == "Shutdown" || orphanedBoot || switchedBoot || mergedBoot || idleBoot else {
                    report.actions.append(action("booted-or-transitioning", "preserved")); continue
                }
                var leases: [ArtifactLease] = []
                defer { leases.forEach { $0.close() } }
                let paths = Set(entry.owners.map { store.projectLock($0.projectPath) }).sorted { $0.path < $1.path }
                for path in paths {
                    guard let lease = try ArtifactLease.tryAcquire(path) else { break }
                    leases.append(lease)
                }
                guard leases.count == paths.count,
                      let deviceLease = try ArtifactLease.tryAcquire(store.simulatorLock(entry.udid)) else {
                    report.actions.append(action("active-build-or-install", "preserved")); continue
                }
                defer { deviceLease.close() }
                guard let record = try store.read(ArtifactSimulator.self, at: store.simulatorURL(entry.udid)),
                      record.owners == entry.owners, record.name == entry.name,
                      let device = try await (apply ? deviceList() : inventory).first(where: { $0.udid == entry.udid }), device.name == record.name else { continue }
                current = device
                let liveBooted = device.state == "Booted" ? try !ownersMissing(record) : false
                let bootedSwitched = liveBooted ? await branchSwitched(record) : false
                var runs: [LiveRun] = []
                var stopOnly: String? = bootedSwitched ? "branch-switched" : nil
                if liveBooted, !bootedSwitched {
                    if let attached = try await bootedMergedRuns(record, device) {
                        runs = attached
                    } else if try await idleCandidate(record, device) {
                        stopOnly = "idle"
                        runs = activeRuns().filter { $0.destination == record.udid }
                    } else {
                        report.actions.append(action("booted-or-transitioning", "preserved")); continue
                    }
                }
                if let stopOnly {
                    guard apply else {
                        for run in runs {
                            report.actions.append(.init(target: run.id, reason: stopOnly, outcome: "would-stop", name: record.name))
                        }
                        report.actions.append(action(stopOnly, "would-stop")); continue
                    }
                    if let unstopped = await stopRuns(runs, reason: stopOnly, name: record.name, report: &report) {
                        report.actions.append(action("run-stop-unconfirmed: \(unstopped.id)", "preserved")); continue
                    }
                    await closeWindow(of: device, report: &report)
                    shutdownRequested = true
                    _ = try await simctl(["shutdown", device.udid])
                    guard let stopped = try await deviceList().first(where: { $0.udid == device.udid }),
                          stopped.state == "Shutdown", stopped.name == record.name else {
                        throw OrchardError.message("Targeted shutdown is not confirmed; not retrying")
                    }
                    current = stopped
                    report.actions.append(action(stopOnly, "stopped")); continue
                }
                guard let reason = try await simulatorReason(record, device: device) else {
                    report.actions.append(action(lastUse(record, device) == nil ? "unknown-last-use" : "recent-or-unmerged", "preserved")); continue
                }
                let booted = device.state == "Booted"
                guard device.state == "Shutdown" || (booted && ["missing-worktree", "merged-into-cached-origin-default"].contains(reason)) else {
                    report.actions.append(action("booted-or-transitioning", "preserved")); continue
                }
                let usagePaths = simulatorPaths(device)
                // A booted device's own system processes always have its data open,
                // so external use is judged after the targeted shutdown instead.
                if !booted {
                    let orphans = try await deviceProcesses(device)
                    if cachedUsage == nil { cachedUsage = try await externalUsage() }
                    guard cachedUsage?.contains(usagePaths, ignoring: Set(orphans)) == false else {
                        report.actions.append(action("external-use", "preserved")); continue
                    }
                }
                if apply {
                    if let unstopped = await stopRuns(runs, reason: reason, name: record.name, report: &report) {
                        report.actions.append(action("run-stop-unconfirmed: \(unstopped.id)", "preserved")); continue
                    }
                } else {
                    for run in runs {
                        report.actions.append(.init(target: run.id, reason: reason, outcome: "would-stop", name: record.name))
                    }
                }
                if apply {
                    let windowClosed = await closeWindow(of: device, report: &report)
                    if booted {
                        shutdownRequested = true
                        _ = try await simctl(["shutdown", device.udid])
                        guard let stopped = try await deviceList().first(where: { $0.udid == device.udid }),
                              stopped.state == "Shutdown", stopped.name == record.name else {
                            throw OrchardError.message("Targeted shutdown is not confirmed; not retrying")
                        }
                        current = stopped
                    }
                    guard let stopped = current, try await simulatorReason(record, device: stopped) == reason else {
                        report.actions.append(action("usage-changed", shutdownRequested ? "stopped-preserved" : "preserved")); continue
                    }
                    guard try await terminateDeviceProcesses(stopped) else {
                        report.actions.append(action("orphan-processes-survived", shutdownRequested ? "stopped-preserved" : "preserved")); continue
                    }
                    // Check usage and state again after subprocesses,
                    // immediately before the supported per-device delete.
                    guard try await !externalUsage().contains(usagePaths),
                          let stopped = try await deviceList().first(where: { $0.udid == device.udid }),
                          stopped.state == "Shutdown", stopped.name == record.name,
                          try await simulatorReason(record, device: stopped) == reason else {
                        report.actions.append(action("usage-changed", shutdownRequested ? "stopped-preserved" : "preserved")); continue
                    }
                    deletionRequested = true
                    _ = try await simctl(["delete", device.udid])
                    guard try await !deviceList().contains(where: { $0.udid == device.udid }) else {
                        throw OrchardError.message("Deletion is not confirmed; not retrying")
                    }
                    deletionConfirmed = true
                    // The kept record makes a later pass close the window as for a device deleted outside Orchard.
                    if windowClosed { try FileManager.default.removeItem(at: store.simulatorURL(record.udid)) }
                }
                report.actions.append(action(reason, apply ? "removed" : "would-remove"))
            } catch {
                if current != nil {
                    report.actions.append(action(String(describing: error),
                        deletionConfirmed ? "removed" : (deletionRequested || shutdownRequested ? "unconfirmed" : "preserved")))
                }
            }
        }
    }

    private func cleanSourcePackages(in sourcePackages: URL, owners: [ArtifactProject], settings: Settings, apply: Bool,
                                     report: inout CleanupReport) async throws {
        guard FileManager.default.fileExists(atPath: sourcePackages.path) else { return }
        func ordinary(_ url: URL) throws -> Bool {
            let value = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            return value.isDirectory == true && value.isSymbolicLink != true
        }
        guard try ordinary(sourcePackages) else { return }
        for repository in try FileManager.default.contentsOfDirectory(at: sourcePackages, includingPropertiesForKeys: nil) {
            guard try ordinary(repository) else { continue }
            let worktrees = repository.appendingPathComponent("worktrees")
            let hasWorktreeDirectory = try FileManager.default.fileExists(atPath: worktrees.path) && ordinary(worktrees)
            let checkouts = hasWorktreeDirectory ? try FileManager.default.contentsOfDirectory(at: worktrees, includingPropertiesForKeys: nil) : []
            for directory in checkouts {
                do {
                    guard try ordinary(directory) else { continue }
                    guard let receipt = try store.read(SourcePackageOwnership.self, at: directory.appendingPathComponent("owner.json")),
                          receipt.repositoryCacheID == repository.lastPathComponent,
                          ArtifactStore.key(receipt.owner.projectPath) == directory.lastPathComponent,
                          owners.contains(where: { $0.owner == receipt.owner }) else {
                        report.actions.append(.init(target: directory.path, reason: "package-ownership-unverified", outcome: "preserved")); continue
                    }
                    let owner = receipt.owner
                    guard !excluded(owner, settings: settings), try !worktreeExists(owner) else {
                        report.actions.append(.init(target: directory.path, reason: "live-or-excluded-worktree", outcome: "preserved")); continue
                    }
                    guard let projectLease = try ArtifactLease.tryAcquire(store.projectLock(owner.projectPath)) else {
                        report.actions.append(.init(target: directory.path, reason: "active-build", outcome: "preserved")); continue
                    }
                    defer { projectLease.close() }
                    guard let cacheLease = try ArtifactLease.tryAcquire(repository.appendingPathComponent("locks/\(directory.lastPathComponent).lock")) else {
                        report.actions.append(.init(target: directory.path, reason: "active-package-cache", outcome: "preserved")); continue
                    }
                    defer { cacheLease.close() }
                    let children = try FileManager.default.contentsOfDirectory(atPath: directory.path)
                    let packages = directory.appendingPathComponent("SourcePackages")
                    guard Set(children) == ["SourcePackages", "owner.json"], try ordinary(packages),
                          try await !externalUsage().contains([directory.path]), try await packagesAreUnmodified(in: directory) else {
                        report.actions.append(.init(target: directory.path, reason: "modified-or-in-use-packages", outcome: "preserved")); continue
                    }
                    // Also rejects local commits, edited/local dependencies and
                    // checkout revisions differing from the recorded lockfile.
                    try receipt.validateLayout(packages)
                    try await SourcePackageCache.validate(packages, resolved: receipt.resolved)
                    if apply {
                        guard try !worktreeExists(owner), try await !externalUsage().contains([directory.path]),
                              try await packagesAreUnmodified(in: directory) else { continue }
                        try receipt.validateLayout(packages)
                        try await SourcePackageCache.validate(packages, resolved: receipt.resolved)
                        try FileManager.default.removeItem(at: directory)
                    }
                    report.actions.append(.init(target: directory.path, reason: "missing-worktree-clean-packages", outcome: apply ? "removed" : "would-remove"))
                } catch {
                    report.actions.append(.init(target: directory.path, reason: "package-inspection-failed: \(error)", outcome: "preserved"))
                }
            }
            do {
                try cleanPackageTemplates(in: repository, apply: apply, report: &report)
            } catch {
                report.actions.append(.init(target: repository.path, reason: "package-inspection-failed: \(error)", outcome: "preserved"))
            }
        }
    }

    private func cleanPackageTemplates(in repository: URL, apply: Bool, report: inout CleanupReport) throws {
        let fileManager = FileManager.default
        func ordinary(_ url: URL) -> Bool {
            let value = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            return value?.isDirectory == true && value?.isSymbolicLink != true
        }
        func entries(_ url: URL) throws -> [String] {
            fileManager.fileExists(atPath: url.path) ? try fileManager.contentsOfDirectory(atPath: url.path) : []
        }
        let templates = repository.appendingPathComponent("templates")
        let worktrees = repository.appendingPathComponent("worktrees")
        let candidates = ordinary(templates)
            ? try entries(templates).filter { $0.count == 64 && ordinary(templates.appendingPathComponent($0)) }.sorted() : []
        let noWorktrees = try entries(worktrees).isEmpty
        guard !candidates.isEmpty || (apply && noWorktrees) else { return }
        guard let lease = try ArtifactLease.tryAcquire(repository.appendingPathComponent("templates.lock")) else {
            for name in candidates {
                report.actions.append(.init(target: templates.appendingPathComponent(name).path, reason: "active-package-cache", outcome: "preserved"))
            }
            return
        }
        defer { lease.close() }
        let cutoff = now().addingTimeInterval(-Self.templateRetention)
        for name in candidates {
            let template = templates.appendingPathComponent(name)
            // prepare and publish touch the template on every use, so its mtime is the last use.
            guard let modified = try template.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  modified < cutoff else { continue }
            if apply { try fileManager.removeItem(at: template) }
            report.actions.append(.init(target: template.path, reason: "stale-package-template", outcome: apply ? "removed" : "would-remove"))
        }
        guard apply, try entries(worktrees).isEmpty, try entries(templates).isEmpty else { return }
        let locks = repository.appendingPathComponent("locks")
        guard Set(try entries(repository)).isSubset(of: ["templates", "locks", "templates.lock", "worktrees"]),
              try entries(locks).allSatisfy({ $0.hasSuffix(".lock") }) else { return }
        // A build holds its project lock before it writes into worktrees/.
        var projectLeases: [ArtifactLease] = []
        defer { projectLeases.forEach { $0.close() } }
        for name in try entries(locks) {
            guard let projectLease = try ArtifactLease.tryAcquire(locks.appendingPathComponent(name)) else { return }
            projectLeases.append(projectLease)
        }
        try fileManager.removeItem(at: repository)
        report.actions.append(.init(target: repository.path, reason: "empty-package-repository", outcome: "removed"))
    }
}
