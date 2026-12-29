# Orchard — Internal Notes

User-facing documentation lives in `README.md` (English) and `README.ja.md` (Japanese). This file holds internal behavior details and guidance for coding agents.

Orchard is a command-line tool. It is intentionally repository-agnostic: usage automatically registers repositories, and Orchard discovers Xcode projects and git worktrees inside them. Do not add assumptions tied to any specific repository.

## Build And Run Details

Builds are handled by `BuildRunService`.

- Build:
  - `xcodebuild <project args> -scheme <scheme> -destination <destination> build`
  - Orchard intentionally does not pass `-derivedDataPath`.
  - This lets `xcodebuild` use the standard Xcode DerivedData location, so it can share cache behavior with normal Xcode builds.
- xcslot build (`XcslotBuilder`): used instead of the plain build when an `xcslot` executable is found (`ORCHARD_XCSLOT=0` disables; an absolute path selects one; otherwise `PATH`, then `/opt/homebrew/bin` and `/usr/local/bin`) and the project root is inside a git work tree.
  - `xcslot xcodebuild --products-to <products> <project args> -scheme <scheme> -destination <destination> build`, run from the project root through the same streaming runner, so `stop`/SIGTERM reach xcslot, which forwards them to xcodebuild.
  - `<products>` is `~/Library/Caches/Orchard/Products-v1/<key of destination id>`: xcslot copies the build's `Build/Products` there, because slot products are only valid until the slot's next build. Keyed by destination because one run per destination is enforced. Each xcslot build first removes other destinations' directories unused for seven days. Device cleanup also removes directories whose destination is neither an existing Simulator nor a live run.
  - The `-derivedDataPath` is then xcslot's slot, not Orchard's; Orchard itself still never passes it. No `-clonedSourcePackagesDirPath` is passed for this build (the slot keeps its own warm SourcePackages), and `SourcePackageCache` is not used at all on the xcslot path: the worktree never resolves packages.
  - Build settings come from `xcslot xcodebuild <project args> -scheme <scheme> -destination <destination> -showBuildSettings -json` (no `--products-to`), run as the tracked process so `stop` reaches it; stdout goes to a temporary file, not the log. It may land in another slot than the build; only the path relative to `BUILD_DIR` is used.
  - The app is `XcodeBuildSettings.runnableApp(inProducts:scheme:launchTarget:)`: `TARGET_BUILD_DIR` re-rooted from `BUILD_DIR` into `<products>`. A single `.app` entry is used as is; with several, the entry whose `TARGET_NAME` is the scheme's Run target (`XcodeSchemeFile`, from the `.xcscheme` `LaunchAction`), or else the scheme name. No match is an error; the products directory is never scanned, because it keeps other configurations' leftovers.
  - Scheme listing (`XcodeService.schemes`) also goes through the slot: `xcodebuild -list` rejects `-derivedDataPath`, so it is `xcslot run -- /bin/sh -c 'xcodebuild … -clonedSourcePackagesDirPath "${XCSLOT_DERIVED_DATA:?}/SourcePackages" -list -json'` with the project path relative to the project root (`run` does not rewrite arguments).
  - `CompilationCache.slotBuildSettings` adds the shared compilation cache on Xcode 27+ (`ORCHARD_COMPILATION_CACHE=0` disables). Compile commands run in the project directory even for package targets, and app targets read package headers from DerivedData, so both the source root and DerivedData must be prefix-mapped; missing either costs most hits. The plain build does not get these settings, because it shares DerivedData with Xcode and differing settings would make them rebuild each other's products.
  - `orchard xcodebuild` (`XcodebuildPassthrough`) must pass exactly the settings of the xcslot build for the same reason: they share slots.
  - xcslot failures are never retried as a plain build; the error carries the last `xcslot:` lines from its stderr.
- Build product lookup (plain build):
  - `xcodebuild ... -showBuildSettings -json`
  - `XcodeBuildSettings.firstRunnableApp` finds the first `.app` with a bundle identifier.
- Simulator install/launch:
  - `xcrun simctl boot <udid>`
  - `xcrun simctl install <udid> <app>`
  - `xcrun simctl launch --terminate-running-process --console <udid> <bundle id>`
