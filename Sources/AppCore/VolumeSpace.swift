import Foundation

/// Free space of a volume (10 §3): what Finder and System Settings show.
public struct VolumeSpace: Sendable, Equatable {
    public let bytes: Int64
    public let volumeName: String

    public init(bytes: Int64, volumeName: String) {
        self.bytes = bytes
        self.volumeName = volumeName
    }

    /// One system call. `volumeAvailableCapacityForImportantUsage` counts the space macOS can free by itself
    /// (purgeable caches, old local snapshots), as Finder does (decision D17). Nil when the call fails.
    public static func available(at path: String) -> VolumeSpace? {
        let keys: Set<URLResourceKey> = [.volumeAvailableCapacityForImportantUsageKey, .volumeLocalizedNameKey]
        guard let values = try? URL(fileURLWithPath: path).resourceValues(forKeys: keys),
            let bytes = values.volumeAvailableCapacityForImportantUsage
        else { return nil }
        return VolumeSpace(bytes: bytes, volumeName: values.volumeLocalizedName ?? "")
    }
}
