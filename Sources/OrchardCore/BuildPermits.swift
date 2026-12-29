import Foundation

/// Caps the builds running at once on this machine across every `orchard` process.
struct BuildPermits: Sendable {
    let directory: URL
    let limit: Int

    init(directory: URL = ArtifactStore().root.appendingPathComponent("locks"), limit: Int = BuildPermits.defaultLimit()) {
        self.directory = directory
        self.limit = limit
    }

    static func defaultLimit(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        processors: Int = ProcessInfo.processInfo.activeProcessorCount
    ) -> Int {
        if let value = environment["ORCHARD_BUILD_LIMIT"].flatMap({ Int($0) }), value > 0 { return value }
        return max(1, processors / 4)
    }

    func acquire(waiting: () -> Void = {}, checkCancellation: () throws -> Void = {}) async throws -> ArtifactLease {
        var announced = false
        while true {
            try Task.checkCancellation()
            try checkCancellation()
            for index in 0..<limit {
                if let lease = try ArtifactLease.tryAcquire(directory.appendingPathComponent("build-permit-\(index).lock")) {
                    return lease
                }
            }
            if !announced {
                waiting()
                announced = true
            }
            try await Task.sleep(for: .milliseconds(200))
        }
    }
}
