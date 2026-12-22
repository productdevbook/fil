import Foundation
import ScanCore
import Subprocess

/// `git` for the project-artifacts rule (chapter 04 §12.6). `path` is nil when git is not installed.
struct GitTool: Sendable {
    let path: String?
    let runner: any CommandRunner
    let timeout: Duration
}

extension Rules {
    /// Paths per `git ls-files` query.
    static let gitBatch = 200
    /// Queries running at the same time.
    static let gitParallel = 4

    /// First components below home that are tool homes besides every hidden one (chapter 04 §12.6.3): installed
    /// tools and their environments, not the user's projects.
    public static let toolHomes: [String] = ["go", "miniconda3", "miniforge3", "mambaforge", "anaconda3"]

    /// Whether a path relative to home starts in a hidden folder or one of `toolHomes`.
    static func isToolHome(relative: String) -> Bool {
        guard let first = PathBytes.components(relative).first else { return false }
        return PathBytes.isHidden(first) || toolHomes.contains(String(first))
    }

    /// The kind of project artifact the folder `name` is below a folder with the marker bits `parent` (and the
    /// file marker bits `own` inside itself), or nil (the table of chapter 04 §12.6 and §12.6.1). `siblings` is
    /// read only for the Xcode rows.
    static func artifactKind(
        name: String, parent: DirMarker, own: DirMarker, siblings: () -> [String]
    ) -> ArtifactKind? {
        let gradle: DirMarker = [.buildGradle, .buildGradleKts, .settingsGradle, .settingsGradleKts]
        func xcode() -> Bool {
            siblings().contains { $0.hasSuffix(".xcodeproj") || $0.hasSuffix(".xcworkspace") }
        }
        switch name {
        case "node_modules", ".turbo", ".parcel-cache": return parent.contains(.packageJSON) ? .js : nil
        case ".next": return parent.contains(.packageJSON) && parent.contains(.nextConfig) ? .js : nil
        case ".nuxt", ".output": return parent.contains(.nuxtConfig) ? .js : nil
        case ".svelte-kit": return parent.contains(.svelteConfig) ? .js : nil
        case ".angular": return parent.contains(.angularJSON) ? .js : nil
        case "target":
            if parent.contains(.cargoToml) { return .cargo }
            return parent.contains(.pomXML) ? .maven : nil
        case ".gradle": return !parent.isDisjoint(with: gradle) ? .gradle : nil
        case "build":
            if !parent.isDisjoint(with: gradle) { return .gradle }
            if parent.contains(.pubspecYaml) { return .dart }
            return xcode() ? .xcode : nil
        case ".dart_tool": return parent.contains(.pubspecYaml) ? .dart : nil
        case "Pods": return parent.contains(.podfile) ? .cocoapods : nil
        case ".build": return parent.contains(.packageSwift) ? .swiftpm : nil
        case ".venv", "venv": return own.contains(.pyvenvCfg) ? .python : nil
        case "__pycache__": return .python
        case "DerivedData": return xcode() ? .xcode : nil
        default: return nil
        }
    }

