import Foundation

/// Shell scripts that change which version of an extension runs. An update
/// is a trial: `activate` keeps the version it replaces as `previous`, the
/// host asks the new one how it is (extension-health.swift), then either
/// `tidy` keeps it or `rollBack` returns to the previous one. state/ is
/// outside the version folders and no script here touches it.
///
/// `previous` alone marks an update that may still be undone. It goes after
/// the new version also survived a VM boot, or 24 h (`settle`), so at rest
/// the VM holds one copy. /run/dockz-ext/<id>.switched is on tmpfs: missing
/// beside a `previous` it means the VM booted since the switch.
extension ExtensionGuestScripts {
    static let keptMarker = "DOCKZ-EXT-KEPT"

    static func folder(_ id: String) -> String {
        "\(ExtensionCatalog.guestRoot)/\(id)"
    }

    private static func switchedMark(_ id: String) -> String {
        "/run/dockz-ext/\(id).switched"
    }

    /// Switches to a version the receiver unpacked and starts or restarts
    /// the service. Its programs must run first: a build that cannot (wrong
    /// architecture, damaged) is refused while the old one keeps serving.
    /// Deletes no version, `tidy` does once the new one is known to be good.
    ///
    /// Everything started from here takes its stdio from /dev/null: a child
    /// still holding the session socket kept the 2378 session open until the
    /// guest shut down (rootfs sync, 2026-12-21).
    static func activate(_ definition: ExtensionDefinition, version: String) -> String {
        let programs = definition.programs.map(quoted).joined(separator: " ")
        return """
        d=\(quoted(folder(definition.id))) n=\(quoted(version))
        [ -d "$d/versions/$n" ] || { echo 'DOCKZ-EXT-ERR version missing'; exit 1; }
        old=$(readlink "$d/current" 2>/dev/null); old=${old##*/}
        for p in \(programs); do
          "$d/versions/$n/$p" --version </dev/null >/dev/null 2>&1 && continue
          [ "$old" = "$n" ] || rm -rf "$d/versions/$n"
          echo "DOCKZ-EXT-ERR $p does not run in the VM"; exit 1
        done
        if [ -n "$old" ] && [ "$old" != "$n" ] && [ -d "$d/versions/$old" ]; then
          mkdir -p /run/dockz-ext && : > \(quoted(switchedMark(definition.id)))
          ln -sfn "versions/$old" "$d/previous" || { echo 'DOCKZ-EXT-ERR cannot switch'; exit 1; }
        fi
        ln -sfn "versions/$n" "$d/current" || { echo 'DOCKZ-EXT-ERR cannot switch'; exit 1; }
        \(startCurrent(definition))
        """
    }

    /// Back to the version before the last switch. The failed one is deleted.
    static func rollBack(_ definition: ExtensionDefinition) -> String {
        """
        d=\(quoted(folder(definition.id)))
        old=$(readlink "$d/previous" 2>/dev/null); old=${old##*/}
        [ -n "$old" ] && [ -d "$d/versions/$old" ] || { echo 'DOCKZ-EXT-ERR no previous version'; exit 1; }
        ln -sfn "versions/$old" "$d/current" || { echo 'DOCKZ-EXT-ERR cannot switch'; exit 1; }
        rm -f "$d/previous"
        \(startCurrent(definition))
        \(tidy(definition.id))
        """
    }

    /// The new version proved itself: the previous one goes.
    static func settle(_ id: String) -> String {
        "rm -f \(quoted(folder(id) + "/previous"))\n\(tidy(id))"
    }

    /// Writes service.conf and (re)starts the service on `current`, when the
    /// extension has one. Prints activatedMarker with how that went.
    private static func startCurrent(_ definition: ExtensionDefinition) -> String {
        guard let spec = definition.service else {
            return "rm -f \"$d/service.conf\"\necho '\(activatedMarker) none'"
        }
        let instance = "dockz-ext.\(definition.id)"
        let restart = "if rc-service \(instance) restart </dev/null >/dev/null 2>&1; then s=running; else s=failed; fi"
        let start = spec.requires.map { "if [ -s \(quoted($0)) ]; then \(restart); else s=waiting; fi" }
            ?? "rc-update add \(instance) default >/dev/null 2>&1\n\(restart)"
        return """
        printf '%s' \(quoted(serviceConf(spec))) > "$d/service.conf"
        ln -sf dockz-ext /etc/init.d/\(instance)
        \(start)
        echo "\(activatedMarker) $s"
        """
    }

    /// Deletes what is neither the version in use nor the one kept to go
    /// back to, and the leftovers of a transfer that did not finish. fstrim
    /// only when something went, so the freed blocks leave disk.img on the
    /// Mac too. Never while a transfer runs (the store's queue sees to it).
    static func tidy(_ id: String) -> String {
        """
        d=\(quoted(folder(id))) freed=
        c=$(readlink "$d/current" 2>/dev/null); c=${c##*/}
        p=$(readlink "$d/previous" 2>/dev/null); p=${p##*/}
        if [ "$p" = "$c" ] || [ ! -d "$d/versions/$p" ]; then p=; fi
        [ -n "$p" ] || rm -f "$d/previous" \(quoted(switchedMark(id)))
        for v in "$d"/versions/* "$d"/versions/.incoming "$d"/incoming.partial "$d"/incoming.d; do
          [ -e "$v" ] || continue
          case ${v##*/} in "$c"|"$p") continue ;; esac
          rm -rf "$v"; freed=1
        done
        if [ -n "$freed" ]; then setsid fstrim / </dev/null >/dev/null 2>&1 & fi
        """
    }

    /// Once per VM boot: tidies every installed extension and reports each
    /// kept previous version, with whether the VM booted since the switch.
    static func housekeeping(_ definitions: [ExtensionDefinition]) -> String {
        definitions.map { definition in
            """
            if [ -d \(quoted(folder(definition.id))) ]; then
            \(tidy(definition.id))
            if [ -n "$p" ]; then
              b=booted; [ -e \(quoted(switchedMark(definition.id))) ] && b=same
              echo "\(keptMarker) \(definition.id) $p $b"
            fi
            fi
            """
        }.joined(separator: "\n")
    }

    /// Extension ids whose update has not been through a VM boot before this one.
    static func parseBootedSinceUpdate(_ output: String) -> [String] {
        output.split(whereSeparator: \.isNewline).compactMap { line in
            let fields = line.split(separator: " ").map(String.init)
            return fields.count == 4 && fields[0] == keptMarker && fields[3] == "booted" ? fields[1] : nil
        }
    }

    /// The guest's own reason when a script ended with DOCKZ-EXT-ERR.
    static func parseError(_ output: String) -> String? {
        line(after: ExtensionGuestTransfer.errorMarker, in: output)
    }
}
