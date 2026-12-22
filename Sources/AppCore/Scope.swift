import Darwin
import Foundation
import ScanCore

/// What the app scans (09 §4).
public enum Scope: Sendable, Equatable {
    case home
    case disk
    /// A folder the user picked; the path is already resolved with `realpath`.
    case folder(String)

    /// `realpath(NSHomeDirectory())`, found once per launch. The launch argument `-FilHome DIR` (the app's counterpart
    /// of `fil list --home`) names another folder, so that a fixture can stand in for the home folder when the app is
    /// tried out. Only the command line counts; a stored default of that name has no effect.
    public static let homePath: String = home(arguments: CommandLine.arguments)

    /// The home folder for a list of launch arguments (`homePath` with the real ones).
    static func home(arguments: [String]) -> String {
        let home = LaunchArguments.value(for: "FilHome", in: arguments) ?? NSHomeDirectory()
        return resolved(home) ?? home
    }

    public var root: String {
        switch self {
        case .home: Self.homePath
        case .disk: "/"
        case .folder(let path): path
        }
    }

    /// The title shown in the toolbar: the home folder's name, the volume's localized name, the folder's name.
    public var title: String {
        switch self {
        case .home:
            return (Self.homePath as NSString).lastPathComponent
        case .disk:
            let values = try? URL(fileURLWithPath: "/").resourceValues(forKeys: [.volumeLocalizedNameKey])
            return values?.volumeLocalizedName ?? "Macintosh HD"
        case .folder(let path):
            return path == "/" ? "/" : (path as NSString).lastPathComponent
        }
    }

    /// The path with `home` written as `~`.
    public static func tilde(_ path: String, home: String) -> String {
        if path == home { return "~" }
        return PathBytes.relative(path, to: home).map { "~/" + $0 } ?? path
    }

    /// `realpath` of an existing directory; nil for anything else.
    public static func resolved(_ path: String) -> String? {
        guard let r = realpath(path, nil) else { return nil }
        defer { free(r) }
        let resolved = String(cString: r)
        var st = stat()
        guard stat(resolved, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { return nil }
        return resolved
    }
}

/// Debug overrides (`-FilHome`, `-FilTab`, `-FilFullDiskAccess`) come from the launch arguments only: never from the
/// stored defaults, where a stray `defaults write` would silently change what the app scans, and never written.
public enum LaunchArguments {
    /// The value after `-key` in `arguments` (the first one is the program's name); nil when absent or last.
    public static func value(for key: String, in arguments: [String] = CommandLine.arguments) -> String? {
        guard let i = arguments.dropFirst().firstIndex(of: "-" + key), i + 1 < arguments.count else { return nil }
        return arguments[i + 1]
    }
}

/// Time of a last-known result (chapter 03 §9 rule 2): `HH:mm` when today, `d MMM HH:mm` otherwise, from the scan
/// start of the shown tree. 24-hour in every locale.
public enum LastKnownTime {
    public static func text(
        scanStart nanoseconds: Int64, now: Date = Date(), calendar: Calendar = .current, locale: Locale = .current
    ) -> String {
        let date = Date(timeIntervalSince1970: Double(nanoseconds) / 1e9)
        let template = calendar.isDate(date, inSameDayAs: now) ? "Hm" : "dMMMHm"
        let f = DateFormatter()
        f.locale = locale
        f.calendar = calendar
        f.timeZone = calendar.timeZone
        f.setLocalizedDateFormatFromTemplate(template)
        return f.string(from: date)
    }
}

/// The counters of a running scan, read from the model's timer.
public struct ProgressSnapshot: Sendable, Equatable {
    public var dirs: Int64 = 0
    public var files: Int64 = 0
    public var bytes: Int64 = 0
    public init() {}
}

/// Everything the status line says, without words: the view turns it into localized text (09 §5.3, §12).
public enum StatusLine: Sendable, Equatable {
    case idle
    /// `Results from 12:05 · updating…`
    case lastKnownUpdating(time: String)
    /// `Results from 12:05 · updating after cleanup…`
    case lastKnownUpdatingAfterCleanup(time: String)
    /// `Results from 12:05 · scanning again: <reason> · 1,234 files · 412 GB so far`
    case lastKnownScanning(time: String, reason: ScanReason?, files: Int64, bytes: Int64)
    /// `Scanning… 1,234 files · 48 folders · 412 GB so far`
    case scanning(files: Int64, dirs: Int64, bytes: Int64, reason: ScanReason?)
    /// `Results from 12:05 · could not scan again: <message>`
    case lastKnownFailed(time: String, message: String)
    /// No result at all.
    case failed(message: String)
    /// `Results from 12:05 · stopped`: the user stopped the scan or update; the last-known view stays (10 §2.4).
    case lastKnownStopped(time: String)
    /// `Scan stopped`: stopped before anything was shown.
    case stopped
    /// `412 GB on disk · 1,234 files · full scan · 7.4 s`; `shared` is the bytes clones share, when non-zero.
    case current(bytes: Int64, files: Int64, allocated: Bool, summary: ScanSummary, shared: Int64)

    public static func make(
        state: SessionState, progress: ProgressSnapshot, allocated: Bool, now: Date = Date(),
        calendar: Calendar = .current, locale: Locale = .current
    ) -> StatusLine {
        func time() -> String {
            LastKnownTime.text(
                scanStart: state.view?.scanStart ?? 0, now: now, calendar: calendar, locale: locale)
        }
        switch state.phase {
        case .idle:
            return .idle
        case .updating:
            return .lastKnownUpdating(time: time())
        case .updatingAfterCleanup:
            return .lastKnownUpdatingAfterCleanup(time: time())
        case .scanning(let reason):
            if state.view != nil {
                return .lastKnownScanning(time: time(), reason: reason, files: progress.files, bytes: progress.bytes)
            }
            return .scanning(files: progress.files, dirs: progress.dirs, bytes: progress.bytes, reason: reason)
        case .failed(let message):
            return state.view != nil ? .lastKnownFailed(time: time(), message: message) : .failed(message: message)
        case .stopped:
            return state.view != nil ? .lastKnownStopped(time: time()) : .stopped
        case .current(let summary):
            guard let v = state.view else { return .idle }
            return .current(
                bytes: allocated ? v.totalAlloc(of: 0) : v.totalCloneAware(of: 0), files: v.totalFiles(of: 0),
                allocated: allocated, summary: summary, shared: allocated ? 0 : v.sharedByClones)
        }
    }
}
