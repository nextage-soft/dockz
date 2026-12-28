import Foundation

/// Asks every running VM on a timer what it has left, window open or not, and
/// keeps the warnings the window and the menu show (the rules are in
/// vm-resource-pressure.swift).
@MainActor
final class VMResourceWatch: ObservableObject {
    struct Target {
        let name: String
        let isDockerVM: Bool
        let connect: DockerAPIClient.VsockConnect
    }

    /// One short shell command per VM. Containers that fill a VM faster than
    /// this can still get there before the warning.
    static let interval: TimeInterval = 30
    /// An answer still missing after this long is not waited for any more.
    /// Longer than GuestShellRunner.timeout, so asks do not pile up in a
    /// guest that hangs.
    static let answerDeadline: TimeInterval = 90

    @Published private(set) var warnings: [VMResourceWarning] = []
    /// (title, body) of a new warning.
    var notify: (String, String) -> Void = { _, _ in }

    private struct Followed {
        let id = UUID()
        let isDockerVM: Bool
        var tracker = VMResourceTracker()
        var readAt: TimeInterval?
        var askedAt: TimeInterval?
    }

    typealias Ask = (Target, @escaping (MonitorParse.GuestSnapshot?) -> Void) -> Void

    private var followed: [String: Followed] = [:]
    private var targets: () -> [Target] = { [] }
    private var timer: Timer?
    private let ask: Ask
    private let now: () -> TimeInterval

    init(ask: @escaping Ask = VMResourceWatch.askGuest,
         now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.ask = ask
        self.now = now
    }

    nonisolated static func askGuest(_ target: Target, _ answer: @escaping (MonitorParse.GuestSnapshot?) -> Void) {
        GuestShellRunner.run(script: MonitorParse.guestScript, connect: target.connect) { output in
            DispatchQueue.main.async { answer(output.flatMap(MonitorParse.guestSnapshot(from:))) }
        }
    }

    func start(targets: @escaping () -> [Target]) {
        self.targets = targets
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: Self.interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.check() }
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    func check() {
        let running = targets()
        forgetStopped(running)
        for target in running {
            var vm = followed[target.name] ?? Followed(isDockerVM: target.isDockerVM)
            if let askedAt = vm.askedAt, now() - askedAt < Self.answerDeadline { continue }
            vm.askedAt = now()
            followed[target.name] = vm
            let id = vm.id
            ask(target) { [weak self] snapshot in
                MainActor.assumeIsolated { self?.answered(target.name, id: id, snapshot) }
            }
        }
    }

    /// Also called when a VM changes state, so a warning goes with its VM.
    func forgetStopped() { forgetStopped(targets()) }

    private func forgetStopped(_ running: [Target]) {
        let names = Set(running.map(\.name))
        guard followed.keys.contains(where: { !names.contains($0) }) else { return }
        followed = followed.filter { names.contains($0.key) }
        publish()
    }

    private func answered(_ name: String, id: UUID, _ snapshot: MonitorParse.GuestSnapshot?) {
        // Asked before the VM stopped: it says nothing about the next boot.
        guard var vm = followed[name], vm.id == id else { return }
        vm.askedAt = nil
        guard let snapshot else {
            followed[name] = vm
            return
        }
        let reading = VMResourceReading(snapshot)
        let changes = vm.tracker.record(reading)
        vm.readAt = now()
        followed[name] = vm
        publish()
        for change in changes {
            switch change {
            case .low(let resource):
                HostLog.write("resources: \(name) is low on \(resource.label) (\(reading.text))")
                if let warning = warnings.first(where: { $0.vmName == name && $0.resource == resource }) {
                    notify(warning.title, warning.body)
                }
            case .recovered(let resource):
                HostLog.write("resources: \(name) has enough \(resource.label) again (\(reading.text))")
            }
        }
    }

    private func publish() {
        let current = followed.sorted { $0.key < $1.key }.flatMap { name, vm in
            VMResource.allCases.compactMap { resource -> VMResourceWarning? in
                vm.tracker.low[resource].map {
                    VMResourceWarning(vmName: name, isDockerVM: vm.isDockerVM, resource: resource, amount: $0)
                }
            }
        }
        if current != warnings { warnings = current }
    }

    // MARK: - After a hang

    /// For the log when a VM stops answering: what it had left, and when.
    func lastReading(of name: String) -> String {
        guard let vm = followed[name], let last = vm.tracker.last, let readAt = vm.readAt else { return "no reading" }
        return "\(last.text), read \(Int(now() - readAt)) s before"
    }

    /// For the user: what was low then. It is a hint, not the proven cause.
    func lowBeforeHang(_ name: String) -> String? {
        let low = warnings.filter { $0.vmName == name }
        guard !low.isEmpty else { return nil }
        let what = low.map { "\($0.resource.label) (\($0.amount.text))" }.joined(separator: " and ")
        return "At the last check the VM was low on \(what). " + low.map(\.advice).joined(separator: " ")
    }
}
