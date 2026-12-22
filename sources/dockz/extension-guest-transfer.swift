import Foundation
import Virtualization

/// Sends one extension artifact to the guest's receiver on vsock 2381
/// (guest/rootfs/usr/local/bin/dockz-ext-receive): a header line, the
/// bytes, then one answer line. The shell on 2378 is the wrong tool here:
/// it would base64 tens of MB through an interactive shell with a 30 s limit.
enum ExtensionGuestTransfer {
    static let vsockPort: UInt32 = 2381
    static let okMarker = "DOCKZ-EXT-OK"
    static let errorMarker = "DOCKZ-EXT-ERR"

    enum Failure: LocalizedError, Equatable {
        case unreachable
        case rejected(String)
        case noAnswer

        var errorDescription: String? {
            switch self {
            case .unreachable: return "Could not reach the VM's installer. Is the VM running?"
            case .rejected(let why): return "The VM refused the files: \(why)."
            case .noAnswer: return "The VM did not confirm the install in time."
            }
        }
    }

    struct Installed: Equatable {
        let version: String
        let kilobytes: Int
    }

    static func header(extensionID: String, release: ExtensionRelease, size: Int, programs: [String]) -> String {
        "\(extensionID) \(release.version) \(release.sha256) \(size) \(release.format.rawValue) "
            + programs.joined(separator: ",") + "\n"
    }

    static func parseAnswer(_ text: String) -> Result<Installed, Failure> {
        for line in text.split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            if fields.first == okMarker, fields.count >= 3, let kilobytes = Int(fields[2]) {
                return .success(Installed(version: fields[1], kilobytes: kilobytes))
            }
            if fields.first == errorMarker {
                return .failure(.rejected(fields.dropFirst().joined(separator: " ")))
            }
        }
        return .failure(.noAnswer)
    }

    /// Time allowed for a transfer: a fixed part for connecting and the
    /// guest's unpack and checksum, plus 2 MB/s. Measured vsock throughput is
    /// far higher, the margin covers a busy VM.
    static func deadline(forBytes size: Int, from now: Date = Date()) -> Date {
        now.addingTimeInterval(60 + Double(size) / 2_000_000)
    }

    /// Blocking: call it off the main thread. Retries the connect a few times
    /// because the guest sync may be restarting dockz-agent (which owns the
    /// listener) right after the VM boots.
    static func send(file: URL, extensionID: String, release: ExtensionRelease, programs: [String],
                     connect: @escaping DockerAPIClient.VsockConnect) throws -> Installed {
        let data = try Data(contentsOf: file, options: .mappedIfSafe)
        let deadline = deadline(forBytes: data.count)
        let connection = try connectWithRetry(connect)
        defer { connection.close() }
        let fd = connection.fileDescriptor
        let head = Array(header(extensionID: extensionID, release: release, size: data.count,
                                programs: programs).utf8)
        guard GuestShellRunner.writeAll(fd, head, deadline: deadline) else { throw Failure.unreachable }
        let chunk = 1 << 20
        var offset = 0
        while offset < data.count {
            let end = min(offset + chunk, data.count)
            guard GuestShellRunner.writeAll(fd, Array(data[offset..<end]), deadline: deadline) else {
                throw Failure.noAnswer
            }
            offset = end
        }
        return try parseAnswer(readAnswer(fd: fd, deadline: deadline)).get()
    }

    private static func connectWithRetry(_ connect: @escaping DockerAPIClient.VsockConnect,
                                         attempts: Int = 5) throws -> VZVirtioSocketConnection {
        for attempt in 1...attempts {
            let semaphore = DispatchSemaphore(value: 0)
            var connection: VZVirtioSocketConnection?
            connect(vsockPort) { result in
                if case .success(let value) = result { connection = value }
                semaphore.signal()
            }
            if semaphore.wait(timeout: .now() + 10) == .success, let connection { return connection }
            if attempt < attempts { Thread.sleep(forTimeInterval: 2) }
        }
        throw Failure.unreachable
    }

    /// Reads until the receiver closes the connection or the deadline passes.
    private static func readAnswer(fd: Int32, deadline: Date) -> String {
        var collected = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while collected.count < 64 * 1024 {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { break }
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&descriptor, 1, Int32(min(remaining * 1000, Double(Int32.max - 1))) + 1)
            if ready < 0 && errno == EINTR { continue }
            guard ready > 0 else { break }
            let count = read(fd, &buffer, buffer.count)
            if count < 0 && (errno == EINTR || errno == EAGAIN) { continue }
            guard count > 0 else { break }
            collected.append(buffer, count: count)
            if String(decoding: collected, as: UTF8.self).contains("\n") { break }
        }
        return String(decoding: collected, as: UTF8.self)
    }
}