- Device install/launch:
  - `xcrun devicectl device --quiet install app --device <id> <app>`
  - `xcrun devicectl device --quiet process launch --device <id> --terminate-existing --console <bundle id>`
  - A locked device is not a failure: `DeviceLockDetector` classifies the command's output tail, and install/launch retry every 3 seconds (indefinitely) while reporting `Waiting for device unlock`. `orchard stop`, Ctrl-C, and `--timeout` are the ways out.
- Stop:
  - Always terminates the launched app, not only the local build process.
  - Simulator stop uses `simctl terminate`.
  - Device stop resolves the installed app URL and running process IDs through `devicectl device info apps/processes`, then terminates matching processes.

`--console` keeps the launch process attached after the app starts. This is why a run stays `running` after the build is already done.

## Run Lifecycle

See `README.md` for the user-facing reference. Internal details:

- By default `run` runs attached: it resolves the worktree/scheme/destination, builds and launches in-process, streams the app's console to stdout, and blocks until the app exits.
- `--delegate` resolves (and prepares a `--branch-simulator` destination) in the calling process, then re-executes the same arguments plus hidden `--run-id <id> --resolved-run <json> --quiet` as a new session (`posix_spawn` + `POSIX_SPAWN_SETSID`, stdio on `/dev/null`) and returns once that run's record exists. `--resolved-run` carries the resolved worktree/scheme/destination (`ResolvedRun`), so the child does not repeat discovery, scheme listing and Simulator preparation. The run therefore survives the calling shell or agent task. Exit code reflects delegation (`0` delegated, `2` not found, `3` ambiguous, `4` the child did not start).
- Every run writes a `RunRecord` to `~/Library/Application Support/Orchard/runs/<id>.json` with the owning PID. `orchard runs` reads them; `orchard stop <id>` sends `SIGTERM` to the owner and waits for it to exit.
- `SIGTERM` (from `stop` or a superseding run) tears down the launched app and exits `0` as `stopped`, so a background task does not see a crash. `SIGINT` does the same teardown and exits `130`.
- One run per destination: starting a run on a destination stops and removes any existing run there.
- `runs` marks `running` records whose owner process is gone as `stopped`, prunes finished records after 24h, and drops records whose project file no longer exists.
- Record state:
  - Build progress is represented by non-empty `activityText`; it is `Launching` while the launch command runs.
  - `running` with an empty `activityText` means the app launch was confirmed and the console is attached; `launchedAt` is set at the same moment. Callers poll for exactly this, so keep it stable.
  - Launch is confirmed by `BuildRunService`'s `launched` callback: on a Simulator, the first stdout from `simctl launch` (its `<bundle id>: <pid>` line; stderr does not count); on a device, the first bridged stdout from `devicectl` or a main-executable app PID absent from the baseline taken before launch (`devicectl` prints nothing for apps that do not write to stdout). Without a baseline there is no PID polling.
  - Streamed commands run with `NSUnbufferedIO=YES`. Without it simctl block-buffers its stdout into the pipe and the pid line only arrives when the launch command exits.
  - Output flushed by a launch command that is being stopped is not a launch; `launchedAt` stays unset after a stop is requested.
  - A terminal record has `status` (`completed`/`failed`/`stopped`) and `exitCode`; a failure also has `errorMessage`.
- Directory precedence: `--dir` → `ORCHARD_DIRS` → current project/repository → auto-registered repositories plus `configuredDirectoryPaths` from the `dev.codex.Orchard` defaults domain.
- `RepositoryRegistry` uses canonical Git common-directory identity, relative project locations, atomic per-repository records and process locks. Registration happens before scheme/build/Simulator work and has no opt-out. `list branches`/destinations/runs remain read-only. Discovery metadata must not replace artifact ownership history. Identical registration does not rewrite files.

## Discovery Model

1. Usage registers a project; `configuredDirectoryPaths` may add scan directories.
2. `WorktreeContextResolver` merges configured-directory discovery with registered repositories.
3. It finds git repositories.
4. For each repository, it runs `git worktree list --porcelain`.
5. It creates one `WorktreeContext` per worktree.
6. It discovers `.xcworkspace` or `.xcodeproj`, including relative nested project locations recorded by usage.

Fallback scanning also checks `.worktrees` and `.claude/worktrees`.

## Source Map

