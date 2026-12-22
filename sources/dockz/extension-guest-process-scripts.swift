import Foundation

/// Shell lines for programs an extension starts besides its service (a
/// sign-in waiting for the user, one process per shared port): started
/// detached with a pidfile, checked and stopped by that pidfile only.
extension ExtensionGuestScripts {
    /// Stops a process started with its pid written to `pidfile`, then
    /// deletes the pidfile. Only that pid is signalled, never a process
    /// found by name: another copy of the same program may belong to
    /// something else.
    static func killByPidfile(_ pidfile: String) -> String {
        killByPidfile(word: quoted(pidfile))
    }

    /// The same for a pidfile named by a shell word, e.g. "$f" in a loop.
    static func killByPidfile(word file: String) -> String {
        "p=$(cat \(file) 2>/dev/null); case $p in ''|*[!0-9]*) ;; *) kill \"$p\" 2>/dev/null ;; esac; rm -f \(file)"
    }

    /// Stops what was started with startDetached and its pidfile, children
    /// included, then deletes the pidfile. For a forking server (socat
    /// fork): each child holds a live connection, and a child left behind
    /// keeps sending a reused connection to the old destination. startDetached runs the program as
    /// a session and group leader, so the pid is also the group id. The plain
    /// pid is signalled when there is no such group (a stub setsid in tests).
    /// `wait` lets a restart bind the same port again.
    static func killGroupByPidfile(_ pidfile: String, wait: Bool = false) -> String {
        killGroupByPidfile(word: quoted(pidfile), wait: wait)
    }

    static func killGroupByPidfile(word file: String, wait: Bool = false) -> String {
        let waiting = wait
            ? "; i=0; while [ $i -lt 30 ] && kill -0 \"$p\" 2>/dev/null; do sleep 0.1; i=$((i+1)); done" : ""
        return "p=$(cat \(file) 2>/dev/null); case $p in ''|*[!0-9]*) ;; *) "
            + "kill -TERM -\"$p\" 2>/dev/null || kill \"$p\" 2>/dev/null\(waiting) ;; esac; rm -f \(file)"
    }

    /// Starts `command` (already quoted for sh) in its own session, stdio
    /// from /dev/null and into `log`: a child holding the guest shell's
    /// socket keeps the 2378 session open (see activate). The pid is written
    /// by the child itself before exec, so it is right whether or not
    /// setsid forks. `home`, when given, becomes HOME for the program.
    static func startDetached(_ command: String, pidfile: String, log: String, home: String? = nil) -> String {
        let inner = "echo $$ > \(quoted(pidfile)); exec \(command)"
        let environment = home.map { "HOME=\(quoted($0)) " } ?? ""
        return "\(environment)setsid sh -c \(quoted(inner)) </dev/null >\(quoted(log)) 2>&1 &"
    }

    /// Sets $a to 1 when the pid in `pidfile` is alive, else 0.
    static func aliveByPidfile(_ pidfile: String) -> String {
        aliveByPidfile(word: quoted(pidfile))
    }

    static func aliveByPidfile(word file: String) -> String {
        "p=$(cat \(file) 2>/dev/null); a=0; case $p in ''|*[!0-9]*) ;; *) kill -0 \"$p\" 2>/dev/null && a=1 ;; esac"
    }
}
