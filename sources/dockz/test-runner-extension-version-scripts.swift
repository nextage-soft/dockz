import Foundation

/// Switching, undoing and tidying versions, with the real scripts under
/// /bin/sh. The programs are shell scripts and rc-service is a stub that
/// reads whether the current version is a good one.
extension TestRunner {
    private struct VersionGuest {
        let root: URL
        static let definition = ExtensionDefinition(
            id: "probe", name: "Probe", summary: "", symbol: "", programs: ["probe", "probed"],
            service: ExtensionServiceSpec(command: "probed", arguments: [], modules: []), label: "dockz.probe",
            health: ExtensionHealthSpec(
                script: "sed -n 's/^#reading /DOCKZ-PROBE /p' \(ExtensionCatalog.guestRoot)/probe/current/probed",
                parse: { output in
                    let words = output.components(separatedBy: "DOCKZ-PROBE ").dropFirst().first?
                        .split(whereSeparator: \.isWhitespace).map(String.init) ?? []
                    return .init(answers: words.contains("answers"), connected: words.contains("connected"), identity: "n")
                }),
            resolveLatest: { throw ExtensionCatalogError.unreadableIndex("nobody") })

        init() {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("dockz-versions-\(UUID().uuidString)")
            for folder in ["bin", "init.d", "run", "ext/probe/state"] {
                try? FileManager.default.createDirectory(at: root.appendingPathComponent(folder), withIntermediateDirectories: true)
            }
            write("ext/probe/state/node", "signed in")
            write("init.d/dockz-ext", "")
            write("bin/rc-update", "#!/bin/sh\n")
            write("bin/rc-service", "#!/bin/sh\necho \"$2\" >> \(root.path)/rc.log\nexit 0\n")
            write("bin/setsid", "#!/bin/sh\necho \"$*\" >> \(root.path)/trim.log\n")
        }

        func write(_ path: String, _ text: String) {
            let url = root.appendingPathComponent(path)
            FileManager.default.createFile(atPath: url.path, contents: Data(text.utf8))
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }

        /// What the receiver leaves behind for one version.
        func unpack(_ version: String, reading: String = "answers connected", runs: Bool = true) {
            let folder = "ext/probe/versions/\(version)"
            try? FileManager.default.createDirectory(at: root.appendingPathComponent(folder), withIntermediateDirectories: true)
            for program in ["probe", "probed"] {
                write("\(folder)/\(program)", "#!/bin/sh\n#reading \(reading)\nexit \(runs ? 0 : 1)\n")
            }
        }

        func run(_ script: String) -> String? {
            let moved = script.replacingOccurrences(of: ExtensionCatalog.guestRoot, with: root.path + "/ext")
                .replacingOccurrences(of: "/etc/init.d", with: root.path + "/init.d")
                .replacingOccurrences(of: "/run/dockz-ext", with: root.path + "/run")
            let shell = Process(), pipe = Pipe()
            shell.executableURL = URL(fileURLWithPath: "/bin/sh")
            shell.environment = ["PATH": "\(root.path)/bin:/usr/bin:/bin"]
            shell.arguments = ["-c", moved]
            shell.standardInput = FileHandle.nullDevice
            shell.standardOutput = pipe
            try? shell.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            shell.waitUntilExit()
            return String(decoding: data, as: UTF8.self)
        }

