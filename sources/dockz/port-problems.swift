import Foundation

/// A published port that does not lead to its container on this Mac.
struct PortProblem: Equatable {
    let port: Int
    let isUDP: Bool
    /// The app that has the port, nil when macOS does not tell (another
    /// user's process, or root's).
    let owner: String?
    /// DockZ could not listen at all. Otherwise it does, and the other app
    /// gets what is sent to localhost.
    let blocked: Bool

    var message: String {
        let app = owner ?? "another app"
        return blocked
            ? "Port \(port) is taken by \(app), so this container cannot be reached on it. It works again within seconds once \(app) lets go."
            : "\(app) also listens on port \(port) and gets what is sent to localhost instead of this container."
    }

    /// `failed`: keys like "tcp/8080" that could not be bound.
    static func find(tcp: Set<UInt16>, failed: Set<String>, listeners: [PortListener], ownPID: Int32) -> [PortProblem] {
        func owner(_ port: UInt16, udp: Bool, where matches: (PortListener) -> Bool = { _ in true }) -> PortListener? {
            let on = listeners.filter { $0.port == port && $0.isUDP == udp && matches($0) }
            return on.first { $0.pid != ownPID } ?? on.first
        }
        var problems = failed.compactMap { key -> PortProblem? in
            let parts = key.split(separator: "/")
            guard parts.count == 2, let port = UInt16(parts[1]) else { return nil }
            let udp = parts[0] == "udp"
            return PortProblem(port: Int(port), isUDP: udp, owner: owner(port, udp: udp)?.name, blocked: true)
        }
        // macOS lets one app have 127.0.0.1:5432 while another has *:5432,
        // without an error for either. The specific address wins.
        for port in tcp where !failed.contains("tcp/\(port)") {
            if let other = owner(port, udp: false, where: { $0.pid != ownPID && $0.answersLocalhost }) {
                problems.append(.init(port: Int(port), isUDP: false, owner: other.name, blocked: false))
            }
        }
        return problems.sorted { ($0.port, $0.isUDP ? 1 : 0) < ($1.port, $1.isUDP ? 1 : 0) }
    }
}

/// One socket as `lsof` lists it.
struct PortListener: Equatable {
    let pid: Int32
    let name: String
    let isUDP: Bool
    let address: String
    let port: UInt16

    var answersLocalhost: Bool { ["*", "127.0.0.1", "[::1]"].contains(address) }

    /// Output of `lsof -F pcPn`: a line per field, first letter says which.
    static func parse(_ output: String) -> [PortListener] {
        var found: [PortListener] = [], pid: Int32 = 0, name = "", udp = false
        for line in output.split(separator: "\n") {
            let value = String(line.dropFirst())
            switch line.first {
            case "p": pid = Int32(value) ?? 0
            case "c": name = value
            case "P": udp = value == "UDP"
            case "n":
                guard let colon = value.lastIndex(of: ":"), let port = UInt16(value[value.index(after: colon)...]) else { continue }
                found.append(.init(pid: pid, name: name, isUDP: udp, address: String(value[..<colon]), port: port))
            default: continue
            }
        }
        return found
    }

    /// Blocks until lsof ends: not for the main queue.
    static func lookUp(tcp: [UInt16], udp: [UInt16]) -> [PortListener] {
        var arguments = ["-nP", "+c0", "-FpcPn"]
        if !tcp.isEmpty { arguments += ["-iTCP:" + tcp.map(String.init).joined(separator: ","), "-sTCP:LISTEN"] }
        if !udp.isEmpty { arguments += ["-iUDP:" + udp.map(String.init).joined(separator: ",")] }
        guard !tcp.isEmpty || !udp.isEmpty else { return [] }
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        process.arguments = arguments
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return [] }
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return parse(String(decoding: output, as: UTF8.self))
    }
}

/// Looks for port problems when the ports change and once a minute, since an
/// app can take a port at any time.
@MainActor
final class PortProblemWatch {
    static let interval: TimeInterval = 60

    private(set) var problems: [PortProblem] = []
    var onChange: (() -> Void)?
    private var tcp: Set<UInt16> = []
    private var failed: Set<String> = []
    private var checkedAt: Date?
    private var checking = false
    private let queue = DispatchQueue(label: "com.nextagesoft.dockz.port-problems", qos: .utility)

    func update(tcp: Set<UInt16>? = nil, failed: Set<String>? = nil) {
        let changed = (tcp ?? self.tcp) != self.tcp || (failed ?? self.failed) != self.failed
        self.tcp = tcp ?? self.tcp
        self.failed = failed ?? self.failed
        guard changed || checkedAt.map({ Date().timeIntervalSince($0) >= Self.interval }) ?? true else { return }
        check()
    }

    private func check() {
        guard !checking else { return }
        checking = true
        checkedAt = Date()
        let tcp = tcp, failed = failed
        queue.async {
            let failedUDP = failed.filter { $0.hasPrefix("udp/") }.compactMap { UInt16($0.dropFirst(4)) }
            let found = PortProblem.find(tcp: tcp, failed: failed,
                                         listeners: PortListener.lookUp(tcp: tcp.sorted(), udp: failedUDP), ownPID: getpid())
            DispatchQueue.main.async {
                self.checking = false
                if found != self.problems {
                    self.problems = found
                    self.onChange?()
                }
                // The ports changed while it looked.
                if tcp != self.tcp || failed != self.failed { self.check() }
            }
        }
    }
}
