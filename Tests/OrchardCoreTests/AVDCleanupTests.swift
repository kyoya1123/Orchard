import Foundation
@testable import OrchardCore
import XCTest

final class AVDCleanupTests: XCTestCase, @unchecked Sendable {
    struct Fixture {
        let root: URL
        let toolchain: AndroidToolchain
        let fake: AndroidFake
        let cleanup: AVDCleanup
    }

    func fixture() throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("OrchardAVDTests-\(UUID().uuidString)").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let sdk = root.appendingPathComponent("sdk")
        for tool in ["platform-tools/adb", "cmdline-tools/latest/bin/avdmanager"] {
            let url = sdk.appendingPathComponent(tool)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: url.path, contents: Data(), attributes: [.posixPermissions: 0o755])
        }
        let toolchain = AndroidToolchain(home: root, environment: ["ANDROID_HOME": sdk.path, "JAVA_HOME": "/java"])
        let fake = AndroidFake(toolchain: toolchain)
        let cleanup = AVDCleanup(toolchain: toolchain, command: { try await fake.run($0, $1) },
                                 shutdownTimeout: .seconds(2), shutdownPollInterval: .milliseconds(10))
        return Fixture(root: root, toolchain: toolchain, fake: fake, cleanup: cleanup)
    }

    func worktree(_ f: Fixture, _ name: String) throws -> URL {
        let path = f.root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
        return path
    }

    func run(_ f: Fixture, apply: Bool, excluded: @escaping (String) -> Bool = { _ in false }) async -> CleanupReport {
        var report = CleanupReport()
        await f.cleanup.run(apply: apply, excluded: excluded, report: &report)
        return report
    }

    func testRunningMarkedAVDOfMissingWorktreeIsKilledAndDeleted() async throws {
        let f = try fixture()
        let owner = try worktree(f, "repo")
        try await f.fake.createAVD("feature-x", owner: owner.path)
        await f.fake.boot("feature-x", serial: "emulator-5554")
        try FileManager.default.removeItem(at: owner)

        let preview = await run(f, apply: false)
        XCTAssertTrue(preview.actions.contains { $0.name == "feature-x" && $0.outcome == "would-remove" && $0.requiresShutdown == true })
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.toolchain.ini("feature-x").path))

        let report = await run(f, apply: true)
        XCTAssertNil(report.error)
        XCTAssertTrue(report.actions.contains { $0.name == "feature-x" && $0.outcome == "removed" })
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.toolchain.directory("feature-x").path))
        let commands = await f.fake.commands
        XCTAssertTrue(commands.contains { $0.contains("kill") })
        XCTAssertTrue(commands.contains { $0.contains("ANDROID_AVD_HOME=\(f.toolchain.avdHome.path)") && $0.suffix(4).elementsEqual(["delete", "avd", "-n", "feature-x"]) })
    }

    func testSymlinkedAVDHomeIsCollected() async throws {
        let f = try fixture()
        let external = f.root.appendingPathComponent("external")
        try FileManager.default.createDirectory(at: external, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: f.toolchain.avdHome.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: f.toolchain.avdHome, withDestinationURL: external)
        let owner = try worktree(f, "repo")
        try await f.fake.createAVD("feature-x", owner: owner.path)
        try FileManager.default.removeItem(at: owner)

        let report = await run(f, apply: true)
        XCTAssertNil(report.error)
        XCTAssertTrue(report.actions.contains { $0.name == "feature-x" && $0.outcome == "removed" })
        XCTAssertFalse(FileManager.default.fileExists(atPath: external.appendingPathComponent("feature-x.avd").path))
        XCTAssertNotNil(try? FileManager.default.destinationOfSymbolicLink(atPath: f.toolchain.avdHome.path))
    }

    func testFolderReusedForAnotherBranchStopsAndRemovesImmediately() async throws {
        let f = try fixture()
        let owner = try worktree(f, "repo")
        await f.fake.setHead(owner.path, "refs/heads/other")
        try await f.fake.createAVD("booted", owner: owner.path, branch: "feature/booted")
        await f.fake.boot("booted", serial: "emulator-5554")
        try await f.fake.createAVD("stopped", owner: owner.path, branch: "feature/stopped")
        try await f.fake.createAVD("current", owner: owner.path, branch: "other")

        let preview = await run(f, apply: false)
        XCTAssertTrue(preview.actions.contains { $0.name == "booted" && $0.outcome == "would-remove" })
        XCTAssertTrue(preview.actions.contains { $0.name == "stopped" && $0.outcome == "would-remove" })

        let report = await run(f, apply: true)
        XCTAssertNil(report.error)
        for name in ["booted", "stopped"] {
            XCTAssertTrue(report.actions.contains { $0.name == name && $0.reason == "branch-switched" && $0.outcome == "removed" }, name)
            XCTAssertFalse(FileManager.default.fileExists(atPath: f.toolchain.ini(name).path), name)
        }
        XCTAssertFalse(report.actions.contains { $0.name == "current" })
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.toolchain.ini("current").path))
        let running = await f.fake.running
        XCTAssertTrue(running.isEmpty)
    }

    func testMarkerReclaimedForCheckedOutBranchDuringShutdownIsPreserved() async throws {
        let f = try fixture()
        let owner = try worktree(f, "repo")
        await f.fake.setHead(owner.path, "refs/heads/main")
        try await f.fake.createAVD("shared", owner: owner.path, branch: "feature/a")
        await f.fake.boot("shared", serial: "emulator-5554")
        await f.fake.reclaimOnKill("shared", owner: owner.path, branch: "main")

        let report = await run(f, apply: true)
        XCTAssertNotNil(report.error)
        XCTAssertTrue(report.actions.contains { $0.name == "shared" && $0.outcome == "stopped-preserved" })
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.toolchain.ini("shared").path))
    }

    func testDetachedHeadCountsAsSwitchUnlessAnOperationIsInProgress() async throws {
        let f = try fixture()
        let idle = try worktree(f, "idle")
        await f.fake.setHead(idle.path, "")
        try await f.fake.createAVD("detached", owner: idle.path, branch: "feature/x")
        let busy = AVDCleanup.detachingOperations.map { "busy-\($0)" }
        for (name, operation) in zip(busy, AVDCleanup.detachingOperations) {
            let owner = try worktree(f, name)
            await f.fake.setHead(owner.path, "")
            try FileManager.default.createDirectory(at: owner.appendingPathComponent(".git/\(operation)"), withIntermediateDirectories: true)
            try await f.fake.createAVD(name, owner: owner.path, branch: "feature/y")
        }
        let other = try worktree(f, "other")
        await f.fake.setHead(other.path, "refs/heads/main")
        try await f.fake.createAVD("no-branch", owner: other.path)

        let report = await run(f, apply: true)
        XCTAssertNil(report.error)
        XCTAssertEqual(report.actions.map(\.name), ["detached"])
        XCTAssertEqual(report.actions.first?.reason, "branch-switched")
        XCTAssertEqual(report.actions.first?.outcome, "removed")
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.toolchain.ini("detached").path))
        for name in busy + ["no-branch"] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: f.toolchain.ini(name).path), name)
        }
    }

    func testUnmarkedExistingAndExcludedAVDsAreNeverTouched() async throws {
        let f = try fixture()
        try await f.fake.createAVD("Medium_Phone", owner: nil)
        let live = try worktree(f, "live")
        try await f.fake.createAVD("live-branch", owner: live.path)
        let gone = f.root.appendingPathComponent("gone").path
        try await f.fake.createAVD("excluded-branch", owner: gone)

        let report = await run(f, apply: true, excluded: { $0 == gone })
        XCTAssertNil(report.error)
        XCTAssertTrue(report.actions.isEmpty)
        for name in ["Medium_Phone", "live-branch", "excluded-branch"] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: f.toolchain.ini(name).path))
        }
        let commands = await f.fake.commands
        XCTAssertTrue(commands.isEmpty)
    }

    func repository(_ f: Fixture, _ name: String, branch: String, _ repository: AndroidFake.Repository) async throws -> URL {
        let path = try worktree(f, name)
        await f.fake.setHead(path.path, "refs/heads/" + branch)
        await f.fake.setRepository(path.path, repository)
        return path
    }

    func testShutDownAVDOfMergedCleanWorktreeIsRemoved() async throws {
        let f = try fixture()
        let earlier = Date().addingTimeInterval(-2 * 3600)
        let merged = try await repository(f, "merged", branch: "feature/merged", .init())
        try await f.fake.createAVD("merged", owner: merged.path, branch: "feature/merged", lastUsedAt: earlier)
        let squashed = try await repository(f, "squashed", branch: "feature/squashed", .init(squashed: true))
        try await f.fake.createAVD("squashed", owner: squashed.path, branch: "feature/squashed", lastUsedAt: earlier)
        let dirty = try await repository(f, "dirty", branch: "feature/dirty", .init(dirty: true))
        try await f.fake.createAVD("dirty", owner: dirty.path, branch: "feature/dirty", lastUsedAt: earlier)
        let open = try await repository(f, "open", branch: "feature/open", .init(merged: false))
        try await f.fake.createAVD("open", owner: open.path, branch: "feature/open", lastUsedAt: earlier)
        let main = try await repository(f, "main", branch: "main", .init())
        try await f.fake.createAVD("main", owner: main.path, branch: "main", lastUsedAt: earlier)
        let checkout = try await repository(f, "checkout", branch: "feature/checkout", .init(linked: false))
        try await f.fake.createAVD("checkout", owner: checkout.path, branch: "feature/checkout", lastUsedAt: earlier)
        let launching = try await repository(f, "launching", branch: "feature/launching", .init(ownCommits: false))
        try await f.fake.createAVD("launching", owner: launching.path, branch: "feature/launching", lastUsedAt: Date())

        let report = await run(f, apply: true)
        XCTAssertNil(report.error)
        XCTAssertEqual(Set(report.actions.map(\.name)), ["merged", "squashed"])
        XCTAssertTrue(report.actions.allSatisfy { $0.reason == "merged-into-cached-origin-default" && $0.outcome == "removed" })
        for name in ["dirty", "open", "main", "checkout", "launching"] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: f.toolchain.ini(name).path), name)
        }
    }

    func testBootedMergedAVDNeedsOwnCommitsAndAnHourWithoutUse() async throws {
        let f = try fixture()
        let old = Date().addingTimeInterval(-2 * 3600)
        let done = try await repository(f, "done", branch: "feature/done", .init())
        try await f.fake.createAVD("done", owner: done.path, branch: "feature/done", lastUsedAt: old)
        await f.fake.boot("done", serial: "emulator-5554")
        let fresh = try await repository(f, "fresh", branch: "feature/fresh", .init(ownCommits: false))
        try await f.fake.createAVD("fresh", owner: fresh.path, branch: "feature/fresh", lastUsedAt: old)
        await f.fake.boot("fresh", serial: "emulator-5556")
        let recent = try await repository(f, "recent", branch: "feature/recent", .init())
        try await f.fake.createAVD("recent", owner: recent.path, branch: "feature/recent", lastUsedAt: Date())
        await f.fake.boot("recent", serial: "emulator-5558")

        let report = await run(f, apply: true)
        XCTAssertNil(report.error)
        XCTAssertEqual(report.actions.map(\.name), ["done"])
        XCTAssertEqual(report.actions.first?.outcome, "removed")
        let running = await f.fake.running
        XCTAssertEqual(Set(running.values), ["fresh", "recent"])
    }

    func testShutDownAVDUnusedForADayIsRemovedOnlyWithAKnownLastUse() async throws {
        let f = try fixture()
        let old = Date().addingTimeInterval(-2 * 86400)
        for name in ["stale", "unknown", "booted"] {
            let owner = try await repository(f, name, branch: "feature/" + name, .init(merged: false))
            try await f.fake.createAVD(name, owner: owner.path, branch: "feature/" + name, lastUsedAt: name == "unknown" ? nil : old)
        }
        await f.fake.boot("booted", serial: "emulator-5554")
        let written = try await repository(f, "written", branch: "feature/written", .init(merged: false))
        try await f.fake.createAVD("written", owner: written.path, branch: "feature/written", lastUsedAt: old)
        FileManager.default.createFile(atPath: f.toolchain.directory("written").appendingPathComponent("userdata-qemu.img.qcow2").path,
                                       contents: Data())

        let report = await run(f, apply: true)
        XCTAssertNil(report.error)
        XCTAssertEqual(report.actions.map(\.name), ["stale"])
        XCTAssertEqual(report.actions.first?.reason, "unused-over-1-day")
        for name in ["unknown", "booted", "written"] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: f.toolchain.ini(name).path), name)
        }
    }

    func testSymlinkedMarkerAndUncertainWorktreeArePreserved() async throws {
        let f = try fixture()
        try await f.fake.createAVD("linked", owner: nil)
        let real = f.root.appendingPathComponent("marker.json")
        try JSONEncoder().encode(AVDOwnerMarker(worktreePath: f.root.appendingPathComponent("gone").path)).write(to: real)
        try FileManager.default.createSymbolicLink(at: f.toolchain.directory("linked").appendingPathComponent(AVDOwnerMarker.fileName),
                                                   withDestinationURL: real)
        try await f.fake.createAVD("relative", owner: "relative/path")

        let report = await run(f, apply: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.toolchain.ini("linked").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.toolchain.ini("relative").path))
        XCTAssertTrue(report.actions.contains { $0.name == "relative" && $0.outcome == "preserved" })
    }
}

