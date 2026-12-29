import Foundation
@testable import OrchardCore
import XCTest

final class ArtifactCleanupTests: XCTestCase, @unchecked Sendable {
    let clock = Date(timeIntervalSince1970: 2_000_000_000)

    struct Fixture {
        let root: URL
        let store: ArtifactStore
        let owner: ArtifactOwner
        let worker: ArtifactCleanup
        let commands: CleanupCommands
    }

    func fixture(existing: Bool = true, realGit: Bool = false,
                 closeWindow: @escaping @Sendable (String, String, String?, Bool) async throws -> Void = { _, _, _, _ in },
                 closeDeletedWindows: @escaping @Sendable (String) async throws -> Void = { _ in },
                 activeRuns: @escaping @Sendable () -> [ArtifactCleanup.LiveRun] = { [] },
                 stopRun: @escaping @Sendable (ArtifactCleanup.LiveRun) async -> Bool = { _ in true }) throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Orchard Cleanup Tests-\(UUID().uuidString)").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("external-codex/worktree")
        if existing {
            try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
            try Data("uncommitted source".utf8).write(to: path.appendingPathComponent("Source.swift"))
        }
        let owner = ArtifactOwner(projectPath: path.appendingPathComponent("App.xcodeproj").path,
                                  worktreePath: path.path, repositoryPath: root.appendingPathComponent("repo").path)
        let store = ArtifactStore(root: root.appendingPathComponent("state"))
        try store.write(ArtifactProject(owner: owner, lastUsedAt: 0), to: store.projectURL(owner.projectPath))
        let commands = CleanupCommands()
        let date = clock
        let worker = ArtifactCleanup(store: store, derivedData: root.appendingPathComponent("DerivedData"),
            devices: root.appendingPathComponent("Devices"),
            toolchain: AndroidToolchain(home: root, environment: [:]), now: { date },
            closeWindow: closeWindow, closeDeletedWindows: closeDeletedWindows,
            activeRuns: activeRuns, stopRun: stopRun, command: { tool, args in
                if realGit && tool == "/usr/bin/git" {
                    return try await ProcessRunner.run(executableURL: URL(fileURLWithPath: tool),
                        arguments: args, currentDirectoryURL: nil)
                }
                return try await commands.run(tool, args)
            })
        return Fixture(root: root, store: store, owner: owner, worker: worker, commands: commands)
    }

    func simulator(_ f: Fixture, name: String = "feature-example", state: String = "Shutdown",
                   age: TimeInterval = 0, owners: Set<ArtifactOwner>? = nil,
                   deviceType: String = "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro") async throws -> String {
        let id = UUID().uuidString
        let record = ArtifactSimulator(udid: id, name: name, owners: owners ?? [f.owner],
                                       lastUsedAt: clock.timeIntervalSince1970 - age)
        try f.store.write(record, to: f.store.simulatorURL(id))
        await f.commands.add(id, name: name, state: state, date: Date(timeIntervalSince1970: record.lastUsedAt), deviceType: deviceType)
        return id
    }

    func cache(_ f: Fixture, name: String = "App-hash", age: TimeInterval = 0,
               workspace: String? = nil) throws -> URL {
        let path = f.worker.derivedData.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
        let data = try PropertyListSerialization.data(fromPropertyList: ["WorkspacePath": workspace ?? f.owner.projectPath], format: .xml, options: 0)
        try data.write(to: path.appendingPathComponent("info.plist"))
        try Data("build product".utf8).write(to: path.appendingPathComponent("cached-object"))
        try FileManager.default.setAttributes([.modificationDate: clock.addingTimeInterval(-age)], ofItemAtPath: path.path)
        return path
    }

    func testManagedDerivedDataBeyondTheLimitIsRemovedOldestFirst() async throws {
        let f = try fixture()
        var directories: [URL] = []
        for index in 0...ManagedDerivedData.limit {
            let project = f.owner.worktreePath + "/App\(index).xcodeproj"
            let owner = ArtifactOwner(projectPath: project, worktreePath: f.owner.worktreePath, repositoryPath: f.owner.repositoryPath)
            try f.store.write(ArtifactProject(owner: owner, lastUsedAt: 0), to: f.store.projectURL(project))
            let directory = try cache(f, name: ManagedDerivedData.name(forProjectPath: project), age: 7200 + Double(index))
            // xcodebuild does not always write it, and ownership must not depend on it.
            try FileManager.default.removeItem(at: directory.appendingPathComponent("info.plist"))
            try FileManager.default.setAttributes([.modificationDate: clock.addingTimeInterval(-7200 - Double(index))], ofItemAtPath: directory.path)
            directories.append(directory)
        }
        let standard = try cache(f, age: 86400)

        let report = await f.worker.run(apply: true, discover: false)

        XCTAssertNil(report.error)
        XCTAssertEqual(directories.map { FileManager.default.fileExists(atPath: $0.path) },
                       Array(repeating: true, count: ManagedDerivedData.limit) + [false])
        XCTAssertTrue(FileManager.default.fileExists(atPath: standard.path))
        XCTAssertEqual(report.actions.filter { $0.outcome == "removed" }.map(\.reason), ["over-limit"])
    }

    func testBootedOrphanIsWindowClosedStoppedAndRemovedWhenWorktreeIsMissing() async throws {
        let closed = ClosedWindows()
        let f = try fixture(existing: false, closeWindow: { name, runtime, _, unique in await closed.add("\(name)|\(runtime)|\(unique)") })
        let id = try await simulator(f, state: "Booted")
        let dd = try cache(f)
        let report = await f.worker.run(apply: true, discover: false)
        XCTAssertNil(report.error)
        let calls = await f.commands.verbs
        XCTAssertEqual(calls.filter { ["shutdown", "delete"].contains($0) }, ["shutdown", "delete"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: dd.path))
        XCTAssertTrue(report.actions.contains { $0.target == id && $0.reason == "missing-worktree" && $0.outcome == "removed" })
        let windows = await closed.items
        XCTAssertEqual(windows, ["feature-example|\(CleanupCommands.runtime)|true"])
    }

    func testBootedOrphanPreviewDoesNotStopAndReportsShutdown() async throws {
        let f = try fixture(existing: false)
        let id = try await simulator(f, state: "Booted")
        let report = await f.worker.run(apply: false, discover: false)
        let calls = await f.commands.verbs
        XCTAssertFalse(calls.contains { ["shutdown", "delete"].contains($0) })
        XCTAssertTrue(report.actions.contains { $0.target == id && $0.outcome == "would-remove" && $0.requiresShutdown == true })
    }

    func testBootedDeviceOfExistingWorktreeIsPreservedEvenWhenOld() async throws {
        let f = try fixture()
        let id = try await simulator(f, state: "Booted", age: ArtifactCleanup.retention)
        await f.commands.setDates(id, used: nil, booted: nil)
        let report = await f.worker.run(apply: true, discover: false)
        let calls = await f.commands.verbs
        XCTAssertFalse(calls.contains { ["shutdown", "delete"].contains($0) })
        XCTAssertTrue(report.actions.contains { $0.target == id && $0.reason == "booted-or-transitioning" && $0.outcome == "preserved" })
    }

    func testIdleBootedDeviceOfMergedWorktreeIsStoppedAndRemoved() async throws {
        let closed = ClosedWindows()
        let f = try fixture(closeWindow: { name, _, _, _ in await closed.add(name) })
        let id = try await simulator(f, state: "Booted", age: ArtifactCleanup.bootedMergedGrace + 60)
        await f.commands.setMerge("feature", worktree: f.owner.worktreePath)
        let preview = await f.worker.run(apply: false, discover: false)
        XCTAssertTrue(preview.actions.contains { $0.target == id && $0.reason == "merged-into-cached-origin-default" && $0.outcome == "would-remove" })
        var calls = await f.commands.verbs
        XCTAssertFalse(calls.contains("shutdown"))

        let report = await f.worker.run(apply: true, discover: false)
        XCTAssertNil(report.error)
        XCTAssertTrue(report.actions.contains { $0.target == id && $0.reason == "merged-into-cached-origin-default" && $0.outcome == "removed" })
        calls = await f.commands.verbs
        XCTAssertEqual(calls.filter { ["shutdown", "delete"].contains($0) }, ["shutdown", "delete"])
        let windows = await closed.items
        XCTAssertEqual(windows, ["feature-example"])
    }

    func testBootedDeviceOfMergedWorktreeIsPreservedWhenRecentOrAttachedOrUnmerged() async throws {
        let idle = ArtifactCleanup.bootedMergedGrace + 60
        let cases: [(mode: String, age: TimeInterval, attached: Bool, foreignRun: Bool)] = [
            ("feature", ArtifactCleanup.bootedMergedGrace - 60, false, false),
            ("feature", ArtifactCleanup.bootedMergedGrace - 60, true, false),
            ("fresh", idle, true, false),
            ("feature", idle, true, true),
            ("dirty", idle, false, false),
            ("dirty", idle, true, false),
            ("unmerged", idle, false, false),
            ("unmerged", idle, true, false),
        ]
        for (mode, age, attached, foreignRun) in cases {
            let runs = AttachedRuns()
            let f = try fixture(activeRuns: { runs.items }, stopRun: { _ in runs.stopped = true; return true })
            let id = try await simulator(f, state: "Booted", age: age)
            if attached {
                runs.items = [.init(id: "run", pid: 4242, destination: id,
                                    projectFilePath: foreignRun ? "/elsewhere/App.xcodeproj" : f.owner.projectPath)]
            }
            await f.commands.setMerge(mode, worktree: f.owner.worktreePath)
            let report = await f.worker.run(apply: true, discover: false)
            let calls = await f.commands.verbs
            let label = "\(mode) \(age) attached=\(attached) foreign=\(foreignRun)"
            XCTAssertFalse(runs.stopped, label)
            XCTAssertFalse(calls.contains { ["shutdown", "delete"].contains($0) }, label)
            XCTAssertTrue(report.actions.contains { $0.target == id && $0.reason == "booted-or-transitioning" && $0.outcome == "preserved" }, label)
        }
    }

    func testAttachedRunOfMergedBranchIsStoppedBeforeItsDeviceIsRemoved() async throws {
        let closed = ClosedWindows()
        let runs = AttachedRuns()
        let f = try fixture(closeWindow: { name, _, _, _ in await closed.add(name) },
                            activeRuns: { runs.items },
                            stopRun: { _ in
                                await runs.commands?.note("stop")
                                await runs.commands?.removeProcesses(["4242", "4243"])
                                return true
                            })
        runs.commands = f.commands
        let id = try await simulator(f, state: "Booted", age: ArtifactCleanup.bootedMergedGrace + 60)
        runs.items = [.init(id: "run", pid: 4242, destination: id, projectFilePath: f.owner.projectPath)]
        await f.commands.setMerge("feature", worktree: f.owner.worktreePath)
        await f.commands.addProcess("4242", path: f.owner.worktreePath)
        await f.commands.addProcess("4243", path: f.owner.worktreePath)

        let preview = await f.worker.run(apply: false, discover: false)
        XCTAssertTrue(preview.actions.contains { $0.target == "run" && $0.outcome == "would-stop" })
        XCTAssertTrue(preview.actions.contains { $0.target == id && $0.reason == "merged-into-cached-origin-default" && $0.outcome == "would-remove" })
        var calls = await f.commands.verbs
        XCTAssertFalse(calls.contains { ["stop", "shutdown", "delete"].contains($0) })

        let report = await f.worker.run(apply: true, discover: false)
        XCTAssertNil(report.error)
        XCTAssertTrue(report.actions.contains { $0.target == "run" && $0.outcome == "stopped" })
        XCTAssertTrue(report.actions.contains { $0.target == id && $0.reason == "merged-into-cached-origin-default" && $0.outcome == "removed" })
        calls = await f.commands.verbs
        XCTAssertEqual(calls.filter { ["stop", "shutdown", "delete"].contains($0) }, ["stop", "shutdown", "delete"])
        let windows = await closed.items
        XCTAssertEqual(windows, ["feature-example"])
    }

    func testAttachedRunOfSquashMergedBranchIsStoppedBeforeItsDeviceIsRemoved() async throws {
        let runs = AttachedRuns()
        let f = try fixture(activeRuns: { runs.items }, stopRun: { _ in runs.stopped = true; return true })
        let id = try await simulator(f, state: "Booted", age: ArtifactCleanup.bootedMergedGrace + 60)
        runs.items = [.init(id: "run", pid: 4242, destination: id, projectFilePath: f.owner.projectPath)]
        await f.commands.setMerge("squashed", worktree: f.owner.worktreePath)

        let report = await f.worker.run(apply: true, discover: false)
        XCTAssertNil(report.error)
        XCTAssertTrue(runs.stopped)
        XCTAssertTrue(report.actions.contains { $0.target == id && $0.reason == "merged-into-cached-origin-default" && $0.outcome == "removed" })
    }

    func testContentMergedRecognizesSquashMergesButNotLaterWork() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Orchard Squash-\(UUID().uuidString)").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        @Sendable func git(_ args: [String]) async throws -> String {
            try await ProcessRunner.run(executableURL: URL(fileURLWithPath: "/usr/bin/git"),
                arguments: ["-C", root.path, "-c", "user.name=Orchard", "-c", "user.email=orchard@example.com",
                            "-c", "commit.gpgsign=false"] + args, currentDirectoryURL: nil)
        }
        func commit(_ file: String, _ text: String, _ message: String) async throws -> String {
            try Data(text.utf8).write(to: root.appendingPathComponent(file))
            _ = try await git(["add", file])
            _ = try await git(["commit", "-q", "-m", message])
            return try await git(["rev-parse", "HEAD"])
        }
        _ = try await git(["init", "-q", "-b", "main"])
        _ = try await commit("a.txt", "one\n", "base")
        _ = try await git(["checkout", "-q", "-b", "feature"])
        _ = try await commit("a.txt", "two\n", "change")
        let head = try await commit("b.txt", "new\n", "add")
        _ = try await git(["checkout", "-q", "main"])
        var merged = await ArtifactCleanup.contentMerged(head: head, base: "main", git: git)
        XCTAssertFalse(merged)

        _ = try await git(["merge", "-q", "--squash", "feature"])
        _ = try await git(["commit", "-q", "-m", "squash"])
        _ = try await commit("a.txt", "three\n", "rewrite after the merge")
        merged = await ArtifactCleanup.contentMerged(head: head, base: "main", git: git)
        XCTAssertTrue(merged)

        _ = try await git(["checkout", "-q", "feature"])
        let extra = try await commit("b.txt", "more\n", "after squash")
        merged = await ArtifactCleanup.contentMerged(head: extra, base: "main", git: git)
        XCTAssertFalse(merged)
    }

    func testDeviceIsKeptWhenItsAttachedRunDoesNotStop() async throws {
        let runs = AttachedRuns()
        let f = try fixture(activeRuns: { runs.items }, stopRun: { _ in
            await runs.commands?.note("stop")
            return false
        })
        runs.commands = f.commands
        let id = try await simulator(f, state: "Booted", age: ArtifactCleanup.bootedMergedGrace + 60)
        runs.items = [.init(id: "run", pid: 4242, destination: id, projectFilePath: f.owner.projectPath)]
        await f.commands.setMerge("feature", worktree: f.owner.worktreePath)

        let report = await f.worker.run(apply: true, discover: false)
        let calls = await f.commands.verbs
        XCTAssertEqual(calls.filter { ["stop", "shutdown", "delete"].contains($0) }, ["stop"])
        XCTAssertTrue(report.actions.contains { $0.target == id && $0.reason == "run-stop-unconfirmed: run" && $0.outcome == "preserved" })
    }

    func testMergedWorktreeOpenInAnotherProcessDoesNotKeepItsDevice() async throws {
        for state in ["Booted", "Shutdown"] {
            let runs = AttachedRuns()
            let f = try fixture(activeRuns: { runs.items })
            let id = try await simulator(f, state: state, age: ArtifactCleanup.bootedMergedGrace + 60)
            if state == "Booted" {
                runs.items = [.init(id: "run", pid: 4242, destination: id, projectFilePath: f.owner.projectPath)]
            }
            await f.commands.setMerge("feature", worktree: f.owner.worktreePath)
            await f.commands.addProcess("777", path: f.owner.worktreePath)

            let report = await f.worker.run(apply: true, discover: false)
            XCTAssertTrue(report.actions.contains { $0.target == id && $0.reason == "merged-into-cached-origin-default" && $0.outcome == "removed" }, state)
        }
    }

    func testMergedDeviceWithItsDataOpenElsewhereIsKept() async throws {
        let f = try fixture()
        let id = try await simulator(f, age: ArtifactCleanup.bootedMergedGrace + 60)
        await f.commands.setMerge("feature", worktree: f.owner.worktreePath)
        await f.commands.setOpenPath(f.worker.devices.appendingPathComponent(id).appendingPathComponent("data").path)

        let report = await f.worker.run(apply: true, discover: false)
        let calls = await f.commands.verbs
        XCTAssertFalse(calls.contains("delete"))
        XCTAssertTrue(report.actions.contains { $0.target == id && $0.reason == "external-use" && $0.outcome == "preserved" })
    }

    func testBootedDeviceOfFolderReusedForAnotherBranchIsOnlyStopped() async throws {
        let closed = ClosedWindows()
        let f = try fixture(closeWindow: { name, _, _, _ in await closed.add(name) })
        let id = try await simulator(f, state: "Booted")
        await f.commands.setMerge("renamed-branch", worktree: f.owner.worktreePath)
        let preview = await f.worker.run(apply: false, discover: false)
        XCTAssertTrue(preview.actions.contains { $0.target == id && $0.reason == "branch-switched" && $0.outcome == "would-stop" })
        var calls = await f.commands.verbs
        XCTAssertFalse(calls.contains("shutdown"))

        let report = await f.worker.run(apply: true, discover: false)
        XCTAssertNil(report.error)
        XCTAssertTrue(report.actions.contains { $0.target == id && $0.reason == "branch-switched" && $0.outcome == "stopped" })
        calls = await f.commands.verbs
        XCTAssertTrue(calls.contains("shutdown"))
        XCTAssertFalse(calls.contains("delete"))
        let windows = await closed.items
        XCTAssertEqual(windows, ["feature-example"])
    }

    func testUntouchedBootedDeviceIsOnlyStopped() async throws {
        let closed = ClosedWindows()
        let f = try fixture(closeWindow: { name, _, _, _ in await closed.add(name) })
        let id = try await simulator(f, state: "Booted", age: ArtifactCleanup.bootedIdleGrace + 60)
        await f.commands.setInputLog("")
        let preview = await f.worker.run(apply: false, discover: false)
        XCTAssertTrue(preview.actions.contains { $0.target == id && $0.reason == "idle" && $0.outcome == "would-stop" })
        var calls = await f.commands.verbs
        XCTAssertFalse(calls.contains("shutdown"))

        let report = await f.worker.run(apply: true, discover: false)
        XCTAssertNil(report.error)
        XCTAssertTrue(report.actions.contains { $0.target == id && $0.reason == "idle" && $0.outcome == "stopped" })
        calls = await f.commands.verbs
        XCTAssertTrue(calls.contains("shutdown"))
        XCTAssertFalse(calls.contains("delete"))
        let windows = await closed.items
        XCTAssertEqual(windows, ["feature-example"])
    }

    func testUntouchedBootedDeviceStopsItsAttachedRunFirst() async throws {
        let runs = AttachedRuns()
        let f = try fixture(activeRuns: { runs.items }, stopRun: { _ in
            runs.stopped = true
            await runs.commands?.note("stop")
            return true
        })
        runs.commands = f.commands
        let id = try await simulator(f, state: "Booted", age: ArtifactCleanup.bootedIdleGrace + 60)
        runs.items = [.init(id: "run", pid: 4242, destination: id, projectFilePath: f.owner.projectPath)]
        await f.commands.addProcess("555", path: f.worker.devices
            .appendingPathComponent("\(id)/data/Containers/Bundle/Application/A/App.app/App").path)
        await f.commands.setInputLog("")

        let report = await f.worker.run(apply: true, discover: false)
        let calls = await f.commands.verbs
        XCTAssertEqual(calls.filter { ["stop", "shutdown", "delete"].contains($0) }, ["stop", "shutdown"])
        XCTAssertTrue(report.actions.contains { $0.target == "run" && $0.reason == "idle" && $0.outcome == "stopped" })
        XCTAssertTrue(report.actions.contains { $0.target == id && $0.reason == "idle" && $0.outcome == "stopped" })
    }

    func testRecentlyUsedBootedDeviceIsNotStoppedAsIdle() async throws {
        for usage in ["input", "unreadable-log", "orchard"] {
            let f = try fixture()
            let age = usage == "orchard" ? ArtifactCleanup.bootedIdleGrace - 60 : ArtifactCleanup.bootedIdleGrace + 60
            let id = try await simulator(f, state: "Booted", age: age)
            if usage == "unreadable-log" { await f.commands.setInputLog(nil) }
            if usage == "orchard" { await f.commands.setInputLog("") }

            let report = await f.worker.run(apply: true, discover: false)
            let calls = await f.commands.verbs
            XCTAssertFalse(calls.contains("shutdown"), usage)
            XCTAssertTrue(report.actions.contains { $0.target == id && $0.reason == "booted-or-transitioning" && $0.outcome == "preserved" }, usage)
        }
    }

    func testRecentlyUsedMergedDeviceIsNotStoppedAsIdle() async throws {
        let f = try fixture()
        _ = try await simulator(f, state: "Booted", age: ArtifactCleanup.bootedMergedGrace - 60)
        await f.commands.setMerge("feature", worktree: f.owner.worktreePath)
        await f.commands.setInputLog("")
        _ = await f.worker.run(apply: true, discover: false)
        _ = await f.worker.run(apply: true, discover: false)
        let calls = await f.commands.verbs
        XCTAssertFalse(calls.contains { ["shutdown", "delete"].contains($0) })
    }

    func testOrphanProcessOfSymlinkedDeviceSetIsKilledBeforeDelete() async throws {
        let f = try fixture()
        let real = f.root.appendingPathComponent("External/SimulatorDevices")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: f.worker.devices, withDestinationURL: real)
        let id = try await simulator(f, age: 3 * 86400)
        await f.commands.addProcess("4242", path: real.appendingPathComponent("\(id)/data/Containers/Bundle/Application/X/App.app/App").path)
        let report = await f.worker.run(apply: true, discover: false, scope: .simulators)
        let calls = await f.commands.verbs
        XCTAssertLessThan(try XCTUnwrap(calls.firstIndex(of: "kill")), try XCTUnwrap(calls.firstIndex(of: "delete")))
        XCTAssertTrue(report.actions.contains { $0.target == id && $0.outcome == "removed" })
    }

    func testRecentShutdownDeviceOfFolderReusedForAnotherBranchIsRemoved() async throws {
        let f = try fixture()
        let id = try await simulator(f)
        await f.commands.setOpenPath(f.owner.worktreePath + "/Source.swift")
        await f.commands.setMerge("renamed-branch", worktree: f.owner.worktreePath)
        let report = await f.worker.run(apply: true, discover: false)
        XCTAssertTrue(report.actions.contains { $0.target == id && $0.reason == "branch-switched" && $0.outcome == "removed" })
    }

    func testBootedDeviceOfSameBranchOrDetachedHeadKeepsRunning() async throws {
        for mode in ["feature", "detached"] {
            let f = try fixture()
            let id = try await simulator(f, state: "Booted")
            await f.commands.setMerge(mode, worktree: f.owner.worktreePath)
            let report = await f.worker.run(apply: true, discover: false)
            let calls = await f.commands.verbs
            XCTAssertFalse(calls.contains("shutdown"), mode)
            XCTAssertTrue(report.actions.contains { $0.target == id && $0.reason == "booted-or-transitioning" }, mode)
        }
    }

    func testSameNamedDevicesCloseSharedTitleWindowsWithTheLastRemoval() async throws {
        let closed = ClosedWindows()
        let f = try fixture(existing: false, closeWindow: { _, _, type, unique in
            await closed.add("\(type?.components(separatedBy: ".").last ?? "")|\(unique)")
        })
        for type in ["iPhone-17-Pro", "iPhone-Duo", "iPad-Pro-11-inch-M5-12GB"] {
            _ = try await simulator(f, deviceType: "com.apple.CoreSimulator.SimDeviceType." + type)
        }
        let report = await f.worker.run(apply: true, discover: false)
        XCTAssertEqual(report.actions.filter { $0.outcome == "removed" }.count, 3)
        let windows = await closed.items
        XCTAssertEqual(windows.filter { $0.hasPrefix("iPad") }, ["iPad-Pro-11-inch-M5-12GB|true"])
        XCTAssertEqual(windows.filter { $0.hasPrefix("iPhone") }.map { $0.hasSuffix("|true") }, [false, true])
    }

    func testWindowCloseFailureDoesNotPreventRemovalAndIsRetriedNextPass() async throws {
        let closed = ClosedWindows()
        let f = try fixture(existing: false,
                            closeWindow: { _, _, _, _ in throw OrchardError.message("Window close requires Accessibility permission") },
                            closeDeletedWindows: { await closed.add($0) })
        let id = try await simulator(f)
        let report = await f.worker.run(apply: true, discover: false)
        XCTAssertTrue(report.actions.contains { $0.target == id && $0.outcome == "removed" })
        XCTAssertTrue(report.actions.contains { $0.target == id && $0.reason.hasPrefix("window-left-open") })
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.store.simulatorURL(id).path))

        let retry = await f.worker.run(apply: true, discover: false)
        XCTAssertTrue(retry.actions.contains { $0.target == id && $0.outcome == "forgotten" })
        let windows = await closed.items
        XCTAssertEqual(windows, ["feature-example"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.store.simulatorURL(id).path))
    }

    func deletedRecord(_ f: Fixture, name: String = "feature-example") throws -> String {
        let id = UUID().uuidString
        try f.store.write(ArtifactSimulator(udid: id, name: name, owners: [f.owner], lastUsedAt: clock.timeIntervalSince1970),
                          to: f.store.simulatorURL(id))
        return id
    }

    func testDeviceDeletedOutsideOrchardHasWindowsClosedAndRecordForgotten() async throws {
        let closed = ClosedWindows()
        let f = try fixture(closeDeletedWindows: { await closed.add($0) })
        let id = try deletedRecord(f)
        let preview = await f.worker.run(apply: false, discover: false)
        XCTAssertTrue(preview.actions.contains { $0.target == id && $0.outcome == "would-forget" })
        var windows = await closed.items
        XCTAssertEqual(windows, [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.store.simulatorURL(id).path))

        let report = await f.worker.run(apply: true, discover: false)
        XCTAssertTrue(report.actions.contains { $0.target == id && $0.reason == "deleted-outside-orchard" && $0.outcome == "forgotten" })
        windows = await closed.items
        XCTAssertEqual(windows, ["feature-example"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.store.simulatorURL(id).path))
    }

    func testDeletedDeviceWindowsStayWhileSameNamedDeviceExists() async throws {
        let closed = ClosedWindows()
        let f = try fixture(closeDeletedWindows: { await closed.add($0) })
        _ = try await simulator(f, state: "Booted")
        let id = try deletedRecord(f)
        let report = await f.worker.run(apply: true, discover: false)
        XCTAssertTrue(report.actions.contains { $0.target == id && $0.outcome == "forgotten" })
        let windows = await closed.items
        XCTAssertEqual(windows, [])
    }

    func testDeletedDeviceRecordIsKeptWhenWindowCloseFails() async throws {
        let f = try fixture(closeDeletedWindows: { _ in throw OrchardError.message("Window close requires Accessibility permission") })
        let id = try deletedRecord(f)
        let report = await f.worker.run(apply: true, discover: false)
        XCTAssertTrue(report.actions.contains { $0.target == id && $0.reason.hasPrefix("window-left-open") })
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.store.simulatorURL(id).path))
    }

    func testDeviceUseReceiptKeepsShutdownDeviceRecent() async throws {
        let f = try fixture()
        let id = try await simulator(f, age: ArtifactCleanup.simulatorRetention + 60)
        await f.commands.setDates(id, used: nil, booted: nil)
        let lease = try XCTUnwrap(ArtifactLease.tryAcquire(f.store.simulatorLock(id), shared: true))
        let activity = try DeviceActivity(store: f.store, device: id, lease: lease, now: { self.clock })
        activity.finish(scheduleCleanup: false)
        let report = await f.worker.run(apply: true, discover: false)
        let calls = await f.commands.verbs
        XCTAssertFalse(calls.contains("delete"))
        XCTAssertTrue(report.actions.contains { $0.target == id && $0.outcome == "preserved" })
    }

    func testExistingWorktreeSevenDayBoundaryAndSourceArePreserved() async throws {
        let f = try fixture()
        let expired = try cache(f, name: "App-expired", age: ArtifactCleanup.retention)
        let recent = try cache(f, name: "App-recent", age: ArtifactCleanup.retention - 1)
        let id = try await simulator(f, age: ArtifactCleanup.retention)
        let report = await f.worker.run(apply: true, discover: false)
        XCTAssertNil(report.error)
        XCTAssertFalse(FileManager.default.fileExists(atPath: expired.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: recent.path))
        XCTAssertTrue(report.actions.contains { $0.target == id && $0.outcome == "removed" })
        XCTAssertEqual(try String(contentsOfFile: f.owner.worktreePath + "/Source.swift", encoding: .utf8), "uncommitted source")
    }

    func testRecentSimulatorActivityOverridesOldRecordAndLatestBuildLogWins() async throws {
        let f = try fixture()
        let id = try await simulator(f, age: 8 * 86400)
        await f.commands.add(id, name: "feature-example", state: "Booted", date: clock)
        let dd = try cache(f, age: 8 * 86400)
        let logs = dd.appendingPathComponent("Logs/Build")
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.modificationDate: clock], ofItemAtPath: logs.path)
        try FileManager.default.setAttributes([.modificationDate: clock.addingTimeInterval(-8 * 86400)], ofItemAtPath: dd.path)
        let report = await f.worker.run(apply: true, discover: false)
        XCTAssertTrue(report.actions.allSatisfy { $0.outcome == "preserved" })
        XCTAssertTrue(FileManager.default.fileExists(atPath: dd.path))
    }

    func testStandardBaseRenamedAndUnregisteredDevicesRemain() async throws {
        let f = try fixture(existing: false)
        for name in ["iPhone 18 Pro", "iPad Pro", "base", "Orchard Base private"] {
            _ = try await simulator(f, name: name)
        }
        let renamed = try await simulator(f)
        await f.commands.add(renamed, name: "my custom device", state: "Booted", date: clock)
        await f.commands.add(UUID().uuidString, name: "unknown-branch", state: "Booted", date: clock)
        let report = await f.worker.run(apply: true, discover: false)
        XCTAssertTrue(report.actions.allSatisfy { $0.outcome == "preserved" })
        let calls = await f.commands.verbs
        XCTAssertFalse(calls.contains("shutdown"))
        XCTAssertFalse(calls.contains("delete"))
    }

    func testActiveBuildLeaseProtectsBothArtifacts() async throws {
        let f = try fixture(existing: false)
        let dd = try cache(f)
        _ = try await simulator(f)
        let lease = try XCTUnwrap(ArtifactLease.tryAcquire(f.store.projectLock(f.owner.projectPath), shared: true))
        defer { lease.close() }
        let report = await f.worker.run(apply: true, discover: false)
        XCTAssertEqual(report.actions.count, 2)
        XCTAssertTrue(report.actions.allSatisfy { $0.outcome == "preserved" })
        XCTAssertTrue(FileManager.default.fileExists(atPath: dd.path))
        let calls = await f.commands.verbs
        XCTAssertFalse(calls.contains("shutdown"))
    }

    func testSimulatorLeaseProtectsPreparationAndBootRacePreventsDeletion() async throws {
        let f = try fixture(existing: false)
        let id = try await simulator(f)
        let lease = try XCTUnwrap(ArtifactLease.tryAcquire(f.store.simulatorLock(id), shared: true))
        let locked = await f.worker.run(apply: true, discover: false)
        XCTAssertTrue(locked.actions.contains { $0.reason == "active-build-or-install" })
        lease.close()
        await f.commands.bootDuringInspection(id)
        let raced = await f.worker.run(apply: true, discover: false)
        XCTAssertTrue(raced.actions.contains { $0.outcome == "preserved" })
        let calls = await f.commands.verbs
        XCTAssertFalse(calls.contains("shutdown"))
        XCTAssertFalse(calls.contains("delete"))
    }

    func testAnyExistingOwnerPreservesRecentSharedSimulator() async throws {
        let f = try fixture(existing: false)
        let path = f.root.appendingPathComponent("second-owner")
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
        let alive = ArtifactOwner(projectPath: path.appendingPathComponent("App.xcodeproj").path,
                                  worktreePath: path.path, repositoryPath: f.owner.repositoryPath)
        _ = try await simulator(f, owners: [f.owner, alive])
        let report = await f.worker.run(apply: true, discover: false)
        XCTAssertTrue(report.actions.allSatisfy { $0.outcome == "preserved" })
    }

    func testUnknownExternalDataSymlinksAndExcludedProjectRemain() async throws {
        let f = try fixture(existing: false)
        let unknown = try cache(f, name: "App-unknown", workspace: f.owner.worktreePath + "-other/App.xcodeproj")
        let dd = try cache(f)
        try f.store.write(ArtifactCleanup.Settings(excludedPaths: [f.owner.worktreePath]), to: f.store.root.appendingPathComponent("settings.json"))
        let link = f.worker.derivedData.appendingPathComponent("App-link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: dd)
        _ = try await simulator(f)
        let report = await f.worker.run(apply: true, discover: false)
        XCTAssertTrue(report.actions.allSatisfy { $0.outcome == "preserved" })
        XCTAssertTrue(FileManager.default.fileExists(atPath: unknown.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: dd.path))
    }

    func testModifiedPackagesAndExternalBuildsRemain() async throws {
        for external in [false, true] {
            let f = try fixture(existing: false)
            let dd = try cache(f)
            try FileManager.default.createDirectory(at: dd.appendingPathComponent("SourcePackages/checkouts/package"), withIntermediateDirectories: true)
            await f.commands.setBusy(external: external)
            let report = await f.worker.run(apply: true, discover: false)
            XCTAssertTrue(report.actions.contains { $0.reason == (external ? "external-build" : "modified-packages") })
            XCTAssertTrue(FileManager.default.fileExists(atPath: dd.path))
        }
    }

    private func packageCheckout(in cache: URL) async throws -> URL {
        let checkout = cache.appendingPathComponent("SourcePackages/checkouts/package")
        try FileManager.default.createDirectory(at: checkout.appendingPathComponent(".swiftpm/xcode"),
                                                withIntermediateDirectories: true)
        try Data(".swiftpm/\n".utf8).write(to: checkout.appendingPathComponent(".gitignore"))
        try Data("original source".utf8).write(to: checkout.appendingPathComponent("Source.swift"))
        for arguments in [["init", "-q"], ["add", "."],
                          ["-c", "user.name=Test", "-c", "user.email=test@example.invalid",
                           "-c", "commit.gpgSign=false", "-c", "core.hooksPath=/dev/null", "commit", "-qm", "initial"]] {
            _ = try await ProcessRunner.run(executableURL: URL(fileURLWithPath: "/usr/bin/git"),
                arguments: arguments, currentDirectoryURL: checkout)
        }
        return checkout
    }

    func testEmptyIgnoredPackageDirectoriesDoNotPreventCleanup() async throws {
        let f = try fixture(existing: false, realGit: true)
        let dd = try cache(f)
        _ = try await packageCheckout(in: dd)

        let preview = await f.worker.run(apply: false, discover: false)
        XCTAssertNil(preview.error)
        XCTAssertEqual(preview.actions.count, 1)
        XCTAssertEqual(preview.actions.first?.outcome, "would-remove")
        XCTAssertTrue(FileManager.default.fileExists(atPath: dd.path))

        let applied = await f.worker.run(apply: true, discover: false)
        XCTAssertNil(applied.error)
        XCTAssertEqual(applied.actions.count, 1)
        XCTAssertEqual(applied.actions.first?.outcome, "removed")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dd.path))
    }

    func testPackageFilesAndIgnoredSymlinksRemainProtected() async throws {
        for path in ["Source.swift", "untracked file.txt", ".swiftpm/xcode/notes.txt", ".swiftpm/xcode/link"] {
            let f = try fixture(existing: false, realGit: true)
            let dd = try cache(f)
            let checkout = try await packageCheckout(in: dd)
            let modified = checkout.appendingPathComponent(path)
            if path.hasSuffix("/link") {
                try FileManager.default.createSymbolicLink(atPath: modified.path, withDestinationPath: "missing-target")
            } else {
                try Data("local change".utf8).write(to: modified)
            }

            let report = await f.worker.run(apply: true, discover: false)
            XCTAssertNil(report.error, path)
            XCTAssertEqual(report.actions.count, 1, path)
            XCTAssertEqual(report.actions.first?.reason, "modified-packages", path)
            XCTAssertEqual(report.actions.first?.outcome, "preserved", path)
            XCTAssertTrue(FileManager.default.fileExists(atPath: dd.path), path)
            if path.hasSuffix("/link") {
                XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: modified.path), "missing-target")
            } else {
                XCTAssertEqual(try String(contentsOf: modified, encoding: .utf8), "local change", path)
            }
        }
    }

    func testDryRunNeverStopsOrRemovesAndWorkerLockCoalesces() async throws {
        let f = try fixture(existing: false)
        let dd = try cache(f)
        _ = try await simulator(f)
        let report = await f.worker.run(apply: false, discover: false)
        XCTAssertEqual(report.actions.count, 2)
        XCTAssertTrue(report.actions.allSatisfy { $0.outcome == "would-remove" })
        XCTAssertTrue(FileManager.default.fileExists(atPath: dd.path))
        let calls = await f.commands.verbs
        XCTAssertFalse(calls.contains("shutdown"))
        let lease = try XCTUnwrap(ArtifactLease.tryAcquire(f.store.root.appendingPathComponent("cleanup.lock")))
        defer { lease.close() }
        let overlapping = await f.worker.run(apply: true, discover: false)
        XCTAssertTrue(overlapping.alreadyRunning)
    }

    func testExternalBuildStartingDuringPackageInspectionPreventsRemoval() async throws {
        let f = try fixture(existing: false)
        let dd = try cache(f)
        try FileManager.default.createDirectory(at: dd.appendingPathComponent("SourcePackages/checkouts/package"), withIntermediateDirectories: true)
        await f.commands.startBuildDuringPackageCheck()
        let report = await f.worker.run(apply: true, discover: false)
        XCTAssertTrue(report.actions.contains { $0.reason == "external-build" && $0.outcome == "preserved" })
        XCTAssertTrue(FileManager.default.fileExists(atPath: dd.path))
    }

    func testSimulatorOneDayBoundaryUsesMetadataAndDoesNotTouchDerivedData() async throws {
        let f = try fixture()
        let old = try await simulator(f, age: ArtifactCleanup.simulatorRetention + 1)
        let boundary = try await simulator(f, age: ArtifactCleanup.simulatorRetention)
        let recent = try await simulator(f, age: ArtifactCleanup.simulatorRetention - 1)
        let dd = try cache(f, age: 9 * 86400)
        let preview = await f.worker.run(apply: false, discover: false, scope: .simulators)
        XCTAssertEqual(preview.actions.filter { $0.outcome == "would-remove" }.map(\.target), [old])
        let report = await f.worker.run(apply: true, discover: false, scope: .simulators)
        XCTAssertTrue(report.actions.contains { $0.target == old && $0.reason == "unused-over-1-day" && $0.outcome == "removed" })
        XCTAssertTrue(report.actions.contains { $0.target == boundary && $0.outcome == "preserved" })
        XCTAssertTrue(report.actions.contains { $0.target == recent && $0.outcome == "preserved" })
        XCTAssertTrue(FileManager.default.fileExists(atPath: dd.path))
    }

    func testUnknownUsageAndRecentCoreSimulatorBootArePreserved() async throws {
        let f = try fixture()
        let unknown = try await simulator(f)
        try f.store.write(ArtifactSimulator(udid: unknown, name: "feature-example", owners: [f.owner], lastUsedAt: 0),
                          to: f.store.simulatorURL(unknown))
        await f.commands.setDates(unknown, used: "invalid", booted: nil)
        let recent = try await simulator(f, age: 9 * 86400)
        await f.commands.setDates(recent, used: nil, booted: ISO8601DateFormatter().string(from: clock))
        let report = await f.worker.run(apply: true, discover: false, scope: .simulators)
        XCTAssertTrue(report.actions.contains { $0.target == unknown && $0.reason == "unknown-last-use" })
        XCTAssertTrue(report.actions.allSatisfy { $0.outcome == "preserved" })
    }

    func testIdleBuildServiceDoesNotProtectOldSimulator() async throws {
        let closed = ClosedWindows()
        let f = try fixture(closeWindow: { name, _, _, _ in await closed.add(name) })
        let id = try await simulator(f, age: 3 * 86400)
        await f.commands.addProcess("456", path: "/Applications/Xcode.app/Contents/SharedFrameworks/SwiftBuild.framework/Versions/A/PlugIns/SWBBuildService.bundle/Contents/MacOS/SWBBuildService")
        let report = await f.worker.run(apply: true, discover: false, scope: .simulators)
        XCTAssertTrue(report.actions.contains { $0.target == id && $0.outcome == "removed" })
        let windows = await closed.items
        XCTAssertEqual(windows, ["feature-example"])
    }

    func testProcessInOwnerWorktreeDoesNotProtectOldSimulator() async throws {
        let f = try fixture()
        let id = try await simulator(f, age: 3 * 86400)
        await f.commands.addProcess("777", path: f.owner.worktreePath)
        let report = await f.worker.run(apply: true, discover: false, scope: .simulators)
        XCTAssertTrue(report.actions.contains { $0.target == id && $0.reason == "unused-over-1-day" && $0.outcome == "removed" })
    }

    func testDerivedDataBehindSymlinkIsCollected() async throws {
        let f = try fixture(existing: false)
        let real = f.root.appendingPathComponent("External/DerivedData")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: f.worker.derivedData, withDestinationURL: real)
        let dd = try cache(f)
        let interrupted = real.appendingPathComponent(".orchard-cleanup-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: interrupted, withIntermediateDirectories: true)
        try f.store.write(ArtifactCleanup.Trash(path: interrupted.path),
                          to: f.store.root.appendingPathComponent("trash/\(interrupted.lastPathComponent).json"))
        let report = await f.worker.run(apply: true, discover: false)
        XCTAssertNil(report.error)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dd.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: interrupted.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.worker.derivedData.path))
    }

    func testOnlyAnAppliedFullPassPostponesTheNextOne() async throws {
        let f = try fixture()
        XCTAssertTrue(f.worker.fullPassIsDue())
        _ = await f.worker.run(apply: true, discover: false, scope: .devices)
        _ = await f.worker.run(apply: false, discover: false)
        XCTAssertTrue(f.worker.fullPassIsDue())
        _ = await f.worker.run(apply: true, discover: false)
        XCTAssertFalse(f.worker.fullPassIsDue())
    }

    func testOpenDeviceDataAndExternalBuildProtectOldSimulator() async throws {
        for externalBuild in [true, false] {
            let f = try fixture()
            let real = f.root.appendingPathComponent("External/SimulatorDevices")
            try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: f.worker.devices, withDestinationURL: real)
            let id = try await simulator(f, age: 3 * 86400)
            if externalBuild { await f.commands.setBusy(external: true) }
            else { await f.commands.setOpenPath(real.appendingPathComponent("\(id)/data").path) }
            let report = await f.worker.run(apply: true, discover: false, scope: .simulators)
            XCTAssertTrue(report.actions.contains { $0.reason == "external-use" && $0.outcome == "preserved" })
            let calls = await f.commands.verbs
            XCTAssertFalse(calls.contains("delete"))
        }
    }

    func testOrphanProcessOfShutdownSimulatorIsKilledBeforeDelete() async throws {
        let f = try fixture()
        let id = try await simulator(f, age: 3 * 86400)
        let app = f.worker.devices.appendingPathComponent("\(id)/data/Containers/Bundle/Application/X/App.app/App").path
        await f.commands.addProcess("4242", path: app)
        let report = await f.worker.run(apply: true, discover: false, scope: .simulators)
        let calls = await f.commands.verbs
        XCTAssertLessThan(try XCTUnwrap(calls.firstIndex(of: "kill")), try XCTUnwrap(calls.firstIndex(of: "delete")))
        XCTAssertTrue(report.actions.contains { $0.target == id && $0.outcome == "removed" })
    }

    func testSurvivingOrphanProcessPreventsDelete() async throws {
        let f = try fixture()
        let id = try await simulator(f, age: 3 * 86400)
        let app = f.worker.devices.appendingPathComponent("\(id)/data/Containers/Bundle/Application/X/App.app/App").path
        await f.commands.addProcess("4242", path: app, surviveKill: true)
        let report = await f.worker.run(apply: true, discover: false, scope: .simulators)
        let calls = await f.commands.verbs
        XCTAssertFalse(calls.contains("delete"))
        XCTAssertTrue(report.actions.contains { $0.target == id && $0.reason == "orphan-processes-survived" && $0.outcome == "preserved" })
    }

    func testMergedOwnerRequiresCleanNonDefaultBranchAndCachedAncestry() async throws {
        for mode in ["merged", "squashed", "dirty", "unmerged", "default", "detached", "missing-remote"] {
            let f = try fixture()
            let id = try await simulator(f)
            await f.commands.setMerge(mode, worktree: f.owner.worktreePath)
            let report = await f.worker.run(apply: true, discover: false, scope: .simulators)
            if ["merged", "squashed"].contains(mode) {
                XCTAssertTrue(report.actions.contains { $0.target == id && $0.reason == "merged-into-cached-origin-default" && $0.outcome == "removed" }, mode)
            } else if mode == "default" {
                XCTAssertTrue(report.actions.contains { $0.target == id && $0.reason == "branch-switched" && $0.outcome == "removed" })
            } else {
                XCTAssertTrue(report.actions.allSatisfy { $0.outcome == "preserved" }, mode)
            }
        }
    }

    func testLegacyPackageCacheAndLiveOwnerAreNotDeleted() async throws {
        let f = try fixture()
        let packages = f.root.appendingPathComponent("packages")
        let repository = packages.appendingPathComponent("repo-cache")
        let directory = repository.appendingPathComponent("worktrees/\(ArtifactStore.key(f.owner.projectPath))")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let worker = ArtifactCleanup(store: f.store, derivedData: f.worker.derivedData, devices: f.worker.devices,
                                     sourcePackages: packages, command: { try await f.commands.run($0, $1) })
        let legacy = await worker.run(apply: true, discover: false, scope: .sourcePackages)
        XCTAssertEqual(legacy.actions.first?.reason, "package-ownership-unverified")
        try f.store.write(SourcePackageOwnership(owner: f.owner, repositoryCacheID: "repo-cache", resolved: Data()),
                          to: directory.appendingPathComponent("owner.json"))
        let live = await worker.run(apply: true, discover: false, scope: .sourcePackages)
        XCTAssertEqual(live.actions.first?.reason, "live-or-excluded-worktree")
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.path))
    }

    func testProductsAreRemovedOnlyWhenTheirDestinationIsGone() async throws {
        let f = try fixture()
        let products = f.root.appendingPathComponent("Products")
        let liveSimulator = UUID().uuidString
        await f.commands.add(liveSimulator, name: "iPhone 17 Pro", state: "Shutdown", date: clock)
        let runningDevice = "00008150-000000000000001E"
        let deletedSimulator = UUID().uuidString
        func directory(_ id: String) throws -> URL {
            let url = products.appendingPathComponent(ArtifactStore.key(id))
            try FileManager.default.createDirectory(at: url.appendingPathComponent("Debug-iphonesimulator"), withIntermediateDirectories: true)
            return url
        }
        let kept = [try directory(liveSimulator), try directory(runningDevice)]
        let stale = try directory(deletedSimulator)
        let worker = ArtifactCleanup(store: f.store, derivedData: f.worker.derivedData, devices: f.worker.devices,
                                     products: products,
                                     activeRuns: { [.init(id: "run", pid: 1, destination: runningDevice, projectFilePath: "")] },
                                     command: { try await f.commands.run($0, $1) })

        let preview = await worker.run(apply: false, discover: false, scope: .devices)
        XCTAssertEqual(preview.actions.filter { $0.reason == "missing-destination" }.map(\.outcome), ["would-remove"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: stale.path))

        let report = await worker.run(apply: true, discover: false, scope: .devices)
        XCTAssertTrue(report.actions.contains { $0.target == stale.path && $0.outcome == "removed" })
        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path))
        XCTAssertTrue(kept.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
    }

    func testOrphanOwnershipUsesPathBoundariesAndRecordedCodexAssociation() throws {
        let f = try fixture()
        let main = ArtifactOwner(projectPath: f.owner.repositoryPath + "/App.xcodeproj",
                                 worktreePath: f.owner.repositoryPath, repositoryPath: f.owner.repositoryPath)
        let known = [ArtifactProject(owner: main, lastUsedAt: 0)]
        let removed = f.owner.repositoryPath + "/.claude/worktrees/removed/App.xcodeproj"
        XCTAssertEqual(f.worker.owner(for: removed, known: known)?.worktreePath,
                       f.owner.repositoryPath + "/.claude/worktrees/removed")
        XCTAssertNil(f.worker.owner(for: f.owner.projectPath, known: known))
        XCTAssertEqual(f.worker.owner(for: f.owner.projectPath, known: known + [ArtifactProject(owner: f.owner, lastUsedAt: 0)]), f.owner)
        XCTAssertFalse(ArtifactCleanup.contains("/repo-other/App.xcodeproj", in: "/repo"))
    }
}

