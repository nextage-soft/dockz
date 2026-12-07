import Foundation

/// The one ssh command line DockZ uses to reach a machine: embedded terminal,
/// provisioning, kubeconfig fetch and the smoke test all build it here.
extension MachineSSHKey {
    /// Seconds before a connect gives up. It is passed both to ssh
    /// (ConnectTimeout, for a direct connect) and to `nc -G`, because ssh's
    /// ConnectTimeout does not bound a ProxyCommand. Without either, a poll
    /// against a machine still booting waits out the whole TCP connect timeout.
    static let defaultConnectTimeout = 10

    /// Options, `root@<ip>`, then `remoteCommand`.
    ///
    /// The TCP connection is made by `nc -b <VM interface>`, pinned to the
    /// interface that holds the machine's subnet. Its scoped route survives
    /// when a VPN client or a network change deletes the Mac's global route
    /// to the VM network, which made every ssh to a machine hang. Without an
    /// interface (machine not up yet) ssh connects the usual way.
    static func sshArguments(ip: String, remoteCommand: [String] = [],
                             connectTimeout: Int = defaultConnectTimeout,
                             interface: String? = nil) -> [String] {
        var arguments = [
            "-i", privateKeyURL.path,
            "-o", "StrictHostKeyChecking=no",
            "-o", "UserKnownHostsFile=/dev/null",
            "-o", "LogLevel=ERROR",
            "-o", "ConnectTimeout=\(connectTimeout)",
        ]
        if let interface = interface ?? VMNetworkInterface.hostInterface(forGuestIP: ip)?.name {
            arguments += ["-o", proxyCommand(interface: interface, connectTimeout: connectTimeout)]
        }
        return arguments + ["root@\(ip)"] + remoteCommand
    }

    static func proxyCommand(interface: String, connectTimeout: Int) -> String {
        "ProxyCommand=/usr/bin/nc -b \(interface) -G \(connectTimeout) %h %p"
    }
}
