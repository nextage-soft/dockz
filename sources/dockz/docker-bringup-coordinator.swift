import Foundation

/// After the VM reaches .running, this coordinator brings up the docker side:
/// unix-socket bridge, readiness polling, docker context, guest IP resolution,
/// event stream and port-forward reconciliation.
@MainActor
final class DockerBringupCoordinator {
    private let vm: VMController
    private let paths: DockzPaths
    private var bridge: DockerSocketBridge?
    private var debugShellBridge: DockerSocketBridge?
    private var api: DockerAPIClient?
    private let forwarder: PortForwarder
    private var pingTimer: Timer?
    /// When the ping now waiting for an answer was sent. The vsock request
    /// has no timeout of its own, so one that never answers stops counting
    /// after `pingGiveUp` and the next tick asks again.
    private var pingSentAt: Date?
    private var reconcileTimer: Timer?
    private var reconcileDebounce: Timer?
    private var stopped = false
    /// When bring-up began (the VM was already running), so the log shows how
    /// long the engine took to answer on each start.
    private var startedAt = Date()

    private(set) var dockerReady = false
    private(set) var guestIP: String?
    var apiClient: DockerAPIClient? { dockerReady ? api : nil }
    private(set) var forwardedPorts: [UInt16] = []
    private let portWatch = PortProblemWatch()
    var portProblems: [PortProblem] { portWatch.problems }
    /// Every container of the engine, each time they are read. Not called
    /// once the VM is on its way down.
    var onContainers: (([ContainerSummary]) -> Void)?
    /// Set when part of the bring-up failed in a way the user must see.
    private(set) var setupError: String?
    var onUpdate: (() -> Void)?

    init(vm: VMController, paths: DockzPaths) {
        self.vm = vm
        self.paths = paths
        forwarder = PortForwarder(connectVsock: vm.vsockConnector())
    }