    static func projectArtifacts(_ ctx: RuleContext) async -> [Candidate] {
        let tree = ctx.tree
        let nodes = tree.nodes
        // Forward pass (a parent's id is smaller than its children's): top-most matches only. `inside[i]` is true
        // at a match and below it.
        var inside = [Bool](repeating: false, count: nodes.count)
        var matches: [Int] = []
        var kinds: [Int: ArtifactKind] = [:]
        for i in nodes.indices.dropFirst() where !nodes[i].isDead {
            let p = Int(nodes[i].parent)
            if inside[p] { inside[i] = true; continue }
            let name = nodes[i].name
            guard
                let kind = artifactKind(
                    name: name, parent: DirMarker(rawValue: nodes[p].markers),
                    own: DirMarker(rawValue: nodes[i].markers),
                    siblings: { ctx.children(of: p).map { nodes[$0].name } })
            else { continue }
            let path = tree.path(of: i)
            // Never a tool home (§12.6.3), `Library`, or an excluded subtree (the Trash, VMs, packages).
            let rel = ctx.relative(path)
            if rel == "Library" || PathBytes.isInside(rel, "Library") || isToolHome(relative: rel)
                || Rules.isExcluded(relative: rel)
            {
                continue
            }
            inside[i] = true
            kinds[i] = kind
            if nodes[i].totalAlloc >= 1 << 20 { matches.append(i) }
        }
        guard !matches.isEmpty else { return [] }

        var memo: [Int: Int] = [:]
        var repoOf: [Int: Int] = [:]
        for m in matches {
            if let r = repository(of: Int(nodes[m].parent), ctx, memo: &memo) { repoOf[m] = r }
        }
        var tracked = await gitTrackedMatches(ctx, matches, repoOf: repoOf, what: "build folders")
        // A folder that is a repository itself, such as a worktree that holds the published site.
        for m in matches where repository(of: m, ctx, memo: &memo) == m { tracked.insert(m) }
        // A refused folder stays claimed, so a later rule (`tagged-caches` for a Cargo `target`) does not offer it.
        for i in tracked { ctx.claim(tree.path(of: i), rule: "project-artifacts") }
        let newest = newestChange(ctx, inside: inside)
        var made: [(candidate: Candidate, root: Int, kind: ArtifactKind, repo: Int?)] = []
        for i in matches where !tracked.contains(i) {
            guard let kind = kinds[i] else { continue }
            let project = Int(nodes[i].parent)
            let days = daysSince(newest, of: project, ctx)
            guard
                let c = ctx.make(
                    rule: "project-artifacts", node: i, safety: .review,
                    note: .projectArtifact(kind: nodes[i].name, daysSinceManifest: days), generic: true)
            else { continue }
            // A repository at home groups nothing (rule 2 of §12.6.2).
            let repo = repoOf[i].flatMap { $0 == 0 ? nil : $0 }
            made.append((c, groupRoot(project: project, kind: kind, repo: repo, ctx), kind, repo))
        }

        struct Key: Hashable { let root: Int; let kind: ArtifactKind }
        var counts: [Key: Int] = [:]
        for m in made where m.root != 0 { counts[Key(root: m.root, kind: m.kind), default: 0] += 1 }
        var groups: [Key: CandidateGroup] = [:]
        for m in made where m.root != 0 {
            let key = Key(root: m.root, kind: m.kind)
            guard counts[key, default: 0] >= 2, groups[key] == nil else { continue }
            let rootPath = tree.path(of: m.root)
            groups[key] = CandidateGroup(
                id: "project-artifacts:\(ctx.relative(rootPath))#\(m.kind.rawValue)",
                label: groupLabel(root: m.root, repo: m.repo, ctx), kind: m.kind, root: rootPath,
                daysSinceChange: daysSince(newest, of: m.root, ctx))
        }
        return made.map { m in
            m.candidate.withGroup(m.root == 0 ? nil : groups[Key(root: m.root, kind: m.kind)])
        }
    }

    /// The group root of a match (§12.6.2): the nearest `settings.gradle(.kts)` folder for Gradle (up to the
    /// repository root inside a repository, else up to below home), else the repository root, else the project.
    private static func groupRoot(project: Int, kind: ArtifactKind, repo: Int?, _ ctx: RuleContext) -> Int {
        if kind == .gradle {
            let settings: DirMarker = [.settingsGradle, .settingsGradleKts]
            var n = project
            while n != 0 {
                if !DirMarker(rawValue: ctx.tree.nodes[n].markers).isDisjoint(with: settings) { return n }
                if n == repo { break }
                n = Int(ctx.tree.nodes[n].parent)
            }
        }
        return repo ?? project
    }

    private static func groupLabel(root: Int, repo: Int?, _ ctx: RuleContext) -> String {
        let nodes = ctx.tree.nodes
        if let repo {
            guard root != repo else { return nodes[repo].name }
            let path = ctx.tree.path(of: root)
            return nodes[repo].name + "/" + (PathBytes.relative(path, to: ctx.tree.path(of: repo)) ?? path[...])
        }
        let parent = Int(nodes[root].parent)
        return parent == 0 ? nodes[root].name : nodes[parent].name + "/" + nodes[root].name
    }

