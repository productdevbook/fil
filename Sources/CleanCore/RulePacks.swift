import Foundation
import ScanCore

/// Why a path a pack pattern matched is not listed (chapter 11 §7.2, `fil rules test`).
public enum PackMissReason: Sendable, Equatable, CustomStringConvertible {
    case claimed(by: String)
    case excluded(String)
    case insideGitRepository
    case inUse
    case underMinBytes(Int64)
    case changedRecently(days: Int, minAgeDays: Int)
    case kept(product: String)
    /// An `old-versions` match whose name has no version: never reported.
    case noVersion
    case missingChild(String)
    /// `appRunning: skip` and the app runs.
    case appRunning
    /// Not a plain folder (or regular file) on the home volume any more, or not the item the scan saw.
    case changed

    public var description: String {
        switch self {
        case .claimed(let rule): "claimed by \(rule)"
        case .excluded(let what): "excluded (\(what))"
        case .insideGitRepository: "inside a git repository"
        case .inUse: "in use"
        case .underMinBytes(let n): "under \(n) bytes"
        case .changedRecently(let days, let min): "changed \(days) days ago (minAgeDays \(min))"
        case .kept(let product): "kept: newest of \(product)"
        case .noVersion: "no version in the name"
        case .missingChild(let name): "missing \(name)"
        case .appRunning: "app is running"
        case .changed: "not a plain folder or file on the home volume"
        }
    }
}

/// A path a pack pattern matched that was not listed, with the reason.
public struct PackMiss: Sendable, Equatable {
    public let entry: String
    public let path: String
    public let reason: PackMissReason
}

/// The bundled rule packs (chapter 11 §5): compiled into the binary by `RulePacksPlugin`, decoded and validated once.
public enum RulePacks {
    /// One bundled file: its pack, or why it was skipped.
    public struct Bundled: Sendable {
        public let file: String
        public let pack: RulePack?
        /// The first error when the pack did not validate (it is then skipped, never half-loaded).
        public let error: String?
    }

    /// Every bundled pack file in file-name order, valid or not.
    public static let bundledFiles: [Bundled] = load(BundledPacks.sources)

    /// Decodes and validates bundled sources with the loader's checks (`PackValidator.validateForLoading`).
    static func load(_ sources: [(file: String, base64: String)]) -> [Bundled] {
        let builtinIds = Rules.builtin.map(\.id)
        return sources.map { source in
            guard let data = Data(base64Encoded: source.base64) else {
                return Bundled(file: source.file, pack: nil, error: "not embedded correctly")
            }
            let v = PackValidator.validateForLoading(data: data, fileName: source.file, builtinRuleIds: builtinIds)
            return Bundled(file: source.file, pack: v.pack, error: v.errors.first.map(\.description))
        }
    }

    /// The packs that validated, in id order.
    public static var bundled: [RulePack] { bundledFiles.compactMap(\.pack).sorted { $0.id < $1.id } }

    /// The rule of one pack: rule id = pack id, title = pack name, explanation = English summary (D50).
    static func rule(_ pack: RulePack) -> Rule {
        Rule(id: pack.id, title: pack.name, explanation: pack.summary.en, pack: pack) { ctx in
            run(pack, ctx).candidates
        }
    }

    /// Which run-time checks apply. The example check of `PackValidator` turns size, age, running, in-use and the
    /// keep-newest count off (chapter 11 §8.2 8); exclusions, git, claims and the plain-folder check always apply.
    struct Options {
        var sizes = true
        var age = true
        var running = true
        var inUse = true
        var keepNewest = true
        var now = Date()

        static let examples = Options(sizes: false, age: false, running: false, inUse: false, keepNewest: false)
    }

    private struct Match {
        let entry: Int
        let pattern: Int
        /// Folder node, or for a file the directory node.
        let node: Int
        /// The large-file record for `match: file`.
        let file: LargeFile?
        let path: String
        let parts: [String]
    }

