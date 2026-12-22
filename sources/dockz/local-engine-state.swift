import Foundation

/// Whether the Docker VM on this Mac can be used right now. The one place
/// that decides it: the app delegate builds it from what it knows of the VM
/// and pushes it to the dashboard, the menu bar and the extensions the
/// moment it changes. Nothing else keeps its own copy or polls for it.
enum LocalEngineState: Equatable {
    case off
    /// The VM is being created and started.
    case booting
    /// The VM runs, dockerd has not answered yet.
    case connecting
    case ready
    case stopping
    case failed(String)
    /// DockZ works on the stopped VM's disk: it must not be started.
    case maintenance(String)

    static func make(vm: VMState, dockerReady: Bool, maintenance: String?) -> LocalEngineState {
        if let maintenance { return .maintenance(maintenance) }
        switch vm {
        case .stopped: return .off
        case .starting: return .booting
        case .running: return dockerReady ? .ready : .connecting
        case .stopping: return .stopping
        case .failed(let reason): return .failed(reason)
        }
    }

    var isReady: Bool { self == .ready }
    var isInMaintenance: Bool {
        if case .maintenance = self { return true }
        return false
    }
    /// The guest is up, so its shell can be asked even before (or without)
    /// dockerd: that is how a broken daemon.json gets repaired.
    var vmRuns: Bool { self == .ready || self == .connecting }
    var canStop: Bool { vmRuns }
    var canStart: Bool {
        switch self {
        case .off, .failed: return true
        default: return false
        }
    }

    var label: String {
        switch self {
        case .off: return "Stopped"
        case .booting: return "Starting…"
        case .connecting: return "Engine starting…"
        case .ready: return "Engine running"
        case .stopping: return "Stopping…"
        case .failed: return "Failed"
        case .maintenance: return "Working on the disk…"
        }
    }

    /// Shown over the window while the VM changes state, so a Stop or Start
    /// click has a visible effect at once. nil when nothing is in progress.
    var transitionLabel: String? {
        switch self {
        case .booting: return "Starting the engine…"
        case .stopping: return "Stopping the engine…"
        case .maintenance(let what): return what
        case .off, .connecting, .ready, .failed: return nil
        }
    }

    /// Why an action could not run, for the error alert.
    var unavailableMessage: String {
        switch self {
        case .off: return "The Docker VM is stopped. Start it first."
        case .booting, .connecting: return "The Docker engine is still starting. Try again in a moment."
        case .ready: return "The Docker engine did not answer."
        case .stopping: return "The Docker VM is stopping."
        case .failed(let reason): return "The Docker VM is not running: \(reason)"
        case .maintenance(let what): return "The Docker VM is stopped: \(what)"
        }
    }
}

/// What a Docker page shows instead of its contents while its engine cannot
/// be used. "Off", "no answer yet" and "nothing there" are different things:
/// only an engine that answered may show an empty list.
struct EngineCover: Equatable {
    enum Action: Equatable { case startVM, retry }

    var title: String
    var hint: String
    var busy = false
    var action: Action?

    /// nil when the page may show its contents.
    static func make(local: LocalEngineState?, remoteName: String?, answered: Bool, problem: String?) -> EngineCover? {
        if let local, !local.isReady {
            switch local {
            case .failed(let reason):
                return .init(title: "The Docker VM is not running", hint: reason, action: .startVM)
            case .off:
                return .init(title: "The Docker VM is stopped",
                             hint: "Start it to see and manage what is in it. Nothing in it is lost.", action: .startVM)
            default:
                return .init(title: local.label, hint: "Your containers show up here as soon as Docker answers.", busy: true)
            }
        }
        guard !answered else { return nil }
        let name = remoteName ?? "the Docker engine"
        if let problem {
            return .init(title: "Could not reach \(name)", hint: problem, action: .retry)
        }
        return .init(title: "Connecting to \(name)…", hint: "", busy: true)
    }
}
