import ArgumentParser
import Foundation
import OrchardCore

struct XcodebuildCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "xcodebuild",
        abstract: "Run xcodebuild in the slots and compilation cache that `run` uses, without launching anything.",
        discussion: "Put `orchard` in front of the xcodebuild command you already have. Without xcslot it runs plain xcodebuild."
    )

    @Argument(parsing: .captureForPassthrough, help: "xcodebuild's arguments, unchanged.")
    var arguments: [String] = []

    func run() async throws {
        let directory = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        let command = await XcodebuildPassthrough.resolve(arguments: arguments, directory: directory)
        // Replacing this process leaves signals, stdio and the exit code to the build.
        var argv = ([command.executableURL.path] + command.arguments).map { strdup($0) }
        argv.append(nil)
        execv(command.executableURL.path, argv)
        throw ValidationError("\(command.executableURL.path): \(String(cString: strerror(errno)))")
    }
}