- `Sources/OrchardCLI/`
  - `OrchardCLI.swift`: `@main` root command, shared `--dir`/`--json` options and directory resolution, JSON output.
  - `RunCommand.swift`: `run` subcommand and exit-code mapping.
  - `RunsCommand.swift` / `StopCommand.swift`: follow and stop runs through the run store.
  - `ListCommand.swift`: `list branches|schemes|destinations`.
  - `SimulatorCommand.swift`: `simulator base|ensure`.
  - `XcodebuildCommand.swift`: `xcodebuild`, replacing itself with the caller's xcodebuild command in the slots.
  - `DeviceUseCommand.swift`: `device-use`, wrapping an external command in a device activity lease.
  - `CleanupCommand.swift`: `cleanup` and the hidden `cleanup-worker` (`--devices-only` drains `CleanupInvocation`).
  - `CLIEnvironment.swift`: fetching, delegation, build-log wiring, signal/timeout handling, NDJSON events, run records.
- `Sources/OrchardCore/WorktreeContext.swift`
  - Worktree and configured-directory discovery.
- `Sources/OrchardCore/ProjectDetector.swift`
  - Finds `.xcworkspace` or `.xcodeproj`.
- `Sources/OrchardCore/GitService.swift`
  - Git root/branch/worktree calls.
- `Sources/OrchardCore/XcodeService.swift`
  - Schemes, destinations, build settings.
- `Sources/OrchardCore/SourcePackageCache.swift`
  - APFS-cloned SPM templates, per-project process locks, path rebasing, and bounded immutable snapshots. On the plain (non-xcslot) path, `schemes`, build and buildSettings must keep the same package arguments. The lease ends before app launch/console attachment. Cleanup also prunes templates unused for 30 days (template mtime is last use) and repository caches left empty.
- `Sources/OrchardCore/BuildRunService.swift`
  - Build/install/launch/stop implementation.
- `Sources/OrchardCore/XcslotBuilder.swift`
  - xcslot lookup, `--products-to` directory and argv for the optional xcslot build, build settings and scheme listing.
- `Sources/OrchardCore/XcodeSchemeFile.swift`
  - Reads a scheme's Run target from its `.xcscheme`, to pick the app when the build settings list several.
- `Sources/OrchardCore/DeviceLockDetector.swift`
  - Classifies a failed `devicectl` command's output as "device is locked".
- `Sources/OrchardCore/XcodeModels.swift`
  - Shared model types.
- `Sources/OrchardCore/SelectionResolver.swift`
  - Resolves human-readable branch/scheme/destination names to model objects (staged fuzzy matching).
- `Sources/OrchardCore/AppConfiguration.swift`
  - Defaults domain and keys.
- `Sources/OrchardCore/SimSlimService.swift`
  - Slims a run's Simulator with simslim, leaving `simslimExceptCategories` (default `store`) enabled. `data/.simslim-applied` records the applied list as `except=<sorted,ids>`; a different list re-slims on the next run, which reboots the Simulator. An empty marker is a legacy one and means `store,widgets`.
- `Sources/OrchardCore/RunRecord.swift` / `RunStore.swift`
  - Serializable run snapshot and the on-disk store (`Application Support/Orchard/runs/`).
- `Scripts/install.sh`
  - Builds a release binary and installs it as `~/.local/bin/orchard` (override with `ORCHARD_INSTALL_DIR`).

## Development Commands

```bash
swift test
Scripts/install.sh
```

Install by rename so running delegated runs keep their old binary.

## Release

Users install from the `kyoya1123/homebrew-tap` formula (`Formula/orchard.rb`), which builds the tag's source tarball with `swift build --disable-sandbox` (SwiftPM's own sandbox fails inside Homebrew's). Prebuilt binaries are deliberately not shipped, since they would need signing and notarization.

Versions follow SemVer, still `0.x` (breaking CLI or JSON output changes bump the minor). `orchardVersion` in `Sources/OrchardCLI/Version.swift` is what `orchard --version` prints and the formula test checks; bump it on main in its own commit before releasing.

`Scripts/release.sh <version>` releases a clean `origin/main` whose `orchardVersion` matches: runs `swift test`, pushes tag `v<version>`, creates the GitHub Release, then rewrites the formula's `url`/`sha256` in the tap and pushes it. The sha256 must come from GitHub's tag tarball; a local `git archive` hashes differently. The formula test only runs `orchard --help`, because `list`/`runs`/`simulator`/`run` schedule a detached cleanup worker.

## Notes For Future Agents

