import Foundation

/// Runs a script in the guest from a separate process (a CLI subcommand),
/// through the running app's debug-shell.sock. The app bridges each
/// connection on that socket to the guest shell on vsock 2378, so the
/// protocol is GuestShellRunner's: the base64 line in, the fenced output
/// back. Only for tools run by hand: the app itself talks vsock directly.
enum DebugSocketShellRunner {
    /// The socket of the running app. Its data root can be moved (Settings),
    /// and that choice is in the app's defaults domain, which a `swift run`
    /// binary (no bundle id) does not read: asked for by name here.
    static func defaultSocketPath() -> String {
        let own = DockzPaths().debugShellSocket.path
        if FileManager.default.fileExists(atPath: own) { return own }
        if let root = UserDefaults(suiteName: "com.nextagesoft.dockz")?.string(forKey: "dockz.storageRoot"),
           !root.isEmpty {
            return DockzPaths(baseDirectory: URL(fileURLWithPath: root, isDirectory: true)).debugShellSocket.path
        }
        return own
    }

    /// The script's output, or nil when the socket or the guest did not
    /// answer within `timeout`.
    static func run(_ script: String, socketPath: String, timeout: TimeInterval = 30) -> String? {
        guard let stream = try? UnixSocketConnector.open(path: socketPath) else { return nil }
        defer { stream.close() }
        let deadline = Date().addingTimeInterval(timeout)
        guard GuestShellRunner.writeAll(stream.fileDescriptor, Array(GuestShellRunner.command(for: script).utf8),
                                        deadline: deadline) else { return nil }
        return GuestShellRunner.collectOutput(fd: stream.fileDescriptor, deadline: deadline)
    }
}
