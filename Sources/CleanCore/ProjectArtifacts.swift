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

    /// Whether the folder `name` below a folder with the marker bits `parent` (and the file marker bits `own`
    /// inside itself) is a project artifact (the table of chapter 04 §12.6). `siblings` is read only for the
    /// Xcode rows.
    static func isArtifact(
        name: String, parent: DirMarker, own: DirMarker, siblings: () -> [String]
    ) -> Bool {
        let gradle: DirMarker = [.buildGradle, .buildGradleKts, .settingsGradle, .settingsGradleKts]
        func xcode() -> Bool {
            siblings().contains { $0.hasSuffix(".xcodeproj") || $0.hasSuffix(".xcworkspace") }
        }
        switch name {
        case "node_modules", ".turbo", ".parcel-cache": return parent.contains(.packageJSON)
        case ".next": return parent.contains(.packageJSON) && parent.contains(.nextConfig)
        case ".nuxt", ".output": return parent.contains(.nuxtConfig)
        case ".svelte-kit": return parent.contains(.svelteConfig)
        case ".angular": return parent.contains(.angularJSON)
        case "target": return !parent.isDisjoint(with: [.cargoToml, .pomXML])
        case ".gradle": return !parent.isDisjoint(with: gradle)
        case "build":
            return !parent.isDisjoint(with: gradle) || parent.contains(.pubspecYaml) || xcode()
        case ".dart_tool": return parent.contains(.pubspecYaml)
        case "Pods": return parent.contains(.podfile)
        case ".build": return parent.contains(.packageSwift)
        case ".venv", "venv": return own.contains(.pyvenvCfg)
        case "__pycache__": return true
        case "DerivedData": return xcode()
        default: return false
        }
    }

    static func projectArtifacts(_ ctx: RuleContext) async -> [Candidate] {
        let tree = ctx.tree
        let nodes = tree.nodes
        // Forward pass (a parent's id is smaller than its children's): top-most matches only. `inside[i]` is true
        // at a match and below it.
        var inside = [Bool](repeating: false, count: nodes.count)
        var matches: [Int] = []
        let gradleHome = ctx.home + "/.gradle"
        for i in nodes.indices.dropFirst() where !nodes[i].isDead {
            let p = Int(nodes[i].parent)
            if inside[p] { inside[i] = true; continue }
            let name = nodes[i].name
            guard
                isArtifact(
                    name: name, parent: DirMarker(rawValue: nodes[p].markers),
                    own: DirMarker(rawValue: nodes[i].markers),
                    siblings: { ctx.children(of: p).map { nodes[$0].name } })
            else { continue }
            let path = tree.path(of: i)
            // Never `~/.gradle` itself, `Library`, or an excluded subtree (the Trash, VMs, packages).
            let rel = ctx.relative(path)
            if path == gradleHome || rel == "Library" || rel.hasPrefix("Library/") || Rules.isExcluded(relative: rel) {
                continue
            }
            inside[i] = true
            if nodes[i].totalAlloc >= 1 << 20 { matches.append(i) }
        }
        guard !matches.isEmpty else { return [] }

        let tracked = await gitTrackedMatches(ctx, matches)
        let days = daysSinceChange(ctx, inside: inside, matches: matches)
        var out: [Candidate] = []
        for i in matches where !tracked.contains(i) {
            if let c = ctx.make(
                rule: "project-artifacts", node: i, safety: .review,
                note: .projectArtifact(kind: nodes[i].name, daysSinceManifest: days[i] ?? 0), generic: true)
            {
                out.append(c)
            }
        }
        return out
    }

    /// Days since the project's sources last changed, per match: the newest `newestModified` in the project
    /// folder's subtree, leaving out every matched folder's subtree and `.git`. One reverse pass computes it for
    /// every folder (a child's id is larger than its parent's).
    private static func daysSinceChange(_ ctx: RuleContext, inside: [Bool], matches: [Int]) -> [Int: Int] {
        let nodes = ctx.tree.nodes
        var newest = nodes.map(\.newestModified)
        for i in nodes.indices.reversed().dropLast() where !nodes[i].isDead && !inside[i] && nodes[i].name != ".git" {
            let p = Int(nodes[i].parent)
            if newest[i] > newest[p] { newest[p] = newest[i] }
        }
        let now = Date().timeIntervalSince1970
        var out: [Int: Int] = [:]
        for m in matches {
            let project = Int(nodes[m].parent)
            var seconds = Double(newest[project])
            if newest[project] == 0 {
                // A project folder without files of its own anywhere: its own change time.
                var st = stat()
                seconds = lstat(ctx.tree.path(of: project), &st) == 0 ? Double(st.st_mtimespec.tv_sec) : now
            }
            out[m] = max(0, Int((now - seconds) / 86_400))
        }
        return out
    }

    /// The nearest repository of a folder: itself or an ancestor (up to home) with a `.git` folder or `.git` file.
    private static func repository(of node: Int, _ ctx: RuleContext, memo: inout [Int: Int]) -> Int? {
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

    /// The matches with a file tracked by git below them, or that lie in a repository whose tracked files could
    /// not be listed (fail safe: git missing, failing or timing out).
    private static func gitTrackedMatches(_ ctx: RuleContext, _ matches: [Int]) async -> Set<Int> {
        var memo: [Int: Int] = [:]
        var byRepo: [Int: [Int]] = [:]
        for m in matches {
            if let r = repository(of: Int(ctx.tree.nodes[m].parent), ctx, memo: &memo) {
                byRepo[r, default: []].append(m)
            }
        }
        guard !byRepo.isEmpty else { return [] }
        let all = Set(byRepo.values.joined())
        // No tools at all (not the real home): matches inside repositories are not listed, without a line (the
        // skipped line for the whole run says why).
        guard let git = ctx.tools.git else { return all }
        guard let exe = git.path else {
            ctx.noteSkippedCommand("git not found; build folders inside repositories are not listed")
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
                        paths: chunk.map { String(ctx.tree.path(of: $0).dropFirst(repoPath.count + 1)) }))
            }
        }

        let environment: [String: String?] = [
            "GIT_OPTIONAL_LOCKS": "0", "GIT_LITERAL_PATHSPECS": "1",
            "GIT_DIR": nil, "GIT_WORK_TREE": nil, "GIT_INDEX_FILE": nil,
        ]
        enum Answer: Sendable { case tracked([Int]), failed(repo: Int, repoPath: String, reason: String) }
        let runner = git.runner, timeout = git.timeout
        func query(_ u: Unit) async -> Answer {
            let argv = [exe, "-C", u.repoPath, "ls-files", "-z", "--cached", "--"] + u.paths
            switch await runner.run(argv, timeout: timeout, environment: environment) {
            case .success(let out):
                let files = out.split(separator: "\0", omittingEmptySubsequences: true).map(String.init)
                var hit: [Int] = []
                for (n, p) in zip(u.nodes, u.paths) where files.contains(where: { $0 == p || $0.hasPrefix(p + "/") }) {
                    hit.append(n)
                }
                return .tracked(hit)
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
            ctx.noteSkippedCommand("git ls-files in \(rel): \(reason); its build folders are not listed")
        }
        return drop
    }
}
