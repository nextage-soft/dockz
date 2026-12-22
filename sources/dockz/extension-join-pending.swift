import AppKit

/// A join change the user made (join, leave, ports) that the VM has not
/// taken yet. The controls that make such changes stay disabled until the
/// extension's next pass that planned with it is done, so a second click
/// (a double-click, or a click while the icon still shows the old state)
/// cannot undo the first one half-way.
///
/// One mechanism for every extension: Tailscale and Cloudflare each call
/// `joinsSettled` when a pass of theirs is done. A pass that never runs (the
/// VM went away, the extension was signed out) cannot hold a control
/// forever: the entry is dropped after `joinPendingGiveUp`.
extension ExtensionStore {
    static let joinPendingGiveUp: TimeInterval = 60

    /// The second click of a double-click on a join control. A pass with
    /// nothing to do in the VM settles in well under a double-click's
    /// interval, so the pending mark alone does not stop it: a toggle
    /// button acts on single clicks only.
    static var isRepeatClick: Bool { (NSApp.currentEvent?.clickCount ?? 1) > 1 }

    private static func pendingKey(_ extensionID: String, _ key: String) -> String { "\(extensionID)|\(key)" }

    func markJoinPending(_ container: ContainerSummary, extensionID: String) {
        pendingJoins[Self.pendingKey(extensionID, ExtensionJoinModel.key(for: container))] = Date()
    }

    func isJoinPending(_ container: ContainerSummary, extensionID: String) -> Bool {
        guard let since = pendingJoins[Self.pendingKey(extensionID, ExtensionJoinModel.key(for: container))]
        else { return false }
        return Date().timeIntervalSince(since) < Self.joinPendingGiveUp
    }

    /// An extension's pass that read the joins at `plannedAt` is done: every
    /// change it saw is applied (or failed, which its card reports). Changes
    /// made after it planned wait for a pass of their own, started now
    /// rather than at the next 20 s tick.
    func joinsSettled(_ extensionID: String, plannedAt: Date) {
        let prefix = "\(extensionID)|"
        let settled = pendingJoins.filter { $0.key.hasPrefix(prefix) && $0.value <= plannedAt }
        if !settled.isEmpty { pendingJoins = pendingJoins.filter { settled[$0.key] == nil } }
        guard pendingJoins.contains(where: { $0.key.hasPrefix(prefix) }) else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.syncJoins() }
    }

    /// Drops entries no pass settled in time, so their controls come back.
    func expireJoinPending() {
        let now = Date()
        let kept = pendingJoins.filter { now.timeIntervalSince($0.value) < Self.joinPendingGiveUp }
        if kept.count != pendingJoins.count { pendingJoins = kept }
    }
}
