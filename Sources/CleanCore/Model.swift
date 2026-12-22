import Foundation
import ScanCore

public enum Safety: String, Sendable, Comparable, CaseIterable {
    case safe, review, careful
    private var order: Int { self == .safe ? 0 : self == .review ? 1 : 2 }
    public static func < (a: Safety, b: Safety) -> Bool { a.order < b.order }
}

public enum Removal: Sendable, Equatable {
    case trash
    case command(argv: [String])
    case none
}

/// Why a candidate needs a closer look. The CLI prints `description` (English); a client localizes the cases.
public enum CandidateNote: Sendable, Equatable, CustomStringConvertible {
    case appRunning
    case macOSComponent
    case emptyTrashInFinder
    /// Build output or dependencies of a project (`kind` is the directory name); the project's sources (everything
    /// but the build folders and `.git`) were last changed `daysSinceManifest` days ago (chapter 04 §12.6).
    case projectArtifact(kind: String, daysSinceManifest: Int)
    /// An Android system image (`name` like "android-37.0 android-wear-signed arm64-v8a") that no emulator uses.
    case androidSystemImage(name: String)
    /// A simulator runtime (`name` like "tvOS 27.0 (24J360)") that no simulator uses.
    case simulatorRuntime(name: String)
    /// The size is Docker's own figure for data inside its virtual disk.
    case dockerEstimate
    /// A tool reported a cache folder other than its default (an environment variable or a config file moved it).
    case customCacheLocation(tool: String)
    /// The folder name that tells whose data a generic-rule item is (chapter 04 §12.2).
    case appData(app: String)
    /// A file in Downloads that arrived `daysSinceAdded` days ago (chapter 04 §12.7).
    case installer(daysSinceAdded: Int)
    /// A large file that no timestamp shows as touched for about `daysUntouched` days (chapter 04 §12.7). The
    /// number is approximate: the access time is lazy and a read leaves no file-system event.
    case largeOld(daysUntouched: Int)
    /// A file with the same content as `of` (relative to home), the copy that stays (chapter 04 §12.10).
    case duplicate(of: String)

    public var description: String {
        switch self {
        case .appRunning: "app is running"
        case .macOSComponent: "macOS component"
        case .emptyTrashInFinder: "Empty the Trash in Finder"
        case .projectArtifact(let kind, let days): "\(kind), project untouched \(days) days"
        case .androidSystemImage(let name): "\(name), no emulator uses it"
        case .simulatorRuntime(let name): "\(name), no simulator uses it"
        case .dockerEstimate: "size reported by Docker; its disk image shrinks later"
        case .customCacheLocation(let tool): "\(tool) keeps its cache in a non-default folder"
        case .appData(let app): app
        case .installer(let days): "downloaded \(days) days ago"
        case .largeOld(let days): "untouched about \(days) days"
        case .duplicate(let kept): "same content as \(kept)"
        }
    }
}

/// Device and inode of an item as seen at scan time; the Trash re-check compares them (chapter 04 §7.2).
public struct FileID: Sendable, Equatable {
    public let dev: dev_t
    public let ino: ino_t

    public init(dev: dev_t, ino: ino_t) {
        self.dev = dev
        self.ino = ino
    }
}

/// The ecosystem of a project artifact (chapter 04 §12.6.1). The raw value is used in group ids.
public enum ArtifactKind: String, Sendable, CaseIterable {
    case js, cargo, maven, gradle, dart, cocoapods, swiftpm, python, xcode

    /// Tool names, so they are not localized.
    public var displayName: String {
        switch self {
        case .js: "JavaScript"
        case .cargo: "Cargo"
        case .maven: "Maven"
        case .gradle: "Gradle"
        case .dart: "Flutter / Dart"
        case .cocoapods: "CocoaPods"
        case .swiftpm: "SwiftPM"
        case .python: "Python"
        case .xcode: "Xcode"
        }
    }
}

/// The project a `project-artifacts` folder belongs to (chapter 04 §12.6.2): a way to show and select candidates
/// together. It is never a removal target; `root` is never moved.
public struct CandidateGroup: Sendable, Hashable {
    /// `project-artifacts:<root relative to home>#<kind raw value>`.
    public let id: String
    /// `<repository>/<root inside it>`, or `<parent>/<root>` outside a repository.
    public let label: String
    public let kind: ArtifactKind
    /// Absolute path of the group root.
    public let root: String
    /// Days since the root's sources last changed.
    public let daysSinceChange: Int

