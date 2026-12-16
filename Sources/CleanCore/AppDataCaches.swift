import Foundation
import ScanCore

/// An app that is running now: what the owner check of the generic rules compares an owner label with
/// (chapter 04 §12.2, §12.3). Built from `NSWorkspace` by `Cleanup.scan`; tests pass their own.
public struct RunningApp: Sendable, Equatable {
    public let bundleId: String
    /// The app's name: its localized name and its bundle folder's name without `.app`.
    public let names: [String]

    public init(bundleId: String, names: [String]) {
        self.bundleId = bundleId
        self.names = names
    }
}

extension Rules {
    /// Chromium's per-profile folders that mark `P` (at least two must be children).
    static let chromiumMarkers: Set<String> = [
        "Code Cache", "GPUCache", "Service Worker", "Local Storage", "Session Storage", "IndexedDB", "blob_storage",
        "DawnGraphiteCache", "DawnWebGPUCache",
    ]
    static let chromiumCaches: Set<String> = [
        "Code Cache", "GPUCache", "ShaderCache", "GrShaderCache", "DawnCache", "DawnGraphiteCache",
        "DawnWebGPUCache",
    ]
    static let chromiumOfflineCopies = ["CacheStorage", "ScriptCache"]
    /// Per owner, the matched folders together must reach this before any is reported (D26).
    static let appDataThreshold: Int64 = 50 << 20
    /// A location E cache changed within this many seconds is `review`, not `safe`.
    static let recentChange: Double = 7 * 86_400

    private struct Match {
        let node: Int
        let owner: String
        let safety: Safety
        let note: CandidateNote
        /// Group Containers: the owner is a group id, matched by suffix.
        let isGroup: Bool
    }

