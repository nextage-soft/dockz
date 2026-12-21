import AppKit
import Network

/// Keeps every running VM's NAT network carrying traffic (the Docker VM and
/// Alpine machines alike). When the Mac's network changes, it wakes, every
/// two minutes, or Virtualization drops an attachment, each VM checks that
/// it reaches the outside (vm-network-egress-check.swift). A VM that cannot
/// while the Mac can gets a fresh NAT attachment — no VM restart, containers
/// keep running. Every verdict change and repair goes to host.log, so the
/// next "containers have no internet" report explains itself.
@MainActor
final class VMNetworkWatchdog {
    struct Target {
        let name: String
        let connect: DockerAPIClient.VsockConnect
        /// Swaps in a new NAT attachment; completion gets whether it took.
        let reattach: (@escaping (Bool) -> Void) -> Void
    }

    enum Reason: String {
        case networkChanged = "Mac network changed"
        case wake = "Mac woke"
        case periodic = "periodic check"
        case attachmentLost = "network attachment lost"
        case enabled = "auto-repair turned on"
    }

    /// One `nc` per VM, and the Mac-side check only when the guest fails: a
    /// two-minute bound on how long a missed network event leaves a VM offline.
    static let periodicInterval: TimeInterval = 120
    /// The primary interface flapped three times in 90 s after the wake on
    /// 2026-12-17; check once the burst settles rather than on every flap.
    static let settleDelay: TimeInterval = 8
    /// Time for the new vmnet network to come up before checking again.
    static let recheckDelay: TimeInterval = 8

    private let targets: () -> [Target]
    private let isEnabled: () -> Bool
    private var policies: [String: VMNetworkRepairPolicy] = [:]
    private var lastVerdicts: [String: VMNetworkEgressCheck.Verdict] = [:]
    private var inFlight: Set<String> = []
    private var pathMonitor: NWPathMonitor?
    private var lastPathSignature: String?
    private var pendingCheck: DispatchWorkItem?
    private var timer: Timer?
    private var wakeObserver: NSObjectProtocol?

    init(targets: @escaping () -> [Target], isEnabled: @escaping () -> Bool) {
        self.targets = targets
        self.isEnabled = isEnabled
    }

