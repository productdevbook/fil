import CleanCore
import Dispatch
import ScanCore

/// The "Duplicate files" section of the Cleanup tab (09 §9.6). It starts only when the user asks.
public enum DuplicatesPhase: Sendable, Equatable {
    case idle
    case comparing
    case ready
    /// Stopped by the user: no result, the button again.
    case stopped
}

/// The counters of a running compare, read from the model's timer. All zero until the files are picked.
public struct DuplicateProgressSnapshot: Sendable, Equatable {
    public var files = 0
    public var totalFiles = 0
    public var bytes: Int64 = 0
    public var totalBytes: Int64 = 0

    public init() {}

    init(_ p: DuplicateProgress) {
        files = p.files
        totalFiles = p.totalFiles
        bytes = p.bytes
        totalBytes = p.totalBytes
    }

    public var fraction: Double { totalBytes > 0 ? min(1, Double(bytes) / Double(totalBytes)) : 0 }
}

/// CleanCore's two steps, a seam so that tests work with small files and can hold a compare.
public protocol DuplicateFinder: Sendable {
    func plan(tree: DiskTree, home: String, listed: [Candidate]) -> Duplicates.Plan
    /// Blocks its thread; throws `CancellationError` when `cancel` is set.
    func compare(_ plan: Duplicates.Plan, light: Bool, progress: DuplicateProgress, cancel: CancelToken) throws
        -> Duplicates.Result
}

public struct SystemDuplicateFinder: DuplicateFinder {
    public init() {}

    public func plan(tree: DiskTree, home: String, listed: [Candidate]) -> Duplicates.Plan {
        Duplicates.plan(tree: tree, home: home, listed: listed)
    }

    public func compare(_ plan: Duplicates.Plan, light: Bool, progress: DuplicateProgress, cancel: CancelToken) throws
        -> Duplicates.Result
    {
        try Duplicates.compare(plan, light: light, progress: progress, cancel: cancel)
    }
}

extension DuplicateFinder {
    /// Runs `compare` on a queue of its own, as it blocks its thread; nil when it was stopped.
    func compareOnQueue(
        _ plan: Duplicates.Plan, light: Bool, progress: DuplicateProgress, cancel: CancelToken
    ) async -> Duplicates.Result? {
        await withCheckedContinuation { c in
            DispatchQueue(label: "fil.duplicates", qos: .utility).async {
                c.resume(returning: try? compare(plan, light: light, progress: progress, cancel: cancel))
            }
        }
    }
}

/// A group of files with the same content as the tab shows it: without the files that left it since the compare. At
/// least one file always stays: the first one that is not chosen is the kept copy.
public struct DuplicateSet: Sendable, Identifiable {
    private let group: DuplicateGroup
    private var gone: Set<String> = []
    /// Two or more, in the order in which they are kept; at least one may be moved.
    public private(set) var files: [DuplicateFile]

    public init(_ group: DuplicateGroup) {
        self.group = group
        self.files = group.files
    }

    public var id: String { group.id }
    /// Bytes of each file.
    public var size: Int64 { group.size }

    public func kept(choice: Set<String>) -> DuplicateFile? { files.first { !choice.contains($0.id) } }

    /// Whether the checkbox of the file can be clicked: always to uncheck it, and to check it only when the file may
    /// be moved and another one is still unchecked.
    public func canToggle(_ file: DuplicateFile, choice: Set<String>) -> Bool {
        if choice.contains(file.id) { return true }
        return file.stays == nil && files.contains { $0.id != file.id && !choice.contains($0.id) }
    }

    /// The Trash candidates for the chosen files; nil when no file would stay.
    public func candidates(choice: Set<String>) -> [Candidate]? {
        guard kept(choice: choice) != nil else { return nil }
        // A file that is gone is passed as chosen too, so that it is never taken for the kept copy.
        return group.candidates(moving: choice.union(gone))?.filter { !gone.contains($0.id) }
    }

    /// The group without these files; nil when fewer than two are left, or none that may be moved.
    func without(_ ids: Set<String>) -> DuplicateSet? {
        var out = self
        out.gone.formUnion(ids)
        out.files.removeAll { ids.contains($0.id) }
        return out.files.count > 1 && out.files.contains { $0.stays == nil } ? out : nil
    }
}
