import CleanCore
import Foundation
import MapCore
import ScanCore
import Synchronization

/// What the UI reads of a scanned tree: an immutable copy of the nodes, a child index and the safety of the nodes
/// that root a cleanup candidate. The app never reads a `DiskTree` itself (09 §3.1): the tree belongs to the
/// session while it updates, and after a failed update it is neither current nor last-known.
public struct TreeView: Sendable, MapSource {
    /// Whether the numbers are the state of the disk as of this run, or an older result shown with a label.
    public enum Currency: Sendable, Equatable {
        case current
        case lastKnown
    }

    private static let counter = Atomic<UInt64>(0)

    /// Unique per view; caches (layout) key on it.
    public let id: UInt64
    public let rootPath: String
    public let rootDev: dev_t
    /// ns since 1970 of the scan or update this view reflects.
    public let scanStart: Int64
    public let fullScanStart: Int64?
    public let currency: Currency
    /// Folders that are not dead.
    public let folderCount: Int

    let nodes: [DirNode]
    /// `childIDs[childStart[n] ..< childStart[n + 1]]` are the live children of node `n`, in id order.
    private let childStart: [Int32]
    private let childIDs: [Int32]
    private let safetyByNode: [Int32: Safety]
    /// The rule of the candidate that gave the node its safety.
    private let ruleByNode: [Int32: String]

    /// A view of `tree`. Call it on the session that owns the tree, and never for a tree after an `UpdateFailure`.
    public init(tree: DiskTree, currency: Currency, safety: [Int32: Safety] = [:]) {
        self.init(
            rootPath: tree.rootPath, rootDev: tree.rootDev, scanStart: tree.scanStart,
            fullScanStart: tree.fullScanStart, nodes: tree.nodes, currency: currency, safety: safety)
    }

    init(
        rootPath: String, rootDev: dev_t, scanStart: Int64, fullScanStart: Int64?, nodes: [DirNode],
        currency: Currency, safety: [Int32: Safety], rules: [Int32: String] = [:]
    ) {
        self.id = Self.counter.wrappingAdd(1, ordering: .relaxed).newValue
        self.rootPath = rootPath
        self.rootDev = rootDev
        self.scanStart = scanStart
        self.fullScanStart = fullScanStart
        self.currency = currency
        self.nodes = nodes
        self.safetyByNode = safety
        self.ruleByNode = rules
        // One pass counts live children per parent, a prefix sum gives the offsets, a second pass fills the ids.
        var start = [Int32](repeating: 0, count: nodes.count + 1)
        var live = 0
        for (i, n) in nodes.enumerated() where i > 0 && n.parent >= 0 {
            start[Int(n.parent) + 1] += 1
            live += 1
        }
        for i in 0..<nodes.count { start[i + 1] += start[i] }
        var fill = start
        var ids = [Int32](repeating: 0, count: live)
        for (i, n) in nodes.enumerated() where i > 0 && n.parent >= 0 {
            ids[Int(fill[Int(n.parent)])] = Int32(i)
            fill[Int(n.parent)] += 1
        }
        self.childStart = start
        self.childIDs = ids
        self.folderCount = live + 1
    }

    /// The same nodes with another currency (a new identity, so cached layouts are not reused).
    public func with(currency: Currency) -> TreeView {
        TreeView(
            rootPath: rootPath, rootDev: rootDev, scanStart: scanStart, fullScanStart: fullScanStart, nodes: nodes,
            currency: currency, safety: safetyByNode, rules: ruleByNode)
    }

    /// The same nodes coloured by the candidates whose paths are folders of this view (a new identity); the most
    /// careful safety wins, with its rule, where several candidates root the same folder. Candidates nobody can act on
    /// are not coloured.
    public func colouring(_ candidates: [Candidate]) -> TreeView {
        var safety: [Int32: Safety] = [:]
        var rules: [Int32: String] = [:]
        for c in candidates where c.isActionable {
            guard let n = node(at: c.path), n != 0 else { continue }
            if let known = safety[n], known >= c.safety { continue }
            safety[n] = c.safety
            rules[n] = c.ruleId
        }
        return TreeView(
            rootPath: rootPath, rootDev: rootDev, scanStart: scanStart, fullScanStart: fullScanStart, nodes: nodes,
            currency: currency, safety: safety, rules: rules)
    }