    /// Runs one pack on the tree (chapter 11 §3.3, §4.4): its candidates, and every matched path not listed with the
    /// reason. A match the pack declines at run time (excluded, in a repository, in use, too small or too new, kept,
    /// app running with `skip`) is still claimed, so no generic rule after the packs offers it instead.
    static func run(_ pack: RulePack, _ ctx: RuleContext, options: Options = Options()) -> (
        candidates: [Candidate], misses: [PackMiss]
    ) {
        let home = ctx.tree.node(at: ctx.home) ?? 0
        var matches: [Match] = []
        for (e, entry) in pack.entries.enumerated() {
            for (p, pattern) in entry.paths.enumerated() {
                let globs = PackPattern.globs(pattern)
                if entry.match == .folder {
                    for n in walk(ctx, from: home, globs) {
                        let path = ctx.tree.path(of: n)
                        matches.append(
                            Match(
                                entry: e, pattern: p, node: n, file: nil, path: path,
                                parts: PathBytes.components(ctx.relative(path)).map(String.init)))
                    }
                } else if let last = globs.last {
                    let dirs = Set(walk(ctx, from: home, Array(globs.dropLast())).map(Int32.init))
                    for f in ctx.tree.largeFiles where dirs.contains(f.dir) && last.matches(f.name) {
                        let path = ctx.tree.path(of: Int(f.dir)) + "/" + f.name
                        matches.append(
                            Match(
                                entry: e, pattern: p, node: Int(f.dir), file: f, path: path,
                                parts: PathBytes.components(ctx.relative(path)).map(String.init)))
                    }
                }
            }
        }
        // Top-most first, so a match inside another match of this pack finds it claimed.
        matches.sort { a, b in
            a.parts.count != b.parts.count
                ? a.parts.count < b.parts.count : a.entry != b.entry ? a.entry < b.entry : a.path < b.path
        }

        // Two patterns (or entries) matching one path: the first in that order decides.
        var seenPaths: Set<String> = []
        matches = matches.filter { seenPaths.insert($0.path).inserted }

        var subtree: [Int: SubtreeFacts] = [:]
        func facts(_ node: Int) -> SubtreeFacts {
            if let f = subtree[node] { return f }
            let f = descendantFacts(ctx, node)
            subtree[node] = f
            return f
        }
        let kept = keptByKeepNewest(pack, matches, ctx, options: options) { facts($0).newest }
        let runs = options.running && appRuns(pack, ctx)

        var out: [Candidate] = []
        var misses: [PackMiss] = []
        for m in matches {
            let entry = pack.entries[m.entry]
            func miss(_ reason: PackMissReason, reserve: Bool) {
                misses.append(PackMiss(entry: entry.id, path: m.path, reason: reason))
                if reserve { ctx.claim(m.path, rule: pack.id) }
            }
            // 1. Pattern (done) and `requireChildren`.
            if m.file == nil,
                let absent = entry.when.requireChildren.first(where: {
                    ctx.children(of: m.node, foldedName: PackPattern.foldKey($0)).isEmpty
                })
            {
                miss(.missingChild(absent), reserve: false)
                continue
            }
            // 2. Size, below home, claims.
            guard PathBytes.isInside(m.path, ctx.home), !m.path.contains("\u{FFFD}") else {
                miss(.changed, reserve: false)
                continue
            }
            if let rule = ctx.claimant(of: m.path) ?? ctx.claimantBelow(m.path) {
                // A match inside a candidate of this pack is simply part of it; inside a folder this pack declined,
                // it says so.
                if rule != pack.id || !out.contains(where: { PathBytes.isInside(m.path, $0.path) }) {
                    miss(.claimed(by: rule), reserve: false)
                }
                continue
            }
            let bytes = m.file?.alloc ?? ctx.tree.nodes[m.node].totalAlloc
            let minBytes = options.sizes ? entry.when.minBytes : 1
            guard bytes >= minBytes else {
                miss(.underMinBytes(entry.when.minBytes), reserve: true)
                continue
            }
            // 3. Exclusions both ways, then git.
            if let why = Rules.packExclusion(relative: m.parts) {
                miss(.excluded(why), reserve: true)
                continue
            }
            if m.file == nil,
                let why = facts(m.node).holds ?? (entry.kind.refusesDeniedNamesBelow ? facts(m.node).deniedName : nil)
            {
                miss(why == ".git" ? .insideGitRepository : .excluded(why), reserve: true)
                continue
            }
            if insideRepository(ctx, m.node, home: home) {
                miss(.insideGitRepository, reserve: true)
                continue
            }
            // 4. `lstat`: a plain folder (or a regular file with one link) on the home device; identity recorded.
            let fileID: FileID
            if let f = m.file {
                let id = FileID(dev: ctx.tree.rootDev, ino: f.fileID)
                guard ctx.isSameRegularFile(m.path, id) else {
                    miss(.changed, reserve: false)
                    continue
                }
                fileID = id
            } else {
                guard let id = ctx.plainFolderID(m.path) else {
                    miss(.changed, reserve: false)
                    continue
                }
                fileID = id
            }
            // 5. In use.
            if options.inUse, ctx.isInUse(m.path) {
                miss(.inUse, reserve: true)
                continue
            }
            // 6. Running app.
            if runs, entry.when.appRunning == .skip {
                miss(.appRunning, reserve: true)
                continue
            }
            // 7. Age, then keep-newest.
            if options.age, entry.when.minAgeDays > 0 {
                let newest = m.file.map { $0.modified } ?? Int64(facts(m.node).newest)
                let days = Int((options.now.timeIntervalSince1970 - Double(newest)) / 86_400)
                if days < entry.when.minAgeDays {
                    miss(.changedRecently(days: max(days, 0), minAgeDays: entry.when.minAgeDays), reserve: true)
                    continue
                }
            }
            if let why = kept[m.path] {
                miss(why, reserve: true)
                continue
            }
            // 8. Safety: the entry's, never below the floor, `review` while the app runs.
            var safety = entry.effectiveSafety
            if runs { safety = max(safety, .review) }
            // A `*` may have matched an Apple component the patterns did not name (D52).
            if m.parts.contains(where: PackPattern.isApple) { safety = max(safety, .review) }
            ctx.claim(m.path, rule: pack.id)
            out.append(
                Candidate(
                    id: "\(pack.id):\(ctx.relative(m.path))", ruleId: pack.id, path: m.path, bytes: bytes,
                    safety: safety, note: runs ? .appRunning : nil, removal: .trash, fileID: fileID,
                    isFile: m.file != nil,
                    pack: PackSource(
                        id: pack.id, entry: entry.id, name: pack.name, kind: entry.kind, title: entry.title.en,
                        maintainers: pack.maintainers)))
        }
        return (out, misses)
    }