    public init(id: String, label: String, kind: ArtifactKind, root: String, daysSinceChange: Int) {
        self.id = id
        self.label = label
        self.kind = kind
        self.root = root
        self.daysSinceChange = daysSinceChange
    }

    /// `<label> · <Kind> · <n> folders`, as the CLI prints it.
    public func title(folders: Int) -> String { "\(label) · \(kind.displayName) · \(folders) folders" }
}

public struct Candidate: Sendable {
    public let id: String
    public let ruleId: String
    public let path: String
    public let bytes: Int64
    public let safety: Safety
    public let note: CandidateNote?
    public let removal: Removal
    /// Identity of the folder at scan time; nil for external candidates. A `.trash` candidate without one is
    /// never moved.
    public let fileID: FileID?
    /// A single regular file (one link) instead of a folder; the Trash re-check expects `S_IFREG` then.
    public let isFile: Bool
    /// The project group of a `project-artifacts` folder (chapter 04 §12.6.2); nil for everything else.
    public let group: CandidateGroup?
    /// The rule pack entry that found it (chapter 11 §7.1); nil for built-in rules.
    public let pack: PackSource?
    /// For a copy of another file (rule `duplicates`): what is re-checked right before the move (chapter 04 §12.10).
    /// A `duplicates` candidate without it is never moved.
    public let duplicate: DuplicateProof?

    public init(
        id: String, ruleId: String, path: String, bytes: Int64, safety: Safety, note: CandidateNote? = nil,
        removal: Removal = .trash, fileID: FileID? = nil, isFile: Bool = false,
        group: CandidateGroup? = nil, pack: PackSource? = nil, duplicate: DuplicateProof? = nil
    ) {
        self.duplicate = duplicate
        self.pack = pack
        self.group = group
        self.isFile = isFile
        self.id = id
        self.ruleId = ruleId
        self.path = path
        self.bytes = bytes
        self.safety = safety
        self.note = note
        self.removal = removal
        self.fileID = fileID
    }

    /// The same candidate as a member of `group`.
    func withGroup(_ group: CandidateGroup?) -> Candidate {
        Candidate(
            id: id, ruleId: ruleId, path: path, bytes: bytes, safety: safety, note: note, removal: removal,
            fileID: fileID, isFile: isFile, group: group, pack: pack, duplicate: duplicate)
    }

    /// False for info-only items (e.g. the Trash): there is nothing a client can move or run for them.
    public var isActionable: Bool {
        if case .none = removal { return false }
        return true
    }
}

public struct Rule: Sendable {
    public let id: String
    public let title: String
    public let explanation: String
    /// The rule pack this rule runs (chapter 11, D50); nil for a built-in rule.
    public var pack: RulePack? = nil
    let run: @Sendable (RuleContext) async -> [Candidate]

    public func candidates(_ ctx: RuleContext) async -> [Candidate] { await run(ctx) }
}

/// Everything a rule needs. Rules run one after another; `claim` makes later rules skip a path.
public final class RuleContext: @unchecked Sendable {
    public let home: String
    public let tree: DiskTree
    public let runningBundleIds: Set<String>
    /// Running apps with their names, for owner labels that are folder names (chapter 04 §12.3).
    public let runningApps: [RunningApp]
    /// False when `--home` points elsewhere: external commands are skipped.
    public let isRealHome: Bool
    let tools: ToolQueries
    public private(set) var skippedCommands: [String] = []
    /// Claimed paths and the rule that claimed each.
    private var claimed: [String: String] = [:]
    /// Every ancestor (below home) of a claimed path, with the first rule that claimed below it: a folder holding a
    /// claimed candidate is not reported again as a whole (e.g. `Library/Caches/Yarn` when Yarn reported
    /// `Library/Caches/Yarn/v6`).
    private var claimedAncestors: [String: String] = [:]
    /// Children of a node by case-folded name, built on first use (rule pack patterns, chapter 11 §3.3).
    private var foldedChildIndex: [Int: [String: [Int]]] = [:]
    private var childIndex: [[Int32]]
    private let homeDev: dev_t
    /// True when a process has a file, its working directory or a mapped file at or below the path (§12.2).
    private let inUse: @Sendable (String) -> Bool