    private static func normalized(_ s: String) -> String {
        s.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    /// Whether the app that owns `label` runs: a bundle id equal to it or starting with `it + "."` (helpers),
    /// a group id ending in a running bundle id, or a folder name that is the app's name or a bundle id part.
    static func ownerRuns(_ label: String, isGroup: Bool, _ ctx: RuleContext) -> Bool {
        for id in ctx.runningBundleIds
        where label == id || label.hasPrefix(id + ".") || (isGroup && label.hasSuffix("." + id)) {
            return true
        }
        let l = normalized(label)
        guard !l.isEmpty else { return false }
        for app in ctx.runningApps {
            let parts = app.bundleId.lowercased().split(separator: ".").map { normalized(String($0)) }
            if parts.contains(l) || normalized(app.bundleId) == l { return true }
            for n in app.names.map(normalized) where n == l || (l.count >= 4 && n.contains(l)) { return true }
        }
        return false
    }

    static func appDataCaches(_ ctx: RuleContext) async -> [Candidate] {
        var matches: [Match] = []
        let support = "Library/Application Support"
        for x in childrenOf(ctx, support) {
            let owner = ctx.name(of: x)
            if isExcluded(relative: ctx.relative(ctx.tree.path(of: x))) { continue }
            findChromium(ctx, x, owner: owner, depth: 1, into: &matches)
            findCrashpad(ctx, x, owner: owner, depth: 1, into: &matches)
        }
        for c in childrenOf(ctx, "Library/Containers") {
            let id = ctx.name(of: c)
            guard let data = ctx.children(of: c).first(where: { ctx.name(of: $0) == "Data" }),
                let lib = ctx.children(of: data).first(where: { ctx.name(of: $0) == "Library" }),
                let caches = ctx.children(of: lib).first(where: { ctx.name(of: $0) == "Caches" })
            else { continue }
            let apple = id.hasPrefix("com.apple.")
            matches.append(
                Match(
                    node: caches, owner: id, safety: apple ? .review : .safe,
                    note: apple ? .macOSComponent : .appData(app: id), isGroup: false))
        }
        for g in childrenOf(ctx, "Library/Group Containers") {
            guard let lib = ctx.children(of: g).first(where: { ctx.name(of: $0) == "Library" }),
                let caches = ctx.children(of: lib).first(where: { ctx.name(of: $0) == "Caches" })
            else { continue }
            let id = ctx.name(of: g)
            matches.append(
                Match(node: caches, owner: id, safety: .review, note: .appData(app: id), isGroup: true))
        }

        // E: Metal shader caches in the per-user cache folder `C/<id>/` (§12.4), measured by the tool query.
        let userCaches = await ctx.tools.userCaches.value.value.compactMap { item -> (UserCacheItem, String)? in
            guard let slash = item.relative.firstIndex(of: "/") else { return nil }
            return (item, String(item.relative[..<slash]))
        }

        var totals: [String: Int64] = [:]
        for m in matches { totals[m.owner, default: 0] += ctx.tree.nodes[m.node].totalAlloc }
        for (item, owner) in userCaches { totals[owner, default: 0] += item.bytes }
        var known: [String: Bool] = [:]
        func runs(_ owner: String, isGroup: Bool) -> Bool {
            if let r = known[owner] { return r }
            let r = ownerRuns(owner, isGroup: isGroup, ctx)
            known[owner] = r
            return r
        }
        var out: [Candidate] = []
        let now = Date().timeIntervalSince1970
        for m in matches where totals[m.owner, default: 0] >= appDataThreshold {
            if runs(m.owner, isGroup: m.isGroup) { continue }
            if let c = ctx.make(
                rule: "app-data-caches", node: m.node, safety: m.safety, note: m.note, generic: true)
            {
                out.append(c)
            }
        }
        for (item, owner) in userCaches where totals[owner, default: 0] >= appDataThreshold && item.bytes >= 1 << 20 {
            if runs(owner, isGroup: false) || ctx.isInUse(item.path) { continue }
            let apple = owner.hasPrefix("com.apple.")
            // Metal maps its cache files, which the in-use check (open files) rarely sees: a cache written to
            // recently may belong to an app that runs under another id, so it is not `safe`.
            let recent = Double(item.newestModified) > now - recentChange
            out.append(
                Candidate(
                    id: "app-data-caches:C/\(item.relative)", ruleId: "app-data-caches", path: item.path,
                    bytes: item.bytes, safety: apple || recent ? .review : .safe,
                    note: apple ? .macOSComponent : .appData(app: owner),
                    removal: .trash, fileID: item.fileID))
        }
        return out
    }

    /// `depth` is the number of path components below `Application Support` of `node`'s children.
    private static func findChromium(
        _ ctx: RuleContext, _ node: Int, owner: String, depth: Int, into matches: inout [Match]
    ) {
        let kids = ctx.children(of: node)
        let names = Dictionary(kids.map { (ctx.name(of: $0), $0) }, uniquingKeysWith: { a, _ in a })
        let isChromium = names.keys.filter(chromiumMarkers.contains).count >= 2
        if isChromium {
            for (name, id) in names {
                if chromiumCaches.contains(name) {
                    matches.append(
                        Match(node: id, owner: owner, safety: .safe, note: .appData(app: owner), isGroup: false))
                } else if name == "Cache", ctx.children(of: id).contains(where: { ctx.name(of: $0) == "Cache_Data" }) {
                    matches.append(
                        Match(node: id, owner: owner, safety: .safe, note: .appData(app: owner), isGroup: false))
                } else if name == "Service Worker" {
                    for sub in ctx.children(of: id) where chromiumOfflineCopies.contains(ctx.name(of: sub)) {
                        matches.append(
                            Match(node: sub, owner: owner, safety: .review, note: .appData(app: owner), isGroup: false))
                    }
                }
            }
        }
        guard depth < 6 else { return }
        for (name, id) in names
        where !(isChromium && (chromiumMarkers.contains(name) || chromiumCaches.contains(name) || name == "Cache"))
            && !hasPackageSuffix(name)
        {
            findChromium(ctx, id, owner: owner, depth: depth + 1, into: &matches)
        }
    }

    private static func findCrashpad(
        _ ctx: RuleContext, _ node: Int, owner: String, depth: Int, into matches: inout [Match]
    ) {
        for id in ctx.children(of: node) {
            let name = ctx.name(of: id)
            if name == "Crashpad" {
                let kids = ctx.children(of: id)
                let names = Set(kids.map { ctx.name(of: $0) })
                if names.isSuperset(of: ["completed", "pending"]),
                    let done = kids.first(where: { ctx.name(of: $0) == "completed" })
                {
                    matches.append(
                        Match(node: done, owner: owner, safety: .safe, note: .appData(app: owner), isGroup: false))
                }
            } else if depth + 1 < 4, !hasPackageSuffix(name) {
                findCrashpad(ctx, id, owner: owner, depth: depth + 1, into: &matches)
            }
        }
    }
}
