import ArgumentParser
import Foundation
import OrchardCore

struct XcodebuildCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "xcodebuild",
        abstract: "Run xcodebuild in the DerivedData and compilation cache that `run` uses, without launching anything.",
        discussion: "Put `orchard` in front of the xcodebuild command you already have."
    )

    @Argument(parsing: .captureForPassthrough, help: "xcodebuild's arguments, unchanged.")
    var arguments: [String] = []

    func run() async throws {
        let directory = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        let status = try await XcodebuildPassthrough.run(
            arguments: arguments, directory: directory,
            message: { FileHandle.standardError.write(Data("orchard: \($0)".utf8)) },
            execute: Self.execute
        )
        if status != 0 { throw ExitCode(status) }
    }

    /// Stays the parent instead of exec'ing: the locks must outlive the build but
    /// not leak into processes that xcodebuild leaves behind.
    private static func execute(_ arguments: [String]) async throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcodebuild")
        process.arguments = arguments
        let sources = [SIGINT, SIGTERM, SIGHUP].map { number in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
            source.setEventHandler { if process.isRunning { kill(process.processIdentifier, number) } }
            source.resume()
            return source
        }
        defer {
            for source in sources {
                source.cancel()
                signal(Int32(source.handle), SIG_DFL)
            }
        }
        return try await withCheckedThrowingContinuation { continuation in
            process.terminationHandler = {
                let status = $0.terminationStatus
                continuation.resume(returning: $0.terminationReason == .uncaughtSignal ? 128 + status : status)
            }
            do { try process.run() } catch { continuation.resume(throwing: error) }
        }
    }
}
