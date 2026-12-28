import SwiftUI

/// Remembers which containers of the local engine run, so that after the VM
/// (or dockerd) restarts the ones Docker does not bring back can be named.
/// A container the user stopped is not remembered, so it is never named.
@MainActor
final class RestartReminder: ObservableObject {
    struct Known: Codable, Equatable, Identifiable {
        let id: String
        let name: String
    }

    /// Ran before the restart and do not run now.
    @Published private(set) var missing: [Known] = []

    /// Docker starts containers with a restart policy after it answers, one
    /// by one. Not measured: chosen well above the few seconds seen here.
    static let settle: TimeInterval = 15

    private let file: () -> URL
    private var upSince: Date?
    private var settled = false
    private var expected: [Known] = []
    private var running: [Known] = []
    private var saved: [Known]?

    init(file: @escaping () -> URL = { DockzPaths().baseDirectory.appendingPathComponent("running-containers.json") }) {
        self.file = file
    }

    func engineUp(now: Date = Date()) {
        upSince = now
        settled = false
        saved = (try? Data(contentsOf: file())).flatMap { try? JSONDecoder().decode([Known].self, from: $0) }
        expected = saved ?? []
    }

    /// From here on containers stop because the engine does, not the user.
    func engineLeaving() {
        upSince = nil
        missing = []
    }

    /// Every container the local engine has, each time it is read.
    func observe(_ containers: [ContainerSummary], now: Date = Date()) {
        guard let upSince else { return }
        if !settled {
            guard now.timeIntervalSince(upSince) >= Self.settle else { return }
            settled = true
            missing = expected
        }
        // One that is gone (docker run --rm) cannot be started again.
        let stopped = Set(containers.filter(\.isStopped).map(\.id))
        let left = missing.filter { stopped.contains($0.id) }
        if left != missing { missing = left }
        running = containers.filter { !$0.isStopped }.map { Known(id: $0.id, name: $0.name) }
        save()
    }

    func dismiss() {
        missing = []
        save()
    }

    /// Those still missing stay remembered: the VM may restart again before
    /// the user has answered.
    private func save() {
        let now = (running + missing).sorted { $0.id < $1.id }
        guard now != saved, let data = try? JSONEncoder().encode(now) else { return }
        do {
            try data.write(to: file(), options: .atomic)
            saved = now
        } catch {
            HostLog.write("running containers not saved: \(error.localizedDescription)")
        }
    }
}

struct RestartReminderBanner: View {
    @ObservedObject var store: DashboardStore
    @ObservedObject var reminder: RestartReminder

    var body: some View {
        if store.environments.isLocal, !reminder.missing.isEmpty {
            let names = reminder.missing.map(\.name)
            HStack(spacing: 10) {
                Image(systemName: "pause.circle.fill").foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 1) {
                    Text(names.count == 1 ? "1 container did not start again after the restart"
                         : "\(names.count) containers did not start again after the restart")
                        .font(.callout.weight(.medium))
                    Text(names.joined(separator: ", ")).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                .help(names.joined(separator: "\n") + "\n\nA restart policy makes Docker start them by itself.")
                Spacer()
                Button("Start All") {
                    let ids = Set(reminder.missing.map(\.id))
                    store.containerActions("start", store.containers.filter { ids.contains($0.id) })
                }
                .disabled(!store.engineReady || reminder.missing.contains { store.busyIDs.contains($0.id) })
                Button("Dismiss") { reminder.dismiss() }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Color.orange.opacity(0.1))
            Divider()
        }
    }
}
