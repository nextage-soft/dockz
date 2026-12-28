import SwiftUI

/// Docker Desktop-style management window with fully custom chrome: our own
/// sidebar and header (no NavigationSplitView / system toolbar — their items
/// re-layout unpredictably when the sidebar collapses).
struct DashboardRootView: View {
    enum Section: String, CaseIterable, Identifiable {
        case monitor = "Monitor"
        case containers = "Containers"
        case stacks = "Stacks"
        case images = "Images"
        case volumes = "Volumes"
        case networks = "Networks"
        case extensions = "Extensions"
        case machines = "Machines"
        case registries = "Registries"
        case environments = "Environments"
        case settings = "Settings"

        var id: String { rawValue }

        var icon: String {
            switch self {
            case .monitor: return "gauge"
            case .containers: return "shippingbox"
            case .stacks: return "rectangle.3.group"
            case .images: return "square.stack.3d.up"
            case .volumes: return "externaldrive"
            case .networks: return "network"
            case .extensions: return "puzzlepiece.extension"
            case .machines: return "desktopcomputer"
            case .registries: return "key"
            case .environments: return "server.rack"
            case .settings: return "gearshape"
            }
        }
    }

    @ObservedObject var store: DashboardStore
    @ObservedObject var environments: EnvironmentStore
    @AppStorage("dockz.sidebar.collapsed") private var sidebarCollapsed = false
    @State private var selection: Section = .containers

    init(store: DashboardStore) {
        self.store = store
        self.environments = store.environments
    }

