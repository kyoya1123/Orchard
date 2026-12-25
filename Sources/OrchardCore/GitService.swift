import Foundation

public struct GitInfo: Codable, Equatable, Sendable {
    public let rootURL: URL
    public let branchName: String?
    public let lastModified: Date?

    public init(rootURL: URL, branchName: String?, lastModified: Date? = nil) {
        self.rootURL = rootURL
        self.branchName = branchName
        self.lastModified = lastModified
    }
}

public struct GitService: Sendable {
    public init() {}

    public func info(from directoryURL: URL) async -> GitInfo? {
        guard let root = try? await ProcessRunner.run(
            executableURL: URL(fileURLWithPath: "/usr/bin/git"),
            arguments: ["-C", directoryURL.path, "rev-parse", "--show-toplevel"],
            currentDirectoryURL: nil
        ), !root.isEmpty else {
            return nil
        }

        let rootURL = URL(fileURLWithPath: root, isDirectory: true).resolvingSymlinksInPath().standardizedFileURL
        let branchName = try? await ProcessRunner.run(
            executableURL: URL(fileURLWithPath: "/usr/bin/git"),
            arguments: ["-C", rootURL.path, "branch", "--show-current"],
            currentDirectoryURL: nil
        )

        return GitInfo(
            rootURL: rootURL,
            branchName: branchName?.isEmpty == true ? nil : branchName,
            lastModified: await lastCommitDate(at: rootURL)
        )
    }

    /// The `.git` directory shared by every worktree of the repository.
    public func commonDirectory(from directoryURL: URL) async throws -> String {
        try await ProcessRunner.run(
            executableURL: URL(fileURLWithPath: "/usr/bin/git"),
            arguments: ["-C", directoryURL.path, "rev-parse", "--path-format=absolute", "--git-common-dir"],
            currentDirectoryURL: nil
        )
    }

    private func lastCommitDate(at rootURL: URL) async -> Date? {
        guard let output = try? await ProcessRunner.run(
            executableURL: URL(fileURLWithPath: "/usr/bin/git"),
            arguments: ["-C", rootURL.path, "log", "-1", "--format=%ct"],
            currentDirectoryURL: nil
        ), let seconds = TimeInterval(output.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return nil
        }

        return Date(timeIntervalSince1970: seconds)
    }

    /// Same values as `info(from:)` for every worktree of the repository, in
    /// two `git` calls however many worktrees there are.
    func worktreeInfos(from repositoryURL: URL) async -> [GitInfo] {
        guard let output = try? await ProcessRunner.run(
            executableURL: URL(fileURLWithPath: "/usr/bin/git"),
            arguments: ["-C", repositoryURL.path, "worktree", "list", "--porcelain", "-z"],
            currentDirectoryURL: nil
        ) else { return [] }

        let worktrees = output.components(separatedBy: "\0\0").compactMap { record -> (root: URL, head: String?, branch: String?)? in
            let lines = record.components(separatedBy: "\0")
            func value(_ key: String) -> String? {
                lines.first { $0.hasPrefix(key + " ") }.map { String($0.dropFirst(key.count + 1)) }
            }
            guard !lines.contains("bare"), let path = value("worktree") else { return nil }
            let branch = value("branch").map { $0.hasPrefix("refs/heads/") ? String($0.dropFirst("refs/heads/".count)) : $0 }
            return (URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath().standardizedFileURL, value("HEAD"), branch)
        }

        // A branch without commits reports an all-zero HEAD.
        let heads = Set(worktrees.compactMap(\.head)).filter { $0.contains { $0 != "0" } }
        var dates: [String: Date] = [:]
        if !heads.isEmpty {
            guard let log = try? await ProcessRunner.run(
                executableURL: URL(fileURLWithPath: "/usr/bin/git"),
                arguments: ["-C", repositoryURL.path, "log", "--no-walk", "--ignore-missing", "--format=%H %ct"] + heads.sorted(),
                currentDirectoryURL: nil
            ) else { return [] }
            for line in log.split(separator: "\n") {
                let fields = line.split(separator: " ")
                guard fields.count == 2, let seconds = TimeInterval(fields[1]) else { continue }
                dates[String(fields[0])] = Date(timeIntervalSince1970: seconds)
            }
        }

        return worktrees.map { GitInfo(rootURL: $0.root, branchName: $0.branch, lastModified: $0.head.flatMap { dates[$0] }) }
    }

    public func worktreeRootURLs(from repositoryURL: URL) async -> [URL] {
        guard let output = try? await ProcessRunner.run(
            executableURL: URL(fileURLWithPath: "/usr/bin/git"),
            arguments: ["-C", repositoryURL.path, "worktree", "list", "--porcelain", "-z"],
            currentDirectoryURL: nil
        ), !output.isEmpty else {
            return []
        }

        return Self.parseWorktreeRoots(output)
    }

    public func worktreeRootURLs(gitCommonDirectory: URL) async -> [URL] {
        guard let output = try? await ProcessRunner.run(
            executableURL: URL(fileURLWithPath: "/usr/bin/git"),
            arguments: ["--git-dir", gitCommonDirectory.path, "worktree", "list", "--porcelain", "-z"],
            currentDirectoryURL: nil
        ) else { return [] }
        return Self.parseWorktreeRoots(output)
    }

    private static func parseWorktreeRoots(_ output: String) -> [URL] {
        return output
            .components(separatedBy: "\0\0")
            .filter { !$0.components(separatedBy: "\0").contains("bare") }
            .flatMap { $0.components(separatedBy: "\0") }
            .compactMap { line -> URL? in
                guard line.hasPrefix("worktree ") else { return nil }
                let path = line.dropFirst("worktree ".count)
                return URL(fileURLWithPath: String(path), isDirectory: true).resolvingSymlinksInPath().standardizedFileURL
            }
    }
}