    /// The newest `newestModified` below each folder, leaving out every matched folder's subtree and `.git`. One
    /// reverse pass computes it for every folder (a child's id is larger than its parent's).
    private static func newestChange(_ ctx: RuleContext, inside: [Bool]) -> [UInt32] {
        let nodes = ctx.tree.nodes
        var newest = nodes.map(\.newestModified)
        for i in nodes.indices.reversed().dropLast() where !nodes[i].isDead && !inside[i] && nodes[i].name != ".git" {
            let p = Int(nodes[i].parent)
            if newest[i] > newest[p] { newest[p] = newest[i] }
        }
        return newest
    }

    /// Days since the folder's sources last changed: `floor((now - newest) / 86,400)`.
    private static func daysSince(_ newest: [UInt32], of folder: Int, _ ctx: RuleContext) -> Int {
        let now = Date().timeIntervalSince1970
        var seconds = Double(newest[folder])
        if newest[folder] == 0 {
            // A folder without files of its own anywhere: its own change time.
            var st = stat()
            seconds = lstat(ctx.tree.path(of: folder), &st) == 0 ? Double(st.st_mtimespec.tv_sec) : now
        }
        return max(0, Int((now - seconds) / 86_400))
    }

    /// The nearest repository of a folder: itself or an ancestor (up to home) with a `.git` folder or `.git` file.
    static func repository(of node: Int, _ ctx: RuleContext, memo: inout [Int: Int]) -> Int? {
        var path: [Int] = []
        var n = node
        var found: Int?
        while true {
            if let known = memo[n] { found = known >= 0 ? known : nil; break }
            path.append(n)
            let hasGit =
                DirMarker(rawValue: ctx.tree.nodes[n].markers).contains(.gitFile)
                || ctx.children(of: n).contains { ctx.tree.nodes[$0].name == ".git" }
            if hasGit { found = n; break }
            if n == 0 { break }
            n = Int(ctx.tree.nodes[n].parent)
        }
        for p in path { memo[p] = found ?? -1 }
        return found
    }

    /// Pathspecs for the tracked files at or below `path` (relative to the repository) in any letter case: after a
    /// case-only rename of a folder the index keeps the old name (`core.ignorecase`), and a plain path finds nothing.
    /// Git folds ASCII only, so in a name with other letters each of them becomes `*`; the caller compares the answer
    /// with `PackPattern.foldKey`.
    static func gitPathspecs(_ path: String) -> [String] {
        if path.utf8.allSatisfy({ $0 < 0x80 }) { return [":(icase,literal)" + path] }
        // Component by component: `*` matches no slash, also not one that a combining mark joins.
        let glob = PathBytes.components(path).map { name in
            var glob = ""
            for c in name {
                if !c.isASCII {
                    if glob.last != "*" { glob.append("*") }
                } else {
                    if "*?[]\\".contains(c) { glob.append("\\") }
                    glob.append(c)
                }
            }
            return glob
        }.joined(separator: "/")
        return [":(icase,glob)" + glob, ":(icase,glob)" + glob + "/**"]
    }

