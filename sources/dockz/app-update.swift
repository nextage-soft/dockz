import AppKit
import SwiftUI

/// Tells the user about newer DockZ releases. It never downloads or replaces
/// the app: the user gets the release page. DockZ is not notarized, so macOS
/// asks to allow each new copy, and replacing it stops the VM.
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
        if let version = available, let url = Self.releasePage(version) { NSWorkspace.shared.open(url) }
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
            notify("DockZ \(version) is available", "You have \(installed). Click to see what is new and download it.")
        }
        guard record != self.record else { return }
        self.record = record
        defaults.set(try? JSONEncoder().encode(record), forKey: Self.recordKey)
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

/// Next to the version in the window's header, only while there is a newer one.
struct AppUpdateBadge: View {
    @ObservedObject var updates: AppUpdateStore

    var body: some View {
        if let version = updates.offered {
            Button { updates.openReleasePage() } label: {
                Text("\(version) available")
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 8).padding(.vertical, 2)
                    .background(Capsule().fill(Color.accentColor.opacity(0.18)))
                    .foregroundStyle(Color.accentColor)
            }
            .buttonStyle(.plain)
            .help("Open the release page of DockZ \(version)")
        }
    }
}

/// Settings → About.
struct AppUpdateSettingRow: View {
    @ObservedObject var updates: AppUpdateStore

    var body: some View {
        Toggle("Tell me about new versions of DockZ",
               isOn: Binding(get: { updates.enabled }, set: { updates.setEnabled($0) }))
        HStack {
            Text(updates.available.map { "DockZ \($0) is available." } ?? updates.message
                 ?? "Asks GitHub when DockZ opens and once a day. Nothing is downloaded or installed.")
                .font(.caption).foregroundStyle(.secondary)
            Spacer()
            if updates.checking { ProgressView().controlSize(.small) }
            if updates.available != nil {
                Button("Open Release Page") { updates.openReleasePage() }
            }
            Button("Check Now") { updates.checkNow() }.disabled(updates.checking)
        }
    }
}
