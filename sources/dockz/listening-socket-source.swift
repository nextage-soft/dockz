import Foundation

/// A bound socket watched by a DispatchSource, shared by every listener that
/// DockZ binds on the Mac (published TCP and UDP ports, kubectl forwards).
///
/// The fd may only be closed in the source's cancel handler, which runs
/// later, so the port is still bound when `stop` returns. Binding the same
/// port again right away failed with EADDRINUSE: a changed publish lost its
/// port until the next reconcile, and a kubectl forward moved to a new port.
/// `stop(onClosed:)` reports when the port is really free.
final class ListeningSocketSource {
    let fd: Int32
    private let source: DispatchSourceRead

    init(fd: Int32, queue: DispatchQueue, onReadable: @escaping () -> Void) {
        self.fd = fd
        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler(handler: onReadable)
        source.setCancelHandler { close(fd) }
        source.resume()
    }

    /// Stops watching and closes the socket. `onClosed` runs on the source's
    /// queue once the fd is closed, so the port can be bound again.
    func stop(onClosed: (() -> Void)? = nil) {
        let fd = self.fd
        source.setCancelHandler {
            close(fd)
            onClosed?()
        }
        source.cancel()
    }
}
