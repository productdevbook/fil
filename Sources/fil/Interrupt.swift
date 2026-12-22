import Darwin
import Dispatch
import Foundation
import ScanCore

/// Ctrl-C during the scan phase of `scan`, `list`, `clean` and `dupes` (chapter 05 §1.5) and while `dupes` compares: the
/// first SIGINT cancels the run's token and restores the default action, so a second one ends the process at once.
final class ScanInterrupt: @unchecked Sendable {
    let token = CancelToken()
    private let source: any DispatchSourceSignal
    /// Counts every SIGINT, also one whose handler has not run yet when `finish` is called.
    private let counter = kqueue()

    /// Counter and source first, then SIG_IGN: a Ctrl-C in the setup gap takes the default action instead of being lost.
    init() {
        var add = kevent(
            ident: UInt(SIGINT), filter: Int16(EVFILT_SIGNAL), flags: UInt16(EV_ADD), fflags: 0, data: 0, udata: nil)
        _ = kevent(counter, &add, 1, nil, 0, nil)
        let token = token
        source = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
        source.setEventHandler {
            token.cancel()
            signal(SIGINT, SIG_DFL)
        }
        source.resume()
        signal(SIGINT, SIG_IGN)
    }

    #if DEBUG
        /// For tests of the `fil` binary: with the line `fault` in `FIL_TEST_FAULTS` the process sends itself SIGINT.
        func sendTestSignal(_ fault: String) {
            let faults = ProcessInfo.processInfo.environment["FIL_TEST_FAULTS"] ?? ""
            if faults.split(separator: "\n").contains(Substring(fault)) { kill(getpid(), SIGINT) }
        }
    #endif

    /// Ends the scan phase, once: SIGINT has its default action again (`clean --yes` installs its own handler later).
    /// The token is then set when any Ctrl-C arrived before.
    func finish() {
        source.cancel()
        signal(SIGINT, SIG_DFL)
        var event = kevent()
        var now = timespec()
        if kevent(counter, nil, 0, &event, 1, &now) > 0 { token.cancel() }
        close(counter)
    }
}

/// The run was stopped by Ctrl-C: clears the progress line, says so on stderr and exits 130. Nothing goes to stdout.
func exitInterrupted(
    _ spinner: Progress? = nil, _ message: String = "interrupted; no snapshot was saved"
) -> Never {
    spinner?.finish()
    FileHandle.standardError.write(Data("fil: \(message)\n".utf8))
    exit(130)
}

/// `Scanner.scan` that exits 130 when the token stops it. Call it inside `withPath`, which would turn a
/// `CancellationError` into a message and exit 1.
func scanOrExit(
    _ path: String, options: ScanOptions, progress: ScanProgress? = nil, cancel: CancelToken, spinner: Progress? = nil
) throws -> DiskTree {
    do {
        return try Scanner.scan(path, options: options, progress: progress, cancel: cancel)
    } catch is CancellationError {
        exitInterrupted(spinner)
    }
}