    /// The folder nodes below `start` whose names match the components one by one (the scan tree only).
    static func walk(_ ctx: RuleContext, from start: Int, _ globs: [PackPattern.Glob]) -> [Int] {
        var level = [start]
        for g in globs {
            var next: [Int] = []
            for n in level {
                if g.isLiteral {
                    next += ctx.children(of: n, foldedName: g.key)
                } else {
                    next += ctx.children(of: n).filter { g.matches(ctx.name(of: $0)) }
                }
            }
            level = next
            if level.isEmpty { break }
        }
        return level
    }

    /// What a walk of a matched folder's subtree finds (chapter 11 §4.2 2, §2.7).
    struct SubtreeFacts {
        /// The newest modification time in the subtree.
        var newest: UInt32
        /// The first thing below that refuses the folder for every kind: a `.git` folder or file, `.ssh`, `.gnupg`,
        /// or a package.
        var holds: String?
        /// The first other denied folder name below (`Cookies`, `Extensions`, …); it refuses only kinds with
        /// `refusesDeniedNamesBelow`.
        var deniedName: String?
    }

    /// Denied names that refuse a folder holding them whatever its kind: a repository and secrets.
    static let foldedAlwaysDeniedBelow: Set<String> = [".git", ".ssh", ".gnupg"]

    /// Walks the subtree of `node` once: its newest modification time and the first things below a pack may not take.
    static func descendantFacts(_ ctx: RuleContext, _ node: Int) -> SubtreeFacts {
        var f = SubtreeFacts(newest: ctx.tree.nodes[node].newestModified)
        if DirMarker(rawValue: ctx.tree.nodes[node].markers).contains(.gitFile) { f.holds = ".git" }
        var stack = ctx.children(of: node)
        while let n = stack.popLast() {
            let d = ctx.tree.nodes[n]
            f.newest = max(f.newest, d.newestModified)
            if f.holds == nil {
                let key = PackPattern.foldKey(d.name)
                if key == ".git" || DirMarker(rawValue: d.markers).contains(.gitFile) {
                    f.holds = ".git"
                } else if foldedAlwaysDeniedBelow.contains(key) || Rules.hasPackageSuffixFolded(d.name) {
                    f.holds = d.name
                } else if f.deniedName == nil, Rules.foldedDeniedNames.contains(key) {
                    f.deniedName = d.name
                }
            }
            stack += ctx.children(of: n)
        }
        return f
    }

