import AppKit

/// Newer DockZ releases: tells about them, and installs one when the user
/// says so, never by itself, because it stops the VMs. Where this copy cannot
/// replace itself the user gets the release page instead.
///
/// One anonymous request to GitHub when the app opens and once a day, which
/// the user can turn off. "Check now" works either way.
@MainActor
final class AppUpdateStore: ObservableObject {
    nonisolated static let id = "dockz"
    private static let enabledKey = "dockz.updates.check"
    private static let recordKey = "dockz.updates.record"

    @Published private(set) var enabled: Bool
    @Published private(set) var record: UpdateRecord?
    /// What came of the last "Check now".
    @Published private(set) var message: String?
    @Published private(set) var checking = false
    /// How much of an update is downloaded, nil while none is under way.
    @Published private(set) var progress: Double?
    /// Ready to be swapped in as soon as DockZ quits.
    private(set) var prepared: String?

    /// What updating needs from the app, replaced in tests.
    struct Installer {
        /// Why this copy cannot replace itself.
        var obstacle: () -> String?
        /// Work that quitting now would cut short.
        var busy: () -> String?
        var confirm: (_ version: String) -> Bool
        /// Blocking, off the main thread.
        var prepare: (_ version: String, _ progress: @escaping (Double) -> Void) throws -> Void
        var quit: () -> Void
        var discard: () -> Void
        var openPage: (URL) -> Void
        /// An alert: whoever pressed Update may not be looking at Settings.
        var tell: (_ title: String, _ why: String) -> Void
    }
    var installer: Installer?

    var notify: (_ title: String, _ body: String) -> Void = { _, _ in }
    private let installed: String
    private let defaults: UserDefaults
    private let latest: () throws -> String
    private let checker = UpdateChecker()

    init(installed: String = AppInfo.version, defaults: UserDefaults = .standard,
         latest: @escaping () throws -> String = AppUpdateStore.fetchLatest) {
        self.installed = installed
        self.defaults = defaults
        self.latest = latest
        enabled = defaults.object(forKey: Self.enabledKey) as? Bool ?? true
        record = defaults.data(forKey: Self.recordKey).flatMap { try? JSONDecoder().decode(UpdateRecord.self, from: $0) }
        checker.subjects = { [weak self] in
            guard let self, self.enabled || self.checking else { return [] }
            return [.init(id: Self.id, latest: self.latest)]
        }
        checker.found = { [weak self] _, version in self?.found(version) }
        checker.failed = { [weak self] _, error in self?.failed(error) }
    }

    /// A newer release than this copy, nil when there is none known.
    var available: String? { record?.decision(installed: installed, autoUpdate: false).available }

    /// For places the user did not ask in: nothing once checks are off.
    var offered: String? { enabled ? available : nil }

    func start() { checker.start() }

    func setEnabled(_ on: Bool) {
        guard on != enabled else { return }
        enabled = on
        defaults.set(on, forKey: Self.enabledKey)
        if on { checker.check(force: true) }
    }

    func checkNow() {
        guard !checking else { return }
        checking = true
        message = nil
        checker.check(force: true)
    }

    func openReleasePage() {
        guard let version = available, let url = Self.releasePage(version) else { return }
        installer?.openPage(url)
    }

    // MARK: - Installing

    var canInstall: Bool { installer.map { $0.obstacle() == nil } ?? false }

    /// Every "update" control leads here.
    func update() {
        guard let version = available, let installer, progress == nil, prepared == nil else { return }
        guard installer.obstacle() == nil else { return openReleasePage() }
        if let busy = installer.busy() { return notInstalled(version, busy) }
        guard installer.confirm(version) else { return }
        message = nil
        progress = 0
        HostLog.write("update: getting DockZ \(version), installed \(installed)")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result {
                try installer.prepare(version) { part in
                    DispatchQueue.main.async { if self?.progress != nil { self?.progress = part } }
                }
            }
            DispatchQueue.main.async { self?.finishedPreparing(version, result) }
        }
    }

    private func finishedPreparing(_ version: String, _ result: Result<Void, Error>) {
        progress = nil
        switch result {
        case .failure(let error):
            notInstalled(version, error.localizedDescription)
        case .success:
            // Something may have begun during the download.
            if let busy = installer?.busy() {
                installer?.discard()
                return notInstalled(version, busy)
            }
            prepared = version
            installer?.quit()
        }
    }

    /// DockZ was asked to quit for the update and did not.
    func quitCancelled() {
        guard prepared != nil else { return }
        prepared = nil
        installer?.discard()
        message = "The update was cancelled because DockZ did not quit."
    }

    /// Told at once, and kept in Settings.
    func notInstalled(_ version: String, _ why: String) {
        message = why
        HostLog.write("update: DockZ \(version) not installed: \(why)")
        installer?.tell("DockZ \(version) was not installed", why)
    }

    /// The version named did not start here and this one was put back.
    func undone(_ version: String) {
        if record?.latest == version {
            record?.failed = version
            saveRecord()
        }
        notInstalled(version, "It did not start on this Mac, so DockZ \(installed) was put back. Your containers and settings are untouched.")
    }

    private func saveRecord() {
        defaults.set(try? JSONEncoder().encode(record), forKey: Self.recordKey)
    }

    private func found(_ version: String) {
        if checking {
            checking = false
            message = UpdateRecord.isNewer(version, than: installed) ? nil : "You have the latest version."
        }
        var record = self.record ?? UpdateRecord(latest: version)
        record.latest = version
        // Turned off while the question was under way: known, not announced.
        if enabled, record.decision(installed: installed, autoUpdate: false).notify {
            record.notified = version
            notify("DockZ \(version) is available", "You have \(installed). Click to update.")
        }
        guard record != self.record else { return }
        self.record = record
        saveRecord()
    }

    private func failed(_ error: Error) {
        guard checking else { return }
        checking = false
        message = error.localizedDescription
    }

    // MARK: - GitHub

    /// Latest published release: GitHub leaves out drafts and pre-releases.
    nonisolated static func fetchLatest() throws -> String {
        try parseLatest(ExtensionCatalog.fetch(
            URL(string: "https://api.github.com/repos/\(AppInfo.repository)/releases/latest")!, publisher: "GitHub"))
    }

    nonisolated static func parseLatest(_ data: Data) throws -> String {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = json["tag_name"] as? String else { throw ExtensionCatalogError.unreadableIndex("GitHub") }
        let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        guard releasePage(version) != nil else { throw ExtensionCatalogError.unreadableIndex("GitHub") }
        return version
    }

    /// Built here, not taken from the answer: only ever DockZ's own page.
    nonisolated static func releasePage(_ version: String) -> URL? {
        guard ExtensionCatalog.isInstallableVersion(version) else { return nil }
        return URL(string: "\(AppInfo.homepage)/releases/tag/v\(version)")
    }
}
