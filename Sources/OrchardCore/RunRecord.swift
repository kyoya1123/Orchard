import Foundation

/// A serialized snapshot of a run, written by the owning `orchard run` process
/// so other shells can follow (`orchard runs`) or stop (`orchard stop`) it.
public struct RunRecord: Codable, Identifiable, Sendable {
    public enum Status: String, Codable, Sendable {
        case running
        case completed
        case failed
        case stopped
    }

    /// Destination fields as stored on disk, kept separate from the model type so its changes don't break old records.
    public struct Destination: Codable, Sendable {
        public let id: String
        public let name: String
        public let runtime: String
        public let kind: String // "device" | "simulator"
        public let modelCode: String

        public init(id: String, name: String, runtime: String, kind: String, modelCode: String) {
            self.id = id
            self.name = name
            self.runtime = runtime
            self.kind = kind
            self.modelCode = modelCode
        }

        public init(_ destination: XcodeDestination) {
            self.init(
                id: destination.id,
                name: destination.name,
                runtime: destination.runtime,
                kind: destination.kind.rawValue,
                modelCode: destination.modelCode
            )
        }
    }

    public let id: String          // UUID string
    public let source: String      // "cli"
    public let branchName: String
    public let worktreeDisplayName: String
    public let projectRootPath: String
    public let projectFilePath: String
    public let projectKind: String // "workspace" | "project"
    public let scheme: String
    public let destination: Destination
    public let startedAt: Double   // epoch seconds
    public var updatedAt: Double
    public var status: Status
    public var activityText: String
    public var log: String
    /// PID of the process that owns this run, which `orchard stop` and a
    /// superseding run signal. Optional for backward compatibility with older records.
    public var pid: Int32?
    /// Epoch seconds at which the app was confirmed launched.
    public var launchedAt: Double?
    /// The CLI exit code of the run, set when it reaches a terminal status.
    public var exitCode: Int?
    public var errorMessage: String?

    public init(
        id: String,
        source: String = "cli",
        branchName: String,
        worktreeDisplayName: String,
        project: XcodeProject,
        scheme: String,
        destination: XcodeDestination,
        startedAt: Double,
        updatedAt: Double,
        status: Status,
        activityText: String,
        log: String,
        pid: Int32? = nil,
        launchedAt: Double? = nil,
        exitCode: Int? = nil,
        errorMessage: String? = nil
    ) {
        self.id = id
        self.source = source
        self.branchName = branchName
        self.worktreeDisplayName = worktreeDisplayName
        self.projectRootPath = project.rootURL.path
        self.projectFilePath = project.fileURL.path
        self.projectKind = project.kind == .workspace ? "workspace" : "project"
        self.scheme = scheme
        self.destination = Destination(destination)
        self.startedAt = startedAt
        self.updatedAt = updatedAt
        self.status = status
        self.activityText = activityText
        self.log = log
        self.pid = pid
        self.launchedAt = launchedAt
        self.exitCode = exitCode
        self.errorMessage = errorMessage
    }

    public var isLaunched: Bool {
        launchedAt != nil
    }

    public var isFinished: Bool {
        status != .running
    }
}