actor ClosedWindows {
    var items: [String] = []
    func add(_ item: String) { items.append(item) }
}

final class AttachedRuns: @unchecked Sendable {
    var items: [ArtifactCleanup.LiveRun] = []
    var stopped = false
    var commands: CleanupCommands?
}

actor CleanupCommands {
    var devices: [String: [String: String]] = [:]
    var verbs: [String] = []
    var shutdownFails = false
    var externalBuild = false
    var dirtyPackages = false
    var buildDuringPackageCheck = false
    var openPath = ""
    var bootOnInspection: String?
    var mergeMode = ""
    var mergeWorktree = ""
    var processes: [String: String] = [:]
    var processesSurviveKill = false
    var inputLog: String? = "2033-05-18 03:33:20.000 Df backboardd[1:2] [com.apple.BackBoard:TouchEvents] contact 1 presence: touching\n"
    func setInputLog(_ log: String?) { inputLog = log }
    func addProcess(_ pid: String, path: String, surviveKill: Bool = false) {
        processes[pid] = path
        processesSurviveKill = surviveKill
    }
    func removeProcesses(_ pids: [String]) { pids.forEach { processes.removeValue(forKey: $0) } }
    func note(_ verb: String) { verbs.append(verb) }
    func setOpenPath(_ path: String) { openPath = path }
    func bootDuringInspection(_ id: String) { bootOnInspection = id }
    func setDates(_ id: String, used: String?, booted: String?) {
        devices[id]?["lastUsedAt"] = used
        devices[id]?["lastBootedAt"] = booted
    }
    func setMerge(_ mode: String, worktree: String) { mergeMode = mode; mergeWorktree = worktree }

    static let runtime = "com.apple.CoreSimulator.SimRuntime.iOS-27-0"
    func add(_ id: String, name: String, state: String, date: Date,
             deviceType: String = "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro") {
        devices[id] = ["udid": id, "name": name, "state": state, "deviceTypeIdentifier": deviceType,
                       "lastUsedAt": ISO8601DateFormatter().string(from: date)]
    }
    func failShutdown() { shutdownFails = true }
    func setBusy(external: Bool) { externalBuild = external; dirtyPackages = !external }
    func startBuildDuringPackageCheck() { buildDuringPackageCheck = true }

    func run(_ tool: String, _ args: [String]) throws -> String {
        if tool == "/bin/ps" {
            return (externalBuild ? "123 /usr/bin/xcodebuild\n" : "") + processes.map { "  \($0.key) \($0.value)\n" }.joined()
        }
        if tool == "/bin/kill" {
            verbs.append("kill")
            if !processesSurviveKill { args.dropFirst().forEach { processes.removeValue(forKey: $0) } }
            return ""
        }
        if tool == "/usr/sbin/lsof" {
            if let id = bootOnInspection { devices[id]?["state"] = "Booted"; bootOnInspection = nil }
            return processes.map { "p\($0.key)\nn\($0.value)\n" }.joined() + (openPath.isEmpty ? "" : "n" + openPath + "\n")
        }
        if tool == "/usr/bin/git" {
            if !mergeMode.isEmpty {
                if args.contains("--show-toplevel") { return mergeWorktree }
                // The first parent of the oldest listed commit is HEAD only when
                // HEAD lies on the base's first-parent line.
                if args.contains("rev-list") { return mergeMode == "fresh" ? "m2 m1\nm1 abc" : "m2 m1\nm1 p1 abc" }
                if args.contains("symbolic-ref") {
                    if args.contains("refs/remotes/origin/HEAD") { return mergeMode == "missing-remote" ? "" : "refs/remotes/origin/main" }
                    return mergeMode == "detached" ? "" : (mergeMode == "default" ? "refs/heads/main" : (mergeMode == "renamed-branch" ? "refs/heads/other" : "refs/heads/feature/example"))
                }
                if args.contains("diff") { return "Source.swift" }
                if args.contains("log") { return "\u{0}tip\nOther.swift\n\u{0}squash\nSource.swift" }
                if args.contains("merge-tree") { return mergeMode == "squashed" && args.contains("squash") ? "squash-tree" : "head-tree" }
                if args.contains("--verify") { return args.contains("squash^{tree}") ? "squash-tree" : "tip-tree" }
                if args.contains("rev-parse") { return "abc" }
                if args.contains("merge-base") { return ["unmerged", "squashed"].contains(mergeMode) ? "def" : "abc" }
                if args.contains("status") { return mergeMode == "dirty" ? " M Source.swift" : "" }
            }
            if buildDuringPackageCheck { externalBuild = true }
            return dirtyPackages ? " M Source.swift\n" : ""
        }
        guard tool == "/usr/bin/xcrun", args.first == "simctl" else { throw OrchardError.message("Unexpected command") }
        let verb = args[3]
        verbs.append(verb)
        switch verb {
        case "list":
            return String(decoding: try JSONSerialization.data(withJSONObject: ["devices": [Self.runtime: Array(devices.values)]]), as: UTF8.self)
        case "shutdown":
            if shutdownFails { throw OrchardError.message("Shutdown failed") }
            devices[args[4]]?["state"] = "Shutdown"
            devices[args[4]]?["lastUsedAt"] = ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: 2_000_000_000))
            return ""
        case "delete":
            devices.removeValue(forKey: args[4])
            return ""
        case "spawn":
            guard let inputLog else { throw OrchardError.message("log show failed") }
            return "Timestamp               Ty Process[PID:TID]\n" + inputLog
        default: throw OrchardError.message("Unexpected simctl verb")
        }
    }
}
