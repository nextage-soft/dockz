import Foundation

/// `DockzApp extension-update-live [--socket <path>]`: updating, undoing and
/// tidying versions in the real VM, no UI, with the same scripts and the same
/// decisions the app uses (ExtensionStore.runSwitch, judgeAfterBoot). It
/// installs its own throwaway extension, `livetest`: cloudflared's previous
/// and latest release, run as a quick tunnel to a closed port so that being
/// connected can be checked without an account. Nothing of the user's
/// extensions is read or changed, and everything is removed at the end.
/// Not covered: the vsock transfer (the VM downloads by itself here) and a
/// real VM boot (its mark on tmpfs is deleted instead).
enum ExtensionUpdateLiveTest {
    static let id = "livetest"
    static let metrics = "127.0.0.1:20998"

    static let definition = ExtensionDefinition(
        id: id, name: "Live test", summary: "", symbol: "", programs: ["cloudflared"],
        service: ExtensionServiceSpec(command: "cloudflared",
                                      arguments: ["tunnel", "--no-autoupdate", "--metrics", metrics,
                                                  "--url", "http://127.0.0.1:1"],
                                      modules: []),
        label: "dockz.livetest",
        health: ExtensionHealthSpec(
            script: CloudflareExtension.health.script
                .replacingOccurrences(of: CloudflareExtension.metrics, with: metrics),
            parse: CloudflareExtension.health.parse),
        resolveLatest: { throw ExtensionCatalogError.unreadableIndex("nobody") })

    static func run(arguments: [String]) -> Never {
        let socket = arguments.firstIndex(of: "--socket")
            .flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
            ?? DebugSocketShellRunner.defaultSocketPath()
        let shell: (String) -> String? = { DebugSocketShellRunner.run($0, socketPath: socket, timeout: 180) }
        var failed = 0
        func check(_ ok: Bool, _ what: String, _ detail: String = "") {
            print("\(ok ? "PASS" : "FAIL")  \(what)\(detail.isEmpty ? "" : " (\(detail))")")
            if !ok { failed += 1 }
        }
        let folder = ExtensionGuestScripts.folder(id)
        guard let there = shell("[ -e \(folder) ] && echo taken || echo free"), there == "free" else {
            print("the VM does not answer on \(socket), or \(folder) already exists")
            exit(1)
        }
        signal(SIGINT, SIG_IGN)
        let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
        interrupt.setEventHandler {
            _ = shell(ExtensionGuestScripts.remove(id))
            exit(130)
        }
        interrupt.resume()

        /// Hands a file in the VM to the receiver, as the app's transfer does.
        func unpack(_ version: String, making file: String) -> Bool {
            let answer = shell("""
            f=$(mktemp); \(file) || { rm -f "$f"; exit 1; }
            { echo "\(id) \(version) $(sha256sum "$f" | cut -d' ' -f1) $(wc -c < "$f") binary cloudflared"; cat "$f"; } \
              | /usr/local/bin/dockz-ext-receive; rm -f "$f"
            """) ?? ""
            if case .success = ExtensionGuestTransfer.parseAnswer(answer) { return true }
            print("receiver: \(answer)")
            return false
        }
        func release(_ version: String) -> Bool {
            unpack(version, making: "wget -q -O \"$f\" https://github.com/cloudflare/cloudflared/releases/download/"
                + "\(version)/\(ExtensionCatalog.cloudflaredAsset)")
        }
        func health() -> ExtensionHealth? { ExtensionHealth.parse(shell(ExtensionHealth.script(definition)), definition) }
        func size() -> String { shell("du -sk \(folder) | cut -f1; ls \(folder)/versions | tr '\\n' ' '")?
            .replacingOccurrences(of: "\n", with: " KB, versions ") ?? "?" }
        func turn(to version: String, from old: String?) -> String {
            let start = Date(), before = old == nil ? nil : health()
            let end = Result { try ExtensionStore.runSwitch(definition, to: version, replacing: old, before: before,
                                                            run: shell, report: { _ in }) }
            let time = String(format: "%.1f s", Date().timeIntervalSince(start))
            switch end {
            case .success(let end): return "\(end) in \(time)"
            case .failure(let error): return "refused: \(error.localizedDescription) in \(time)"
            }
        }

        let old = "2026.12.1", new = "2026.12.2"
        check(release(old), "unpacked \(old)")
        let first = turn(to: old, from: nil)
        check(first.hasPrefix("done"), "first install", first)
        // A quick tunnel needs a few seconds for its first connection.
        for _ in 0..<15 where health()?.reading.connected != true { Thread.sleep(forTimeInterval: 2) }
        check(health()?.reading.connected == true, "connected to Cloudflare")
        _ = shell("mkdir -p \(folder)/state; echo mine > \(folder)/state/sign-in")

        check(release(new), "unpacked \(new)")
        let update = turn(to: new, from: old)
        check(update.hasPrefix("done") && health()?.version == new, "updated \(old) to \(new), connected again", update)
        print("      \(size())")

        check(unpack("9.0", making: "printf '#!/bin/sh\\ncase $* in *--version*) exit 0;; esac\\nexit 1\\n' > \"$f\""), "unpacked a broken 9.0")
        let broken = turn(to: "9.0", from: new)
        check(broken.hasPrefix("rolledBack") && health()?.version == new, "9.0 dies when run: went back to \(new)", broken)
        for _ in 0..<15 where health()?.reading.connected != true { Thread.sleep(forTimeInterval: 2) }
        check(health()?.reading.connected == true, "\(new) connected again after going back")
        check(unpack("9.1", making: "printf 'not a program' > \"$f\""), "unpacked an unusable 9.1")
        let unusable = turn(to: "9.1", from: new)
        check(unusable.hasPrefix("refused") && health()?.reading.connected == true, "9.1 cannot run: refused, \(new) kept serving", unusable)

        check(release(old), "unpacked \(old) again")
        _ = turn(to: old, from: new)
        print("      \(size())")
        let same = shell(ExtensionGuestScripts.housekeeping([definition])) ?? ""
        check(same.contains("\(id) \(new) same"), "previous version kept while the VM runs", same)
        _ = shell("rm -f /run/dockz-ext/\(id).switched")
        let booted = shell(ExtensionGuestScripts.housekeeping([definition])) ?? ""
        check(ExtensionGuestScripts.parseBootedSinceUpdate(booted) == [id], "a boot since the update is noticed", booted)
        ExtensionStore.judgeAfterBoot(definition, run: shell) { check(false, "judged \($0) bad: \($1)") }
        let after = size()
        check(after.hasSuffix("versions \(old)"), "one version left", after)
        check(shell("cat \(folder)/state/sign-in") == "mine", "the extension's state survived everything")

        check(ExtensionGuestScripts.parseRemoved(shell(ExtensionGuestScripts.remove(id)) ?? ""), "removed")
        let left = shell("ls -d \(folder) /etc/init.d/dockz-ext.\(id) /run/dockz-ext/\(id).switched 2>/dev/null; "
            + "ps -o args | grep '[2]0998'") ?? "?"
        check(left.isEmpty, "nothing left in the VM", left)
        exit(failed == 0 ? 0 : 1)
    }
}
