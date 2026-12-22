import AppCore
import Foundation

extension StatusLine {
    /// The status line's text (09 §5.3). English source strings; the catalog translates them.
    var text: String {
        switch self {
        case .idle:
            return ""
        case .lastKnownUpdating(let time):
            return String(localized: "Results from \(time) · updating…", bundle: .module)
        case .lastKnownUpdatingAfterCleanup(let time):
            return String(localized: "Results from \(time) · updating after cleanup…", bundle: .module)
        case .lastKnownScanning(let time, let reason, let files, let bytes):
            let so = String(localized: "\(files) files · \(Format.bytes(bytes)) so far", bundle: .module)
            if let reason {
                return String(
                    localized: "Results from \(time) · scanning again: \(Words.text(reason)) · \(so)", bundle: .module)
            }
            return String(localized: "Results from \(time) · scanning again · \(so)", bundle: .module)
        case .scanning(let files, let dirs, let bytes, let reason):
            let line = String(
                localized: "Scanning… \(files) files · \(dirs) folders · \(Format.bytes(bytes)) so far",
                bundle: .module)
            return reason.map { line + " (\(Words.text($0)))" } ?? line
        case .lastKnownFailed(let time, let message):
            return String(localized: "Results from \(time) · could not scan again: \(message)", bundle: .module)
        case .failed(let message):
            return String(localized: "Could not scan: \(message)", bundle: .module)
        case .lastKnownStopped(let time):
            return String(localized: "Results from \(time) · stopped", bundle: .module)
        case .stopped:
            return String(localized: "Scan stopped", bundle: .module)
        case .current(let bytes, let files, let allocated, let summary, _):
            let size =
                allocated
                ? String(localized: "\(Format.bytes(bytes)) allocated", bundle: .module)
                : String(localized: "\(Format.bytes(bytes)) on disk", bundle: .module)
            let how: String
            switch summary.kind {
            case .fullScan: how = String(localized: "full scan", bundle: .module)
            case .upToDate: how = String(localized: "up to date from snapshot", bundle: .module)
            case .updated(let changes):
                how = String(localized: "updated from snapshot, \(changes) changes", bundle: .module)
            }
            var line =
                size + " · " + String(localized: "\(files) files", bundle: .module) + " · " + how + " · "
                + Format.duration(summary.duration)
            if summary.saveFailed {
                line +=
                    " · " + String(localized: "could not save the snapshot; the next open scans again", bundle: .module)
            }
            return line
        }
    }

    /// The second line: bytes that clones share and that are counted once.
    var sharedText: String? {
        guard case .current(_, _, _, _, let shared) = self, shared > 0 else { return nil }
        return String(localized: "\(Format.bytes(shared)) shared by clones, counted once", bundle: .module)
    }
}
