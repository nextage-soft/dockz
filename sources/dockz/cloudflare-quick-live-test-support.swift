import Foundation

/// The live test's helpers (the steps are in cloudflare-quick-live-test.swift):
/// fetching a trycloudflare address from the Mac without its resolver, a
/// tiny HTTP server in the VM, and the timed report.
extension CloudflareQuickLiveTest {
    /// What one fetch from the Mac got.
    struct Fetch {
        let status: Int?
        let body: String
        let error: String?

        func serves(_ token: String) -> Bool { status == 200 && body.contains(token) }
        var summary: String { status.map { "HTTP \($0)" } ?? "error: \(error ?? "no answer")" }
    }

    /// Runs a program, stdout and stderr together, killed after `timeout`.
    static func runProcess(_ path: String, _ arguments: [String], timeout: TimeInterval) -> (code: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        do { try process.run() } catch { return (-1, "\(path): \(error.localizedDescription)") }
        // Read while it runs: a full pipe would block the program.
        var data = Data()
        let reader = DispatchQueue(label: "live-test-read")
        let read = DispatchSemaphore(value: 0)
        reader.async {
            data = pipe.fileHandleForReading.readDataToEndOfFile()
            read.signal()
        }
        if finished.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            finished.wait()
        }
        read.wait()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    /// The address's IPv4, asked of trycloudflare.com's own name servers:
    /// the Mac's resolver (and a public one) would keep a "no such host"
    /// from a lookup made too early (see cloudflare-quick-url-check.swift).
    static func resolve(_ host: String) -> String? {
        for server in CloudflareQuickTunnels.resolvers {
            let answer = runProcess("/usr/bin/dig", ["+short", "+time=2", "+tries=1", host, "@\(server)"], timeout: 6)
            let address = answer.output.split(whereSeparator: \.isNewline).map(String.init)
                .first { VMNetworkInterface.parseIPv4($0) != nil }
            if let address { return address }
        }
        return nil
    }

    /// GET https://<host>/ at `address`, the Mac's resolver never asked.
    static func fetch(_ host: String, at address: String) -> Fetch {
        let marker = "\n__LIVE_STATUS__"
        let result = runProcess("/usr/bin/curl", ["-sS", "-m", "3", "--resolve", "\(host):443:\(address)",
                                                  "-w", "\(marker)%{http_code}", "https://\(host)/"], timeout: 6)
        guard let range = result.output.range(of: marker, options: .backwards) else {
            return Fetch(status: nil, body: "", error: result.output.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        let status = Int(result.output[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines))
        let body = String(result.output[..<range.lowerBound])
        guard result.code == 0, let status, status != 0 else {
            return Fetch(status: nil, body: body, error: body.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return Fetch(status: status, body: body, error: nil)
    }

    /// A one-file HTTP server in the VM: socat runs this script per
    /// connection. It reads the request up to its blank line (closing
    /// before reading it can reset the connection), then answers `token`.
    static func serverScript(token: String) -> String {
        """
        while IFS= read -r l; do l=${l%$(printf '\\r')}; [ -z "$l" ] && break; done
        b=\(ExtensionGuestScripts.quoted(token))
        printf 'HTTP/1.1 200 OK\\r\\nContent-Type: text/plain\\r\\nContent-Length: %s\\r\\nConnection: close\\r\\n\\r\\n%s' "${#b}" "$b"
        """
    }

    /// Writes and starts server `index` on 127.0.0.1:`port`, its pidfile in
    /// the live test's folder (so stopAllScript ends it), then fetches it
    /// once from inside the VM.
    static func startServerScript(index: Int, port: Int, token: String) -> String {
        let q = ExtensionGuestScripts.quoted
        let dir = layout.directory
        let script = "\(dir)/server-\(index).sh"
        let command = "socat \(q("TCP-LISTEN:\(port),bind=127.0.0.1,fork,reuseaddr")) \(q("SYSTEM:sh \(script)"))"
        return """
        mkdir -p \(q(dir))
        printf '%s\\n' \(q(serverScript(token: token))) > \(q(script))
        \(ExtensionGuestScripts.startDetached(command, pidfile: "\(dir)/server-\(index).pid", log: "\(dir)/server-\(index).log"))
        r=; i=0; while [ $i -lt 20 ]; do
          r=$(wget -q -T 2 -O - http://127.0.0.1:\(port)/ 2>/dev/null) && break
          sleep 0.1; i=$((i+1))
        done
        echo "LIVE-SERVER $r"
        """
    }

    /// One timed result for the summary.
    struct Result {
        let name: String
        let ok: Bool
        let seconds: TimeInterval?
        let detail: String

        var line: String {
            let time = seconds.map { String(format: "%6.2f s", $0) } ?? "        "
            return "\(ok ? "PASS" : "FAIL")  \(time)  \(name)\(detail.isEmpty ? "" : " (\(detail))")"
        }
    }

    static func seconds(since start: Date) -> TimeInterval { Date().timeIntervalSince(start) }
}
