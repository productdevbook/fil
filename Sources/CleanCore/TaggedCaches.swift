import Foundation
import ScanCore

extension Rules {
    /// The Cache Directory Tagging standard's signature: the first 43 bytes of `CACHEDIR.TAG`.
    static let cacheTagSignature = Array("Signature: 8a477f597d28d172789f06886806bc55".utf8)

    /// Whether `folder/CACHEDIR.TAG` is a regular file that starts with the signature. One small read; a symlink
    /// or anything unreadable is not a tag.
    static func hasCacheTag(_ folder: String) -> Bool {
        let fd = open(folder + "/CACHEDIR.TAG", O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return false }
        var buffer = [UInt8](repeating: 0, count: cacheTagSignature.count)
        var got = 0
        while got < buffer.count {
            let n = buffer[got...].withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if n <= 0 { return false }
            got += n
        }
        return buffer == cacheTagSignature
    }

    /// Gradle's toolchains, daemon logs and wrapper distributions carry a `CACHEDIR.TAG` but are not caches to
    /// clear (chapter 04 §12.9: they stay out): `.gradle/jdks`, `.gradle/daemon`, `.gradle/wrapper`.
    static func isGradleToolFolder(relative: String) -> Bool {
        let parts = relative.split(separator: "/", omittingEmptySubsequences: true)
        guard parts.count >= 2, parts[0] == ".gradle" else { return false }
        return parts[1] == "jdks" || parts[1] == "daemon" || parts[1] == "wrapper"
    }

    /// Chapter 04 §12.5: folders whose program marked them as caches with a valid `CACHEDIR.TAG`, top-most only,
    /// outside `Library` and the excluded subtrees. A folder inside a git repository is reported only when git says that
    /// none of its files is tracked, as for `project-artifacts`; a tagged repository itself never is. A parent's id is
    /// smaller than its children's, so one forward pass finds the top-most match.
    static func taggedCaches(_ ctx: RuleContext) async -> [Candidate] {
        let tree = ctx.tree
        let nodes = tree.nodes
        var inside = [Bool](repeating: false, count: nodes.count)
        var matches: [Int] = []
        for i in nodes.indices.dropFirst() where !nodes[i].isDead {
            let p = Int(nodes[i].parent)
            if inside[p] { inside[i] = true; continue }
            guard DirMarker(rawValue: nodes[i].markers).contains(.cachedirTag) else { continue }
            let path = tree.path(of: i)
            let rel = ctx.relative(path)
            if rel == "Library" || PathBytes.isInside(rel, "Library") || Rules.isExcluded(relative: rel)
                || isGradleToolFolder(relative: rel)
            {
                continue
            }
            guard hasCacheTag(path) else { continue }
            inside[i] = true
            matches.append(i)
        }
        // Only folders `make` could report need git; most tagged build folders are claimed by `project-artifacts`.
        matches = matches.filter { nodes[$0].totalAlloc >= 1 << 20 && !ctx.isClaimed(tree.path(of: $0)) }
        var memo: [Int: Int] = [:]
        var repoOf: [Int: Int] = [:]
        for m in matches {
            if let r = repository(of: Int(nodes[m].parent), ctx, memo: &memo) { repoOf[m] = r }
        }
        var refused = await gitTrackedMatches(ctx, matches, repoOf: repoOf, what: "cache folders")
        // Its own `.git`: a folder, or the file of a worktree or submodule.
        for m in matches where repository(of: m, ctx, memo: &memo) == m { refused.insert(m) }
        for i in refused { ctx.claim(tree.path(of: i), rule: "tagged-caches") }
        return matches.compactMap { i in
            guard !refused.contains(i) else { return nil }
            return ctx.make(
                rule: "tagged-caches", node: i, safety: .review,
                note: .appData(app: nodes[Int(nodes[i].parent)].name), generic: true)
        }
    }
}
