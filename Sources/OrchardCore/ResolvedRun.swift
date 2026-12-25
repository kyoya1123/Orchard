import Foundation

/// The concrete worktree/scheme/destination a run was resolved to. `--delegate`
/// passes it to the detached process as JSON.
public struct ResolvedRun: Codable, Equatable, Sendable {
    public let worktree: WorktreeContext
    public let scheme: String
    public let destination: XcodeDestination

    public init(worktree: WorktreeContext, scheme: String, destination: XcodeDestination) {
        self.worktree = worktree
        self.scheme = scheme
        self.destination = destination
    }

    public init(json: String) throws {
        self = try JSONDecoder().decode(Self.self, from: Data(json.utf8))
    }

    public func json() throws -> String {
        String(decoding: try JSONEncoder().encode(self), as: UTF8.self)
    }
}
