import Darwin
import Foundation
import ScanCore

/// How big the Trash is (10 §4.2).
public struct TrashSize: Sendable, Equatable {
    public var alloc: Int64
    public var cloneAware: Int64
    public var files: Int64
    /// Every folder that exists was read completely.
    public var complete: Bool
    /// At least one Trash folder could be opened (or none exists, which is an empty Trash).
    public var opened: Bool

    public init(alloc: Int64 = 0, cloneAware: Int64 = 0, files: Int64 = 0, complete: Bool = true, opened: Bool = true) {
        self.alloc = alloc
        self.cloneAware = cloneAware
        self.files = files
        self.complete = complete
        self.opened = opened
    }

    /// What the status bar says (10 §4.3).
    public enum Display: Sendable, Equatable {
        case empty
        case size(Int64)
        case atLeast(Int64)
        /// No Trash folder could be opened (no Full Disk Access): not 0.
        case unknown
    }

    public func bytes(allocated: Bool) -> Int64 { allocated ? alloc : cloneAware }

    public func display(allocated: Bool) -> Display {
        let n = bytes(allocated: allocated)
        if !opened { return .unknown }
        if !complete { return .atLeast(n) }
        return n == 0 ? .empty : .size(n)
    }
}

/// Measures the Trash folders with ScanCore, not by walking them here (10 §4.2).
public enum TrashMeasure {
    /// Sums the roots. A missing root counts 0; a root that cannot be opened (the Trash without Full Disk Access) or a
    /// folder below that is unreadable or incomplete makes the result incomplete, and when no root opened at all the
    /// size is unknown. No snapshot is loaded or saved.
    public static func measure(roots: [String]) -> TrashSize {
        var total = TrashSize()
        var existing = 0
        var openedCount = 0
        for root in roots {
            var st = stat()
            if lstat(root, &st) != 0 {
                if errno == ENOENT || errno == ENOTDIR { continue }
                existing += 1
                total.complete = false
                continue
            }
            existing += 1
            guard let tree = try? Scanner.scan(root, options: ScanOptions()), !tree.root.unreadable else {
                total.complete = false
                continue
            }
            openedCount += 1
            total.alloc += tree.root.totalAlloc
            total.cloneAware += tree.root.totalCloneAware
            total.files += tree.root.totalFiles
            if tree.nodes.contains(where: { !$0.isDead && ($0.unreadable || $0.incomplete) }) {
                total.complete = false
            }
        }
        total.opened = existing == 0 || openedCount > 0
        return total
    }
}
