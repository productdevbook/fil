@testable import CleanCore
import Foundation
import ScanCore
import Testing
import TestSupport

// F-076 (chapter 04 §12.5): `tagged-caches`. Fixtures only; the in-use check is faked.

private let goodTag = "Signature: 8a477f597d28d172789f06886806bc55\n# Created by a tool\n"

private func tag(_ f: Fixture, _ dir: String, _ content: String = goodTag) throws {
    try f.mkdir(dir)
    try content.write(toFile: f.path(dir + "/CACHEDIR.TAG"), atomically: true, encoding: .utf8)
}

private func tagged(_ f: Fixture, inUse: @escaping @Sendable (String) -> Bool = { _ in false }) async throws
    -> [Candidate]
{
    let tree = try Scanner.scan(f.root, options: ScanOptions(strictHardlinks: false))
    let ctx = RuleContext(
        home: f.root, tree: tree, runningBundleIds: [], isRealHome: false,
        tools: Cleanup.startToolQueries(home: f.root), isInUse: inUse)
    return await Rules.taggedCaches(ctx)
}

@Suite("tagged-caches")
struct TaggedCachesTests {
    @Test("a folder with a valid CACHEDIR.TAG is a review candidate; wrong signature, Library and excluded are not")
    func detection() async throws {
        try await Fixture.withAsync("home") { f in
            try tag(f, ".cache/tool")
            try f.mk(".cache/tool/data", bytes: 2 << 20)
            try tag(f, "proj/.pytest_cache")
            try f.mk("proj/.pytest_cache/v", bytes: 2 << 20)
            try tag(f, "bad/cache", "Signature: 0000000000000000000000000000000\n")
            try f.mk("bad/cache/x", bytes: 2 << 20)
            try tag(f, "short/cache", "Signature")
            try f.mk("short/cache/x", bytes: 2 << 20)
            try tag(f, "Library/Caches/thing")
            try f.mk("Library/Caches/thing/x", bytes: 2 << 20)
            try tag(f, ".Trash/old")
            try f.mk(".Trash/old/x", bytes: 2 << 20)
            try tag(f, "x.utm/data")
            try f.mk("x.utm/data/x", bytes: 2 << 20)
            try tag(f, "tiny/cache")
            try f.mk("tiny/cache/x", bytes: 1000)
            let list = try await tagged(f)
            #expect(Set(list.map(\.id)) == ["tagged-caches:.cache/tool", "tagged-caches:proj/.pytest_cache"])
            #expect(list.allSatisfy { $0.safety == .review && $0.removal == .trash && !$0.isFile })
            let tool = try #require(list.first { $0.id.hasSuffix(".cache/tool") })
            #expect(tool.note == .appData(app: ".cache"))
        }
    }

    @Test("a tag that is a symlink is not a tag")
    func symlinkTag() async throws {
        try await Fixture.withAsync("home") { f in
            try f.mkdir("c")
            try goodTag.write(toFile: f.path("real.tag"), atomically: true, encoding: .utf8)
            try f.symlink(f.path("real.tag"), at: "c/CACHEDIR.TAG")
            try f.mk("c/x", bytes: 2 << 20)
            #expect(try await tagged(f).isEmpty)
        }
    }

    @Test("a tagged folder inside another tagged folder gives only the top; a bad outer tag lets the inner one through")
    func topMost() async throws {
        try await Fixture.withAsync("home") { f in
            try tag(f, "a")
            try f.mk("a/x", bytes: 2 << 20)
            try tag(f, "a/inner")
            try f.mk("a/inner/x", bytes: 2 << 20)
            try tag(f, "b", "nope")
            try f.mk("b/x", bytes: 2 << 20)
            try tag(f, "b/inner")
            try f.mk("b/inner/x", bytes: 2 << 20)
            let list = try await tagged(f)
            #expect(Set(list.map(\.id)) == ["tagged-caches:a", "tagged-caches:b/inner"])
        }
    }

    @Test("a folder in use is not reported")
    func inUse() async throws {
        try await Fixture.withAsync("home") { f in
            try tag(f, "busy")
            try f.mk("busy/x", bytes: 2 << 20)
            try tag(f, "idle")
            try f.mk("idle/x", bytes: 2 << 20)
            let list = try await tagged(f) { $0.hasSuffix("/busy") }
            #expect(list.map(\.id) == ["tagged-caches:idle"])
        }
    }

    /// git answers with `tracked`, as `ls-files -z` prints it, for every query.
    private func scan(_ f: Fixture, git: CommandResult) async throws -> Cleanup.Scan {
        let env = ToolEnvironment(
            home: f.root, runner: GitRunner { _ in git }, locate: { $0 == "git" ? "/fake/bin/git" : nil })
        return try await scanWithTools(f, env)
    }

    @Test("a tagged build folder that project-artifacts refused is not offered here: tracked, git failing, no tools")
    func refusedArtifact() async throws {
        try await Fixture.withAsync("home") { f in
            try f.mkdir("app/.git")
            try f.mk("app/Cargo.toml", bytes: 20)
            try tag(f, "app/target")
            try f.mk("app/target/keep.bin", bytes: 3 << 20)
            func offered(_ s: Cleanup.Scan) -> [String] { s.candidates.map(\.id) }
            #expect(offered(try await scan(f, git: .success("target/keep.bin\0"))).isEmpty)
            #expect(offered(try await scan(f, git: .timedOut)).isEmpty)
            #expect(offered(try await scanCandidates(f)).isEmpty)
            #expect(offered(try await scan(f, git: .success(""))) == ["project-artifacts:app/target"])
        }
    }

    @Test(
        "a tagged folder inside a repository needs git's word that nothing in it is tracked; a repository never is one")
    func taggedInRepository() async throws {
        try await Fixture.withAsync("home") { f in
            try f.mkdir("app/.git")
            for name in ["app/kept", "app/free", "clone", "worktree"] {
                try tag(f, name)
                try f.mk("\(name)/x", bytes: 2 << 20)
            }
            try f.mkdir("clone/.git")
            try f.mk("worktree/.git", bytes: 20)
            let ok = try await scan(f, git: .success("kept/x\0"))
            #expect(ok.candidates.map(\.id) == ["tagged-caches:app/free"])
            let failed = try await scan(f, git: .failed("exit 128"))
            #expect(failed.candidates.isEmpty)
            #expect(failed.skippedCommands == ["git ls-files in ~/app: exit 128; its cache folders are not listed"])
        }
    }

    @Test("a project artifact keeps its claim: a tagged Cargo target stays project-artifacts")
    func claimedByEarlierRule() async throws {
        try await Fixture.withAsync("home") { f in
            try f.mk("rust/Cargo.toml", bytes: 20)
            try tag(f, "rust/target")
            try f.mk("rust/target/x", bytes: 2 << 20)
            let scan = try await scanCandidates(f)
            #expect(scan.candidates.contains { $0.id == "project-artifacts:rust/target" })
            #expect(!scan.candidates.contains { $0.ruleId == "tagged-caches" })
        }
    }
}