    public init(
        home: String, tree: DiskTree, runningBundleIds: Set<String>, isRealHome: Bool, tools: ToolQueries,
        runningApps: [RunningApp] = [],
        isInUse: @escaping @Sendable (String) -> Bool = RuleContext.defaultInUse()
    ) {
        self.runningApps = runningApps
        self.inUse = isInUse
        self.tools = tools
        self.home = home
        self.tree = tree
        self.runningBundleIds = runningBundleIds
        self.isRealHome = isRealHome
        var st = stat()
        homeDev = stat(home, &st) == 0 ? st.st_dev : tree.rootDev
        var idx = [[Int32]](repeating: [], count: tree.nodes.count)
        for i in tree.nodes.indices.dropFirst() where !tree.nodes[i].isDead {
            idx[Int(tree.nodes[i].parent)].append(Int32(i))
        }
        childIndex = idx
    }

    public func node(_ relative: String) -> Int? { tree.node(at: home + "/" + relative) }

    /// The tree node of an absolute path a tool reported: as given, or after resolving symlinks on both sides.
    func node(absolute path: String) -> Int? {
        if PathBytes.isInside(path, home) { return tree.node(at: path) }
        let real = resolvedPath(path), realHome = resolvedPath(home)
        guard let below = PathBytes.relative(real, to: realHome) else { return nil }
        return tree.node(at: home + "/" + below)
    }
    public func children(of id: Int) -> [Int] { childIndex[id].map(Int.init) }
    public func name(of id: Int) -> String { tree.nodes[id].name }
    func noteSkippedCommand(_ s: String) { skippedCommands.append(s) }
    func noteSkippedCommands(_ s: [String]) { skippedCommands += s }

    func relative(_ path: String) -> String {
        PathBytes.relative(path, to: home).map(String.init) ?? path
    }

    func isClaimed(_ path: String) -> Bool { claimant(of: path) != nil }

    /// The rule that claimed `path` or one of its ancestors.
    func claimant(of path: String) -> String? {
        var p = path
        while p.utf8.count > home.utf8.count {
            if let rule = claimed[p] { return rule }
            guard let slash = p.utf8.lastIndex(of: UInt8(ascii: "/")) else { break }
            p = String(p[..<slash])
        }
        return nil
    }

    /// The rule that claimed something below `path`.
    func claimantBelow(_ path: String) -> String? { claimedAncestors[path] }

    /// The children of `id` whose case-folded name is `key` (`PackPattern.foldKey`).
    func children(of id: Int, foldedName key: String) -> [Int] {
        if let index = foldedChildIndex[id] { return index[key] ?? [] }
        var index: [String: [Int]] = [:]
        for c in childIndex[id] { index[PackPattern.foldKey(tree.nodes[Int(c)].name), default: []].append(Int(c)) }
        foldedChildIndex[id] = index
        return index[key] ?? []
    }

    /// Builds the default in-use check: one `OpenPaths` snapshot, read on first use and kept for this context
    /// (a rule run), so the process table is walked once whatever the number of candidates.
    public static func defaultInUse() -> @Sendable (String) -> Bool {
        let box = OpenPathsBox()
        return { box.snapshot.contains($0) }
    }

    public func isInUse(_ path: String) -> Bool { inUse(path) }

    /// Validates and claims a directory node as a candidate. Nil when it must not be reported.
    /// `generic` rules (chapter 04 §12.2) also skip excluded subtrees and anything a process has open.
    func make(
        rule: String, node id: Int, safety: Safety, note: CandidateNote? = nil, removal: Removal = .trash,
        minBytes: Int64 = 1 << 20, generic: Bool = false
    ) -> Candidate? {
        let path = tree.path(of: id)
        let bytes = tree.nodes[id].totalAlloc
        guard bytes >= minBytes, PathBytes.isInside(path, home), !isClaimed(path) else { return nil }
        if generic, Rules.isExcluded(relative: relative(path)) || holdsExcluded(node: id) { return nil }
        // Info-only candidates (the Trash) may contain claimed ones; anything removable must not.
        if case .none = removal {} else if claimedAncestors[path] != nil { return nil }
        var st = stat()
        guard lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR, st.st_dev == homeDev else { return nil }
        if generic, inUse(path) { return nil }
        claim(path, rule: rule)
        return Candidate(
            id: "\(rule):\(relative(path))", ruleId: rule, path: path, bytes: bytes,
            safety: safety, note: note, removal: removal, fileID: FileID(dev: st.st_dev, ino: st.st_ino))
    }

