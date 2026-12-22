import Foundation

/// Shell scripts the host runs over the guest shell (2378) to manage
/// installed extensions, and the parsers for what they print. The receiver
/// on 2381 only unpacks a version. These run it, report on it and remove it
/// (extension-version-scripts.swift switches versions). See guest/rootfs/etc/init.d/dockz-ext for the layout.
enum ExtensionGuestScripts {
    static let statusMarker = "DOCKZ-EXT-STATUS"
    static let activatedMarker = "DOCKZ-EXT-ACTIVE"
    static let removedMarker = "DOCKZ-EXT-REMOVED"

    /// What the guest says about one extension.
    struct Status: Equatable {
        /// waiting: installed, the user has not set it up (or the VM booted
        /// since and the host has not given its secret back yet).
        enum Service: String { case running, stopped, waiting, none }

        /// nil when nothing is installed in the guest.
        let version: String?
        let kilobytes: Int
        let service: Service
        /// The version an update replaced, kept to go back to.
        var previous: String?
    }

    /// Single-quotes a value for sh. Values here come from the catalog and
    /// release metadata (already checked), quoting is a second line of defence.
    static func quoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// The service.conf the generic init script sources.
    static func serviceConf(_ spec: ExtensionServiceSpec) -> String {
        """
        EXT_COMMAND=\(quoted(spec.command))
        EXT_ARGS=\(quoted(spec.arguments.joined(separator: " ")))
        EXT_MODULES=\(quoted(spec.modules.joined(separator: " ")))
        EXT_FENCE=\(quoted(spec.fence ?? ""))
        EXT_REQUIRES=\(quoted(spec.requires ?? ""))

        """
    }

    static func parseActivated(_ output: String) -> String? {
        line(after: activatedMarker, in: output)
    }

    /// One status line per extension. On the way, an installed extension
    /// whose service.conf differs from what this app wants gets the new one
    /// and a restart: changing how an extension runs (arguments, modules)
    /// needs no reinstall, and state/ is kept.
    static func status(_ definitions: [ExtensionDefinition]) -> String {
        definitions.map { definition in
            let id = definition.id
            let instance = "dockz-ext.\(id)"
            return """
            d=\(quoted(folder(id)))
            v=$(readlink "$d/current" 2>/dev/null); v=${v##*/}
            o=$(readlink "$d/previous" 2>/dev/null); o=${o##*/}
            \(syncServiceConf(definition))
            k=0; [ -d "$d" ] && k=$(du -sk "$d" | cut -f1)
            if [ -e /etc/init.d/\(instance) ]; then
              if rc-service \(instance) status >/dev/null 2>&1; then s=running; else s=stopped; fi
            else s=none; fi
            \(waitingCheck(definition))
            echo "\(statusMarker) \(id) ${v:--} $k $s ${o:--}"
            """
        }.joined(separator: "\n")
    }

    /// Rewrites service.conf and restarts the service when the extension is
    /// installed and its conf differs. Only acts on a registered instance, so
    /// a service the user never started stays off.
    private static func syncServiceConf(_ definition: ExtensionDefinition) -> String {
        guard let spec = definition.service else { return ":" }
        let instance = "dockz-ext.\(definition.id)"
        return """
        if [ -n "$v" ] && [ -e /etc/init.d/\(instance) ]; then
          printf '%s' \(quoted(serviceConf(spec))) > "$d/service.conf.want"
          if cmp -s "$d/service.conf.want" "$d/service.conf"; then rm -f "$d/service.conf.want"
          else mv -f "$d/service.conf.want" "$d/service.conf"
            rc-service \(instance) restart </dev/null >/dev/null 2>&1; fi
        fi
        """
    }

    /// A service whose required file is missing reports waiting.
    private static func waitingCheck(_ definition: ExtensionDefinition) -> String {
        guard let required = definition.service?.requires else { return ":" }
        return "[ -n \"$v\" ] && [ \"$s\" != running ] && [ ! -s \(quoted(required)) ] && s=waiting"
    }

    /// Writes the required file (mode 0600, through the shell's own printf
    /// so the secret is never a process argument) and starts the service.
    /// Ends with the same marker as activate: running or failed.
    static func provide(_ definition: ExtensionDefinition, secret: String) -> String? {
        guard let spec = definition.service, let required = spec.requires else { return nil }
        let dir = folder(definition.id)
        let instance = "dockz-ext.\(definition.id)"
        let parent = (required as NSString).deletingLastPathComponent
        return """
        d=\(quoted(dir))
        [ -x "$d/current/"\(quoted(spec.command)) ] || { echo 'DOCKZ-EXT-ERR not installed'; exit 1; }
        printf '%s' \(quoted(serviceConf(spec))) > "$d/service.conf"
        ln -sf dockz-ext /etc/init.d/\(instance)
        (umask 077; mkdir -p \(quoted(parent)) && printf '%s' \(quoted(secret)) > \(quoted(required)))
        if rc-service \(instance) restart </dev/null >/dev/null 2>&1; then s=running; else s=failed; fi
        echo "\(activatedMarker) $s"
        """
    }

    /// Stops the service and deletes the required file: back to waiting.
    static func withdraw(_ definition: ExtensionDefinition) -> String? {
        guard let required = definition.service?.requires else { return nil }
        let instance = "dockz-ext.\(definition.id)"
        return """
        [ -e /etc/init.d/\(instance) ] && rc-service \(instance) stop </dev/null >/dev/null 2>&1
        rm -f \(quoted(required))
        echo \(removedMarker)
        """
    }

    static func parseStatus(_ output: String) -> [String: Status] {
        var result: [String: Status] = [:]
        for line in output.split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: " ").map(String.init)
            guard fields.count == 6, fields[0] == statusMarker, let kilobytes = Int(fields[3]),
                  let service = Status.Service(rawValue: fields[4]) else { continue }
            result[fields[1]] = Status(version: fields[2] == "-" ? nil : fields[2],
                                       kilobytes: kilobytes, service: service,
                                       previous: fields[5] == "-" ? nil : fields[5])
        }
        return result
    }

    /// Stops and unregisters the service, deletes every file of the
    /// extension (programs, state, log) and trims the freed space.
    static func remove(_ id: String) -> String {
        let instance = "dockz-ext.\(id)"
        return """
        if [ -e /etc/init.d/\(instance) ]; then
          rc-service \(instance) stop </dev/null >/dev/null 2>&1
          rc-update del \(instance) default >/dev/null 2>&1
          rm -f /etc/init.d/\(instance)
        fi
        conf=$(EXT_FENCE=; EXT_REQUIRES=; . \(quoted(folder(id) + "/service.conf")) 2>/dev/null
               echo "$EXT_FENCE|$EXT_REQUIRES")
        fence=${conf%%|*} required=${conf#*|}
        [ -n "$fence" ] && /usr/local/bin/dockz-ext-fence --remove "$fence" >/dev/null
        case $required in /run/*) rm -f "$required" ;; esac
        rm -rf \(quoted(folder(id))) /var/log/\(instance).log
        echo \(removedMarker)
        setsid fstrim / </dev/null >/dev/null 2>&1 &
        """
    }

    static func parseRemoved(_ output: String) -> Bool {
        output.split(whereSeparator: \.isNewline).contains { $0.trimmingCharacters(in: .whitespaces) == removedMarker }
    }

    static func line(after marker: String, in output: String) -> String? {
        for line in output.split(whereSeparator: \.isNewline) {
            let text = line.trimmingCharacters(in: .whitespaces)
            if text.hasPrefix(marker + " ") { return String(text.dropFirst(marker.count + 1)) }
        }
        return nil
    }
}
