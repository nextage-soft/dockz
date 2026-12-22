import Foundation

/// What the VM holds for Quick mode, read in each join pass.
///
/// A slot is one `cloudflared tunnel --url http(s)://127.0.0.1:<relay port>`
/// plus, once it serves a container, a socat relay from that port to the
/// container. Its files in the layout's directory, all named `<slot>.<part>`:
/// - `.origin`: the tunnel's --url (written first, it marks the slot)
/// - `.tunnel.pid`, `.tunnel.log`: cloudflared, its address is in the log
/// - `.assigned`: the Tunnel.name it serves, absent while it is the spare.
///   Kept in the VM so the app learns assignments again after its restart.
/// - `.relay.pid`, `.relay.log`, `.relay-target`: socat and <ip>:<port>
extension CloudflareQuickTunnels {
    static let slotMarker = "DOCKZ-CF-QUICK-SLOT"
    static let urlMarker = "DOCKZ-CF-QUICK-URL"
    static let orphanMarker = "DOCKZ-CF-QUICK-ORPHAN"
    static let noSocatMarker = "DOCKZ-CF-QUICK-NOSOCAT"
    static let listenMarker = "DOCKZ-CF-QUICK-LISTEN"

    struct Slot: Equatable {
        var alive: Bool
        /// The tunnel's origin is https (the relay passes TLS through).
        var https: Bool
        var relayPort: Int
        /// The Tunnel.name it serves, nil for a spare.
        var assigned: String?
        var relayAlive = false
        var relayTarget: String?
        var url: String?
    }

    struct Listing: Equatable {
        var slots: [String: Slot] = [:]
        /// Pidfiles that belong to no slot: processes of an older DockZ
        /// (one tunnel straight at a container) or a slot cut short while
        /// it was written. Stopped by the sync.
        var orphans: [String] = []
        var socatMissing = false
        /// Ports in the relay range something listens on (relays included).
        var listening: Set<Int> = []

        var isEmpty: Bool { slots.isEmpty && orphans.isEmpty }
    }

    /// The tunnel's --url for a relay port.
    static func origin(port: Int, https: Bool) -> String {
        "\(https ? "https" : "http")://127.0.0.1:\(port)"
    }

    static func parseOrigin(_ text: String) -> (https: Bool, port: Int)? {
        for https in [false, true] {
            let prefix = origin(port: 0, https: https).dropLast(1)
            guard text.hasPrefix(prefix), let port = Int(text.dropFirst(prefix.count)), (1...65535).contains(port)
            else { continue }
            return (https, port)
        }
        return nil
    }

    // MARK: - Guest

    /// Lists every slot with its processes' state, assignment, relay target
    /// and the addresses its log names. Then pidfiles of no slot, whether
    /// socat is there, and which relay ports are taken (busybox netstat).
    static func listScript(_ layout: Layout = .app) -> String {
        guard layout.isSafe else { return "" }
        let alive = { (file: String) in ExtensionGuestScripts.aliveByPidfile(word: "\"$b.\(file).pid\"") }
        return """
        d=\(ExtensionGuestScripts.quoted(layout.directory))
        for o in "$d"/*.origin; do
          [ -e "$o" ] || continue
          s=${o##*/}; s=${s%.origin}; b="$d/$s"
          \(alive("tunnel")); t=$a
          \(alive("relay")); r=$a
          g=$(cat "$b.assigned" 2>/dev/null); x=$(cat "$b.relay-target" 2>/dev/null)
          echo "\(slotMarker) $s $t $(cat "$o") ${g:--} $r ${x:--}"
          grep -o 'https://[a-z0-9.-]*trycloudflare\\.com' "$b.tunnel.log" 2>/dev/null | head -n 5 | sed "s|^|\(urlMarker) $s |"
        done
        for f in "$d"/*.pid; do
          [ -e "$f" ] || continue
          n=${f##*/}; s=${n%.pid}; s=${s%.tunnel}; s=${s%.relay}
          case $n in *.tunnel.pid|*.relay.pid) [ -e "$d/$s.origin" ] && continue ;; esac
          echo "\(orphanMarker) $n"
        done
        command -v socat >/dev/null 2>&1 || echo \(noSocatMarker)
        netstat -ltn 2>/dev/null | while read -r x1 x2 x3 l x5; do
          p=${l##*:}; case $p in ''|*[!0-9]*) continue ;; esac
          [ "$p" -ge \(layout.relayPorts.lowerBound) ] && [ "$p" -le \(layout.relayPorts.upperBound) ] && echo "\(listenMarker) $p"
        done
        """
    }

    static func parseList(_ output: String) -> Listing {
        var listing = Listing()
        var found: [String: [String]] = [:]
        for line in output.split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: " ").map(String.init)
            guard let marker = fields.first else { continue }
            switch marker {
            case slotMarker where fields.count == 7:
                let flags: Set<String> = ["0", "1"]
                guard isHexName(fields[1]), flags.contains(fields[2]), flags.contains(fields[5]),
                      let origin = parseOrigin(fields[3]) else { continue }
                let assigned = fields[4] == "-" ? nil : fields[4]
                if let assigned, !isHexName(assigned) { continue }
                let target = fields[6] == "-" ? nil : fields[6]
                if let target, !isSafeHostPort(target) { continue }
                listing.slots[fields[1]] = Slot(alive: fields[2] == "1", https: origin.https, relayPort: origin.port,
                                                assigned: assigned, relayAlive: fields[5] == "1", relayTarget: target)
            case urlMarker where fields.count == 3:
                found[fields[1], default: []].append(fields[2])
            case orphanMarker where fields.count == 2:
                // Stopped by a shell line built from it: plain names only.
                let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789.-_")
                let name = fields[1]
                if name.hasSuffix(".pid"), name.count > 4, !name.hasPrefix("."), !name.contains(".."),
                   name.allSatisfy(allowed.contains) { listing.orphans.append(name) }
            case noSocatMarker:
                listing.socatMissing = true
            case listenMarker where fields.count == 2:
                if let port = Int(fields[1]) { listing.listening.insert(port) }
            default:
                continue
            }
        }
        for (name, lines) in found where listing.slots[name] != nil {
            listing.slots[name]?.url = url(in: lines.joined(separator: "\n"))
        }
        listing.orphans.sort()
        return listing
    }
}