    func start() {
        guard timer == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let signature = Self.signature(of: path)
            DispatchQueue.main.async { self?.pathChanged(signature) }
        }
        monitor.start(queue: DispatchQueue(label: "com.nextagesoft.dockz.network-path"))
        pathMonitor = monitor
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleCheck(.wake) }
        }
        timer = Timer.scheduledTimer(withTimeInterval: Self.periodicInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkAll(.periodic) }
        }
    }

    /// What identifies "the Mac's network" for change detection: reachability
    /// and the interfaces in preference order (the first is the primary).
    nonisolated static func signature(of path: NWPath) -> String {
        "\(path.status) " + path.availableInterfaces.map(\.name).joined(separator: ",")
    }

    private func pathChanged(_ signature: String) {
        defer { lastPathSignature = signature }
        // The first update only reports the network as it is.
        guard let previous = lastPathSignature, previous != signature else { return }
        HostLog.write("network: Mac network changed (\(previous) → \(signature))")
        for name in policies.keys { policies[name]?.networkChanged() }
        scheduleCheck(.networkChanged)
    }

    private func scheduleCheck(_ reason: Reason) {
        pendingCheck?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.checkAll(reason) }
        }
        pendingCheck = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.settleDelay, execute: work)
    }

    func checkAll(_ reason: Reason) {
        guard isEnabled() else { return }
        let current = targets()
        let names = Set(current.map(\.name))
        // Forget VMs that stopped, so a restarted one starts with a clean slate.
        policies = policies.filter { names.contains($0.key) }
        lastVerdicts = lastVerdicts.filter { names.contains($0.key) }
        for target in current { check(target, reason: reason) }
    }

    /// Virtualization dropped a VM's attachment: no point asking the guest.
    func attachmentLost(name: String) {
        guard isEnabled(), let target = targets().first(where: { $0.name == name }) else { return }
        repair(target, reason: .attachmentLost)
    }

    private func check(_ target: Target, reason: Reason) {
        guard !inFlight.contains(target.name) else { return }
        inFlight.insert(target.name)
        measure(target) { [weak self] verdict in
            guard let self else { return }
            self.inFlight.remove(target.name)
            self.record(verdict, for: target.name, reason: reason)
            if verdict == .natBroken { self.repair(target, reason: reason) }
        }
    }

    /// Guest check first, the Mac's own check only when the guest fails.
    private func measure(_ target: Target, completion: @escaping (VMNetworkEgressCheck.Verdict) -> Void) {
        GuestShellRunner.run(script: VMNetworkEgressCheck.script, connect: target.connect) { output in
            let guest = output.flatMap(VMNetworkEgressCheck.parse)
            guard guest == false else {
                let verdict = VMNetworkEgressCheck.verdict(guestReachesOutside: guest, macReachesOutside: true)
                DispatchQueue.main.async { completion(verdict) }
                return
            }
            DispatchQueue.global(qos: .utility).async {
                let mac = VMNetworkEgressCheck.macReachesOutside()
                let verdict = VMNetworkEgressCheck.verdict(guestReachesOutside: false, macReachesOutside: mac)
                DispatchQueue.main.async { completion(verdict) }
            }
        }
    }

    /// Logs verdict changes only: a periodic check must not fill host.log.
    private func record(_ verdict: VMNetworkEgressCheck.Verdict, for name: String, reason: Reason) {
        guard verdict != .unknown else { return }
        let previous = lastVerdicts[name]
        lastVerdicts[name] = verdict
        guard previous != verdict, !(previous == nil && verdict == .healthy) else { return }
        switch verdict {
        case .healthy:
            HostLog.write("network: \(name) reaches the internet again (\(reason.rawValue))")
        case .natBroken:
            HostLog.write("network: \(name) cannot reach the internet but the Mac can (\(reason.rawValue))")
        case .macOffline:
            HostLog.write("network: \(name) and the Mac both cannot reach the internet — nothing to repair (\(reason.rawValue))")
        case .unknown:
            break
        }
    }

    private func repair(_ target: Target, reason: Reason) {
        let now = ProcessInfo.processInfo.systemUptime
        var policy = policies[target.name] ?? VMNetworkRepairPolicy()
        guard policy.allowsRepair(at: now) else {
            if policy.futileRepairs == policy.maxFutileRepairs {
                HostLog.write("network: \(target.name) still offline after \(policy.maxFutileRepairs) re-attaches — waiting for the Mac's network to change")
                policy.recordOutcome(recovered: false) // log this once, not every check
                policies[target.name] = policy
            }
            return
        }
        policy.recordRepair(at: now)
        policies[target.name] = policy
        HostLog.write("network: re-attaching \(target.name)'s NAT network (\(reason.rawValue))")
        target.reattach { [weak self] attached in
            guard attached else {
                HostLog.write("network: \(target.name) refused the new NAT attachment")
                self?.policies[target.name]?.recordOutcome(recovered: false)
                return
            }
            GuestShellRunner.run(script: VMNetworkEgressCheck.renewLeaseScript, connect: target.connect) { _ in }
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.recheckDelay) { [weak self] in
                self?.measure(target) { verdict in
                    guard let self else { return }
                    let recovered = verdict == .healthy
                    self.policies[target.name]?.recordOutcome(recovered: recovered)
                    self.lastVerdicts[target.name] = verdict
                    HostLog.write(recovered
                        ? "network: \(target.name) reaches the internet again after re-attach"
                        : "network: \(target.name) still cannot reach the internet after re-attach (\(verdict))")
                }
            }
        }
    }
}