    /// `ATTR_CMN_FILEID` of the folder; 0 when its identity is unknown (09 §8.1).
    public func fileID(of id: Int32) -> UInt64 { nodes[Int(id)].fileID }

    /// `id` is a live folder of this view.
    public func contains(_ id: Int32) -> Bool {
        id == 0 || (id > 0 && Int(id) < nodes.count && nodes[Int(id)].parent >= 0)
    }

    public var isCurrent: Bool { currency == .current }

    // MARK: MapSource

    public func children(of id: Int32) -> ArraySlice<Int32> {
        let n = Int(id)
        guard n >= 0, n + 1 < childStart.count else { return [] }
        return childIDs[Int(childStart[n])..<Int(childStart[n + 1])]
    }
    public func totalAlloc(of id: Int32) -> Int64 { nodes[Int(id)].totalAlloc }
    public func ownAlloc(of id: Int32) -> Int64 { nodes[Int(id)].ownAlloc }
    public func totalCloneAware(of id: Int32) -> Int64 { nodes[Int(id)].totalCloneAware }
    public func ownCloneAware(of id: Int32) -> Int64 { nodes[Int(id)].ownCloneAware }
    public func name(of id: Int32) -> String { nodes[Int(id)].name }
    public func parent(of id: Int32) -> Int32? {
        let p = nodes[Int(id)].parent
        return p >= 0 ? p : nil
    }
    public func safety(of id: Int32) -> Safety? { safetyByNode[id] }
    /// The rule that flagged the folder or, as the map's colours are inherited, the nearest folder above it; nil when
    /// neither is a candidate (09 §7.4).
    public func ruleId(covering id: Int32) -> String? {
        var cur: Int32? = id
        while let n = cur {
            if safetyByNode[n] != nil { return ruleByNode[n] }
            cur = parent(of: n)
        }
        return nil
    }

    // MARK: Numbers for the list, the hover bar and the status line

    public func total(of id: Int32, mode: MapSizeMode) -> Int64 {
        mode == .cloneAware ? totalCloneAware(of: id) : totalAlloc(of: id)
    }
    public func own(of id: Int32, mode: MapSizeMode) -> Int64 {
        mode == .cloneAware ? ownCloneAware(of: id) : ownAlloc(of: id)
    }
    public func totalFiles(of id: Int32) -> Int64 { nodes[Int(id)].totalFiles }
    public func ownFiles(of id: Int32) -> Int64 { nodes[Int(id)].ownFiles }
    public func totalDirs(of id: Int32) -> Int64 { nodes[Int(id)].totalDirs }
    /// The folder could not be listed: its size is missing.
    public func isUnreadable(_ id: Int32) -> Bool { nodes[Int(id)].unreadable }
    /// The folder was listed in part: its size is too low.
    public func isIncomplete(_ id: Int32) -> Bool { nodes[Int(id)].incomplete }
    /// Allocated bytes shared by full clones and counted once in the clone-aware numbers.
    public var sharedByClones: Int64 { nodes[0].totalAlloc - nodes[0].totalCloneAware }

    /// Absolute path of a folder (the root's own path for 0).
    public func path(of id: Int32) -> String {
        var parts: [String] = []
        var i = Int(id)
        while i > 0 {
            parts.append(nodes[i].name)
            i = Int(nodes[i].parent)
        }
        let base = rootPath == "/" ? "" : rootPath
        return parts.isEmpty ? rootPath : base + "/" + parts.reversed().joined(separator: "/")
    }

    /// The folder at an absolute path, nil when it is not a live folder of this view.
    public func node(at path: String) -> Int32? {
        let base = rootPath == "/" ? "" : rootPath
        if path == rootPath { return 0 }
        guard path.hasPrefix(base + "/") else { return nil }
        var cur: Int32 = 0
        for comp in path.dropFirst(base.count + 1).split(separator: "/") {
            guard let next = children(of: cur).first(where: { nodes[Int($0)].name == comp }) else { return nil }
            cur = next
        }
        return cur
    }

    /// Folders from the root down to `id`.
    public func ancestry(of id: Int32) -> [Int32] {
        var out: [Int32] = [id]
        var cur = id
        while let p = parent(of: cur) {
            out.append(p)
            cur = p
        }
        return out.reversed()
    }
}
