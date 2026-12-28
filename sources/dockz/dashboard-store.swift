import Foundation
import Combine

/// Observable state behind the dashboard window. All published mutations on
/// the main actor; Docker API calls hop back via DispatchQueue.main.
@MainActor
final class DashboardStore: ObservableObject {
    struct HostActions {
        var restartVM: (DockzSettings) -> Void
        var currentSettings: () -> DockzSettings
        var startVM: () -> Void = {}
        var stopVM: () -> Void = {}
        var storagePath: () -> String = { "~/.dockz" }
        var changeStorage: (URL) -> Void = { _ in }
        var resetStorage: () -> Void = {}
        var snapshots: () -> [DiskSnapshot] = { [] }
        var createSnapshot: (String) -> Void = { _ in }
        var restoreSnapshot: (String) -> Void = { _ in }
        var deleteSnapshot: (String) -> Void = { _ in }
        /// Saves the VM time zone ("" = follow the Mac) and applies it live;
        /// completion carries an error text or nil.
        var applyTimeZone: (String, @escaping (String?) -> Void) -> Void = { _, done in done(nil) }
        /// Saves the network auto-repair switch and applies it live.
        var setNetworkAutoRepair: (Bool) -> Void = { _ in }
    }

    @Published var containers: [ContainerSummary] = []
    @Published var images: [ImageSummary] = []
    @Published var volumes: [VolumeSummary] = []
    @Published var networks: [NetworkSummary] = []
    @Published var busyIDs: Set<String> = []
    /// An operation that failed: a banner that goes by itself.
    @Published var lastError: String?
    /// Something that happened to the whole VM: an alert that waits.
    @Published var engineAlert: String?
    /// Published ports of the local VM that do not lead to their container.
    @Published var portProblems: [PortProblem] = []

    // Detail page state
    @Published var selectedContainer: ContainerSummary?
    @Published var containerDetail: ContainerDetail?
    @Published var containerStats: ContainerStats?
    @Published var detailInspectJSON = ""
    @Published var detailLogs = ""
    @Published var detailTab = 0

    // Engine (daemon.json) state
    @Published var engineConfigText = "{}"
    @Published var engineStatus = ""

    // Base system info (Settings page, read live from the guest)
    @Published var baseSystem: [String: String] = [:]

    // Disk reclaim (fstrim in the guest → APFS hole punch on the host)
    @Published var reclaimBusy = false
    @Published var reclaimResult = ""

    // Clean up (prune images / build cache / …, then reclaim)
    /// What the user is asked to confirm before it is removed.
    @Published var removalPlan: RemovalPlan?
    @Published var cleanupResult = ""

    /// Whether this Mac's Docker VM can be used, pushed by the AppDelegate
    /// the moment it changes (see localEngineChanged). For what belongs to
    /// the VM: Settings, Extensions, the sidebar's VM row.
    @Published private(set) var localEngine: LocalEngineState = .off
    /// Whether the engine the pages show may be asked: the local VM once it
    /// is ready, any other environment always (it answers or fails itself).
    var engineReady: Bool { !environments.isLocal || localEngine.isReady }
    enum EngineList { case containers, images, volumes, networks }
    /// The lists the shown engine has answered with since it was selected or
    /// came up. Until one is in here, its being empty means nothing.
    @Published private(set) var answeredLists: Set<EngineList> = []
    /// Why the shown engine has not answered, when it was asked.
    @Published private(set) var engineProblem: String?
    /// Lists the shown engine was asked for and did not give, while it may
    /// answer everything else (a proxy that allows only some requests).
    @Published private(set) var failedLists: Set<EngineList> = []
    /// Counts the engines shown: an answer that started under an earlier
    /// number belongs to an engine that is gone and is dropped.
    private(set) var engineSession = 0
    /// The same for data of the local VM only, whatever engine is shown.
    private(set) var localSession = 0
    /// daemon.json as last read from the VM, nil while it is not known.
    var loadedEngineConfig: String?

    /// What a page built on `list` shows instead of its contents, or nil.
    func engineCover(for list: EngineList) -> EngineCover? {
        .make(local: environments.isLocal ? localEngine : nil, remoteName: environments.selected?.name,
              answered: answeredLists.contains(list),
              problem: engineProblem ?? (failedLists.contains(list) ? "It did not answer this request." : nil))
    }

    /// Asks again from a cover, which shows that it is asking.
    func retryEngine() {
        engineProblem = nil
        failedLists = []
        refreshAll()
    }

    /// Notes whether the engine gave `list`, and passes it on when it did.
    private func received<T>(_ list: EngineList, _ answer: [T]?) -> [T]? {
        if answer == nil { failedLists.insert(list) } else {
            failedLists.remove(list)
            answeredLists.insert(list)
        }
        return answer
    }

