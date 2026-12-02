import Foundation

/// Slims simulators with simslim (https://github.com/MobAI-App/simslim) so they
/// boot without unneeded background daemons. Slim state persists in the
/// simulator's own launchd overrides, so slimming runs once per simulator and
/// again only when the categories left enabled change. The marker file records
/// those categories and lives inside the simulator's data directory:
/// `simctl erase` wipes the slim state and the marker together, so the next run
/// re-slims.
public enum SimSlimService {
    /// Daemon categories left enabled. Override with
    /// `defaults write dev.codex.Orchard simslimExceptCategories -array store widgets`.
    /// The default keeps StoreKit (store) testing working. Widgets and Live
    /// Activities stop updating unless `widgets` is added: with it, every booted
    /// simulator keeps chronod and the system widget extensions it launches alive.
    static func exceptCategories() -> [String] {
        AppConfiguration.sharedDefaults()
            .stringArray(forKey: AppConfiguration.Keys.simslimExceptCategories) ?? ["store"]
    }

    /// Markers written before the applied categories were recorded are empty;
    /// every one of them was slimmed with this list.
    static let legacyMarkerCategories = ["store", "widgets"]

    private static let markerPrefix = "except="

    static func markerContents(except: [String]) -> String {
        markerPrefix + Set(except).sorted().joined(separator: ",")
    }

    /// `markerContents` is nil when the simulator has no marker.
    static func needsSlim(markerContents: String?, except: [String]) -> Bool {
        guard let markerContents else { return true }
        let recorded = markerContents.trimmingCharacters(in: .whitespacesAndNewlines)
        let applied = recorded.isEmpty ? Self.markerContents(except: legacyMarkerCategories) : recorded
        return applied != Self.markerContents(except: except)
    }

    static func simslimURL() -> URL? {
        for path in ["/opt/homebrew/bin/simslim", "/usr/local/bin/simslim"]
        where FileManager.default.isExecutableFile(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        return nil
    }

    static func markerURL(udid: String) -> URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
            "Library/Developer/CoreSimulator/Devices/\(udid)/data/.simslim-applied"
        )
    }

    /// Returns a task only when slimming is actually needed (nil when simslim is
    /// not installed or the simulator is already slim with the current
    /// categories). Meant to run concurrently
    /// with the build and be awaited right before boot. A failed slim never fails
    /// the run.
    public static func slimTaskIfNeeded(
        udid: String,
        log: @Sendable @escaping (String) -> Void
    ) -> Task<Void, Never>? {
        let marker = markerURL(udid: udid)
        let except = exceptCategories()
        guard let simslim = simslimURL(),
              needsSlim(markerContents: try? String(contentsOf: marker, encoding: .utf8), except: except)
        else { return nil }

        var arguments = ["on", udid]
        if !except.isEmpty {
            arguments += ["--except", except.joined(separator: ",")]
        }
        return Task.detached {
            log("$ simslim \(arguments.joined(separator: " "))\n")
            do {
                _ = try await ProcessRunner.run(
                    executableURL: simslim,
                    arguments: arguments,
                    currentDirectoryURL: nil
                )
                FileManager.default.createFile(
                    atPath: marker.path,
                    contents: Data(markerContents(except: except).utf8)
                )
                log("simslim: simulator slimmed.\n")
            } catch {
                log("simslim failed; continuing with the stock configuration: \(error.localizedDescription)\n")
            }
        }
    }
}
