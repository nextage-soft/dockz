import AppKit
import CryptoKit
import Foundation

/// `DockzApp app-update-live [--in <folder>] [--old-identity <name>]`: the real update of a throwaway app, with the
/// code DockZ itself uses. Small apps carrying this same program (another
/// bundle id, no window, no VM) are opened by macOS like any app, stage a
/// disk image signed with a throwaway key, quit, get swapped and reopened.
/// They live in a folder with a space in its name inside this user's
/// Applications folder (or `--in`), removed at the end. `--old-identity` signs
/// the old version with a certificate, as someone who re-signed DockZ has it. The installed DockZ and its data
/// are not touched.
enum AppUpdateLiveTest {
    private static let plistKey = "DockZUpdateTest"
    private static let bundleID = "com.nextagesoft.dockz.updatetest"

    // MARK: - The throwaway app

    /// True only in an app this test made.
    @MainActor static func runAgentIfAsked() {
        guard let plan = Bundle.main.object(forInfoDictionaryKey: plistKey) as? [String: String] else { return }
        let agent = Agent(plan: plan)
        NSApplication.shared.delegate = agent
        withExtendedLifetime(agent) { NSApp.run() }
        exit(0)
    }

    @MainActor private final class Agent: NSObject, NSApplicationDelegate {
        let plan: [String: String]
        var lock: DataRootLock?
        var ready = false
        lazy var package = AppUpdatePackage(app: Bundle.main.bundleURL, bundleID: AppUpdateLiveTest.bundleID,
                                            installedVersion: AppInfo.version, keys: [plan["key"] ?? ""])

        init(plan: [String: String]) { self.plan = plan }

        func note(_ text: String) {
            let url = URL(fileURLWithPath: plan["log"]!)
            let line = Data("\(AppInfo.version) \(text)\n".utf8)
            if let file = try? FileHandle(forWritingTo: url) {
                file.seekToEndOfFile()
                file.write(line)
            } else { try? line.write(to: url) }
        }

        func applicationDidFinishLaunching(_ notification: Notification) {
            // A copy left alone must not stay around.
            DispatchQueue.main.asyncAfter(deadline: .now() + 60) { exit(0) }
            if plan["role"] == "crash" { note("crashes"); exit(1) }
            if plan["role"] == "hang" { note("hangs"); return }
            let root = URL(fileURLWithPath: plan["log"]!).deletingLastPathComponent()
            guard case .success(let lock) = DataRootLock.acquire(root: root) else { note("data folder taken"); exit(1) }
            self.lock = lock
            let outcome = package.finish()
            note("runs \(outcome)")
            guard plan["role"] == "old", outcome == .none else { return }
            do {
                if let obstacle = package.obstacle() { note("obstacle \(obstacle)"); return }
                try package.stage(URL(fileURLWithPath: plan["image"]!), signature: plan["signature"]!, version: plan["offer"]!)
                ready = true
                note("staged")
            } catch { note("refused \(error.localizedDescription)") }
            // From a main queue block, as when a download has finished.
            DispatchQueue.main.async { NSApp.perform(#selector(NSApplication.terminate(_:)), with: nil, afterDelay: 0) }
        }

        func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
            guard plan["quit"] == "cancelled" else {
                // As DockZ does while its VMs shut down.
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) {
                    DispatchQueue.main.async { NSApp.reply(toApplicationShouldTerminate: true) }
                }
                return .terminateLater
            }
            package.discard()
            note("stays")
            return .terminateCancel
        }

        func applicationWillTerminate(_ notification: Notification) {
            guard ready else { return }
            if plan["quit"] == "unswappable" { try? FileManager.default.removeItem(at: package.staged) }
            do { try package.swapAndReopen(version: plan["offer"]!, patience: 6) } catch { note("not swapped") }
        }
    }

    // MARK: - The test