- Keep Orchard generic. Do not add repository-specific assumptions.
- If changing build performance behavior, remember that omitting `-derivedDataPath` is intentional to share standard Xcode DerivedData.
- After changes, run `swift test`, then `Scripts/install.sh`.

## Simulator base ownership

- `SimulatorBaseService` exclusively owns the private `SimulatorBases-v1/devices` device set and its manifest, including the `clones` registry of default-set branch Simulators it cloned or adopted from exact UDID/name ownership records.
- `simulator base`, `simulator ensure`, and `run --branch-simulator` share the same process lock and service. `Scripts/ios-run.sh` delegates creation to that service. `run --destination` re-resolves an owned destination through `prepareManagedDestination`.
- A base has system apps only and is initialized by boot/bootstatus/shutdown. Do not install user apps, apply SimSlim, or run it as a build destination.
- Bases coexist per device type and runtime. Replacement must finish initialization and any requested clone before pruning an older registered base of the same target. Recheck identity and installed apps; a booted obsolete base is shut down first. Unknown or modified devices are preserved.
- A clone is obsolete only when its recorded runtime build differs for the same device type and runtime. Xcode build or simctl path changes keep it. A booted obsolete clone is reused until it is shut down; only shut-down ones are deleted, after the device lease is free. Legacy clones without a recorded configuration are never obsolete.
- Latest means installed compatible iOS plus newest iPhone hardware generation, preferring regular Pro within that generation; explicit configuration wins. Runtime support comes from simctl's per-runtime list first, then the device's min/max range; missing metadata is unsupported. No Xcode/runtime downloads.

## Background artifact collection