    /// Whether `node` or an ancestor below home has a `.git` folder or file (chapter 11 §4.2 4). No git runs.
    static func insideRepository(_ ctx: RuleContext, _ node: Int, home: Int) -> Bool {
        var n = node
        while n != home, n > 0 {
            if DirMarker(rawValue: ctx.tree.nodes[n].markers).contains(.gitFile)
                || !ctx.children(of: n, foldedName: ".git").isEmpty
            {
                return true
            }
            n = Int(ctx.tree.nodes[n].parent)
        }
        return false
    }

    /// Whether an app of the pack runs: a running bundle id equal to one of `bundleIds` or starting with it and `.`
    /// (helpers), or a running app whose name equals one of `appNames` (chapter 11 §4.4 6). Case-insensitive.
    static func appRuns(_ pack: RulePack, _ ctx: RuleContext) -> Bool {
        let running = Set((ctx.runningBundleIds.map { $0 } + ctx.runningApps.map(\.bundleId)).map { $0.lowercased() })
        for b in pack.bundleIds.map({ $0.lowercased() }) where !b.isEmpty {
            if running.contains(b) || running.contains(where: { $0.hasPrefix(b + ".") }) { return true }
        }
        let names = Set(pack.appNames.map(PackPattern.foldKey))
        return ctx.runningApps.contains { app in app.names.contains { names.contains(PackPattern.foldKey($0)) } }
    }

    /// The product name of a versioned folder name (chapter 11 §2.7): the name without its trailing version (the
    /// longest suffix matching `[0-9][0-9.\-_]*`) and one separator `-`, `_` or space before it. Nil without a
    /// version, or when nothing is left.
    public static func productName(_ name: String) -> String? {
        let chars = Array(name)
        func inVersion(_ c: Character) -> Bool { c.isASCII && (c.isNumber || c == "." || c == "-" || c == "_") }
        var start = chars.count
        while start > 0, inVersion(chars[start - 1]) { start -= 1 }
        guard let digit = chars[start...].firstIndex(where: { $0.isASCII && $0.isNumber }) else { return nil }
        var product = chars[..<digit]
        if let last = product.last, last == "-" || last == "_" || last == " " { product = product.dropLast() }
        return product.isEmpty ? nil : String(product)
    }

    /// For `old-versions` entries (chapter 11 §2.7, D51): the matches of one pattern under one parent, grouped by
    /// product name; the `keepNewest` newest by subtree modification time are kept, a name without a version is never
    /// reported. With the count turned off (examples) only the version rule applies.
    private static func keptByKeepNewest(
        _ pack: RulePack, _ matches: [Match], _ ctx: RuleContext, options: Options, newest: (Int) -> UInt32
    ) -> [String: PackMissReason] {
        func time(_ m: Match) -> Int64 { m.file.map(\.modified) ?? Int64(newest(m.node)) }
        var kept: [String: PackMissReason] = [:]
        var groups: [String: [Match]] = [:]
        for m in matches where pack.entries[m.entry].kind == .oldVersions {
            let name = m.parts.last ?? ""
            guard let product = productName(name) else {
                kept[m.path] = .noVersion
                continue
            }
            let parent = m.file == nil ? Int(ctx.tree.nodes[m.node].parent) : m.node
            groups["\(m.entry)/\(m.pattern)/\(parent)/\(PackPattern.foldKey(product))", default: []].append(m)
        }
        guard options.keepNewest else { return kept }
        for (_, members) in groups {
            let count = pack.entries[members[0].entry].keepNewest ?? 1
            let ordered = members.sorted { a, b in
                let (x, y) = (time(a), time(b))
                return x != y ? x > y : (a.parts.last ?? "") > (b.parts.last ?? "")
            }
            let product = productName(ordered[0].parts.last ?? "") ?? ""
            for m in ordered.prefix(count) { kept[m.path] = .kept(product: product) }
        }
        return kept
    }
}
