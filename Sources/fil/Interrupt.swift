import Darwin
import Dispatch
import Foundation
import ScanCore

/// Ctrl-C during the scan phase of `scan`, `list`, `clean` and `dupes` (chapter 05 §1.5) and while `dupes` compares: the
/// first SIGINT cancels the run's token and restores the default action, so a second one ends the process at once.
final class ScanInterrupt: @unchecked Sendable {
    let token = CancelToken()
    private let source: any DispatchSourceSignal

    /// Source first, then SIG_IGN: a Ctrl-C in the setup gap takes the default action instead of being lost.
    init() {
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
        /// For tests of the `fil` binary: with the line `fault` in `FIL_TEST_FAULTS` the process sends itself SIGINT and
        /// waits (at most 10 s) until the handler has run.
        func sendTestSignal(_ fault: String) {
            let faults = ProcessInfo.processInfo.environment["FIL_TEST_FAULTS"] ?? ""
            guard faults.split(separator: "\n").contains(Substring(fault)) else { return }
            kill(getpid(), SIGINT)
            let deadline = ContinuousClock.now + .seconds(10)
            while !token.isCancelled, ContinuousClock.now < deadline { usleep(1_000) }
        }
    #endif

    /// Ends the scan phase: SIGINT has its default action again (`clean --yes` installs its own handler later).
    func finish() {
        source.cancel()
        signal(SIGINT, SIG_DFL)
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