    static func run(arguments: [String]) -> Never {
        func option(_ name: String) -> String? {
            arguments.firstIndex(of: name).flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
        }
        let files = FileManager.default
        let parent = option("--in").map { URL(fileURLWithPath: $0) }
            ?? files.homeDirectoryForCurrentUser.appendingPathComponent("Applications")
        let root = parent.appendingPathComponent("DockZ update test \(getpid())")
        let oldIdentity = option("--old-identity") ?? "-"
        var failed = 0
        func check(_ ok: Bool, _ what: String, _ detail: String = "") {
            print("\(ok ? "PASS" : "FAIL")  \(what)\(ok || detail.isEmpty ? "" : "\n      \(detail)")")
            if !ok { failed += 1 }
        }
        @discardableResult func tool(_ path: String, _ arguments: String...) -> (status: Int32, output: String) {
            let process = Process(), pipe = Pipe()
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = arguments
            process.standardOutput = pipe
            process.standardError = pipe
            guard (try? process.run()) != nil else { return (-1, "") }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return (process.terminationStatus, String(decoding: data, as: UTF8.self))
        }
        func bundle(_ app: URL, version: String, id: String = bundleID, identity: String = "-", plan: [String: String]) {
            let contents = app.appendingPathComponent("Contents")
            try? files.createDirectory(at: contents.appendingPathComponent("MacOS"), withIntermediateDirectories: true)
            try? files.copyItem(at: Bundle.main.executableURL!, to: contents.appendingPathComponent("MacOS/DockZ"))
            let info: NSDictionary = ["CFBundleIdentifier": id, "CFBundleExecutable": "DockZ", "CFBundlePackageType": "APPL",
                                      "CFBundleShortVersionString": version, "CFBundleVersion": "1", "LSUIElement": true, plistKey: plan]
            info.write(to: contents.appendingPathComponent("Info.plist"), atomically: true)
            // Ad-hoc, as releases are.
            tool("/usr/bin/codesign", "--force", "--options", "runtime", "--sign", identity, app.path)
        }
        let key = Curve25519.Signing.PrivateKey()

        /// Runs one update and returns the folder with what the apps wrote.
        func scenario(_ name: String, new: String = "new", quit: String = "", contains: String = "2.0.0",
                      id: String = bundleID, signer: Curve25519.Signing.PrivateKey? = nil, tamper: Bool = false,
                      until expected: String) -> (folder: URL, app: URL, log: String) {
            let folder = root.appendingPathComponent(name)
            let log = folder.appendingPathComponent("log").path
            let image = folder.appendingPathComponent("new.dmg")
            bundle(folder.appendingPathComponent("image/DockZ.app"), version: contains, id: id, plan: ["role": new, "log": log])
            tool("/usr/bin/hdiutil", "create", "-volname", "DockZ test", "-srcfolder", folder.appendingPathComponent("image").path,
                 "-fs", "HFS+", "-format", "UDZO", image.path)
            let digest = (try? VerifiedDownload.sha256(of: image)) ?? ""
            let signature = (try? AppUpdateSignature.sign(version: "2.0.0", sha256: digest, with: signer ?? key)) ?? ""
            if tamper, let file = try? FileHandle(forWritingTo: image) { file.seekToEndOfFile(); file.write(Data([0])); try? file.close() }
            let app = folder.appendingPathComponent("My Apps/DockZ.app")
            bundle(app, version: "1.0.0", identity: oldIdentity, plan: ["role": "old", "log": log, "image": image.path, "signature": signature,
                                                 "offer": "2.0.0", "quit": quit,
                                                 "key": key.publicKey.rawRepresentation.base64EncodedString()])
            tool("/usr/bin/open", app.path)
            var text = ""
            let deadline = Date().addingTimeInterval(45)
            while Date() < deadline {
                text = (try? String(contentsOfFile: log, encoding: .utf8)) ?? ""
                if text.contains(expected) { break }
                Thread.sleep(forTimeInterval: 0.3)
            }
            return (folder, app, text)
        }
        func version(_ app: URL) -> String {
            NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist"))?["CFBundleShortVersionString"] as? String ?? "none"
        }
        func leftovers(_ app: URL) -> Bool {
            files.fileExists(atPath: app.deletingLastPathComponent().appendingPathComponent(".dockz-update").path)
        }
        func quitAll() { tool("/usr/bin/pkill", "-f", root.path + "/") }

        var ran = scenario("works", until: "2.0.0 runs")
        check(ran.log.contains("1.0.0 staged") && ran.log.contains("2.0.0 runs updated") && version(ran.app) == "2.0.0",
              "the new version replaces the old one and opens, the data folder free", ran.log)
        check(!tool("/usr/bin/xattr", "-lr", ran.app.path).output.contains("com.apple.quarantine"), "macOS has no reason to block it")
        Thread.sleep(forTimeInterval: 11)
        check(!leftovers(ran.app), "the version before it is deleted")
        check(tool("/usr/bin/codesign", "--verify", "--strict", ran.app.path).status == 0, "its signature is intact")
        quitAll()

        for (role, what) in [("crash", "ends at once"), ("hang", "never gets ready")] {
            ran = scenario(role, new: role, until: "undone")
            check(ran.log.contains("1.0.0 runs undone(\"2.0.0\")") && version(ran.app) == "1.0.0" && !leftovers(ran.app),
                  "a version that \(what) is undone and the old one opens", ran.log)
            check(tool("/usr/bin/pgrep", "-f", ran.app.path + "/").output.split(separator: "\n").count == 1, "only the old one runs")
            quitAll()
        }

        ran = scenario("cancelled", quit: "cancelled", until: "stays")
        Thread.sleep(forTimeInterval: 2)
        check(ran.log.contains("staged") && version(ran.app) == "1.0.0" && !leftovers(ran.app), "a cancelled quit changes nothing", ran.log)
        quitAll()

        ran = scenario("unswappable", quit: "unswappable", until: "1.0.0 runs refused")
        check(ran.log.contains("not swapped") && ran.log.contains("1.0.0 runs refused(\"2.0.0\"") && version(ran.app) == "1.0.0" && !leftovers(ran.app), "a swap that fails changes nothing, and the old one opens again with the reason", ran.log)
        quitAll()

        let stranger = Curve25519.Signing.PrivateKey()
        for (name, run) in [
            ("someone else's signature", { scenario("stranger", signer: stranger, until: "refused") }),
            ("a changed file", { scenario("tampered", tamper: true, until: "refused") }),
            ("an older app under a new number", { scenario("replayed", contains: "0.9.0", until: "refused") }),
            ("another app", { scenario("other", id: "com.example.other", until: "refused") }),
        ] {
            ran = run()
            check(ran.log.contains("refused") && version(ran.app) == "1.0.0" && !leftovers(ran.app), "refused: \(name)", ran.log)
            quitAll()
        }

        for app in (files.enumerator(at: root, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? []) where app.pathExtension == "app" {
            tool("/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister", "-u", app.path)
        }
        try? files.removeItem(at: root)
        print(failed == 0 ? "ALL PASSED" : "\(failed) FAILED")
        exit(failed == 0 ? 0 : 1)
    }
}