    func start() {
        startedAt = Date()
        let connect = vm.vsockConnector()
        api = DockerAPIClient(endpoint: .vsock(connect))

        // Without docker.sock the docker CLI cannot reach the engine even
        // though the dashboard (over vsock) still works, so say so instead of
        // only logging it.
        let bridge = DockerSocketBridge(socketPath: paths.dockerSocket.path, connectVsock: connect)
        do {
            try bridge.start()
            self.bridge = bridge
        } catch {
            setupError = "The docker CLI can't reach DockZ: \(error.localizedDescription)"
            HostLog.write("docker.sock bridge failed: \(error.localizedDescription)")
        }

        // Root shell into the guest for debugging: nc -U <data folder>/debug-shell.sock
        let shellBridge = DockerSocketBridge(socketPath: paths.debugShellSocket.path, vsockPort: 2378, connectVsock: connect)
        do {
            try shellBridge.start()
            debugShellBridge = shellBridge
        } catch {
            HostLog.write("debug-shell.sock bridge failed: \(error.localizedDescription)")
        }

        forwarder.onPortsChanged = { [weak self] ports in
            DispatchQueue.main.async {
                self?.forwardedPorts = ports
                self?.onUpdate?()
            }
        }

        forwarder.onFailuresChanged = { [weak self] failed in
            DispatchQueue.main.async { self?.portWatch.update(failed: failed) }
        }
        portWatch.onChange = { [weak self] in self?.onUpdate?() }

        // The engine answers about 3 s after the guest kernel starts: polling
        // every 2 s added up to 2 s to every VM start. A ping is one vsock
        // round trip, and only one is in flight at a time.
        pingTimer = Timer.scheduledTimer(withTimeInterval: Self.readinessPollInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.pollDockerReady() }
        }
        pollDockerReady()
    }

    func stop() {
        stopped = true
        pingTimer?.invalidate()
        reconcileTimer?.invalidate()
        reconcileDebounce?.invalidate()
        pingTimer = nil
        reconcileTimer = nil
        reconcileDebounce = nil
        bridge?.stop()
        bridge = nil
        debugShellBridge?.stop()
        debugShellBridge = nil
        forwarder.stopAll()
    }

    // MARK: - Readiness

    static let readinessPollInterval: TimeInterval = 0.25
    static let pingGiveUp: TimeInterval = 2

    private func pollDockerReady() {
        guard !stopped, !dockerReady, let api else { return }
        if let sent = pingSentAt, Date().timeIntervalSince(sent) < Self.pingGiveUp { return }
        let sent = Date()
        pingSentAt = sent
        api.ping { [weak self] ok in
            DispatchQueue.main.async {
                guard let self else { return }
                if self.pingSentAt == sent { self.pingSentAt = nil }
                if ok { self.becameReady() }
            }
        }
    }

    private func becameReady() {
        guard !dockerReady, !stopped else { return }
        dockerReady = true
        HostLog.write(String(format: "docker engine answered %.2fs after bring-up began",
                             Date().timeIntervalSince(startedAt)))
        pingTimer?.invalidate()
        pingTimer = nil
        DockerContextInstaller.ensureContext(socketPath: paths.dockerSocket.path)
        resolveGuestIP(attempt: 0)
        startEventStream()
        reconcileTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.reconcilePorts()
                self?.refreshGuestIP()
            }
        }
        reconcilePorts()
        onUpdate?()
    }

    private func resolveGuestIP(attempt: Int) {
        GuestIPResolver.fetch(connect: vm.vsockConnector()) { [weak self] ip in
            DispatchQueue.main.async {
                guard let self, !self.stopped else { return }
                if let ip {
                    self.guestIP = ip
                    self.forwarder.setGuestIP(ip)
                    self.onUpdate?()
                } else if attempt < 15 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                        self.resolveGuestIP(attempt: attempt + 1)
                    }
                }
            }
        }
    }

    /// DHCP can hand the guest a new address (after sleep, or a lease the
    /// vmnet server forgot). UDP forwards and the menu use the IP, so keep it
    /// current instead of trusting the one read at bring-up.
    private func refreshGuestIP() {
        guard dockerReady, !stopped else { return }
        GuestIPResolver.fetch(connect: vm.vsockConnector()) { [weak self] ip in
            DispatchQueue.main.async {
                guard let self, !self.stopped, let ip, ip != self.guestIP else { return }
                HostLog.write("guest IP changed: \(self.guestIP ?? "none") → \(ip)")
                self.guestIP = ip
                self.forwarder.setGuestIP(ip)
                self.onUpdate?()
            }
        }
    }

    // MARK: - Events & ports

    /// Posted on the main queue for every Docker event of the local engine,
    /// so views refresh on change instead of polling.
    static let engineActivity = Notification.Name("DockerBringupCoordinator.engineActivity")

    private func startEventStream() {
        guard !stopped else { return }
        api?.streamEvents(
            onActivity: { [weak self] in
                DispatchQueue.main.async {
                    self?.scheduleReconcile()
                    NotificationCenter.default.post(name: DockerBringupCoordinator.engineActivity, object: nil)
                }
            },
            onClose: { [weak self] in
                DispatchQueue.main.async {
                    guard let self, !self.stopped else { return }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self.startEventStream() }
                }
            }
        )
    }

    private func scheduleReconcile() {
        reconcileDebounce?.invalidate()
        reconcileDebounce = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.reconcilePorts() }
        }
    }

    private func reconcilePorts() {
        guard dockerReady, !stopped else { return }
        api?.containersWithPorts { [weak self] answer in
            guard let answer else { return }
            DispatchQueue.main.async {
                // The guest stops the containers on its way down.
                guard let self, !self.stopped, self.vm.state == .running else { return }
                self.forwarder.sync(tcp: answer.tcp, udp: answer.udp)
                self.portWatch.update(tcp: Set(answer.tcp.keys))
                self.onContainers?(answer.all)
            }
        }
    }
}
