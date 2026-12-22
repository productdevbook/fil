import Darwin
import Foundation

/// A volume as the Trash lookup sees it: the folder it is mounted at and its device.
public struct VolumeIdentity: Sendable, Equatable {
    public let root: String
    public let device: Int64

    public init(root: String, device: Int64) {
        self.root = root
        self.device = device
    }
}

/// Where the Trash folders are (10 §4.1).
public enum TrashLocations {
    /// `<home>/.Trash` always (where `Cleanup.execute` moves items), and `<volume root>/.Trashes/<uid>` of the
    /// scanned root's volume when that volume is not the home folder's (Finder moves items there). A pure function:
    /// `volumeOf` maps a path to its volume, tests pass their own.
    public static func roots(
        home: String, scannedRoot: String, uid: uid_t, volumeOf: (String) -> VolumeIdentity?
    ) -> [String] {
        var roots = [home + "/.Trash"]
        guard let scanned = volumeOf(scannedRoot), let homeVolume = volumeOf(home) else { return roots }
        if scanned.root != homeVolume.root && scanned.device != homeVolume.device {
            let base = scanned.root == "/" ? "" : scanned.root
            roots.append("\(base)/.Trashes/\(uid)")
        }
        return roots
    }

    /// `lstat`'s modification time of each root, in ns; a root that cannot be read has none (10 §11).
    public static func modificationTimes(_ roots: [String]) -> [String: Int64] {
        var times: [String: Int64] = [:]
        for root in roots {
            var st = stat()
            guard lstat(root, &st) == 0 else { continue }
            times[root] = Int64(st.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(st.st_mtimespec.tv_nsec)
        }
        return times
    }

    /// The volume of a path: its mount folder (`volumeURLKey`) and `lstat`'s device.
    public static let systemVolumeOf: @Sendable (String) -> VolumeIdentity? = { path in
        var st = stat()
        guard lstat(path, &st) == 0,
            let root = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.volumeURLKey]).volume?.path
        else { return nil }
        return VolumeIdentity(root: root, device: Int64(st.st_dev))
    }
}
