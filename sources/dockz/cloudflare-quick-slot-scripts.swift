import Foundation

/// Shell lines that start and stop Quick slots (see cloudflare-quick-slots.swift
/// for the files). Every process starts with startDetached and stops by its
/// pidfile, never by name: the VM may run other cloudflared or socat.
/// Names, ports and targets are checked before they reach a line (a check
/// that fails gives no line), and quoted in it.
extension CloudflareQuickTunnels {
    private static func file(_ layout: Layout, _ slot: String, _ part: String) -> String {
        "\(layout.directory)/\(slot).\(part)"
    }

    private static func isSafe(_ relay: Relay, _ layout: Layout) -> Bool {
        layout.isSafe && isHexName(relay.slot) && layout.relayPorts.contains(relay.relayPort) && isSafe(relay.tunnel)
    }

    /// Everything a pass changes, stops first: a stopped relay frees its
    /// port before anything starts.
    static func applyScript(_ plan: Plan, layout: Layout = .app) -> String {
        (plan.stop.map { stopSlotScript($0, layout: layout) }
            + plan.orphans.map { stopOrphanScript($0, layout: layout) }
            + plan.stopRelays.map { stopRelayScript($0, layout: layout) }
            + plan.relays.map { relayScript($0, layout: layout) }
            + plan.assign.map { assignScript($0, layout: layout) }
            + plan.start.map { startSlotScript($0, layout: layout) })
            .filter { !$0.isEmpty }.joined(separator: "\n")
    }

    /// A new tunnel to 127.0.0.1:<relay port>. With a Tunnel it is assigned
    /// before cloudflared starts and its relay starts with it. HOME is the
    /// slot folder: no cert.pem or config.yml from elsewhere can turn the
    /// process into something other than a quick tunnel.
    static func startSlotScript(_ slot: NewSlot, layout: Layout = .app) -> String {
        guard layout.isSafe, isHexName(slot.name), layout.relayPorts.contains(slot.relayPort),
              slot.tunnel.map(isSafe) ?? true else { return "" }
        let q = ExtensionGuestScripts.quoted
        let origin = origin(port: slot.relayPort, https: slot.https)
        var command = "\(q(CloudflareExtension.program)) tunnel --no-autoupdate --url \(q(origin))"
        // The relay passes TLS through: cloudflared talks TLS to the
        // container's own certificate, which names the container, not
        // 127.0.0.1, and is often self-signed.
        if slot.https { command += " --no-tls-verify" }
        var lines = [
            "mkdir -p \(q(layout.directory))",
            "rm -f \(q(file(layout, slot.name, "tunnel.log")))",
            "printf '%s' \(q(origin)) > \(q(file(layout, slot.name, "origin")))",
        ]
        if let tunnel = slot.tunnel {
            lines.append(assignScript(Relay(slot: slot.name, relayPort: slot.relayPort, tunnel: tunnel), layout: layout))
        }
        lines.append(ExtensionGuestScripts.startDetached(command, pidfile: file(layout, slot.name, "tunnel.pid"),
                                                         log: file(layout, slot.name, "tunnel.log"),
                                                         home: layout.directory))
        return lines.joined(separator: "\n")
    }

    /// Hands a slot to a port: `.assigned` first, then the relay. Cut
    /// short between the two, the next pass sees an assigned slot without
    /// a relay and starts the relay, never a spare that served someone.
    static func assignScript(_ relay: Relay, layout: Layout = .app) -> String {
        guard isSafe(relay, layout) else { return "" }
        let q = ExtensionGuestScripts.quoted
        return "printf '%s' \(q(relay.tunnel.name)) > \(q(file(layout, relay.slot, "assigned")))\n"
            + relayScript(relay, layout: layout)
    }

    /// (Re)starts a slot's relay to its container: the old one and the
    /// connections it holds go first, then socat listens on loopback only.
    static func relayScript(_ relay: Relay, layout: Layout = .app) -> String {
        guard isSafe(relay, layout) else { return "" }
        let q = ExtensionGuestScripts.quoted
        let pidfile = file(layout, relay.slot, "relay.pid")
        let target = relay.tunnel.relayTarget
        let command = "socat \(q("TCP-LISTEN:\(relay.relayPort),bind=127.0.0.1,fork,reuseaddr")) \(q("TCP:\(target)"))"
        return """
        \(ExtensionGuestScripts.killGroupByPidfile(pidfile, wait: true))
        printf '%s' \(q(target)) > \(q(file(layout, relay.slot, "relay-target")))
        if command -v socat >/dev/null 2>&1; then
          \(ExtensionGuestScripts.startDetached(command, pidfile: pidfile, log: file(layout, relay.slot, "relay.log")))
        else echo \(noSocatMarker); fi
        """
    }

    /// Stops a held slot's relay and forgets its target, the tunnel stays:
    /// the next pass that serves the port again starts a relay.
    static func stopRelayScript(_ slot: String, layout: Layout = .app) -> String {
        guard layout.isSafe, isHexName(slot) else { return "" }
        let q = ExtensionGuestScripts.quoted
        return "\(ExtensionGuestScripts.killGroupByPidfile(file(layout, slot, "relay.pid")))\n"
            + "rm -f \(q(file(layout, slot, "relay-target"))) \(q(file(layout, slot, "relay.log")))"
    }

    /// Stops a slot's tunnel and relay and deletes its files.
    static func stopSlotScript(_ slot: String, layout: Layout = .app) -> String {
        guard layout.isSafe, isHexName(slot) else { return "" }
        let q = ExtensionGuestScripts.quoted
        return "\(ExtensionGuestScripts.killByPidfile(file(layout, slot, "tunnel.pid")))\n"
            + "\(ExtensionGuestScripts.killGroupByPidfile(file(layout, slot, "relay.pid")))\n"
            + "rm -f \(q("\(layout.directory)/\(slot)")).*"
    }

    /// Stops a process whose pidfile belongs to no slot, and the files
    /// named like it (an older DockZ kept `.target` and `.log` beside it).
    static func stopOrphanScript(_ pidfile: String, layout: Layout = .app) -> String {
        let stem = String(pidfile.dropLast(4))
        guard layout.isSafe, pidfile.hasSuffix(".pid"), !stem.isEmpty, !pidfile.contains("/"),
              !pidfile.contains("..") else { return "" }
        let q = ExtensionGuestScripts.quoted
        return "\(ExtensionGuestScripts.killGroupByPidfile("\(layout.directory)/\(pidfile)"))\n"
            + "rm -f \(q("\(layout.directory)/\(stem)")).*"
    }

    /// Every quick process, by its pidfile, then every file: switching
    /// modes, signing out and removing the extension (which does not reach
    /// /run) all use it.
    static func stopAllScript(_ layout: Layout = .app) -> String {
        guard layout.isSafe else { return "" }
        let folder = ExtensionGuestScripts.quoted(layout.directory)
        return """
        for f in \(folder)/*.pid; do
          [ -e "$f" ] || continue
          \(ExtensionGuestScripts.killGroupByPidfile(word: "\"$f\""))
        done
        rm -f \(folder)/*
        """
    }
}
