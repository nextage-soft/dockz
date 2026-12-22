import Darwin
import Foundation

/// Puts the prepared version in place while DockZ quits, and opens it.
///
/// The app swaps the two bundles itself, in one step the file system either
/// does or does not do: there is never a moment without an app. A small
/// helper outlives it, opens the new version and waits for a sign of life. If
/// none comes, it puts the old version back and opens that.
extension AppUpdatePackage {
    /// Written by the new version once it runs.
    private var startedMark: URL { workFolder.appendingPathComponent("started") }
    /// Holds the version that did not start, for the old one to tell about.
    private var undoneMark: URL { workFolder.appendingPathComponent("undone") }
    /// Holds the version that could not be put in place and, below it, why.
    private var refusedMark: URL { workFolder.appendingPathComponent("refused") }

    /// The new version has this long to start, VM not included.
    static let patience = 60

    /// Call it when the app is certain to quit (applicationWillTerminate).
    /// When it fails this version stays and is opened again, to say why.
    func swapAndReopen(version: String, patience: Int = patience) throws {
        guard renamex_np(staged.path, app.path, UInt32(RENAME_SWAP)) == 0 else {
            let failure = Failure.unusable("macOS did not allow it (\(String(cString: strerror(errno))))")
            discard()
            try? FileManager.default.createDirectory(at: workFolder, withIntermediateDirectories: true)
            try? Data("\(version)\n\(failure.localizedDescription)".utf8).write(to: refusedMark)
            try spawnHelper(version: version, patience: 0)
            throw failure
        }
        do {
            try spawnHelper(version: version, patience: patience)
        } catch {
            // Nobody would open the new one or undo it: stay with the old one.
            _ = renamex_np(staged.path, app.path, UInt32(RENAME_SWAP))
            throw error
        }
    }

    /// What an update that just happened left behind.
    enum Outcome: Equatable {
        case none
        case updated
        /// This version was put back because the one named did not start.
        case undone(String)
        /// The version named could not be put in place, and why.
        case refused(String, String)
    }

    /// At launch, once this copy knows it will run.
    func finish() -> Outcome {
        guard FileManager.default.fileExists(atPath: workFolder.path) else { return .none }
        if let version = try? String(contentsOf: undoneMark, encoding: .utf8) {
            discard()
            return .undone(version.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        if let text = try? String(contentsOf: refusedMark, encoding: .utf8) {
            discard()
            let lines = text.split(separator: "\n", maxSplits: 1).map(String.init)
            return .refused(lines.first ?? "?", lines.last ?? "")
        }
        // Prepared, but DockZ was killed before it could be used.
        let other = NSDictionary(contentsOf: staged.appendingPathComponent("Contents/Info.plist"))?["CFBundleShortVersionString"] as? String
        guard let other, UpdateRecord.isNewer(installedVersion, than: other) else {
            discard()
            return .none
        }
        // The helper sees the mark within a second and leaves. The version
        // before this one goes after that.
        FileManager.default.createFile(atPath: startedMark.path, contents: nil)
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 10) { discard() }
        return .updated
    }

    // MARK: - Helper

    /// $1 PID to wait for, $2 app, $3 work folder, $4 new version, $5 seconds
    /// it has to start (0: nothing was swapped, only open the app again),
    /// $6 program inside the app.
    static let helperScript = #"""
    n=0
    while kill -0 "$1" 2>/dev/null; do
        n=$((n + 1)); [ "$n" -gt 600 ] && exit 1
        sleep 0.2
    done
    launch() {
        for _ in 1 2 3 4 5; do
            /usr/bin/open "$2" && return 0
            sleep 1
        done
        return 1
    }
    launch "$@"
    [ "$5" -eq 0 ] && exit 0
    n=0
    while [ "$n" -lt "$5" ]; do
        # The new version deletes the folder too: gone means it runs.
        [ -e "$3/started" ] || [ ! -d "$3" ] && exit 0
        n=$((n + 1)); sleep 1
    done
    stop() {
        /bin/ps -axo pid=,comm= | while read -r pid program; do
            [ "$program" = "$2/Contents/MacOS/$6" ] && kill "-$signal" "$pid"
        done
    }
    signal=TERM; stop "$@"; sleep 5
    signal=KILL; stop "$@"; sleep 1
    [ -e "$3/started" ] && { launch "$@"; exit 0; }
    mv "$2" "$3/failed" && mv "$3/bundle" "$2" || { [ -e "$2" ] || mv "$3/failed" "$2"; }
    printf '%s\n' "$4" > "$3/undone"
    launch "$@"
    """#

    /// In a session of its own, so it is not ended with the app, and with none
    /// of the app's files open (the data folder's lock above all).
    private func spawnHelper(version: String, patience: Int) throws {
        let program = (NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist"))?["CFBundleExecutable"] as? String) ?? "DockZ"
        let arguments = ["/bin/sh", "-c", Self.helperScript, "dockz-update", String(getpid()), app.path, workFolder.path,
                         version, String(patience), program]
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        for descriptor in 0...2 { posix_spawn_file_actions_addopen(&actions, Int32(descriptor), "/dev/null", O_RDWR, 0) }
        var argv = arguments.map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        var environment = [strdup("PATH=/usr/bin:/bin"), nil]
        defer { environment.forEach { free($0) } }
        var pid: pid_t = 0
        let result = posix_spawn(&pid, "/bin/sh", &actions, &attributes, &argv, &environment)
        guard result == 0 else { throw Failure.unusable(String(cString: strerror(result))) }
    }
}