    // Compose stacks
    @Published var stackFiles: [StackEntry] = []
    @Published var composeOutput = ""
    @Published var composeTitle = ""
    @Published var composeRunning = false
    @Published var showComposeOutput = false

    /// Set to steer the dashboard to a section (e.g. Settings… menu item).
    @Published var requestedSection: DashboardRootView.Section?

    struct ImageInspectPayload: Identifiable {
        let id: String
        let title: String
        let json: String
    }
    @Published var imageInspect: ImageInspectPayload?
    @Published var editPayload: EditContainerPayload?
    @Published var duplicatePayload: DuplicatePayload?

    /// The local VM's client and guest shell (set by the AppDelegate). Views
    /// call `apiProvider()` / `shellProvider()`, which follow the selected
    /// environment.
    var localAPIProvider: () -> DockerAPIClient? = { nil }
    var localShellProvider: () -> DockerAPIClient.VsockConnect? = { nil }
    let environments = EnvironmentStore()
    /// `/info` of the engine currently shown (any environment).
    @Published var engineInfo: EngineInfo?

    func apiProvider() -> DockerAPIClient? {
        if let environment = environments.selected { return environments.client(for: environment) }
        return localAPIProvider()
    }

    /// The guest shell exists only for the local VM; remote engines have none.
    func shellProvider() -> DockerAPIClient.VsockConnect? {
        environments.isLocal ? localShellProvider() : nil
    }

    /// " on <environment>" when a remote engine is shown, else "". Appended to
    /// every destructive confirmation so it names the host it will hit.
    var targetSuffix: String {
        environments.selected.map { " on \($0.name)" } ?? ""
    }

    /// Endpoint the docker CLI (compose, exec shells) should target.
    var currentEndpoint: DockerEndpoint {
        environments.selected?.endpoint() ?? .vsock({ _, _ in })
    }

    /// Points every tab at another engine: drop what belongs to the old one
    /// (lists, open detail, monitor baselines) and reload from the new one.
    func switchEnvironment(to id: UUID?) {
        guard id != environments.selectedID else { return }
        // A TLS environment's key is used only after the owner confirms with
        // Touch ID; stay on the current environment until then.
        if let target = environments.environments.first(where: { $0.id == id }), target.kind == .tls,
           !TLSClientKeyVault.shared.isUnlocked(target.id) {
            environments.unlock(target) { [weak self] failure in
                if let failure {
                    self?.lastError = "\(target.name): \(failure)"
                } else {
                    self?.switchEnvironment(to: target.id)
                }
            }
            return
        }
        dropEngineData()
        // Their containers are on the engine being left.
        editPayload = nil
        duplicatePayload = nil
        lastError = nil
        environments.select(id)
        if let environment = environments.selected { environments.check(environment) }
        refreshAll()
    }

    /// Saves an environment's settings. When it is the one shown, its data
    /// came from the old address and goes.
    func saveEnvironment(_ environment: DockerEnvironment) {
        environments.save(environment)
        if environments.selectedID == environment.id {
            dropEngineData()
            refreshAll()
        }
        environments.check(environment)
    }

    // MARK: - Engine state

    /// The local VM's state changed. Leaving "ready" drops everything read
    /// from that engine at once, reaching it loads the pages at once.
    func localEngineChanged(to state: LocalEngineState) {
        guard state != localEngine else { return }
        let wasReady = localEngine.isReady
        localEngine = state
        guard state.isReady != wasReady else { return }
        if !state.isReady {
            dropLocalVMData()
            if environments.isLocal { dropEngineData() }
        } else if environments.isLocal, refreshTimer != nil {
            refreshAll()
        }
        extensions.engineChanged(available: state.isReady)
    }

    /// Everything read from the engine shown until now, in one place for
    /// both ways of losing it: another environment is selected, or the
    /// local VM stops. Text being typed in a form is the user's and stays.
    private func dropEngineData() {
        engineSession += 1
        closeDetail()
        containers = []; images = []; volumes = []; networks = []
        answeredLists = []
        failedLists = []
        engineProblem = nil
        engineInfo = nil
        imageInspect = nil
        busyIDs = []
        cleanupResult = ""
        removalPlan = nil
        monitor.resetForEngineChange()
    }

    /// Everything read from the local VM outside the Docker pages.
    private func dropLocalVMData() {
        localSession += 1
        baseSystem = [:]
        reclaimResult = ""
        engineStatus = ""
        // An edit not applied yet is kept, a plain copy of the file is not.
        if engineConfigText == loadedEngineConfig { engineConfigText = "{}" }
        loadedEngineConfig = nil
    }

