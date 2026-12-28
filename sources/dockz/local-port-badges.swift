import SwiftUI

/// A container's published ports on this Mac. A click opens the browser for
/// one that speaks HTTP and copies the address of any other (a database).
struct LocalPortBadges: View {
    let container: ContainerSummary
    var problems: [PortProblem] = []

    var body: some View {
        ForEach(container.publicTCPPorts, id: \.self) { port in
            PortBadge(port: port, problem: problems.first { $0.port == port && !$0.isUDP })
        }
        // UDP ports have nothing to open, so they show only when they fail.
        ForEach(container.publicUDPPorts, id: \.self) { port in
            if let problem = problems.first(where: { $0.port == port && $0.isUDP }) {
                PortBadge(port: port, problem: problem)
            }
        }
    }
}

private struct PortBadge: View {
    let port: Int
    let problem: PortProblem?
    @State private var copied = false
    @State private var asking = false

    private var address: String { "localhost:" + String(port) }

    var body: some View {
        let color: Color = problem == nil ? .blue : .red
        Button(action: openOrCopy) {
            // String(port), not \(port): SwiftUI Text localizes Int
            // interpolation (5432 would render as "5.432").
            Label(copied ? "Copied" : title, systemImage: problem == nil ? "network" : "exclamationmark.triangle.fill")
                .font(.caption2.weight(.medium))
                .lineLimit(1)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(Capsule().fill(color.opacity(0.14)))
                .foregroundStyle(color)
        }
        .buttonStyle(.plain)
        .disabled(asking)
        .contextMenu {
            Button("Copy \(address)", action: copy)
            if problem?.isUDP != true { Button("Open in Browser") { open("http") } }
        }
        .help(problem?.message ?? "\(address): opens a web page, copies the address of anything else")
    }

    private var title: String {
        guard let problem else { return ":" + String(port) }
        return ":" + String(port) + (problem.owner.map { " used by \($0)" } ?? " in use")
    }

    private func openOrCopy() {
        // The other app would answer, not the container.
        guard problem == nil else { return copy() }
        asking = true
        LocalPortProbe.ask(port: UInt16(clamping: port)) { answer in
            asking = false
            switch answer {
            case .web(let scheme): open(scheme)
            case .other: copy()
            }
        }
    }

    private func open(_ scheme: String) {
        if let url = URL(string: "\(scheme)://\(address)") { NSWorkspace.shared.open(url) }
    }

    private func copy() {
        copyToPasteboard(address)
        copied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
    }
}

/// Asks a local port whether it speaks HTTP. Only on a click: a stray request
/// is an error line in a database's log, so nothing is probed ahead of time.
enum LocalPortProbe {
    enum Answer: Equatable { case web(scheme: String), other }

    /// A web server that needs longer (one compiling its first page) counts
    /// as web: databases answer a request they do not understand at once.
    static let timeout: TimeInterval = 2

    static func ask(port: UInt16, completion: @escaping (Answer) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let answer = read(speak(to: port))
            DispatchQueue.main.async { completion(answer) }
        }
    }

    /// `reply`: what came back, empty when it closed the connection, nil when
    /// it said nothing in time.
    static func read(_ reply: Data?) -> Answer {
        guard let reply else { return .web(scheme: "http") }
        // A TLS alert record, or a web server saying it wants HTTPS here.
        if reply.starts(with: [0x15, 0x03]) { return .web(scheme: "https") }
        guard reply.starts(with: Data("HTTP/".utf8)) else { return .other }
        let text = String(decoding: reply, as: UTF8.self)
        let refusesPlain = text.prefix(16).contains(" 400") && text.uppercased().contains("HTTPS")
        return .web(scheme: refusesPlain ? "https" : "http")
    }

    private static func speak(to port: UInt16) -> Data? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return Data() }
        defer { close(fd) }
        var on: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard connected == 0 else { return Data() }
        let request = "GET / HTTP/1.1\r\nHost: localhost:\(port)\r\nConnection: close\r\n\r\n"
        _ = request.withCString { write(fd, $0, strlen($0)) }
        var reply = Data(), buffer = [UInt8](repeating: 0, count: 2048)
        let deadline = Date().addingTimeInterval(timeout)
        while reply.count < 2048 {
            var wait = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let left = Int32(max(0, deadline.timeIntervalSinceNow) * 1000)
            guard poll(&wait, 1, left) > 0 else { return reply.isEmpty ? nil : reply }
            let count = Darwin.read(fd, &buffer, buffer.count)
            guard count > 0 else { return reply }
            reply.append(contentsOf: buffer[0..<count])
        }
        return reply
    }
}