    /// Whether an excluded subtree or package lies below the node. Uses the scan tree: every descendant folder
    /// name is checked against the package suffixes, and the node's own path against the start of each excluded
    /// subtree pattern (so a folder that is an ancestor of one, such as `Library/Parallels`'s parent
    /// `Library`, is dropped whether or not the subtree exists).
    func holdsExcluded(node id: Int) -> Bool {
        if Rules.isAncestorOfExcluded(relative: relative(tree.path(of: id))) { return true }
        var stack = childIndex[id].map(Int.init)
        while let n = stack.popLast() {
            if Rules.hasPackageSuffix(tree.nodes[n].name) { return true }
            stack += childIndex[n].map(Int.init)
        }
        return false
    }

    /// Marks `path` as taken by `rule`: later rules skip it, and do not report a folder holding it as a whole.
    func claim(_ path: String, rule: String) {
        if claimed[path] == nil { claimed[path] = rule }
        var p = (path as NSString).deletingLastPathComponent
        while p.utf8.count > home.utf8.count, claimedAncestors[p] == nil {
            claimedAncestors[p] = rule
            p = (p as NSString).deletingLastPathComponent
        }
    }

    /// Validates and claims one regular file (chapter 04 §12.2): below home, not claimed, not in an excluded
    /// subtree, `lstat` shows `S_IFREG`, one link, the home device and the recorded inode, at least 1 MiB, and
    /// no process has it open. `bytes` and `fileID` come from the scan's large-file table.
    func makeFile(
        rule: String, path: String, bytes: Int64, fileID: FileID, safety: Safety, note: CandidateNote? = nil
    ) -> Candidate? {
        guard bytes >= 1 << 20, PathBytes.isInside(path, home), !isClaimed(path),
            !Rules.isExcluded(relative: relative(path))
        else { return nil }
        guard isSameRegularFile(path, fileID), !inUse(path), !isInPackage(path) else { return nil }
        claim(path, rule: rule)
        return Candidate(
            id: "\(rule):\(relative(path))", ruleId: rule, path: path, bytes: bytes, safety: safety, note: note,
            removal: .trash, fileID: fileID, isFile: true)
    }

    /// Whether a folder between home and `path` is a package; a file inside belongs to the document.
    private func isInPackage(_ path: String) -> Bool {
        var folder = path
        while let slash = folder.lastIndex(of: "/") {
            folder = String(folder[..<slash])
            guard folder.count > home.count else { return false }
            if Rules.isPackage(folder) { return true }
        }
        return false
    }

    /// `lstat` shows a regular file with one link on the home device with the recorded identity.
    func isSameRegularFile(_ path: String, _ fileID: FileID) -> Bool {
        var st = stat()
        return lstat(path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG && st.st_nlink == 1 && st.st_dev == homeDev
            && st.st_dev == fileID.dev && st.st_ino == fileID.ino
    }

    /// `lstat` shows a directory on the home device; its identity, or nil.
    func plainFolderID(_ path: String) -> FileID? {
        var st = stat()
        guard lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR, st.st_dev == homeDev else { return nil }
        return FileID(dev: st.st_dev, ino: st.st_ino)
    }

    /// A candidate whose data lives outside the tree (simulator runtimes, Docker): `bytes` comes from the tool,
    /// removal is the tool's own command. Nil under 1 MB.
    func makeExternal(
        rule: String, key: String, path: String, bytes: Int64, safety: Safety, note: CandidateNote?,
        removal: Removal
    ) -> Candidate? {
        guard bytes >= 1 << 20 else { return nil }
        return Candidate(
            id: "\(rule):\(key)", ruleId: rule, path: path, bytes: bytes, safety: safety, note: note,
            removal: removal)
    }
}

/// Holds the lazily read snapshot of `RuleContext.defaultInUse()`.
final class OpenPathsBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: OpenPaths?
    var snapshot: OpenPaths {
        lock.withLock {
            if let value { return value }
            let s = OpenPaths.snapshot()
            value = s
            return s
        }
    }
}
