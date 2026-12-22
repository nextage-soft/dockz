import Foundation

/// How an extension says it works, asked in the VM. The generic part (its
/// programs run, its service is up) is the same for all of them. What only
/// the extension knows is in its ExtensionHealthSpec.
///
/// A started service proves little: supervise-daemon reports success and
/// keeps restarting a program that dies at once.
struct ExtensionHealthSpec {
    struct Reading: Equatable {
        /// The daemon answers on its own socket or port.
        var answers = false
        /// Connected to its network, as the user set it up.
        var connected = false
        /// Who it is there (node, address): an update must not change it.
        var identity: String?
    }

    /// Prints what `parse` reads. Must not change anything.
    let script: String
    let parse: (String) -> Reading
}

struct ExtensionHealth: Equatable {
    /// The version `current` points at.
    var version: String?
    /// Every program of that version starts.
    var programsRun: Bool
    var service: ExtensionGuestScripts.Status.Service
    var reading = ExtensionHealthSpec.Reading()

    static let marker = "DOCKZ-EXT-HEALTH"

    /// How long a new version gets. Each question is its own short guest
    /// call: one that waits inside the VM would hit the shell's 30 s limit.
    static let patience: TimeInterval = 30
    static let interval: TimeInterval = 2

    static func script(_ definition: ExtensionDefinition) -> String {
        let programs = definition.programs.map(ExtensionGuestScripts.quoted).joined(separator: " ")
        let instance = "dockz-ext.\(definition.id)"
        let waiting = definition.service?.requires.map {
            "[ \"$s\" = stopped ] && [ ! -s \(ExtensionGuestScripts.quoted($0)) ] && s=waiting"
        } ?? ":"
        return """
        d=\(ExtensionGuestScripts.quoted(ExtensionGuestScripts.folder(definition.id))) r=yes s=none
        for p in \(programs); do "$d/current/$p" --version </dev/null >/dev/null 2>&1 || r=no; done
        if [ -e /etc/init.d/\(instance) ]; then
          if rc-service \(instance) status >/dev/null 2>&1; then s=running; else s=stopped; fi
        fi
        \(waiting)
        v=$(readlink "$d/current" 2>/dev/null); v=${v##*/}
        echo "\(marker) $r $s ${v:--}"
        \(definition.health?.script ?? ":")
        """
    }

    /// nil: the VM gave no answer, which says nothing about the extension.
    static func parse(_ output: String?, _ definition: ExtensionDefinition) -> ExtensionHealth? {
        guard let output else { return nil }
        for line in output.split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: " ").map(String.init)
            guard fields.count == 4, fields[0] == marker,
                  let service = ExtensionGuestScripts.Status.Service(rawValue: fields[2]) else { continue }
            return ExtensionHealth(version: fields[3] == "-" ? nil : fields[3],
                                   programsRun: fields[1] == "yes", service: service,
                                   reading: definition.health?.parse(output) ?? .init(answers: service == .running))
        }
        return nil
    }

    /// Why this is worse than `before`, nil when it is not. An update is
    /// never blamed for what was already so: not signed in, no internet, a
    /// daemon that was down. `before` nil asks only that it works by itself.
    func problem(comparedTo before: ExtensionHealth?) -> String? {
        guard programsRun else { return "its programs do not run" }
        let wasUp = before.map { $0.service == .running && $0.reading.answers }
        if wasUp ?? (service == .running || service == .stopped) {
            guard service == .running else { return "its service stopped" }
            guard reading.answers else { return "it does not answer" }
        }
        guard let before, before.reading.connected else { return nil }
        guard reading.connected else { return "it did not reconnect" }
        guard reading.identity == before.reading.identity else { return "it came back as a different node" }
        return nil
    }

    enum Verdict: Equatable {
        case healthy
        case unhealthy(String)
        /// The VM stopped answering: neither kept for good nor undone.
        case unknown
    }

    /// Asks until it is fine or time is up. Blocking. `ask` nil = no answer.
    static func wait(comparedTo before: ExtensionHealth?, patience: TimeInterval = patience,
                     interval: TimeInterval = interval, ask: () -> ExtensionHealth?) -> Verdict {
        let deadline = Date().addingTimeInterval(patience)
        while true {
            let problem = ask().map { $0.problem(comparedTo: before) }
            if case .some(.none) = problem { return .healthy }
            if Date() >= deadline {
                if case .some(.some(let why)) = problem { return .unhealthy(why) }
                return .unknown
            }
            Thread.sleep(forTimeInterval: interval)
        }
    }
}