- `ArtifactActivity` records worktree ownership and holds shared process leases through build/install. Release before console attachment; console lifetime must not pin an orphan Simulator.
- `ArtifactCleanup` deletes only attributable DerivedData and named branch Simulators when the owner directory is absent or the latest activity is old enough. Never infer simulator ownership from a branch-shaped name. Standard devices/private bases, exclusions and modified package checkouts remain protected.
- Age reasons apply to Shutdown Simulators only. A Booted Simulator is shut down by its UDID and collected only when every owner worktree is missing, or every existing owner is merged (`allOwnersMerged`, checked before the age reason in `simulatorReason`) and a known last use is older than `bootedMergedGrace` (1 hour). A running `RunRecord` with a live pid on that UDID (`activeRuns`) keeps it unless every such run belongs to an owner project and every owner HEAD reached the cached base off its first-parent line (`ownCommitsMerged`): a fresh worktree with no commits counts as merged, and a fast-forward merge is indistinguishable from it. A squashed HEAD (`contentMerged`: not an ancestor, but one of the last `squashSearchLimit` first-parent base commits changed every file the branch changed and `git merge-tree --write-tree <commit> <head>` yields that commit's own tree) is never on that line, so it counts as its own commits merged. The tip is not compared directly: once the merged files change again it conflicts. Those runs are then stopped like `orchard stop` (`stopRun`: SIGTERM after checking the pid is `orchard`, then a 60s wait) before the shutdown; an unconfirmed stop reports `run-stop-unconfirmed`. A failed guard reports `booted-or-transitioning`. Otherwise a Booted Simulator is shut down as `idle` when it is an `idleCandidate`: known last use older than `bootedIdleGrace` (30 minutes), not every owner merged, and no `recentInput`. That reads the device's own log (`simctl spawn <udid> log show --last 30m`) for backboardd's `com.apple.BackBoard` `TouchEvents` and `EventDelivery` entries, which every touch and key event writes; UI automation and manual use leave no other usage metadata. CPU time is not a substitute: a looping video or animation keeps it rising with nobody at the device. An unreadable log counts as input. Attached runs on the device are stopped first (`stopRuns`); an unconfirmed stop preserves it. The stop is not a deletion; the Shutdown rules apply afterwards. External use is judged after that shutdown (a booted device's own system processes always hold its data open). Only the device's data directory (as configured and resolved, because `lsof` reports real paths) counts as use: a worktree stays the working directory of agent sessions and daemons such as `adb` for days, and the main checkout contains every nested worktree.
- When every existing owner worktree is a worktree root with another branch checked out (`branchSwitched`), a Booted Simulator is only shut down, and a Shutdown one is deleted as `branch-switched` regardless of age, like AVDs. Detached HEADs and Git errors are never a switch.
- Before deleting a Shutdown Simulator, processes still running from its data directory are orphans (no `launchd_sim`); they are terminated, and the device is preserved if any survive. `deviceProcesses` matches both the device set path and its resolved path, because `ps` reports real paths when the device set is a symlink.
- `DeviceWindowCloser` closes a removed device's standalone compact Device Hub window through Accessibility. Device Hub titles it `<name> – <iOS|iPadOS> <version>` by device family, without a device-specific runtime suffix. It keeps a deleted device's window open, so same-titled windows are all closed once no other existing device shares the title, and none are closed while one does. Window closing is best effort: a failure (no permission, tabs, ambiguity) is reported as `window-left-open` and never blocks shutdown or deletion, because otherwise nothing could be collected without the permission. A deleted device whose window was left open keeps its record, so the next pass retries the close as below.
- A recorded Simulator whose UDID is gone was deleted outside Orchard (a direct `simctl delete`), so its window was never closed. Once no existing device has its name, every `<name> – *` window is closed and the record is removed; a close failure keeps the record for the next pass.
- Before `run` opens `devices://device/open?id=<UDID>`, `DeviceWindowCloser.unhide` unhides Device Hub and `DeviceWindowCloser.restoreMinimized` un-minimizes that device's window. Device Hub otherwise opens a second window for the same device (whenever the app is hidden, or the window is minimized), and two same-titled windows make the closer refuse as ambiguous.
- `DeviceActivity` receipts (`device-use/`) count as Simulator use; an unreadable receipt counts as current use.
- `AVDCleanup` deletes only AVDs whose directory contains an `orchard-owner.json` marker written by the tool that created them, when the marked worktree is missing (stop and delete), or when the marker's `branch` is no longer checked out there, including a detached HEAD outside a rebase/bisect/cherry-pick/revert (stop and delete). Like Simulators, a Shutdown AVD is also deleted when its marked branch is merged into the cached `origin/HEAD` (`merged`: a clean linked worktree root on that branch, which is not the default branch, whose HEAD is an ancestor of it or `contentMerged` into it) and the marker's `lastUsedAt` is over an hour old (tools mark before launching, and a fresh worktree counts as merged), or when its last use is over a day old. A Booted one is stopped and deleted for a merge only when its own commits reached the base off the first-parent line and it was unused for an hour, because Orchard has no run records for emulators. Last use is the marker's `lastUsedAt` or the newest mtime among the `.avd` directory's entries (the emulator writes its images until shutdown); without `lastUsedAt` age never applies. Orchard never creates, launches or adopts AVDs, and never infers AVD ownership from names, launch parameters or launch directories. Markers without `branch` only get the missing-worktree and age rules.
- `cleanup-worker` is a hidden CLI entry point spawned independently at utility QoS, without nice. Background QoS or nice 20 starved it under heavy load while it held its exclusive locks. Do not set a process-wide I/O throttle: it is inherited by the commands cleanup waits on (simctl, ADB, avdmanager, git, ps, lsof), which all run at utility QoS because background QoS made each take seconds under load and makes their bounded IPC time out. Its exclusive worker lock prevents overlaps; per-project/device exclusive try-locks skip active operations. DerivedData is moved aside under the lock before slow deletion.
- `run`, `list`, `runs` and `simulator` call `BackgroundCleanup.request()` from `OrchardCLI.main()`: a durable `CleanupInvocation` request plus a `cleanup-worker --devices-only` pass over recorded Simulators and marked AVDs without repository discovery. Help and `cleanup` never schedule an apply pass. Activity begin/finish still schedules the full collection. `BackgroundCleanup` spawns on the caller's thread (no background-QoS hop, which stalled every command for seconds under load) and skips the spawn while the worker lock (`--devices-only`, probed after enqueue) or `cleanup.lock` (full) is held. That skip loses the full collection, so the drain runs one itself when `full-pass.json` is over an hour old (`fullPassIsDue`), and it waits `passInterval` between passes: a caller polling `orchard runs` otherwise keeps `cleanup.lock` held permanently.
- The DerivedData root and the AVD home may be symlinks (for example to an external volume). Resolve them before enumerating: `contentsOfDirectory(at:)` fails on a symlink URL. Symlinks inside it are still skipped.
- Test cleanup with injected paths and simulated commands.