actor AndroidFake {
    let toolchain: AndroidToolchain
    var commands: [[String]] = []
    var running: [String: String] = [:]
    var heads: [String: String] = [:]
    var reclaims: [String: (owner: String, branch: String)] = [:]
    struct Repository { var linked = true; var dirty = false; var merged = true; var squashed = false; var ownCommits = true }
    var repositories: [String: Repository] = [:]
    init(toolchain: AndroidToolchain) { self.toolchain = toolchain }

    func setRepository(_ worktree: String, _ repository: Repository) { repositories[worktree] = repository }

    func reclaimOnKill(_ name: String, owner: String, branch: String) { reclaims[name] = (owner, branch) }

    func boot(_ name: String, serial: String) { running[serial] = name }
    func setHead(_ worktree: String, _ ref: String) { heads[worktree] = ref }

    func createAVD(_ name: String, owner: String?, branch: String? = nil, lastUsedAt: Date? = nil) throws {
        try FileManager.default.createDirectory(at: toolchain.directory(name), withIntermediateDirectories: true)
        try Data("path=\(toolchain.directory(name).path)\n".utf8).write(to: toolchain.ini(name))
        if let owner {
            let marker = toolchain.directory(name).appendingPathComponent(AVDOwnerMarker.fileName)
            try JSONEncoder().encode(AVDOwnerMarker(worktreePath: owner, branch: branch,
                                                    lastUsedAt: lastUsedAt?.timeIntervalSince1970)).write(to: marker)
            if let lastUsedAt {
                for url in [toolchain.directory(name), marker] {
                    try FileManager.default.setAttributes([.modificationDate: lastUsedAt], ofItemAtPath: url.path)
                }
            }
        }
    }

    func repositoryOutput(_ path: String, _ arguments: [String]) -> String? {
        guard let repository = repositories[path], let head = heads[path] else { return nil }
        switch Array(arguments.drop { $0 != "rev-parse" && $0 != "symbolic-ref" && $0 != "status" && $0 != "merge-base"
                                      && $0 != "merge-tree" && $0 != "diff" && $0 != "log" && $0 != "rev-list" }) {
        case ["rev-parse", "--path-format=absolute", "--show-toplevel", "--git-dir", "--git-common-dir", "--symbolic-full-name", "HEAD"]:
            let common = "/repo/.git"
            return [path, repository.linked ? common + "/worktrees/x" : common, common, head].joined(separator: "\n")
        case ["symbolic-ref", "-q", "refs/remotes/origin/HEAD"]: return "refs/remotes/origin/main"
        case ["status", "--porcelain", "--untracked-files=all", "--ignore-submodules=none"]: return repository.dirty ? " M file" : ""
        case ["rev-parse", "HEAD"]: return "head"
        case ["merge-base", "head", "refs/remotes/origin/main"]: return repository.merged && !repository.squashed ? "head" : "other"
        case ["diff", "--name-only", "--no-renames", "other", "head"]: return "file"
        case ["log", "--first-parent", "--diff-merges=first-parent", "--no-renames", "--name-only", "--format=%x00%H",
              "--max-count=\(ArtifactCleanup.squashSearchLimit)", "other..refs/remotes/origin/main"]:
            return "\u{0}squash\nfile"
        case ["merge-tree", "--write-tree", "--no-messages", "squash", "head"]: return repository.squashed ? "squash-tree" : "head-tree"
        case ["rev-parse", "--verify", "squash^{tree}"]: return "squash-tree"
        case ["rev-list", "--first-parent", "--parents", "head..refs/remotes/origin/main"]:
            return repository.ownCommits ? "merge previous head" : "next head"
        default: return nil
        }
    }

    func run(_ tool: String, _ arguments: [String]) throws -> String {
        if tool == "/usr/bin/git", let flag = arguments.firstIndex(of: "-C") {
            let path = arguments[flag + 1]
            guard let head = heads[path] else { throw OrchardError.message("not a git repository") }
            if arguments.suffix(4) == ["--show-toplevel", "--absolute-git-dir", "--symbolic-full-name", "HEAD"] {
                return [path, path + "/.git", head.isEmpty ? "HEAD" : head].joined(separator: "\n")
            }
            if let output = repositoryOutput(path, arguments) { return output }
        }
        if tool == toolchain.adb {
            if arguments == ["devices"] {
                return "List of devices attached\n" + running.keys.map { "\($0)\tdevice\n" }.joined()
            }
            if arguments.count == 5, arguments[2...] == ["emu", "avd", "name"] {
                return "\(running[arguments[1]] ?? "")\r\nOK"
            }
            if arguments.count == 4, arguments[2...] == ["emu", "kill"] {
                commands.append(arguments)
                if let name = running.removeValue(forKey: arguments[1]), let reclaim = reclaims[name] {
                    try createAVD(name, owner: reclaim.owner, branch: reclaim.branch)
                }
                return ""
            }
        }
        guard tool == "/bin/sh", let manager = arguments.firstIndex(of: toolchain.avdmanager) else {
            throw OrchardError.message("Unexpected command \(tool) \(arguments)")
        }
        commands.append(arguments)
        let args = Array(arguments[(manager + 1)...])
        guard args.prefix(2) == ["delete", "avd"], let flag = args.firstIndex(of: "-n") else {
            throw OrchardError.message("Unexpected avdmanager \(args)")
        }
        let name = args[flag + 1]
        try FileManager.default.removeItem(at: toolchain.directory(name))
        try FileManager.default.removeItem(at: toolchain.ini(name))
        return ""
    }
}