    var body: some View {
        ZStack {
            HStack(spacing: 0) {
                sidebar
                    .frame(width: sidebarCollapsed ? 58 : 208)
                Divider()
                VStack(spacing: 0) {
                    headerBar
                    Divider()
                    RestartReminderBanner(store: store, reminder: store.restartReminder)
                    detailView
                }
                .frame(minWidth: 620, maxWidth: .infinity, maxHeight: .infinity)
            }
            // Immediate feedback for Stop/Start/Restart: cover the window while
            // the VM transitions instead of leaving a stale dashboard in place.
            // With another engine shown, only Settings (snapshots, restart)
            // touches the VM: the rest stays usable.
            if environments.isLocal || selection == .settings,
               let transition = store.localEngine.transitionLabel {
                vmTransitionOverlay(transition)
            }
        }
        .frame(minHeight: 440)
        // ⌘R reloads whatever engine is selected, from any page.
        .background {
            Button("") { store.refreshAll() }
                .keyboardShortcut("r", modifiers: .command)
                .opacity(0)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
        }
        // Pull the content up into the (transparent) titlebar region so the
        // header row sits on the same line as the traffic lights.
        .ignoresSafeArea(.container, edges: .top)
        .sheet(item: $store.editPayload) { payload in
            RunContainerFormView(store: store, mode: .edit(payload))
        }
        .sheet(item: $store.duplicatePayload) { payload in
            RunContainerFormView(store: store, mode: .duplicate(payload.form))
        }
        .noticeBanner(store, waitsForSheets: true)
        .alert("Docker VM", isPresented: alertBinding) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(store.engineAlert ?? "")
        }
        .modifier(SharePromptAlert(extensions: store.extensions))
        .onAppear {
            store.startAutoRefresh()
            store.loadStackFiles()
        }
        .onChange(of: store.requestedSection) { requested in
            if let requested {
                selection = requested
                store.closeDetail()
                store.requestedSection = nil
            }
        }
        .onDisappear { store.stopAutoRefresh() }
    }

    /// Blocks the whole window while the VM starts or stops — the moment of
    /// feedback the Stop/Restart buttons previously lacked.
    private func vmTransitionOverlay(_ label: String) -> some View {
        ZStack {
            Rectangle().fill(.ultraThinMaterial).ignoresSafeArea()
            VStack(spacing: 14) {
                ProgressView()
                    .controlSize(.large)
                Text(label)
                    .font(.title3.weight(.semibold))
                Text("This takes a few seconds…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(28)
            .background(RoundedRectangle(cornerRadius: 14).fill(.background.opacity(0.85)))
        }
        .transition(.opacity)
        .animation(.easeInOut(duration: 0.15), value: label)
    }

    // MARK: - Header (draggable titlebar area)

    private var headerBar: some View {
        HStack(spacing: 8) {
            // The real app icon (container mark) — keeps the header in sync
            // with the bundle icon without a second asset.
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 20, height: 20)
            Text("DockZ")
                .font(.headline)
            Text("v\(AppInfo.version)")
                .font(.caption2.monospaced())
                .foregroundStyle(.tertiary)
                .help("DockZ \(AppInfo.versionLong)")
            AppUpdateBadge(updates: store.appUpdates)
            Text("·")
                .foregroundStyle(.tertiary)
            Text(selection.rawValue)
                .font(.callout)
                .foregroundStyle(.secondary)
            if let remote = environments.selected {
                Text("\(remote.name) · remote")
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 8).padding(.vertical, 2)
                    .background(Capsule().fill(Color.orange.opacity(0.18)))
                    .foregroundStyle(Color.orange)
                    .help(remote.summary)
            }
            Spacer()
            VMResourceBadge(watch: store.vmResources) { store.requestedSection = $0.section }
            if let info = store.engineInfo {
                Text("Docker \(info.serverVersion) · \(info.operatingSystem)")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 42)
        .background(.bar)
        // Not on Local: every click here reaches a real server.
        .overlay(alignment: .top) {
            if !environments.isLocal {
                Rectangle().fill(Color.orange).frame(height: 3)
            }
        }
    }

    // MARK: - Sidebar (collapsible to an icon rail)

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 2) {
            // Space for the window traffic lights.
            Color.clear.frame(height: 34)
            EnvironmentSwitcher(store: store, collapsed: sidebarCollapsed)
                .padding(.horizontal, sidebarCollapsed ? 0 : 6)
                .padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))
                .padding(.bottom, 6)
            ForEach(Section.allCases) { section in
                sidebarItem(section)
            }
            Spacer()
            sidebarFooter
            collapseButton
        }
        .padding(.horizontal, 8)
        .padding(.bottom, 8)
        .background(Color.primary.opacity(0.03))
    }

    private func sidebarItem(_ section: Section) -> some View {
        Button {
            selection = section
            store.closeDetail()
        } label: {
            HStack(spacing: 8) {
                Image(systemName: section.icon)
                    .frame(width: 18)
                    .overlay(alignment: .topTrailing) {
                        if section == .extensions { ExtensionUpdateDot(extensions: store.extensions) }
                    }
                if !sidebarCollapsed {
                    Text(section.rawValue)
                    Spacer()
                    if let count = count(for: section) {
                        Text(String(count))
                            .font(.caption)
                            .foregroundStyle(selection == section ? Color.accentColor : .secondary)
                    }
                }
            }
            .font(.callout)
            .padding(.horizontal, sidebarCollapsed ? 0 : 9)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: sidebarCollapsed ? .center : .leading)
            .contentShape(Rectangle())
            .background(
                RoundedRectangle(cornerRadius: 7)
                    .fill(selection == section ? Color.accentColor.opacity(0.16) : .clear)
            )
            .foregroundStyle(selection == section ? Color.accentColor : .primary)
        }
        .buttonStyle(.plain)
        .help(section.rawValue)
    }

    @ViewBuilder
    private var sidebarFooter: some View {
        let state = store.localEngine
        let statusColor: Color = state.isReady ? .green : (state.canStart ? .secondary : .orange)

        if sidebarCollapsed {
            VStack(spacing: 12) {
                Circle().fill(statusColor).frame(width: 8, height: 8)
                    .help("DockZ VM: \(state.label)")
                Button {
                    store.refreshAll()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .help("Refresh all")
                vmPowerButton(state)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
        } else {
            HStack(spacing: 8) {
                Circle().fill(statusColor).frame(width: 8, height: 8)
                VStack(alignment: .leading, spacing: 0) {
                    Text("DockZ VM").font(.caption.weight(.semibold))
                    Text(state.label)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    store.refreshAll()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .help("Refresh all")
                vmPowerButton(state)
            }
            .padding(8)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))
        }
    }

    @ViewBuilder
    private func vmPowerButton(_ state: LocalEngineState) -> some View {
        if state.canStop {
            Button {
                store.hostActions?.stopVM()
            } label: {
                Image(systemName: "power")
            }
            .buttonStyle(.borderless)
            .help("Stop VM")
        } else if state.canStart {
            Button {
                store.hostActions?.startVM()
            } label: {
                Image(systemName: "play.fill")
            }
            .buttonStyle(.borderless)
            .help("Start VM")
        }
    }

    private var collapseButton: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.18)) { sidebarCollapsed.toggle() }
        } label: {
            Image(systemName: sidebarCollapsed ? "chevron.forward.2" : "chevron.backward.2")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 7)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.05)))
        .help(sidebarCollapsed ? "Expand sidebar" : "Collapse sidebar")
    }

    // MARK: - Detail

    /// The page stays mounted under its cover, so text typed in one of its
    /// forms survives the VM stopping.
    private var detailView: some View {
        let cover = Self.list(for: selection).flatMap(store.engineCover(for:))
        return page
            .opacity(cover == nil ? 1 : 0)
            .allowsHitTesting(cover == nil)
            .accessibilityHidden(cover != nil)
            .overlay {
                if let cover {
                    EngineCoverView(cover: cover, start: { store.hostActions?.startVM() },
                                    retry: { store.retryEngine() })
                }
            }
    }

    /// The engine list a page is built on, nil for pages that need no engine.
    /// Every page that shows or changes the engine must be named here.
    static func list(for section: Section) -> DashboardStore.EngineList? {
        switch section {
        case .monitor, .containers, .stacks: return .containers
        case .images: return .images
        case .volumes: return .volumes
        case .networks: return .networks
        case .extensions, .machines, .registries, .environments, .settings: return nil
        }
    }

    @ViewBuilder
    private var page: some View {
        switch selection {
        case .monitor: MonitorView(store: store)
        case .containers:
            if let selected = store.selectedContainer {
                ContainerDetailView(store: store, container: store.containers.first(where: { $0.id == selected.id }) ?? selected)
            } else {
                ContainersListView(store: store)
            }
        case .stacks: StacksListView(store: store)
        case .images: ImagesListView(store: store)
        case .volumes: VolumesListView(store: store)
        case .networks: NetworksListView(store: store)
        case .extensions where !environments.isLocal, .machines where !environments.isLocal:
            localOnlyPlaceholder(selection)
        case .extensions: ExtensionsListView(store: store)
        case .machines: MachinesListView(store: store)
        case .registries: RegistriesListView(store: store)
        case .environments: EnvironmentManagerView(store: store)
        case .settings: VMSettingsView(store: store)
        }
    }

    /// Machines are VMs on this Mac and extensions run in its Docker VM —
    /// neither exists for a remote engine.
    private func localOnlyPlaceholder(_ section: Section) -> some View {
        VStack(spacing: 10) {
            Image(systemName: section.icon).font(.largeTitle).foregroundStyle(.tertiary)
            Text("\(section.rawValue) is available on Local only").font(.headline)
            Text("You're viewing \(environments.selected?.name ?? "another engine"). \(section.rawValue) belongs to the DockZ VM on this Mac.")
                .font(.callout).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("Switch to Local") { store.switchEnvironment(to: nil) }
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func count(for section: Section) -> Int? {
        // A number only when the engine gave one.
        if let list = Self.list(for: section), store.engineCover(for: list) != nil { return nil }
        switch section {
        case .monitor: return nil
        case .containers: return store.containers.count
        case .stacks: return store.stackRows.isEmpty ? nil : store.stackRows.count
        case .images: return store.images.count
        case .volumes: return store.volumes.count
        case .networks: return store.networks.count
        case .extensions:
            let installed = store.extensions.config.installed.count
            return installed == 0 ? nil : installed
        case .machines: return store.machineManager.machines.isEmpty ? nil : store.machineManager.machines.count
        case .registries: return store.registries.entries.isEmpty ? nil : store.registries.entries.count
        case .environments: return environments.environments.isEmpty ? nil : environments.environments.count
        case .settings: return nil
        }
    }

    private var alertBinding: Binding<Bool> {
        Binding(
            get: { store.engineAlert != nil },
            set: { if !$0 { store.engineAlert = nil } }
        )
    }
}
