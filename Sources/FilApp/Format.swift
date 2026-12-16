import AppCore
import Foundation
import MapCore

/// The size picker's two values.
enum SizeChoice: Hashable {
    case onDisk
    case allocated

    init(_ mode: MapSizeMode) { self = mode == .allocated ? .allocated : .onDisk }
    var mode: MapSizeMode { self == .allocated ? .allocated : .cloneAware }
}

/// Number and path text shared by the views. Sizes use `ByteCountFormatter` (`.file`) as MapCore's `sizeText` does.
enum Format {
    static func bytes(_ n: Int64) -> String {
        let f = ByteCountFormatter()
        f.countStyle = .file
        return f.string(fromByteCount: n)
    }

    static func count(_ n: Int64) -> String { n.formatted(.number) }

    static func percent(_ share: Double) -> String { share.formatted(.percent.precision(.fractionLength(0))) }

    static func duration(_ d: Duration) -> String {
        let (s, atto) = d.components
        let seconds = Double(s) + Double(atto) / 1e18
        if seconds < 1 {
            return String(
                localized: "\((seconds * 1000).rounded().formatted(.number.precision(.fractionLength(0)))) ms",
                bundle: .module)
        }
        return String(localized: "\(seconds.formatted(.number.precision(.fractionLength(1)))) s", bundle: .module)
    }

    /// The home folder, resolved once (it needs `realpath` and `stat`); `tilde` runs for every row on every draw.
    private static let home = Scope.homePath

    /// The path with the home folder written as `~`.
    static func tilde(_ path: String) -> String {
        let home = home
        if path == home { return "~" }
        if path.hasPrefix(home + "/") { return "~" + path.dropFirst(home.count) }
        return path
    }
}