    /// The matches with a file tracked by git below them, or that lie in a repository whose tracked files could
    /// not be listed (fail safe: git missing, failing or timing out). `what` names the matches in the skipped lines.
    static func gitTrackedMatches(
        _ ctx: RuleContext, _ matches: [Int], repoOf: [Int: Int], what: String
    ) async -> Set<Int> {
        var byRepo: [Int: [Int]] = [:]
        for m in matches {
            if let r = repoOf[m] { byRepo[r, default: []].append(m) }
        }
        guard !byRepo.isEmpty else { return [] }
        let all = Set(byRepo.values.joined())
        // No tools at all (not the real home): matches inside repositories are not listed, without a line (the
        // skipped line for the whole run says why).
        guard let git = ctx.tools.git else { return all }
        guard let exe = git.path else {
            ctx.noteSkippedCommand("git not found; \(what) inside repositories are not listed")
            return all
        }

        struct Unit: Sendable {
            let repo: Int
            let repoPath: String
            let nodes: [Int]
            let paths: [String]
        }
        var units: [Unit] = []
        for (repo, found) in byRepo.sorted(by: { $0.key < $1.key }) {
            let repoPath = ctx.tree.path(of: repo)
            let sorted = found.sorted()
            for start in stride(from: 0, to: sorted.count, by: gitBatch) {
                let chunk = Array(sorted[start..<min(start + gitBatch, sorted.count)])
                units.append(
                    Unit(
                        repo: repo, repoPath: repoPath, nodes: chunk,
                        paths: chunk.map {
                            let path = ctx.tree.path(of: $0)
                            return PathBytes.relative(path, to: repoPath).map(String.init) ?? path
                        }))
            }
        }

        let environment: [String: String?] = [
            "GIT_OPTIONAL_LOCKS": "0",
            "GIT_DIR": nil, "GIT_WORK_TREE": nil, "GIT_INDEX_FILE": nil,
            // These would change or forbid the pathspec magic of `gitPathspecs`.
            "GIT_LITERAL_PATHSPECS": nil, "GIT_GLOB_PATHSPECS": nil, "GIT_NOGLOB_PATHSPECS": nil,
            "GIT_ICASE_PATHSPECS": nil,
        ]
        enum Answer: Sendable { case tracked([Int]), failed(repo: Int, repoPath: String, reason: String) }
        let runner = git.runner, timeout = git.timeout
        func query(_ u: Unit) async -> Answer {
            let argv = [exe, "-C", u.repoPath, "ls-files", "-z", "--cached", "--"] + u.paths.flatMap(gitPathspecs)
            switch await runner.run(argv, timeout: timeout, environment: environment) {
            case .success(let out):
                var asked: [String: [Int]] = [:]
                for (n, p) in zip(u.nodes, u.paths) { asked[PackPattern.foldKey(p), default: []].append(n) }
                var hit: Set<Int> = []
                for file in out.split(separator: "\0", omittingEmptySubsequences: true) {
                    // The file itself (a submodule) or any folder above it is one of the asked paths.
                    var p = PackPattern.foldKey(String(file))[...]
                    while true {
                        if let nodes = asked[String(p)] { hit.formUnion(nodes) }
                        guard let folder = PathBytes.parent(p) else { break }
                        p = folder
                    }
                }
                return .tracked(Array(hit))
            case .failed(let why): return .failed(repo: u.repo, repoPath: u.repoPath, reason: why)
            case .timedOut:
                return .failed(
                    repo: u.repo, repoPath: u.repoPath, reason: "timed out after \(timeout.components.seconds) s")
            }
        }
        var answers: [Answer] = []
        await withTaskGroup(of: Answer.self) { group in
            var next = 0
            for _ in 0..<min(gitParallel, units.count) {
                let u = units[next]; next += 1
                group.addTask { await query(u) }
            }
            while let a = await group.next() {
                answers.append(a)
                if next < units.count {
                    let u = units[next]; next += 1
                    group.addTask { await query(u) }
                }
            }
        }
        var drop = Set<Int>()
        var failedRepos: [Int: (String, String)] = [:]
        for a in answers {
            switch a {
            case .tracked(let hit): drop.formUnion(hit)
            case .failed(let repo, let path, let reason): failedRepos[repo] = (path, reason)
            }
        }
        for (repo, (path, reason)) in failedRepos.sorted(by: { $0.key < $1.key }) {
            drop.formUnion(byRepo[repo] ?? [])
            let rel = path == ctx.home ? "~" : "~/" + ctx.relative(path)
            ctx.noteSkippedCommand("git ls-files in \(rel): \(reason); its \(what) are not listed")
        }
        return drop
    }
}
