import Foundation

/// Asks publishers for newer versions, for extensions and DockZ itself: a
/// subject is an id and a way to ask for its latest version. When the app
/// opens, then once a day.
@MainActor
final class UpdateChecker {
    struct Subject {
        let id: String
        /// Blocking, called off the main thread.
        let latest: () throws -> String
    }

    nonisolated static let interval: TimeInterval = 24 * 3600
    /// After a check that failed (offline, rate limited).
    nonisolated static let retry: TimeInterval = 3600
    /// How often elapsed time is looked at: a 24 h timer stops counting
    /// while the Mac sleeps.
    static let tick: TimeInterval = 15 * 60

    struct Asked: Equatable {
        var at: Date
        var answered: Bool
    }

    var subjects: () -> [Subject] = { [] }
    var found: (_ id: String, _ latest: String) -> Void = { _, _ in }
    var failed: (_ id: String, _ error: Error) -> Void = { _, _ in }
    private var asked: [String: Asked] = [:]
    private var timer: Timer?

    func start() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: Self.tick, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.check() }
        }
        check()
    }

    nonisolated static func isDue(_ asked: Asked?, now: Date) -> Bool {
        guard let asked else { return true }
        return abs(now.timeIntervalSince(asked.at)) >= (asked.answered ? interval : retry)
    }

    /// `force`: the user asked, whenever the last check was.
    func check(force: Bool = false) {
        let now = Date()
        for subject in subjects() where force || Self.isDue(asked[subject.id], now: now) {
            let failedBefore = asked[subject.id]?.answered == false
            asked[subject.id] = Asked(at: now, answered: true)
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let answer = Result { try subject.latest() }
                DispatchQueue.main.async {
                    switch answer {
                    case .success(let version): self?.found(subject.id, version)
                    case .failure(let error):
                        self?.asked[subject.id]?.answered = false
                        if !failedBefore {
                            HostLog.write("updates: checking \(subject.id) failed: \(error.localizedDescription)")
                        }
                        self?.failed(subject.id, error)
                    }
                }
            }
        }
    }
}

/// What is known about a newer version of one thing, kept across launches.
struct UpdateRecord: Codable, Equatable {
    /// The latest version its publisher listed.
    var latest: String
    /// The version the user was last told about.
    var notified: String?
    /// A version that was tried and did not work here.
    var failed: String?

    struct Decision: Equatable {
        /// Newer than what is installed, to offer.
        var available: String?
        var notify = false
        var install = false
    }

    /// Tells about each version once, and never installs by itself a version
    /// that already failed here (the user still can).
    func decision(installed: String, autoUpdate: Bool) -> Decision {
        guard Self.isNewer(latest, than: installed) else { return Decision() }
        let install = autoUpdate && failed != latest
        return Decision(available: latest, notify: !install && notified != latest, install: install)
    }

    /// Number by number ("1.106.10" after "1.106.9", "1.2" same as "1.2.0").
    /// With the same numbers a suffix comes before none ("1.0-rc1", "1.0").
    /// A version that is not made of numbers is never called newer.
    static func isNewer(_ version: String, than other: String) -> Bool {
        guard let a = parts(version), let b = parts(other) else { return false }
        for index in 0..<max(a.numbers.count, b.numbers.count) {
            let x = index < a.numbers.count ? a.numbers[index] : 0
            let y = index < b.numbers.count ? b.numbers[index] : 0
            if x != y { return x > y }
        }
        if a.suffix.isEmpty || b.suffix.isEmpty { return a.suffix.isEmpty && !b.suffix.isEmpty }
        return a.suffix.compare(b.suffix, options: .numeric) == .orderedDescending
    }

    private static func parts(_ version: String) -> (numbers: [Int], suffix: String)? {
        let core = version.prefix { $0 == "." || ($0.isASCII && $0.isNumber) }
        let numbers = core.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
        guard !numbers.contains(nil) else { return nil }
        return (numbers.compactMap { $0 }, String(version.dropFirst(core.count)))
    }
}
