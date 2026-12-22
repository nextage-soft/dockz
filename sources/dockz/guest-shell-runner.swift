import Foundation
import Virtualization

/// Runs a shell script inside the guest over the vsock debug shell (port
/// 2378, socat EXEC:/bin/sh). The script is base64-encoded to survive the
/// interactive shell, and its output is fenced with markers so prompt noise
/// can be stripped.
enum GuestShellRunner {
    static let shellVsockPort: UInt32 = 2378
    static let beginMarker = "__DOCKZ_BEGIN__"
    static let endMarker = "__DOCKZ_END__"
    static let timeout: TimeInterval = 30
    private static let maxOutput = 4 * 1024 * 1024

    static func run(
        script: String,
        connect: @escaping DockerAPIClient.VsockConnect,
        completion: @escaping (String?) -> Void
    ) {
        connect(shellVsockPort) { result in
            guard case .success(let connection) = result else {
                completion(nil)
                return
            }
            Thread.detachNewThread {
                let fd = connection.fileDescriptor
                let deadline = Date().addingTimeInterval(timeout)
                let output = writeAll(fd, Array(command(for: script).utf8), deadline: deadline)
                    ? collectOutput(fd: fd, deadline: deadline)
                    : nil
                connection.close()
                completion(output)
            }
        }
    }

    /// The line the interactive shell gets: the fenced script, base64 so
    /// no character of it is read by that shell. Also used by the live test
    /// CLI over debug-shell.sock (debug-socket-shell-runner.swift).
    static func command(for script: String) -> String {
        "echo \(Data(fenced(script).utf8).base64EncodedString()) | base64 -d | /bin/sh 2>&1; exit\n"
    }

    /// The script between the markers, in a subshell: an `exit` or `exec` in
    /// it ends only the subshell, so the end marker still prints. Without it
    /// the network check's `exit 0` on success (2026-12-21) cut the end
    /// marker, and every healthy guest read as "no answer".
    static func fenced(_ script: String) -> String {
        "echo \(beginMarker)\n(\n\(script)\n)\necho \(endMarker)\n"
    }

    /// Reads until the end marker, EOF, or `deadline`, and returns what lies
    /// between the markers (nil without both).
    ///
    /// Returns as soon as the end marker arrives instead of waiting for EOF:
    /// anything the script leaves running with the session as its stdio keeps
    /// the socket open (the rootfs sync's delayed service restart did), and a
    /// read waiting for EOF then never returned — the callback never fired and
    /// the thread leaked. poll() bounds every wait, so the deadline holds too.
    static func collectOutput(fd: Int32, deadline: Date) -> String? {
        var collected = Data()
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while collected.count <= maxOutput {
            if let payload = payload(in: collected) { return payload }
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { break }
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&descriptor, 1, Int32(min(remaining * 1000, Double(Int32.max - 1))) + 1)
            if ready < 0 && errno == EINTR { continue }
            guard ready > 0 else { break }
            let count = read(fd, &buffer, buffer.count)
            if count < 0 && (errno == EINTR || errno == EAGAIN) { continue }
            guard count > 0 else { break }
            collected.append(contentsOf: buffer[0..<count])
        }
        return payload(in: collected)
    }

    /// The text between the markers, or nil until both have arrived.
    static func payload(in data: Data) -> String? {
        let text = String(decoding: data, as: UTF8.self)
        guard let beginRange = text.range(of: beginMarker),
              let endRange = text.range(of: endMarker, range: beginRange.upperBound..<text.endIndex) else {
            return nil
        }
        return text[beginRange.upperBound..<endRange.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Writes everything before `deadline`. The command carries whole
    /// scripts (the rootfs sync sends every file) and can be larger than the
    /// socket buffer, so a full buffer waits in poll() instead of retrying in
    /// a spin, and a guest that stops reading can't hold the thread forever.
    static func writeAll(_ fd: Int32, _ bytes: [UInt8], deadline: Date) -> Bool {
        var offset = 0
        while offset < bytes.count {
            let written = bytes[offset...].withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            if written > 0 {
                offset += written
                continue
            }
            guard written < 0, errno == EINTR || errno == EAGAIN else { return false }
            if errno == EINTR { continue }
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { return false }
            var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            let ready = poll(&descriptor, 1, Int32(min(remaining * 1000, Double(Int32.max - 1))) + 1)
            if ready < 0 && errno == EINTR { continue }
            guard ready > 0 else { return false }
        }
        return true
    }
}