    /// A callback for an answer of the engine shown now: it runs on the main
    /// queue, and not at all when another engine is shown by then.
    func fromThisEngine<T>(_ apply: @escaping (DashboardStore, T) -> Void) -> (T) -> Void {
        let session = engineSession
        return { [weak self] value in
            DispatchQueue.main.async {
                guard let self, self.engineSession == session else { return }
                apply(self, value)
            }
        }
    }

    /// The same for an answer of the local VM.
    func fromLocalVM<T>(_ apply: @escaping (DashboardStore, T) -> Void) -> (T) -> Void {
        let session = localSession
        return { [weak self] value in
            DispatchQueue.main.async {
                guard let self, self.localSession == session else { return }
                apply(self, value)
            }
        }
    }

    var hostActions: HostActions?
    let registries = RegistryStore()
    let machineManager = MachineManager()
    let monitor = MonitorStore()
    let appUpdates = AppUpdateStore()
    let vmResources = VMResourceWatch()
    let restartReminder = RestartReminder()
    /// Extensions run in the local Docker VM only.
    lazy var extensions: ExtensionStore = {
        let store = ExtensionStore()
        store.shellProvider = { [weak self] in self?.localShellProvider() }
        store.apiProvider = { [weak self] in self?.localAPIProvider() }
        store.reportRefusal = { [weak self] in
            guard let self else { return }
            self.lastError = self.localEngine.unavailableMessage
        }
        store.showExtensionsPage = { [weak self] in self?.requestedSection = .extensions }
        return store
    }()

    /// X-Registry-Auth for pulling `imageRef`, when a registry is configured.
    func pullAuthHeader(forImageRef imageRef: String) -> String? {
        guard let credentials = registries.credentials(forImageRef: imageRef) else { return nil }
        return RegistryAuth.authHeader(
            username: credentials.entry.username,
            password: credentials.password,
            serverAddress: credentials.entry.dockerServerAddress
        )
    }

    private var refreshTimer: Timer?
    private var activityObserver: NSObjectProtocol?
    private var activityDebounce: Timer?

    // MARK: - Refresh

    /// Safety-net poll. Every API call opens a fresh vsock connection and the
    /// guest kernel's vsock path is where it failed (2026-10-02), so the
    /// local engine refreshes on its Docker events instead; remote engines
    /// have no event stream here and rely on this interval plus refreshes
    /// after DockZ's own actions.
    static let refreshInterval: TimeInterval = 15

    func startAutoRefresh() {
        refreshAll()
        refreshTimer?.invalidate()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: Self.refreshInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshAll() }
        }
        guard activityObserver == nil else { return }
        activityObserver = NotificationCenter.default.addObserver(
            forName: DockerBringupCoordinator.engineActivity, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleActivityRefresh() }
        }
    }

    func stopAutoRefresh() {
        refreshTimer?.invalidate()
        refreshTimer = nil
        activityDebounce?.invalidate()
        if let activityObserver { NotificationCenter.default.removeObserver(activityObserver) }
        activityObserver = nil
    }

    /// Bursts of events (compose up = dozens) collapse into one refresh.
    private func scheduleActivityRefresh() {
        guard environments.isLocal else { return }
        activityDebounce?.invalidate()
        activityDebounce = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.refreshAll() }
        }
    }

    func refreshAll() {
        // No engine: its data went when it left (see dropEngineData).
        guard let api = apiProvider() else { return }
        if selectedContainer != nil { reloadDetail() }
        let gotInfo: ((EngineInfo?, String?)) -> Void = fromThisEngine { store, answer in
            if let info = answer.0, store.engineInfo != info { store.engineInfo = info }
            store.engineProblem = answer.0 == nil ? answer.1 ?? "It did not answer." : nil
        }
        api.engineInfo { gotInfo(($0, $1)) }
        // No answer (dockerd restarting, a link that dropped) keeps what is
        // shown: it does not mean the engine is empty.
        api.listAllContainers(completion: fromThisEngine { store, list in
            guard let list = store.received(.containers, list) else { return }
            if store.containers != list { store.containers = list }
            // Its container is gone (removed or recreated elsewhere).
            if let open = store.selectedContainer, !list.contains(where: { $0.id == open.id }) { store.closeDetail() }
        })
        api.listImages(completion: fromThisEngine { store, list in
            guard let list = store.received(.images, list) else { return }
            if store.images != list { store.images = list }
        })
        api.listVolumes(completion: fromThisEngine { store, list in
            guard let list = store.received(.volumes, list) else { return }
            if store.volumes != list { store.volumes = list }
        })
        api.listNetworks(completion: fromThisEngine { store, list in
            guard let list = store.received(.networks, list) else { return }
            if store.networks != list { store.networks = list }
        })
    }
}
