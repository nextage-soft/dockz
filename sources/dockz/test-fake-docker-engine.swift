import Foundation

/// A Docker engine on a unix socket for tests: answers from a table by path,
/// one request per connection, and can hold its answers back.
final class FakeDockerEngine {
    let path: String
    private let listener: Int32
    private let lock = NSCondition()
    private var answers: [String: String]
    private var held = false
    private var asked: [String] = []
    /// Every request so far, as "METHOD path?query".
    var requests: [String] {
        lock.lock()
        defer { lock.unlock() }
        return asked
    }

    init(_ answers: [String: String]) {
        self.answers = answers
        // sun_path holds 104 bytes, the temporary folder's path is long.
        path = "/tmp/dockz-fake-\(getpid())-\(UInt32.random(in: 0...UInt32.max)).sock"
        listener = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(path.utf8)) }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        precondition(bound == 0 && listen(listener, 16) == 0, "fake engine: could not listen")
        Thread.detachNewThread { [self] in
            while true {
                let client = accept(listener, nil, nil)
                guard client >= 0 else { return }
                Thread.detachNewThread { self.serve(client) }
            }
        }
    }

    /// While held, requests are read and wait for their answer.
    func hold(_ on: Bool) {
        lock.lock()
        held = on
        lock.broadcast()
        lock.unlock()
    }

    func answer(_ path: String, with body: String?) {
        lock.lock()
        answers[path] = body
        lock.unlock()
    }

    func stop() {
        hold(false)
        shutdown(listener, SHUT_RDWR)
        close(listener)
        unlink(path)
    }

    private func serve(_ client: Int32) {
        defer { close(client) }
        var request = Data(), buffer = [UInt8](repeating: 0, count: 4096)
        while request.range(of: Data("\r\n\r\n".utf8)) == nil {
            let count = read(client, &buffer, buffer.count)
            guard count > 0 else { return }
            request.append(contentsOf: buffer[0..<count])
        }
        let line = String(decoding: request, as: UTF8.self).split(separator: " ")
        let path = line.count > 1 ? String(line[1].split(separator: "?")[0]) : ""
        lock.lock()
        asked.append(line.prefix(2).joined(separator: " "))
        while held { lock.wait() }
        let body = answers.first { path.hasSuffix($0.key) }?.value
        lock.unlock()
        let reply = "HTTP/1.1 \(body == nil ? "500 No" : "200 OK")\r\nContent-Type: application/json\r\n"
            + "Content-Length: \(body?.utf8.count ?? 0)\r\nConnection: close\r\n\r\n\(body ?? "")"
        _ = reply.withCString { write(client, $0, strlen($0)) }
    }
}