        func link(_ name: String) -> String? {
            try? FileManager.default.destinationOfSymbolicLink(atPath: root.path + "/ext/probe/\(name)")
                .replacingOccurrences(of: "versions/", with: "")
        }
        var versions: [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: root.path + "/ext/probe/versions")) ?? []).sorted()
        }
        var signedIn: Bool {
            (try? String(contentsOfFile: root.path + "/ext/probe/state/node", encoding: .utf8)) == "signed in"
        }
        func reboot() {
            for file in (try? FileManager.default.contentsOfDirectory(atPath: root.path + "/run")) ?? [] {
                try? FileManager.default.removeItem(atPath: root.path + "/run/" + file)
            }
        }
        var trims: Int {
            ((try? String(contentsOfFile: root.path + "/trim.log", encoding: .utf8)) ?? "").split(separator: "\n").count
        }

        var health: ExtensionHealth? { ExtensionHealth.parse(run(ExtensionHealth.script(Self.definition)), Self.definition) }

        func update(to version: String, from old: String?, answering: Bool = true) throws -> String {
            let before = old == nil ? nil : health
            let end = try ExtensionStore.runSwitch(Self.definition, to: version, replacing: old, before: before,
                                                   patience: 0, interval: 0,
                                                   run: { answering ? run($0) : nil }, report: { _ in })
            switch end {
            case .done(let version): return "done \(version)"
            case .upToDate: return "up to date"
            case .rolledBack(let version, let why): return "rolled back \(version): \(why)"
            case .unconfirmed(let version): return "unconfirmed \(version)"
            case .notWorking(let version): return "not working \(version)"
            }
        }

        /// The whole pipeline with a release of `reading`, sent for real.
        func install(_ version: String, reading: String = "answers connected", downloads: Bool = true)
            -> (end: String, replaced: String??) {
            var replaced: String??
            let release = ExtensionRelease(version: version, url: URL(string: "https://x/y")!, sha256: "", format: .binary)
            let end = Result {
                try ExtensionStore.runInstall(
                    Self.definition, latest: { release }, patience: 0, interval: 0,
                    fetch: { _, _ in if !downloads { throw VerifiedDownload.Failure.downloadFailed("x") } },
                    send: { unpack($0.version, reading: reading); return $0.version },
                    run: run, changing: { replaced = .some($0) }, report: { _ in })
            }
            switch end {
            case .success(let end): return ("\(end)", replaced)
            case .failure(let error): return ("error: \(error.localizedDescription)", replaced)
            }
        }

        func clean() { try? FileManager.default.removeItem(at: root) }
    }

    static func extensionVersionScripts() {
        let guest = VersionGuest()
        defer { guest.clean() }
        let probe = VersionGuest.definition

        guest.unpack("1.0")
        expectEqual(try? guest.update(to: "1.0", from: nil), "done 1.0", "versions: first install")
        expect(guest.link("current") == "1.0" && guest.link("previous") == nil, "versions: a first install has nothing to go back to")

        guest.unpack("1.1")
        expectEqual(try? guest.update(to: "1.1", from: "1.0"), "done 1.1", "versions: update")
        expect(guest.link("current") == "1.1" && guest.link("previous") == "1.0" && guest.versions == ["1.0", "1.1"],
               "versions: the one replaced is kept to go back to")
        expectEqual(guest.trims, 0, "versions: nothing deleted, nothing trimmed")

        guest.unpack("1.2")
        expectEqual(try? guest.update(to: "1.2", from: "1.1"), "done 1.2", "versions: update again")
        expect(guest.link("previous") == "1.1" && guest.versions == ["1.1", "1.2"], "versions: older ones go, two at most")
        for _ in 0..<40 where guest.trims == 0 { usleep(50_000) }
        expectEqual(guest.trims, 1, "versions: space given back when something was deleted")

        // Bad versions, each kind.
        for (reading, why) in [("connected", "it does not answer"), ("answers", "it did not reconnect")] {
            guest.unpack("1.3", reading: reading)
            expectEqual(try? guest.update(to: "1.3", from: "1.2"), "rolled back 1.3: \(why)", "versions: undone when \(why)")
            expect(guest.link("current") == "1.2" && guest.link("previous") == nil && guest.versions == ["1.2"],
                   "versions: back on the old one, the bad one deleted")
        }
        guest.unpack("1.3", runs: false)
        do {
            _ = try guest.update(to: "1.3", from: "1.2")
            expect(false, "versions: a program that cannot run is refused")
        } catch {
            expect(error.localizedDescription.contains("probe does not run in the VM"), "versions: a program that cannot run is refused")
        }
        expect(guest.link("current") == "1.2" && guest.versions == ["1.2"], "versions: refused before the old one stopped")

        // No answer: neither kept nor undone. A lost answer that did not switch is not a success.
        guest.unpack("1.4")
        expectEqual(try? guest.update(to: "1.4", from: "1.2", answering: false), "unconfirmed 1.4", "versions: silence undoes nothing")
        let lost = try? ExtensionStore.runSwitch(probe, to: "1.4", replacing: "1.2", before: guest.health, patience: 0, interval: 0,
                                                 run: { $0.contains("versions/$n") ? nil : guest.run($0) }, report: { _ in })
        expect(lost == nil, "versions: the old version being healthy does not pass for the new one")

        // The boot after an update.
        expectEqual(try? guest.update(to: "1.4", from: "1.2"), "done 1.4", "versions: update before a boot")
        let keep = guest.run(ExtensionGuestScripts.housekeeping([probe])) ?? ""
        expect(ExtensionGuestScripts.parseBootedSinceUpdate(keep).isEmpty && guest.link("previous") == "1.2",
               "housekeeping: kept while the VM has not booted since")
        guest.reboot()
        expectEqual(ExtensionGuestScripts.parseBootedSinceUpdate(guest.run(ExtensionGuestScripts.housekeeping([probe])) ?? ""),
                    ["probe"], "housekeeping: a boot since the update is noticed")
        var undone: [String] = []
        func judge(answering: Bool = true) {
            ExtensionStore.judgeAfterBoot(probe, patience: 0, interval: 0, run: { answering ? guest.run($0) : nil },
                                          undone: { undone.append("\($0): \($1)") })
        }
        judge(answering: false)
        expect(guest.link("previous") == "1.2" && undone.isEmpty, "after a boot: silence decides nothing")
        judge()
        expect(guest.versions == ["1.4"] && guest.link("previous") == nil && undone.isEmpty, "after a boot: works, one copy left")

        guest.unpack("1.5")
        _ = try? guest.update(to: "1.5", from: "1.4")
        guest.unpack("1.5", reading: "nothing")
        guest.reboot()
        judge()
        expect(guest.versions == ["1.4"] && guest.link("current") == "1.4" && undone == ["1.5: it does not answer"],
               "after a boot: does not work, the version before it returns")

        // Leftovers of a transfer and of versions nothing points at.
        guest.unpack("0.9")
        for path in ["versions/.incoming", "incoming.d"] {
            try? FileManager.default.createDirectory(atPath: guest.root.path + "/ext/probe/" + path, withIntermediateDirectories: true)
        }
        guest.write("ext/probe/incoming.partial", "half")
        _ = guest.run(ExtensionGuestScripts.housekeeping([probe]))
        let left = ((try? FileManager.default.contentsOfDirectory(atPath: guest.root.path + "/ext/probe")) ?? []).sorted()
        expect(guest.versions == ["1.4"] && left == ["current", "service.conf", "state", "versions"], "housekeeping: leftovers deleted")
        expect(guest.signedIn, "versions: the extension's own state untouched through all of it")

        installPipeline()

        let fresh = VersionGuest()
        defer { fresh.clean() }
        fresh.unpack("1.0", reading: "nothing")
        expectEqual(try? fresh.update(to: "1.0", from: nil), "not working 1.0", "versions: a first install that does not work says so")
        expectEqual(fresh.versions, ["1.0"], "versions: with nothing to go back to it stays")
    }

    private static func installPipeline() {
        let guest = VersionGuest()
        defer { guest.clean() }
        expect(guest.install("1.0").end.hasPrefix("done"), "install: first")
        expectEqual(guest.install("1.0").end, "upToDate(version: \"1.0\")", "install: nothing to do when it is the latest and works")
        expectEqual(guest.install("0.9").end, "upToDate(version: \"1.0\")", "install: never back to a release older than the one that works")
        let failed = guest.install("1.1", downloads: false)
        expect(failed.end.hasPrefix("error") && failed.replaced == nil, "install: a failed download changes nothing in the VM")

        // Whatever the card shows, the VM says there is a version to go back to.
        let bad = guest.install("1.1", reading: "nothing")
        expect(bad.end.hasPrefix("rolledBack") && bad.replaced == .some("1.0") && guest.link("current") == "1.0",
               "install: a bad version is undone, the one to go back to is read from the VM")

        guest.unpack("1.0", reading: "nothing")
        let again = guest.install("1.0")
        expect(again.end.hasPrefix("done") && again.replaced == .some(nil) && guest.health?.reading.answers == true,
               "install: the same version is installed again when it does not work")
    }
}
